# Audio (meeting) recording: every way to start, stop and find one

Read-only audit of the Mac app on branch `design/grafito`. Nothing was built, run or modified.
Paths are repo-relative. Every claim carries `file:line` taken from a direct read or `grep -n` on
**this** branch (the older `docs/design/grafito/audit/mac-map.md` was written against `main @ db0b5cd`
and its line numbers were not reused). Line references were taken from `Read` output or `grep -n`;
a handful of range references (`:x-y`) were derived from contiguous reads and may be off by one at
the edges — the symbol named in each row is authoritative. Anything not confirmed from source is
marked **UNVERIFIED**, and §7 step 0 lists the two UNVERIFIED items that must be settled by running
the app before the design work starts.

Screen recording is covered only where it touches an audio flow; it has its own audit.

## 0. Counting convention

- **1 click** = one mouse click **or** one keystroke. Opening the menu-bar popover counts as 1
  (clicking the status item). A dialog button counts as 1.
- **Best case** = signed in, mic permission already granted, idle, no first-run prompts.
- **First-run case** = adds the macOS microphone TCC prompt (`RecordingService.swift:224-229`) and,
  for Mac-audio capture, the system-audio permission the tap needs (`RecordingService.swift:294-317`).
- **"Audio actually being captured"** = `RecordingService.state == .recording`
  (`RecordingService.swift:341`). With Mac audio selected, that is reached only after the tap has
  written a real frame, with a **4-second** wait loop (`RecordingService.swift:300-315`); a tap that
  writes nothing within it throws and the whole start fails (`:313-315`, `:325`).

## 1. The table

| # | Entry point | file:line | Clicks to capture (best / first run) | What can silently prevent capture | Feedback the user gets |
|---|---|---|---|---|---|
| 1 | Menu-bar icon → popover → **"Start recording…"** | `MenuBar/StatusItemController.swift:77-84` → `MenuBar/PopoverRootView.swift:183` → `Workspace/WorkspaceModels.swift:778` | **3 / 4+** (icon, button, then *Start recording* in the window) | Signed out / expired / already recording → the Workspace window opens instead, with no message (`Recording/NewRecordingWindowController.swift:18-22`). Non-idle state returns silently (`RecordingService.swift:212`). Account partition changed → back to `.idle`, no message (`:231`). Start is disabled while the Mac-audio test runs or the picked app is closed (`NewRecordingWindowController.swift:58`) | Window closes, Workspace opens on the new recording (`NewRecordingWindowController.swift:224`); status item turns red (`StatusItemController.swift:68-69`); live banner (`Recording/RecordingArtifactViews.swift:14-27`); floating name panel (`Recording/AdHocNamePanelController.swift:33-46`) |
| 2 | Status item **right-click** → "Start recording…" | `StatusItemController.swift:140`, `:236` | **3 / 4+** | Same as #1. Signed-out users get a 2-item sign-in menu instead (`StatusItemController.swift:182-189`) | Same as #1 |
| 3 | Workspace toolbar **record button** | `Workspace/WorkspaceRootView.swift:123-125` | **2 / 3+** (window already open) | Same as #1. Label is **"Start recording"** with *no* ellipsis, yet it opens a window — see §3 trap A | Same as #1 |
| 4 | Onboarding **"Record now"** | `Onboarding/OnboardingView.swift:124-128` | **2 / 3+** | Same as #1; also disabled when mic is not granted or something is recording (`:132`) | Same as #1 |
| 5 | Calendar event row → **Record** button | `Agenda/EventRowView.swift:258` → `FeatureHooks/AppFeatureHooks.swift:39-42` → `Pipelines/RecordingCoordinator.swift:47-51` | **2 / 3+** (Record, then a button in the consent alert) | Cancel or Esc → `calendarConsent()` returns `nil` → `startRecording` returns with **no state change and no message** (`RecordingCoordinator.swift:48`, `Recording/MeetingAudioPresentation.swift:48`). Already recording → silent `return` (`RecordingCoordinator.swift:48`) | Alert; then banner / status item / Workspace as #1. `presentFailureIfNeeded` alerts only when state is `.failed` (`MeetingAudioPresentation.swift:53-55`) |
| 6 | Calendar event ••• menu → **Start recording** | `EventRowView.swift:200` | **3 / 4+** (hover + menu + item, then the alert) | Same as #5 | Same as #5 |
| 7 | **Join** a meeting with auto-record on | `Recording/MeetingLauncher.swift:22-25` → `RecordingCoordinator.startAutomaticRecording` `:53-59` | **1 / 2+** — and **0 prompts** | Preference off (default `false`, `Models/AppPreferences.swift:72-75`), event has no `meetingURL`, or already recording — all silent (`MeetingLauncher.swift:6-13`, `RecordingCoordinator.swift:54-56`) | Only the banner/status item. Nothing says "I started recording because you joined" |
| 8 | **Detected call prompt** (Chrome / Zoom / WhatsApp desktop) | `Recording/CallDetectionCoordinator.swift:111`, `:124` → `RecordingCoordinator.startDetectedCall` `:63-88` | **1 / 2+** — the single best path in the app | Debounce or an existing recording suppresses the prompt (`CallDetectionCoordinator.swift:99-100`). Dismiss → silent. Local-event create failure → its own alert (`:130-133`) | NSAlert; then banner / status item. `presentFailureIfNeeded` only on `.failed` (`RecordingCoordinator.swift:83`) |
| 9 | Status menu → **"Record WhatsApp call…"** | `StatusItemController.swift:141`, `:267-273` → `RecordingCoordinator.startCallRecording` `:196-215` | **3 / 4+** | Cancel → silent `return` (`RecordingCoordinator.swift:207`). Already recording → silent `return` (`:198`). The item is shown **even when WhatsApp is not running** | Alert, then banner / status item |
| 10 | **Notification** (meeting reminder) | `Notifications/NotificationCopy.swift:45-54` | **impossible** | — | The reminder offers Join / Open meeting / Prepare note / Snooze. **There is no Record action.** See §4 finding R3 |
| 11 | **Keyboard / global shortcut** | — | **impossible** | — | `grep -rn "RegisterEventHotKey\|addGlobalMonitorForEvents" Sources/HallE` → **zero hits**. The main menu has no Record item (`AppDelegate.swift:310-350`). There is no keystroke that starts or stops a recording |
| 12 | **Stop** — popover | `PopoverRootView.swift:181` | **2** (icon, Stop) | — | Banner and status item clear; nothing confirms where the file went (§5) |
| 13 | **Stop** — live banner | `RecordingArtifactViews.swift:60-65` | **1** (banner is already on screen in the popover/Workspace) | — | Same |
| 14 | **Stop** — Workspace toolbar | `WorkspaceRootView.swift:117-121` | **1** | — | Same. The button's only label is elapsed time; "Stop recording" is in the tooltip |
| 15 | **Stop** — status menu | `StatusItemController.swift:136`, `:242-246` | **2** | — | Same |
| 16 | **Stop** — meeting row button | `EventRowView.swift:256` | **1** | Calls `recorder.stop()` **directly** rather than `ScreenRecordingCenter.stopMeetingRecording` — cosmetic only, see §4 finding R1 | Same |
| 19 | **Shared / paired device: "Record here on this Mac…"** | `Shared/SharedMeetingsView.swift:337`, `:326` (take over) → `Shared/SharedMeetingCoordinator.swift:479-518` | **4+ / 5+** (status menu, Open Workspace or Settings → Devices, the row's button, the alert button) | Not paired, busy, lease already owned, or already recording → silent `return` (`SharedMeetingCoordinator.swift:480`). A failed lease claim or `!NSApp.isActive` throws into `setActionError` (`:517`), which is an inline message, not an alert | Its own consent NSAlert (`:481-492`); then `statusMessage` "Recording on this Mac. Audio stays here." (`:516`) plus the usual banner / status item |
| 17 | **Stop** — notification action | `NotificationCopy.swift:59`, `Notifications/NotificationDelegate.swift:33-35` | **1** | Only attached to the silence / scheduled-end prompt categories, and ignored unless the session and prompt IDs still match (`NotificationDelegate.swift:27-31`) | Same |
| 18 | Automatic stop (silence, scheduled end, lost lease, source ended) | `RecordingService.swift:683-686`, `:625-627`; `CallDetectionCoordinator.swift:47-53` | 0 | A closed browser tab stops the recording (`CallDetectionCoordinator.swift:52` → `:137-140`) | Banner countdown while prompted (`RecordingService.swift:703-712`); after the stop, the reason survives only as a line in the recording's own detail (`RecordingArtifactViews.swift:196-199`) |

## 2. Minimum achievable clicks, and how to get there

| Path | Today | Achievable | Change |
|---|---|---|---|
| Menu-bar icon → recording | 3 | **2** | Make the popover button start capture immediately with the remembered source, and let the user rename in the panel that already exists (`AdHocNamePanelController.swift:33-46`). The plumbing is already there: `AdHocMeeting.start` starts the capture at `Recording/AdHocMeeting.swift:180` **before** it asks for a name at `:190-192` |
| Status item right-click → recording | 3 | **2** | Same, from `StatusItemController.swift:236` |
| Workspace toolbar → recording | 2 | **1** | Same, from `WorkspaceRootView.swift:123` |
| Calendar event → recording | 2 | **1** | Keep the consent *notice*, drop the *source choice* from it (§3 trap E) |
| Join → recording | 1 | **1** (already) | Add an "I started recording" confirmation; today it is invisible |
| Reminder notification → recording | ∞ | **1** | Add a `RECORD` action to `Category.meeting` (`NotificationCopy.swift:45-54`) |
| Keyboard → start / stop | ∞ | **1 keystroke** | A global hotkey, or at minimum a main-menu item with a key equivalent in `AppDelegate.makeMainMenu` (`AppDelegate.swift:312-350`) |

### What the one-click start needs

1. **A remembered audio source.** There is none. `MeetingAudioPresentation.defaultSource`
   (`MeetingAudioPresentation.swift:9`) is a computed constant (`.computer` when Mac audio is
   available, else `.microphoneOnly`), and `NewRecordingView` resets its picker to it on every open
   (`NewRecordingWindowController.swift:39`). `grep -n "defaultAudioSource\|lastAudioSource"` over
   `Sources/HallE` → zero hits. The only recording-source preferences that exist are the two
   calendar auto-record flags (`Models/AppPreferences.swift:72-81`). **Add
   `AppPreferences.lastMeetingAudioSource`, write it on every successful start, read it for the
   one-click path, and surface it in Settings → Recording** (`Settings/RecordingSettingsView.swift:20`).
2. **Never block on a name.** Already true for the ad-hoc panel; the New Recording window's name
   field (`NewRecordingWindowController.swift:72-76`) is the only place a name is asked *before*
   capture, and it then asks again in the panel if left blank.
3. **Keep the New Recording window as the optional route.** Lift `start()`
   (`NewRecordingWindowController.swift:151-227`) out of the private view into a
   `RecordingQuickStart` type so the popover, the status menu and the toolbar can call it directly,
   and leave the window reachable from a split-button's menu arrow ("Record with…") and from
   Settings. The consent line (`:118`) moves to the live banner's first seconds; the inline error
   (`:120-129`) becomes the existing `presentFailureIfNeeded` alert.

## 3. Trap inventory: a click that reads as "do it" but only opens a chooser

This is the exact class of defect the owner hit with screen-recording quality.

| ID | Where | file:line | Why it is a trap |
|---|---|---|---|
| **A** | Workspace toolbar | `WorkspaceRootView.swift:124` | Label is **"Start recording" / "Iniciar grabación"** with **no ellipsis**. Under macOS HIG an ellipsis-free command must act. It opens a 560×510 window instead |
| **B** | Onboarding | `OnboardingView.swift:126-128` | Label is **"Record now" / "Grabar ahora"**. The most explicit "do it" wording in the app, and it only opens a window |
| **C** | Popover | `PopoverRootView.swift:183`, copy at `MenuBar/MenuCopy.swift:41` | "Start recording…" — the ellipsis is honest, but this is the daily surface and it costs a window |
| **D** | Status menu | `StatusItemController.swift:140`, copy at `MenuCopy.swift:18` | Same as C |
| **E** | Calendar Record | `RecordingCoordinator.swift:48` → `MeetingAudioPresentation.swift:34-50` | The consent alert is **also a source picker**: 3 buttons — *Record Mac and microphone* / *Cancel* / *Microphone only*. Consent must stay; the source choice must not be in it. Note the asymmetry: the same meeting joined via `MeetingLauncher.swift:22-25` records with **no prompt at all** |
| **F** | Status menu → screen-record items, consent not yet granted | `StatusItemController.swift:259-265`, title at `Screen/ScreenRecordingViews.swift:136-137` | The menu item reads **"Record screen · \<quality\>" / "Grabar pantalla · \<calidad\>"**. If consent was never given, `startScreenClip` **opens the popover and records nothing**. The code comment at `:255-258` admits this is the lesser evil of two bad options; the real fix is to present the consent inline from the menu. **This is the closest confirmed match to the owner's report** |
| **G** | Popover screen-record control, consent not yet granted | `Screen/ScreenRecordingViews.swift:635-640` | The button reads "Record"; clicking it only sets `expanded = true` to reveal the consent text. Recording needs 2 more clicks |
| **H** | WhatsApp menu item | `StatusItemController.swift:141` | Shown unconditionally; on a Mac without WhatsApp it leads to an alert and then a failure |

**The screen-quality control itself — UNVERIFIED, and the owner's own report contradicts the code.**
`Screen/ScreenRecordingViews.swift:588-612` is a `Menu { … } label: { … } primaryAction: { … }` with
`.menuStyle(.button)`, and the comment at `:583-587` asserts that pressing it records at `.default`
quality. **The owner reports that clicking Record screen showed a quality chooser and recorded
nothing.** Whether `Menu(primaryAction:)` under `.menuStyle(.button)` actually renders as a split
button (press = act, arrow = menu) on the targeted macOS versions was **not confirmed** — it cannot
be from source alone. Two plausible explanations, both worth testing before copying this pattern:

- The split-button rendering does not hold at `.controlSize(.small)` with `.fixedSize()`, so the
  whole control opens the menu; or
- the user hit the **consent** state (trap G) or the **status-menu** state (trap F), both of which
  genuinely record nothing on a single click.

**Do not propose this control as the model for the audio Record button until it has been run.**
Traps F and G are confirmed from source and are enough on their own to produce the reported
"nothing was recorded".

## 4. Findings

**R1 — P3, consistency nit (not a bug).** `Agenda/EventRowView.swift:256` stops a meeting with
`recorder.stop()` directly, while the other five manual Stop sites go through
`ScreenRecordingCenter.stopMeetingRecording(reason:)` (`PopoverRootView.swift:181`, `:129`,
`RecordingArtifactViews.swift:63`, `WorkspaceRootView.swift:118`, `StatusItemController.swift:245`),
which `Screen/ScreenRecordingViews.swift:19` calls "the **ONLY** manual Stop path".
**No behavioural difference:** `stopMeetingRecording` is a one-line pass-through
(`ScreenRecordingViews.swift:466-468`), `recorder.stop()` is `stop(reason: .manual)`
(`RecordingService.swift:516-518`), and the clip-ordering gate lives inside `stop` itself at
`RecordingService.swift:540`. The only cost is a `.manual` reason where the row could pass a better
one. *Fix:* route it through the center for consistency with the documented contract.

**R2 — P1, UX.** Four start paths (traps A–D) are labelled as actions and only open a window. The
window's own defaults (`NewRecordingWindowController.swift:39`, `:58`) are already safe, so the
window adds a mandatory extra click and no decision. *Fix:* §2.

**R3 — P1, UX.** The meeting reminder notification has no Record action
(`NotificationCopy.swift:45-54`). The reminder fires at the single moment the user most wants to
record, and from it the cheapest path to capture is **3 clicks** — click the notification body →
`Action.openAgenda` route (`NotificationDelegate.swift:59-60`) → the meeting opens in Workspace →
Record (`EventRowView.swift:258`) → the consent alert's button. *Fix:* add `Action.record` to
`Category.meeting` and handle it in `NotificationDelegate.swift:53-71` beside `Action.join`.
**Owner/ADR decision:** a notification Record action starts capture without the consent notice
having been read first — the same question as R6.

**R4 — P2, feedback.** Six distinct silent non-starts. `RecordingService.start` returns without
setting `.failed` at `:208-210` (signed out), `:212` (not idle), `:225` and `:304` and `:336` and
`:354` (superseded attempt), and `:231` (account partition changed → `.idle`).
`MeetingAudioPresentation.presentFailureIfNeeded` (`:53-55`) only speaks when the state is
`.failed`, so every one of these looks to the user like a button that did nothing. Only the New
Recording window has a fallback message (`NewRecordingWindowController.swift:216-222`); the popover,
status menu, toolbar and calendar paths have none. *Fix:* make the start API return a typed outcome
and have each caller surface it; at minimum, set `.failed` with a reason on `:212` and `:231`.

**R5 — P2, UX.** `NewRecordingWindowController.show()` silently redirects to the Workspace window
when signed out, expired, **or already recording** (`:18-22`). The third case is the worst: the user
asked for a recording, a different window appears, and nothing explains why.

**R6 — P2, UX, owner/ADR decision.** Consent is mixed with configuration in
`MeetingAudioPresentation.calendarConsent` (`:34-50`): one alert carries both the "Tell everyone
before recording" notice and a three-way audio-source choice. The same meeting joined through
`MeetingLauncher.swift:22-25` records with **no prompt at all** (`RecordingCoordinator.swift:53-59`),
so the app already accepts capture without a per-start notice in at least one path. That is an
inconsistency to resolve, **not** proof the alert can be dropped — `Settings/RecordingSettingsView.swift`
was not read, and the auto-record preference may carry its own consent copy (UNVERIFIED). **Every
change that moves consent — this one, R3's notification action, R7's hotkey, and relocating the
`NewRecordingWindowController.swift:118` notice to the live banner — needs the ADR 0009 §9 owner,
and has to stay consistent with the detection prompts' copy at `CallDetectionCoordinator.swift:169-196`
and the shared-device alert at `SharedMeetingCoordinator.swift:485-487`.**

**R7 — P2, discoverability.** No global hotkey, no main-menu Record item (§1 row 11). For an
`LSUIElement` menu-bar app whose whole purpose is capture, the keyboard cannot start or stop it.

**R8 — P2, feedback.** After Stop there is **no explicit confirmation and no notification**. The
banner is gated on `recorder.isRecording` (`RecordingArtifactViews.swift:15`), the popover row flips
back to "Start recording…" (`PopoverRootView.swift:174-185`), and the status item returns to the
calendar glyph (`StatusItemController.swift:51-52`).
`Notifications/NotificationScheduler.swift` posts only recording *prompts* (`:74`) and *audio
faults* (`:105`) — `grep -n "postRecording"` finds no "saved" or "transcribed" notice.

**Correction to the obvious reading:** the recording is *not* invisible. Once the session is
finished, the meeting's own agenda row grows a play button, a transcript button and an open-file
button (`Agenda/EventRowView.swift:124-158`), gated by `MeetingArtifactAvailability.showsArtifacts`
= `session.isFinished || eventEnd <= now` (`EventRowView.swift:5-13`) — whose doc comment says this
rule exists precisely because the unchanged row "reads as the recording having been deleted". So for
a **calendar meeting**, the popover's Day list is already a find-it surface.

**UNVERIFIED:** (a) whether an **ad-hoc** recording's `LocalCaptureEvent` appears in
`AppState.agenda` and therefore gets the same row; (b) how quickly `AppState.recordingIndex`
(`Support/AppState.swift:52-55`) refreshes after stop — `notifyRecordingChanged()` is posted at
`Pipelines/RecordingCoordinator.swift:180` (after transcription and refiling), not at stop. If the
index only refreshes there, the row stays blank for the whole transcription window, which is exactly
the moment the user looks. **Test this before designing around it.**

*Fix regardless:* a dismissable "Recording saved · Open / Show in Finder" row in the popover for
~30 s after stop, driven off the `.completed` state (`RecordingService.swift:745`) before the 500 ms
reset to `.idle` at `:774-783`. Note the asymmetry: **start** opens the Workspace on the new
recording (`NewRecordingWindowController.swift:224`), but only on path #1.

**R9 — P3, correctness-adjacent.** After transcription, `RecordingLibrary.fileByContent` renames the
folder (`RecordingCoordinator.swift:178-179`). A user who clicked *Reveal*
(`RecordingArtifactViews.swift:161`) during or right after the recording is looking at a path that
has moved. *Fix:* re-resolve from the session on each Reveal, or do not offer Reveal until the
session is `.completed`.

**R10 — P3, UNVERIFIED.** `CallDetectionCoordinator` calls `alert.runModal()` at `:111` and `:124`
from a 2-second poll timer (`:23-27`) with no visible `NSApp.activate`. Imba-Context runs as an accessory
app (`main.swift`, `LSUIElement`), so the alert may appear **behind** the call window the user is
looking at. The matched prompt's second button does activate (`:115`), which suggests the author
knew activation was needed. Could not be confirmed without running the app.

**R11 — P3, noise.** Two places to name one recording: the window's name field
(`NewRecordingWindowController.swift:72-76`) and the floating panel (`AdHocNamePanelController.swift:109-126`).
If the one-click start lands, the field should go and the panel becomes the single naming surface.

## 5. "Where is my recording?" after stopping

| Step | file:line | Notes |
|---|---|---|
| Stop | `RecordingService.swift:520-547` | → `.stopping`, clips settle, recorder stops |
| Finalize | `RecordingService.swift:719-784` | `.completed` or `.failed`; **500 ms later** the session is released and state returns to `.idle` (`:774-783`) |
| Any explicit confirmation or notification? | `Notifications/NotificationScheduler.swift:74`, `:105` | **None.** Only prompts and audio faults are ever posted |
| The quiet confirmation that does exist | `Agenda/EventRowView.swift:124-158`, rule at `:5-13` | The meeting's agenda row gains play / transcript / open-file controls once `session.isFinished`. Visible in the popover's Day list **for a calendar meeting**; ad-hoc coverage and refresh timing are UNVERIFIED (R8) |
| The deliberate route | `Workspace/WorkspaceModels.swift:519-523` `openRecording(id:)` → route `.recordings` | Menu bar → Open Workspace (⌘W in the status menu, `StatusItemController.swift:162`) → Recordings → find the row |
| Finding it in the list | `WorkspaceRootView.swift:573-612` | Four filters before the list (`:619-645`). No "most recent" affordance and no "just recorded" marker |
| Finding it on disk | `RecordingArtifactViews.swift:161` (*Reveal*), `:125-128` for text-only | Folder may have been renamed since — R9 |
| Why it ended | `RecordingArtifactViews.swift:196-199` | A non-manual stop reason shows as "Stopped: …" only inside the recording's detail view |

**Path from Stop to playback today: 2 clicks** for a calendar meeting whose row is on screen (status
item, play), **4** by the deliberate route (status item, Open Workspace, Recordings, the row).
**Achievable: 1** — a post-stop row with *Open* / *Show in Finder* that covers ad-hoc recordings too.

## 6. Every NSAlert / sheet / modal in a recording flow

From `grep -rn "NSAlert()\|runModal\|\.alert(\|\.confirmationDialog(" Sources/HallE/Recording Sources/HallE/Pipelines Sources/HallE/Shared` plus the agenda row.

| Interruption | file:line | Necessary? |
|---|---|---|
| Calendar consent + source picker | `MeetingAudioPresentation.swift:34-50` | **Partly.** Consent stays; the source choice should not be a modal button row (R6) |
| Start failure | `MeetingAudioPresentation.swift:52-72` | **Yes** — and it should fire more often, not less (R4) |
| Detected call, matched | `CallDetectionCoordinator.swift:109-119` | **Yes** — consent for an automatically detected call. Already 1 click |
| Detected call, unmatched | `CallDetectionCoordinator.swift:122-135` | **Yes**, same |
| Local-event create failure | `CallDetectionCoordinator.swift:142-144` | Yes (error) |
| WhatsApp call consent | `RecordingCoordinator.swift:199-207` | **Yes** (consent), but reachable only after 2 menu clicks |
| Short-recording *Keep / Discard* at Stop | `AdHocNamePanelController.swift:70-79` | **Yes** — ADR 0009 §9 *Mistaken Record*. Save is the default, so dismissing keeps the recording |
| Discard-failure notice | `AdHocNamePanelController.swift:83-92` | Yes (a failure must never look like a deletion) |
| Ad-hoc name panel | `AdHocNamePanelController.swift:33-46` | **Yes, and it is the model to copy**: non-activating floating panel, capture already running, fully skippable |
| Re-transcribe confirmation (agenda row) | `Agenda/EventRowView.swift:68-78` | Yes (destructive) |
| Re-transcribe confirmation (recording detail) | `Recording/RecordingArtifactViews.swift:338` | Yes (destructive) |
| Re-upload to Speechmatics confirmation | `Recording/RecordingArtifactViews.swift:459` | Yes (sends audio off the Mac) |
| Transcript export/share error | `Recording/RecordingArtifactViews.swift:396` | Yes (error) |
| Shared/paired **"Record here on this Mac?"** consent | `Shared/SharedMeetingCoordinator.swift:481-492` | **Yes** (consent), and it is already 1 click from its row |
| Notes-folder save panel | `Recording/MeetingNotesView.swift:94`, error at `:96` | Yes, not on a recording path |
| Audio-import open panel | `Recording/AudioImportCenter.swift:120` | Yes, not a recording path |
| Screen-clip delete confirmation | `Screen/ScreenRecordingViews.swift:744` | Yes (destructive) |
| Notes-folder-unavailable alert | `FeatureHooks/AppFeatureHooks.swift:72-78` | Yes, but not on a recording path |
| Screen-recording consent row | `Screen/ScreenRecordingViews.swift:615-650` | Consent stays; its two-step reveal (trap G) does not |

**Nothing in the audio flow is a blocking modal between the user and the capture except the consent
alerts.** The cost is not modality — it is the extra *window* (traps A–D) and the missing default
(§2, "What the one-click start needs").

## 7. Recommended change list, smallest first

0. **First, run the app** and settle the two UNVERIFIED blockers: (a) does
   `Menu(primaryAction:)` + `.menuStyle(.button)` actually render as a split button at
   `Screen/ScreenRecordingViews.swift:588-612`, and (b) does the agenda row gain its play button
   immediately after stop, or only after transcription (R8). Both change the design below.
1. Add `AppPreferences.lastMeetingAudioSource` beside `Models/AppPreferences.swift:72-81`. Write it
   **only from the manual path** — in `NewRecordingWindowController.swift:153` where `source` is
   captured, after a successful start — **not** at `RecordingService.swift:217`, which is pre-success
   and would also store the `.application(…)` source that detected calls pass in
   (`RecordingCoordinator.swift:69-71`). Read it in `MeetingAudioPresentation.defaultSource` (`:9`),
   and surface it in `Settings/RecordingSettingsView.swift:20`.
2. Extract `NewRecordingWindowController.swift:151-227` into a callable `RecordingQuickStart.start()`.
3. Make each Record control start immediately with the remembered source, with the chooser demoted:
   - SwiftUI sites (`PopoverRootView.swift:183`, `WorkspaceRootView.swift:123`,
     `OnboardingView.swift:124`): a split button **only if step 0(a) confirms the rendering**;
     otherwise a plain Record button plus a separate small "⌄"/"Record with…" control.
   - `NSMenu` site (`StatusItemController.swift:140`): a menu item cannot be a split button. Use a
     plain **"Start recording"** (no ellipsis) item plus a separate **"Record with…"** item.
4. Drop the ellipsis from any label that now acts: `MenuCopy.swift:18`, `:41`. Keep it on
   "Record with…".
5. Set `.failed` with a reason on `RecordingService.swift:212` and `:231`; make
   `NewRecordingWindowController.swift:18-22` say why it redirected (R4, R5).
6. Add a `RECORD` notification action to `Category.meeting` (`NotificationCopy.swift:45-54`) and
   handle it in `NotificationDelegate.swift:53-71` (R3).
7. Add a post-stop "Recording saved · Open / Show in Finder" row to the popover, off `.completed`
   before the `:774-783` reset (R8).
8. Add a main-menu Record/Stop item with a key equivalent in `AppDelegate.swift:312-350`; consider a
   user-configurable global hotkey (R7).
9. Present the screen-recording consent inline from the status menu instead of opening the popover
   (`StatusItemController.swift:259-265`), and make the consent row's button accept-and-record in
   one press (`ScreenRecordingViews.swift:635-640`) (traps F, G).
10. Hide "Record WhatsApp call…" unless WhatsApp is installed (`StatusItemController.swift:141`).
11. `EventRowView.swift:256` → `ScreenRecordingCenter.stopMeetingRecording()`, for consistency with
    the documented single Stop path (R1 — no behaviour change).
12. Owner/ADR decisions, before any of the consent-moving steps above (3, 6, 8): split consent from
    source choice in `MeetingAudioPresentation.swift:34-50` (R6).

## 8. Tests that will need updating

Copy and structure are pinned. `Tests/HallETests/RecordingAndCallCopyTests.swift`,
`TranscriptionRecordingCopyTests.swift`, `NotificationsCallsAICopyTests.swift`,
`SpanishParityTests.swift`, `WorkspaceUXTests.swift`, `RecordingsFilterBarTests.swift` and the
`StatusItemController.makeMenu` assertions referenced at `StatusItemController.swift:111-118` all
touch this surface. The exact assertions were **not** read: UNVERIFIED.
