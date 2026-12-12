import Testing
import Foundation
@testable import HallE

/// M26 and M27 — the live recording banner and the three automatic
/// call-detection alerts. Both are produced outside SwiftUI, so their copy was
/// never routed through `PublicUICopy`: a Spanish user got English sentences
/// next to Spanish buttons in the banner, and three fully English modal alerts
/// from a feature that is on by default.
@Suite("Spanish parity · recording banner and call detection")
struct RecordingAndCallCopyTests {

    /// Renders `body` in one explicit language. "system" is never used: it would
    /// depend on the machine running the suite.
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    // MARK: - M26, the banner

    @Test func everyBannerNoticeRendersInBothLanguages() {
        let english = rendered("en") { Self.allNotices() }
        let spanish = rendered("es") { Self.allNotices() }

        #expect(english.count == spanish.count)
        for (label, en) in english {
            guard let es = spanish[label] else {
                Issue.record("\(label) has no Spanish rendering")
                continue
            }
            #expect(es != en, "\(label) is still English in Spanish")
            #expect(!es.isEmpty)
        }
    }

    @Test func theSilenceCountdownKeepsItsNumberInBothLanguages() {
        #expect(rendered("en") { RecordingNoticeCopy.silenceCountdown(seconds: 12) }.contains("12"))
        #expect(rendered("es") { RecordingNoticeCopy.silenceCountdown(seconds: 12) }.contains("12"))
    }

    /// The notice the banner shows while meeting audio could not be verified is
    /// also persisted on the session, so it must be a finished sentence in
    /// whichever language was active, not a key.
    @Test func theMicOnlyNoticeIsAWholeSentence() {
        let spanish = rendered("es") { RecordingNoticeCopy.meetingAudioUnverified }
        #expect(spanish.count > 30)
        #expect(!spanish.contains("Meeting app audio"))
    }

    static func allNotices() -> [String: String] {
        [
            "meetingAudioUnverified": RecordingNoticeCopy.meetingAudioUnverified,
            "meetingAudioUnavailable": RecordingNoticeCopy.meetingAudioUnavailable,
            "systemAudioNeedsNewerMacOS": RecordingNoticeCopy.systemAudioNeedsNewerMacOS,
            "recordingExtended": RecordingNoticeCopy.recordingExtended,
            "voiceDetectionUnavailable": RecordingNoticeCopy.voiceDetectionUnavailable,
            "silenceCountdown": RecordingNoticeCopy.silenceCountdown(seconds: 9),
            "silenceKeepGoing": RecordingNoticeCopy.silenceKeepGoing,
            "silenceStopPrompt": RecordingNoticeCopy.silenceStopPrompt,
            "scheduledEndReached": RecordingNoticeCopy.scheduledEndReached,
        ]
    }

    // MARK: - M27, the call-detection alerts

    @Test func matchedCallPromptRendersInBothLanguages() {
        let english = rendered("en") { CallDetectionCopy.matched(provider: "Zoom", eventTitle: "Weekly sync") }
        let spanish = rendered("es") { CallDetectionCopy.matched(provider: "Zoom", eventTitle: "Weekly sync") }

        #expect(english.message == "Record this Zoom call?")
        #expect(spanish.message != english.message)
        #expect(spanish.message.contains("Zoom"))
        #expect(spanish.informative != english.informative)
        // Both renderings name the meeting they matched.
        #expect(english.informative.contains("Weekly sync"))
        #expect(spanish.informative.contains("Weekly sync"))
        // The consent sentence is the point of this alert.
        #expect(spanish.informative.lowercased().contains("avísale")
                || spanish.informative.lowercased().contains("avisa"))

        // Return codes are positional, so the order must survive translation.
        #expect(english.buttons == ["Record", "Open Imba-Context", "Dismiss"])
        #expect(spanish.buttons.count == 3)
        #expect(zip(english.buttons, spanish.buttons).allSatisfy { $0.0 != $0.1 })
        #expect(spanish.buttons[1].contains("Imba-Context"))
    }

    @Test func unmatchedCallPromptRendersInBothLanguages() {
        let english = rendered("en") { CallDetectionCopy.unmatched(provider: "Chrome") }
        let spanish = rendered("es") { CallDetectionCopy.unmatched(provider: "Chrome") }

        #expect(english.message == "Add this Chrome call to Imba-Context?")
        #expect(spanish.message != english.message)
        #expect(spanish.message.contains("Chrome"))
        #expect(spanish.informative != english.informative)
        #expect(spanish.informative.contains("Google Calendar"))
        #expect(english.buttons.count == 2 && spanish.buttons.count == 2)
        #expect(spanish.buttons != english.buttons)
    }

    @Test func localEventFailureRendersInBothLanguagesAndKeepsTheReason() {
        let english = rendered("en") { CallDetectionCopy.localEventFailure("disk full") }
        let spanish = rendered("es") { CallDetectionCopy.localEventFailure("disk full") }

        #expect(spanish.message != english.message)
        // The underlying error is passed through untouched in both.
        #expect(english.informative == "disk full")
        #expect(spanish.informative == "disk full")
        #expect(english.buttons.count == 1 && spanish.buttons.count == 1)
    }
}
