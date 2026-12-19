import Foundation
import Testing
@testable import MD2App

/// `L10n.text` falls back silently — `zhHans[key] ?? english[key] ?? key.rawValue`
/// — so a key added to the enum without a table entry ships as English text to
/// Chinese users, and a key missing from both ships the raw enum string into the
/// UI. Neither is a compile error, so this test is the guard: every case must
/// resolve in every authored language.
struct L10nCompletenessTests {
    @Test func everyKeyHasAnEnglishEntry() {
        let missing = L10nKey.allCases.filter { !L10n.hasTranslation($0, language: .english) }

        #expect(missing.isEmpty, "Missing English strings: \(missing.map(\.rawValue))")
    }

    @Test func everyKeyHasASimplifiedChineseEntry() {
        let missing = L10nKey.allCases.filter { !L10n.hasTranslation($0, language: .zhHans) }

        #expect(missing.isEmpty, "Missing Simplified Chinese strings: \(missing.map(\.rawValue))")
    }

    @Test func everyTranslationIsNonempty() {
        for key in L10nKey.allCases {
            for language in [AppLanguage.english, .zhHans] {
                let text = L10n.text(key, language: language)
                #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language) \(key)")
            }
        }
    }

    @Test func settingsKeysResolveInBothLanguages() {
        let keys: [L10nKey] = [
            .general, .writingAndReading, .markdownAndAcademic, .exportSettings,
            .lineNumbers, .lineNumbersInEditor, .lineNumbersInPreview, .lineNumbersHelp,
            .modeShortcutLabel, .recordingShortcut, .shortcutRecordingCancelled, .shortcutRecorded, .marginFieldLabel
        ]
        for key in keys {
            let en = L10n.text(key, language: .english)
            let zh = L10n.text(key, language: .zhHans)
            #expect(en != key.rawValue)
            #expect(zh != key.rawValue)
            #expect(en != zh)
            #expect(en.components(separatedBy: "%@").count == zh.components(separatedBy: "%@").count)
        }
    }

    @Test func recorderExplainsEscapeInBothLanguages() {
        for language in [AppLanguage.english, .zhHans] {
            #expect(L10n.text(.clickToRecordShortcut, language: language).contains("Esc"))
            #expect(L10n.text(.recordingShortcutHelp, language: language).contains("Esc"))
        }
    }
}
