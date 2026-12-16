import Foundation
import Combine
import CoreML
import WhisperKit

/// Real-time transcription. Wraps WhisperKit's `AudioStreamTranscriber`, which
/// captures the mic itself and emits confirmed/unconfirmed segments as you
/// speak. Publishes `liveText` for the on-screen HUD.
@MainActor
final class StreamingTranscriber: ObservableObject {
    enum TranscriberError: LocalizedError {
        case tokenizerUnavailable
        var errorDescription: String? { "The transcription model failed to load." }
    }

    enum ModelError: LocalizedError {
        case isActive, isLoading, lastModel
        var errorDescription: String? {
            switch self {
            case .isActive: return "That model is currently in use. Switch to another model first."
            case .isLoading: return "That model is still loading. Cancel the load first."
            case .lastModel: return "Can't delete the only downloaded model — keep at least one."
            }
        }
    }

    // NOTE: the live transcript and mic level — the HIGH-RATE state — publish
    // through HUDLiveState (observed only by the always-alive HUD), NOT through
    // this object. Settings observes this transcriber; keeping 8+/sec updates
    // out of its objectWillChange avoids constant re-renders and shrinks the
    // teardown-race surface documented in tasks/lessons.md (June 2026).

    /// Whether the active session is capturing through Voice Isolation. Drives
    /// the passive "isolation on" badge in the HUD; set at session start, cleared
    /// on stop.
    @Published private(set) var voiceIsolationActive = false

    // Coalesces rapid live-transcript updates so the HUD refreshes at a calm,
    // readable rate (still showing corrections) instead of rewriting itself on
    // every re-decode wobble.
    private let liveTextSubject = PassthroughSubject<String, Never>()
    private var liveTextCancellable: AnyCancellable?

    init() {
        // Throttle on DispatchQueue.main, not RunLoop.main: the RunLoop scheduler
        // only fires in the default run-loop mode, so during transient UI/tracking
        // states (and when another app takes foreground) the live text could stall.
        // The dispatch scheduler is serviced across common modes.
        liveTextCancellable = liveTextSubject
            .throttle(for: .milliseconds(40), scheduler: DispatchQueue.main, latest: true)
            .removeDuplicates()
            .sink { text in HUDLiveState.shared.liveText = text }
    }
    /// True only while blocking on the very first model load (nothing usable yet).
    @Published private(set) var isModelLoading = false
    /// The currently active (usable) model, or nil before the first load.
    @Published private(set) var loadedModel: String?
    /// The model currently loading in the background, or nil.
    @Published private(set) var loadingModel: String?
    /// Download progress (0...1) while a model is downloading; nil otherwise. Once
    /// the download completes the value is cleared and the Core ML compile (which
    /// reports no progress — it's a system service) runs as "optimizing".
    @Published private(set) var loadProgress: Double?
    /// When the Core ML / ANE compile ("optimizing") phase began, or nil when not
    /// optimizing. Drives the indeterminate progress bar + elapsed timer in the UI;
    /// this phase reports no real percentage, so elapsed time is all we can show.
    @Published private(set) var optimizingSince: Date?

    /// Called on the main actor when a background model load finishes and that
    /// model becomes active. The argument is the model name.
    var onModelReady: ((String) -> Void)?
    /// Called on the main actor when a background model load fails (e.g. no
    /// network on first download). The argument is the model name.
    var onModelLoadFailed: ((String) -> Void)?
    /// Called on the main actor when the live stream loop fails mid-session
    /// (mic open failure, decode error) — lets the controller tear the session
    /// down visibly instead of leaving a dead "recording" UI. Never fired for
    /// teardown of a superseded session (token-guarded) or plain cancellation.
    var onStreamError: ((Error) -> Void)?
    /// Called on the main actor whenever the confirmed (locked) transcript
    /// grows during a session. Feeds the incremental cleanup pipeline — locked
    /// text can start its LLM cleaning pass while the user is still speaking.
    var onConfirmedText: ((String) -> Void)?

    private var whisperKit: WhisperKit?
    private var loadedModelName: String?
    private var streamer: AudioStreamTranscriber?
    private var streamTask: Task<Void, Never>?
    private var backgroundLoad: Task<Void, Never>?
    /// Monotonic id for the download whose progress may still be published.
    ///
    /// `WhisperKit.download`'s progress callback fires on an arbitrary thread and
    /// hops to the main actor via an unstructured `Task`, so those writes are
    /// UNORDERED with respect to the `loadProgress = nil` that runs once the
    /// download returns. A straggler landing after the nil pins the bar at a
    /// non-nil value for the rest of the process, and the HUD then claims
    /// "Downloading model… 100%" on every dictation. Bumped on entry and again
    /// immediately before clearing, so late writes are identifiably stale.
    ///
    /// Only the `reportsProgress` path participates: a background Neural-Engine
    /// upgrade must not retire a concurrent foreground load's generation.
    private var progressGeneration = 0
    /// Bumped on every session stop/teardown. `start()` captures it before its
    /// async model load and bails if it changed during the await — so a session
    /// that was cancelled (push-to-talk release, Escape) while the first model was
    /// still loading doesn't resume past the await and reopen the mic with no
    /// session. Mirrors `vadSessionToken`'s adopt-only-if-current pattern.
    private var sessionToken = 0

    // Latest pieces from the stream callback.
    private var confirmedText = ""
    private var tailText = ""
    /// The last text we chose to display — used to suppress transient backward
    /// truncations of the live tail (which read as flicker) without hiding real
    /// corrections or growth.
    private var lastShown = ""
    /// Language for this session (nil = auto), reused for the final pass on stop.
    private var sessionLanguage: String?
    /// End time (seconds, absolute in the session audio) of the last locked
    /// segment — the boundary past which the tail still needs decoding on stop.
    private var lastConfirmedEnd: Float = 0
    /// Sample count the streaming loop has already decoded (WhisperKit's
    /// lastBufferSize). Audio beyond this is the un-decoded tail at stop.
    private var lastDecodedSamples = 0
    /// Whether the just-ended session captured any microphone audio. False means
    /// the mic delivered essentially nothing (dead/contended device, e.g. AirPods
    /// grabbed by another device) — distinct from capturing silence, where audio
    /// flows but contains no speech (count stays large, all zero-valued). Lets the
    /// controller surface a "check your microphone" hint instead of silently
    /// inserting nothing. Set in stop(); read by the controller right after.
    /// Defaults true so a session that never ran can't trigger a spurious warning.
    private(set) var lastSessionCapturedAudio = true
    /// Whether the just-ended session captured audio that the speech detector was
    /// confident contained NO speech — e.g. recording the wrong input (AirPods that
    /// only heard music) while another path was intended. Distinct from
    /// `lastSessionCapturedAudio` (audio arrived) and from a quick genuinely-silent
    /// tap (VAD fails open with too few results, so this stays false). Lets the
    /// controller name the active mic instead of failing silently. Set in stop().
    private(set) var lastSessionSuppressedNonSpeech = false

    // Speech-activity detection (SoundAnalysis) used to suppress silent sessions
    // and to confirm that hallucination-phrase suspects (a lone "Thank you")
    // were actually spoken — see isSpeechSegment.
    private var vad: SpeechActivityDetector? { vadHandle.detector }
    /// Hands the session's detector to the stream callback, which runs off the
    /// main actor. The detector is built asynchronously and adopted late, so the
    /// reference itself needs a thread-safe home; the detector's own state is
    /// already lock-guarded.
    private let vadHandle = VADHandle()

    private final class VADHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var _detector: SpeechActivityDetector?
        var detector: SpeechActivityDetector? {
            get { lock.withLock { _detector } }
            set { lock.withLock { _detector = newValue } }
        }
    }
    /// Bumped on every session start/teardown. The async VAD build adopts its
    /// result only if this still matches — so a detector that finishes loading
    /// after the session already stopped is discarded instead of lingering.
    private var vadSessionToken = 0
    private var fedSamples = 0

    private nonisolated static let placeholder = "Waiting for speech..."
    /// Segments whose no-speech probability exceeds this are dropped (Whisper's
    /// default). Kept conservative so a real but quiet word is never filtered.
    private nonisolated static let noSpeechThreshold: Float = 0.6

    var isLoaded: Bool { whisperKit != nil }

    /// Builds (and downloads/compiles if needed) a WhisperKit for `modelName`.
    /// Loads on the GPU unless `onNeuralEngine` — a Neural-Engine model is first
    /// loaded on the GPU and upgraded in the background (see
    /// `NeuralEngineUpgradePlan`). `reportsProgress` false keeps a background
    /// upgrade from driving the foreground download/optimize UI.
    private func makeWhisperKit(
        _ modelName: String,
        onNeuralEngine: Bool = false,
        reportsProgress: Bool = true
    ) async throws -> WhisperKit {
        let base = Self.modelDownloadBase()
        Log.info("Loading model '\(modelName)' on \(onNeuralEngine ? "Neural Engine" : "GPU") (downloads on first use) into \(base.path)…")
        // Download (or resolve a cached copy) explicitly so we can surface real
        // progress — first-run downloads are large and otherwise look frozen. An
        // already-downloaded model resolves near-instantly (progress jumps to 1).
        if reportsProgress {
            progressGeneration &+= 1
            loadProgress = 0
        }
        let generation = progressGeneration
        do {
            _ = try await WhisperKit.download(
                variant: modelName,
                downloadBase: base
            ) { [weak self] progress in
                guard reportsProgress else { return }
                let fraction = progress.fractionCompleted
                Task { @MainActor in
                    guard let self, self.progressGeneration == generation else { return }
                    self.loadProgress = fraction
                }
            }
        } catch {
            if reportsProgress {
                progressGeneration &+= 1
                loadProgress = nil
            }
            throw error
        }
        // Download done; the remaining time is the one-time Core ML compile, which
        // reports no progress. Clear the determinate bar and mark the start of the
        // "optimizing" phase so the UI can show an indeterminate bar + elapsed time.
        if reportsProgress {
            // Retire this download's generation BEFORE clearing, so a progress
            // callback still in flight is dropped instead of resurrecting the bar.
            progressGeneration &+= 1
            loadProgress = nil
            optimizingSince = Date()
        }
        defer { if reportsProgress { optimizingSince = nil } }

        // Load via model + downloadBase (the model is now cached from the pre-
        // download above, so WhisperKit's own setup resolves it instantly). This
        // keeps the proven tokenizer-loading path: `load: true` is required so the
        // tokenizer loads (WhisperKit only auto-loads when a modelFolder is set,
        // and we pass downloadBase instead).
        // verbose:false / logLevel:.error keep WhisperKit from logging load and
        // decode details (incl. decoded text) to the unified log — matching this
        // app's privacy posture.
        // No prewarm: it load-unload-loads to trigger Core ML specialization with
        // lower peak memory, but the docs note it ~doubles load time. On a cold
        // cache (download + first ANE specialization is already slow) that made
        // first use painfully long. Fast first run matters more here than the
        // marginal peak-memory saving.
        // GPU (Metal) loads in seconds. The Neural Engine is more power-efficient
        // but its first load of a model triggers a macOS optimization (minutes)
        // that's redone after every app update — so it's only ever loaded by the
        // background upgrade, never on the path dictation waits for.
        let compute: MLComputeUnits = onNeuralEngine ? .cpuAndNeuralEngine : .cpuAndGPU
        let computeOptions = ModelComputeOptions(
            audioEncoderCompute: compute,
            textDecoderCompute: compute
        )
        let config = WhisperKitConfig(
            model: modelName,
            downloadBase: base,
            computeOptions: computeOptions,
            // Custom processor so the mic input device is user-selectable; WhisperKit's
            // AudioStreamTranscriber otherwise always records the system default device.
            audioProcessor: SelectableInputAudioProcessor(),
            verbose: false,
            logLevel: .error,
            load: true
        )
        let wk = try await WhisperKit(config)
        Log.info("Model '\(modelName)' loaded. tokenizer=\(wk.tokenizer != nil)")
        return wk
    }

    /// Base decoding options shared by the live stream and the final pass:
    /// transcribe task, language, and Whisper's standard anti-hallucination
    /// thresholds.
    private static func baseDecodeOptions(language: String?) -> DecodingOptions {
        var o = DecodingOptions()
        o.task = .transcribe
        o.language = language
        o.detectLanguage = (language == nil)
        o.skipSpecialTokens = true
        o.suppressBlank = true
        o.noSpeechThreshold = 0.6
        o.logProbThreshold = -1.0
        o.compressionRatioThreshold = 2.4
        return o
    }

    /// Base options, optionally with the user's custom-vocabulary prompt.
    ///
    /// Two-tier biasing: setting promptTokens disables WhisperKit's prefill
    /// cache, which slows STREAMING decodes — so the live stream biases only
    /// when the user opts in (`vocabularyBiasing`). The one-shot tail re-decode
    /// at stop() has no cache to lose, so it biases whenever terms exist,
    /// for free — pass `biasVocabulary: true` there unconditionally.
    private func decodeOptions(
        language: String?,
        tokenizer: any WhisperTokenizer,
        biasVocabulary: Bool
    ) -> DecodingOptions {
        var o = Self.baseDecodeOptions(language: language)
        let terms = AppSettings.shared.vocabularyTerms.filter { !$0.isEmpty }
        if biasVocabulary, !terms.isEmpty {
            var tokens = tokenizer.encode(text: " " + terms.joined(separator: ", "))
            if tokens.count > 200 { tokens = Array(tokens.suffix(200)) }
            o.promptTokens = tokens
            o.usePrefillPrompt = true
        }
        return o
    }

    /// Loads `modelName` in the background and switches to it when ready, while
    /// the current model stays usable. No-op if it's already active or loading.
    func requestModel(_ modelName: String) {
        if modelName == loadedModelName || modelName == loadingModel { return }
        Log.info("requestModel('\(modelName)') — loading in background")
        loadingModel = modelName
        cancelNeuralEngineUpgrade()
        backgroundLoad?.cancel()
        backgroundLoad = Task { [weak self] in
            guard let self else { return }
            do {
                let wk = try await self.makeWhisperKit(modelName)
                if Task.isCancelled { return }
                self.whisperKit = wk
                self.loadedModelName = modelName
                self.loadedModel = modelName
                self.loadedOnNeuralEngine = false
                self.loadingModel = nil
                Log.info("Switched active model to '\(modelName)'")
                self.onModelReady?(modelName)
                self.startNeuralEngineUpgradeIfWanted()
            } catch {
                // A superseded/cancelled load (model switched again, or Cancel
                // pressed) throws on its way out — that's not a failure. Don't
                // clear the *newer* load's state or toast a spurious error.
                if error is CancellationError || Task.isCancelled { return }
                if self.loadingModel == modelName { self.loadingModel = nil }
                Log.error("Background model load failed for '\(modelName)': \(error.localizedDescription)")
                self.onModelLoadFailed?(modelName)
            }
        }
    }

    /// Forces a fresh load of the current model even though its name is
    /// unchanged — used when the compute backend changes, which only takes
    /// effect on a reload. The active model stays usable until the reload lands.
    func reloadActiveModel() {
        let name = loadedModelName ?? loadingModel ?? AppSettings.shared.modelName
        if name == loadedModelName, whisperKit != nil, loadingModel == nil {
            let wantsANE = AppSettings.shared.computeBackend(for: name) == .neuralEngine
            switch NeuralEngineUpgradePlan.onBackendChange(
                wantsNeuralEngine: wantsANE, runningOnNeuralEngine: loadedOnNeuralEngine
            ) {
            case .startUpgrade: startNeuralEngineUpgradeIfWanted(); return
            case .cancelUpgrade: cancelNeuralEngineUpgrade(); return
            case .none: return
            case .reload: break
            }
        }
        // Clear the guards so requestModel doesn't treat this as a no-op.
        loadedModelName = nil
        loadingModel = nil
        requestModel(name)
    }

    /// Ensures a usable model exists for a session. If one is already active, it
    /// is used immediately and the desired model (if different) loads in the
    /// background. Only blocks when nothing is loaded yet (first ever launch).
    private func ensureUsableModel(desired: String) async throws {
        if whisperKit == nil {
            isModelLoading = true
            defer { isModelLoading = false }
            // A background load of this EXACT model may already be in flight —
            // `preloadModel()` starts one at launch. `whisperKit == nil` means
            // "nothing usable yet", NOT "nothing in flight", so triggering
            // dictation in that window used to start a second, concurrent full
            // load of the same model: duplicated Core ML work, and twice the
            // in-flight download-progress callbacks. Join the existing one.
            if loadingModel == desired, let inflight = backgroundLoad {
                Log.info("ensureUsableModel — joining in-flight load of '\(desired)'")
                await inflight.value
            }
            // Still nothing usable? That load failed or was cancelled (or there
            // never was one) — load it ourselves.
            if whisperKit == nil {
                let wk = try await makeWhisperKit(desired)
                whisperKit = wk
                loadedModelName = desired
                loadedModel = desired
                loadedOnNeuralEngine = false
                startNeuralEngineUpgradeIfWanted()
            }
        } else if loadedModelName != desired {
            requestModel(desired)
        }
    }

    private static func modelDownloadBase() -> URL { ModelManager.downloadBase }

    // MARK: - Neural Engine background upgrade

    /// The active model whose Neural Engine copy is being built in the
    /// background while its GPU copy serves dictation; nil otherwise.
    @Published private(set) var neuralEngineUpgradeModel: String?
    /// When that background build began (drives the elapsed timer in Settings).
    @Published private(set) var neuralEngineUpgradeSince: Date?
    /// Whether the active `whisperKit` runs on the Neural Engine (vs GPU).
    private var loadedOnNeuralEngine = false
    private var upgradeTask: Task<Void, Never>?
    /// A finished ANE copy waiting for the current session to end.
    private var pendingUpgrade: (model: String, kit: WhisperKit)?

    /// If the active model is set to the Neural Engine but running on the GPU,
    /// build its ANE copy in the background. Safe to call repeatedly.
    private func startNeuralEngineUpgradeIfWanted() {
        guard let name = loadedModelName, !loadedOnNeuralEngine,
              AppSettings.shared.computeBackend(for: name) == .neuralEngine else { return }
        if neuralEngineUpgradeModel == name { return }   // already building
        cancelNeuralEngineUpgrade()
        neuralEngineUpgradeModel = name
        neuralEngineUpgradeSince = Date()
        Log.info("Neural Engine: optimizing '\(name)' in the background; dictating on GPU meanwhile.")
        upgradeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let kit = try await self.makeWhisperKit(name, onNeuralEngine: true, reportsProgress: false)
                guard !Task.isCancelled, self.neuralEngineUpgradeModel == name else { return }
                let secs = Int(Date().timeIntervalSince(self.neuralEngineUpgradeSince ?? Date()))
                Log.info("Neural Engine: '\(name)' ready after \(secs)s.")
                self.pendingUpgrade = (name, kit)
                self.adoptNeuralEngineUpgradeIfIdle()
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                Log.error("Neural Engine: background optimize of '\(name)' failed (\(error.localizedDescription)); staying on GPU.")
                if self.neuralEngineUpgradeModel == name {
                    self.neuralEngineUpgradeModel = nil
                    self.neuralEngineUpgradeSince = nil
                }
            }
        }
    }

    /// Drop any in-flight or finished-but-unadopted ANE build. The system's
    /// compile may run on to completion; we just stop waiting for it.
    private func cancelNeuralEngineUpgrade() {
        upgradeTask?.cancel()
        upgradeTask = nil
        pendingUpgrade = nil
        neuralEngineUpgradeModel = nil
        neuralEngineUpgradeSince = nil
    }

    /// Swap the finished ANE copy in — only between sessions (no live stream).
    /// Called when the build finishes and again at every session start.
    private func adoptNeuralEngineUpgradeIfIdle() {
        guard let pending = pendingUpgrade,
              NeuralEngineUpgradePlan.canAdopt(
                upgradeModel: pending.model,
                activeModel: loadedModelName,
                sessionRunning: streamer != nil
              ) else { return }
        // Carry the processor setting over and release the old copy's warm mic,
        // so the old engine doesn't keep the microphone open.
        let oldProc = whisperKit?.audioProcessor as? SelectableInputAudioProcessor
        let keepWarm = oldProc?.keepWarmOnStop ?? false
        oldProc?.releaseWarmEngine()
        (pending.kit.audioProcessor as? SelectableInputAudioProcessor)?.keepWarmOnStop = keepWarm
        whisperKit = pending.kit
        loadedOnNeuralEngine = true
        pendingUpgrade = nil
        upgradeTask = nil
        neuralEngineUpgradeModel = nil
        neuralEngineUpgradeSince = nil
        Log.info("Neural Engine: switched '\(pending.model)' from GPU to Neural Engine.")
    }

    /// Cancels an in-flight background model load. Note: the underlying download
    /// may stop, but an ANE compile already in progress can run to completion in
    /// a system service — we just stop waiting for it and don't switch.
    func cancelModelLoad() {
        if let m = loadingModel { Log.info("Cancelling background load of '\(m)'") }
        backgroundLoad?.cancel()
        backgroundLoad = nil
        loadingModel = nil
        loadProgress = nil
    }

    /// Deletes a downloaded model from disk. Refuses to delete the active model,
    /// one that's currently loading, or the last remaining model.
    func deleteModel(_ name: String) throws {
        if name == loadedModelName { throw ModelError.isActive }
        if name == loadingModel { throw ModelError.isLoading }
        if ModelManager.downloadedModels().count <= 1 { throw ModelError.lastModel }
        try ModelManager.delete(name)
        Log.info("Deleted model '\(name)'")
        objectWillChange.send()
    }

    /// Begins streaming transcription using the active model. If the configured
    /// model isn't loaded yet, the active one is used now and the new one loads
    /// in the background (only the very first load blocks).
    /// Resolve the input device and the device-aware voice-processing decision,
    /// and apply both to the processor. Returns whether VPIO will be engaged.
    /// Used by `start()` to resolve the device + VPIO decision for a session.
    /// Per-session input-device override (per-app profile); see DictationEngine.
    var inputDeviceUIDOverride: String?

    @discardableResult
    private func configureVoiceProcessing(on proc: SelectableInputAudioProcessor) -> Bool {
        // Resolve the persisted device UID to a live runtime ID; nil (system
        // default) when unset or the device isn't connected right now. A
        // per-app override ("" = system default) replaces the global setting.
        let uid = inputDeviceUIDOverride ?? AppSettings.shared.audioInputDeviceUID
        let device: DeviceID? = uid.isEmpty ? nil : SelectableInputAudioProcessor.deviceID(forUID: uid)
        if !uid.isEmpty, device == nil {
            Log.info("Selected input device not connected; using system default.")
        }
        proc.selectedDeviceID = device
        lastResolvedDevice = device
        var engage = SelectableInputAudioProcessor.shouldEngageVoiceProcessing(forInputDevice: device)
        // Skip VPIO if it failed to start for this device recently. While another
        // app owns the audio HAL (e.g. AirPods playing music), Apple's Voice
        // Processing unit can't initialize (-10875) and we'd re-attempt — and eat
        // its ~2s first-buffer timeout — on every dictation. The cooldown routes
        // straight to plain capture (instant start) until the device changes or the
        // window elapses, after which VPIO is tried again automatically.
        if engage, isVPIOInCooldown(for: device) {
            Log.info("Voice processing skipped — it recently failed on this mic.")
            engage = false
        }
        proc.voiceIsolationEnabled = engage
        return engage
    }

    // MARK: - VPIO failure cooldown

    /// The device resolved for the current/last session (nil = system default),
    /// captured so a VPIO failure can be attributed to the right device.
    private var lastResolvedDevice: DeviceID?
    /// Per-device VPIO failure memory (in-memory only; a relaunch retries).
    private var vpioFailures = VPIOFailurePolicy()

    /// The persistent UID of the device a session actually captures from
    /// (resolving "System default"), or nil if it can't be determined.
    private func resolvedDeviceUID(_ device: DeviceID?) -> (id: DeviceID, uid: String)? {
        guard let id = SelectableInputAudioProcessor.resolvedInputDevice(device),
              let uid = SelectableInputAudioProcessor.deviceUID(for: id) else { return nil }
        return (id, uid)
    }

    /// Whether VPIO should be skipped for `device` right now.
    private func isVPIOInCooldown(for device: DeviceID?) -> Bool {
        guard let resolved = resolvedDeviceUID(device) else { return false }
        return vpioFailures.shouldSkip(device: resolved.uid)
    }

    /// Record a VPIO failure for `device` (cooldown, then off until relaunch).
    private func armVPIOCooldown(for device: DeviceID?) {
        guard let resolved = resolvedDeviceUID(device) else { return }
        switch vpioFailures.recordFailure(device: resolved.uid) {
        case .coolingDown(let window):
            Log.info("Voice processing entering \(Int(window))s cooldown after init failure.")
        case .disabledUntilRelaunch:
            Log.info("Voice processing failed again on this mic — leaving it off until relaunch.")
        }
    }

    /// The human-readable name of the input device a session would actually
    /// capture from (override-aware). Used in the wrong-input warning.
    var activeInputDeviceName: String? {
        SelectableInputAudioProcessor.captureDeviceName(overridingUID: inputDeviceUIDOverride)
    }

    /// Whether a VPIO engine is currently held warm between sessions.
    var isMicWarm: Bool {
        (whisperKit?.audioProcessor as? SelectableInputAudioProcessor)?.isWarmIdle ?? false
    }

    /// Fully release a warm VPIO engine and the microphone (warm-up Off, window
    /// expiry, app background/quit, device change).
    func releaseWarmMic() {
        (whisperKit?.audioProcessor as? SelectableInputAudioProcessor)?.releaseWarmEngine()
    }

    /// Set whether the processor keeps the VPIO engine warm when a session stops.
    func setKeepWarm(_ keep: Bool) {
        (whisperKit?.audioProcessor as? SelectableInputAudioProcessor)?.keepWarmOnStop = keep
    }

    func start(language: String?) async throws {
        // Defensive: fully tear down any prior/leaked stream before starting, so
        // overlapping loops can't run and keep the mic open.
        if let old = streamer { streamer = nil; await old.stopStreamTranscription() }
        streamTask?.cancel()
        streamTask = nil

        // Capture this session's token before the (possibly slow) first model load.
        sessionToken += 1
        let token = sessionToken

        adoptNeuralEngineUpgradeIfIdle()
        try await ensureUsableModel(desired: AppSettings.shared.modelName)

        // If the session was stopped/cancelled while the model was loading (e.g.
        // push-to-talk released, or Escape), don't resume into opening the mic —
        // that would start capture with no live session. stop()/forceStop() have
        // already settled the engine (warm idle or released) via the .idle backstop.
        guard token == sessionToken else {
            Log.info("start() — session \(token) superseded during model load; aborting.")
            return
        }

        guard let whisperKit, let tokenizer = whisperKit.tokenizer else {
            throw TranscriberError.tokenizerUnavailable
        }

        // Clear any audio left in the shared processor so a new session never sees
        // the previous session's tail. (On the warm-idle path, startRecordingLive
        // also clears the rolling idle buffer as it adopts the engine — this is the
        // belt-and-suspenders clear for the cold/forwarded paths.)
        whisperKit.audioProcessor.purgeAudioSamples(keepingLast: 0)

        confirmedText = ""
        tailText = ""
        lastShown = ""
        lastConfirmedEnd = 0
        lastDecodedSamples = 0
        HUDLiveState.shared.resetForSession()
        fedSamples = 0
        startVAD()

        sessionLanguage = language
        let options = decodeOptions(
            language: language,
            tokenizer: tokenizer,
            biasVocabulary: AppSettings.shared.vocabularyBiasing
        )

        // Apply the user's chosen input device (0 = system default) and decide,
        // per device, whether to engage Apple's Voice Processing I/O. We engage it
        // for built-in/wired mics (the only way macOS Mic Mode Voice Isolation
        // applies there) and skip it for Bluetooth headsets like AirPods, which
        // self-isolate in hardware — a second VPIO pass just double-processes and
        // hurts pickup. Fully automatic; no user toggle.
        if let proc = whisperKit.audioProcessor as? SelectableInputAudioProcessor {
            let engage = configureVoiceProcessing(on: proc)
            voiceIsolationActive = engage
            Log.info("Voice processing \(engage ? "ON (built-in/wired mic)" : "OFF (Bluetooth, or skipped after a failure)") for this session.")
        }

        launchStreamer(whisperKit: whisperKit, tokenizer: tokenizer, options: options, token: token)

        // Don't return (and let the controller cue "speak now") until the mic is
        // actually capturing — speaking into the pre-capture gap silently loses the
        // leading word(s). Wait on EVERY path:
        //  - VPIO: a COLD engine takes ~800ms to converge before its first buffer.
        //  - Bluetooth (AirPods): not instant as once assumed — opening the mic
        //    forces an A2DP→HFP profile switch that delivers no frames for several
        //    hundred ms to ~1s, exactly the leading-word loss reported.
        // Warm-adopt VPIO and an already-HFP Bluetooth mic deliver their first
        // buffer in ~100ms, so the wait is effectively instant there — no regression.
        let gotAudio = await waitForFirstCapturedBuffer(token: token)

        // The VPIO self-heal below only applies to the VPIO path — on plain/
        // Bluetooth capture there's no VPIO engine to tear down and nothing to fall
        // back to. A timeout there just means a slow/contended mic; proceed (the
        // dead-mic warning in end() covers a truly silent device).
        guard voiceIsolationActive else { return }

        // Self-heal a dead VPIO engine: a stale coreaudio Voice-Processing
        // aggregate (e.g. left behind after a crash or another app's mic session)
        // can "start" cleanly yet deliver ZERO frames — capture looks alive but no
        // buffer ever lands. When the wait times out on the VPIO path, tear that
        // engine down, disable VPIO for this session, and restart the streamer on
        // the plain (non-VPIO) capture path, which talks to the device directly.
        // Guard on the token so a cancel/stop during the wait doesn't reopen the mic.
        guard !gotAudio, token == sessionToken,
              let proc = whisperKit.audioProcessor as? SelectableInputAudioProcessor else { return }
        Log.info("VPIO produced no audio — falling back to plain capture for this session.")
        // VPIO came up but delivered no frames (HAL owned by another app, e.g.
        // AirPods playing music). Arm the cooldown so following dictations skip
        // straight to plain capture instead of re-paying this ~2s timeout.
        armVPIOCooldown(for: lastResolvedDevice)
        // Tear down the dead streamer + VPIO engine before relaunching.
        if let dead = streamer { streamer = nil; await dead.stopStreamTranscription() }
        streamTask?.cancel(); streamTask = nil
        proc.releaseWarmEngine()           // fully release the dead VPIO engine
        proc.voiceIsolationEnabled = false // plain capture for the relaunch
        voiceIsolationActive = false
        whisperKit.audioProcessor.purgeAudioSamples(keepingLast: 0)
        // The VPIO engine just torn down keeps its device busy for a moment. A
        // plain engine opened in that window sees a 0 Hz / 0 ch input and the
        // session dies ("Failed to create node format"). Wait for the input to
        // report a usable format first.
        await waitForUsableInput(token: token)
        guard token == sessionToken else { return }
        launchStreamer(whisperKit: whisperKit, tokenizer: tokenizer, options: options, token: token)
        // Plain capture starts immediately (no VPIO convergence) — no second wait.
    }

    /// Polls (up to ~4s) until the input reports a usable format, the session
    /// is superseded, or time runs out. Covers the window while a released
    /// VPIO engine still holds the device.
    private func waitForUsableInput(token: Int) async {
        let start = Date()
        for poll in 0..<40 {
            guard token == sessionToken else { return }
            if SelectableInputAudioProcessor.isDefaultInputFormatUsable() {
                if poll > 0 { Log.info("Input usable again after \(Int(Date().timeIntervalSince(start) * 1000))ms.") }
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        Log.error("Input still reports no usable format after ~4s; starting anyway.")
    }

    /// Builds the `AudioStreamTranscriber` and starts its run loop for the current
    /// session. Factored out so the VPIO-timeout self-heal can relaunch on the
    /// plain path with identical wiring. Assigns `self.streamer`/`self.streamTask`.
    private func launchStreamer(
        whisperKit: WhisperKit,
        tokenizer: any WhisperTokenizer,
        options: DecodingOptions,
        token: Int
    ) {
        // Captured (strongly) by the stream callback below: the box outlives the
        // session and delivers the late-built detector across threads.
        let vadHandle = self.vadHandle
        let streamer = AudioStreamTranscriber(
            audioEncoder: whisperKit.audioEncoder,
            featureExtractor: whisperKit.featureExtractor,
            segmentSeeker: whisperKit.segmentSeeker,
            textDecoder: whisperKit.textDecoder,
            tokenizer: tokenizer,
            audioProcessor: whisperKit.audioProcessor,
            decodingOptions: options,
            // Confirm 1 segment back (vs the default 2) so text locks sooner — a
            // smaller un-decoded tail to re-decode on stop (faster paste) and a
            // quicker-settling live display. Default silenceThreshold (0.3) keeps
            // speech onset decoding promptly; hallucinations are handled by the
            // SoundAnalysis VAD + phrase filter, not an aggressive energy VAD.
            requiredSegmentsForConfirmation: 1
        ) { [weak self] _, newState in
            // Runs in the streamer's actor context (off the main actor). Do the
            // heavy work here — drop no-speech / hallucination segments and build
            // the cleaned candidate string — so the main actor only assigns state
            // and publishes. (Whisper emits "Thank you." etc. on silence, so we
            // filter by noSpeechProb and known-phrase text, with the VAD able to
            // vouch for phrases that were really spoken.)
            let vadNow = vadHandle.detector
            let confirmed = newState.confirmedSegments.filter { Self.isSpeechSegment($0, vad: vadNow) }.map(\.text).joined(separator: " ")
            let unconfirmed = newState.unconfirmedSegments.filter { Self.isSpeechSegment($0, vad: vadNow) }.map(\.text).joined(separator: " ")
            let current = newState.currentText
            let isIdle = (current == Self.placeholder)
            var livePartial = isIdle ? "" : current
            if confirmed.isEmpty, Self.isLikelySilenceHallucination(livePartial) {
                livePartial = ""
            }
            let tail = livePartial.isEmpty ? unconfirmed : livePartial
            // Only clean when there's something to publish — publish() discards
            // the candidate while idle (pauses), so don't pay for it there.
            let candidate = isIdle ? "" : Self.clean([confirmed, tail].filter { !$0.isEmpty }.joined(separator: " "))
            let level = newState.bufferEnergy.suffix(8).max() ?? 0
            let confirmedEnd = newState.lastConfirmedSegmentEndSeconds
            let decoded = newState.lastBufferSize
            Task { @MainActor [weak self] in
                guard let self else { return }
                let confirmedGrew = confirmed != self.confirmedText && !confirmed.isEmpty
                self.confirmedText = confirmed
                self.tailText = tail
                if confirmedGrew { self.onConfirmedText?(confirmed) }
                self.lastConfirmedEnd = confirmedEnd
                self.lastDecodedSamples = decoded
                self.feedVAD()
                self.publish(candidate: candidate, isIdle: isIdle)
                self.updateLevel(level)
            }
        }

        self.streamer = streamer
        Log.info("Starting stream transcription (language=\(sessionLanguage ?? "auto"))")
        streamTask = Task { [weak self] in
            do {
                try await streamer.startStreamTranscription()
                Log.info("Stream transcription loop ended")
            } catch {
                Log.error("Stream transcription error: \(error.localizedDescription)")
                // Surface only failures of the CURRENT session: stop()/forceStop()
                // bump sessionToken before tearing the loop down, so teardown
                // errors and cancellations stay silent.
                guard let self, !(error is CancellationError), token == self.sessionToken else { return }
                self.onStreamError?(error)
            }
        }
    }

    /// Polls until the audio processor has delivered its first captured buffer,
    /// the session is superseded (cancel/Escape/stop bumps `sessionToken`), or a
    /// safety timeout elapses. Returns true if a buffer arrived, false on timeout
    /// or supersede. The caller uses a `false` on the VPIO path to self-heal by
    /// restarting on plain capture (a stale coreaudio VPIO aggregate can "start"
    /// cleanly yet deliver no frames). Fail-safe either way: a dead mic no longer
    /// hangs the "preparing" state forever.
    @discardableResult
    private func waitForFirstCapturedBuffer(token: Int) async -> Bool {
        let pollNs: UInt64 = 20_000_000          // 20ms
        let maxPolls = 100                        // ~2s safety backstop
        for _ in 0..<maxPolls {
            guard token == sessionToken else { return false }  // superseded → bail
            if !(whisperKit?.audioProcessor.audioSamples.isEmpty ?? true) {
                Log.info("Mic live — first buffer captured.")
                return true
            }
            try? await Task.sleep(nanoseconds: pollNs)
        }
        Log.info("Mic-warmup wait timed out (~2s) — no first buffer captured.")
        return false
    }

    /// Stops streaming and returns the cleaned final transcript.
    func stop() async -> String {
        sessionToken += 1   // supersede any start() still awaiting its model load
        // A Neural Engine copy that finished mid-session swaps in once this
        // session is fully done with the current copy (after the tail decode).
        defer { adoptNeuralEngineUpgradeIfIdle() }
        // Stop the stream BEFORE reading the audio: stopRecording() snapshots the
        // complete session audio the instant capture ends (`samplesAtStop`), so
        // the tail re-decode below includes the final buffers instead of missing
        // whatever arrived between an early read and the actual mic stop. The
        // snapshot is required — on the warm-idle path stopRecording() clears the
        // live buffers, so reading `audioSamples` after stop would find nothing.
        await streamer?.stopStreamTranscription()
        let samples = (whisperKit?.audioProcessor as? SelectableInputAudioProcessor)?.samplesAtStop
            ?? whisperKit?.audioProcessor.audioSamples
        let confirmedEnd = lastConfirmedEnd
        // A live mic delivers buffers continuously even in silence, so anything
        // below a fraction of a second of audio means the device never produced
        // sound (dead/contended mic) rather than the user simply staying quiet.
        lastSessionCapturedAudio = (samples?.count ?? 0) >= Int(Self.sampleRate * 0.25)
        streamTask?.cancel()
        streamTask = nil
        streamer = nil
        HUDLiveState.shared.audioLevel = 0
        voiceIsolationActive = false
        let suppress = vadSuppresses
        // A session that captured audio but was confidently classified as no-speech
        // (suppressed) usually means we recorded the wrong input — e.g. AirPods that
        // only heard music while you spoke into the built-in mic. Record it so the
        // controller can name the active device instead of dropping the text silently.
        lastSessionSuppressedNonSpeech = suppress
        // Keep this session's detector alive past clearVAD(): the tail re-decode
        // and the final hallucination backstop below still consult its recorded
        // speech windows.
        let sessionVAD = vad
        Log.info("stop() — VAD \(sessionVAD?.stats ?? "n/a"), suppress=\(suppress)")
        clearVAD()

        guard !suppress else { return "" }

        // Fast path: if the streaming loop already decoded essentially all the
        // captured audio (it caught up before you stopped), the streamed text is
        // complete — paste it instantly, no re-decode.
        var text = Self.clean([confirmedText, tailText].filter { !$0.isEmpty }.joined(separator: " "))
        let undecoded = max(0, (samples?.count ?? 0) - lastDecodedSamples)
        let needsTail = undecoded > Int(Self.sampleRate * 0.4)

        // Slow path (only when stopped mid-flow): re-decode just the un-confirmed
        // tail — audio after the last locked segment — and append it to the
        // confirmed prefix, so the last words aren't dropped.
        if needsTail, let whisperKit, let tokenizer = whisperKit.tokenizer, let samples {
            let start = max(0, min(Int(confirmedEnd * Float(Self.sampleRate)), samples.count))
            let tailAudio = Array(samples[start...])
            if tailAudio.count > Int(Self.sampleRate * 0.2) {
                // Always bias the tail with the vocabulary: this is a single
                // one-shot decode, so the prefill-cache cost that gates live
                // biasing doesn't apply here.
                let opts = decodeOptions(language: sessionLanguage, tokenizer: tokenizer, biasVocabulary: true)
                if let results = try? await whisperKit.transcribe(audioArray: tailAudio, decodeOptions: opts),
                   !results.isEmpty {
                    // Tail segments are timed from the tail's start — offset
                    // them back onto the session clock for the VAD check.
                    let tailOffset = Double(start) / Self.sampleRate
                    let tailWords = Self.clean(
                        results.flatMap { $0.segments }
                            .filter { Self.isSpeechSegment($0, vad: sessionVAD, timeOffset: tailOffset) }
                            .map(\.text).joined(separator: " ")
                    )
                    let prefix = Self.clean(confirmedText)
                    text = [prefix, tailWords].filter { !$0.isEmpty }.joined(separator: " ")
                }
            }
        }

        guard !text.isEmpty else { return "" }
        // Whole-text backstop, session-level: the joined text has no timestamps,
        // so if the entire transcript is a known silence phrase, keep it only
        // when the detector heard speech somewhere in the session. (Per-segment
        // filtering above already did the time-aligned check.)
        if Self.isLikelySilenceHallucination(text), sessionVAD?.everSpeech != true {
            return ""
        }
        return ReplacementEngine.apply(text, rules: AppSettings.shared.replacements)
    }

    /// Backstop teardown for non-stop() paths (errors, idle transitions): ensure
    /// no stream loop keeps running and the microphone is released. Safe to call
    /// when already idle (stopRecording is a no-op then).
    func forceStop() {
        sessionToken += 1   // supersede any start() still awaiting its model load
        streamTask?.cancel()
        streamTask = nil
        if let s = streamer {
            streamer = nil
            Task { await s.stopStreamTranscription() }
        }
        whisperKit?.audioProcessor.stopRecording()
        clearVAD()
        HUDLiveState.shared.audioLevel = 0
        voiceIsolationActive = false
    }

    private static let sampleRate: Double = 16_000

    /// Whisper's silence hallucinations — multilingual phrase + caption-credit
    /// matching lives in `HallucinationFilter`. Used per-segment and as a
    /// backstop when nothing was confirmed.
    private nonisolated static func isLikelySilenceHallucination(_ text: String) -> Bool {
        HallucinationFilter.isLikelySilenceHallucination(text)
    }

    /// A segment counts as speech only if it isn't flagged no-speech AND isn't a
    /// silence hallucination. Whisper often emits "Thank you." on silence with a
    /// *low* noSpeechProb (a confident hallucination), so the probability check
    /// alone misses it — the text has to be checked too. But a phrase match
    /// alone no longer condemns the segment: if the acoustic speech detector saw
    /// speech under the segment's time range, the phrase was really spoken —
    /// keep it. With no detector evidence (still loading, results lagging,
    /// genuine silence) the segment is dropped, exactly the old text-only
    /// behavior. `timeOffset` maps segment-relative times onto the session-audio
    /// clock (the stop() tail re-decode produces segments timed from the tail's
    /// start, not the session's).
    private nonisolated static func isSpeechSegment(
        _ seg: TranscriptionSegment,
        vad: SpeechActivityDetector?,
        timeOffset: Double = 0
    ) -> Bool {
        guard seg.noSpeechProb <= noSpeechThreshold else { return false }
        guard HallucinationFilter.isLikelySilenceHallucination(seg.text) else { return true }
        guard let vad else { return false }
        // Tight tolerance for a hallucination suspect. sawSpeech defaults to a 0.5s
        // pad on each side to forgive segment-edge timing slop — but for a suspect
        // that pad lets a PRECEDING real-speech window bridge into the silent tail
        // and vouch for a hallucinated trailing "Thank you." Require the detector to
        // have heard speech genuinely UNDER the suspect's own time range.
        return vad.sawSpeech(
            betweenSeconds: Double(seg.start) + timeOffset,
            and: Double(seg.end) + timeOffset,
            tolerance: 0.15
        )
    }

    /// Smooths the raw mic level so the meter glides instead of jittering.
    private func updateLevel(_ raw: Float) {
        let clamped = max(0, min(1, raw))
        let live = HUDLiveState.shared
        live.audioLevel = live.audioLevel * 0.6 + clamped * 0.4
    }

    /// True only when the detector ran long enough to be confident the session
    /// contained NO speech. Fail-open: unavailable detector, or too few results
    /// yet (short utterances), returns false — so real speech is never dropped.
    private var vadSuppresses: Bool {
        guard let vad else { return false }
        return vad.resultCount >= 3 && !vad.everSpeech
    }

    /// Builds the speech detector OFF the dictation-start path. Its init loads
    /// Apple's shared SoundAnalysis classifier, whose one-time Core ML/ANE compile
    /// can block — and can queue behind a large Whisper model's own ANE compile,
    /// freezing the start of dictation. The detector is best-effort
    /// instrumentation: `feedVAD` tolerates it arriving late and `vadSuppresses`
    /// fails open (never drops speech) until it's ready, so building it
    /// asynchronously is free and removes the stall.
    private func startVAD() {
        vadHandle.detector = nil
        vadSessionToken &+= 1
        let token = vadSessionToken
        Task.detached(priority: .utility) { [weak self] in
            let detector = SpeechActivityDetector()
            await self?.adoptVAD(detector, token: token)
        }
    }

    /// Adopts an asynchronously-built detector, unless the session changed or
    /// stopped while it was loading (token mismatch → discard).
    private func adoptVAD(_ detector: SpeechActivityDetector?, token: Int) {
        guard token == vadSessionToken else { return }
        vadHandle.detector = detector
    }

    /// Tears down the detector and invalidates any in-flight async build.
    private func clearVAD() {
        vadHandle.detector = nil
        vadSessionToken &+= 1
    }

    /// Feeds newly-captured mic samples to the speech detector.
    private func feedVAD() {
        guard let samples = whisperKit?.audioProcessor.audioSamples else { return }
        let n = samples.count
        if fedSamples < n {
            vad?.analyze(Array(samples[fedSamples..<n]))
            fedSamples = n
        } else if fedSamples > n {
            fedSamples = n  // buffer was purged/reset
        }
    }

    /// Publishes the (already-cleaned) candidate to the throttled HUD stream.
    private func publish(candidate: String, isIdle: Bool) {
        if vadSuppresses {
            // Confirmed silent session — keep "Listening…".
            lastShown = ""
            liveTextSubject.send("")
            return
        }
        // During pauses (isIdle) emit nothing — the HUD holds the last text.
        guard !isIdle else { return }
        // Suppress a transient backward truncation of the live tail: if the new
        // candidate is just a shorter PREFIX of what's already shown, the tail is
        // mid-redecode and will regrow — holding the longer text avoids the
        // backward "jump". Growth and genuine corrections (which diverge, not
        // truncate) still publish immediately, so responsiveness is unaffected.
        if !lastShown.isEmpty, lastShown.hasPrefix(candidate), candidate.count < lastShown.count {
            return
        }
        lastShown = candidate
        liveTextSubject.send(candidate)
    }

    /// Strips Whisper special tokens and non-speech annotations (e.g.
    /// `[BLANK_AUDIO]`, `(background noise)`, `*laughs*`, `♪`), then collapses
    /// whitespace — so only the dictated words remain. Runs on every streaming
    /// update, so the regexes are compiled once (statics below) rather than
    /// per-call.
    private nonisolated static func clean(_ text: String) -> String {
        var s = text
        for regex in nonSpeechRegexes {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        s = whitespaceRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static let nonSpeechRegexes: [NSRegularExpression] = [
        "<\\|[^|]*\\|>",          // Whisper special tokens, e.g. <|startoftranscript|>
        "\\[[^\\]]*\\]",          // square-bracket tags, e.g. [BLANK_AUDIO], [SILENCE], [Music]
        // parenthesized sound descriptions, e.g. (background noise), (upbeat music)
        "\\([^()]*(?:audio|silence|music|noise|applause|laughter|laughs|laughing|sound|wind|static|inaudible|blank|background|coughing|breathing|sighs|sighing|chuckles|sniff|beep|ringing|footsteps)[^()]*\\)",
        "\\*[^*]*\\*",            // asterisk actions, e.g. *laughs*
        "[♪♫🎵🎶]",               // musical notes
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private nonisolated static let whitespaceRegex = try! NSRegularExpression(pattern: "\\s+")
}
