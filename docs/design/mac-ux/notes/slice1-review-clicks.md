# Slice 1 adversarial review — one click to the action

Read-only review of the uncommitted working tree against `HEAD`
(`git diff HEAD -- Sources Tests`). Nothing was built, run, or changed except
this file. Paths are repo-relative. Snapshot images under
`docs/design/mac-ux/evidence/slice1/` were opened and compared with
`docs/design/mac-ux/evidence/before/`.

**Verdict: FAIL** — one P1 and seven P2s survive.

---

## 1. Click counts, in the code as it is now

| Intent | Clicks today | Before | Note |
|---|---|---|---|
| Record screen, **first use**, meeting audio running, from the popover | 3 (`Record screen — read the reminder first…` → `I told them — record` → picker) | 4 | the accept button now records; real saving of one click |
| Record screen, first use, from the status menu | 3 (right-click → `Record screen — read the reminder first…` → `I told them — record`) | 3, and the menu item recorded nothing | the item no longer lies, but see F8 |
| Record screen, **later**, popover | 1 + picker | 1 + picker | unchanged count; control reshaped, see F9 |
| Record screen, later, status menu | 2 (right-click → `Record screen`) | 2, but the menu offered two peer qualities | improved |
| Record meeting audio — popover | 1 | 2 | `Start recording` now records |
| Record meeting audio — status menu | 2 | 3 | |
| Record meeting audio — Workspace toolbar (`Sources/HallE/Workspace/WorkspaceRootView.swift:123`) | 1 | 2 | label already said `Start recording` without an ellipsis, so it was previously mislabelled and is now honest |
| Record meeting audio — onboarding `Record now` | 1 | 2 | |
| Record meeting audio — **agenda row** (`Sources/HallE/Agenda/EventRowView.swift:205`) | 2 + a mandatory Mac/mic choice | same | unchanged by this slice; see F16 |
| Stop (popover / hero card / Workspace toolbar) | 1 | 1 | |
| Stop (status menu) | 2 | 2 | |
| ⇧⌘R | keystroke, **but** the app is `.accessory`, so it only fires while a Imba-Context window is key | none | see F13 |
| Find the recording afterwards, one-click path | 2–3 (status item → `Open Workspace…` → Recordings) | 0 — the window path called `showRecording(id:)` | **regression**, F14 |

---

## 2. Findings

### F1 — P1 · A clip whose file or index write failed is reported nowhere when the meeting ends

`Sources/HallE/Recording/Screen/ScreenRecordingController.swift:479-482`,
`:466-469`, `Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:499-503`.

Three things combine:

1. `stop()` sets `state = .finishing` (`ScreenRecordingController.swift:448`) **before**
   awaiting `backend.stop()`. `onClipWriteFailure` fires inside
   `ScreenRecorderSession.closeActiveClip()`, i.e. while the state is `.finishing`.
   `report(_:message:)` begins `guard !state.isBusy else { return }` and
   `.finishing` is busy (`:129-133`) — the report is **dropped**.
2. `onClipFinished?(clip)` is called at `:467`, `refreshIdle()` at `:468`. A
   `.clipNotRecorded` report raised from inside `onClipFinished` (via
   `ScreenRecorderCenter.record(_:in:)`) sets `.failed`, and the very next line
   overwrites it.
3. The only survivor is `ScreenRecordingCenter.writeFailure`, and the model
   applies it **only if the state has nothing to say**:
   `if let writeFailure, model.message == nil`. For
   `.unavailable(reason:)` the message is the reason, so the gate is closed.

Failure scenario: the owner presses Stop on the meeting.
`meetingRecordingWillStop()` → `stop()` → `AVAssetWriter` ends in `.failed`
(truncated `.mp4`) → the report is dropped by the busy guard → `refreshIdle()`
sees the meeting has ended → `.unavailable(reason: noMeetingReason)` →
`model.message` is "Start the meeting recording first, then record the screen."
→ `writeFailure` is never shown, `model.problem` stays `nil`, the status item
is not tinted and **no notification is posted**. The owner has a broken video
file and is told nothing. This is the exact failure class the slice exists to
remove, surviving in the path ADR 0011 pins as normal
(`Tests/HallETests/ScreenRecordingControllerTests.swift:250-282`).

The test that is supposed to cover this,
`aWriteFailureReportedAfterTheStopIsStillSaidOutLoud`
(`Tests/HallETests/ScreenRecordingControllerTests.swift:~295`), calls
`controller.report(...)` by hand **after** `await controller.stop()` has
already completed and asserts `state == .idle` first. Production never
produces that ordering. The test passes while the path is broken.

Minimal fix: in `ScreenRecordingCenter.model`, let a `writeFailure` outrank an
`.unavailable` message (or at minimum always set `model.problem` and
`model.isProblem`, even when the message slot is taken), and move
`refreshIdle()` above `onClipFinished?(clip)` in
`ScreenRecordingController.stop()`. Then add a test that drives the engine's
`onClipWriteFailure` through a real `stop()` with the meeting already ended.

### F2 — P2 · `.streamEnded` and low-disk notifications contradict ADR 0011

`Sources/HallE/Notifications/NotificationScheduler.swift:152-176`.

The implementer's framing is that ADR 0011 forbids a notification that *names*
a file or surface. The ADR says more than that:

- `:667` — "**No user notification is posted for a stream error**".
- `:1073-1075` — "Stream errors, low-disk stops and recovered orphans surface
  **only in the existing in-app banner** and the clip list; `NotificationScheduler`
  is not given any of this text."
- `:1156` (the S2 acceptance row) — "a stream error finalizes the clip **and leaves
  the audio recording running** and posts no notification".

`screenRecordingProblemBody(.streamEnded)` is posted for exactly a stream
error. The low-disk stop also reaches it: the 1 GB floor stops the clip through
`handleStreamFailure` → `.streamEnded`, and the 2 GB start refusal is
`ScreenRecorderSessionError.notEnoughDiskSpace` → `.other` → "The screen
recording did not start. Open Imba-Context to see why."

`.pickerDismissed`, `.noPicture` and `.permissionDenied` are **not** stream
errors and are a defensible owner decision. The other three are a plain
violation. Minimal fix that needs no owner decision: suppress
`.streamEnded` and `.other` in `postScreenRecordingProblem`, and keep the
owner question to the three start-time kinds.

Related: the comment on
`Tests/HallETests/ScreenRecordingControllerTests.swift:~355`
("reaches the in-app banner through `state`, and never a notification") is now
false and nothing asserts it.

### F3 — P2 · A recovered start-write failure leaves a stale "nothing was updated" message and fires a notification

`Sources/HallE/Recording/Screen/ScreenRecorderCenter.swift:134-137`,
`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:560-567`.

`record(_:in:)` is now called at clip **start** as well as at finish. If the
start-time index write fails and the finish-time write succeeds,
`writeFailure` is set and never cleared — the success path returns early and
clears nothing. The owner then sees "The video was saved but the meeting could
not be updated." over a clip that is perfectly indexed, the status item is
tinted, and a notification is posted. Contrast
`ScreenRecordingCenter.makeFallbackController`
(`ScreenRecordingViews.swift:433-440`), which *does* clear `writeFailure` on
success.

Minimal fix: give `ScreenRecorderCenter` a `clearProblem` callback (or make
`reportProblem` take an optional problem) and call it on a successful
`recordClip`.

### F4 — P2 · "nothing was saved" is shown over meetings that do have a saved clip

`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:953-980`,
`:536-545`.

`attemptedFolders` is keyed by **meeting folder**, not by attempt. A meeting
with one good clip plus one later failed attempt inserts the folder, and
`content` renders the clip rows *and* then
`ScreenRecordingCopy.attemptedWithoutAClip` — "A screen recording was attempted
for this meeting and nothing was saved." — directly beneath a clip that was
saved. Minimal fix: only show the line when `items.isEmpty`, and clear the
folder from `attemptedFolders` whenever a clip is successfully recorded for it.

### F5 — P2 (owner decision) · The consent sentence is now read after capture begins, and `PRIVACY.md:47` says otherwise

`Sources/HallE/Recording/AdHocNamePanelController.swift:121-127`,
`Sources/HallE/Recording/RecordingQuickStart.swift:143-156`.

The implementer flags this. Two things sharpen it:

- The panel reads, in order: "Recording has started." (red) then "Tell everyone
  before recording." — confirmed in
  `docs/design/mac-ux/evidence/slice1/ad-hoc-name-panel-light-es.png`. The
  sentence is an instruction in the imperative that is now impossible to obey
  in time.
- `PRIVACY.md:47` states: "A recording begins only after a person acts on the
  device that will record, grants microphone access, **and confirms the
  recording notice**." The paragraph sits in the shared-meetings section but is
  written as a general property. After this change four of the five Mac entry
  points start capture with no notice shown and nothing confirmed, and the
  panel's buttons are "Skip" / "Save name", not an acknowledgement. If the
  owner accepts the change, `PRIVACY.md` has to change with it.

### F6 — P2 (owner decision) · The screen control's blocked state now starts the meeting's audio in one click

`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:788-795`.

ADR 0011 `:545-550`: with no capture running the action is "visible but
disabled, **with one line of explanation**". The blocked state now also carries
a live `Start the meeting recording` link which, since
`WorkspaceNavigation.startRecording()` was rewired, **immediately begins
recording audio** with no window, no source shown and no consent sentence
before it. It is an explicit click, so it is not an auto-start, but it is a new
recording-start affordance inside the screen control, and it sits two rows
below an identical `Start recording` button (see
`docs/design/mac-ux/evidence/slice1/popover-day-light-en.png`, which shows both
in the same section). Either drop the link or make it `Recording options…`.

### F7 — P2 (unverified against real ScreenCaptureKit) · The 5-second first-frame timeout now destroys the clip

`Sources/HallE/Recording/Screen/ScreenRecorderSession.swift:272-293`,
`:173` (`firstFrameTimeout: Duration = .seconds(5)`).

The removed comment ("A late first frame can still supply its exact offset when
the file closes") documented the tolerance that is now gone. Only
`SCFrameStatus == .complete` frames are appended
(`Sources/HallE/Recording/Screen/ScreenCaptureBackendLive.swift:306-311`), so
the clock is on *complete* frames, not on the stream being alive. Any capture
whose first complete frame lands after 5 s is now torn down, the file cancelled
and the index entry withdrawn, and the owner is told "No picture arrived". The
old code would have kept recording from whenever frames began.

I could not test this against the live `SCStream`; SCK normally delivers a
complete frame within milliseconds of `startCapture`, so the practical exposure
may be small. Worth a deliberate decision on the constant rather than an
inherited default, and worth distinguishing "no frame yet" from "stream alive
but idle".

### F8 — P2 (plausible, unverified) · The first-use reminder may not open when the status menu asks for it

`Sources/HallE/MenuBar/StatusItemController.swift:349-353`,
`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:858-868`.

`readScreenRecordingReminder()` calls `showPopover()` and then posts
`.halleScreenRecordingNeedsConsent` **synchronously on the same turn**. The
expansion depends on a SwiftUI `.onReceive` inside `ScreenRecordingConsentRow`.
On the first-ever popover show the hosting controller's view tree is built as
part of / after `showRelative(...)`; a subscription that is not yet installed
drops the notification. The owner then sees the collapsed row and has to press
`Record screen — read the reminder first…` again — the behaviour the item's
title is meant to avoid. The same ordering issue applies to
`ScreenRecordingCenter.start()`'s new post at `:529`.

Minimal fix: make it state, not a notification —
`ScreenRecordingCenter.wantsConsentOpen` read by the row — or post from
`DispatchQueue.main.async` after `showPopover()`.

### F9 — P3 · The split button became a button plus a detached, unlabelled chevron

`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:758-781`,
`Sources/HallE/MenuBar/PopoverRootView.swift:189-198`.

What the images actually show:

- `evidence/before/screen-control-start-light-en.png`: one native split control
  — bezel, `Record screen`, an internal divider, a chevron.
- `evidence/slice1/screen-control-start-light-en.png`: a bordered `Record
  screen` button and, a gap away, a bare chevron with no bezel, no label and no
  visual grouping.
- `evidence/slice1/popover-day-light-en.png`: **two** such bare chevrons stacked
  in the "Now" block, one for recording options and one for screen quality,
  plus a blue link.

Two consequences. First, the stated rationale — "nothing in this repository
ever confirmed it renders as [a split button]" — is contradicted by the repo's
own before-snapshot, which this slice's harness produced. Second,
`Menu { … } label: { EmptyView() }` with `.menuStyle(.borderlessButton)` is not
a standard AppKit pairing; `NSPopUpButton`/split-button is. If the owner's bug
was that a click landed on the disclosure half, the HIG-native fix is a real
`NSSplitButton`-shaped control with a wider primary hit area, not an unlabelled
chevron floating beside a button.

### F10 — P3 · High definition is now reachable only by holding Option in the status menu

`Sources/HallE/MenuBar/StatusItemController.swift:233-239`,
`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:369-374`.

ADR 0011 `:559-563` asks for "a **two-item** quality control — Light
(recomendado) and Alta definición — with Light preselected every single time".
The menu now shows one item; the second exists only under Option, which is
undiscoverable and unannounced anywhere in the UI. The popover keeps a visible
chooser, so this is not a hard violation, but it is a real reduction of the
"offer a quality choice" requirement on one of the two surfaces. The
alternate-item mechanism itself (`isAlternate` with an empty key equivalent and
`[.option]`) is **unverified at runtime**; if AppKit declines it, both items
show and the menu is back to two peers.

### F11 — P3 · Pressing Escape in the picker is now treated as a failure

`Sources/HallE/Recording/Screen/ScreenRecordingController.swift:390-402`,
`Sources/HallE/Notifications/NotificationScheduler.swift:155-157`.

Deciding not to record is a normal outcome. It now produces orange text that
persists until the next start
(`evidence/slice1/screen-control-picker-dismissed-light-en.png`), a sticky
"Imba-Context is not recording a screen" tool tip, and — if the popover closed behind
the picker, which is the usual case — a **notification with `.sound = .default`
during a live meeting**. Saying it quietly in the control is right; a sound
mid-call for a deliberate cancel is not. Minimal fix: drop
`.pickerDismissed` from the notification set, or at least `content.sound = nil`.

### F12 — P3 · Two tool-tip defects

`Sources/HallE/MenuBar/StatusItemController.swift:85-99`, `:110-116`.

- `busy` is `controller.state.isBusy && !isRecordingClip`, and `isBusy` includes
  `.finishing` (`ScreenRecordingController.swift:129-133`). While a clip's file
  is being closed the menu bar says "Imba-Context is waiting for you to choose a
  window or screen" and shows the dashed-rectangle "choosing" icon.
- `Self.screenToolTip(...) ?? audioTip`: while the meeting's audio is recording
  **and** a screen problem is live, the tool tip reads "Imba-Context is not recording
  a screen" and the "Imba-Context is recording" line is lost. The icon is still red,
  so nothing is unsafe, but the one surviving text says the wrong thing.

### F13 — P3 · ⇧⌘R and the main-menu rebuild

`Sources/HallE/AppDelegate.swift:86-93`, `:328-336`.

- The app runs `.accessory`, so the File menu is never drawn. ⇧⌘R works only
  while a Imba-Context window is key and is advertised nowhere — it is not the global
  hotkey the comment implies ("no global hotkey, no menu item" → still no
  global hotkey).
- `installMainMenu()` is now an observer of `.halleRecordingChanged`, which
  `Sources/HallE/Workspace/WorkspaceDetailViews.swift:390` documents as firing
  "for every library change" — renames, prunes, imports, deletions, mixdowns,
  and every screen-clip state change. `NSApp.mainMenu` is replaced wholesale
  each time. Invisible in an accessory app, but it rebuilds the Edit menu
  (which routes ⌘X/⌘C/⌘V to focused text fields) at arbitrary moments. Prefer
  updating the one item's title and action in place.

### F14 — P3 · The new recording is harder to find afterwards

`Sources/HallE/Recording/RecordingQuickStart.swift:148-155` vs
`Sources/HallE/Recording/NewRecordingWindowController.swift:166-168`.

The window path still calls `WorkspaceWindowController.shared.showRecording(id:)`.
`startWithDefaults` deliberately brings nothing forward, so after a one-click
start the only surface is the floating name panel, which carries no link to the
recording and closes. "Find the recording afterwards" went from 0 clicks to
2–3. Not bringing the Workspace to the front mid-call is right; offering a
`Show in Workspace` button on the name panel would close the gap.

### F15 — P3 · Redundant controls

- `Try again` (`ScreenRecordingViews.swift:797-800`) calls
  `center.start(quality: .default)` — byte-identical to the `Record screen`
  button directly above it. See
  `evidence/slice1/screen-control-picker-dismissed-light-en.png`.
- `Start the meeting recording` duplicates the `Start recording` button two
  rows above (F6).

### F16 — P3 · Labels that promise an action but open a chooser

- `Record screen` / `Record screen · High definition` open
  `SCContentSharingPicker` and have no ellipsis. The picker is mandatory by
  ADR 0011 `:1194-1197`, so by the HIG these should carry one. The owner's
  "one click gets you to the action" and the HIG's ellipsis rule genuinely
  conflict here; it needs a decision rather than silence.
- `meeting.startRecording` in the agenda row keeps its ellipsis and really does
  open the calendar consent alert — correct, and acknowledged in the notes.
  That alert is still a **mandatory choice with an obvious default** (Mac audio
  vs microphone-only), which the lens asks about and this slice did not touch.
- `Open System Settings` and `Start the meeting recording` act immediately and
  correctly carry no ellipsis.

### F17 — P3 · Native look: no regression found beyond F9

Checked every changed view. `.orange`, `.borderlessButton`, `.link`,
`.buttonStyle(.borderless)`, `.font(.caption2)` are all pre-existing repo
patterns (`grep` shows `.orange` at 20+ existing sites and `.borderlessButton`
in `Transcription/AccountShareLinkControls.swift:42` and
`Agenda/EventRowView.swift:209`). No custom palette, no custom font, no
Grafito. `rectangle.dashed` is a system symbol. The only native-idiom
regression is the dissolved split button (F9).

### F18 — P3 · Tests rewritten "on purpose": three are weaker than they read

- `aWriteFailureReportedAfterTheStopIsStillSaidOutLoud` — see F1. It pins an
  ordering production never produces.
- `answeringTheReminderOpensTheRecordingPathImmediately`
  (`Tests/HallETests/ScreenRecordingUITests.swift:~247`) asserts
  `gate(hasConsent: false) == .ask`, `make(state: .idle, hasConsent: true)
  .affordance == .start`, and that the accept label contains "record". None of
  that would fail if `ScreenRecordingConsentRow`'s `onAccept` were reverted to
  `center.grantConsent()`. The wiring it claims to pin is untested.
- `answeringTheReminderStartsTheClipWithoutASecondPress` drives
  `ScreenRecordingCenter.acceptReminder(grant:start:)` — a static helper that
  exists only for the test. It proves `grant` runs before `start`; it does not
  prove the view calls `grantConsentAndStart`.
- `aStartThatNeverGetsAFrameFailsRatherThanClaimingToRecord` asserts
  `throws: ScreenRecorderSessionError.self` — any case passes, including
  `.alreadyRecording`. Pin `.noPictureReceived`.
- `nothingRememberedIsTheComputedDefault` uses
  `#expect(x == y || !MeetingAudioPresentation.offersMacAudio)`, which is
  satisfied on a build without Mac audio regardless of `x`.

The rest of the rewrites are substantive and better than what they replaced —
`dismissingThePickerSaysNothingWasRecorded`,
`aPickerCancelledBecauseTheMeetingEndedSaysSoInstead`,
`theStatusMenuHasOneDefaultScreenItemAndOneAlternate`,
`everyNotificationBodyNamesNothing` and the parity updates all assert more than
the originals.

### F19 — P3 · Parity and tuteo

Every changed user-visible string goes through `PublicUICopy.text`, every
Spanish rendering is Chilean tuteo ("Dale permiso", "Inténtalo de nuevo",
"vuelve a elegirla", "No elegiste ninguna ventana", "espera a que elijas"), and
"Ajustes del Sistema" matches the eight existing sites. The pinned-string
updates in `SpanishParityTests.swift` are honest: the ellipsis removals,
`Recording options…` and the extra empty key-equivalent slot are all real
consequences.

Three new strings reach no bilingual list:
`ScreenRecordingPermissionError.errorDescription`,
`ScreenRecorderSessionError.noPictureReceived` and `.streamEndedWhileStarting`
(`Sources/HallE/Recording/Screen/ScreenRecorderSession.swift:102-107`). The
four pre-existing session errors are not listed either, so this matches
existing practice rather than regressing it — but these two are now the text an
owner reads after a lost recording.

Note on the ES name-panel snapshot: the placeholder renders as English
("Recording · 11 Dec, 3:08 AM"). That string is hard-coded in the harness
(`Tests/HallETests/UISnapshotRenderTests.swift:399`), so it is a harness
artifact; whether the live placeholder is localised was **not** checked.

### F20 — note, not a finding · `MeetingAudioPresentation.swift` was touched

The brief said to leave the meeting-row audio alert alone. The alert was
touched (`:96`) but only to replace an inline literal with
`RecordingConsentCopy.tellEveryone`, whose rendered text is identical in both
languages and is pinned by
`Tests/HallETests/RecordingQuickStartTests.swift:106-107`. No behaviour change.

---

## 3. ADR 0011 limits — checked one at a time

| Limit | Held? |
|---|---|
| No remembered / Settings default quality | **Yes.** `items` rebuilds `[.recordDefault, .record(.highDefinition)]` on every open; `preselectedQuality` is still a constant; no preference key was added for quality. The one new preference, `lastMeetingAudioSource`, is an **audio source**, written only from the window after a successful start, validated on read — outside ADR 0011's scope. |
| First-use consent stays | **Yes**, and it is now acted on in one press instead of two. The text is unchanged (`evidence/slice1/screen-control-consent-open-light-en.png`). |
| System content picker stays | **Yes.** `backend.start(request)` still presents it; nothing guesses a surface. |
| The screen control never auto-starts the meeting's audio | **Technically yes, in spirit contested** — see F6. Nothing chains automatically, but the control now carries a one-click audio-start link where the ADR specifies a disabled control with one line of explanation. |
| Stream errors stay in the banner, never a notification | **No** — F2. |
| The meeting-row audio alert untouched | Effectively yes — F20. |

---

## 4. What I could not verify

- No build and no test run. Disk was at 3.9 GiB free; I did not start a build
  to avoid contending with the implementer's `.build-macux` or filling the
  volume. The implementer's reported counts (1100 tests / 7 snapshot tests)
  are unconfirmed by me.
- The live `SCContentSharingPicker`, a real permission refusal, actual
  notification delivery, and `SCFrameStatus` timing on real hardware (F7).
- Whether AppKit honours `isAlternate` with an empty key equivalent (F10).
- The SwiftUI subscription timing behind F8 — reasoned from the popover's
  lifetime hosting controller, not observed.
- `NSHostingView.fittingSize` taken before the view is installed in the panel
  (`AdHocNamePanelController.swift:42-44`); the snapshot renders the view, not
  the `NSPanel`.
- Whether the live ad-hoc name placeholder is localised (F19).
