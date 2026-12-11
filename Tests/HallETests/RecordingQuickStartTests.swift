import Testing
import Foundation
import AppKit
@testable import HallE

/// Slice 1B: one click starts a recording, and nothing it skips is a decision
/// the owner has to make.
///
/// Everything here is pure. `RecordingQuickStart.start` itself needs a
/// microphone, a session folder and an account, so what is pinned is the three
/// rules around it: which source a one-click start uses, what a refusal says,
/// and that the consent notice travels with the start rather than staying
/// behind in the window that no longer opens.
@Suite("Recording · the one-click start")
struct RecordingQuickStartTests {
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    // MARK: - The remembered source

    /// A source round-trips through the preference's string form. The
    /// preference itself is never written here: other suites run in parallel
    /// against the same `UserDefaults`.
    @Test func everySourceSurvivesBeingStoredAndReadBack() {
        let running: Set<String> = ["com.google.Chrome"]
        for source in [MeetingAudioSource.microphoneOnly, .computer, .application("com.google.Chrome")] {
            let restored = MeetingAudioPresentation.restored(MeetingAudioPresentation.stored(source),
                                                             offersMacAudio: true,
                                                             runningBundleIDs: running)
            #expect(restored == source)
        }
    }

    /// Validated on read, not trusted: the app it names may have been closed
    /// since, and a start that fails is worse than a start from the default.
    @Test func aRememberedAppThatIsNoLongerRunningFallsBackToTheDefault() {
        let stored = MeetingAudioPresentation.stored(.application("com.google.Chrome"))
        #expect(MeetingAudioPresentation.restored(stored, offersMacAudio: true, runningBundleIDs: [])
                == .computer)
    }

    /// Mac audio is not available in every build, and an `.application` source
    /// is a Mac-audio source.
    @Test func aRememberedMacAudioSourceFallsBackWhereMacAudioIsUnavailable() {
        for stored in [MeetingAudioPresentation.stored(.computer),
                       MeetingAudioPresentation.stored(.application("com.google.Chrome"))] {
            #expect(MeetingAudioPresentation.restored(stored, offersMacAudio: false,
                                                      runningBundleIDs: ["com.google.Chrome"])
                    == .microphoneOnly)
        }
    }

    /// Nothing remembered yet — the first launch, and every launch before this
    /// slice — is exactly today's behaviour.
    @Test func nothingRememberedIsTheComputedDefault() {
        // Asserted against the rule's own inputs, not against
        // `defaultSource` — which reads this machine's build, so the old form
        // was satisfied by any answer at all wherever Mac audio is missing.
        #expect(MeetingAudioPresentation.restored(nil, offersMacAudio: true, runningBundleIDs: [])
                == .computer)
        #expect(MeetingAudioPresentation.restored(nil, offersMacAudio: false, runningBundleIDs: [])
                == .microphoneOnly)
        // Junk in the preference is not a crash and not a failed start.
        #expect(MeetingAudioPresentation.restored("not a source", offersMacAudio: true,
                                                  runningBundleIDs: []) == .computer)
    }

    /// And the remembered source is the *window's* opening value, never the
    /// one-click path's. The one-click path names no source anywhere, so a
    /// remembered `.microphoneOnly` would drop every other voice in the
    /// meeting and a remembered `.application(X)` would record X instead of
    /// the call — silent wrong recordings, which is what this slice removes.
    @Test func theOneClickPathUsesTheWidestSourceRatherThanTheRememberedOne() {
        let remembered = MeetingAudioPresentation.stored(.microphoneOnly)
        #expect(MeetingAudioPresentation.restored(remembered, offersMacAudio: true,
                                                  runningBundleIDs: []) == .microphoneOnly)
        // What `startWithDefaults` actually passes, on a build that can do it.
        #expect(MeetingAudioPresentation.defaultSource
                == (MeetingAudioPresentation.offersMacAudio ? .computer : .microphoneOnly))
        #expect(MeetingAudioPresentation.defaultSource != .microphoneOnly
                || !MeetingAudioPresentation.offersMacAudio)
    }

    // MARK: - Refusals

    /// Three starts that used to open a different window, or nothing at all,
    /// with no explanation. The worst was "you are already recording": the
    /// owner asked for a recording and got the Workspace.
    @Test func everyRefusalSaysWhyInBothLanguages() {
        for refusal in [RecordingQuickStart.Refusal.signedOut, .alreadyRecording, .busy] {
            let english = rendered("en") { refusal.message }
            let spanish = rendered("es") { refusal.message }
            #expect(!english.isEmpty && !spanish.isEmpty)
            #expect(english != spanish, "\(refusal) is not translated")
        }
        #expect(rendered("en") { RecordingQuickStart.Refusal.alreadyRecording.message }
                .lowercased().contains("already recording"))
    }

    /// `.failed` is a state `RecordingService.start` clears and starts from,
    /// so refusing it here told the owner "another recording is already
    /// starting or stopping" for the press that most naturally follows a
    /// failure alert — wrong, and nothing they could act on.
    @MainActor
    @Test func aStartIsAllowedFromTheStatesTheRecorderItselfAccepts() {
        #expect(RecordingQuickStart.Refusal.accepts(.idle))
        #expect(RecordingQuickStart.Refusal.accepts(.failed("the microphone was busy")))
        for state in [RecordingState.preparing, .recording, .stopping, .completed] {
            #expect(!RecordingQuickStart.Refusal.accepts(state), "\(state) is not a state to start from")
        }
    }

    // MARK: - The microphone fallback

    /// One click commits to the widest source, and on a Mac where the
    /// system-audio tap cannot start that used to abort the whole recording
    /// four seconds in — no meeting recorded at all, where a microphone-only
    /// one was there for the taking. The window this path replaced let the
    /// owner pick *Microphone only*; one click makes that choice itself.
    @MainActor
    @Test func aRefusedMacAudioTapFallsBackToTheMicrophone() {
        #expect(RecordingQuickStart.fallbackSource(after: RecordingService.outputStartError,
                                                   source: .computer) == .microphoneOnly)
        #expect(RecordingQuickStart.fallbackSource(after: RecordingService.outputStartError,
                                                   source: .application("com.google.Chrome")) == .microphoneOnly)
    }

    /// And only for that failure. A denied microphone, a lost shared-meeting
    /// lease or a changed account would fail the retry the same way, four more
    /// seconds later; a microphone-only start has nothing to fall back to.
    @MainActor
    @Test func everyOtherFailureIsNotRetried() {
        #expect(RecordingQuickStart.fallbackSource(after: RecordingService.outputStartError,
                                                   source: .microphoneOnly) == nil)
        #expect(RecordingQuickStart.fallbackSource(after: "Microphone access denied.",
                                                   source: .computer) == nil)
        #expect(RecordingQuickStart.fallbackSource(after: nil, source: .computer) == nil)
    }

    // MARK: - The consent notice

    /// The notice is the one thing routing past the New Recording window could
    /// have dropped. It is one accessor now, rendered by the window (before
    /// Start), by the calendar consent alert, and by the floating name panel —
    /// which is the surface the one-click path opens the instant capture
    /// begins.
    @Test func theConsentNoticeIsOneSentenceInBothLanguages() {
        #expect(rendered("en") { RecordingConsentCopy.tellEveryone } == "Tell everyone before recording.")
        #expect(rendered("es") { RecordingConsentCopy.tellEveryone } == "Avisa a todos antes de grabar.")
        #expect(rendered("en") { RecordingConsentCopy.tellEveryoneNow } == "Tell everyone you are recording.")
        #expect(rendered("es") { RecordingConsentCopy.tellEveryoneNow } == "Avisa a todos que estás grabando.")
    }

    /// `AdHocMeeting.start` asks for a name only when nothing was typed up
    /// front and the capture is still running — which is exactly the one-click
    /// path, so the panel carrying the notice always appears on it. The two
    /// branches that skip the panel are a name typed in the window, which
    /// showed the notice itself, and a capture that is already over.
    @MainActor
    @Test func theOneClickPathAlwaysReachesThePanelThatCarriesTheNotice() async {
        var asked = false
        let outcome = await AdHocMeeting.start(
            enteredName: "",
            startCapture: { _, _ in UUID() },
            persist: { _ in },
            askForName: { _, _ in asked = true },
            isCapturing: { true })
        #expect(asked)
        #expect(outcome.askedForName)

        var askedAfterStop = false
        _ = await AdHocMeeting.start(
            enteredName: "",
            startCapture: { _, _ in UUID() },
            persist: { _ in },
            askForName: { _, _ in askedAfterStop = true },
            isCapturing: { false })
        #expect(!askedAfterStop, "nothing is recording, so there is nothing to disclose")
    }

    // MARK: - Labels that act

    /// Under the HIG an ellipsis-free command must act. "Start recording" now
    /// does, and the window it used to open is its own labelled item.
    @Test func theStartLabelLostItsEllipsisAndTheWindowGotItsOwn() {
        for language in ["en", "es"] {
            #expect(!rendered(language) { StatusMenuCopy.startRecording }.contains("…"))
            #expect(!rendered(language) { PopoverQuickActionCopy.startRecording }.contains("…"))
            #expect(rendered(language) { StatusMenuCopy.recordingOptions }.hasSuffix("…"))
            #expect(rendered(language) { PopoverQuickActionCopy.recordingOptions }.hasSuffix("…"))
        }
        #expect(rendered("en") { StatusMenuCopy.recordingOptions }
                != rendered("es") { StatusMenuCopy.recordingOptions })
    }

    /// The popover and the right-click menu name the same actions, so they
    /// must not drift into two wordings for one thing.
    @Test func thePopoverAndTheStatusMenuAgreeOnTheNewLabels() {
        rendered("es") {
            #expect(PopoverQuickActionCopy.startRecording == StatusMenuCopy.startRecording)
            #expect(PopoverQuickActionCopy.recordingOptions == StatusMenuCopy.recordingOptions)
        }
    }

    /// The main menu gained the app's own action, which had no keystroke at
    /// all before — no global hotkey and no menu item. The state is a
    /// parameter, not a singleton read, so both titles are checkable.
    @MainActor
    @Test func theMainMenuCarriesRecordingOnAKeyEquivalent() {
        func recordItem(isRecording: Bool) -> NSMenuItem? {
            AppDelegate.makeMainMenu(target: nil, isRecording: isRecording).items
                .compactMap(\.submenu).first { $0.title == MainMenuCopy.file }?.items.first
        }
        let idle = recordItem(isRecording: false)
        #expect(idle?.keyEquivalent == "r")
        #expect(idle?.keyEquivalentModifierMask == [.command, .shift])
        #expect(idle?.title == MainMenuCopy.startRecording)

        let live = recordItem(isRecording: true)
        #expect(live?.title == MainMenuCopy.stopRecording)
        // Same keystroke, different action: ⇧⌘R is one key for both halves.
        #expect(live?.keyEquivalent == "r")
        #expect(live?.action != idle?.action)
    }

    /// The state moves one item, not the whole menu.
    /// `.halleRecordingChanged` fires for every library change — renames,
    /// prunes, imports, deletions, every screen-clip state change — and
    /// replacing `NSApp.mainMenu` on each of them replaces the Edit menu that
    /// routes ⌘X/⌘C/⌘V to whatever text field is focused.
    @MainActor
    @Test func theRecordingItemIsUpdatedInPlaceRatherThanRebuilt() {
        let menu = AppDelegate.makeMainMenu(target: nil, isRecording: false)
        let item = try? #require(AppDelegate.recordingItem(in: menu))
        #expect(item?.title == MainMenuCopy.startRecording)
        let editMenu = menu.items.compactMap(\.submenu).first { $0.title == MainMenuCopy.edit }

        AppDelegate.applyRecordingState(to: item, isRecording: true, target: nil)

        #expect(item?.title == MainMenuCopy.stopRecording)
        #expect(item?.keyEquivalent == "r")
        // The same objects are still in place around it.
        #expect(AppDelegate.recordingItem(in: menu) === item)
        #expect(menu.items.compactMap(\.submenu).first { $0.title == MainMenuCopy.edit } === editMenu)
    }

    @Test func theMainMenuRecordingLabelsAreTranslated() {
        for make in [{ MainMenuCopy.startRecording }, { MainMenuCopy.stopRecording }] {
            #expect(rendered("en", make) != rendered("es", make))
            #expect(!rendered("es", make).isEmpty)
        }
    }
}
