import SwiftUI

/// The content of the floating overlay shown while dictating.
///
/// Two layouts, chosen by OS version:
///
/// * macOS 26+ — Apple's Liquid Glass. The HUD is composed as separate glass
///   elements (indicator puck, transcript bar, badge pucks) inside a
///   `GlassEffectContainer`, which is what actually reads as the new design
///   language. Simply swapping `.ultraThinMaterial` for `.glassEffect` on the
///   old single slab is authentic but near-invisible in practice: regular glass
///   is much more transparent than ultraThin material, so over the fairly flat
///   backgrounds a dictation HUD usually sits on, the change doesn't register.
/// * macOS 14–25 — the original material card, unchanged.
///
/// BOTH layouts must produce the SAME fitting size (568 x 148). The panel is
/// built once and `setContentSize(hosting.fittingSize)` is called only at
/// creation (see OverlayController.makePanel), and the view graph is cached for
/// the app's lifetime — so a layout whose size depends on which badges happen
/// to be visible would be clipped the moment one appeared mid-session.
struct DictationHUD: View {
    @ObservedObject var transcriber: StreamingTranscriber
    @ObservedObject var controller: DictationController
    /// High-rate state (live transcript, mic level, streaming cleanup). This
    /// HUD is the ONLY observer — its panel/hosting view live for the app's
    /// lifetime, so rapid updates never overlap a view-graph teardown.
    @ObservedObject private var live = HUDLiveState.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var caretOpacity: Double = 1
    @Namespace private var glassNamespace

    /// Fixed geometry shared by both layouts, so the cached panel's content
    /// size stays correct no matter which badges are showing.
    private static let cardWidth: CGFloat = 520
    private static let textHeight: CGFloat = 72   // ~4 lines; longer text scrolls
    private static let puck: CGFloat = 52         // indicator / badge glass circles

    var body: some View {
        layout
            // Transparent margin so the card's own shadow isn't clipped by the
            // (shadowless, clear) window edge — see OverlayController.makePanel.
            .padding(24)
    }

    @ViewBuilder
    private var layout: some View {
        if #available(macOS 26.0, *) {
            glassLayout
        } else {
            legacyLayout
        }
    }

    // MARK: - Liquid Glass (macOS 26+)

    @available(macOS 26.0, *)
    private var glassLayout: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                puck { indicator }
                    .glassEffectID("indicator", in: glassNamespace)

                transcript
                    .frame(height: Self.textHeight)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .glassEffectID("transcript", in: glassNamespace)

                // Badges become their own floating pucks. The transcript bar
                // takes the remaining width, so the overall 520pt footprint is
                // unchanged whether or not a badge is present.
                if controller.sessionEngineKind == .apple {
                    puck { engineSymbol }
                        .glassEffectID("engine", in: glassNamespace)
                }
                if transcriber.voiceIsolationActive {
                    puck { isolationSymbol }
                        .glassEffectID("isolation", in: glassNamespace)
                }
            }
            .frame(width: Self.cardWidth)
        }
    }

    /// A circular glass element sized so a row of them lines up with the bar.
    @available(macOS 26.0, *)
    private func puck<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(width: 30, height: 30)
            .padding((Self.puck - 30) / 2)
            .glassEffect(.regular, in: Circle())
    }

    // MARK: - Material card (macOS 14–25)

    private var legacyLayout: some View {
        HStack(alignment: .top, spacing: 12) {
            indicator
                .frame(width: 24, height: 24)
                .padding(.top, 1)

            transcript.frame(height: Self.textHeight)

            if controller.sessionEngineKind == .apple {
                engineSymbol.padding(.top, 3)
            }
            if transcriber.voiceIsolationActive {
                isolationSymbol.padding(.top, 2)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: Self.cardWidth)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
    }

    // MARK: - Shared pieces

    private static let textAnchor = "hud-text"

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                Text(hudText)
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(Self.textAnchor)
                    .onAppear {
                        guard !reduceMotion else { return }
                        withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                            caretOpacity = 0.4   // never fades to near-invisible
                        }
                    }
            }
            .onChange(of: displayText) {
                // Pin to the bottom as dictation grows. Instant (no animation):
                // an animated scroll re-firing on every ~8/sec update stacked
                // into a continuous vertical shimmer once text filled the box.
                proxy.scrollTo(Self.textAnchor, anchor: .bottom)
            }
        }
    }

    /// Passive indicator that this session runs on the Apple Speech engine —
    /// its absence means Whisper (default, or the automatic language fallback),
    /// so a silent fallback is visible at a glance.
    private var engineSymbol: some View {
        Image(systemName: "apple.logo")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .help("Apple Speech engine for this session")
            .accessibilityLabel("Apple Speech engine for this session")
    }

    /// Passive indicator that this session is capturing with noise reduction on.
    /// Read-only — the HUD is a non-activating panel that must never take focus or
    /// clicks, so this only reports state; the toggle lives in the menu/Settings.
    private var isolationSymbol: some View {
        Image(systemName: "waveform.badge.mic")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Color.brand)
            .help("Voice Isolation on for this mic")
            .accessibilityLabel("Voice Isolation on for this mic")
    }

    @ViewBuilder
    private var indicator: some View {
        switch controller.state {
        case .preparing:
            ProgressView()
                .controlSize(.small)
        case .cleaning:
            Image(systemName: "sparkles")
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                .foregroundStyle(Color.brand)
        case .transcribing, .inserting:
            Image(systemName: "waveform")
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                .foregroundStyle(Color.brand)
        default:
            LevelMeter(level: CGFloat(live.audioLevel), reduceMotion: reduceMotion)
        }
    }

    /// A blinking caret follows the live transcript while recording — signals
    /// "still listening / more coming" and that this text will be typed.
    private var showsCaret: Bool {
        controller.state == .recording && !live.liveText.isEmpty
    }

    /// The HUD text, with a brand-tinted caret appended while recording.
    private var hudText: AttributedString {
        var text = AttributedString(displayText)
        if showsCaret {
            var caret = AttributedString("▍")   // chunky bar — reads as a cursor
            // .primary matches the text: brightest in both themes (white on dark,
            // black on light) and adapts automatically — unlike a fixed color.
            caret.foregroundColor = .primary.opacity(reduceMotion ? 1 : caretOpacity)
            text += caret
        }
        return text
    }

    private var displayText: String {
        switch controller.state {
        case .preparing:
            if let p = transcriber.loadProgress {
                return "Downloading model… \(Int((p * 100).rounded()))%"
            }
            return transcriber.isModelLoading ? "Optimizing model… (first run)" : "Starting…"
        case .cleaning:
            // Streamed cleaned text as the model generates it; placeholder
            // only until the first tokens land.
            if let partial = live.cleaningText, !partial.isEmpty {
                return partial
            }
            return "Cleaning up…"
        case .transcribing, .inserting:
            return live.liveText.isEmpty ? "Finishing…" : live.liveText
        default:
            return live.liveText.isEmpty ? "Listening…" : live.liveText
        }
    }
}

/// A compact voice-reactive level meter (replaces the static recording dot).
/// When the mic is quiet it gently "breathes" so it reads as alive/listening.
private struct LevelMeter: View {
    /// Smoothed mic level, 0...1.
    var level: CGFloat
    var reduceMotion: Bool

    @State private var breathe = false

    private static let weights: [CGFloat] = [0.55, 0.9, 1.0, 0.7]
    private var idle: Bool { level < 0.06 }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(Self.weights.enumerated()), id: \.offset) { _, weight in
                Capsule()
                    .fill(Color.brand)
                    .frame(width: 3, height: height(weight))
            }
        }
        .frame(width: 24, height: 22)
        .opacity(idle && !reduceMotion && breathe ? 0.5 : 1.0)
        .animation(.easeOut(duration: 0.12), value: level)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                breathe = true
            }
        }
    }

    private func height(_ weight: CGFloat) -> CGFloat {
        let minH: CGFloat = 4, maxH: CGFloat = 20
        let l = min(1, max(0, level)) * weight
        return minH + (maxH - minH) * l
    }
}

extension Color {
    /// App accent — the indigo/violet from the app icon.
    static let brand = Color(red: 0.42, green: 0.33, blue: 0.92)
}
