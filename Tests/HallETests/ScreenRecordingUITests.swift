import Testing
import Foundation
@testable import HallE

/// ADR 0011, slice UI. Everything here is pure: the state-to-control mapping,
/// the consent gate and the copy. The views themselves are not exercised — a
/// suite cannot see them — so the rules they render are pulled out into values
/// that can be.
@Suite("Screen recording · the control and its copy")
struct ScreenRecordingUITests {

    /// Renders copy in one explicit language without writing the shared
    /// `appLanguage` preference, so a parallel suite never sees this one's.
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    // MARK: - The consent gate (D7)

    @Test func consentGateAsksUntilItIsGranted() {
        #expect(ScreenRecordingConsent.gate(hasConsent: false) == .ask)
        #expect(ScreenRecordingConsent.gate(hasConsent: true) == .proceed)
    }

    @Test func theFirstUseConfirmationReplacesTheQualityMenu() {
        let asking = ScreenRecordingControlModel.make(state: .idle, hasConsent: false)
        #expect(asking.affordance == .consent)
        // Not both: the menu is unreachable until the reminder is answered.
        #expect(!asking.isRecording)
        #expect(!asking.isBusy)

        let ready = ScreenRecordingControlModel.make(state: .idle, hasConsent: true)
        #expect(ready.affordance == .start)
        #expect(ready.message == nil, "an ordinary idle control says nothing")
    }

    /// A failure must not swallow the confirmation: an owner who has never
    /// answered it still sees it after a stream error.
    @Test func aFailureKeepsTheConsentAffordance() {
        let failed = ScreenRecordingState.failed(message: "The shared window closed.")
        #expect(ScreenRecordingControlModel.make(state: failed, hasConsent: false).affordance == .consent)
        #expect(ScreenRecordingControlModel.make(state: failed, hasConsent: true).affordance == .start)

        let model = ScreenRecordingControlModel.make(state: failed, hasConsent: true)
        #expect(model.message == "The shared window closed.")
        #expect(model.isProblem)
    }

    // MARK: - State to control (D3, D4)

    @Test func everyStateMapsToOneAffordance() {
        let cases: [(ScreenRecordingState, ScreenRecordingControlModel.Affordance)] = [
            (.unavailable(reason: "nope"), .blocked),
            (.idle, .start),
            (.choosingSurface, .choosing),
            (.recording(startedAt: Date(timeIntervalSince1970: 0), quality: .light), .recording),
            (.finishing, .finishing),
            (.failed(message: "boom"), .start),
        ]
        for (state, expected) in cases {
            #expect(ScreenRecordingControlModel.make(state: state, hasConsent: true).affordance == expected,
                    "\(state) mapped to the wrong affordance")
        }
    }

    /// The control's own idea of "busy" is what the clip's Delete control and
    /// the terminate guard read, so it must not drift from CORE's.
    @Test func busyAgreesWithTheControllersOwnDefinition() {
        let states: [ScreenRecordingState] = [
            .unavailable(reason: "nope"), .idle, .choosingSurface,
            .recording(startedAt: Date(timeIntervalSince1970: 0), quality: .highDefinition),
            .finishing, .failed(message: "boom"),
        ]
        for state in states {
            let model = ScreenRecordingControlModel.make(state: state, hasConsent: true)
            #expect(model.isBusy == state.isBusy, "\(state) disagrees about busy")
            #expect(model.isRecording == state.isRecording, "\(state) disagrees about recording")
        }
    }

    /// D3: when no meeting is being recorded the control explains itself rather
    /// than going quiet, and the sentence is the controller's own.
    @Test func noMeetingShowsTheReasonInBothLanguages() {
        for language in ["en", "es"] {
            let reason = rendered(language) { ScreenRecordingAvailability.noMeetingReason }
            let model = ScreenRecordingControlModel.make(state: .unavailable(reason: reason), hasConsent: true)
            #expect(model.affordance == .blocked)
            #expect(model.message == reason)
            #expect(!(model.message ?? "").isEmpty)
        }
        #expect(rendered("en") { ScreenRecordingAvailability.noMeetingReason }
                != rendered("es") { ScreenRecordingAvailability.noMeetingReason })
    }

    // MARK: - The quality choice (D4)

    /// Light is first, so it is what a menu preselects, and neither choice is
    /// read from or written to a preference.
    @Test func lightIsFirstAndIsTheDefault() {
        #expect(ScreenClipQuality.allCases.first == .light)
        #expect(ScreenClipQuality.default == .light)
    }

    @Test func eachQualityShowsItsApproximateSizePerMinute() {
        let english = rendered("en") { ScreenClipQuality.allCases.map(ScreenRecordingCopy.qualityChoice) }
        #expect(english == ["Light · about 11 MB per minute",
                            "High definition · about 60 MB per minute"])

        let spanish = rendered("es") { ScreenClipQuality.allCases.map(ScreenRecordingCopy.qualityChoice) }
        #expect(spanish == ["Ligera · unos 11 MB por minuto",
                            "Alta definición · unos 60 MB por minuto"])
    }

    /// Every item of the menu beside the record button starts a capture, so
    /// its label is a verb. As "Quality" / "Calidad" it read as a setting.
    @Test func theQualityMenuSaysThatItRecords() {
        #expect(rendered("en") { ScreenRecordingCopy.recordIn } == "Record in…")
        #expect(rendered("es") { ScreenRecordingCopy.recordIn } == "Grabar en…")
        #expect(rendered("en") { ScreenRecordingCopy.qualityMenuAccessibilityLabel }
                == "Record the screen in the quality you choose")
        #expect(rendered("es") { ScreenRecordingCopy.qualityMenuAccessibilityLabel }
                == "Grabar la pantalla en la calidad que elijas")
    }

    // MARK: - The meeting detail's clip line (D5)

    private func clip(offset: TimeInterval? = 754, duration: TimeInterval? = 95,
                      bytes: Int64? = 17_800_000,
                      quality: ScreenClipQuality = .light) -> ScreenClip {
        ScreenClip(fileName: "screen-01-\(quality.fileNameSuffix).mp4", quality: quality,
                   startOffsetSeconds: offset, durationSeconds: duration, bytes: bytes,
                   surfaceKind: .window, owningAppName: "Google Chrome")
    }

    @Test func aClipLineReadsInBothLanguages() {
        #expect(rendered("en") { ScreenRecordingCopy.clipSummary(clip()) }
                == "starts at 12:34 · 01:35 · light · 17.8 MB")
        #expect(rendered("es") { ScreenRecordingCopy.clipSummary(clip()) }
                == "empieza en 12:34 · 01:35 · ligera · 17.8 MB")
    }

    /// A clip the app was quit in the middle of, and one rebuilt from the file
    /// name alone, both have to say what they do not know.
    @Test func unknownsAreSaidPlainly() {
        let unfinished = clip(duration: nil)
        #expect(rendered("en") { ScreenRecordingCopy.clipSummary(unfinished) }.contains("did not finish"))
        #expect(rendered("es") { ScreenRecordingCopy.clipSummary(unfinished) }.contains("no terminó"))

        let rebuilt = clip(offset: nil, duration: nil, bytes: nil)
        #expect(rendered("en") { ScreenRecordingCopy.clipSummary(rebuilt) } == "start unknown · did not finish · light")
        #expect(rendered("es") { ScreenRecordingCopy.clipSummary(rebuilt) } == "inicio desconocido · no terminó · ligera")
    }

    /// The owning app is stored for the owner's reference and must never reach
    /// a surface, and nothing here may render a path.
    @Test func theClipLineNamesNoAppAndNoPath() {
        for language in ["en", "es"] {
            let line = rendered(language) { ScreenRecordingCopy.clipSummary(clip()) }
            #expect(!line.contains("Chrome"))
            #expect(!line.contains("/"))
        }
    }

    // MARK: - The session-delete confirmation (D7)

    @Test func deletingAMeetingWithoutClipsSaysNothingExtra() {
        #expect(ScreenRecordingCopy.sessionDeleteClipsSentence(count: 0) == nil)
    }

    @Test func deletingAMeetingWithClipsSaysTheyGoToo() {
        #expect(rendered("en") { ScreenRecordingCopy.sessionDeleteClipsSentence(count: 1) }
                == "Its screen recording is deleted with it.")
        #expect(rendered("en") { ScreenRecordingCopy.sessionDeleteClipsSentence(count: 3) }
                == "Its 3 screen recordings are deleted with it.")
        #expect(rendered("es") { ScreenRecordingCopy.sessionDeleteClipsSentence(count: 1) }
                == "Su grabación de pantalla también se elimina.")
        #expect(rendered("es") { ScreenRecordingCopy.sessionDeleteClipsSentence(count: 3) }
                == "Sus 3 grabaciones de pantalla también se eliminan.")
    }

    // MARK: - Bilingual parity

    /// Every string this slice puts on screen exists in both languages and is
    /// actually translated — a Spanish build showing an English sentence is the
    /// failure this catches.
    @Test func everyControlStringIsTranslated() {
        let strings: [(String, () -> String)] = [
            ("record", { ScreenRecordingCopy.record }),
            ("stop", { ScreenRecordingCopy.stop }),
            ("recordingNow", { ScreenRecordingCopy.recordingNow }),
            ("choosing", { ScreenRecordingCopy.choosing }),
            ("finishing", { ScreenRecordingCopy.finishing }),
            ("neverUploaded", { ScreenRecordingCopy.neverUploaded }),
            ("clipNotRecorded", { ScreenRecordingCopy.clipNotRecorded }),
            ("sectionTitle", { ScreenRecordingCopy.sectionTitle }),
            ("play", { ScreenRecordingCopy.play }),
            ("reveal", { ScreenRecordingCopy.reveal }),
            ("deleteClip", { ScreenRecordingCopy.deleteClip }),
            ("deleteClipConfirm", { ScreenRecordingCopy.deleteClipConfirm }),
            ("cancel", { ScreenRecordingCopy.cancel }),
            ("deleteClipTitle", { ScreenRecordingCopy.deleteClipTitle }),
            ("deleteClipMessage", { ScreenRecordingCopy.deleteClipMessage }),
            ("deleteBlockedWhileRecording", { ScreenRecordingCopy.deleteBlockedWhileRecording }),
            ("deleteBlockedWhileProcessing", { ScreenRecordingCopy.deleteBlockedWhileProcessing }),
            ("clipWriteFailed", { ScreenRecordingCopy.clipWriteFailed }),
            ("tryAgain", { ScreenRecordingCopy.tryAgain }),
            ("openSystemSettings", { ScreenRecordingCopy.openSystemSettings }),
            ("noPictureYet", { ScreenRecordingCopy.noPictureYet }),
            ("attemptedWithoutAClip", { ScreenRecordingCopy.attemptedWithoutAClip }),
            // The three sentences an owner reads after a clip went wrong. They
            // were reaching no bilingual list at all.
            ("error.noPictureReceived", { ScreenRecorderSessionError.noPictureReceived.localizedDescription }),
            ("error.streamEndedWhileStarting",
             { ScreenRecorderSessionError.streamEndedWhileStarting.localizedDescription }),
            ("error.permissionDenied", { ScreenRecordingPermissionError().localizedDescription }),
            ("qualityMenuAccessibilityLabel", { ScreenRecordingCopy.qualityMenuAccessibilityLabel }),
            // Slice 2: the bare chevron became a labelled pull-down.
            ("recordIn", { ScreenRecordingCopy.recordIn }),
            ("pickerDismissedReason", { ScreenRecordingAvailability.pickerDismissedReason }),
            ("consent.title", { ScreenRecordingConsent.title }),
            ("consent.body", { ScreenRecordingConsent.body }),
            ("consent.accept", { ScreenRecordingConsent.accept }),
            ("consent.decline", { ScreenRecordingConsent.decline }),
            ("consent.settingsTitle", { ScreenRecordingConsent.settingsTitle }),
            ("consent.settingsAskAgain", { ScreenRecordingConsent.settingsAskAgain }),
            ("consent.helpGranted", { ScreenRecordingConsent.settingsHelp(granted: true) }),
            ("consent.helpNotGranted", { ScreenRecordingConsent.settingsHelp(granted: false) }),
        ]
        for (name, make) in strings {
            let english = rendered("en", make)
            let spanish = rendered("es", make)
            #expect(!english.isEmpty, "\(name) is empty in English")
            #expect(!spanish.isEmpty, "\(name) is empty in Spanish")
            #expect(english != spanish, "\(name) is not translated")
        }
    }

    // MARK: - Nothing recorded, said out loud

    /// Every way a clip can fail to happen now carries a kind, and the three
    /// surfaces that react to it branch on the kind rather than on the
    /// sentence. A refusal is the only one the owner cannot retry.
    @Test func everyFailureKindSaysWhetherARetryWouldHelp() {
        let retryable: [ScreenRecordingProblem] = [.pickerDismissed, .noPicture, .streamEnded, .other]
        for problem in retryable { #expect(problem.offersRetry, "\(problem) should offer a retry") }
        for problem in [ScreenRecordingProblem.permissionDenied, .writeFailed, .clipNotRecorded] {
            #expect(!problem.offersRetry, "\(problem) has no retry that would help")
        }
    }

    /// The model carries the kind through, so the control can choose between
    /// *Try again* and *Open System Settings* without reading copy.
    @Test func theControlModelCarriesTheFailureKind() {
        let refused = ScreenRecordingState.failed(message: "nope", problem: .permissionDenied)
        let model = ScreenRecordingControlModel.make(state: refused, hasConsent: true)
        #expect(model.problem == .permissionDenied)
        #expect(model.isProblem)
        // An ordinary idle control still carries no kind at all.
        #expect(ScreenRecordingControlModel.make(state: .idle, hasConsent: true).problem == nil)
    }

    /// The reminder is answered first and a clip starts second, but the owner
    /// presses one button, not two: the accept button's label is the verb
    /// *record*, and it now records. Pinned on the gate rather than on the
    /// view, which a suite cannot press — `ScreenRecordingCenter.grantConsentAndStart`
    /// is the one caller and it calls `start` straight after writing it.
    @Test func answeringTheReminderOpensTheRecordingPathImmediately() {
        #expect(ScreenRecordingConsent.gate(hasConsent: false) == .ask)
        // The moment the preference is written the control is `.start`, which
        // is the state `start(quality:)` is allowed to act in — the old flow
        // stopped here and waited for a third click.
        #expect(ScreenRecordingControlModel.make(state: .idle, hasConsent: true).affordance == .start)
        #expect(rendered("en") { ScreenRecordingConsent.accept }.lowercased().contains("record"))
        #expect(rendered("es") { ScreenRecordingConsent.accept }.lowercased().contains("grabar"))
    }

    /// The last button in the app still labelled with a verb it does not do.
    /// Before the reminder is answered the control's only control opens the
    /// reminder — it has never recorded anything — and it was labelled
    /// "Record screen". It now shares the status menu's `.needsConsent` title,
    /// so the two surfaces make the same promise and neither overstates it.
    @Test func theUnansweredReminderButtonDoesNotPromiseToRecord() {
        for language in ["en", "es"] {
            let title = rendered(language) { ScreenRecordingCopy.menuTitle(.needsConsent) }
            #expect(title != rendered(language) { ScreenRecordingCopy.record })
            #expect(title.hasSuffix("…"))
            // It still begins with the thing being asked about, so the row is
            // recognisable as the screen-recording control at a glance.
            #expect(title.hasPrefix(rendered(language) { ScreenRecordingCopy.record }))
        }
    }

    /// Fixed sentences, one per kind, that name no file, no window, no app and
    /// no path — the rule ADR 0011 states for anything that can appear on a
    /// shared screen.
    @Test func everyNotificationBodyNamesNothing() {
        let problems: [ScreenRecordingProblem] = [.pickerDismissed, .noPicture, .permissionDenied,
                                                  .streamEnded, .writeFailed, .clipNotRecorded, .other]
        for language in ["en", "es"] {
            for problem in problems {
                let body = rendered(language) { NotificationScheduler.screenRecordingProblemBody(problem) }
                #expect(!body.isEmpty)
                #expect(!body.contains("/"), "\(problem) leaks a path")
                #expect(!body.contains(".mp4"), "\(problem) names a file")
                #expect(!body.lowercased().contains("chrome"))
            }
        }
        for problem in problems {
            #expect(rendered("en") { NotificationScheduler.screenRecordingProblemBody(problem) }
                    != rendered("es") { NotificationScheduler.screenRecordingProblemBody(problem) },
                    "\(problem) is not translated")
        }
    }

    /// D7's reminder has to name the two things it exists for: that the video
    /// stays on this Mac, and that the people in the meeting must be told.
    @Test func theConfirmationSaysWhatItIsFor() {
        let english = rendered("en") { ScreenRecordingConsent.body }
        #expect(english.contains("never uploaded"))
        #expect(english.contains("Tell the people"))
        let spanish = rendered("es") { ScreenRecordingConsent.body }
        #expect(spanish.contains("Nunca se sube"))
        #expect(spanish.contains("Avísales"))
    }
}
