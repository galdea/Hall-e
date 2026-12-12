# Slice 1 — one click records, and nothing pretends to record

Working note for the `design/mac-ux` worktree. All paths are repo-relative.

**Revision 2.** Two adversarial reviews
(`docs/design/mac-ux/notes/slice1-review-truth.md`,
`docs/design/mac-ux/notes/slice1-review-clicks.md`) both returned FAIL. Everything
they found that is real and inside this slice was fixed; §7 lists each finding, what
changed, and the six that need the owner rather than code. Line references below are
to the tree as it stands after that pass.

The slice has one sentence behind it, from the owner's own report: *clicked Record
screen, was quietly asked for a quality level, did not notice, and after the meeting
nothing had been recorded.* Two halves follow from it — the click that should have
been enough, and the silence that let an hour go by.

---

## 1 · Intent → clicks

Counted from the surface already being open (the popover showing, or the status menu
down). "Dead" means the click produced no recording and no sentence.

| Intent | Before | After |
|---|---|---|
| Record the screen, ordinary quality (popover) | 2 — open the quality menu, choose *Light* | **1** — *Record screen* |
| Record the screen in high definition (popover) | 2 — open the menu, choose *High definition* | 2 — chevron, *High definition* |
| Record the screen, first ever time | 3 — a borderless *Record screen* that only opened the reminder, accept, then the two above | **2** — the entry button now says it opens the reminder, and the reminder's own accept button grants *and* starts |
| Record the screen (status menu) | 2 — two peer items, *light* first, with the quality spelled into both titles | 2 — one default item that records; ⌥ reveals *High definition* |
| Record the screen, reminder unanswered (status menu) | 2, **dead** — the popover opened, nothing recorded, no sentence | 2 — the item says the reminder comes first, and the popover opens with it unfolded |
| Start an audio recording (any of the four entry points) | 2 + a focus steal — the 560×510 window took over, then *Start* | **1** — capture begins; the name is asked afterwards in the floating panel |
| Start an audio recording from a non-default source | 4 every time — item, source popup, choose, *Start* | 3 — *Recording options…*, source popup, *Start*; the choice is then preselected, so later visits are 2 |
| Start or stop a recording from the keyboard | impossible — no menu item and no hotkey anywhere | **0 clicks** — ⇧⌘R, while Imba-Context is the active app (it is a main-menu key equivalent, not a system-wide hotkey) |
| Start a recording from an agenda row's *…* menu while another runs | 1, **dead** | still 1, now visibly disabled |
| Retry after the picker was dismissed (popover) | — | 1 — the *Record screen* button above the sentence. The duplicate *Try again* link beside it was removed; it ran the identical action |
| Start the meeting's audio from the blocked screen control | 1 (added by this slice) | **gone** — ADR 0011 gives the blocked state a disabled control and one line of explanation, and the popover's own *Start recording* sits two rows above |
| Recover a meeting whose Mac-audio tap refused | 0 — the start was aborted and nothing was recorded at all | **0** — the one-click path falls back to the microphone and the meeting carries the mic-only notice |

Every number above is a count of clicks, not of decisions. The decision count is the
part that actually mattered: *Record screen* asked one question before it recorded
anything, and the question looked like a menu opening rather than a question.

The one-click audio start uses `MeetingAudioPresentation.defaultSource` — the widest
capture the build can do — and deliberately **not** the remembered source. Nothing on
that path names the source, so a remembered `.microphoneOnly` would silently drop
every other voice in the meeting and a remembered `.application(X)` would record X
instead of the call. The remembered source belongs to the window, where it is on
screen and changeable before *Start*.

---

## 2 · What was silent, and what it says now

`docs/design/mac-ux/audit/screen-recording.md` §2 enumerates thirteen ways the owner
can believe a screen is being recorded when it is not. Every one is mapped below, by
the audit's own numbering. Each closed case now ends in a persistent sentence in the
control and a tool-tip line in the menu bar that survives the popover closing. Five of
the seven problem kinds can also raise one notification, when neither the popover nor
the Workspace is on screen; `.streamEnded` and `.other` never can (§7). Nothing tints the status item: the icon says
what is being recorded, the tool tip says what went wrong.

| Audit | Was | Now |
|---|---|---|
| 2.1 Consent accepted, nothing started | the reminder wrote the preference and stopped | accept grants **and** starts — `ScreenRecordingCenter.grantConsentAndStart`, composed by `acceptReminder` |
| 2.2 Consent declined, control reverts | a borderless button reading *Record screen* that only re-opened the reminder | same button, titled *Record screen — read the reminder first…* (`ScreenRecordingCopy.menuTitle(.needsConsent)`) |
| 2.3 Picker cancelled or dismissed | `.idle`, no trace at all | `.failed(…, .pickerDismissed)` — `ScreenRecordingController.swift:427`. The retry is the *Record screen* button above the sentence; the duplicate link beside it is gone |
| 2.4 "Recording screen · 42:13" with zero frames | `start` **succeeded** and said nothing | the clip keeps running — a late picture is still a recording — but the control says *No picture has arrived from what you chose yet* (`ScreenRecorderSession.swift:307`, `ScreenRecordingViews.swift:524`), the menu bar changes symbol, description and tool tip (`StatusItemController.swift:66`, `:94`), and a clip that never got one is discarded at stop with `.noPictureReceived` (`ScreenRecorderSession.swift:324`) |
| 2.5 Writer fails mid-clip | `Log.rec` only | `onClipWriteFailure` → `.writeFailed` — `ScreenRecorderSession.swift:382`, `ScreenRecorderCenter.swift:151` |
| 2.6 Missing Screen Recording permission | a raw `SCStreamError` string, in a closed popover | plain words plus *Open System Settings* — `ScreenCaptureFailureClassifier.classify`, `ScreenCaptureBackendLive.swift:200`, now on all three paths that can carry a refusal (`:148`, `:268`, `:305`). **Still partly unverified**: classified from `SCError.h`, never from an observed refusal |
| 2.7 Meeting ended while the picker was up | read as a dismissal | the meeting's own reason wins — the nil branch checks `unavailableReason` first, `ScreenRecordingController.swift:423` |
| 2.8 Stream died on its own | `.failed` in a closed popover only | `.streamEnded`: the control's sentence, and a second tool-tip line in the menu bar. **No notification** — ADR 0011 `:667` forbids one for a stream error, and `mayNotify` enforces it. The status item is not tinted by a failure; the tool tip is what carries it |
| 2.9 Display picked, then refused (`DisplayProtectionUnavailable`) | good copy, shown only where nobody was looking | unchanged copy, now carried by the kind `.other`: the control's sentence and the tool tip, and the *Record screen* button is live again. No notification — `.other` is the start refusal the ADR's "stream errors … only in the existing in-app banner" covers. The *message* was never the problem here; the *reach* was |
| 2.10 Clip written, meeting not told (`recordClip` discarded ×3) | dead code — no message at all | `record(_:in:speakUp:)` reports `.clipNotRecorded` from the **finish** sites only — `ScreenRecorderCenter.swift:169`; the entry written at clip start, where nothing has been saved yet, is logged |
| 2.11 Stream dies during the first-frame wait, `.failed` erased | returned `nil`, read as a dismissal | `.streamEndedWhileStarting` — `ScreenRecorderSession.swift:294` |
| 2.12 Nothing ever says "no screen recording was made" | true of every surface | an orange line in the meeting's clips section, keyed by the **meeting's id** so it survives the refile that moves the folder, and shown only when the meeting really has no clip (`ScreenRecordingViews.swift:675`, `:1080`); plus the menu-bar tool tip (`StatusItemController.swift:134`) and the notification |
| 2.13 Silent no-op start when consent is missing | `ScreenRecordingCenter.start` returned silently; only one caller guarded it | it opens the reminder instead — `ScreenRecordingViews.swift:583`, through observable state the row reads (`:684`) rather than a notification a row may not be subscribed to yet |

Three further silent paths outside §2, from the audio audit and the calendar audit:

| Was | Now |
|---|---|
| Menu bar looked idle while the picker was up | `rectangle.dashed`, its own accessibility description and tool tip — `StatusItemController.swift:59,85`, driven by `ScreenRecordingController.onStateChanged` (`ScreenRecordingController.swift:525`), which is the only thing that fires while `start` is suspended inside the picker |
| `RecordingService.start` dropped to `.idle` when the account changed under the mic prompt | `fail(Self.startOwnerChanged)` — `RecordingService.swift:258` |
| New Recording window silently showed the Workspace when signed out, expired or already recording | `RecordingQuickStart.Refusal` says which — `RecordingQuickStart.swift:22` |
| Agenda row *…* → *Start recording* did nothing while another ran | disabled — `EventRowView.swift:208` |
| The screen control was simply disabled with no meeting | the same disabled control with *Start the meeting recording first, then record the screen.* under it. A link that **started the audio** stood here for one revision; it was removed — ADR 0011 gives this state a disabled control and one line, and the popover's own *Start recording* is two rows above |
| A truncated video file at the end of a meeting | `ScreenRecordingCenter.writeFailure` now outranks the state's own sentence (`ScreenRecordingViews.swift:540`), so the message survives the stop landing on *start the meeting recording first* |

The failure kind is typed (`ScreenRecordingProblem`, `ScreenRecordingController.swift:60`)
rather than matched on copy, because three surfaces branch on it and two of them are
translated.

**What was left silent, on purpose**, both in `RecordingService.start`: the not-idle
guard (`RecordingService.swift:231`) and every superseded-attempt guard
(`preparationID == attempt`, six of them through the body). The quick-start and
window paths check `RecordingQuickStart.Refusal.current()` before they ever reach the
not-idle guard and already say which of "already recording" or "starting or stopping"
applies, in words; an alert at the guard would be a second one for the same click. The
superseded guards belong to an attempt a newer start has taken over, and that newer
attempt owns whatever gets said. Every other `return` in `start` is paired with a
`fail(…)`.

`Refusal.current()` covers the expired-session case the task names — it reads
`account.map { !$0.expired }`, so an expired account is `.signedOut`. Note the claim is
scoped: the agenda-row and detected-call paths go through `RecordingCoordinator`, not
through `Refusal`, and `RecordingService.swift:223` still answers a signed-out start
there by showing the Workspace without a sentence. Out of this slice's four entry
points; reported, not fixed.

The notification is deduplicated per kind; the marker is cleared when the control goes
back to carrying no problem, **and set without posting when the popover or the
Workspace is already showing the problem** (`StatusItemController.swift:137`). Without
that second rule a problem the owner read in the popover would be notified minutes
later, at the next `.halleRecordingChanged` — `.failed` lives until the next start.

### The notification, and ADR 0011

ADR 0011 says a macOS notification is visible on a shared screen, so **no notification
ever names a file or a surface**, and stream errors surface *only* in the in-app
banner. Reading that clause strictly would leave the one case the owner actually hit —
popover closed behind the system picker, nothing recorded, no way to find out — with
nowhere to appear. `NotificationScheduler.screenRecordingProblemBody`
(`NotificationScheduler.swift:152`) takes the narrow reading: one fixed sentence per
kind, pinned by a test to contain no path, no file name and no app name, and posted
only when neither the popover nor the Workspace is up. It requests no new permission
(`adoptExistingAuthorization`), carries a fixed identifier, and replaces its own
previous copy. **This is an owner decision to confirm** — it is a reading of the
clause, not something the clause grants.

Two kinds were taken out of it after the review, because for them the ADR is not a
reading but a sentence: `:667` "**No user notification is posted for a stream error**"
and `:1073-1075` "Stream errors, low-disk stops and recovered orphans surface **only in
the existing in-app banner**". A stream that died is `.streamEnded`; the running disk
floor also arrives as `.streamEnded` and the start refusal as `.other`. Both kinds now
answer `mayNotify == false` (`ScreenRecordingController.swift:108`), which is checked in
`StatusItemController.shouldNotify` (`:140`) **and** again in
`postScreenRecordingProblem` (`NotificationScheduler.swift:134`), and asserted by
`aStreamErrorAndALowDiskStopNeverLeaveTheBanner`. What is left for the owner is the
three start-time kinds — picker dismissed, no picture, permission denied — which the
ADR does not cover. A dismissed picker is also silent (`content.sound = nil`): deciding
not to record is a normal outcome and does not deserve a sound mid-call.

---

## 3 · ADR 0011 limits, untouched

- No remembered quality and no Settings default. One click still records Light, and
  High definition is still chosen afresh each time. `ScreenRecordingMenuState.items`
  returns `[.recordDefault, .record(.highDefinition)]`; `.recordDefault` *is* Light,
  it is simply clickable instead of being a question.
- First-use consent stays, and is still a separate written reminder. Its accept button
  now grants **and** starts (`grantConsentAndStart`, `ScreenRecordingViews.swift:556`)
  — the reminder is read before the first clip either way.
- The system content picker stays. Imba-Context still never asks macOS for the Screen
  Recording grant itself; the refusal is classified at the moment capture is refused.
- The screen control never starts the meeting's audio — now in the letter as well as
  the spirit. The blocked state briefly carried a *Start the meeting recording* link;
  the review was right that ADR 0011 `:545-550` gives this state "visible but disabled,
  with one line of explanation" and nothing else, so the link is gone.
- `Recording/MeetingAudioPresentation.swift`'s meeting-row audio alert is unchanged;
  its consent line was lifted into `RecordingConsentCopy.tellEveryone` and is rendered
  from there, same words.

## 4 · The audio routing decision (task B1)

The task said: route the four entry points only if the capture-first path shows the
same consent notice as `NewRecordingWindowController.swift`.

It did **not**. `AdHocNameView` had no such line. So rather than dropping the notice or
abandoning the routing, the line was added to the floating name panel
(`AdHocNamePanelController.swift`) and both surfaces now render one accessor. The
panel is also sized from its content now rather than from the 170-point content rect
set at init — one more row plus Spanish wrapping would otherwise have clipped exactly
the sentence that makes the routing legitimate. `ad-hoc-name-panel-*.png` was added to
the harness and opened in all four variants to confirm it does not clip.
`AdHocMeeting.start` asks for the name exactly when nothing was typed up front and the
capture is still running — which is the one-click path, every time — so the notice is
on screen the moment capture begins, pinned by
`theOneClickPathAlwaysReachesThePanelThatCarriesTheNotice`. Routing went ahead.

The remembered source is written **only** from the manual window path after a start
that succeeded (`NewRecordingWindowController`, via `MeetingAudioPresentation.remember`)
— never from a detected call, which would quietly turn one meeting's app into every
later meeting's default. It is validated on read: an app that is no longer running, or
a Mac-audio source in a build without Mac audio, falls back rather than failing the start.

---

## 5 · Tests rewritten on purpose

Eight tests pinned behaviour this slice exists to remove. Each was rewritten, not
deleted, and each keeps everything about the old assertion that was still true.

| Test | Was | Why it had to change |
|---|---|---|
| `ScreenRecorderEngineTests.aClipThatNeverGotAFrameIsDiscardedAndItsEntryWithdrawn` → three tests: `aStartWithNoPictureYetKeepsRecordingAndSaysSo`, `aClipThatNeverGotAPictureIsDiscardedAtStopAndSaysWhy`, `aPictureThatArrivesLateStillSuppliesTheOffset` | `start` **succeeded** with no frame and said nothing; the revision-1 rewrite made it **throw**, destroying the clip | Both were wrong in different directions. The old one put "Recording screen · 42:13" over a clip that did not exist; the rewrite threw away a window that was merely occluded for five seconds. The clip now keeps running with the line *No picture has arrived…*, and the discard happens at stop, where "no picture" is actually known. The teardown assertions (no file, no index entry, not busy) are unchanged and now sit on the stop. |
| `ScreenRecordingControllerTests.dismissingThePickerLeavesNoTrace` → `dismissingThePickerSaysNothingWasRecorded` | asserted `.idle` under the comment "no error message" | True of the file system, false of the owner: a Record button went back to looking ready and the meeting was never recorded. Still asserts no clip and no orphan. |
| `ScreenRecordingControllerTests.aStreamFailureEndsTheClipWithoutEndingTheMeeting` | `.failed(message:)` with no kind | Same sentence, now carrying `.streamEnded`, because the status item and the notification branch on the kind. |
| `ScreenRecordingUIWiringTests.aRunningMeetingOffersBothQualitiesLightFirst` → `aRunningMeetingOffersOneDefaultThatRecords` | `[.record(.light), .record(.highDefinition)]` — two peers, no default | This is the literal place the owner's "it quietly asked me which quality" happened. ADR 0011 D4 still holds: Light preselected, rebuilt every open, never written back. |
| `SpanishParityTests.statusMenuRendersInEnglishAndSpanish` | `"Start recording…"`, 13 items | The ellipsis was a promise to ask. The item acts now, and the window became *Recording options…*. |
| `SpanishParityTests.statusMenuKeyEquivalentsDoNotMoveWithLanguage` | 10 slots | One more item, carrying no key equivalent. |
| `SpanishParityTests.mainMenuRendersInEnglishAndSpanish` | File menu held only *Import Audio Files…* | The app's own action had no keystroke at all. ⇧⌘R, title following the state. |
| `SpanishParityTests.popoverQuickActionCopyRendersInEnglishAndSpanish` | `"Start recording…"` | Same reason as the status menu; the two surfaces share one accessor now so they cannot drift. |

A ninth was rewritten in the review pass:
`ScreenRecordingControllerTests.aWriteFailureReportedAfterTheStopIsStillSaidOutLoud`
called `controller.report` **after** `stop()` had completed and from `.idle` — an
ordering production never produces, so it passed over a path that did not work. It is
now `aWriteFailureDuringTheStopOfAnEndedMeetingIsStillSaidOutLoud`, which fires the
failure from inside `backend.stop()` (state `.finishing`, report dropped by the busy
guard) with the meeting already ended (stop lands on `.unavailable`) and asserts the
sentence through `ScreenRecordingCenter.applying`, which is the precedence rule the
control uses.

New suites: `Tests/HallETests/RecordingQuickStartTests.swift` (16 tests), plus added
tests in the three screen-recording suites and `SpanishParityTests`.
Net: 1067 → 1112.

Two tests are weaker than they look, and are named here rather than cited as proof.

`theOneClickPathUsesTheWidestSourceRatherThanTheRememberedOne` restates what
`defaultSource` is; it does not observe what `startWithDefaults` passes, because that
function needs a microphone and an account. The guarantee rests on the one line in
`RecordingQuickStart.swift` and on review, not on the test.


`answeringTheReminderStartsTheClipWithoutASecondPress` drives
`ScreenRecordingCenter.acceptReminder`, which is the whole body of
`grantConsentAndStart` with the preference write and the live recorder lifted out —
it asserts the grant lands *before* the start (the gate refuses otherwise) and that
the fake backend then starts exactly one clip. It does not press the real SwiftUI
button, because the suite may not write the app's `UserDefaults`: fixtures do not
isolate the preference domain and other suites read it in parallel.

---

## 6 · Verification

Scratch path `.build-macux` throughout; no second build directory was created.

```
swift build --scratch-path …/.build-macux                 → Build complete, no errors
swift build --build-tests --scratch-path …/.build-macux   → no errors
swift test  --scratch-path …/.build-macux -j 4            → 1112 tests in 120 suites passed, 3.497 s
HALLE_UI_SNAPSHOT_DIR=docs/design/mac-ux/evidence/slice1 \
  swift test … --filter UISnapshotRender                  → 7 tests passed, 152.058 s, 132 PNGs
```

All four were run on the final tree, after the last source edit.

Baseline before the slice was 1067 tests in 119 suites and 112 PNGs; revision 1 was
1100 tests and 128 PNGs. Free disk was read with `df -h /` throughout: 3.4 GiB at the
start of the review pass, 3.3 GiB at the end, never below 3.2 GiB, and no second build
directory was created. Under the slice's own rule (delete below 4 GiB), `.build-macux`
was deleted after the last command.

Warnings were compared file by file after forcing a recompile, not just grepped for
`error:`. The slice adds **no new warning site**. The review pass split the
language/recording observers apart again, which would have added a fourth
`SendableClosureCaptures` to `AppDelegate.swift`; the recording observer therefore
captures nothing at all and reads the item's existing target, so the file still has the
three it had before (`:89`, `:180`, `:225`) plus the pre-existing `ActorIsolatedCall`
at `:180`. Counted by forcing that file to recompile on its own. Everything still
warning
(`MacArchiveTransfer`, `MeetingActionAvailability`, `ProjectAssignmentStore`,
`NativeAccountInteropTests`, `ProdReadinessMacTests`, and
`ScreenRecordingControllerTests:510`, which is the pre-existing `FakeBackend.Failure`)
was warning before.

The harness gained five cases — `screen-control-picker-dismissed`,
`screen-control-no-picture`, `screen-control-permission-denied`, `ad-hoc-name-panel`
and, in the review pass, `screen-control-recording-no-picture` — so every new state
renders in both languages and both appearances.

**Looked at, not just generated** (all regenerated after the review pass):
`screen-control-blocked-light-en`, `screen-control-picker-dismissed-light-en`,
`screen-control-permission-denied-light-en`,
`screen-control-recording-no-picture-light-en`, `popover-day-light-en`,
`popover-recording-light-en`.

What they show: the blocked control is a disabled *Record screen* with one grey line
under it and nothing else — the duplicate audio-start link is gone, and
`popover-day-light-en` now has one *Start recording* in the Now block rather than two
ways to start the same thing. The picker-dismissed state is the orange sentence with
the live *Record screen* button above it and no second *Try again* link saying the same
thing. The permission state keeps *Open System Settings*, which is the one action a
refusal has. `screen-control-recording-no-picture` is the state the first-frame fix
introduces: the purple *Recording screen* row with its elapsed counter and Stop, and
the orange line *No picture has arrived from what you chose yet…* under it — a running
clip that says what it is not getting, instead of a counter over a black file.
Looking at `popover-recording-light-en` in revision 1 is what found the last
mislabelled control in the slice (*Record screen* that only opened the reminder, now
*Record screen — read the reminder first…*), and it still reads that way.

### Not verified

- Nothing was run against the real app or the owner's data, so the live
  `SCContentSharingPicker` path, an actual permission refusal, and a real notification
  delivery are all unexercised. The classifier was written against
  `SCError.h` (`SCStreamErrorUserDeclined = -3801`), not against a refusal observed.
- `NotificationScheduler.postScreenRecordingProblem` is guarded by `hasApplicationBundle`,
  so no test ever reaches `UNUserNotificationCenter`. Only the body text is pinned.
- Snapshots are renders of the views in isolation; the popover images are the debug
  popover mode, not a running menu bar. The staged popover's screen control resolves
  from `ScreenRecordingCenter.shared` against the harness's own preference domain, so
  its consent state is whatever that domain holds — not a product state.
- ⇧⌘R was not pressed. It is pinned as a menu item with a key equivalent and two
  distinct selectors, which is what `AppDelegate.makeMainMenu` builds; whether
  AppKit routes it in the live accessory app is unverified.
- The remembered audio source is pinned only through the pure `restored(_:…)` rule.
  Nothing writes or reads `AppPreferences.lastMeetingAudioSource` in a test, because
  the preference domain is shared across parallel suites.
- `ad-hoc-name-panel-*.png` renders `AdHocNameView`, not the `NSPanel`. The new
  `setContentSize(hosting.fittingSize)` in `AdHocNamePanelController` is therefore
  unexercised: what the images prove is that the view lays out the consent line
  without clipping at the panel's 420-point width, in both languages and both
  appearances (all four were opened).
- The status-menu path for an unanswered reminder is pinned only at the menu-item
  level (title, action, enabled). The notification it used to post was replaced with
  observable state the row takes on `onAppear` **or** on the counter changing
  (`ScreenRecordingViews.swift:684`), so a subscription that does not exist yet can no
  longer drop it — but the SwiftUI ordering itself is still not exercised by a test.
- **Real clicks.** Nothing in this slice was clicked. Every count in §1 is read from
  the code and from the rendered views, not from a session with a mouse.
- **Real ScreenCaptureKit.** The first-frame change rests on the fact that only
  `SCFrameStatus == .complete` frames are appended (`ScreenCaptureBackendLive.swift:306`).
  How long a real `SCStream` can go without one — an occluded window, another Space, a
  sleeping display — was not measured, and neither was a real refusal: the classifier is
  still written against `SCError.h` (`SCStreamErrorUserDeclined = -3801`). Its two new
  call sites (the picker's `contentSharingPickerStartDidFailWithError`, and
  `SCShareableContent.currentProcess` inside the display filter) are therefore
  unexercised; what is verified is only that the classifier is now on those paths.
- **Notifications.** None was delivered. `hasApplicationBundle` keeps every test out of
  `UNUserNotificationCenter`; what is pinned is which kinds may post, the body text and
  the dedup rule, all as pure functions.
- The microphone fallback on a refused Mac-audio tap is pinned only through the pure
  `RecordingQuickStart.fallbackSource(after:source:)` rule. The retry itself needs a
  microphone, an account and a system-audio tap that refuses, none of which this
  environment has.
- The menu bar's new `.choosingSurface` and no-picture states are pinned at the
  controller hook and at the two pure functions they feed
  (`statusImage`, `screenToolTip`, `toolTip(lines:)`). No `NSStatusItem` was built, so
  what a real menu bar draws for `rectangle.dashed` at that size was not seen.

---

## 7 · The review pass

Two reviews, both FAIL. Findings judged against the code one at a time.

### Fixed

| Finding | What it was | Fix |
|---|---|---|
| **P1** · five-second first-frame timeout destroyed the clip | revision 1 tore the capture down and deleted the file if no `.complete` frame arrived in 5 s — a window on another Space or an occluded one loses its recording outright | the clip keeps running with no offset yet; the engine reports "no picture" to the UI (`ScreenRecorderSession.swift:307`), clears it when a frame lands (`:257`), and a clip that never got one is discarded at stop with `.noPictureReceived` (`:324`). The `_ = await closeActiveClip()` that discarded a possibly-finished clip is gone with it |
| **P1** · the menu bar looked identical whether or not a picture was arriving | the first-frame fix put the sentence in the control, which is exactly the surface that is not on screen when it matters — popover closed behind the picker, the menu bar was purple "Imba-Context is recording a screen" for the whole meeting | a running clip with no picture draws `rectangle.dashed`, reads "Imba-Context · recording, no picture yet" to VoiceOver and says so in the tool tip (`StatusItemController.swift:66`, `:94`, `:123`). No notification is posted for it: the existing `.noPicture` body says "so nothing was recorded", which is false for a clip that is still running and may yet get one |
| **P1** · the "choosing a screen" menu-bar state was unreachable | nothing published between `state = .choosingSurface` and the picker resolving, so the menu bar kept the previous icon and tool tip for the whole time the popover was closed behind the picker | `ScreenRecordingController.onStateChanged` (`:525`), fired from the one writer of `state`, wired in `ScreenRecorderCenter.wire()` and in the fallback controller. It also gives a repeated failure a clean `nil` pass, so a second identical failure is notified again rather than silently |
| **P1** · a write failure at the end of a meeting reached no surface | `report` is dropped by the busy guard during `.finishing`, `refreshIdle()` overwrote `.clipNotRecorded`, and the model applied `writeFailure` only when the state had nothing to say — which the ordinary end of a meeting never is | `writeFailure` outranks a non-busy state (`ScreenRecordingViews.swift:540`, extracted as a pure `applying(…)`), `refreshIdle()` moved above `onClipFinished` (`ScreenRecordingController.swift:496`), and the covering test now drives the real ordering |
| **P2** · `.streamEnded` and low-disk notifications contradict ADR 0011 | the ADR says stream errors and low-disk stops stay in the banner | `mayNotify` (`ScreenRecordingController.swift:108`), checked in both the status item and the scheduler |
| **P2** · "attempted, nothing saved" vanished once the meeting was refiled | keyed by folder path; `RecordingLibrary.refile` moves the folder after transcription | keyed by the meeting's id, captured at start, and shown only when the meeting has no clip at all |
| **P2** · one click committed to Mac audio with no fallback | a tap that cannot start aborted the whole recording four seconds in — no meeting recorded at all | `RecordingQuickStart.fallbackSource` (`:185`): that one failure, and only it, retries with `.microphoneOnly` and marks the meeting with the existing mic-only notice |
| **P2** · the permission classifier covered one of three paths | only the `SCStream.startCapture` catch | also the picker's own failure callback and `SCShareableContent.currentProcess`, where a refusal used to become "choose a single window", advice that cannot work |
| **P2** · `Refusal` refused `.failed` | the recorder itself starts from `.failed`; the owner pressing Record straight after a failure alert got "another recording is already starting or stopping" | `Refusal.accepts(_:)`, mirroring `RecordingService.start` |
| **P2** · a recovered start-write failure left a stale message | `record` reported `.clipNotRecorded` at clip start, where nothing has been saved | the start entry is logged, not reported; the fallback controller clears only the kind it raised |
| **P2** · the blocked control started the meeting's audio | a link inside the screen control, duplicating *Start recording* two rows above | removed |
| **P2** · the first-use reminder could miss its cue | a notification posted synchronously after `showPopover()`, before the row may exist | observable state the row takes on appear or on change |
| **P3** · `.finishing` showed "waiting for you to choose" | `isBusy` covers closing a file too | the menu bar reads `isChoosingSurface` (`StatusItemController.swift:108`) |
| **P3** · the screen tool tip hid the audio one | `screenToolTip(…) ?? audioTip` | both lines (`StatusItemController.toolTip(lines:)`) |
| **P3** · a deliberate cancel made a sound mid-call | `.sound = .default` for every kind | silent for `.pickerDismissed` |
| **P3** · *Try again* duplicated the button above it | both called `start(quality: .default)` | the link is kept only where no record button is visible (the unanswered reminder) |
| **P3** · a second press erased a live failure sentence | `start` cleared the message before the controller refused it | `start` refuses first (`ScreenRecordingViews.swift:578`) |
| **P3** · the whole main menu was rebuilt on every library change | `.halleRecordingChanged` fires for renames, prunes, imports and every clip state change, and the rebuild replaced the Edit menu that routes ⌘X/⌘C/⌘V | one tagged item is updated in place (`AppDelegate.applyRecordingState`) |
| **P3** · alerts from an accessory app could sit behind another window | `NSAlert.runModal()` with no activation | `NSApp.activate(ignoringOtherApps:)` before both |
| **P3** · tests weaker than they read | a throws-any assertion, a tautological `||`, a report called from a state production never reaches | the three were rewritten; the remaining two weak ones are named in §5 |
| **P3** · the reminder request could reach the wrong row | two `ScreenRecordingConsentRow`s can be alive, the popover's and the meeting detail's; a one-shot taken by one left the other collapsed | a row already on screen expands on the change itself; the one-shot is only for a row that did not exist when the request was made |
| **P3** · a write failure outlived the meeting it belonged to | it outranked the state until the next clip start, so the orange line and the tool tip could sit there for days | cleared when a *different* meeting starts recording (`ScreenRecordingViews.swift:720`) — never when a meeting merely stops, which is when such a failure arrives |
| **P3** · three error sentences reached no bilingual list | `noPictureReceived`, `streamEndedWhileStarting`, the permission error | added to `everyControlStringIsTranslated` |

`streamEndedWhileStarting` also lost the words "Nothing was recorded": the engine may
have closed and published a perfectly good short clip on that path.

### Implemented, waiting for the owner to ratify or reverse

1. **Notifications for the five kinds that may still post one** — picker dismissed, no
   picture at the end, permission denied, write failure, clip not indexed. The ADR's
   sentence about stream errors is now obeyed; these five sit outside it, and treating
   them as allowed is a reading. The write failure is the one nearest the line: the ADR
   names "low-disk stops" explicitly, and a disk that filled mid-clip arrives here as a
   write failure rather than as the low-disk stop, which is `.streamEnded`. Everything else about them is already as
   narrow as it can be: fixed copy, no file or surface named, posted only when neither
   the popover nor the Workspace is up, no new permission asked for. A fourth case —
   a clip running with no picture yet — reaches the menu bar but posts nothing; if the
   owner wants a notification there it needs its own sentence, because the `.noPicture`
   body ends "so nothing was recorded" and that clip is still recording.
2. **The consent sentence is read as capture begins, not before it.** Four of the five
   Mac entry points now start capture directly and `AdHocNameView` carries *Tell
   everyone before recording.* the moment the panel opens. `PRIVACY.md:47` still says a
   recording begins only after a person "confirms the recording notice", which this
   makes false as written. `PRIVACY.md` is outside this worktree's allowed paths and
   was not touched; it needs the owner's decision and then an edit.
3. **The split button.** Revision 1 replaced `Menu(…, primaryAction:)` with a button
   plus a separate borderless chevron, and the reasoning quoted in the source — that
   nothing ever confirmed it rendered as a split control — is contradicted by this
   slice's own `evidence/before/screen-control-start-light-en.png`, which shows a
   proper split button. The popover now stacks two bare chevrons (recording options,
   screen quality). Whether to go back to a split control, or to give the chevron a
   label, is a design decision, not a bug fix; the comment in
   `ScreenRecordingViews.swift` should be corrected either way.
4. **High definition behind ⌥ in the status menu.** ADR 0011 `:559-563` asks for a
   two-item quality control; the menu shows one item with the second as its Option-key
   alternate. The popover still shows both. Also unverified at runtime: whether AppKit
   honours `isAlternate` with an empty key equivalent.
5. **The missing ellipsis on *Record screen***, which opens the mandatory system
   picker. The owner's "one click gets you to the action" and the HIG's ellipsis rule
   genuinely disagree here.
6. **`AppPreferences.lastMeetingAudioSource`**, the one new stored preference. It is an
   audio source, written only from the window after a successful start, validated on
   read, and ignored by the one-click path — so it is outside ADR 0011 D4's "never
   remembered", which is about quality. It is still a new remembered default that
   changes what a start captures.

Two more were judged real but left alone, with reasons: a problem counts as read
whenever the Workspace window is merely on screen (`isOnScreen` says nothing about
which tab is showing — fixing it properly means asking the Workspace what it is
displaying, which is the next slice's file), and the one-click start does not bring the
new recording forward (`showRecording(id:)`), which was deliberate: fronting the
Workspace mid-call is the interruption the one click exists to remove. A *Show in
Workspace* button on the name panel would close it without the interruption.

### Deliberately out of scope

- The calendar, the popover layout and Settings are untouched — the next slice.
- `MeetingAudioPresentation`'s calendar consent alert is unchanged, per the task.
- No ADR was edited, and neither was `PRIVACY.md` — both are outside the paths this
  worktree may touch. The open decisions are in §7.
- `"meeting.startRecording"` in `Localizable.strings` keeps its ellipsis. That item
  goes through `RecordingCoordinator.startRecording(for:)`, which opens the calendar
  consent alert — so it genuinely does ask, and the ellipsis is honest. The Workspace
  toolbar and onboarding labels already had none, and they now act.
- No git state was touched: no commit, no stash, no branch, no push, and no CI run.
  One scratch path, `.build-macux`.

## 8 · After the fixer — changes made by the batch owner

Verified on the final tree: `swift build` complete, `swift test -j 4` → 1112 tests in
120 suites passed, snapshot harness → 7 tests passed.

- **High definition is a visible status-menu item again**, not an Option-key
  alternate. Both items record; the first is the default. This closes item 4 of the
  list above and matches ADR 0011's two-item control.
- **The first-use screen control is a bordered button**, not borderless grey text that
  read as a caption.
- **The name panel says "Tell everyone you are recording."** The window's line before
  Start is unchanged. "Before recording" directly under "Recording has started" was a
  contradiction.
- **Evidence images**: only the images cited here are committed; the harness
  regenerates the full set (`HALLE_UI_SNAPSHOT_DIR=<dir> swift test --filter UISnapshotRender`).

Known and carried into slice 2: the popover's *Start recording* sits under "Now · <meeting>"
but starts an untitled ad-hoc recording, not that meeting's. It did the same before this
slice (through the New Recording window). The popover redesign has to make the primary
action record the meeting that is on screen.
