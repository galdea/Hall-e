import Testing
import Foundation
@testable import HallE

/// The Transcription and Recording panes write their copy through
/// `PublicUICopy.text`, so a Mac set to Spanish never reads an English string.
/// The view bodies need a window to render; the strings these panes build in
/// code do not, so those are what these tests pin — in both languages, with the
/// English side spelled out so a translation cannot quietly reword it.
@Suite("Spanish parity · Transcription and Recording settings")
struct TranscriptionRecordingCopyTests {

    /// Renders `body` with one explicit language. "system" is never used: it
    /// would depend on the machine running the suite.
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    // MARK: - Transcription

    @Test func transcriptionCodeBuiltCopyRendersInEnglish() {
        rendered("en") {
            #expect(TranscriptionSettingsCopy.clipboardEmpty
                    == "Copy your API key from the provider’s website first, then press Paste.")
            #expect(TranscriptionSettingsCopy.keychainRemoveFailed("Deepgram")
                    == "macOS Keychain could not remove the Deepgram key. Please try again.")
            #expect(TranscriptionSettingsCopy.deepgramAudioConfirmation
                    == "Meeting audio will be sent to Deepgram. Confirm participant notice/consent as required.")
            #expect(TranscriptionSettingsCopy.speechmaticsAudioConfirmation.hasPrefix(
                "Meeting audio will be sent to Speechmatics in the selected region"))
        }
    }

    @Test func transcriptionCodeBuiltCopyRendersInSpanish() {
        let english = rendered("en") {
            [TranscriptionSettingsCopy.clipboardEmpty,
             TranscriptionSettingsCopy.keychainRemoveFailed("Deepgram"),
             TranscriptionSettingsCopy.deepgramAudioConfirmation,
             TranscriptionSettingsCopy.speechmaticsAudioConfirmation]
        }
        let spanish = rendered("es") {
            [TranscriptionSettingsCopy.clipboardEmpty,
             TranscriptionSettingsCopy.keychainRemoveFailed("Deepgram"),
             TranscriptionSettingsCopy.deepgramAudioConfirmation,
             TranscriptionSettingsCopy.speechmaticsAudioConfirmation]
        }
        #expect(english.count == spanish.count)
        for (en, es) in zip(english, spanish) {
            #expect(!es.isEmpty)
            #expect(es != en)
        }
        // The provider name is data, not copy: it survives the translation.
        #expect(rendered("es") { TranscriptionSettingsCopy.keychainRemoveFailed("Deepgram") }
                .contains("Deepgram"))
    }

    // MARK: - Recording

    @Test func recordingStatusAndRenameCopyRenderInEnglish() {
        rendered("en") {
            #expect(RecordingSettingsCopy.permissionStatus(granted: true) == "Granted")
            #expect(RecordingSettingsCopy.permissionStatus(granted: false) == "Not granted")
            #expect(RecordingSettingsCopy.renameResult(count: 0) == "Nothing to rename")
            #expect(RecordingSettingsCopy.renameResult(count: 3) == "Renamed 3")
        }
    }

    @Test func recordingStatusAndRenameCopyRenderInSpanish() {
        rendered("es") {
            let granted = RecordingSettingsCopy.permissionStatus(granted: true)
            let denied = RecordingSettingsCopy.permissionStatus(granted: false)
            let none = RecordingSettingsCopy.renameResult(count: 0)
            let some = RecordingSettingsCopy.renameResult(count: 3)
            for value in [granted, denied, none, some] { #expect(!value.isEmpty) }
            #expect(granted != "Granted")
            #expect(denied != "Not granted")
            #expect(granted != denied)
            #expect(none != "Nothing to rename")
            // The count is data: it reaches the Spanish string unchanged.
            #expect(some != "Renamed 3")
            #expect(some.contains("3"))
        }
    }

    /// Neither pane's copy may leak outside the closure that chose a language.
    @Test func theOverrideDoesNotOutliveItsClosure() {
        #expect(PublicUICopy.languageOverride == nil)
        rendered("es") { _ = RecordingSettingsCopy.permissionStatus(granted: true) }
        #expect(PublicUICopy.languageOverride == nil)
    }
}
