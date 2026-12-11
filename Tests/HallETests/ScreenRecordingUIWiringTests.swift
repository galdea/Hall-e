import Testing
import Foundation
@testable import HallE

// Slice UI, the integration pass. `ScreenRecordingUITests` pins the control's
// copy and its state table; this file pins the three things that pass found
// broken and that no pure-copy test can see:
//
//   1. the clip count a destructive confirmation quotes is taken from the
//      folder, so it cannot promise a video that was already deleted;
//   2. the app drives ONE screen-recording controller — the one
//      `ScreenRecorderCenter.installLive()` wired to the capture engine and to
//      ADR 0011 D8's settle gates — and never a second one of its own;
//   3. every string this pass added exists in both languages.
//
// Nothing here opens a window: the count is a file-system fact, the controller
// identity is a reference comparison, and the copy is pure.

@Suite("Screen recording · what the delete confirmation counts")
struct ScreenRecordingDeleteCountTests {
    /// A session folder under a temporary root, so nothing reaches the real
    /// library. The clip files are empty: `rebuild` reads names and sizes, and
    /// a zero-byte file is a legitimate (if useless) clip.
    private func makeFolder(clipNames: [String]) throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("halle-ui-wiring-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in clipNames {
            try Data().write(to: root.appendingPathComponent(name))
        }
        return root
    }

    /// The count the confirmation quotes comes from `ScreenClipStore.rebuild`,
    /// which starts from the files. That is what makes recomputing it at the
    /// moment the dialog opens a complete fix: a clip whose file is gone stops
    /// being counted even when a stale `session.screenClips` still names it.
    @Test func aDeletedFileStopsBeingCounted() throws {
        let folder = try makeFolder(clipNames: ["screen-01-light.mp4", "screen-02-hd.mp4"])
        defer { try? FileManager.default.removeItem(at: folder) }
        // The metadata a stale view would still be holding: both clips.
        let recorded = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light),
                        ScreenClip(fileName: "screen-02-hd.mp4", quality: .highDefinition)]

        #expect(ScreenRecordingNotice.count(for: ScreenClipStore.rebuild(recorded: recorded, in: folder)) == 2)

        try FileManager.default.removeItem(at: folder.appendingPathComponent("screen-02-hd.mp4"))

        // Same stale metadata, one file fewer: the count follows the folder.
        #expect(ScreenRecordingNotice.count(for: ScreenClipStore.rebuild(recorded: recorded, in: folder)) == 1)
    }

    /// The other direction, which the old `.task(id:)` also missed: a clip
    /// recorded after the detail opened must be counted, although the session
    /// value the view holds has never heard of it.
    @Test func aClipRecordedAfterwardsIsCounted() throws {
        let folder = try makeFolder(clipNames: [])
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(ScreenClipStore.rebuild(recorded: nil, in: folder).isEmpty)

        try Data().write(to: folder.appendingPathComponent("screen-01-light.mp4"))

        let clips = ScreenClipStore.rebuild(recorded: nil, in: folder)
        #expect(clips.count == 1)
        #expect(ScreenRecordingCopy.sessionDeleteClipsSentence(count: clips.count) != nil)
    }

    /// The sentence the confirmation appends, at the three counts that matter.
    /// Zero must append nothing at all, so a meeting without video keeps the
    /// confirmation it has today, word for word.
    @Test func theAppendedSentenceMatchesTheCount() {
        #expect(ScreenRecordingCopy.sessionDeleteClipsSentence(count: 0) == nil)
        let one = ScreenRecordingCopy.sessionDeleteClipsSentence(count: 1)
        let three = ScreenRecordingCopy.sessionDeleteClipsSentence(count: 3)
        #expect(one != nil && three != nil)
        #expect(one != three)
        #expect(three?.contains("3") == true)
    }
}

@Suite("Screen recording · one controller for the app", .serialized)
@MainActor
struct ScreenRecordingControllerIdentityTests {
    /// A Center with no engine: its controller keeps CORE's unavailable
    /// backend, which is all this test needs — the question is *which object*
    /// the UI drives, not what it can record.
    private func makeCenter() -> ScreenRecorderCenter {
        ScreenRecorderCenter(engine: nil,
                             context: { ScreenRecordingContext(isMacAppStore: false) },
                             recordClip: { _, _ in true },
                             removeClip: { _, _ in })
    }

    /// The defect this pass fixes. `ScreenRecordingCenter` used to build its
    /// own controller at `init` on `backendFactory`'s stand-in backend, so the
    /// control in the popover drove an object the capture engine, the refile
    /// gate and the terminate guard had never heard of — and the real
    /// controller `installLive()` built sat unused.
    @Test func theUIDrivesTheInstalledController() {
        let installed = makeCenter()
        ScreenRecorderCenter.install(installed)
        defer { ScreenRecorderCenter.install(nil) }

        #expect(ScreenRecordingCenter.shared.controller === installed.controller)
    }

    /// Resolved on every read, not captured once: `ScreenRecordingCenter.shared`
    /// is lazy, and a view that touches it before `applicationDidFinishLaunching`
    /// reaches `installLive()` must not latch the engine-less stand-in forever.
    @Test func anInstallAfterTheFirstReadStillWins() {
        ScreenRecorderCenter.install(nil)
        let before = ScreenRecordingCenter.shared.controller

        let installed = makeCenter()
        ScreenRecorderCenter.install(installed)
        defer { ScreenRecorderCenter.install(nil) }

        #expect(ScreenRecordingCenter.shared.controller === installed.controller)
        #expect(ScreenRecordingCenter.shared.controller !== before)
    }

    /// Adopting must not re-wire the controller. `ScreenRecorderCenter.wire()`
    /// owns `onClipStarted` / `onClipFinished`, and those closures carry the
    /// folder fallback and the offset merge a clip needs on its way into
    /// `session.json`; overwriting them would lose both silently.
    @Test func adoptingLeavesTheEnginesOwnCallbacksAlone() {
        let installed = makeCenter()
        var started = 0
        installed.controller.onClipStarted = { _ in started += 1 }
        ScreenRecorderCenter.install(installed)
        defer { ScreenRecorderCenter.install(nil) }

        let adopted = ScreenRecordingCenter.shared.controller
        adopted.onClipStarted?(ScreenClip(fileName: "screen-01-light.mp4", quality: .light))

        #expect(started == 1)
    }
}

@Suite("Screen recording · the menu-bar menu")
struct ScreenRecordingMenuStateTests {
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    private func state(available: Bool = true, meeting: Bool = false,
                       clip: Bool = false, elapsed: TimeInterval = 0,
                       consent: Bool = true) -> ScreenRecordingMenuState {
        ScreenRecordingMenuState(isAvailable: available, isMeetingRecording: meeting,
                                 isRecordingClip: clip, elapsed: elapsed, hasConsent: consent)
    }

    /// ADR 0011 D2: the Mac App Store build is gated off entirely, so the menu
    /// gains nothing — not even the disabled item.
    @Test func theMacAppStoreMenuIsUntouched() {
        #expect(state(available: false, meeting: true).items.isEmpty)
        #expect(state(available: false, clip: true).items.isEmpty)
    }

    /// ADR 0011 *Consequences*: a user who never records a screen sees exactly
    /// one extra, disabled-until-recording item.
    @Test func withoutAMeetingThereIsOneDisabledItem() {
        #expect(state(meeting: false).items == [.unavailable])
    }

    /// Rewritten on purpose. This used to pin
    /// `[.record(.light), .record(.highDefinition)]` — two peer items and no
    /// default at all, so the menu made the quality a mandatory question. That
    /// is the one place the owner's "it quietly asked me which quality" is
    /// literally true. ADR 0011 D4 is satisfied either way: Light is still
    /// preselected every time, still rebuilt on every open and still never
    /// written back — it is simply clickable now.
    @Test func aRunningMeetingOffersOneDefaultThatRecords() {
        #expect(state(meeting: true).items == [.recordDefault, .record(.highDefinition)])
        #expect(state(meeting: true).items.first?.isAlternate == false)
        #expect(state(meeting: true).items.last?.isAlternate == true)
    }

    /// The menu's default item says only "Record screen" — it asks nothing, so
    /// its title carries no quality and no ellipsis.
    @Test func theDefaultItemsTitleIsJustTheAction() {
        #expect(rendered("en") { ScreenRecordingCopy.menuTitle(.recordDefault) } == "Record screen")
        #expect(rendered("es") { ScreenRecordingCopy.menuTitle(.recordDefault) } == "Grabar pantalla")
        #expect(!rendered("en") { ScreenRecordingCopy.menuTitle(.recordDefault) }.contains("…"))
    }

    /// `startScreenClip` used to open the popover and record nothing when the
    /// one-time reminder had never been answered, under a title that said
    /// "Record screen · light". The unanswered case has its own item now, and
    /// its title says the reminder comes first.
    @Test func anUnansweredReminderGetsItsOwnItemRatherThanASilentRecordItem() {
        #expect(state(meeting: true, consent: false).items == [.needsConsent])
        let title = rendered("en") { ScreenRecordingCopy.menuTitle(.needsConsent) }
        #expect(title.hasSuffix("…"), "it opens something rather than recording")
        #expect(title.lowercased().contains("reminder"))
    }

    /// Consent is only asked about once a meeting is running: with no meeting
    /// the disabled item still wins, because that is the first thing to fix.
    @Test func withoutAMeetingTheReminderItemIsNotOffered() {
        #expect(state(meeting: false, consent: false).items == [.unavailable])
    }

    /// ADR 0011 §4: while a clip runs the menu's whole job is to stop it, and
    /// to say how long it has been going.
    @Test func aRunningClipOffersOnlyStopWithItsElapsedTime() {
        let items = state(meeting: true, clip: true, elapsed: 83).items
        #expect(items == [.stop(elapsed: 83)])
        let title = rendered("en") { ScreenRecordingCopy.menuTitle(items[0]) }
        #expect(title.contains("01:23"))
    }

    /// Every title this menu can show, in both languages. A menu title is baked
    /// in at build time rather than resolved by SwiftUI, which is exactly why
    /// `SpanishParityTests` exists for the rest of this menu.
    @Test func everyMenuTitleIsTranslated() {
        let items: [ScreenRecordingMenuState.Item] =
            [.stop(elapsed: 5), .recordDefault, .record(.light), .record(.highDefinition),
             .needsConsent, .unavailable]
        for item in items {
            let english = rendered("en") { ScreenRecordingCopy.menuTitle(item) }
            let spanish = rendered("es") { ScreenRecordingCopy.menuTitle(item) }
            #expect(!english.isEmpty && !spanish.isEmpty)
            #expect(english != spanish)
        }
    }

    /// The default argument has to leave the existing menu byte-identical, or
    /// `SpanishParityTests`' pinned item list would be the thing that noticed.
    @MainActor
    @Test func omittingTheScreenStateChangesNothing() {
        let without = StatusItemController.makeMenu(nextMeeting: nil, isRecording: false,
                                                    recordingTitle: nil, target: nil).items.map(\.title)
        let explicitlyEmpty = StatusItemController.makeMenu(
            nextMeeting: nil, isRecording: false, recordingTitle: nil, target: nil,
            screen: state(available: false)).items.map(\.title)
        #expect(without == explicitlyEmpty)
        #expect(!without.contains { $0.contains("pantalla") || $0.lowercased().contains("screen") })
    }

    /// The built menu, not just the item list: exactly one screen item records
    /// on a plain click, and the other quality is behind Option so it is never
    /// a question the owner has to answer first.
    @MainActor
    @Test func theStatusMenuHasOneDefaultScreenItemAndOneAlternate() {
        let menu = StatusItemController.makeMenu(nextMeeting: nil, isRecording: true,
                                                 recordingTitle: "Weekly sync", target: nil,
                                                 screen: state(meeting: true))
        let screenItems = menu.items.filter {
            $0.title.lowercased().contains("record screen") || $0.title.lowercased().contains("grabar pantalla")
        }
        #expect(screenItems.count == 2)
        let plain = screenItems.filter { !$0.isAlternate }
        #expect(plain.count == 1)
        #expect(plain.first?.action != nil)
        #expect(plain.first?.isEnabled == true)
        #expect(screenItems.last?.isAlternate == true)
        #expect(screenItems.last?.keyEquivalentModifierMask == [.option])
    }

    /// The unanswered-reminder item is live — it opens the reminder — rather
    /// than disabled or silently doing nothing.
    @MainActor
    @Test func theReminderItemIsEnabledAndCarriesAnAction() {
        let menu = StatusItemController.makeMenu(nextMeeting: nil, isRecording: true,
                                                 recordingTitle: nil, target: nil,
                                                 screen: state(meeting: true, consent: false))
        let entry = menu.items.first { $0.title.lowercased().contains("record screen")
            || $0.title.lowercased().contains("grabar pantalla") }
        #expect(entry?.action != nil)
        #expect(entry?.isEnabled == true)
    }

    /// The disabled item must actually be disabled, and must carry no action —
    /// a menu item that looks pressable and does nothing is worse than one that
    /// says why it cannot be used.
    @MainActor
    @Test func theDisabledItemCarriesNoAction() {
        let menu = StatusItemController.makeMenu(nextMeeting: nil, isRecording: false,
                                                 recordingTitle: nil, target: nil,
                                                 screen: state(meeting: false))
        let entry = menu.items.first { $0.title.lowercased().contains("record screen")
            || $0.title.lowercased().contains("grabar pantalla") }
        #expect(entry != nil)
        #expect(entry?.action == nil)
        #expect(entry?.isEnabled == false)
    }
}

@Suite("Screen recording · the strings this pass added")
struct ScreenRecordingUIWiringCopyTests {
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    private func clip() -> ScreenClip {
        ScreenClip(fileName: "screen-02-hd.mp4", quality: .highDefinition)
    }

    /// Every accessibility label added here is bilingual and actually differs
    /// between the two languages — a label that forgot `PublicUICopy.text`
    /// reads identically in both, which is the failure this catches.
    @Test func everyAccessibilityLabelIsTranslated() {
        let english = rendered("en") {
            [ScreenRecordingCopy.recordAccessibilityLabel,
             ScreenRecordingCopy.elapsedAccessibilityLabel(65),
             ScreenRecordingCopy.playAccessibilityLabel(clip()),
             ScreenRecordingCopy.revealAccessibilityLabel(clip()),
             ScreenRecordingCopy.deleteAccessibilityLabel(clip())]
        }
        let spanish = rendered("es") {
            [ScreenRecordingCopy.recordAccessibilityLabel,
             ScreenRecordingCopy.elapsedAccessibilityLabel(65),
             ScreenRecordingCopy.playAccessibilityLabel(clip()),
             ScreenRecordingCopy.revealAccessibilityLabel(clip()),
             ScreenRecordingCopy.deleteAccessibilityLabel(clip())]
        }
        #expect(english.count == spanish.count)
        for (en, es) in zip(english, spanish) {
            #expect(!en.isEmpty && !es.isEmpty)
            #expect(en != es)
        }
    }

    /// ADR 0011 *Security*: a label VoiceOver speaks is as public as a rendered
    /// one. It may name the clip's own file; it may never name an app, a window
    /// title or a path.
    @Test func aPerClipLabelNamesTheFileAndNothingElse() {
        for language in ["en", "es"] {
            let labels = rendered(language) {
                [ScreenRecordingCopy.playAccessibilityLabel(clip()),
                 ScreenRecordingCopy.revealAccessibilityLabel(clip()),
                 ScreenRecordingCopy.deleteAccessibilityLabel(clip())]
            }
            for label in labels {
                #expect(label.contains("screen-02-hd.mp4"))
                #expect(!label.contains("/"))
                #expect(!label.contains("Users"))
            }
        }
    }

    /// The split button's primary action records Light, so its label has to
    /// say Light — in both languages, and from the preset table rather than a
    /// hand-written word that could drift from `ScreenClipQuality.default`.
    @Test func theRecordLabelNamesTheQualityItRecordsIn() {
        for language in ["en", "es"] {
            let label = rendered(language) { ScreenRecordingCopy.recordAccessibilityLabel }
            let quality = rendered(language) { ScreenClipQuality.default.displayName }
            #expect(label.contains(quality))
        }
    }

    /// The elapsed-time label is a spoken sentence, not the bare `mm:ss` the
    /// monospaced digits show.
    @Test func theElapsedLabelIsASentence() {
        let label = rendered("en") { ScreenRecordingCopy.elapsedAccessibilityLabel(65) }
        #expect(label.contains("01:05"))
        #expect(label != "01:05")
    }
}
