# Friction inventory — macOS Imba-Context, everything except starting a recording

Read-only investigation of the `design/grafito` worktree. Nothing was built, run or modified.
Paths are repo-relative and start at `Sources/HallE/`. Every claim carries `file:line` from the
working tree as read.

**Scope.** Starting/stopping a recording and the screen-clip control belong to another lane
(`docs/design/grafito/notes/mac-clean-record-workspace.md`) and are not audited here. Everything
else is: the workspace window (Today / Recordings / Projects, inspectors, detail views), Settings,
Onboarding, transcript sharing and export, audio import, assigning a meeting to a project, creating
a project, creating and editing calendar events, linking calendars, pairing devices, account sign-in.

**Method and its limit.** Click paths were read out of the source, not observed in a running app.
A count is the number of discrete pointer actions the code requires on the default state described;
alternate states can be shorter. Every count is **UNVERIFIED by execution**. Frequency is my
judgement from each surface's position in the app, not telemetry: **UNVERIFIED**.

**Earlier docs are stale.** `docs/design/grafito/audit/mac-map.md` and
`docs/design/grafito/audit/desktop-smells.md` predate the copy-cleanup passes; line numbers have
drifted and several findings are already fixed. They were used as leads only; every line below was
re-read with `grep -n` or `Read`.

**On the owner's complaint.** The screen-clip control reads, in code, as already fixed:
`Recording/Screen/ScreenRecordingViews.swift:583-587` carries the ADR 0011 D4 rule — *the default
quality is preselected every time* — and `:588-609` implements it as a `Menu { … } primaryAction:`
split button whose press records immediately. **UNVERIFIED against the running app**, and the owner
reports the prompt still happening; that discrepancy belongs to the recording lane. What this
document does is apply the *same rule* everywhere else.

## Rubric

| Tag | Meaning |
|---|---|
| **S1** | Data not captured, lost, or silently not produced. |
| **S2** | Task blocked or unreachable: no affordance, or a prerequisite set elsewhere. |
| **S3** | Extra clicks, a modal in the way, a mandatory choice with an obvious default. |

Frequency: **F1** daily · **F2** weekly · **F3** occasional or setup-only.

Five findings reverse something a code comment calls deliberate. They are marked
**[owner decision]** and are proposals, not defects.

---

# Per-intent click paths

Counts are pointer actions from a cold workspace window unless stated. "Modal" means a sheet,
alert or confirmation stands between the intent and the result.

| Intent | Path | Clicks | Modal | Verdict |
|---|---|---|---|---|
| Sign in (browser) | provider button (`Agenda/AccountEntryView.swift:127-134`) → browser → return | 1 + browser | no | good; code fallback is always visible (`:217-247`) |
| Sign in (email code) | "Use another email" (`:142`) → field → Send code (`:254`) → code → Sign in (`:183`) | 3 | no | acceptable; secondary by design (`:139-141`) |
| First run after sign-in | mandatory "Connect your calendars" → **Continue** (`:55`) | +1 screen | yes | **#9** |
| Link a Google calendar account | Settings (1) → Account (1) → Imba-Context account (1) → "Add Google account…" (`Settings/LinkedGoogleCalendarsView.swift:35`) → browser | 4 + browser | no | **#10, #11** |
| Choose which calendars show | Settings (1) → Account (1) → Calendars (1) → per-calendar toggle (`Settings/CalendarSettingsView.swift:30-34`) | 3 + n | no | pane hidden until an account exists (`Settings/SettingsView.swift:20-26`) |
| Create a calendar event | click a day in the month grid (1) → the row appears → click it (1) → account picker (2) → calendar picker (2) → title → Create (1) | **7+** | yes | **#2, #3, #4, #5** |
| Edit a calendar event | Google event: none in-app, only "Open in Google Calendar" in a row overflow menu (`Agenda/EventRowView.swift:165`, `:189-191`). Account meeting: row → sheet (`Agenda/AccountAgendaView.swift:90-95`) | 2–3 | yes | **#8** |
| Assign a meeting to a project | project button (`Workspace/WorkspaceDetailViews.swift:72-74`) → row → Assign (`Workspace/MeetingProjectChooser.swift:53-56`) | 3 | yes | **#6** |
| Create a project | "New project" (`Workspace/WorkspaceRootView.swift:506-508`) → type → Save (`Workspace/DirectoryEditors.swift:25`) | 2 | yes | **#15** |
| Edit a project | select (1) → Settings tab (1) → "Edit name and keywords…" (`Workspace/ProjectDetailView.swift:135`) → sheet → Save | 3 | yes | fine; right-click is a duplicate shortcut (`WorkspaceRootView.swift:547-549`) |
| Import audio | drop on the window (`Recording/AudioImportCenter.swift:232-237`) | **0** | — | best path in the app |
| …or by menu | toolbar "Import audio files…" (`:276-284`) → open panel → Import → cost sheet → Transcribe | 4 | yes | **#3** (the dismiss hole) |
| Copy / open / reveal / download / share a transcript | one inline button each (`Transcription/TranscriptShareActions.swift:191-241`) | **1** | no | model to copy |
| Export project context | "Export context" (`Workspace/ProjectDetailView.swift:33-36`) → toggles → Copy prompt / Open ChatGPT (`Workspace/WorkspaceDetailViews.swift:195-205`) | 2 | yes | acceptable: the sheet exists to show what leaves the Mac |
| Public share link | `Transcription/AccountShareLinkControls.swift:49` popover, off by `:84` confirm | 2 | yes | keep the confirm (public access) |
| Pair a device (owner) | Settings (1) → Account (1) → Devices (1) → "Create invitation" (`Shared/SharedMeetingsView.swift:131-134`) → QR appears → Copy link (1) | 5 | no | **#13** |
| Pair a device (joiner) | paste (`:138-140`) → "Connect device…" (`:141`) → confirm (`:250-260`) | 2 | yes | keep the confirm (consent) |
| Join a shared meeting | "Join" **opens a menu** (`:292-302`) → pick | 2 | no | **#12** |
| Reach any Settings pane | gear (1) → group (1) → segment (1) | 3 | no | **#11** |

---

# Findings, ranked

## S1 — something the user expected is silently not there

### 1. Summaries, decisions and action items are silently skipped, and the only trace is a log line — S1/F1

`Transcription/TranscriptPostProcessor.swift:85-90`:

```swift
guard config.useAI, config.allowsSensitiveTranscriptContent else {
    Log.ai.info("transcript enrichment skipped (AI transcript processing off)")
    return nil
}
```

The same shape at `Recording/RecordingLibrary.swift:173-177` for the generated meeting title.
Both gates are off on a fresh install: `AI/LLMProviderConfig.swift:65` (`kind = .disabled`), `:71`
(`useAI = false`), `:72` (`allowCloudTranscriptProcessing = false`). They are set in two different
toggles on one pane, the second `.disabled(!config.useAI)`
(`AI/AISettingsView.swift:113`, `:114-117`), behind a provider picker and an API key (`:26-27`, `:50-73`).

So: the meeting is recorded, the transcript appears, and the summary and action items the user
expected simply are not written. Nothing on screen says why. This is the owner's complaint exactly,
one layer deeper than the record button.

**Change.** Say it where the absence shows. On the recording detail
(`Workspace/WorkspaceDetailViews.swift:306-308`, beside `TranscriptReaderView`) and on the meeting
inspector (`WorkspaceDetailViews.swift:118-145`), when the gates are off, render one line —
"Summaries are off" — with a button to `SettingsWindowController.shared.show(section: .ai)`. A
`Log.ai.info` is not a user-facing explanation.

**Not** a finding, checked and dismissed: "Refresh brief" is **not** a dead button.
`Workspace/ProjectIntelligenceService.swift:44-45` falls back to `fallbackSnapshot` when the
provider is disabled, and `Workspace/ProjectIntelligenceViews.swift:198-205` surfaces any throw at
`:50-53`. The project assistant is correctly hidden when AI is off
(`ProjectIntelligenceViews.swift:216`, `:219`).

### 2. Meeting reminders are on by default, but macOS is only asked inside one Settings pane — S1/F1

`Models/AppPreferences.swift:160-163`: `notificationsEnabled` defaults to **true**.
`Settings/NotificationsSettingsView.swift:5-13` states the consequence in its own doc comment:

> This pane is where Imba-Context asks macOS for notification permission, and the only place that does.
> … Until then reminders are planned but nothing is scheduled, and the pane says so.

A user who never opens Settings → Reminders has a toggle that reads "on", a scheduler that plans
reminders, and macOS delivering nothing. The pane itself is well built — it shows the authorization
state (`:55-57`) and offers "Allow Notifications" at exactly the right moment (`:61-65`) — but the
user has to already be standing there.

**Change.** Surface the `.notDetermined` state outside the pane. The vehicle already exists:
`Workspace/WorkspaceModels.swift:714-736` builds `attentionItems`, and `AttentionSection`
(`Workspace/WorkspaceRootView.swift:358-394`) renders them at the top of Today with a one-click
recovery (`:396-399`). Add a case: *"Reminders are on but macOS has not been asked"* → opens the
pane. Alternatively, ask once at the end of onboarding.

### 3. Dismissing the audio-import cost sheet gives no summary and no way back — S1/F2

`Recording/AudioImportCenter.swift:254-255` binds the sheet's dismissal to `center.presentation = nil`,
which calls **neither** `confirmCloudTranscription()` (`:189-194`) nor `declineCloudTranscription()`
(`:198-202`). Pressing Esc therefore skips the summary entirely: the user sees the import vanish
with no report at all, and the files sit held.

The sheet itself is correct and must stay — it is a cost and upload consent
(`:298-304`, `:316-318`), and Transcribe already carries `.keyboardShortcut(.defaultAction)` (`:329`).
The hole is what happens around it. And when the user does choose "Not now",
`AudioImportSummaryView` (`:337-398`) tells them to use Transcribe on each recording (`:375-382`)
but offers only "Show recording" and "Done" (`:384-394`) — no button that does the thing.

**Change.** Two small edits, no new modal:
- `:254-255`: on dismissal call `declineCloudTranscription()` instead of clearing, so the summary
  always appears and the state is the one the user chose.
- `:384-394`: when `held` is true, add a **"Transcribe N files"** button calling
  `confirmCloudTranscription()`. One click recovers from the decision.

### 4. Changing the organizer silently deletes the typed title, guests and description — S1/F3 **[owner decision]**

`Google/GoogleEventEditor.swift:226-231`:

```swift
// New identity: clear everything tied to the previous account, including guests and description.
token = UUID()
email = account
canWrite = nil; calendars = []; calendarID = ""
title = ""; guests = ""; notes = ""
```

Fill in the event, realise it belongs on the other account, switch — and everything is gone, with no
warning and no undo. Only `calendarID`, `canWrite`, `calendars` and `phase` are genuinely
account-scoped. The comment says the wipe is intentional, so this is a decision to revisit rather
than a bug: the cost of a cross-identity draft leak versus the cost of destroying typed input.

**Change.** Keep `title`, `guests` and `notes` across the switch. If the leak concern stands, show a
one-line dismissible notice instead of clearing.

### 5. "Finish setup" can be dismissed forever by an unlabelled ✕ — S1/F2 **[owner decision]**

`Workspace/WorkspaceRootView.swift:288-294` writes `AppPreferences.finishSetupDismissed = true`
(`Models/AppPreferences.swift:155-158`), and `refresh()` at `:303-314` then stops checking readiness
at all — the comment at `:305-306` says so: *"Once waved off the row is gone for good."*

It is not the app's only warning — `AttentionSection` reports a **failed** transcription
(`Workspace/WorkspaceModels.swift:722-728`) and a sync error (`:729-734`). But it is the only one for
a Mac that was **never set up to transcribe at all**, where nothing has failed because nothing was
attempted. Clicking a small unlabelled `xmark` (`:292`, description only in an accessibility label
at `:294`) ends that warning permanently.

**Change.** Make it a snooze: store a date, re-show after about a week or when readiness changes.
Label it "Remind me later" rather than an `xmark`.

## S2 — the task is blocked or has no affordance

### 6. Settings is behind the sign-in gate, including panes that need no account — S2/F2 **[owner decision]**

`Settings/SettingsView.swift:48-50`: `body` is `AccountEntryView { signedInSettings }`. A signed-out
user cannot open Recording, Transcription, Notes or Privacy. Onboarding apologises for it in shipped
copy — `Onboarding/OnboardingView.swift:194-196`: *"Imba-Context needs your account to sync with your
phone. You'll sign in when Imba-Context opens."* — and then its last control (`:197-199`) sends the user to
`section: .account`, which is gated.

**Change.** Move the gate down a level: inside the `pane` switch (`Settings/SettingsView.swift:108-125`)
wrap only `.account`, `.calendars` and `.devices` in `AccountEntryView`; let the other eight open
signed out. This removes a whole blocked state from first run.

### 7. There is no way to create an event until you first click a day in the month grid — S2/F2

`Workspace/WorkspaceRootView.swift:483-485` passes `onCreateGoogleEvent` only as `actionDay.map { … }`.
`actionDay` is `nil` on open (`:413`) and is set **only** by the month grid's press callback
(`:431-435` → `Agenda/MonthGridView.swift:64-68`). The "New Google event" row
(`Agenda/AgendaView.swift:25`, `:40`; defined `:100-109`) therefore does not exist on a freshly
opened Today. The popover is the same: `MenuBar/PopoverRootView.swift:296` sets `eventActionDay`,
`:308-309` gates the row on it. `WorkspaceWindowController.createGoogleEvent(on:)`
(`Workspace/WorkspaceWindowController.swift:15-19`) is the only other entry, and its one caller is
`PopoverRootView.swift:310` — inside the same gate. **There is no ungated way to create an event.**

**Change.**
- `WorkspaceRootView.swift:483-485`: pass the closure unconditionally, defaulting to
  `model.agendaDay ?? .now`. The row then always heads the agenda column.
- `Agenda/MonthGridView.swift:64-68`: add a double-click gesture on a day cell that opens the editor
  for that day — the standard calendar gesture.
- Add a `+` to the Today toolbar group (`WorkspaceRootView.swift:113-141`).

### 8. Google calendar events cannot be edited in the app — S2/F2

Account meetings **can** be edited: `Agenda/AccountAgendaView.swift:90-95` presents
`AccountMeetingEditor` and enqueues the change. Google calendar events cannot.
`Google/GoogleEventEditor.swift:3-8` and its three phases (`editing` / `pending` / `done`) only ever
create; `GoogleEventService.submit` is the single write. The only way to change a Google meeting is
"Open in Google Calendar", buried in a row's overflow menu (`Agenda/EventRowView.swift:165`, `:189-191`).

Whether in-app editing of Google events is intended scope is **UNVERIFIED**; I found no update path
and `Google/AccountCalendarBooking.swift` was not read.

**Change (small).** Promote the external link to a visible action on the meeting inspector header
(`Workspace/WorkspaceDetailViews.swift:63-69`), labelled "Edit in Google Calendar". In-app editing
is a new service method, not a UI change.

## S3 — clicks, modals and mandatory choices

### 9. Signing in drops the user into a mandatory "Connect your calendars" screen — S3/F3

`Agenda/AccountEntryView.swift:45-62`. After sign-in the workspace is replaced by an interstitial the
user must dismiss with **Continue** (`:55`). Its own copy (`:52-53`) says the accounts can be added
later. For someone whose first intent is "record this meeting", this is a screen in the way.

**Change.** Delete the interstitial; show calendar linking as a dismissible row in Today using the
`FinishSetupRow` pattern already in the tree (`Workspace/WorkspaceRootView.swift:269-298`). Keep
`AccountSetupPreference` (`AccountEntryView.swift:65-67`) so it stops appearing once used.

### 10. The event editor refuses to submit until a calendar is picked, and a primary calendar exists — S3/F2

`Google/GoogleEventEditor.swift:131-136`: the calendar `Picker` starts on `Text("Choose a calendar").tag("")`.
`:189`: `.disabled(busy || canWrite != true || calendarID.isEmpty)`. `Google/GoogleEventRequest.swift:60`
throws `GoogleCreationError.permission` on an empty `calendarID` — an error about *permission* for a
field nobody touched. Meanwhile `Google/GoogleAPIModels.swift:41` already decodes
`CalendarListEntry.primary: Bool?`. The obvious default is sitting unused.

**Change.** In `load()` (`GoogleEventEditor.swift:250-257`), after `calendars = list`, set
`calendarID = list.first(where: { $0.primary == true })?.id ?? list.first?.id ?? ""`, and drop the
`""` placeholder row.

### 11. The organizer picker disables the whole form until it is touched — S3/F2

`GoogleEventEditor.swift:49-53` starts on `Text("Choose an account").tag("")`; `:66`
`fields.disabled(email.isEmpty)`. With exactly one linked Google account the user faces an inert form
and must find the picker first.

**Change.** In the `.task` at `:107-110`, call `select(accounts[0])` when `accounts.count == 1`;
with several, preselect `AppPreferences.primaryAccountEmail` (`Models/AppPreferences.swift:131-134`)
when it is among them.

### 12. "Join" on a shared meeting is a button that opens a chooser — S3/F2

`Shared/SharedMeetingsView.swift:292-302`: `Menu(PublicUICopy.text("Join", "Unirse"))` containing
"Join without recording" and "Join and record here". The label promises the action; the click
produces a menu. Same shape as the complaint that started this audit.

**Change.** The requirement: *a plain click on Join must join.* Add `primaryAction:` that opens the
URL, keeping the record variant inside the menu. (`Recording/Screen/ScreenRecordingViews.swift:588-609`
is the structural model in this codebase.)

### 13. Pairing shows no QR until you ask for an invitation — S3/F3

`Shared/SharedMeetingsView.swift:130-136`: when unpaired, the pane offers only **Create invitation**;
the QR and copy link appear afterwards (`:111-129`). Generating the invitation is the owner's only
reason to be on that pane.

**Change, conservatively.** `SharedMeetingCoordinator.createInvitation` was **not read**, and the
old label was "Create workspace & invitation" (`docs/design/grafito/audit/desktop-smells.md:196`),
which suggests a server-side registration. Auto-firing it on pane open would turn merely *looking* at
Settings → Devices into a network write. So: **keep the click**, but make it the pane's obvious
primary (prominent, first, alone above the fold) rather than one button among three. Revisit
auto-generation only after reading `createInvitation`.

### 14. `rememberFuture` is re-asked for every occurrence of a recurring meeting — S3/F2

`Workspace/MeetingProjectChooser.swift:10` `@State private var rememberFuture = false`, surfaced at
`:40-45` only when `recurring` resolves true. The next occurrence of the same weekly meeting asks
again, and the default answer is the one that creates more work.

Mitigated, not solved, by `MeetingProjectSuggestionRow` (`Workspace/MeetingProjectChooser.swift:90`
onward), which offers a one-click "Confirm project" once enough earlier occurrences were assigned by
hand (`.confirmedOccurrences` evidence). That is a *recovery* from the repetition, not its absence.

**Change.** When the `.task` at `:61-64` resolves `recurring == true`, start `rememberFuture = true`.
The caption at `:46-48` already explains the consequence and individual meetings still override
(`:43-44`). Precedent for remembering a choice: `Workspace/ProjectDetailView.swift:10`, `:47`.

### 15. Assigning a meeting to a project is a modal sheet with a list and a Save button — S3/F1

`Workspace/WorkspaceDetailViews.swift:72-74` → sheet at `:160-162` →
`Workspace/MeetingProjectChooser.swift:27-65`: a search field (`:31-32`), a "New project" toggle
(`:33`), a 200pt list (`:35-38`), two captions and Cancel/Assign (`:50-57`). **3 clicks and a modal
over the meeting being read.**

**Change.** Replace the button at `WorkspaceDetailViews.swift:72-74` with an inline `Menu` listing
the projects plus "Unclassified" and "New project…". Open, choose, written immediately through
`ProjectAssignmentStore.shared.assign` — **2 clicks, no sheet.** Keep the sheet only behind
"New project…". Turn the series question into a follow-up chip shown *after* the assignment
("Also the rest of this series?"), which is the undo-shaped version of the same question.

### 16. Creating a project is a sheet dominated by an optional 180pt keyword editor — S3/F2

`Workspace/DirectoryEditors.swift:18-27`: a name `TextField` (`:21`), a `.headline`
"Keywords, one per line" (`:22`), a `TextEditor` with `minHeight: 180` in a monospaced font (`:23`),
then Cancel/Save (`:25`). Keywords are optional but occupy four-fifths of the window, so the form
reads as if they are required.

**Change.** Add an inline "New project" row at the top of the Projects list
(`Workspace/WorkspaceRootView.swift:518-550`): type a name, press Return — **1 click**. Keep the
sheet for editing, and put keywords behind a disclosure there, or leave them to the project's own
Settings tab, which already lists them (`Workspace/ProjectDetailView.swift:137-157`).

### 17. Three project-creation surfaces — S3/F3

Three separate UIs create a project, all ending at `AliasStore.shared.createProject(named:)`:
`Shared/SharedMeetingsView.swift:383-403` (a sheet), `:449-458` (an inline field inside another
sheet), and `Workspace/MeetingProjectChooser.swift:73-79` (the "New project" toggle path).
`Workspace/DirectoryEditors.swift:40` is a fourth surface but writes through `updateThrowing`, a
different call. Three error presentations, three layouts, one operation.

**Change.** Delete the sheet at `SharedMeetingsView.swift:383-403` and route its menu entry
(`:310-313`) to the inline field at `:449-458`. One fewer modal, one fewer code path.

### 18. Empty states cannot carry an action — S3/F2

`Workspace/HalleUI.swift:45-57`: `HalleEmptyState` takes `symbol`, `title`, `detail` and wraps
`ContentUnavailableView` — which **does** support an actions closure. None of the twelve call sites
can use one. The costly ones are where the user arrived to do exactly that thing:
`Workspace/WorkspaceRootView.swift:511-516` (no projects),
`Workspace/ProjectIntelligenceViews.swift:382-386` (no linked sources),
`Agenda/AgendaView.swift:29-31` (no calendar accounts),
`Workspace/WorkspaceRootView.swift:19-21` (no current meeting).

**Change.** Add an optional trailing `@ViewBuilder actions:` to `HalleEmptyState`, forwarded to
`ContentUnavailableView`, and fill it at those four sites: "New project", "Add source",
"Connect a calendar", "New event". Small, central, and it turns four dead ends into shortest paths.

### 19. The Today empty state's sentence and its button disagree — S3/F2

`Workspace/WorkspaceRootView.swift:461-476`. On a brand-new install the copy says to connect a
calendar (`:464`) and the only button is **View recordings** (`:466`).

**Change.** Make the primary button **Connect a calendar** →
`SettingsWindowController.shared.show(section: .account)`, keeping "View recordings" secondary.
(Independent of finding 6: this branch only renders once signed in.)

### 20. Settings needs two navigation choices to reach any pane — S3/F2 **[owner decision]**

`Settings/SettingsView.swift:83-85` is a four-row sidebar of groups; `:93-101` adds a segmented
picker for the panes inside the group. Eleven panes
(`Settings/SettingsNavigation.swift:39-55`) behind two levels: gear → *Transcription & AI* →
segment *Transcription* = **3 clicks**. The four-group structure is deliberate
(`Settings/SettingsNavigation.swift:3-6`).

**Change.** Flatten to one sidebar `List` of eleven panes with the four groups as section headers —
the shape every other macOS Settings window uses — so any pane is **1 click**. The model is already
ready: the search field (`SettingsView.swift:73`) and `SettingsNavigation.search` return panes, not
groups. This also removes the `normalizeRoute` reconciliation at `:127-137`.

### 21. The time-zone picker is a flat list of every IANA identifier — S3/F3

`Google/GoogleEventEditor.swift:9` builds `zones` from `TimeZone.knownTimeZoneIdentifiers` (several
hundred), rendered at `:153-156` as a plain `Picker` of raw identifiers. The default is right
(`:23`), so this is bulk, not breakage.

**Change.** Collapse it: show `Text("Time zone: \(zoneID)")` with a "Change" link that reveals the
picker, seeded with the current zone and the chosen calendar's `timeZone`
(`Google/GoogleAPIModels.swift:45`). Optional controls should look optional.

### 22. The primary button promises to invite guests when there are none — S3/F3

`Google/GoogleEventEditor.swift:187`: `Button("Create event and invite guests")` regardless of
whether `guests` (`:24`, `:161-165`) holds anything.

**Change.** "Create event", becoming "Create event and invite" only when guests is non-empty.

### 23. A confirmation for an action whose own message says it is reversible — S3/F3

`Settings/PrivacySettingsView.swift:89` — *"Delete the calendar events saved on this Mac? Your
accounts and settings are kept, and the next sync brings the events back."* The dialog argues against
its own existence.

**Change.** Do it on the first click and report the result inline.

**Confirmations that must stay** (consent, money or irreversibility — several are explicitly
protected in `docs/design/grafito/notes/mac-clean-*.md`): cloud-audio consent
(`Settings/TranscriptionSettingsView.swift:358`), the Speechmatics re-upload charge
(`Recording/RecordingArtifactViews.swift:459`), the import cost sheet
(`Recording/AudioImportCenter.swift:291-334`), device unlink (`Shared/SharedMeetingsView.swift:261`,
`:267`), joiner consent (`:250-260`), account disconnect
(`Settings/LinkedGoogleCalendarsView.swift:43`), the discard of a possibly-created Google event
(`Google/GoogleEventEditor.swift:71-84`), recording and transcript deletion
(`Workspace/WorkspaceDetailViews.swift:353-384`), token revocation
(`Settings/AccountAgentTokensSection.swift:67`).

### 24. Undo exists for one deletion path and not its twin — S3/F3

`Workspace/WorkspaceDetailViews.swift:381-382` promises *"You can undo it for ten seconds"* for the
**delete-from-all-devices** branch; the implementation is a *staged* account delete with
`undoRecordingDelete` (`Agenda/AccountTranscriptRemoval.swift:85`) and an "Undo deletion" button
(`:155-156`). The **local-only** branch (`WorkspaceDetailViews.swift:366-369` →
`deleteRecording()` at `:444-453`) removes files immediately through `RecordingDeletionService` and
keeps its modal.

**Change (needs work, not just UI).** Giving the local delete the same undo means deferring the file
removal — moving to a pending-delete folder and committing after the window, the same shape the
staged account delete uses. Only then can the confirmation go. Whether `RecordingDeletionService`
can be made deferrable is **UNVERIFIED**; it was not read.

### 25. The month grid shows one dot however many meetings a day holds — S3/F1

`Agenda/MonthGridView.swift:73-76`: `Circle().fill(n > 0 ? Color.accentColor : .clear)`. `count(_:)`
at `:31-38` already computes the real number; the only consumer is a tooltip (`:90`). A day with one
meeting and a day with seven look identical on the surface the user scans first.

**Change.** Render up to three dots, or the count, from the `n` already in hand. The cheapest single
gain in calendar legibility in the app.

---

# Calendar-UI standards gap

| Convention | Current state | Change |
|---|---|---|
| Month cells preview their events | one dot (`Agenda/MonthGridView.swift:73-76`) | finding 25 |
| Double-click a day creates an event | no gesture; the cell only selects (`:64-68`) | finding 7 |
| "Today" in the month header | the **day** bar has one (`Workspace/WorkspaceRootView.swift:335-337`) and the popover has one (`MenuBar/PopoverRootView.swift:231`); the **month** header has only ‹ › and the label (`WorkspaceRootView.swift:422-430`) | add Today beside the chevrons |
| Arrow-key navigation of the grid | each cell is a plain `Button` (`MonthGridView.swift:64`); no focus or key handling | `.focusable()` + arrow keys moving `selectedDay` |
| Week view with a time grid | the popover's Week is a vertical list of days (`PopoverRootView.swift:261-274`); the workspace has no week view (`WorkspaceRootView.swift:431`) | **owner decision** — a real time-grid week is new work |
| All-day distinguished in the month cell | `count(_:)` merges all-day and timed (`MonthGridView.swift:31-38`) | carry the all-day count separately |

Already correct, worth protecting: `firstWeekday` is respected (`MonthGridView.swift:19-28`); the
grid is a fixed 6×7 so its height never jumps (`:22`, `:51`); today is a stroke and selection a fill,
so they are distinguishable (`:79-86`); times use `.monospacedDigit()`
(`Agenda/EventRowView.swift:90-91`).

---

# Already short — do not regress these

- **Transcript sharing**: five inline one-click actions, no sheet in the way
  (`Transcription/TranscriptShareActions.swift:191-241`); the system share sheet at `:272-286` is the
  right modal in the right place.
- **Audio import by drop**: zero clicks (`Recording/AudioImportCenter.swift:232-237`).
- **The agenda row** exposes play / transcript / open-file inline and keeps the rarer actions in the
  overflow (`Agenda/EventRowView.swift:124-160` vs `:165-200`).
- **The recordings filter bar** wraps rather than truncating, and each control states its chosen
  value (`Workspace/WorkspaceRootView.swift:621-699`).
- **The Reminders pane** reports the real macOS authorization state and offers the right button for
  each (`Settings/NotificationsSettingsView.swift:55-71`). Its problem is reach (finding 2), not design.
- **Project detail remembers its tab** (`Workspace/ProjectDetailView.swift:10`, `:47`).
- **Sign-in keeps the typed-code fallback on screen** during a browser attempt, before it is apparent
  the callback will never arrive (`Agenda/AccountEntryView.swift:213-247`).

---

# Lower-ranked, still real

- `Workspace/WorkspaceRootView.swift:604-606` and `:852-853` — creating a person is a sheet opened
  from `PeopleDirectorySheet`, itself a sheet. Sheet-in-sheet.
- `Workspace/ProjectIntelligenceViews.swift:359-370` — "Add source" is a four-entry `Menu` with no
  `primaryAction`. Defensible (the four really differ); if one dominates it should be primary.
- `Onboarding/OnboardingView.swift:69-70` — "Explore first", the only way past setup, is
  `.buttonStyle(.plain).foregroundStyle(.secondary)`: the least visible control on the window.
- `Workspace/WorkspaceDetailViews.swift:309-327` — three filesystem buttons in one row
  ("Open transcript", "Show transcript in Finder", "Show recording folder"). Collapse the Finder two.
- `Settings/CalendarSettingsView.swift:30-34` — per-calendar toggles with no select-all/none.
- `Google/GoogleEventEditor.swift:138-142` — after picking a calendar, a caption warns the event will
  only appear in Imba-Context if that calendar is enabled in Settings. A caption cannot fix a silent
  absence: offer **"Show this calendar in Imba-Context"** inline, writing the same row
  `Settings/CalendarSettingsView.swift:45-50` writes.
- `Settings/RecordingSettingsView.swift:96-99` — "Audio is deleted once its transcript is saved and
  synced" is a caption with no control beside it. Automatic deletion of the user's audio should be a
  visible setting, not a sentence.
- `Settings/RecordingSettingsView.swift:91-93` — "Reset silence defaults" writes four values with no
  confirmation and no undo. Correct per this document's own rule; noted so it is not "fixed".

---

# Not verified

- All click counts and all frequency rankings: read from source, never executed.
- Whether in-app editing of Google calendar events is intended scope (finding 8).
  `Google/AccountCalendarBooking.swift` was not read.
- What `SharedMeetingCoordinator.createInvitation` does — network write or local only (finding 13).
- Whether `RecordingDeletionService.delete` can be made deferrable (finding 24).
- Whether a newly discovered Google calendar arrives with `isSelected` true or false. This decides
  whether "event created on a disabled calendar" is common or rare.
- The default of `ImbaDurablePipelineFlag` (`Settings/TranscriptionSettingsView.swift:123-131`). When
  on, a note waits for review before being written; a user who never reviews may have no note. Flag
  default not read.
- Whether `AccountMeetingEditor` covers the same fields as `GoogleEventEditor` (finding 8).

### Files not opened

`Settings/NotesSettingsView.swift`, `Obsidian/VaultAccess.swift`, `Obsidian/MeetingNoteService.swift`,
`Settings/PrivateAccountSettingsView.swift`, `Settings/AccountsSettingsView.swift`,
`Settings/BrowserCallsSettingsView.swift`, `Settings/MacCalendarSettingsSection.swift`,
`Settings/AccountAgentTokensSection.swift`, `Workspace/AccountTranscriptsView.swift`,
`Workspace/ProjectSyncStatusView.swift`, `Workspace/ContextReviewSheet.swift`,
`Workspace/ProjectSourceImporters.swift`, `Workspace/ProjectSourceImportCoordinator.swift`,
`Agenda/AccountTranscriptImport.swift`, `Agenda/AccountMeetingPhotoStrip.swift`,
`Recording/NewRecordingWindowController.swift`, `Recording/AdHocNamePanelController.swift`,
`Recording/MeetingNotesView.swift`, `Recording/RecordingArtifactViews.swift` (sampled only),
`Google/AccountCalendarBooking.swift`, `Google/GoogleAccountManager.swift`,
`Shared/SharedMeetingCoordinator.swift`, `Transcription/AccountShareLinkControls.swift` (sampled),
`Settings/GeneralSettingsView` body below `Settings/SettingsView.swift:145`. `Settings/PrivacySettingsView.swift`
and `Settings/TranscriptionSettingsView.swift` were read in part only. Any
"prerequisite set elsewhere, feature silently does nothing" in these is unknown — the Notes/vault
path is the likeliest remaining candidate.

# Copy note

Every user-facing string is bilingual — `PublicUICopy.text(en, es)`, `copy(en, es)` or `t(en, es)`.
Each copy change above needs its Spanish twin in the same call. Copy-pinning tests will need
updating: `Tests/HallETests/WorkspaceAccountsCopyTests.swift`, `RecordingAndCallCopyTests.swift`,
`SharedMeetingsCopyTests.swift`, `TranscriptionRecordingCopyTests.swift`, `SpanishParityTests.swift`
(per `docs/design/grafito/audit/mac-map.md:213-218`).
