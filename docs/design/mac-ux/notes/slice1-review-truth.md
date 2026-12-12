# Slice 1 — adversarial review of the working-tree diff

Scope: `git diff HEAD -- Sources Tests` in this worktree, plus the untracked
`Sources/HallE/Recording/RecordingQuickStart.swift`,
`Tests/HallETests/RecordingQuickStartTests.swift` and
`Tests/HallETests/UISnapshotRenderTests.swift`. Read-only review; no source or
test file was modified. Lens: can a user believe something is recording when it
is not, or lose a recording.

Verification run (scratch path only, no second build directory):

```
swift test --scratch-path .build-macux -j 4 \
  --filter 'ScreenRecord|RecordingQuickStart|SpanishParity'
→ 238 tests in 24 suites passed, 1.128 s
df -h / → 3.9 Gi free, before and after
```

Everything below is from reading the code. Nothing was run against the live
app, the real `SCContentSharingPicker`, a real permission refusal, a real
system-audio tap or a real notification.

**Verdict: FAIL.**

---

## P1 — a surface that sends no *complete* frame within five seconds now loses its recording

`Sources/HallE/Recording/Screen/ScreenRecorderSession.swift:289-292`, with the
frame filter at `Sources/HallE/Recording/Screen/ScreenCaptureBackendLive.swift:302-311`.

The stream output handler accepts a sample only when
`SCFrameStatus(rawValue:) == .complete`; idle, blank and suspended frames are
dropped. `writer.hasMedia` and `firstFrameUptime` therefore both track *complete*
frames, not elapsed time.

Before this diff, the five-second wait was a wait for a **precise offset** and
nothing else. The clip was published and recorded regardless, and a frame that
arrived later still supplied its offset when the file closed. The code still says
so, in two comments this diff left untouched:

- `ScreenRecorderSession.swift:138-140` — "How long `start` waits for the first
  frame before giving up on a precise offset. **A clip is still recorded**; the
  offset is simply stamped late."
- `ScreenRecorderSession.swift:271-272` — "A late first frame can still supply
  its exact offset when the file closes."

After this diff the same five seconds is a hard abort: `closeActiveClip()` →
`writer.cancel()` → `onClipAbandoned` → the file is deleted and its index entry
withdrawn → `throw .noPictureReceived` → the control says "No picture arrived
from the window or screen you chose, so nothing was recorded."

Failure scenario: the owner picks a surface that produces no complete frame in
the first five seconds — a window on another Space, a fully occluded or
minimised window, a display that has just gone to sleep, a slow remote display.
The old build recorded it and stamped the offset late; this build throws the
file away and tells the owner nothing was recorded. The recording is gone.

The test that pinned the old contract was rewritten to pin the new one
(`Tests/HallETests/ScreenRecorderEngineTests.swift:19` —
`aStartThatNeverGetsAFrameFailsRatherThanClaimingToRecord`), so nothing in the
suite flags the parity break. The report lists eight deliberate test rewrites but
does not call this one a behaviour change for a *recoverable* surface.

Not verified: how often a real `SCStream` goes five seconds without a complete
frame. SCK normally emits a complete first frame promptly, so the probability may
be low — but the failure mode is a destroyed recording, and the slice's own
comments still promise the opposite.

Minimal fix: keep the abort only for the case the engine can prove — the stream
was never started or already died — and otherwise restore the old contract:
publish the clip with `startedAtUptime: nil` after the timeout, and let
`closeActiveClip`'s existing `hasMedia` check discard it at stop if no frame ever
arrived. If the hard abort is wanted, raise `firstFrameTimeout` well above five
seconds and update both comments.

Second, smaller leak on the same lines: `_ = await closeActiveClip()` discards
its result. `closeActiveClip` re-checks `hasMedia` *after* `streamer.stop()`
(`:343-354`), so a complete frame landing in that window produces a finished,
sized `ScreenClip` that is thrown away — a finished `.mp4` in the session folder
with no `session.json` entry, while the UI says nothing was recorded. Minimal
fix: if `closeActiveClip()` returns a clip, publish it through
`onClipSelfFinished` instead of throwing.

---

## P1 — the menu-bar "choosing a screen" state is unreachable in the app

`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:536-549`
(`ScreenRecordingCenter.start`), `:616-619` (`publish`), with
`Sources/HallE/MenuBar/StatusItemController.swift:41-45`.

Grepped across `Sources`: `setRecordingIndicator` is called from exactly two
places, both `NotificationCenter` observers in `StatusItemController` for
`.halleRecordingChanged` and `.halleScreenRecordingChanged`. There is no
`withObservationTracking` anywhere in `Sources`. `.halleScreenRecordingChanged`
is posted from exactly two places: `ScreenRecordingCenter.publish()`
(`ScreenRecordingViews.swift:618`) and the clip-delete path (`:1061`).

In `start(quality:)` the sequence is:

```
publish()                           // :540 — state is still .idle / .failed
let folder = controller.sessionFolder
await controller.start(quality:)    // sets .choosingSurface, then awaits the picker
syncTicker(); publish()             // :549 — state is already .recording / .failed
```

Nothing publishes between `state = .choosingSurface`
(`ScreenRecordingController.swift:387`) and the picker resolving; the
controller's `state` has no `didSet`.

Failure scenario: a meeting is recording, the owner picks *Record screen*, the
system picker takes focus and the transient popover closes — the exact failure
the slice exists for. For the whole time the picker is open the menu bar keeps
the red `record.circle.fill` and the tooltip "Imba-Context is recording". The new
`rectangle.dashed` icon, "Imba-Context · choosing a screen" and "Imba-Context is waiting for
you to choose a window or screen" never render.

`SpanishParityTests.theStatusItemAnnouncesChoosingAScreenSeparately` and
`theStatusItemToolTipCoversTheThreeNonIdleScreenStates`
(`Tests/HallETests/SpanishParityTests.swift:562-596`) call
`statusImage(screenBusy:)` and `screenToolTip(busy:)` directly, so they pass over
code the app never reaches. "All four variants open and unclipped" is about
rendered PNGs of pure functions, not about the live path.

**Same root cause, and this one does mislead:** the publish at `:540` happens
while `controller.state` is still the *previous* `.failed(X)`, so
`notifyIfNothingShowsTheProblem` (`StatusItemController.swift:127-146`) sees
`problem == X == lastNotifiedScreenProblem`, returns early, and never resets
`lastNotifiedScreenProblem` — it is only cleared when `problem` is `nil`. So:
dismiss the picker (notification posted), press *Try again*, dismiss it again →
`.failed(.pickerDismissed)` again → `shouldNotify` is false → **no second
notification**. And because a `.failed` state is neither `isRecordingClip` nor
`isBusy`, the status icon is unchanged too. With the popover closed, the repeated
failure is completely silent.

Minimal fix for both: give `ScreenRecordingController` a
`var onStateChanged: (() -> Void)?` fired from `state { didSet { … } }`, wired to
`ScreenRecordingCenter.publish()` in `ScreenRecorderCenter.wire()`
(`ScreenRecorderCenter.swift:83`) and in `ScreenRecordingCenter.controller`'s
fallback branch (`ScreenRecordingViews.swift:412-440`). That makes
`.choosingSurface` visible and gives the problem a clean `nil` pass before the
retry.

---

## P2 — a write failure or a refused index is dropped on the path that matters

`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:498-506`
(`ScreenRecordingCenter.model`), `:594-599` (`reportClipProblem`),
`Sources/HallE/Recording/Screen/ScreenRecordingController.swift:483-486`
(`report`), `Sources/HallE/Recording/Screen/ScreenRecorderCenter.swift:142-145`
(`record(_:in:)`).

`model` applies `writeFailure` **only when `model.message == nil`**, i.e. only
when the controller is `.idle`. `report` begins `guard !state.isBusy`, and all
three of its real callers fire while the state is busy:

1. `onClipWriteFailure` from `closeActiveClip` inside `backend.stop()`
   (`ScreenRecorderSession.swift:360`) — controller is `.finishing`.
2. The same callback from `finalizeFromEngine`
   (`ScreenRecorderSession.swift:312-322`) — controller is `.recording`.
3. `.clipNotRecorded` from `controller.onClipFinished`
   (`ScreenRecorderCenter.swift:142-145`) — `stop()` calls `onClipFinished?` at
   `ScreenRecordingController.swift:467`, **before** `refreshIdle()` at `:468`.

Two concrete losses:

- **The ordinary end of a meeting.** `RecordingService.stop` →
  `afterClosingClips` → `ScreenRecorderCenter.settle()` →
  `controller.meetingRecordingWillStop()` → `controller.stop()` directly. By then
  `RecordingService.isRecording` is false (`stop` sets `.stopping` at
  `RecordingService.swift:564`), so `refreshIdle()` lands on
  `.unavailable(noMeetingReason)`, not `.idle`. `model.message` is therefore
  non-nil and both `writeFailure` and `writeFailureProblem` are dropped. A clip
  whose `AVAssetWriter` ended in `.failed`, or whose metadata could not be
  written to `session.json`, is listed in the meeting as an ordinary clip and the
  owner is never told. This is the dominant path — write problems are discovered
  at close, and close usually happens when the meeting stops.
- **Stream death plus a bad writer.** `onClipWriteFailure` (sets `writeFailure`,
  `report` no-ops) → `onClipSelfFinished` (the clip is indexed normally) →
  `onStreamFailure` → `handleStreamFailure` sets
  `.failed(message: "…the shared window or display is gone", problem: .streamEnded)`.
  `model.message` is non-nil, so the write failure is again dropped.

`ScreenRecordingControllerTests.aWriteFailureReportedAfterTheStopIsStillSaidOutLoud`
(`Tests/HallETests/ScreenRecordingControllerTests.swift:201-212`) calls
`controller.report` by hand from `.idle`, which is the one state the app never
reaches it in, so it passes while the real route does not work. The doc comment
"The message replaces whatever idle state the stop landed on"
(`ScreenRecordingController.swift:479-482`) is false as written.

Related, and worth stating because it undercuts the whole "it keeps saying so"
claim: `refreshAvailability` (`ScreenRecordingController.swift:348-357`) replaces
**any** `.failed` with `.unavailable` as soon as `unavailableReason` is non-nil,
and `ScreenRecordingCenter` calls it on every `.halleRecordingChanged`
(`ScreenRecordingViews.swift:621-627`). So every new failure sentence — picker
dismissed, no picture, permission denied — is wiped the instant the meeting
stops. Only `attemptedFolders` survives, and see the next finding.

Minimal fix: let `writeFailure` outrank a non-`nil` message in `model`, and call
`refreshIdle()` before `onClipFinished?(clip)` in `ScreenRecordingController.stop()`.

---

## P2 — "a screen recording was attempted and nothing was saved" disappears when the meeting is filed

`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:542-548`
(`attemptedFolders.insert`), `:601-603` (`attemptedWithoutAClip(in:)`),
`:953-960` (`ScreenClipsSection`).

The set is keyed by `controller.sessionFolder.standardizedFileURL.path` and read
back as `session.folderURL.standardizedFileURL.path`.
`RecordingSession.folderURL` is derived from `folderPath ?? slug`
(`Sources/HallE/Recording/RecordingSession.swift:125-133`), and
`RecordingLibrary.fileByContent` → `refile` moves the session to
`<project>/<name>` after transcription (`RecordingLibrary.swift:15-40`; the
`settleBeforeRefiling` gate exists precisely because that move happens).

Failure scenario: the owner starts a meeting, presses *Record screen*, dismisses
the picker by accident, the meeting runs and stops. While the meeting is live the
line shows. Once the pipeline refiles the folder the lookup misses, and the
finished meeting is again byte-identical to one nobody ever tried to record —
which is the exact moment the report names as "when the owner's lost meeting was
actually discovered". The set is memory-only, so a relaunch also drops it.

Minimal fix: key `attemptedFolders` by `RecordingService.shared.currentSession?.id`
(stable across refile) and read it in `ScreenClipsSection` by `session.id`.

---

## P2 — one-click recording commits to Mac audio with no precheck and no fallback

`Sources/HallE/Recording/RecordingQuickStart.swift:145-155`
(`startWithDefaults` → `MeetingAudioPresentation.defaultSource`),
`Sources/HallE/Recording/RecordingService.swift:321-354`.

`defaultSource` is `.computer` whenever `offersMacAudio`. `.computer`
`includesOutput`, so `start` takes the system-audio branch: `beginOutputCapture`,
then up to four seconds waiting for `captureHealth.wroteFrames`, and on failure
`fail(RecordingService.outputStartError)` — which aborts the **entire** start.
The microphone track is not kept; nothing at all is recorded.

The window path this replaced ran `MacOutputCheck` and showed its phase before
Start (`NewRecordingView.start` still guards on
`outputCheck.phase != .running`), and let the owner pick *Microphone only*. The
four one-click entry points — popover (`PopoverRootView.swift:188`), status menu
(`StatusItemController.swift:320`), ⇧⌘R (`AppDelegate.swift:367-369`) and
onboarding (`OnboardingView.swift:131`) — skip the check entirely.

Failure scenario: a Mac where the system-audio tap cannot start (no grant, an
unusual output route, a `badFormat`). The owner presses Record once; four seconds
later a modal says "Recording could not start" and there is no recording of the
meeting at all, where a mic-only recording was available. Recovering means
finding *Recording options…* behind a chevron-only menu and choosing
*Microphone only*.

Also: for those four seconds the status item still shows idle and nothing on
screen says a recording is starting, which is what invites the second click that
then raises "Another recording is already starting or stopping."

Minimal fix: on the one-click path, fall back to `.microphoneOnly` with
`setMicOnlyNotice` when the output tap fails, rather than failing the whole
start; or run `MacOutputCheck` before committing to `.computer`.

---

## P2 — a capture refusal is only classified on one of two paths

`Sources/HallE/Recording/Screen/ScreenCaptureBackendLive.swift:192-199`
(`ScreenCaptureFailureClassifier`), applied only at `:289` — the catch around
`SCStream.startCapture()`.

Two uncovered routes in the same file:

- `ScreenRecorderSession.start`'s picker catch
  (`ScreenRecorderSession.swift:229-232`) rethrows whatever
  `ScreenRecorderSystemPicker.pick` threw, unclassified.
- `SCShareableContent.currentProcess` at `:255` is called with `try?` inside the
  `excludingOwnWindows` closure. If a missing grant makes it throw, the closure
  returns `nil` and `ScreenCapturePrivacy.filterForCapture` throws
  `DisplayProtectionUnavailable` (`:173-182`) — never an `SCStreamError`.

Failure scenario: the owner picks a whole display with the Screen Recording grant
missing. `ScreenRecordingProblem(from:)` falls through to `.other`
(`ScreenRecordingController.swift:79-87`), `offersRetry` is true, and the control
offers *Try again* under the sentence "Imba-Context couldn't exclude its windows from
this display. Choose a single window to record." — wrong diagnosis, wrong advice,
and a retry that will refuse identically for ever instead of *Open System
Settings*.

Not verified: which stage a real TCC denial raises; `SCError.h` is not in this
tree and no live refusal was exercised. The report already lists this as
unverified, but states the classifier covers it.

Minimal fix: apply `ScreenCaptureFailureClassifier.classify` in the picker catch
at `ScreenRecorderSession.swift:231`, and replace the `try?` at
`ScreenCaptureBackendLive.swift:255` with a `do/catch` that classifies.

---

## P2 — `Refusal` refuses a state the recorder would have accepted

`Sources/HallE/Recording/RecordingQuickStart.swift:29-36`.

`Refusal.current()` returns `.busy` for everything that is not `.idle` and not
`.recording` — including `.failed` and `.completed`. But
`RecordingService.start` explicitly accepts `.failed`
(`RecordingService.swift:225`: `if case .failed = state { currentSession = nil;
state = .idle }`) and so does `startCall` (`:400`).

Failure scenario: a start fails (microphone denied, `startOwnerChanged`, the
system-audio abort above). Within the ~500 ms before `fail()`'s deferred reset
(`RecordingService.swift:860-862`) the owner presses Record again — the most
natural thing to do straight after dismissing the failure alert. Every entry
point now raises a modal saying "Another recording is already starting or
stopping. Try again after it finishes.", which names the wrong reason for a state
the recorder would have taken.

Minimal fix: `if case .failed = RecordingService.shared.state { return nil }`
before the `.idle` check, matching what `RecordingService.start` does.

---

## P3 — the `.blocked` screen control can start the meeting's audio

`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:792`.

*Start the meeting recording* → `WorkspaceNavigation.startRecording()` →
one-click capture. It is an explicit, labelled press, so it is not the
"auto-start" ADR 0011 forbids — but it is a new route by which a control inside
the **screen** section begins **audio** capture, with the consent sentence
arriving only afterwards in the floating panel, and it inherits the Mac-audio
hard-fail above. It belongs with the two decisions the report already puts to
the owner.

## P3 — the screen tooltip hides the audio tooltip

`Sources/HallE/MenuBar/StatusItemController.swift:85-97`, used at `:105-107`.
`screenToolTip` returns non-nil whenever `problem != nil`, and
`setRecordingIndicator` uses `?? audioTip`. A screen clip that failed earlier in
a meeting whose audio is still recording ⇒ hovering reads "Imba-Context is not
recording a screen" and "Imba-Context is recording" is gone. The icon is still the red
dot, so this is confusing rather than wrong.

## P3 — a problem is marked read whenever the Workspace window is merely visible

`Sources/HallE/MenuBar/StatusItemController.swift:127-146` with
`Sources/HallE/Workspace/WorkspaceWindowController.swift:15-20`. `isOnScreen` is
`isVisible && !isMiniaturized`; it says nothing about whether the
screen-recording surface is on the visible tab. A Workspace open on Settings when
the problem lands sets `lastNotifiedScreenProblem` and suppresses the
notification for good.

## P3 — `.clipNotRecorded` is now reported at clip *start*

`Sources/HallE/Recording/Screen/ScreenRecorderCenter.swift:86-91` and `:142-145`.
`record(_:in:)` is called from `onClipStarted`, where nothing has been saved yet.
A false there sets "The video was saved but the meeting could not be updated"
while a healthy clip records, and — since `model.message` is nil in `.recording`
— would post "Imba-Context is not recording a screen" while it is. Unlikely in practice
(`recordScreenClip` compares folders by `.standardizedFileURL.path`,
`RecordingService.swift:92-98`, and `liveRecordClip` falls back to
`ScreenRecorderClipIndex.record`), so this is defensive. Fix: log at the start
call site, report only from the finish and self-finish sites.

## P3 — a second click erases a live problem message

`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:538-540`. `start()`
clears `writeFailure`/`writeFailureProblem` and publishes before
`controller.start`, which may return immediately via `guard !state.isBusy`
(`ScreenRecordingController.swift:363`). Two rapid presses wipe a genuine
write-failure sentence with nothing replacing it.

## P3 — modal alerts from an accessory app

`Sources/HallE/Recording/RecordingQuickStart.swift:160-185`. `report` and
`presentFailure` call `NSAlert.runModal()` without `NSApp.activate(…)`. Imba-Context is
a menu-bar accessory; from a status-menu item or a popover button the alert can
be ordered behind the frontmost app while Imba-Context sits in a modal loop. The
pre-existing `AdHocDiscardPrompt` has the same shape, so this is not new, but it
is now on the hot path of every refused Record. (The recording timer is *not*
stalled — it is added with `RunLoop.main.add(t, forMode: .common)` at
`RecordingService.swift:742`, and `.common` includes the modal panel mode.)

## P3 — chevron-only menus

`Sources/HallE/MenuBar/PopoverRootView.swift:189-196` and
`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:766-779` both build
`Menu { … } label: { EmptyView() }` with `.menuStyle(.borderlessButton)`. The
snapshot harness renders the SwiftUI view, not a live `NSPopover`, so neither the
hit target nor the chevron's presence is verified. In the popover this is the
*only* route to *Recording options…* — i.e. to choosing the audio source before
Start, which the P2 above makes load-bearing.

## P3 — `streamEndedWhileStarting` can contradict a clip that was saved

`Sources/HallE/Recording/Screen/ScreenRecorderSession.swift:278-284` with
`ScreenRecorderCenter.swift:101-120`. If the stream dies in the first-frame wait
*after* the writer already has media, `finalizeFromEngine` publishes a real clip
through `onClipSelfFinished` while `start` throws `streamEndedWhileStarting`. The
control says "nothing was recorded" and `ScreenRecordingCenter.start` adds the
folder to `attemptedFolders`, so the meeting shows both the saved clip and
"nothing was saved".

## P3 — the status-menu first-use ordering is unverified

`StatusItemController.readScreenRecordingReminder` (`:357-360`) posts
`.halleScreenRecordingNeedsConsent` synchronously after `showPopover()`. Whether
`ScreenRecordingConsentRow`'s `.onReceive`
(`ScreenRecordingViews.swift:858-868`) is subscribed by then — on the first ever
popover show the hosting controller's view may not have appeared — is not
exercised by any test. If it is missed, the owner lands on the collapsed row and
must press again. The report lists this as "pinned only at menu-item level";
agreed, and the runtime ordering is unverified.

## P3 — a new remembered default that changes what is recorded

`Sources/HallE/Recording/RecordingPreferences.swift:20-37`,
`MeetingAudioPresentation.swift:21-62`. `lastMeetingAudioSource` is new
persistence. It is not the screen quality ADR 0011 D4 forbids remembering, and
the one-click path ignores it, so I do not read it as a violation — but it is a
stored default that changes what a start captures, in a slice whose standing
limits say there is no remembered default. Worth the owner's explicit nod with
the other decisions.

---

## Checked and clean

- **Meeting stopped while the picker is up.** `RecordingService.stop` sets
  `state = .stopping` synchronously (`RecordingService.swift:564`) before
  `afterClosingClips` → `settle()` → `cancelPicking()`, so when the picker
  resolves `nil`, `liveContext().isMeetingRecording` is already false and
  `ScreenRecordingController.start` takes the `unavailableReason` branch
  (`:398-403`). No spurious "no window chosen" and no notification at the end of
  a meeting.
- **Two rapid clicks on Record (audio).** `RecordingService.start` sets
  `state = .preparing` before its first suspension point
  (`RecordingService.swift:235`), so the second click's `Refusal.current()` sees
  `.busy`. No double capture and no stray meeting row — `AdHocMeeting.start`
  returns before `persist` when `startCapture` yields nil
  (`AdHocMeeting.swift:180`).
- **Two rapid clicks on Record screen.** `ScreenRecordingController.start` sets
  `.choosingSurface` before its first `await` (`:387`); the second press is
  refused by the busy guard.
- **`grantConsent` / `start` race.** `acceptReminder`
  (`ScreenRecordingViews.swift:471-474`) grants before starting, both on
  `@MainActor`, so `start`'s gate sees the written preference.
- **`refreshIdle` overwriting a live clip.** `refreshAvailability` returns early
  on `state.isBusy` (`ScreenRecordingController.swift:349`), so a refresh can
  never abandon a half-written file.
- **The consent sentence reaches every one-click path.**
  `RecordingQuickStart.start` passes `enteredName: ""`, so `typedName` is nil and
  `AdHocMeeting.start` calls `askForName` whenever the capture is still running
  (`AdHocMeeting.swift:188-192`); `AdHocNameView` carries
  `RecordingConsentCopy.tellEveryone` (`AdHocNamePanelController.swift:126-127`).
  `AdHocNameView` is `.frame(width: 420)`, so `hosting.fittingSize` is well
  defined and `setContentSize` cannot collapse the panel.
- **Nothing starts screen capture without consent.** All reachable entry points —
  `recordButton`, *Try again*, `startScreenClip`, `grantConsentAndStart` — pass
  through `ScreenRecordingConsent.gate(hasConsent:)`, and
  `ScreenRecordingCenter.start` now fails closed by opening the reminder instead
  of returning silently.
- **Notification bodies.** `screenRecordingProblemBody` is `nonisolated` and
  fixed per kind; the identifier is constant and the delivered copy is removed
  before re-adding, so one problem cannot stack. The `hasApplicationBundle` guard
  protects the `lazy var center` from the bundle-less snapshot harness. (It skips
  `AppPreferences.notificationsEnabled`, but so does the existing
  `postRecordingAudioFault`, so that is consistent, not new.)
- **The render seam.** `stageRecordingForRendering` is `#if DEBUG` and has exactly
  one caller, `Tests/HallETests/UISnapshotRenderTests.swift:486`.
- **Main-menu rebuild frequency.** `.halleRecordingChanged` is posted from
  `RecordingService.state`'s `didSet` (`RecordingService.swift:12-18`) and a
  handful of library paths, never per tick, so rebuilding `NSApp.mainMenu` on it
  is cheap. `AppDelegate` has no `validateMenuItem`, so the ⇧⌘R item with an
  explicit target and action is enabled.

## Not verified

The live `SCContentSharingPicker`; a real permission refusal; real notification
delivery; ⇧⌘R as a key press; `NSPanel.setContentSize` at runtime; the rendering
and hit target of either chevron-only `Menu` in a live `NSPopover` or `NSMenu`;
the real `SCStream` frame cadence for a static surface; a real system-audio tap
failure. The offscreen snapshot harness renders SwiftUI views, not AppKit
windows, so none of the AppKit-level claims in the report are covered by it.
