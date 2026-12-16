import SwiftUI
import AppKit
import KeyboardShortcuts
import LaunchAtLogin
import UniformTypeIdentifiers
import WhisperKit

extension Notification.Name {
    /// Posted by the menu's "Settings…" action on every access: the window is
    /// raised to the front and the tab selection resets to General.
    static let settingsAccessed = Notification.Name("com.udabby.WhisperDictation.settingsAccessed")
}

struct SettingsView: View {
    /// An input device row for the picker, identified by its persistent Core
    /// Audio UID (stable across reboots, unlike the runtime `AudioDeviceID`).
    /// Provided by `SelectableInputAudioProcessor.connectedInputDevices()`, which
    /// copies UID + name into owned Swift values (no dangling CoreAudio refs).
    private typealias AudioInputDevice = SelectableInputAudioProcessor.InputDevice

    private enum Tab: Hashable {
        case general, model, audio, shortcut, dictionary, apps
    }

    @StateObject private var settings = AppSettings.shared
    @ObservedObject private var transcriber = DictationController.shared.transcriber
    @State private var selectedTab: Tab = .general
    @State private var models: [String] = []
    @State private var audioDevices: [AudioInputDevice] = []
    @State private var showDeleteError = false
    @State private var deleteError: String?
    @State private var newTerm = ""
    @State private var newWrong = ""
    @State private var newRight = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            TabView(selection: $selectedTab) {
                general
                    .tabItem { Label("General", systemImage: "gearshape") }
                    .tag(Tab.general)
                model
                    .tabItem { Label("Model", systemImage: "brain") }
                    .tag(Tab.model)
                audio
                    .tabItem { Label("Audio", systemImage: "mic") }
                    .tag(Tab.audio)
                shortcut
                    .tabItem { Label("Shortcut", systemImage: "keyboard") }
                    .tag(Tab.shortcut)
                dictionary
                    .tabItem { Label("Dictionary", systemImage: "character.book.closed") }
                    .tag(Tab.dictionary)
                apps
                    .tabItem { Label("Apps", systemImage: "square.grid.2x2") }
                    .tag(Tab.apps)
            }
            .formStyle(.grouped)
            .tint(.brand)
        }
        .frame(width: 480)
        // This is a menu-bar-only (LSUIElement) app, so it isn't active by
        // default. Without activating, the Settings window can't become key and
        // the shortcut recorder never receives keystrokes.
        .onAppear {
            NSApp.activate(ignoringOtherApps: true)
            selectedTab = .general
        }
        // Every menu access lands on the first tab — even when the window was
        // already open on another tab in the background (onAppear won't re-fire
        // then; the menu's Settings action posts this instead).
        .onReceive(NotificationCenter.default.publisher(for: .settingsAccessed)) { _ in
            selectedTab = .general
        }
        // Pre-download Apple Speech assets the moment the engine/language/model
        // choice makes them relevant, so the first dictation doesn't pay the
        // download at start.
        .onChange(of: settings.transcriptionEngine) {
            preinstallAppleAssetsIfNeeded()
            // Switching to Apple: a warm Whisper mic would otherwise stay on
            // (and capture in parallel) until its window expires.
            if settings.transcriptionEngine == .apple {
                DictationController.shared.releaseWarmMicNow()
            }
        }
        .onChange(of: settings.language) { preinstallAppleAssetsIfNeeded() }
        .onChange(of: settings.appleDictationModel) { preinstallAppleAssetsIfNeeded() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 1) {
                Text("Whisper Dictation").font(.headline)
                Text("Version \(Self.appVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 4)
    }

    private static var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "—"
    }

    /// "m:ss" elapsed between two dates, for the optimize timer.
    private static func elapsed(_ from: Date, to now: Date) -> String {
        let total = Int(max(0, now.timeIntervalSince(from)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private var general: some View {
        Form {
            Picker("Trigger mode", selection: $settings.triggerMode) {
                ForEach(TriggerMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.radioGroup)

            VStack(alignment: .leading, spacing: 2) {
                Toggle("Type text directly (don't use the clipboard)", isOn: $settings.directTyping)
                Text("Most private: dictated text is typed straight into the app and never touches the clipboard, so no clipboard manager can record it. Turn off only if a particular app mishandles the typed text — then it falls back to clipboard paste.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !settings.directTyping {
                Toggle("Restore clipboard after inserting", isOn: $settings.restoreClipboard)
            }

            Toggle("Press Return after inserting (submit)", isOn: $settings.pressReturnAfterInsert)

            VStack(alignment: .leading, spacing: 2) {
                Toggle("Voice formatting commands", isOn: $settings.voiceCommandsEnabled)
                Text("Say “new line”, “new paragraph”, “comma”, “period”, “question mark”, “colon”, etc. to insert formatting instead of typing the words. Like system dictation, punctuation words are always interpreted (e.g. “period” → “.”), so turn this off if you don’t want that.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 2) {
                Toggle("Auto-capitalize sentences", isOn: $settings.autoCapitalize)
                Text("Capitalizes the first letter of each sentence and line, plus the standalone “i” in English. Fast and on-device — no model needed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 2) {
                Toggle("Play a sound when dictation starts and stops", isOn: $settings.soundCuesEnabled)
                Text("A subtle cue so you know it’s listening (and when it stops) without looking at the screen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if settings.soundCuesEnabled {
                    soundPicker("Start sound", selection: $settings.startSound)
                    soundPicker("Stop sound", selection: $settings.stopSound)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Toggle("Clean up speech (remove self-corrections & filler)", isOn: $settings.cleanupEnabled)
                    .disabled(!SpeechCleaner.isAvailable)
                if let reason = SpeechCleaner.unavailableReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Uses Apple's on-device model — fully private. Long dictations are cleaned in the background while you speak, so only the last sentence or two finishes after you stop; very short dictations skip cleanup and insert instantly.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            LaunchAtLogin.Toggle("Launch at login")

            Picker("Language", selection: $settings.language) {
                Text("Auto-detect").tag("auto")
                Text("English").tag("en")
                Text("Spanish").tag("es")
                Text("Hebrew").tag("he")
                Text("French").tag("fr")
                Text("German").tag("de")
                Text("Portuguese").tag("pt")
                Text("Mandarin").tag("zh")
            }

            Section("Backup") {
                HStack {
                    Button("Export Settings…", action: exportSettings)
                    Button("Import Settings…", action: importSettings)
                }
                Text("Moves everything — vocabulary, replacements, per-app profiles, all preferences — to another Mac via a JSON file. Machine-specific microphone identities stay out; the key-combo shortcut must be re-recorded (a single-key trigger transfers).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
    }

    private func exportSettings() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "WhisperDictation Settings.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try SettingsPorter.exportData().write(to: url)
            OverlayController.shared.toast("✓ Settings exported")
        } catch {
            Log.error("Settings export failed: \(error.localizedDescription)")
            OverlayController.shared.toast("⚠️ Couldn't export settings")
        }
    }

    private func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url) else { return }
        do {
            try SettingsPorter.apply(data)
            // Imported settings can change the trigger, warm-up policy, and
            // engine/model — rewire the pieces that don't watch settings live.
            HotkeyManager.shared.reconfigure()
            DictationController.shared.warmUpSettingChanged()
            DictationController.shared.preloadModel()
            preinstallAppleAssetsIfNeeded()
            OverlayController.shared.toast("✓ Settings imported")
        } catch {
            Log.error("Settings import failed: \(error.localizedDescription)")
            OverlayController.shared.toast("⚠️ Couldn't import — not a valid settings file")
        }
    }

    /// Per-app overrides tab: one section per configured app, each field
    /// tri-state so an untouched field follows the global setting.
    private var apps: some View {
        Form {
            ForEach($settings.appProfiles) { $profile in
                Section {
                    Picker("Language", selection: $profile.language) {
                        Text("Use global setting").tag(String?.none)
                        Text("Auto-detect").tag(String?.some("auto"))
                        Text("English").tag(String?.some("en"))
                        Text("Spanish").tag(String?.some("es"))
                        Text("Hebrew").tag(String?.some("he"))
                        Text("French").tag(String?.some("fr"))
                        Text("German").tag(String?.some("de"))
                        Text("Portuguese").tag(String?.some("pt"))
                        Text("Mandarin").tag(String?.some("zh"))
                    }
                    Picker("Press Return after inserting", selection: $profile.pressReturn) {
                        Text("Use global setting").tag(Bool?.none)
                        Text("Always").tag(Bool?.some(true))
                        Text("Never").tag(Bool?.some(false))
                    }
                    Picker("Insertion method", selection: $profile.useClipboard) {
                        Text("Use global setting").tag(Bool?.none)
                        Text("Direct typing").tag(Bool?.some(false))
                        Text("Clipboard paste").tag(Bool?.some(true))
                    }
                    Picker("Microphone", selection: $profile.inputDeviceUID) {
                        Text("Use global setting").tag(String?.none)
                        Text("System Default").tag(String?.some(""))
                        ForEach(audioDevices) { device in
                            Text(device.name).tag(String?.some(device.id))
                        }
                        // Keep a saved-but-disconnected device selected
                        // (sessions fall back to the system default until it
                        // returns) rather than silently resetting it.
                        if let uid = profile.inputDeviceUID, !uid.isEmpty,
                           !audioDevices.contains(where: { $0.id == uid }) {
                            Text("Saved device (not connected)").tag(String?.some(uid))
                        }
                    }
                } header: {
                    HStack {
                        Text(profile.name)
                        Spacer()
                        Button(role: .destructive) {
                            settings.appProfiles.removeAll { $0.bundleID == profile.bundleID }
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                    }
                }
            }

            Section {
                Button("Add App…", action: addAppProfile)
                Text("Override behavior for specific apps, matched against the app being dictated into — e.g. always press Return in Slack, clipboard paste for an app that drops synthesized typing, or Hebrew in WhatsApp while everything else stays English. The language override also picks the engine (fixed language + Apple Speech = fast path). Anything not overridden follows the global settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
        // The Microphone pickers need the device list too — without this it
        // only loads when the Audio tab appears, leaving these pickers empty.
        .onAppear(perform: reloadAudioDevices)
    }

    private var model: some View {
        Form {
            if #available(macOS 26.0, *) {
                Section {
                    Picker("Engine", selection: $settings.transcriptionEngine) {
                        ForEach(TranscriptionEngine.allCases) { engine in
                            Text(engine.label).tag(engine)
                        }
                    }
                    Text("Apple Speech starts instantly with no model download and uses less power, but needs a specific language: set one in General → Language. With Auto-detect, Whisper is used (only it can identify the language as you speak); unsupported languages also fall back to Whisper automatically. The Whisper settings below apply whenever Whisper is used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if settings.transcriptionEngine == .apple {
                        Toggle("Use dictation-tuned model (experimental)", isOn: $settings.appleDictationModel)
                        Text("Apple ships a second model tuned for dictation rather than long-form transcription — it may punctuate and segment better. Try it and compare.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Picker("Whisper model", selection: $settings.modelName) {
                ForEach(WhisperModelCatalog.pickerModels(selected: settings.modelName)) { model in
                    Text(model.pickerLabel).tag(model.id)
                }
            }
            .onChange(of: settings.modelName) {
                // Load the new model in the background; keep using the current
                // one until it's ready (large models take minutes to compile).
                DictationController.shared.transcriber.requestModel(settings.modelName)
            }

            // Flags a selection that is superseded, or an English-only model
            // paired with Auto-detect, a non-English language, or a non-English
            // per-app profile — the ways the picker can hold a technically
            // valid but wrong choice.
            if let advice = WhisperModelCatalog.advisory(
                for: settings.modelName,
                languageCode: settings.forcedLanguageCode,
                profileLanguages: settings.appProfiles.compactMap(\.language)
            ) {
                Label(advice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let loading = transcriber.loadingModel {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(loadStatus(for: loading))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { transcriber.cancelModelLoad() }
                            .controlSize(.small)
                    }
                    if let progress = transcriber.loadProgress {
                        // Download phase: real, determinate progress.
                        ProgressView(value: progress)
                    } else if let since = transcriber.optimizingSince {
                        // Optimize (Core ML/ANE compile) phase: no percentage is
                        // available, so show an indeterminate bar plus a live
                        // elapsed timer so it's clearly still working.
                        ProgressView().progressViewStyle(.linear)
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text("Elapsed \(Self.elapsed(since, to: context.date))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    } else {
                        // Preparing (e.g. tokenizer/setup before progress is known).
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            if let upgrading = transcriber.neuralEngineUpgradeModel,
               let since = transcriber.neuralEngineUpgradeSince {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Optimizing \(DictationController.friendlyModelName(upgrading)) for the Neural Engine in the background — dictation uses the GPU until it's ready. This repeats after app updates.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("Elapsed \(Self.elapsed(since, to: context.date))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }

            Text("Models download on first use and are cached on-device. Larger models are more accurate but slower and use more memory. The first load of a large model can take a few minutes to compile (one-time); you can keep dictating with the current model meanwhile. For non-English (e.g. Hebrew), use Large v3 Turbo or larger — and set a specific Language below rather than Auto-detect.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Section("Downloaded models") {
                if models.isEmpty {
                    Text("None downloaded yet.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(models, id: \.self) { name in
                    HStack(spacing: 8) {
                        Text(DictationController.friendlyModelName(name))
                        if name == transcriber.loadedModel {
                            Text("Active").font(.caption2).foregroundStyle(.green)
                        }
                        Spacer()
                        computePicker(for: name)
                        Text(ModelManager.sizeString(of: name))
                            .font(.caption).foregroundStyle(.secondary)
                        Button(role: .destructive) {
                            delete(name)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(name == transcriber.loadedModel
                                  || name == transcriber.loadingModel
                                  || models.count <= 1)
                        .help(deleteHelp(for: name))
                    }
                }
                Text("Compute is set per model. GPU starts in seconds and is the recommended default. The Neural Engine is more power-efficient and can be faster on large models; the first time a model loads on it, macOS runs a one-time optimization (the “optimizing” wait), then caches it so later launches are fast. Changing the active model's backend reloads it.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
        .onAppear(perform: reloadModels)
        .onChange(of: transcriber.loadedModel) { reloadModels() }
        .onChange(of: transcriber.loadingModel) { reloadModels() }
        .alert("Couldn't delete model", isPresented: $showDeleteError, presenting: deleteError) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
    }

    private func reloadModels() {
        models = ModelManager.downloadedModels()
    }

    private var audio: some View {
        Form {
            Picker("Input device", selection: $settings.audioInputDeviceUID) {
                Text("System Default").tag("")
                ForEach(audioDevices) { device in
                    Text(device.name).tag(device.id)
                }
                // A saved device that isn't connected right now stays selected
                // (sessions fall back to the system default until it returns)
                // rather than being silently reset.
                if !settings.audioInputDeviceUID.isEmpty,
                   !audioDevices.contains(where: { $0.id == settings.audioInputDeviceUID }) {
                    Text("Saved device (not connected)").tag(settings.audioInputDeviceUID)
                }
            }

            Text("Choose which microphone captures your voice. “System Default” follows whatever macOS is set to. A change takes effect on your next dictation.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button("Refresh devices") { reloadAudioDevices() }
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 2) {
                Label("Noise reduction is automatic", systemImage: "wand.and.stars")
                    .font(.callout)
                Text("Whisper Dictation now picks the best path for your mic automatically. For the built-in or a wired mic, it runs Apple’s on-device voice processing so your macOS microphone mode (Control Center → Mic Mode → “Voice Isolation”) applies. For Bluetooth headsets like AirPods — which already isolate your voice in hardware — it stays out of the way to avoid double-processing that hurts pickup. No setting to manage.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker("Microphone warm-up", selection: $settings.micWarmUp) {
                ForEach(MicWarmUp.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .onChange(of: settings.micWarmUp) {
                // Apply the new window to an already-warm mic immediately (e.g.
                // Always on → 30s should arm a release now, not wait for the next
                // dictation; Off should release right away).
                DictationController.shared.warmUpSettingChanged()
            }
            Text("Apple’s voice processing takes about a second to start before any audio is captured, so the first word can be clipped if you speak the instant you press. Keeping the mic warm after a dictation skips that delay on your next one. The tradeoff: the macOS microphone-in-use indicator stays on during the warm window. Built-in / wired mic only — Bluetooth headsets start instantly regardless.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .onAppear(perform: reloadAudioDevices)
    }

    private func reloadAudioDevices() {
        // Enumerate off the current layout/appearance pass. reloadAudioDevices is
        // driven by `.onAppear`, which SwiftUI runs DURING NSHostingView.layout();
        // mutating @State synchronously there re-enters the view update and crashed
        // (objc_retain on a freed object) when the warm VPIO engine's transient
        // aggregate device churned mid-enumeration. Hopping to the next main-actor
        // turn lets layout finish first, and connectedInputDevices() returns only
        // owned Swift values, so nothing dangles.
        Task { @MainActor in
            audioDevices = SelectableInputAudioProcessor.connectedInputDevices()
        }
    }

    /// Per-model GPU/Neural-Engine selector. Stores the choice for that model and,
    /// if it's the active one, reloads it so the new backend takes effect.
    private func computePicker(for name: String) -> some View {
        Picker("", selection: Binding(
            get: { settings.computeBackend(for: name) },
            set: { backend in
                guard backend != settings.computeBackend(for: name) else { return }
                settings.setComputeBackend(backend, for: name)
                if name == transcriber.loadedModel {
                    transcriber.reloadActiveModel()
                }
            }
        )) {
            Text("GPU").tag(ComputeBackend.gpu)
            Text("Neural Engine").tag(ComputeBackend.neuralEngine)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }

    private func loadStatus(for model: String) -> String {
        let name = DictationController.friendlyModelName(model)
        if let p = transcriber.loadProgress {
            return "Downloading \(name)… \(Int((p * 100).rounded()))%"
        }
        return "Optimizing \(name) for your Mac (first run) — current model stays active until it’s ready."
    }

    private func delete(_ name: String) {
        do {
            try transcriber.deleteModel(name)
            reloadModels()
        } catch {
            deleteError = error.localizedDescription
            showDeleteError = true
        }
    }

    private func deleteHelp(for name: String) -> String {
        if name == transcriber.loadedModel { return "Active model — switch away to delete." }
        if name == transcriber.loadingModel { return "Loading — cancel first." }
        if models.count <= 1 { return "Keep at least one model." }
        return "Delete this model from disk."
    }

    private var shortcut: some View {
        Form {
            Picker("Trigger style", selection: $settings.useSingleKey) {
                Text("Key combination").tag(false)
                Text("Single key").tag(true)
            }
            .pickerStyle(.radioGroup)
            .onChange(of: settings.useSingleKey) { HotkeyManager.shared.reconfigure() }

            if settings.useSingleKey {
                LabeledContent("Dictation key:") {
                    SingleKeyRecorder(settings: settings)
                }
                Text("Press any single key. ⚠️ While set, that key is captured system-wide and won't type its character anywhere — pick a key you don't otherwise need (a function key is safest).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                LabeledContent("Dictation hotkey:") {
                    ShortcutRecorder(settings: settings)
                }
                Text("Press a key combination (like ⌥/), or tap modifiers alone — Right ⌥ by itself, or ⌘⌥ together. A modifier-only shortcut fires only when nothing else is pressed with it, so ⌥ and ⌘ keep working normally in other shortcuts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("Require double-tap to start", isOn: $settings.doubleTapEnabled)

            if settings.doubleTapEnabled {
                Toggle("Submit also presses Return (send)", isOn: $settings.submitSendsReturn)
                Text("Double-tap to start dictation; a single tap — or the Return key — submits (stops and inserts). When the option above is on, submitting also presses Return to send.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Single press works: in toggle mode press once to start and again to stop; in push-to-talk hold the trigger while you speak.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
    }

    private var dictionary: some View {
        Form {
            Section("Vocabulary") {
                HStack {
                    TextField("Add a word, name, or acronym…", text: $newTerm)
                        .onSubmit(addTerm)
                    Button("Add", action: addTerm)
                        .disabled(newTerm.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ForEach(settings.vocabularyTerms, id: \.self) { term in
                    HStack {
                        Text(term)
                        Spacer()
                        Button(role: .destructive) {
                            settings.vocabularyTerms.removeAll { $0 == term }
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                    }
                }
                Toggle("Also bias the live preview", isOn: $settings.vocabularyBiasing)
                Text("These terms are always fed to the final recognition pass — free, so names come out right in the inserted text. Turn this on to bias the live preview too (strong nudge, not a guarantee). ⚠️ Slows live transcription — it disables a speed optimization. Replacements below work regardless and cost nothing.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Replacements") {
                HStack {
                    TextField("Heard…", text: $newWrong)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField("Replace with…", text: $newRight)
                        .onSubmit(addReplacement)
                    Button("Add", action: addReplacement)
                        .disabled(newWrong.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ForEach(settings.replacements.sorted { $0.key.lowercased() < $1.key.lowercased() }, id: \.key) { pair in
                    HStack {
                        Text(pair.key)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text(pair.value)
                        Spacer()
                        Button(role: .destructive) {
                            settings.replacements[pair.key] = nil
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                    }
                }
                Text("Applied after transcription, case-insensitive (e.g. “sales force” → “Salesforce”).")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
    }

    /// A sound dropdown with a preview button; picking a new sound auditions it.
    private func soundPicker(_ label: String, selection: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Picker(label, selection: selection) {
                Text("None").tag(SoundFeedback.none)
                Divider()
                ForEach(SoundFeedback.available, id: \.self) { Text($0).tag($0) }
            }
            .onChange(of: selection.wrappedValue) { SoundFeedback.preview(selection.wrappedValue) }
            Button {
                SoundFeedback.preview(selection.wrappedValue)
            } label: {
                Image(systemName: "play.circle")
            }
            .buttonStyle(.borderless)
            .disabled(selection.wrappedValue == SoundFeedback.none)
            .help("Preview")
        }
    }

    private func preinstallAppleAssetsIfNeeded() {
        if #available(macOS 26.0, *), settings.transcriptionEngine == .apple {
            AppleSpeechEngine.preinstallAssets(languageCode: settings.forcedLanguageCode)
        }
    }

    /// Adds a per-app override by picking a .app bundle (reads its bundle id).
    private func addAppProfile() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose an app to override insertion behavior for"
        guard panel.runModal() == .OK,
              let url = panel.url,
              let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
        guard !settings.appProfiles.contains(where: {
            $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame
        }) else { return }
        settings.appProfiles.append(AppProfile(
            bundleID: bundleID,
            name: url.deletingPathExtension().lastPathComponent,
            pressReturn: nil,
            useClipboard: nil,
            language: nil,
            inputDeviceUID: nil
        ))
    }

    private func addTerm() {
        let term = newTerm.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty, !settings.vocabularyTerms.contains(term) else { return }
        settings.vocabularyTerms.append(term)
        newTerm = ""
    }

    private func addReplacement() {
        let wrong = newWrong.trimmingCharacters(in: .whitespaces)
        let right = newRight.trimmingCharacters(in: .whitespaces)
        guard !wrong.isEmpty else { return }
        settings.replacements[wrong] = right
        newWrong = ""
        newRight = ""
    }
}
