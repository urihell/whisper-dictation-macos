import Foundation

/// One selectable Whisper model, as published in `argmaxinc/whisperkit-coreml`.
///
/// `id` is the WhisperKit variant name and is what gets persisted in settings and
/// passed to `WhisperKit.download(variant:)` — so it must match the repo exactly.
struct WhisperModel: Identifiable, Hashable, Sendable {
    /// WhisperKit variant id (also the on-disk folder name).
    let id: String
    /// Short display name, e.g. "Large v3 Turbo".
    let name: String
    /// Half-sentence describing the trade-off, shown in the picker.
    let blurb: String
    /// Approximate download/on-disk size in megabytes. Measured from the model
    /// repo, not the (often misleading) size baked into some variant names.
    let megabytes: Int
    /// English-only weights. Whisper's `.en` models are more accurate per
    /// megabyte than the multilingual ones but produce garbage for other
    /// languages, so they must not be used with Auto-detect or a non-English
    /// forced language.
    let englishOnly: Bool
    /// Superseded by `replacement`: still loadable (so anyone already on it
    /// keeps working untouched), but hidden from the picker unless it is the
    /// current selection.
    let replacement: String?

    var isLegacy: Bool { replacement != nil }

    /// "Small — balanced (217 MB)" — the picker row.
    var pickerLabel: String {
        let suffix = isLegacy ? " — legacy" : ""
        return "\(name) — \(blurb) (\(sizeLabel))\(suffix)"
    }

    var sizeLabel: String {
        megabytes >= 1000
            ? String(format: "%.1f GB", Double(megabytes) / 1000)
            : "\(megabytes) MB"
    }
}

/// The Whisper models the app offers, and the rules for presenting them.
///
/// Curation principle: only list models that are the best choice for *some*
/// workload. WhisperKit publishes 27 variants, but most are dominated — e.g.
/// Medium (1.5 GB) is beaten by Large v3 Turbo (646 MB) on accuracy *and*
/// speed *and* size, because Turbo is a distillation of Large v3 with far fewer
/// decoder layers. Listing a dominated model just invites a bad choice.
enum WhisperModelCatalog {
    /// Shipped default for a fresh install.
    static let defaultModelID = "openai_whisper-base"

    /// Recommended replacement when a non-English language is active and the
    /// selected model is English-only.
    static let multilingualFallbackID = "openai_whisper-large-v3-v20240930_turbo_632MB"

    /// Fastest → most accurate. Order drives the picker.
    static let all: [WhisperModel] = [
        WhisperModel(
            id: "openai_whisper-tiny",
            name: "Tiny",
            blurb: "fastest, lowest accuracy",
            megabytes: 77,
            englishOnly: false,
            replacement: nil
        ),
        WhisperModel(
            id: "openai_whisper-base",
            name: "Base",
            blurb: "fast, decent",
            megabytes: 147,
            englishOnly: false,
            replacement: nil
        ),
        WhisperModel(
            id: "openai_whisper-small_216MB",
            name: "Small",
            blurb: "balanced",
            megabytes: 217,
            englishOnly: false,
            replacement: nil
        ),
        WhisperModel(
            id: "openai_whisper-small.en_217MB",
            name: "Small (English)",
            blurb: "English only, punches above its size",
            megabytes: 218,
            englishOnly: true,
            replacement: nil
        ),
        WhisperModel(
            id: "openai_whisper-large-v3-v20240930_547MB",
            name: "Large v3 Turbo (light)",
            blurb: "nearly Turbo quality, smaller",
            megabytes: 550,
            englishOnly: false,
            replacement: nil
        ),
        WhisperModel(
            id: "openai_whisper-large-v3-v20240930_turbo_632MB",
            name: "Large v3 Turbo",
            blurb: "best for other languages, fast",
            megabytes: 646,
            englishOnly: false,
            replacement: nil
        ),
        WhisperModel(
            id: "openai_whisper-large-v3",
            name: "Large v3",
            blurb: "most accurate, slowest",
            megabytes: 3090,
            englishOnly: false,
            replacement: nil
        ),

        // ── Superseded ───────────────────────────────────────────────────────
        // Kept loadable so an existing install is never broken or silently
        // re-downloaded, but hidden unless selected. See `pickerModels`.
        WhisperModel(
            id: "openai_whisper-small",
            name: "Small (uncompressed)",
            blurb: "same model as Small at over twice the size",
            megabytes: 486,
            englishOnly: false,
            replacement: "openai_whisper-small_216MB"
        ),
        WhisperModel(
            id: "openai_whisper-medium",
            name: "Medium",
            blurb: "bigger and slower than Large v3 Turbo, yet less accurate",
            megabytes: 1530,
            englishOnly: false,
            replacement: multilingualFallbackID
        ),
    ]

    static func model(id: String) -> WhisperModel? {
        all.first { $0.id == id }
    }

    /// Display name for any variant id, including ones not in the catalog
    /// (a model downloaded by an older build, or by hand).
    static func friendlyName(_ id: String) -> String {
        model(id: id)?.name ?? id
    }

    /// Rows to show in the picker: the curated list, plus `selected` if it is a
    /// superseded or unknown variant.
    ///
    /// SwiftUI renders a `Picker` blank when the bound selection matches no tag,
    /// so a model the user already has must always be representable — that is
    /// what keeps this a non-destructive migration rather than a forced
    /// re-download of a model they chose.
    static func pickerModels(selected: String) -> [WhisperModel] {
        var rows = all.filter { !$0.isLegacy }
        if let current = model(id: selected) {
            if current.isLegacy { rows.append(current) }
        } else {
            // Unknown variant (hand-downloaded, or from a future build): surface
            // it verbatim so the picker still shows the real selection.
            rows.append(WhisperModel(
                id: selected,
                name: selected,
                blurb: "not in this version's list",
                megabytes: 0,
                englishOnly: false,
                replacement: nil
            ))
        }
        return rows
    }

    /// Advice to show under the picker, or nil when the selection is sound.
    ///
    /// - Parameters:
    ///   - selected: the currently selected variant id.
    ///   - languageCode: the global forced language (Whisper code), or nil for
    ///     Auto-detect.
    ///   - profileLanguages: languages forced by per-app profiles. An English-only
    ///     model is wrong for these even when the global language is English, so
    ///     they are checked separately.
    static func advisory(
        for selected: String,
        languageCode: String?,
        profileLanguages: [String] = []
    ) -> String? {
        guard let current = model(id: selected) else { return nil }

        if let replacementID = current.replacement, let better = model(id: replacementID) {
            return "\(current.name) is superseded — \(current.blurb). "
                + "Switch to \(better.name) (\(better.sizeLabel)); it downloads once and replaces it."
        }

        guard current.englishOnly else { return nil }
        let fallback = model(id: multilingualFallbackID)?.name ?? "Large v3 Turbo"

        if languageCode == nil {
            return "\(current.name) only understands English, so it can't be used with "
                + "Auto-detect. Set a specific language in General, or pick a multilingual model."
        }
        if languageCode != "en" {
            return "\(current.name) only understands English and will mistranscribe "
                + "\(languageCode!). Pick a multilingual model such as \(fallback)."
        }
        // Global language is English, but an app profile forces something else.
        let others = Set(profileLanguages.filter { $0 != "en" }).sorted()
        if !others.isEmpty {
            let list = others.joined(separator: ", ")
            return "\(current.name) only understands English, but the Apps tab forces "
                + "\(list) for some apps — those will mistranscribe. Pick a multilingual "
                + "model such as \(fallback)."
        }
        return nil
    }
}
