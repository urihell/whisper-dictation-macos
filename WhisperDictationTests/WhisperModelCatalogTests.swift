import XCTest

final class WhisperModelCatalogTests: XCTestCase {

    // MARK: - Catalog integrity

    func testModelIDsAreUnique() {
        let ids = WhisperModelCatalog.all.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "duplicate model ids in the catalog")
    }

    /// The id is what gets passed to `WhisperKit.download(variant:)`, so a typo
    /// is a 404 at first use rather than a compile error. These are the exact
    /// folder names published in argmaxinc/whisperkit-coreml.
    func testModelIDsMatchPublishedVariantNames() {
        let published: Set<String> = [
            "openai_whisper-tiny",
            "openai_whisper-base",
            "openai_whisper-small",
            "openai_whisper-small_216MB",
            "openai_whisper-small.en_217MB",
            "openai_whisper-medium",
            "openai_whisper-large-v3-v20240930_547MB",
            "openai_whisper-large-v3-v20240930_turbo_632MB",
            "openai_whisper-large-v3",
        ]
        for model in WhisperModelCatalog.all {
            XCTAssertTrue(published.contains(model.id), "\(model.id) is not a published variant")
        }
    }

    func testDefaultAndFallbackAreSelectableModels() {
        let visible = WhisperModelCatalog.all.filter { !$0.isLegacy }.map(\.id)
        XCTAssertTrue(visible.contains(WhisperModelCatalog.defaultModelID))
        XCTAssertTrue(visible.contains(WhisperModelCatalog.multilingualFallbackID))
    }

    /// Every superseded model must point at a model that actually exists and is
    /// itself current — otherwise the advisory sends the user nowhere.
    func testLegacyReplacementsResolveToCurrentModels() {
        for model in WhisperModelCatalog.all where model.isLegacy {
            let replacement = WhisperModelCatalog.model(id: model.replacement!)
            XCTAssertNotNil(replacement, "\(model.id) points at an unknown replacement")
            XCTAssertFalse(replacement!.isLegacy, "\(model.id) points at another legacy model")
        }
    }

    /// The curated list exists to exclude dominated models. A replacement that
    /// is not smaller than what it replaces would defeat the point.
    func testSupersededModelsAreLargerThanTheirReplacements() {
        for model in WhisperModelCatalog.all where model.isLegacy {
            let replacement = WhisperModelCatalog.model(id: model.replacement!)!
            XCTAssertGreaterThan(
                model.megabytes, replacement.megabytes,
                "\(model.id) is not larger than its replacement \(replacement.id)"
            )
        }
    }

    func testVisibleModelsAreOrderedBySize() {
        let sizes = WhisperModelCatalog.all.filter { !$0.isLegacy }.map(\.megabytes)
        XCTAssertEqual(sizes, sizes.sorted(), "picker order should run smallest → largest")
    }

    func testMediumAndUncompressedSmallAreNoLongerOffered() {
        for retired in ["openai_whisper-medium", "openai_whisper-small"] {
            let model = WhisperModelCatalog.model(id: retired)
            XCTAssertNotNil(model, "\(retired) must stay loadable for existing installs")
            XCTAssertTrue(model!.isLegacy, "\(retired) should be hidden from the picker")
        }
    }

    // MARK: - Picker rows

    func testPickerHidesLegacyModelsWhenNotSelected() {
        let ids = WhisperModelCatalog.pickerModels(selected: "openai_whisper-base").map(\.id)
        XCTAssertFalse(ids.contains("openai_whisper-medium"))
        XCTAssertFalse(ids.contains("openai_whisper-small"))
        XCTAssertTrue(ids.contains("openai_whisper-small_216MB"))
    }

    /// SwiftUI renders a Picker blank when the bound selection matches no tag,
    /// so whatever is selected must always be present as a row.
    func testPickerAlwaysContainsTheCurrentSelection() {
        for model in WhisperModelCatalog.all {
            let ids = WhisperModelCatalog.pickerModels(selected: model.id).map(\.id)
            XCTAssertTrue(ids.contains(model.id), "picker dropped the selected model \(model.id)")
        }
    }

    func testPickerRepresentsAnUnknownSelection() {
        let ids = WhisperModelCatalog.pickerModels(selected: "openai_whisper-large-v2_949MB").map(\.id)
        XCTAssertTrue(ids.contains("openai_whisper-large-v2_949MB"),
                      "a hand-downloaded variant must still show as the selection")
    }

    func testPickerLabelCarriesNameAndSize() {
        let small = WhisperModelCatalog.model(id: "openai_whisper-small_216MB")!
        XCTAssertTrue(small.pickerLabel.contains("Small"))
        XCTAssertTrue(small.pickerLabel.contains("217 MB"))
    }

    func testSizeLabelSwitchesToGigabytes() {
        XCTAssertEqual(WhisperModelCatalog.model(id: "openai_whisper-large-v3")!.sizeLabel, "3.1 GB")
        XCTAssertEqual(WhisperModelCatalog.model(id: "openai_whisper-base")!.sizeLabel, "147 MB")
    }

    // MARK: - Advisories

    func testSupersededSelectionIsFlagged() {
        let advice = WhisperModelCatalog.advisory(for: "openai_whisper-medium", languageCode: "en")
        XCTAssertNotNil(advice)
        XCTAssertTrue(advice!.contains("Large v3 Turbo"), "should name the replacement")
    }

    func testCurrentMultilingualSelectionIsNotFlagged() {
        XCTAssertNil(WhisperModelCatalog.advisory(for: "openai_whisper-base", languageCode: nil))
        XCTAssertNil(WhisperModelCatalog.advisory(
            for: "openai_whisper-large-v3-v20240930_turbo_632MB", languageCode: "he"))
    }

    func testEnglishOnlyModelIsFlaggedForAutoDetect() {
        let advice = WhisperModelCatalog.advisory(for: "openai_whisper-small.en_217MB", languageCode: nil)
        XCTAssertNotNil(advice)
        XCTAssertTrue(advice!.contains("Auto-detect"))
    }

    func testEnglishOnlyModelIsFlaggedForAnotherLanguage() {
        let advice = WhisperModelCatalog.advisory(for: "openai_whisper-small.en_217MB", languageCode: "he")
        XCTAssertNotNil(advice, "English-only weights mistranscribe Hebrew — must warn")
    }

    func testEnglishOnlyModelIsFineForEnglish() {
        XCTAssertNil(WhisperModelCatalog.advisory(for: "openai_whisper-small.en_217MB", languageCode: "en"))
    }

    func testUnknownModelProducesNoAdvisory() {
        XCTAssertNil(WhisperModelCatalog.advisory(for: "something-custom", languageCode: "en"))
    }

    // MARK: - Naming

    func testFriendlyNameFallsBackToTheRawID() {
        XCTAssertEqual(WhisperModelCatalog.friendlyName("openai_whisper-base"), "Base")
        XCTAssertEqual(WhisperModelCatalog.friendlyName("mystery-model"), "mystery-model")
    }
}

// MARK: - Per-app language interaction

extension WhisperModelCatalogTests {
    /// An English-only model is wrong for an app that forces another language,
    /// even when the global language is English.
    func testEnglishOnlyModelIsFlaggedForNonEnglishAppProfile() {
        let advice = WhisperModelCatalog.advisory(
            for: "openai_whisper-small.en_217MB",
            languageCode: "en",
            profileLanguages: ["en", "he"]
        )
        XCTAssertNotNil(advice)
        XCTAssertTrue(advice!.contains("he"), "should name the offending language")
    }

    func testEnglishOnlyModelIsFineWhenAllProfilesAreEnglish() {
        XCTAssertNil(WhisperModelCatalog.advisory(
            for: "openai_whisper-small.en_217MB",
            languageCode: "en",
            profileLanguages: ["en", "en"]
        ))
    }

    func testMultilingualModelIgnoresProfileLanguages() {
        XCTAssertNil(WhisperModelCatalog.advisory(
            for: "openai_whisper-base",
            languageCode: "en",
            profileLanguages: ["he", "fr"]
        ))
    }
}
