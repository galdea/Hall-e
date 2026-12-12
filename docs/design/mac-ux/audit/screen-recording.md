# Screen recording, end to end — click path, silent-failure modes, and a one-click redesign

Read-only investigation of the worktree at `.` (branch `design/grafito`). Nothing was built, run or
modified. Every claim carries a `file:line`. Paths are repo-relative. Anything I could not establish
from files in this repo is marked **UNVERIFIED** — in particular, every statement about how a SwiftUI
control actually renders or how macOS behaves at runtime, because no build or screenshot was taken.

Scope: `Sources/HallE/Recording/Screen/**`, `Sources/HallE/MenuBar/PopoverRootView.swift`,
`Sources/HallE/MenuBar/StatusItemController.swift`, `Sources/HallE/Recording/RecordingArtifactViews.swift`,
`docs/architecture/decisions/0011-meeting-screen-recording.md`, and the `ScreenRecord*` tests under `Tests/`.

---

## 0. One-paragraph answer

The owner's report — "clicking *Record screen* asked me which quality, I did not notice, nothing was
recorded" — maps onto **three candidate causes in this code, and I cannot discriminate between them
without running the app**:

- **C1 — the first-use consent row.** Clicking *Record screen* the first time does not record; it expands
  an explainer. Clicking its accept button, literally labelled **"I told them — record"**
  (`Sources/HallE/Recording/Screen/ScreenRecordingConsent.swift:76-78`), writes a preference and
  **deliberately does not start the clip** (`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:459-464`,
  `:627`). The control returns to idle with `message: nil` (`ScreenRecordingViews.swift:241-242`), the
  menu-bar icon does not change (`Sources/HallE/MenuBar/StatusItemController.swift:63-73`) and the popover
  closes. Confirmed by reading; it is a two-click-that-lies path, though it shows no quality list.
- **C2 — the right-click status menu.** With a meeting running it offers **only two quality-labelled
  items and no plain default**: *"Record screen · light"* and *"Record screen · high definition"*
  (`ScreenRecordingViews.swift:131-142`, `:295-303`; names at
  `Sources/HallE/Recording/Screen/ScreenClip.swift:43-54`), pinned by
  `Tests/HallETests/ScreenRecordingUIWiringTests.swift:167-169`. Here the quality question **is**
  mandatory.
- **C3 — the split button not behaving as one.** The popover control is `Menu { … } primaryAction: { … }`
  with `.menuStyle(.button)` (`ScreenRecordingViews.swift:588-603`), which *should* record Light on a
  label click. Whether it does so inside an `NSPopover` at `.controlSize(.small)` is **UNVERIFIED** — no
  build, screenshot or QA note in this repo evidences the rendering
  (`docs/user-stories-qa-matrix.md:81` marks US-D2 `SUPPORTED` with "Verify screen capture consent &
  stop-with-audio behavior if tested on device", i.e. it was never observed either). If C3 is true, the
  owner's description is literal and this is a P1 bug, not a nit.
- **C4 — the owner's build may predate this code.** `ScreenRecordingViews.swift` has seven commits
  (`d741579` … `09d8ec3`), and `git tag --contains d741579` returns **nothing** — the newest tags in this
  repo are `v0.3.0`-`v0.3.2` while `VERSION` reads `0.5.3`. So the screen-recording feature is in **no
  tagged release**, and which build the owner actually ran is **UNVERIFIED**. If they ran an older local
  build, the control they saw may not be the one audited here.

C2 is the closest literal match to "it asked me what quality" — though note that in the menu each item
*does* record on click, so the choice is mandatory but not a second dialog.

Separately — and regardless of which of C1-C4 the owner hit — §2 lists **thirteen** distinct paths in
which the user can believe a screen is being recorded while it is not, including one where the UI
actively claims "Recording screen · 42:13" while zero frames exist
(§2.4, pinned by `Tests/HallETests/ScreenRecorderEngineTests.swift:139-151`).

---

## 1. The click path today

### 1.0 Entry points (complete inventory)

An uncapped grep over `Sources/` for `ScreenRecordingControl()`, `ScreenClipsSection(` and
`ScreenRecordingCenter.shared.start` returns exactly five sites, so there are **three** ways to start a
clip, not two:

| # | Entry point | Site |
|---|---|---|
| 1 | Menu-bar popover control | `Sources/HallE/MenuBar/PopoverRootView.swift:191` |
| 2 | Right-click status menu | `Sources/HallE/MenuBar/StatusItemController.swift:252-265` |
| 3 | **The meeting detail, inside the Workspace window** | `Sources/HallE/Workspace/WorkspaceDetailViews.swift:295` (comment at `:288-294` says the control must be reachable "from the meeting the owner is actually looking at") |

Clip lists render at `WorkspaceDetailViews.swift:138` and `:302`. Entry point 3 matters for the redesign:
it is the one surface that is **not** transient, so it is where failure messages actually survive — and it
is also the one the owner is least likely to have open during a call.

### 1.1 Preconditions the user must satisfy before the control is even usable

| Gate | Where | Effect |
|---|---|---|
| Mac App Store build | `ScreenRecordingViews.swift:533`, `ScreenRecordingController.swift:79-82,103-107` | The whole control is absent. |
| **An audio meeting recording must already be running** | `ScreenRecordingController.swift:86-89,103-107,136-139` | Otherwise `.unavailable` with *"Start the meeting recording first, then record the screen."* |
| `sessionFolder != nil` | `ScreenRecordingController.swift:138`, `ScreenRecorderCenter.swift:150-159` | Same message. |
| First-use consent | `ScreenRecordingConsent.swift:24-27,40-45` | Replaces the record control with an explainer row. |
| ≥ 2 GB free disk | `ScreenRecorderDisk.swift:21,28-31`, thrown at `ScreenRecorderSession.swift:199-201` | `.failed` with `ScreenRecorderDisk.refuseToStartMessage`. |

So before any screen recording is possible the user must already have performed a *separate* action —
start the meeting recording — in the popover (`Sources/HallE/MenuBar/PopoverRootView.swift:183`), the
status menu (`StatusItemController.swift:140`), or the New Recording window. This is ADR 0011 D3 and is
binding (`docs/architecture/decisions/0011-meeting-screen-recording.md:28-30`, `:1211-1217`: *"A clip may
**not** be recorded with no meeting recording running… The control explains itself instead"*), but it is a
two-action precondition the UI never offers to satisfy for you.

### 1.2 First use (consent not yet granted)

1. Left-click the menu-bar item → popover opens (`StatusItemController.swift:77-92`).
2. Control shows affordance `.consent` (`ScreenRecordingViews.swift:233-242`), rendered by
   `ScreenRecordingConsentRow` (`:615-646`) in its **collapsed** form: a borderless button also labelled
   *"Record screen"* (`:634-640`) — visually near-identical to the real record button.
3. **Click 1 — "Record screen"**: sets `expanded = true` (`:635`). *Nothing starts.* No picker, no clip.
4. The row now shows a title, a five-sentence body, and two buttons (`:621-632`).
5. **Click 2 — "I told them — record" / "Ya les avisé: grabar"** (`ScreenRecordingConsent.swift:76-78`):
   calls `onAccept()` → `ScreenRecordingCenter.grantConsent()` (`ScreenRecordingViews.swift:459-464`),
   which sets the preference and calls `publish()`. **It does not call `start`.** The in-code comment says
   so explicitly: *"The clip is not started here: the owner picks a quality next, with the reminder already
   read."* (`ScreenRecordingViews.swift:459-460`).
6. Control re-renders as `.start` with `message: nil` (`:241-242`). Visually this is the same two words,
   *Record screen*, that the user just clicked twice.
7. **Click 3 — "Record screen"** (the split button's primary action, `:598-600`) → `center.start(quality: .default)`
   → `controller.start(quality: .light)` (`ScreenRecordingController.swift:287`).
8. State `.choosingSurface` (`:312`). The popover is `.transient` (`StatusItemController.swift:32-33`) and
   closes as the picker takes focus — so the *"Choose the window or screen to record…"* line
   (`ScreenRecordingViews.swift:40-43`, `:244`) is shown on a surface that is disappearing.
9. **macOS `SCContentSharingPicker`** appears (`ScreenCaptureBackendLive.swift:104-113`). Window mode first,
   display allowed on 15.2+ (`:83-88`). **This step is imposed by the design, not only by macOS** — ADR 0011
   chose the picker precisely so Imba-Context never enumerates windows (`ScreenCaptureBackendLive.swift:16-25`,
   ADR `:555-559`). It cannot be removed without reopening that privacy decision.
10. **Click 4 — pick a window/display in the system picker** (whether macOS also requires a separate
    confirm button in that picker is **UNVERIFIED**). Then `SCStream.startCapture`
    (`ScreenCaptureBackendLive.swift:269`), writer opens (`ScreenRecorderWriter.swift:109-128`), and
    `ScreenRecorderSession.start` waits up to 5 s for a first frame (`ScreenRecorderSession.swift:250-255`).
11. Frames are written. `.recording` (`ScreenRecordingController.swift:354`); menu-bar icon becomes
    `rectangle.on.rectangle` tinted `.systemPurple` (`StatusItemController.swift:50-52,67-72`).

**First use: 3 in-app clicks plus the system picker, and the second of those three is labelled "record"
but records nothing.**

### 1.3 Later uses (consent granted, meeting already recording)

1. Open the popover (1 click).
2. **Click the split button's label → records Light immediately** (`ScreenRecordingViews.swift:598-600`).
   Or click its secondary region — a chevron, by SwiftUI convention; **UNVERIFIED** that one is drawn
   here — → a 2-item menu → click a quality (`:589-594`).
3. System picker → pick a surface.

**UNVERIFIED:** that a left-click on the label region of `Menu { … } label: { … } primaryAction: { … }`
with `.menuStyle(.button)` and `.controlSize(.small)` (`ScreenRecordingViews.swift:588-603`) actually
fires `primaryAction` rather than opening the menu, *inside an `NSPopover`*. This is the single most
important thing to verify by hand, because if SwiftUI renders this as a plain pull-down in this context,
the owner's description ("clicking Record screen quietly asks for a quality") is literally what happens
and this is a P1 bug rather than a UX nit. Nothing in the repo evidences the rendering; the only pins are
accessibility copy (`Tests/HallETests/ScreenRecordingUIWiringTests.swift:277-285`).

### 1.4 The right-click status menu path

`ScreenRecordingMenuState.items` (`ScreenRecordingViews.swift:295-303`) offers, with a meeting running,
**two items and no plain default**: *"Record screen · light"* and *"Record screen · high definition"*
(`:131-142`), pinned by `Tests/HallETests/ScreenRecordingUIWiringTests.swift:166-169`. So in the menu the
quality choice **is** mandatory — there is no "Record screen" item that just records. Without consent, the
menu item does not record at all; it opens the popover instead (`StatusItemController.swift:255-265`).

### 1.5 Every state the control can be in

| Affordance | Source state | What is on screen | Does a click record? |
|---|---|---|---|
| `.blocked` | `.unavailable(reason:)` | Disabled split button + reason line (`ScreenRecordingViews.swift:571-579`, `:604`) | No |
| `.consent` | `.idle`/`.failed` + no consent (`:237`) | Collapsed "Record screen" link, then explainer | **No — twice** |
| `.start` | `.idle` + consent (`:242`) | Split button + "Never uploaded." (`:576-578`) | Yes (Light) |
| `.choosing` | `.choosingSurface` (`:244`) | Mini spinner + greyed "Record screen" (`:565-570`) | — |
| `.recording` | `.recording` (`:246`) | Purple label, elapsed, Stop (`:552-562`) | — |
| `.finishing` | `.finishing` (`:248`) | Same spinner row as `.choosing` (`:565-570`) | — |
| `.failed` → `.start`/`.consent` | `.failed(message:)` (`:249-253`) | Same button + orange message (`:538-543`) | Yes |

Note `.choosing` and `.finishing` render identically (`ScreenRecordingViews.swift:565-570`); only the
caption below them differs.

---

## 2. Every way the user can believe a screen is being recorded when it is not

Context that makes all of these worse: **the only two surfaces that can show a screen-recording message
are the transient popover and the Workspace window.** `ScreenRecordingBannerRow` has exactly one call
site, inside `RecordingPromptBanner` (`Sources/HallE/Recording/RecordingArtifactViews.swift:23`), which is
instantiated only at `PopoverRootView.swift:144` and `Sources/HallE/Workspace/WorkspaceRootView.swift:76`.
During a call both are normally closed. The menu-bar item — the one always-visible surface — only
distinguishes `isRecordingClip`, i.e. strictly `.recording` (`StatusItemController.swift:67-72`,
`ScreenRecordingViews.swift:426`). `.choosingSurface`, `.finishing`, `.failed` and the consent state are
all **indistinguishable from idle in the menu bar**. And ADR 0011 rules out a notification as the remedy:
*"**No notification ever names a file or a surface.** Stream errors, low-disk stops and recovered orphans
surface **only in the existing in-app banner** and the clip list; `NotificationScheduler` is not given any
of this text. A macOS notification is visible on a shared screen, which is precisely the wrong place for
the name of what is being recorded."*
(`docs/architecture/decisions/0011-meeting-screen-recording.md:1073-1077`, echoed in
`ScreenRecordingController.swift:205-208`). Read strictly, the ban is on a notification **naming a file or
a surface**, and the "only in the in-app banner" sentence is scoped to stream errors, low-disk stops and
recovered orphans — so a contentless "Imba-Context is not recording the screen" indicator is arguably outside
it. That is an owner/ADR call, not mine; the menu-bar and HUD routes in §3.5 avoid the question entirely.

### 2.1 The owner's scenario — consent accepted, nothing started (P1)

Reproduced by reading: §1.2 steps 3-6. `grantConsent()` (`ScreenRecordingViews.swift:459-464`) does not
start. The accept button says *"record"* (`ScreenRecordingConsent.swift:76-78`). The resulting state is
`.idle` → affordance `.start` → `message: nil` (`ScreenRecordingViews.swift:241-242`), so **no text
anywhere says "not recording"**. Menu bar unchanged. Popover auto-closes on the next focus change.
This is a textbook case of the thing the owner wants eliminated.

### 2.2 Consent declined — "Not now" (P2)

`Button(ScreenRecordingConsent.decline) { expanded = false }` (`ScreenRecordingViews.swift:629`). Collapses
to the same "Record screen" link with no trace that the answer was recorded (it is not — nothing is
written). Indistinguishable on screen from the accepted state's button.

### 2.3 System picker cancelled, dismissed, or left open (P1)

- **Cancelled/dismissed:** `picker.pick` resolves `nil` (`ScreenCaptureBackendLive.swift:116-126`) →
  `ScreenRecorderSession.start` returns `nil` (`ScreenRecorderSession.swift:213`) → controller does
  `clearActive(); refreshIdle(); return` (`ScreenRecordingController.swift:314-319`). `refreshIdle()`
  sets `.idle` (`:427-429`) → `message: nil`. **Completely silent.** The comment at `:315-317` calls this
  "not a failure", which is true for the file system and false for the human.
- **Left open:** state stays `.choosingSurface` indefinitely. `isRecordingClip` is false, so the menu bar
  shows the ordinary calendar icon; the popover with its spinner has already closed. The only evidence is
  the picker window itself, which a user mid-call may well have behind their video app.
- The picker is force-cancelled when the meeting stops (`ScreenRecorderCenter.swift:245-248` →
  `ScreenRecorderSession.cancelPicking()` at `:182-185`), landing silently in `.unavailable`.

### 2.4 "Recording screen · 42:13" with zero frames written (P1 — worst case)

`ScreenRecorderSession.start` waits only `firstFrameTimeout` (default 5 s, `:152`, loop at `:252-255`) and
then returns a **non-nil** `ScreenCaptureStarted` with `startedAtUptime: nil`
(`ScreenRecorderSession.swift:264-267`) regardless of whether a frame ever arrived. The controller
therefore enters `.recording` (`ScreenRecordingController.swift:354`), the status item turns purple, and
the one-second ticker starts counting elapsed time (`ScreenRecordingViews.swift:490-510`). When the user
presses Stop, `closeActiveClip` finds `writer.hasMedia == false`, cancels the writer, deletes the file and
returns `nil` (`ScreenRecorderSession.swift:317-323`), so `stop()` throws `.notRecording`
(`:270-273`) and the controller lands on `.failed(message: "There is no screen recording to stop.")`
(`ScreenRecordingController.swift:383-389`, copy at `:189-191`). That message is both wrong (the user was
told it *was* recording) and only visible in the popover/Workspace banner.

The code path is not speculative: it is the pinned behaviour of
`Tests/HallETests/ScreenRecorderEngineTests.swift:139-151`
(`aClipThatNeverGotAFrameIsDiscardedAndItsEntryWithdrawn`), which asserts `start` succeeds, `stop` throws,
and the clip is abandoned. **UNVERIFIED:** how often a real `SCStream` yields no `.complete` frame for 5 s
(`ScreenCaptureBackendLive.swift:288-294` filters to `.complete` only, so a wholly static surface is a
plausible trigger). Only the code path is confirmed, not the frequency.

### 2.5 The writer fails mid-clip; frames are silently dropped (P2)

`ScreenRecorderWriter.append` returns `false` whenever `writer.status != .writing`
(`Sources/HallE/Recording/Screen/ScreenRecorderWriter.swift:135`) and that `false` is swallowed by
`FrameState.append` (`ScreenCaptureBackendLive.swift:218-227`) and by the `@discardableResult` seam
(`ScreenRecorderWriter.swift:42-43`). At finish, `writer.status == .failed` produces a `failureMessage`
(`ScreenRecorderWriter.swift:171-175`) which `ScreenRecorderSession` only **logs**
(`ScreenRecorderSession.swift:325-327`). The UI reports a normal finished clip. The user gets a truncated
or near-empty `.mp4` with a plausible duration and no warning anywhere.

### 2.6 Missing macOS Screen Recording permission (P1, partly UNVERIFIED)

By deliberate design Imba-Context never calls `CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess`
(`ScreenCaptureBackendLive.swift:21-25`), so the app **cannot tell the user the permission is missing
before they try**. ADR 0011 records this as an open Unknown — whether `SCContentSharingPicker` even needs
the TCC grant is explicitly unresolved
(`docs/architecture/decisions/0011-meeting-screen-recording.md:320-331`). If capture is refused,
`stream.startCapture()` throws (`ScreenCaptureBackendLive.swift:268-274`), propagates through
`ScreenRecorderSession.start` (`:244-248`) and lands as
`.failed(message: error.localizedDescription)` (`ScreenRecordingController.swift:355-358`) — **a raw, system-supplied Foundation/ScreenCaptureKit error string, not Imba-Context copy**, shown only in the popover/Workspace banner, with
no "Open System Settings" button. The deep link to that very pane already exists —
`SystemSettingsOpener.openSystemAudioPrivacy()` opens `…?Privacy_ScreenCapture`
(`Sources/HallE/Support/SystemSettingsOpener.swift:21-23`) — but it is only ever called from the **Mac
audio** paths (`Sources/HallE/Recording/MeetingAudioPresentation.swift:70`,
`Sources/HallE/Recording/NewRecordingWindowController.swift:107,126`), never from the screen-recording
failure path. The microphone, Mac-audio and speech permissions all do offer that button
(`MeetingAudioPresentation.swift:69-70`, `Sources/HallE/Onboarding/OnboardingView.swift:111`,
`Sources/HallE/Settings/TranscriptionSettingsView.swift:388`).
**UNVERIFIED:** the exact macOS behaviour without the grant, and whether macOS's own capture indicator
appears.

### 2.7 Meeting ended or changed while the picker was up (P2)

The clip is started and then immediately stopped and its file deleted
(`ScreenRecordingController.swift:330-343`), landing on `.unavailable(reason: meetingChangedReason)`
(`:96-99`). Correct behaviour, invisible surface: same popover/banner problem.

### 2.8 Stream died on its own (P2)

Window closed / display gone → `SCStreamDelegate` (`ScreenCaptureBackendLive.swift:305-313`) →
`finalizeFromEngine` with a default sentence (`ScreenRecorderSession.swift:227-235`) →
`handleStreamFailure` → `.failed` (`ScreenRecordingController.swift:419-423`). The clip up to that point
is kept, which is right; but the user who believes they are still recording learns nothing unless the
popover or Workspace is open. Same for the low-disk stop (`ScreenRecorderDisk.swift:62-64`, triggered at
`ScreenRecorderSession.swift:339-351`).

### 2.9 Display picked, then refused — `DisplayProtectionUnavailable` (P2)

The user picks a whole display; `ScreenCapturePrivacy.filterForCapture` cannot build an
own-windows-excluded filter and throws (`ScreenCaptureBackendLive.swift:170-183`, thrown from `:236-247`).
That propagates out of `ScreenRecorderSession.start` (`:244-248`) to
`.failed(message:)` (`ScreenRecordingController.swift:355-358`). The copy is good
(`ScreenCaptureBackendLive.swift:179-182`) but, again, is shown only in the popover/Workspace banner —
which is closed, because the picker just had focus. The user went through the whole picker ceremony and
is recording nothing.

### 2.10 The clip was written but the meeting was not told (P3 — and dead in the shipping app)

`writeFailure` (`ScreenRecordingViews.swift:361-365`, surfaced at `:417-419`) is set **only by the
fallback controller**, which exists only when `ScreenRecorderCenter` was never installed. In the real app
the installed controller's callbacks are `ScreenRecorderCenter.wire()`'s, which **discard the
`recordClip` result** (`Sources/HallE/Recording/Screen/ScreenRecorderCenter.swift:81`, `:91`, `:108` — all
`_ = …`). So in the shipping app a clip whose metadata could not be written to `session.json` produces
**no message at all**, not even the invisible one.

### 2.11 The stream dies during the first-frame wait — `.failed` is erased (P2)

If the stream dies while `ScreenRecorderSession.start` is in its 5 s first-frame loop
(`ScreenRecorderSession.swift:252-255`), `finalizeFromEngine` clears `active`
(`:281-291`) and `start` then returns **`nil`** (`:257-261`). The controller reads `nil` as "picker
dismissed" and runs `clearActive(); refreshIdle()` (`ScreenRecordingController.swift:314-319`), and
`refreshIdle()` sets state unconditionally (`:427-429`). The outcome is order-independent and bad either
way: if `handleStreamFailure` ran first, `refreshIdle()` **overwrites** its `.failed` message; if it runs
second, its own guard `guard state.isBusy` (`:420`) is already false, so it returns without setting
anything. Either way the user lands on silent `.idle` after the engine really did fail.

### 2.12 Nothing, anywhere, ever says "no screen recording was made" (P2 — the end of the owner's story)

When the meeting is over and the owner goes looking, `ScreenClipsSection` renders **nothing at all** for a
meeting with no clips — `if !items.isEmpty` (`ScreenRecordingViews.swift:729-731`), with the comment at
`Sources/HallE/Workspace/WorkspaceDetailViews.swift:299-301`: *"Renders nothing when the meeting has no
clip, so a meeting without video looks exactly as it does today."* The notice renderer does the same:
every entry point returns `nil` when there is nothing to say
(`Sources/HallE/Recording/Screen/ScreenRecordingNotice.swift:19-21`, `:50`). That is deliberate and right
for a meeting nobody tried to record — but it means a meeting where the user **tried and failed** is
byte-identical to one where they never tried. This is precisely the moment the owner described ("they go
see if they recorded the meeting"). A redesign should distinguish *attempted and produced nothing* from
*never attempted*. (The `transcript.json` zero-clip form the ADR mentions at
`docs/architecture/decisions/0011-meeting-screen-recording.md:1155` was **not read**; it is an artifact
key for an AI, not something the user sees.)

### 2.13 Silent no-op start (P3)

`ScreenRecordingCenter.start` returns silently if consent is missing
(`ScreenRecordingViews.swift:444-446`). Today only `StatusItemController.startScreenClip` guards against
hitting it (`StatusItemController.swift:259-265`), so any future caller inherits a silent no-op.

---

## 3. Proposed redesign — one click starts recording

Design constraints that **cannot** be removed:
- The macOS system content picker. Imposed by ADR 0011's privacy argument, not only by macOS
  (`ScreenCaptureBackendLive.swift:16-25`, ADR `:555-559`). One picker interaction per clip stays.
- The macOS Screen Recording TCC grant, if required (UNVERIFIED, ADR `:320-331`).
- A clip only exists alongside a running meeting recording (ADR `:28-30`, `:1203-1211`).

### 3.1 Keep the split button, make the first use continue into the action

Minimal, highest-value change: **`grantConsent()` should start the clip.**

- `ScreenRecordingViews.swift:459-464` → `grantConsent()` becomes `grantConsentAndStart(quality:)`:
  set the preference, `publish()`, then `await controller.start(quality: .default)`.
- `ScreenRecordingConsentRow`'s accept button (`:627`) then does what its label already promises
  (`ScreenRecordingConsent.swift:76-78`). First use becomes: click *Record screen* → read → click
  *I told them — record* → picker. **Two in-app clicks, down from three, and no click that lies.**
- The decline button (`:629`) should leave a one-line trace (*"Not recording."*) rather than collapsing
  into the same button; set `model.message` for one render.

### 3.2 Make the status menu honour the same default

`ScreenRecordingMenuState.items` (`ScreenRecordingViews.swift:295-303`) should return
`[.record(.default), .recordOther(.highDefinition)]` — i.e. a plain **"Record screen"** item that records
Light, with High definition demoted to a submenu or a second, clearly secondary item. Today the menu has
no one-click default at all; this is where "it asks me which quality" is literally true.

### 3.3 Where the quality choice lives

**Option A (ADR-compatible, recommended now).** Leave the choice exactly where it is — the chevron half of
the split button and the menu's second item — and fix only the labelling and the menu default. This needs
**no ADR change**: ADR 0011 B1 already specifies "Light preselected, not remembered", which is what the
split button implements (ADR `:421-426`, `:559-566`).

**Option B (needs an owner decision + ADR amendment).** A persistent default in Settings → Recording. ADR
0011 lists this as B2 and leaves it *unbuilt*, with a hard constraint: *"if it is ever wanted its allowed
values are **Light** or **Ask every time**, never **High**"* (ADR `:1202-1204`, also `:425-426`, `:1172`).
So a *remembered* choice is permissible only in that restricted form — and note that one of the two
permitted values, **"Ask every time"**, is precisely the mandatory-choice pattern the owner is now
rejecting, so only *Light* is actually compatible with the one-click goal. Storage would be a new
`AppPreferences` key beside `screenRecordingConsentGranted` (`ScreenRecordingConsent.swift:24-27`), read in
`ScreenRecordingController.preselectedQuality` (`ScreenRecordingController.swift:266-268`), which is today
hard-wired to `.default`. **Do not implement B without the owner saying so** — it is the one thing the ADR
treats as a reversal of a stated owner requirement (ADR `:32-36`).

### 3.4 Remove the two-action precondition

When the control is `.blocked` because no meeting is recording
(`ScreenRecordingController.swift:86-89`), the disabled button plus an instruction sentence
(`ScreenRecordingViews.swift:571-579`) is exactly the "go do something else first" pattern the owner wants
gone. Replace it with an **enabled** button labelled *"Record meeting + screen"* that starts the audio
recording and then `start(.default)` once `RecordingService.shared.isRecording` is true. This keeps ADR D3
intact — there is still never a screen-only session — while turning two decisions into one click.
**Caveat:** `WorkspaceNavigation.startRecording()` (the call behind the popover's Start button,
`Sources/HallE/MenuBar/PopoverRootView.swift:183`) is **not** a one-click start — it is
`NewRecordingWindowController.shared.show()` (`Sources/HallE/Workspace/WorkspaceModels.swift:778-780`),
i.e. it opens the 560x510 New Recording window (title, audio source, output check, Start — see
`docs/design/grafito/audit/mac-map.md:24`). So this item needs a direct `RecordingService` start path, or
it inherits a second window; whether such a path exists is UNVERIFIED (I did not read `RecordingService`).
It does change the behaviour that
`Tests/HallETests/ScreenRecordingUIWiringTests.swift:162-164` and `:211-220` pin (see §4).

### 3.5 Unmistakable feedback — live and NOT live

The core defect is that six states are invisible outside two closable windows. Proposals, in order of value:

1. **Make the menu-bar item reflect `isBusy`, not just `isRecording`.** `StatusItemController.swift:67-72`
   reads `ScreenRecordingCenter.shared.isRecordingClip`; add the `.choosingSurface` / `.finishing` /
   `.failed` cases with distinct symbols and tool tips (`ScreenRecordingViews.swift:428-435` already
   exposes `isBusy` and `showsInBanner`). This is the only always-visible surface and it is free.
2. **A small always-on-top recording HUD** while `isBusy || .failed`, showing elapsed time and Stop —
   the same content as `ScreenRecordingBannerRow` (`ScreenRecordingViews.swift:653-682`) hosted in a
   non-activating `NSPanel`, for which the repo already has a pattern
   (`Sources/HallE/Recording/AdHocNamePanelController.swift:17,42`). This is the single change that would
   have prevented the owner's lost meeting.
3. **Never leave a cancelled start with `message: nil`.** `refreshIdle()`
   (`ScreenRecordingController.swift:427-429`) and the picker-cancelled branch (`:314-319`) should set a
   short, decaying message — e.g. *"Nothing was recorded — the picker was closed."* Note this collides
   with `Tests/HallETests/ScreenRecordingUITests.swift:33` ("an ordinary idle control says nothing"), so
   carry it as its own state (e.g. `.cancelled(message:)`) rather than by giving plain `.idle` a message.
4. **Never show `.recording` without a frame.** Do **not** simply throw at 5 s: the engine tolerates a
   late first frame on purpose (*"A clip is still recorded; the offset is simply stamped late"*,
   `ScreenRecorderSession.swift:117-118`, `:250-251`), and a hard throw would abort legitimately slow
   captures. Add a distinct **"waiting for picture"** state that is visibly *not* "Recording screen",
   escalating to a failure only if no frame has arrived after a longer window (and give
   `ScreenRecorderSession` a way to report "started, no picture yet" rather than a plain
   `ScreenCaptureStarted`, `:264-267`). Whatever is chosen, it must **not** be `return nil`: `nil` means
   "picker dismissed" to the controller (`ScreenRecordingController.swift:314-319`) and would land in
   exactly the silent `.idle` of §2.3. Fix §2.11 in the same pass.
5. **Surface `result.failureMessage`** from `ScreenRecorderSession.swift:325-327` into
   `onStreamFailure` / the clip row rather than only `Log.rec`.
6. **Give the permission failure a real message and a button.** Map a capture-start failure to bilingual
   copy plus the existing `Privacy_ScreenCapture` deep link
   (`Sources/HallE/Support/SystemSettingsOpener.swift:21-23`; add a correctly named alias — today it is
   `openSystemAudioPrivacy()` and is only used by the audio paths), matching
   `MeetingAudioPresentation.swift:69-70`.
7. Differentiate `.choosing` from `.finishing` visually (`ScreenRecordingViews.swift:565-570`).

ADR 0011 forbids a **notification** for any of this
(`docs/architecture/decisions/0011-meeting-screen-recording.md:1075-1077`), so items 1-2 are the
ADR-compatible route and must be preferred over a `UNUserNotification`.

---

## 4. What the ADR and the tests say, and what would have to change

### 4.1 ADR text a redesign touches

| ADR line | Quote | Status under this proposal |
|---|---|---|
| `:32-36` | "the **default must be the lowest quality**… High definition happens **only** if the user picks it at the moment of recording, and that choice is **never remembered**" | **Unchanged by Option A.** Option B contradicts it and needs an owner decision. |
| `:425-426` | "B1… Exactly what the owner asked for"; "B2… the stored value must be *Light or ask*, never *High*" | Option B is already pre-authorised in that restricted form. |
| `:559-566` | "shows a two-item quality control… with **Light preselected every single time**… The chosen quality applies to **that clip only**" | Option A conforms. A Settings default would need this paragraph rewritten. |
| `:1202-1204` | "**No persistent quality default.** … B2 stays unbuilt; if it is ever wanted its allowed values are *Light* or *Ask every time*, never *High*." | The exact text to amend for Option B. |
| `:998-1000` | "**The quality choice not being remembered** costs the owner one click per clip" | The ADR knowingly bought one extra click. Worth re-reading with the owner. |
| `:1053-1060` | "**A one-time, first-use confirmation.** Before the very first screen clip ever, Imba-Context shows a confirmation **sheet**… acknowledged once and remembered as a single boolean in `OnboardingState`, the established home for exactly this" | **Already drifted, twice:** the code uses an inline expanding row, not a sheet (`ScreenRecordingViews.swift:612-614` defends the change), and stores the boolean in `AppPreferences.screenRecordingConsentGranted` (`ScreenRecordingConsent.swift:20-27`), not `OnboardingState`. Precedent that this ADR's UI prose has already been departed from deliberately. |
| `:1073-1077` | "No notification ever names a file or a surface. Stream errors, low-disk stops and recovered orphans surface **only in the existing in-app banner** and the clip list… A macOS notification is visible on a shared screen" | Constrains §3.5; favour the menu-bar item and a HUD. |
| `:1211-1217` | "A clip may **not** be recorded with no meeting recording running… The control explains itself instead" | §3.4 keeps this (it starts the audio first), but changes "explains itself" to "offers to fix it". Worth an ADR note. |
| `:320-331` | the TCC Unknown | Still open; any permission copy must not assert an answer. |

Nothing in the ADR requires that accepting consent *not* start the clip. §3.1 is an implementation choice
(`ScreenRecordingViews.swift:459-460`), not an ADR requirement — it can be changed without an ADR revision.

### 4.2 Tests that would need updating

| Test | Line | What it pins | Breaks under |
|---|---|---|---|
| `aRunningMeetingOffersBothQualitiesLightFirst` | `Tests/HallETests/ScreenRecordingUIWiringTests.swift:167-169` | `state(meeting: true).items == [.record(.light), .record(.highDefinition)]` | §3.2 |
| `withoutAMeetingThereIsOneDisabledItem` | `Tests/HallETests/ScreenRecordingUIWiringTests.swift:162-164` | `state(meeting: false).items == [.unavailable]` | §3.4 |
| `theDisabledItemCarriesNoAction` | `Tests/HallETests/ScreenRecordingUIWiringTests.swift:211-220` | the no-meeting item has `action == nil` and `isEnabled == false` | §3.4 |
| `everyMenuTitleIsTranslated` | `Tests/HallETests/ScreenRecordingUIWiringTests.swift:183-192` | the four `Item` cases | §3.2 (new case) |
| `theRecordLabelNamesTheQualityItRecordsIn` | `Tests/HallETests/ScreenRecordingUIWiringTests.swift:277-285` | the a11y label contains `ScreenClipQuality.default.displayName` | Option B (default becomes dynamic) |
| `lightIsFirstAndIsTheDefault` | `Tests/HallETests/ScreenRecordingUITests.swift:99-102` | `ScreenClipQuality.default == .light` | Option B only if the stored value is read here |
| `theFirstUseConfirmationReplacesTheQualityMenu` | `Tests/HallETests/ScreenRecordingUITests.swift:24-35` | `.consent` for no-consent idle, `.start` for consented idle, **and `ready.message == nil`, "an ordinary idle control says nothing"** (`:33`) | §3.1 is compatible (the affordance mapping is unchanged). **§3.5 item 3 breaks this line**: a post-cancel "Nothing was recorded" message on a plain `.idle` state contradicts it, so either the message needs its own state/field or this assertion must be narrowed. |
| `aFailureKeepsTheConsentAffordance` | `Tests/HallETests/ScreenRecordingUITests.swift:39-45` | `.failed` keeps `.consent`/`.start` and `model.message` is the failure text | §3.1 compatible; constrains how §3.5 item 3 is implemented |
| `preselectedQuality` assertions | `Tests/HallETests/ScreenRecordingControllerTests.swift:79`, `:184` | `controller.preselectedQuality == .light` before and after an HD clip | **Option B directly** |
| `aClipThatNeverGotAFrameIsDiscardedAndItsEntryWithdrawn` | `Tests/HallETests/ScreenRecorderEngineTests.swift:139-151` | `start` **succeeds** and `stop` **throws** when no frame ever arrives | **§3.5 item 4 — this test encodes the §2.4 bug and must be rewritten** |
| `dismissingThePickerLeavesNoTrace` | `Tests/HallETests/ScreenRecordingControllerTests.swift:190-201` | after a cancelled picker: `state == .idle`, `clips.isEmpty`, and the doc comment says *"no error message"* | **§3.5 item 3 — this test encodes the §2.3 silence and must be rewritten** (to `.cancelled(message:)` or equivalent) |
| `aBackendFailureSurfacesAsAMessageAndStopsNothingElse` | `Tests/HallETests/ScreenRecordingControllerTests.swift:203-215` | a backend throw lands as `.failed(message: FakeBackend.failureMessage)` and leaves the meeting audio running | Constrains §3.5 item 6: wrapping the permission error in friendly copy changes what this asserts |

Also likely affected by copy changes: `Tests/HallETests/ScreenRecordingUITests.swift:194-201` (consent
copy keys) and the Spanish-parity suite (`Tests/HallETests/SpanishParityTests.swift`, referenced from
`docs/design/grafito/audit/mac-map.md:214`).

---

## 5. Risks

1. **The split button may not behave as a split button.** Everything in §1.3 rests on `primaryAction`
   firing on a label click inside an `NSPopover` (`ScreenRecordingViews.swift:588-603`). UNVERIFIED.
   If it does not, the owner's literal complaint is the bug and §3.1 alone will not fix it; the fix would
   be an explicit `HStack { Button("Record screen") … ; Menu { … } }`.
2. **Auto-starting the clip from consent (§3.1) raises the picker immediately after the user reads a
   privacy reminder.** That is the intent, but it compresses two deliberate moments into one; the ADR's
   security section wants the reminder *read* (`:1053-1060`).
3. **"Record meeting + screen" (§3.4) starts an audio recording** — a bigger side effect than the button's
   old disabled state implied. It must say so in the label and must not fire if microphone permission is
   missing (`MeetingAudioPresentation.swift:69-70` is the existing failure path).
4. **A persistent quality default (Option B) is the one outcome ADR 0011 explicitly excluded** for the
   `High` value (`:32-36`, `:1202-1204`). Do not build it on this audit's authority.
5. **Changing the first-frame contract (§3.5 item 4) touches the ordering gates** `settleBeforeFinalizingAudio`
   / `settleBeforeRefiling` / the terminate guard (`Sources/HallE/Recording/Screen/ScreenRecorderCenter.swift:186-258`)
   and the recovery pass (`Sources/HallE/Recording/Screen/ScreenRecorderRecoveryPlan.swift`). A clip that
   now never reaches `.recording` must still leave no orphan file; `onClipAbandoned`
   (`ScreenRecorderSession.swift:320`, wired at `ScreenRecorderCenter.swift:112-118`) already covers that,
   but the controller-side path is new.
6. **An always-on-top HUD (§3.5 item 2) is itself a Imba-Context window**, which must be excluded from a display
   capture (`ScreenCaptureBackendLive.swift:46-51`, ADR Unknown 2 at `:332-348`). Adding a window during a
   display clip risks exactly the leak that Unknown is about.
7. **A menu-bar item that changes for `.choosingSurface`** adds visual churn to the one surface the user
   watches; keep the idle and choosing symbols clearly distinct but quiet.
8. **No visual verification was possible.** No build, no screenshot, no run. All rendering claims are
   inferred from source. Per `docs/design/grafito/audit/mac-map.md:150-166` there is a `HALLE_DEBUG_*`
   headless path, but no hook exists for this control's states.

---

## 6. Coverage — what I read and what I did not

**Read in full:** `Sources/HallE/Recording/Screen/ScreenRecordingController.swift`,
`ScreenRecordingViews.swift`, `ScreenRecordingConsent.swift`, `ScreenRecorderSession.swift`,
`ScreenRecorderCenter.swift`, `ScreenRecorderPresets.swift`, `ScreenCaptureBackendLive.swift`,
`ScreenRecorderWriter.swift`, `ScreenRecorderDisk.swift`; `Sources/HallE/MenuBar/PopoverRootView.swift`;
`Sources/HallE/MenuBar/StatusItemController.swift:30-270`;
`Sources/HallE/Recording/RecordingArtifactViews.swift:1-95`;
`docs/design/grafito/audit/mac-map.md`.

**Read in part (greps and targeted ranges):** `docs/architecture/decisions/0011-meeting-screen-recording.md`
(§requirements, §B, §Security, §Unknowns, §Decisions, §Slices);
`Sources/HallE/Recording/Screen/ScreenClip.swift:34-60`;
`Sources/HallE/Settings/PrivacySettingsView.swift:7-82` (the "Ask me again" row — the only way to revoke
consent, `:72-75`); `Sources/HallE/Support/SystemSettingsOpener.swift:1-30`;
`Sources/HallE/Workspace/WorkspaceModels.swift:778-781`;
`Tests/HallETests/ScreenRecordingUITests.swift`, `ScreenRecordingUIWiringTests.swift:140-221`, `:256-294` (`:230-259` not read),
`ScreenRecordingControllerTests.swift` (read `:74-82`, `:190-215`; grep hits only at `:300-310` and `:360-400`),
`ScreenRecorderEngineTests.swift` (greps + `:130-160`).

**Not read (so claims about them are absent, not negative):**
`ScreenRecordingArtifacts.swift`, `ScreenClipStore.swift`,
`ScreenRecorderClipIndex.swift`, `ScreenRecorderRecoveryPlan.swift`;
`Sources/HallE/Recording/RecordingService.swift`, `RecordingRecovery.swift`,
`Sources/HallE/AppDelegate.swift` (the quit gate);
`Tests/HallETests/ScreenRecordingLifecycleTests.swift`, `ScreenRecordingNotice*Tests.swift`,
`ScreenRecorderRecoveryTests.swift`, `ScreenRecorderPresetTests.swift`, `ScreenRecorderWriterTests.swift`.
§4.2's list of affected tests therefore covers only the files I opened; a full `swift test` is the only
way to enumerate the rest.
