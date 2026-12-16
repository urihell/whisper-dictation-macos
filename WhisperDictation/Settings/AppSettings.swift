import Foundation
import Combine
import CoreAudio

enum TriggerMode: String, CaseIterable, Identifiable {
    case toggle
    case pushToTalk

    var id: String { rawValue }

    var label: String {
        switch self {
        case .toggle: return "Toggle (press to start, press to stop)"
        case .pushToTalk: return "Push-to-talk (hold to speak)"
        }
    }
}

/// Which speech-to-text engine transcribes dictation.
/// - `whisper`: WhisperKit (Core ML Whisper). Every language, most accurate,
///   needs a one-time model download; the proven default.
/// - `apple`: Apple's SpeechAnalyzer (macOS 26+). Starts instantly, no model
///   download, lower power — but supports fewer languages. Sessions whose
///   language it can't handle fall back to Whisper automatically.
enum TranscriptionEngine: String, CaseIterable, Identifiable {
    case whisper
    case apple

    var id: String { rawValue }

    var label: String {
        switch self {
        case .whisper: return "Whisper — every language, most accurate"
        case .apple: return "Apple Speech — instant start, lower power"
        }
    }
}

/// Which compute units WhisperKit loads the model onto.
/// - `gpu`: Metal/GPU. Starts in seconds — the recommended default.
/// - `neuralEngine`: more power-efficient and can be faster for large models.
///   The first time a model loads on it, macOS does a one-time optimization
///   (the "optimizing" wait); the result is cached and reused on later launches.
enum ComputeBackend: String, CaseIterable, Identifiable {
    case gpu
    case neuralEngine

    var id: String { rawValue }

    var label: String {
        switch self {
        case .gpu: return "GPU — fast startup (recommended)"
        case .neuralEngine: return "Neural Engine — efficient, one-time optimize"
        }
    }
}

/// How long the microphone's Voice Processing engine stays warm after a dictation
/// so the next one starts instantly. Apple's voice processing has a ~800ms cold
/// start before any audio flows; keeping it warm skips that. Tradeoff: the macOS
/// mic-in-use indicator stays on during the warm window. Bluetooth mics don't use
/// voice processing and start instantly regardless, so this only affects the
/// built-in / wired mic.
enum MicWarmUp: String, CaseIterable, Identifiable {
    case off
    case sec15
    case sec30
    case min3
    case always

    var id: String { rawValue }

    /// Seconds to keep the mic warm after a session; nil = never release (always),
    /// 0 = release immediately (off).
    var window: TimeInterval? {
        switch self {
        case .off: return 0
        case .sec15: return 15
        case .sec30: return 30
        case .min3: return 180
        case .always: return nil
        }
    }

    var label: String {
        switch self {
        case .off: return "Off — release mic after each use"
        case .sec15: return "15 seconds"
        case .sec30: return "30 seconds (recommended)"
        case .min3: return "3 minutes"
        case .always: return "Always on — instant, mic stays active"
        }
    }
}

/// UserDefaults-backed preferences, observable for SwiftUI bindings.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    @Published var triggerMode: TriggerMode {
        didSet { defaults.set(triggerMode.rawValue, forKey: Keys.triggerMode) }
    }
    @Published var modelName: String {
        didSet { defaults.set(modelName, forKey: Keys.modelName) }
    }
    /// Speech-to-text engine (Whisper default; Apple Speech is macOS 26+ only
    /// and falls back to Whisper per-session for unsupported languages).
    @Published var transcriptionEngine: TranscriptionEngine {
        didSet { defaults.set(transcriptionEngine.rawValue, forKey: Keys.transcriptionEngine) }
    }
    /// Experimental: use Apple's dictation-tuned model (DictationTranscriber)
    /// instead of the general transcription model. May punctuate/segment
    /// dictation better; off by default until proven.
    @Published var appleDictationModel: Bool {
        didSet { defaults.set(appleDictationModel, forKey: Keys.appleDictationModel) }
    }
    /// Per-app overrides for insertion behavior (press Return, direct vs
    /// clipboard). Stored as JSON; empty by default so behavior is unchanged
    /// unless the user adds an app.
    @Published var appProfiles: [AppProfile] {
        didSet {
            defaults.set(try? JSONEncoder().encode(appProfiles), forKey: Keys.appProfiles)
        }
    }
    /// Per-model compute backend (model name → backend raw value). Each model
    /// defaults to GPU for fast, well-cached startup; the user can opt an
    /// individual model into the Neural Engine. Stored as raw strings so it
    /// round-trips cleanly through UserDefaults.
    @Published var computeBackends: [String: String] {
        didSet { defaults.set(computeBackends, forKey: Keys.computeBackends) }
    }

    /// The compute backend chosen for `model` (GPU if the user hasn't set one).
    func computeBackend(for model: String) -> ComputeBackend {
        ComputeBackend(rawValue: computeBackends[model] ?? "") ?? .gpu
    }

    /// Sets the compute backend for a single model.
    func setComputeBackend(_ backend: ComputeBackend, for model: String) {
        computeBackends[model] = backend.rawValue
    }
    @Published var restoreClipboard: Bool {
        didSet { defaults.set(restoreClipboard, forKey: Keys.restoreClipboard) }
    }
    /// Insert by synthesizing the characters directly rather than pasting via the
    /// clipboard. Keeps dictated text off the pasteboard entirely, so no clipboard
    /// manager can ever capture it. On by default; turn off to fall back to
    /// clipboard paste for apps that mishandle synthesized Unicode input.
    @Published var directTyping: Bool {
        didSet { defaults.set(directTyping, forKey: Keys.directTyping) }
    }
    /// Press Return after inserting, to submit chat boxes/search fields.
    @Published var pressReturnAfterInsert: Bool {
        didSet { defaults.set(pressReturnAfterInsert, forKey: Keys.pressReturn) }
    }
    /// Run on-device LLM cleanup (remove self-corrections + filler) before insert.
    @Published var cleanupEnabled: Bool {
        didSet { defaults.set(cleanupEnabled, forKey: Keys.cleanupEnabled) }
    }
    /// Convert spoken commands like "new line" / "new paragraph" into formatting.
    @Published var voiceCommandsEnabled: Bool {
        didSet { defaults.set(voiceCommandsEnabled, forKey: Keys.voiceCommands) }
    }
    /// Capitalize sentence starts (and standalone "i") in the final transcript.
    /// A cheap, always-fast formatting pass — no LLM. On by default.
    @Published var autoCapitalize: Bool {
        didSet { defaults.set(autoCapitalize, forKey: Keys.autoCapitalize) }
    }
    /// Play a subtle sound when dictation starts and stops. Off by default.
    @Published var soundCuesEnabled: Bool {
        didSet { defaults.set(soundCuesEnabled, forKey: Keys.soundCues) }
    }
    /// System sound name played when dictation starts ("None" = silent).
    @Published var startSound: String {
        didSet { defaults.set(startSound, forKey: Keys.startSound) }
    }
    /// System sound name played when dictation stops ("None" = silent).
    @Published var stopSound: String {
        didSet { defaults.set(stopSound, forKey: Keys.stopSound) }
    }
    /// ISO language code, or "auto" for detection.
    @Published var language: String {
        didSet { defaults.set(language, forKey: Keys.language) }
    }
    /// Persistent UID of the input device to capture from ("" = follow the
    /// system default). Stored as the Core Audio device UID, not the runtime
    /// `AudioDeviceID` — IDs change across reboots/replugs, so a persisted ID
    /// could silently point at a different microphone later.
    @Published var audioInputDeviceUID: String {
        didSet { defaults.set(audioInputDeviceUID, forKey: Keys.audioInputDeviceUID) }
    }
    /// How long the mic's voice-processing engine stays warm after a dictation so
    /// the next one starts instantly (built-in/wired mic only). Default 30 seconds
    /// — short enough to rarely overlap a later call (where VPIO's echo
    /// cancellation could interact with the call app's audio), long enough to keep
    /// rapid back-to-back dictations instant.
    @Published var micWarmUp: MicWarmUp {
        didSet { defaults.set(micWarmUp.rawValue, forKey: Keys.micWarmUp) }
    }
    /// When true, the trigger is a single key (intercepted globally) rather
    /// than a KeyboardShortcuts key combination.
    @Published var useSingleKey: Bool {
        didSet { defaults.set(useSingleKey, forKey: Keys.useSingleKey) }
    }
    /// Double-tap the trigger to start hands-free (latched) dictation.
    @Published var doubleTapEnabled: Bool {
        didSet { defaults.set(doubleTapEnabled, forKey: Keys.doubleTapEnabled) }
    }
    /// In double-tap mode, whether submitting (single tap / Enter) also presses
    /// Return to send. When false, it only inserts.
    @Published var submitSendsReturn: Bool {
        didSet { defaults.set(submitSendsReturn, forKey: Keys.submitSendsReturn) }
    }
    /// Virtual key code of the single-key trigger, or -1 if unset.
    @Published var singleKeyCode: Int {
        didSet { defaults.set(singleKeyCode, forKey: Keys.singleKeyCode) }
    }
    /// Human-readable label for the single-key trigger.
    @Published var singleKeyLabel: String {
        didSet { defaults.set(singleKeyLabel, forKey: Keys.singleKeyLabel) }
    }
    /// Key-combination mode only: a modifier-only shortcut (key codes, e.g.
    /// [61] = Right ⌥, [55, 58] = Left ⌘ + Left ⌥). When non-empty it replaces
    /// the KeyboardShortcuts combo. Empty = use the combo.
    @Published var modifierShortcut: [Int] {
        didSet { defaults.set(modifierShortcut, forKey: Keys.modifierShortcut) }
    }

    /// Custom vocabulary — terms seeded into the recognizer's prompt so names,
    /// jargon, and acronyms are transcribed correctly.
    @Published var vocabularyTerms: [String] {
        didSet { defaults.set(vocabularyTerms, forKey: Keys.vocabularyTerms) }
    }
    /// Feed the vocabulary into the decoder prompt. Off by default: it disables
    /// WhisperKit's prefill cache, which noticeably slows live transcription.
    @Published var vocabularyBiasing: Bool {
        didSet { defaults.set(vocabularyBiasing, forKey: Keys.vocabularyBiasing) }
    }
    /// Post-transcription replacements (heard text → corrected text).
    @Published var replacements: [String: String] {
        didSet { defaults.set(replacements, forKey: Keys.replacements) }
    }
    /// Show the welcome / how-to-launch window on app launch. On by default so
    /// first-time users (this is a menu-bar app with no Dock icon or window)
    /// learn where it lives and how to start dictating; they can disable it.
    @Published var showWelcomeOnLaunch: Bool {
        didSet { defaults.set(showWelcomeOnLaunch, forKey: Keys.showWelcomeOnLaunch) }
    }

    var forcedLanguageCode: String? {
        language == "auto" ? nil : language
    }

    private init() {
        triggerMode = TriggerMode(rawValue: defaults.string(forKey: Keys.triggerMode) ?? "") ?? .toggle
        modelName = defaults.string(forKey: Keys.modelName) ?? WhisperModelCatalog.defaultModelID
        transcriptionEngine = TranscriptionEngine(rawValue: defaults.string(forKey: Keys.transcriptionEngine) ?? "") ?? .whisper
        appleDictationModel = defaults.object(forKey: Keys.appleDictationModel) as? Bool ?? false
        appProfiles = (defaults.data(forKey: Keys.appProfiles))
            .flatMap { try? JSONDecoder().decode([AppProfile].self, from: $0) } ?? []
        computeBackends = (defaults.dictionary(forKey: Keys.computeBackends) as? [String: String]) ?? [:]
        restoreClipboard = defaults.object(forKey: Keys.restoreClipboard) as? Bool ?? true
        directTyping = defaults.object(forKey: Keys.directTyping) as? Bool ?? true
        pressReturnAfterInsert = defaults.object(forKey: Keys.pressReturn) as? Bool ?? false
        cleanupEnabled = defaults.object(forKey: Keys.cleanupEnabled) as? Bool ?? false
        voiceCommandsEnabled = defaults.object(forKey: Keys.voiceCommands) as? Bool ?? true
        autoCapitalize = defaults.object(forKey: Keys.autoCapitalize) as? Bool ?? true
        soundCuesEnabled = defaults.object(forKey: Keys.soundCues) as? Bool ?? false
        startSound = defaults.string(forKey: Keys.startSound) ?? "Pop"
        stopSound = defaults.string(forKey: Keys.stopSound) ?? "Bottle"
        language = defaults.string(forKey: Keys.language) ?? "auto"
        // Migrate the legacy runtime-ID setting (one-time, best-effort): if the
        // old device ID still resolves, keep the user's choice as a stable UID;
        // otherwise fall back to the system default.
        var deviceUID = defaults.string(forKey: Keys.audioInputDeviceUID) ?? ""
        let legacyDeviceID = defaults.integer(forKey: Keys.legacyAudioInputDeviceID)
        if legacyDeviceID > 0 {
            if deviceUID.isEmpty,
               let migrated = SelectableInputAudioProcessor.deviceUID(for: AudioDeviceID(legacyDeviceID)) {
                deviceUID = migrated
                defaults.set(migrated, forKey: Keys.audioInputDeviceUID)
            }
            defaults.removeObject(forKey: Keys.legacyAudioInputDeviceID)
        }
        audioInputDeviceUID = deviceUID
        micWarmUp = MicWarmUp(rawValue: defaults.string(forKey: Keys.micWarmUp) ?? "") ?? .sec30
        useSingleKey = defaults.object(forKey: Keys.useSingleKey) as? Bool ?? false
        doubleTapEnabled = defaults.object(forKey: Keys.doubleTapEnabled) as? Bool ?? false
        submitSendsReturn = defaults.object(forKey: Keys.submitSendsReturn) as? Bool ?? true
        singleKeyCode = defaults.object(forKey: Keys.singleKeyCode) as? Int ?? -1
        singleKeyLabel = defaults.string(forKey: Keys.singleKeyLabel) ?? ""
        modifierShortcut = (defaults.array(forKey: Keys.modifierShortcut) as? [Int]) ?? []
        vocabularyTerms = defaults.stringArray(forKey: Keys.vocabularyTerms) ?? []
        vocabularyBiasing = defaults.object(forKey: Keys.vocabularyBiasing) as? Bool ?? false
        replacements = (defaults.dictionary(forKey: Keys.replacements) as? [String: String]) ?? [:]
        showWelcomeOnLaunch = defaults.object(forKey: Keys.showWelcomeOnLaunch) as? Bool ?? true
    }

    private enum Keys {
        static let triggerMode = "triggerMode"
        static let modelName = "modelName"
        static let transcriptionEngine = "transcriptionEngine"
        static let appleDictationModel = "appleDictationModel"
        static let appProfiles = "appProfiles"
        static let computeBackends = "computeBackends"
        static let restoreClipboard = "restoreClipboard"
        static let directTyping = "directTyping"
        static let pressReturn = "pressReturnAfterInsert"
        static let cleanupEnabled = "cleanupEnabled"
        static let voiceCommands = "voiceCommandsEnabled"
        static let autoCapitalize = "autoCapitalize"
        static let soundCues = "soundCuesEnabled"
        static let startSound = "startSound"
        static let stopSound = "stopSound"
        static let language = "language"
        static let audioInputDeviceUID = "audioInputDeviceUID"
        /// Pre-UID storage of the runtime AudioDeviceID; read once for migration.
        static let legacyAudioInputDeviceID = "audioInputDeviceID"
        static let micWarmUp = "micWarmUp"
        static let useSingleKey = "useSingleKey"
        static let doubleTapEnabled = "doubleTapEnabled"
        static let submitSendsReturn = "submitSendsReturn"
        static let singleKeyCode = "singleKeyCode"
        static let singleKeyLabel = "singleKeyLabel"
        static let modifierShortcut = "modifierShortcut"
        static let vocabularyTerms = "vocabularyTerms"
        static let vocabularyBiasing = "vocabularyBiasing"
        static let replacements = "replacements"
        static let showWelcomeOnLaunch = "showWelcomeOnLaunch"
    }
}
