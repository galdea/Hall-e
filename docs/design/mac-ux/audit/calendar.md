# Calendar and agenda audit — macOS (popover + workspace)

Read-only investigation on branch `design/grafito`. Nothing was built, run, staged or modified.
Paths are repo-relative. Line numbers are the tree as I found it; the copy cleanups recorded in
`docs/design/grafito/notes/mac-clean-popover.md` and `.../mac-clean-record-workspace.md` are already
applied here, so this audit does not re-propose them. Claims I could not confirm from a file are
marked **UNVERIFIED**.

**Method and limits.** Everything below is read from source. Nothing was observed in a running app:
no rendered height, truncation, modal placement, VoiceOver behaviour or keyboard routing was
verified. `docs/design/grafito/audit/repo-rules.md:5-9` notes that Imba-Context has no repository rule
about UI copy tone (the Chilean-tuteo rule belongs to a different repo) but that copy **is** pinned
in both languages by `Tests/HallETests/SpanishParityTests.swift` and the `*CopyTests.swift` suites.

Read in full: `Sources/HallE/Agenda/AgendaView.swift`, `Sources/HallE/Agenda/EventRowView.swift`,
`Sources/HallE/Agenda/MonthGridView.swift`, `Sources/HallE/Agenda/TimelineBuilder.swift`,
`Sources/HallE/MenuBar/PopoverRootView.swift`, `Sources/HallE/Models/UnifiedEvent.swift`,
`Sources/HallE/Models/CalendarSource.swift`, `Sources/HallE/Recording/MeetingAudioPresentation.swift`,
`Sources/HallE/Support/Localization.swift`.
Read in part: `Sources/HallE/Workspace/WorkspaceRootView.swift` (1–270, 300–500),
`Sources/HallE/Workspace/WorkspaceModels.swift` (470–690, 770–780),
`Sources/HallE/Workspace/WorkspaceDetailViews.swift` (52–160),
`Sources/HallE/Agenda/AccountAgendaView.swift` (1–330),
`Sources/HallE/Agenda/AccountAgenda.swift` (165–241, 306–310),
`Sources/HallE/Support/AppState.swift` (1–90),
`Sources/HallE/MenuBar/StatusItemController.swift` (14–215),
`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift` (34–300),
`Sources/HallE/Pipelines/RecordingCoordinator.swift` (40–80),
`Sources/HallE/Sync/SyncCoordinator.swift` (14–40, 325–335),
`Sources/HallE/Models/AppPreferences.swift` (55–65).
Not opened: the rest of `AccountAgendaView.swift` (330–572), `Tests/**` beyond the four suites named
in §A.8, and `Sources/HallE/Notifications/**`.

---

## Part A — what the calendar surfaces draw today

### A.1 The popover shell (460×620)

`NSPopover`, `contentSize` 460×620, `behavior = .transient`, `animates = false`
(`Sources/HallE/MenuBar/StatusItemController.swift:29`, `:32-34`).

`Sources/HallE/MenuBar/PopoverRootView.swift:136-149` stacks, with **four** `Divider()`s (`:138`,
`:140`, `:142`, `:147`):

1. `header` (`:197-207`) — `PopoverClockLabel` (`:48-62`: weekday + day + month in `.headline`, plus a
   live `Text(clock.now, style: .time)` in `.caption` secondary and a `ProgressView` while syncing),
   `SyncHealthButton()`, and a gear that opens Settings.
2. `quickActions` (`:170-193`) — `PopoverNextMeetingRow` (`:64-92`), a recording row (`:173-186`: red
   `record.circle.fill` label + a Stop button while recording, else a "Start recording" button that
   opens the New Recording window, `WorkspaceModels.swift:778-780`), and `ScreenRecordingControl()`
   (`:191`), whose six states are defined at
   `Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:202-254`.
3. `modeBar` (`:211-237`) — a segmented `Picker` for Day/Week/Month (`:213-216`); **below it**, only
   when the mode is not Day, a `‹ period title ›` row (`:219-229`); and **below that a third row**
   holding only a `.link`-styled, `.caption` "Today" button (`:230-233`).
4. The `syncError` banner when `appState.lastSyncError` is set (`:143`, `:389-398`), then
   `RecordingPromptBanner()` (`:144`).
5. `content` (`:241-258`).
6. `footer` (`:348-358`) — three `.borderless` `.caption` buttons: "Account calendar", "Workspace",
   "Quit".

**Day mode** (`:244-253`): the day's account meetings in a box capped at 110 pt when the Google
agenda is non-empty, then `AgendaView(events: appState.agenda, …)` **with no `day:` argument**
(`:251`), so the Day tab always renders today (`AgendaView.swift:14`). A day chosen in Month is lost
on switching to Day.

**Week mode** (`:261-289`): `weekInterval` is a **rolling 7-day window from the anchor's day**
(`:115-118`), not the locale week, although the tab is labelled "Week"/"Semana"
(`Sources/HallE/Resources/en.lproj/Localizable.strings:31`). Per day: a `.caption` semibold header
tinted `Color.accentColor` when it is today (`:269-272`), the account rows, then
`ForEach(timeline.allDay + timeline.hourGroups.flatMap(\.events))` (`:280`) — all-day first, then
timed in start order, no lane, no hour rules. An empty day draws `Text("—")` (`:278`).
`TimelineBuilder.periodInterval(scope: .week, …)` (`TimelineBuilder.swift:89-95`) exists and is not
used here; `visibleInterval` (`:119-121`) reaches it only for `.month`.

**Month mode** (`:291-324`): `MonthGridView`, a `Divider`, a `.subheadline` header with the selected
day's full date (`:300-302`), then that day's account meetings and events, again flattened as
`allDay + hourGroups.flatMap(\.events)` (`:318`). The "New Google event" row appears **only after the
user has clicked a day in the grid during this session** (`:308` compares `eventActionDay ==
selectedDay`, set at `:296`).

Navigation: `shift(_:)` (`:369-373`) moves the anchor 7 days or 1 month
(`PopoverPeriodSelection.shiftMonth` at `:30-37` also moves the selection to the 1st);
`goToToday()` (`:375-378`); entering Month always jumps back to today (`:153-157`); every popover
open resets (`:160-162`). `syncVisiblePeriod()` (`:380-387`) syncs a period once per app run and
memoises the key in `syncedPeriods` (`:106`), which is never cleared. `periodLabel` (`:362-367`)
formats with no `.locale(…)`.

### A.2 The day agenda — `Sources/HallE/Agenda/AgendaView.swift`

Order inside the scroll view (`:38-53`, spacing 14, padding 12):

1. "New Google event" row when `onCreateGoogleEvent` is non-nil (`:40`, `:100-109`).
2. **Every account meeting for the day** (`:41`, `:59-73`) — always above everything else, whatever
   its time; time + title + an icon, `.plain`, opening the `AccountAgendaView` sheet (`:61`); no end
   time, no join/record action.
3. `MeetingHeroCard` for `timeline.inProgress.first ?? timeline.next`, only when the day is today and
   `showsHero` (`:16-19`, `:42`).
4. All-day section (`:43`, `:75-80`); header `.caption2.weight(.semibold)` secondary (`:94-97`).
5. Today → "Upcoming" then "Earlier today" (`:44-47`) from `TimelineBuilder.todaySections`
   (`TimelineBuilder.swift:48-52`); another day → one "Schedule" section (`:49`). The hero event is
   filtered out by `dedupKey` (`:46-47`, `:82-83`).

`todaySections` returns `past` **reversed** (`TimelineBuilder.swift:51`), so "Earlier today" runs
backwards in time while every other list runs forwards. An in-progress meeting deliberately stays in
`upcoming` (`:50`).

`MeetingHeroCard` (`:116-207`): a `HalleCard` with a right-aligned relative line (`:146`, `:196-206`),
the title in `.title3.weight(.semibold)` (`:148`), **the start time only, never the end**, plus the
project name resolved through `AliasStore` (`:149-153`), an optional reminder line (`:154-157`) and
`MeetingActionButtons` (`:158`); the whole card is tappable (`:161`).

Empty day (`:23-36`): `HalleEmptyState` with `calendar`, "Nothing scheduled" (today, no detail) or
"No meetings on this day."

### A.3 The event row — `Sources/HallE/Agenda/EventRowView.swift`

Layout (`:37-62`): a 68 pt right-aligned time column (`:85-94`: start `.callout.monospacedDigit()`,
end `.caption2.monospacedDigit()` secondary; an all-day event shows the word "All-day" in
`.caption2`), then title + meta + conditional action buttons, then trailing icon actions. Padding
7/10, corner radius 8.

- **Now**: `active = startTs <= now < endTs && !isAllDay` (`:34`) → `Color.accentColor.opacity(0.09)`
  background plus a 3 pt accent bar on the leading edge (`:58-62`) and a semibold title (`:102`).
  Hover = `Color.primary.opacity(0.035)` (`:58`).
- **Soon**: `startTs - now < 30 min` (`:35`); with `active` and `emphasizesActions` it is what makes
  the inline `MeetingActionButtons` appear (`:43-46`).
- **Past**: no styling at all. A finished meeting looks exactly like a future one.
- **Cancelled / declined**: strikethrough and/or secondary (`:103-104`); "Tentative"/"Declined"
  badges (`:112-117`).
- **Overlapping**: nothing — two meetings at 10:00–11:00 and 10:30–10:45 render as two sequential
  rows (`TimelineBuilder.swift:70` sorts by `startTs` only).
- **Multi-day**: handled in the data (`TimelineBuilder.swift:38-44`, tested in
  `Tests/HallETests/TimelineBuilderTests.swift:102-131`) but the row prints only the event's own
  start/end, with no "day 2 of 4" hint.
- **Calendar colour**: up to three 7 pt dots from `source.colorHex` (`:98-100`) through `Color(hex:)`
  (`Sources/HallE/Settings/AccountsSettingsView.swift:92-104`); a `nil` colour falls back to
  `.secondary`, a grey dot that reads as a bullet. `CalendarSource.colorHex`
  (`Sources/HallE/Models/CalendarSource.swift:10`) is not used as a fallback.
- **Recording / transcript**: only in `trailingActions` (`:124-205`), and only once
  `MeetingArtifactAvailability.showsArtifacts` is true (`:11-13`): play/pause when there is audio
  (`:128-137`); a `text.quote` button whose **colour alone** carries the transcript status
  (`:141-147`, tones at `:229-231`) under a constant accessibility label; a `doc.text` button when
  the transcript is complete (`:148-159`). There is no other "this was recorded" marker on a row.
- **Trailing control count**: up to five (play, transcript, open file, join, "…"), the "…" at
  `.opacity(0.55)` until hover (`:202`).
- `MeetingActionButtons` (`:242-280`): Join (`.borderedProminent`), Note, and Record/Stop, with
  Record `.disabled(recorder.isRecording)` (`:259`).

**Click counts**

| Goal | Clicks | Path |
|---|---|---|
| Join the next meeting | 2 | status item → `Join` (`PopoverRootView.swift:85`) |
| Join a meeting that is in progress or within 30 min | 2 | status item → Join in the inline buttons (`EventRowView.swift:43-46`, `:250`) |
| Join any other meeting | 2 | status item → the row's `video.fill` button, which is shown exactly when the inline buttons are not (`EventRowView.swift:49-50`, `:161-164`) |
| Record a meeting that is in progress or within 30 min | **3** | status item → Record (`:258`) → answer the modal `NSAlert` (`Sources/HallE/Recording/MeetingAudioPresentation.swift:34-50`, three buttons) |
| Record any other meeting | **4** | status item → "…" (`:201`) → "Start recording" (`:200`) → modal alert |
| Open a meeting's detail from the popover | 2 + a window | row tap (`:64`) → `.halleOpenMeeting` (`PopoverRootView.swift:165-168`) → `StatusItemController.swift:204-211` closes the popover and calls `WorkspaceWindowController.shared.showMeeting(dedupKey:)`, opening the 1180×760 window |
| Open a meeting's detail in the workspace | 1 | row tap → `model.selection = .meeting(dedupKey)` (`WorkspaceRootView.swift:486`) → `MeetingInspectorView` (`WorkspaceDetailViews.swift:52`) |

### A.4 The month grid — `Sources/HallE/Agenda/MonthGridView.swift`

- Always `Calendar.current` (`:12-14`), so `firstWeekday` and `veryShortStandaloneWeekdaySymbols`
  (`:25-29`) follow the **system region**, while every `Text(date, format:)` in the popover renders
  with the **app-language** locale (`PopoverRootView.swift:151`).
- Always **42 cells / 6 rows** (`:17-23`), even when the month needs five.
- A cell (`:59-91`): the day number in `.callout.monospacedDigit()` (`.tertiary` outside the month)
  and **one 5 pt accent dot when `count > 0`** (`:73-75`). The count (`:31-38`, events + account
  meetings) is used only for the tooltip.
- Today = a 1 pt accent `strokeBorder` (`:83-86`); selected = accent fill at 0.18 (`:79-82`). Both
  draw when today is selected, and the two accent treatments are close in weight.
- Accessibility: the label is the date only (`:89`), with no locale, no count, no today/selected
  state. The tooltip (`:90`) is **English-only**.
- Keyboard: cells are `Button`s and therefore focusable, but there is no arrow-key handling and no
  ⌘T / ⌘← / ⌘→ anywhere in the popover or the workspace.

### A.5 The workspace Today column — `Sources/HallE/Workspace/WorkspaceRootView.swift:410-491`

In the middle column of a three-column `NavigationSplitView` (`:63-72`, width 350/420/620 at `:67`),
stacked: `FinishSetupRow()` (`:420`), `AttentionSection` (`:421`, `:358-408`), a month header with
`‹ month + year ›` in `.headline` (`:422-430`), `MonthGridView` (`:431-435`), a `Divider`,
`AgendaDayBar` — **a second date navigator** with its own `‹ title ›` and "Today" link (`:479`,
`:319-354`) — a `Divider`, and `AgendaView(…, day: model.agendaDay, showsHero: true, …)`
(`:481-487`). Above all of that the window toolbar already holds Record / Import / Account calendar /
Sync / Settings (`:113-142`). The detail column with no selection is `WorkspaceTodayMeetingContext`
(`:7-25`), which re-derives `inProgress.first ?? next` for `model.agendaDay`.

Data: `model.todayEvents` (`WorkspaceModels.swift:643-647`) is the whole synced agenda
(`Sources/HallE/Support/AppState.swift:25-32`, sorted by `startTs`). The synced window defaults to
**1 day back and 21 days forward** (`Sources/HallE/Models/AppPreferences.swift:57-64`, used at
`Sources/HallE/Sync/SyncCoordinator.swift:330-331`), so a month more than three weeks out holds no
events unless a range sync already fetched it (`SyncCoordinator.swift:27-36`).

The workspace has **no week view at all**: the three routes are Today, Recordings and Projects
(`WorkspaceRootView.swift:171-176`), and the only calendar-shaped view in the window is the shared
`MonthGridView`.

### A.6 Account meetings — `Sources/HallE/Agenda/AccountAgenda.swift`

`AccountMeeting` (`:165-241`) carries `startAt`/`endAt` as ISO strings with a parser (`:225-228`), an
interval test `occurs(on:calendar:)` (`:230-234`), plus `recordings`, `project`, `meetingUrl` and
`isCapture`. `forSchedule(_:alongside:)` (`:194-200`) drops deleted, Mac-archive and already-mirrored
meetings. `cache.visible` **is** sorted chronologically (`:306-310`,
`sorted { $0.startAt < $1.startAt }`). Everything needed to merge these into one chronological list
with `UnifiedEvent` exists; today they are simply prepended (`AgendaView.swift:41`,
`PopoverRootView.swift:247-249`, `:317`).

The separate `AccountAgendaView` sheet (`Sources/HallE/Agenda/AccountAgendaView.swift:27-129`,
`minWidth: 640, minHeight: 500` at `:80`) lists `meetingRow` (`:247-330`): a `.headline` title, a
`Link`, Edit/Delete buttons, a `.caption` time line built with `start.formatted()` and **no locale**
(`:265`), the project, import controls, a photo strip, and one block per recording that prints the
raw account status (`:280`, `label("Recording", "Grabación") + " · " + recording.status`) with
Retry / Delete / audio / transcript controls. It is a second, denser calendar with a different row
design from `EventRowView`.

---

## A.7 Findings

**P1 — a click that promises an action and does not perform it**

1. **Silent no-op "Start recording".** `Sources/HallE/Agenda/EventRowView.swift:200` — the "…" menu
   item is not disabled while another recording runs, unlike the inline button at `:258-259`, and
   `Sources/HallE/Pipelines/RecordingCoordinator.swift:47-51` returns silently when
   `RecordingService.shared.isRecording`. Scenario: a call recording is running; the user opens a
   meeting row's "…", picks "Start recording"; nothing happens, no error, and the meeting is not
   recorded. Minimal fix: read `RecordingService.shared` in the view and `.disabled(…)` that item
   (and ideally have the coordinator report the refusal).

**P2 — wrong or lost state**

2. **Record asks instead of recording.** `Sources/HallE/Recording/MeetingAudioPresentation.swift:34-50`
   — pressing Record on a calendar row raises a modal three-button `NSAlert` choosing the audio
   source; Esc cancels it (`:43`). A safe default already exists (`:9` `defaultSource`). Scenario: the
   user clicks Record, dismisses or ignores the alert, and the meeting is not recorded. This is the
   same shape as the owner's screen-recording complaint, on the calendar surface. Fix is an **owner
   decision**, because the alert also carries the "Tell everyone before recording" consent line
   (`:39`) that `docs/design/grafito/audit/desktop-smells.md` §11 explicitly passes as motivated:
   either start with `defaultSource` and move consent to a first-run confirmation plus a visible
   "Mac audio + mic — change" affordance on the running recording, or keep the alert for the first
   calendar recording only. Severity is P2, not P1, because the alert is visible, not silent —
   whether it can appear behind another window is **UNVERIFIED**.
3. **Picking a day throws away the open meeting.** `Sources/HallE/Workspace/WorkspaceRootView.swift:432`
   binds the grid's selection to `model.openToday(date:)`, which sets `selection = nil`
   (`WorkspaceModels.swift:525-530`). Scenario: the user is reading a transcript in the detail column,
   clicks a day in the mini month to check the schedule, and the inspector is replaced by the generic
   Today context. Minimal fix: an `openDay(date:)` that changes `agendaDay` and **never** clears
   `selection` — the detail column already survives a meeting that is not in the current day's list
   (`WorkspaceRootView.swift:181-184` falls back to `missingMeeting` only when the dedupKey is gone
   from `todayEvents`, which is the whole agenda, `WorkspaceModels.swift:643-647`). Browsing days and
   keeping the open meeting are not in conflict here.
4. **The workspace never syncs the month it shows.** `Sources/HallE/Workspace/WorkspaceRootView.swift:451-454`
   changes `month` only; the sole sync is `.task(id: model.agendaDay)` for a single day (`:444-448`).
   With a default window of 1 day back / 21 forward (`AppPreferences.swift:57-64`), clicking
   `chevron.right` twice shows a month with no dots although the calendar has meetings. The popover
   does this correctly (`PopoverRootView.swift:380-387`). Minimal fix: mirror `syncVisiblePeriod()`,
   keyed on the displayed month.
5. **Two next meetings, two rules.** `Sources/HallE/MenuBar/PopoverRootView.swift:172` draws
   `WorkspaceNavigation.nextMeeting` (`WorkspaceModels.swift:772-776`, which excludes declined and
   cancelled and spans days) while `Sources/HallE/Agenda/AgendaView.swift:42` draws
   `TimelineBuilder.build`'s `next` (`TimelineBuilder.swift:72-73`, today only, declined included).
   Declined events are **not** filtered upstream: `AppPreferences.showDeclinedEvents`
   (`Sources/HallE/Models/AppPreferences.swift:67-70`) is read only by
   `Sources/HallE/Notifications/NotificationScheduler.swift:232`, `:373`, `:489` and
   `NotificationDelegate.swift:82`, never by `AppState.agenda` or `TimelineBuilder`, so a declined
   meeting always reaches the agenda. Scenario: the user declined the 11:00; the quick-action row
   offers the 12:00 and the hero offers the 11:00, in the same 460 pt popover. Second divergence:
   `nextMeeting` spans days while `build`'s `next` is today-only, so late in the day the hero can be
   empty while the quick-action row shows tomorrow's first meeting.
6. **A meeting row cannot be opened without a mouse.** `Sources/HallE/Agenda/EventRowView.swift:63-67`
   uses an `onTapGesture` on a `VStack` inside `.accessibilityElement(children: .contain)` with no
   `accessibilityAction`, so the open action is not focusable and (by code reading; **UNVERIFIED** in
   VoiceOver) is not exposed as an action. The label (`:67`) gives title + start only. Minimal fix:
   make the row a `Button` with `.buttonStyle(.plain)`, and put end time plus recording/transcript
   state into the label.
7. **Transcript status is colour-only, and its tooltip names the wrong action.**
   `Sources/HallE/Agenda/EventRowView.swift:141-147` and `:229-231` carry completed/failed/in-progress
   in the icon tint under a constant accessibility label; `:234` says "Copy transcript" while the
   button toggles the artifact panel. HIG: do not rely on colour alone.
8. **Weekday letters ignore the UI language.** `Sources/HallE/Agenda/MonthGridView.swift:12-14`, `:25-29`
   read `Calendar.current` while `Sources/HallE/MenuBar/PopoverRootView.swift:151` sets the
   environment locale from the app language. Scenario (by code reading, **UNVERIFIED** on screen):
   Settings → Spanish on an en-US Mac shows `S M T W T F S` above a Spanish agenda.
9. **Choosing a UI language also changes the date conventions.**
   `Sources/HallE/Support/Localization.swift:36-42` returns `Locale(identifier: "en")` / `"es"`,
   dropping the region, so 12/24-hour, date order and any locale-derived week start follow a bare
   language rather than the user's region. Scenario (code reading, **UNVERIFIED**): a Chilean user who
   picks English gets 12-hour times. Minimal fix: compose the locale from `Locale.current` with only
   the language replaced.
10. **English-only strings in the grid.** `Sources/HallE/Agenda/MonthGridView.swift:90`
    (`"\(n) meeting\(n == 1 ? "" : "s")"`) — already flagged as a parity gap in
    `docs/design/grafito/notes/mac-clean-popover.md`.
11. **Formatting without a locale.** `Sources/HallE/MenuBar/PopoverRootView.swift:362-367`,
    `Sources/HallE/Agenda/EventRowView.swift:67`, `Sources/HallE/Agenda/MonthGridView.swift:89`,
    `Sources/HallE/Agenda/AccountAgendaView.swift:240`, `:265` — compare the correct pattern at
    `Sources/HallE/Workspace/WorkspaceRootView.swift:346-347`.

**P3 — noise, density, comprehension**

12. **Popover chrome.** Four dividers (`PopoverRootView.swift:138`, `:140`, `:142`, `:147`), a
    three-row mode bar (`:211-237`), a live clock line (`:56`) duplicating the system menu-bar clock
    that is on screen directly above the popover, and a footer (`:348-358`) whose "Workspace" and
    "Quit" duplicate the status item's right-click menu (`StatusItemController.swift:162`, `:168`).
13. **The day list is not chronological.** `Sources/HallE/Agenda/AgendaView.swift:40-41` puts account
    meetings and the "New Google event" row above the hero and the timeline.
14. **"Earlier today" runs backwards.** `Sources/HallE/Agenda/TimelineBuilder.swift:51`.
15. **The grid says "some" instead of "how many".** `Sources/HallE/Agenda/MonthGridView.swift:73-75`
    — one dot of one colour for 1 or 9 meetings, although `count` is computed at `:31-38` and a
    per-calendar colour exists (`Sources/HallE/Models/CalendarSource.swift:10`).
16. **A permanent sixth week.** `Sources/HallE/Agenda/MonthGridView.swift:17-23`.
17. **Two ideas of a week.** `Sources/HallE/MenuBar/PopoverRootView.swift:115-118` (rolling 7 days)
    versus the grid's `firstWeekday`.
18. **Day mode cannot show another day.** `Sources/HallE/MenuBar/PopoverRootView.swift:251`.
19. **"New event" is hidden until you click the grid.**
    `Sources/HallE/MenuBar/PopoverRootView.swift:308`,
    `Sources/HallE/Workspace/WorkspaceRootView.swift:440-443`, `:483-485`.
20. **Five trailing controls per row** (`Sources/HallE/Agenda/EventRowView.swift:124-205`) and a hero
    that never shows the end time (`Sources/HallE/Agenda/AgendaView.swift:149-153`).
21. **A visited period is never re-synced in a run.**
    `Sources/HallE/MenuBar/PopoverRootView.swift:106`, `:380-387` — the popover lives for days.
22. **Too much text at the 10 pt floor.** macOS text styles put Footnote, Caption 1 and Caption 2 all
    at 10 pt, the platform minimum, and macOS has no Dynamic Type, so this does not scale. The row's
    end time (`EventRowView.swift:91`), all-day marker (`:88`) and location (`:119`), the weekday
    letters (`MonthGridView.swift:46`) and every section header (`AgendaView.swift:95`) sit there.
    Note that `.caption` is also 10 pt: the fix is fewer things at that size (promote to `.callout`
    12 pt / `.subheadline` 11 pt, or fold them into one line), not a `.caption2` → `.caption` swap.

---

## Part B — what the standards say

Apple's HIG pages render as JavaScript shells at `developer.apple.com/design/human-interface-guidelines/<page>`;
appending `.md` to the same URL serves the text, and that is what I read. These are the current
(2026) revision and in places describe Liquid Glass. Whether any of that material applies to this app
depends on the SDK it is built with and the OS it runs on, and is **UNVERIFIED** here; the layout,
typography, colour, list and keyboard guidance quoted below does not depend on it, and none of the
Liquid Glass guidance is used in Part C.

- **Menu bar extras** — <https://developer.apple.com/design/human-interface-guidelines/the-menu-bar.md>.
  Paraphrasing: present a *menu* rather than a popover when the user clicks a menu bar extra, unless
  the functionality is too complex for a menu; use a template-style symbol; the menu bar is 24 pt
  tall; the system may hide extras, so do not rely on their presence and expose the same
  functionality elsewhere. A three-mode calendar with live recording controls is a defensible
  "too complex for a menu", and this app already satisfies the second half: the right-click menu
  covers next meeting, Join, record, Stop, Workspace, Settings, Refresh and Quit
  (`Sources/HallE/MenuBar/StatusItemController.swift:112-170`).
- **Popovers** — <https://developer.apple.com/design/human-interface-guidelines/popovers.md>.
  Limit a popover to a few related tasks; make it only big enough for its contents; add a Close
  button only when it adds clarity; never stack popovers or show another view over one; do not use a
  popover for a warning (use an alert).
- **Designing for macOS** — <https://developer.apple.com/design/human-interface-guidelines/designing-for-macos.md>.
  Use the display to present more content in fewer nested levels and with less modality, at a density
  that does not make people strain; handle keyboard shortcuts so people can work from the keyboard;
  allow personalisation.
- **Layout** — <https://developer.apple.com/design/human-interface-guidelines/layout.md>.
  Order content by importance, most important at the top and leading edge; align elements so they can
  be scanned and use indentation for hierarchy; group related items with negative space, containers
  or separators; use progressive disclosure (disclosure triangles, menus, nested views) rather than
  showing everything at once. macOS specifics: avoid putting controls or critical information at the
  bottom of a window, because people drag the bottom edge off screen.
- **Lists and tables** — <https://developer.apple.com/design/human-interface-guidelines/lists-and-tables.md>.
  Rows suit scannable text; keep item text succinct to avoid truncation; give appropriate feedback on
  selection, and in a table used for navigation **persistently highlight the selected row**; use a
  header when a single-column table has no column heading.
- **Toolbars** — <https://developer.apple.com/design/human-interface-guidelines/toolbars.md>.
  Choose items deliberately to avoid overcrowding; prefer recognisable symbols to text; use the
  prominent style for exactly one primary action, on the trailing edge; aim for at most three groups;
  on macOS, make every toolbar item also available as a menu-bar command, since the toolbar can be
  customised or hidden.
- **Typography** — <https://developer.apple.com/design/human-interface-guidelines/typography.md>.
  macOS default text size 13 pt, minimum 10 pt; built-in styles Body 13, Callout 12, Subheadline 11,
  and Footnote / Caption 1 / Caption 2 all 10 pt. "macOS doesn't support Dynamic Type." Prefer the
  built-in styles for hierarchy. → On macOS the accessibility lever is contrast and alternative
  encodings, not text scaling, so 10 pt text must never be the only carrier of meaning.
- **Color** — <https://developer.apple.com/design/human-interface-guidelines/color.md>.
  Avoid relying solely on colour to differentiate objects or communicate essential information — give
  the same information through text labels or glyph shapes; do not hard-code system colour values;
  do not redefine the semantic meaning of a dynamic system colour; make sure colours work in light,
  dark and increased-contrast contexts. macOS names the semantic colours this redesign should use
  (`selectedContentBackgroundColor`, `unemphasizedSelectedContentBackgroundColor`,
  `controlAccentColor`, the label tiers, `separatorColor`).
- **Apple Calendar on Mac, keyboard conventions** —
  <https://support.apple.com/guide/calendar/keyboard-shortcuts-ical002/mac>.
  ⌘1/⌘2/⌘3/⌘4 = Day/Week/Month/Year, **⌘T = go to today**, ⌘→ / ⌘← = next/previous period, Tab /
  Shift-Tab and the arrow keys move among events.
- **Itsycal, a well-regarded menu-bar calendar** — <https://mowglii.com/itsycal/help>.
  The grid starts on the locale's first day of the week, with a preference to override it; ISO-8601
  week numbers toggle with `W`; the number of visible week rows is adjustable (⌃J/⌃K); **Space jumps
  to today**; arrows move months, shifted arrows move days and weeks; the chosen day's agenda sits
  under the grid; ⌘J opens the first active virtual meeting in the agenda.
- **Grid versus agenda, and the now marker.** Read from search-result summaries only, **not** from
  the pages themselves — treat as indicative: a compact month grid for orientation plus an agenda
  list for the chosen day is the common recommendation, because a grid alone cannot show a busy day
  (<https://www.justinmind.com/blog/best-calendar-app-designs-and-how-to-prototype-your-own/>,
  <https://horizon.servicenow.com/workspace/components/now-calendar>); a grid is faster for finding a
  *date* while a list is better for reading *events*, and highlighting in the list closes much of
  that gap (<https://discovery-pp.ucl.ac.uk/id/eprint/1408077/1/Revised%20Aug%202013.pdf>); the "now"
  convention in a time grid is a horizontal line that replaces the hour label when it is within about
  15 minutes of the hour
  (<https://www.sap.com/design-system/fiori-design-web/v1-108/ui-elements/single-planning-calendar/usage>).
  In an agenda *list* the equivalent is a now separator between past and upcoming, which this app can
  draw for free (`TimelineBuilder.swift:48-52`).

- **Pickers / date pickers** — <https://developer.apple.com/design/human-interface-guidelines/pickers.md>.
  macOS has two date-picker styles: *textual*, for limited space and specific entry, and *graphical*,
  "useful when you want to give people the option of browsing through days in a calendar or selecting
  a range of dates". A picker works best shown in context near the field it edits, typically at the
  bottom of a window or in a popover, rather than by switching views.
- **Sidebars** — <https://developer.apple.com/design/human-interface-guidelines/sidebars.md>.
  A sidebar is for navigating between areas of the app and needs a lot of space; show no more than
  two levels of hierarchy and use a split view with a content list when the data is deeper; let
  people hide it; avoid putting critical information or actions at the bottom, because people move
  windows so the bottom edge is off screen. Matches the app's existing
  sidebar → list → detail split (`WorkspaceRootView.swift:63-72`).

**Not covered** (fetched nothing, so no claim is made): HIG *Accessibility*; a published rule for
the colour or shape of a "today" cell; Apple Calendar's own view-switching page, which returned a
table of contents only.

---

## Part C — recommended redesign

Constraints honoured: system components and semantic colours only, no custom palette or fonts,
deployment target macOS 14 (`Sources/HallE/Workspace/WorkspaceRootView.swift:49-51`), strings through
`PublicUICopy.text(en, es)` (`Sources/HallE/Support/CommunityLinks.swift:11-31`) or `L10n` keys added
to **both** `Sources/HallE/Resources/en.lproj/Localizable.strings` and `es.lproj`.

### C.1 One locale helper (prerequisite)

Keep `Calendar.current` for **all date maths and for `firstWeekday`** — it already follows the
region, which is what a Chilean Mac expects. Take only the *words* from the UI language:

```swift
// Sources/HallE/Support/Localization.swift
extension AppLanguageStore {
    /// Region from the system, language from Settings: "es" words, regional week start and 12/24h.
    var uiLocale: Locale { /* Locale.current with only the language component replaced */ }
    /// Weekday and month names only. Date maths stays on Calendar.current.
    var symbolCalendar: Calendar { var c = Calendar.current; c.locale = uiLocale; return c }
}
```

Then: `MonthGridView.swift:25-29` takes `veryShortStandaloneWeekdaySymbols` from `symbolCalendar`
while `:12-23` and `:31-38` keep `Calendar.current`; `Localization.swift:36-42` composes the locale
instead of returning `Locale(identifier:)`; and every `.formatted` listed in finding 11 gets
`.locale(store.uiLocale)`.

**UNVERIFIED:** that setting `Calendar.locale` leaves `firstWeekday` untouched (hence the split above
rather than one shared calendar), and the availability of `Locale.Components` on this toolchain —
both must be checked before implementing. 12/24-hour needs no special handling once the locale keeps
its region: `.dateTime.hour().minute()` already follows it.

### C.2 The popover (460×620)

```
PopoverRootView
├── header       HStack: Text(day, .headline)  Spacer  [SyncHealthButton when unhealthy]  [gear Menu]
├── Divider
├── nowStrip     the single "what is happening" block (C.3); hidden when there is none
├── recordRow    UNCHANGED: the Start/Stop row (:173-186) and ScreenRecordingControl() (:191)
├── periodBar    HStack: Picker(.segmented, Day/Week/Month)  Spacer  ‹  Today  ›
├── Divider
├── banners      UNCHANGED: syncError (:143) and RecordingPromptBanner() (:144)
├── content      Day | Week | Month
└── footer       one trailing Button: "Workspace"
```

Nothing in the recording path changes: the Start/Stop row, `ScreenRecordingControl`,
`RecordingPromptBanner` and the sync-error banner all stay exactly as they are — they are the
surface's reason to exist, and the screen-recording flow is a sibling task's scope.

| Removed | Where | What pins it |
|---|---|---|
| Live clock line | `PopoverRootView.swift:55-58` | nothing found; `Tests/HallETests/PopoverPeriodSelectionTests.swift` covers only `PopoverPeriodSelection` |
| The quick-actions next-meeting row (folded into the now strip) | `:172`, `:64-92` | `PopoverQuickActionCopy` values are pinned by `Tests/HallETests/SpanishParityTests.swift` per `docs/design/grafito/notes/mac-clean-popover.md`; **keep the copy constants and reuse them in the now strip** rather than deleting them |
| The third mode-bar row holding only "Today" | `:230-233` | none found |
| Two of the four dividers (keep `:138` under the header and `:142` under the period bar; drop `:140` and `:147`) | `:138-147` | none |
| Footer "Account calendar" and "Quit" | `:351-355` | none; "Account calendar" exists in the workspace toolbar (`WorkspaceRootView.swift:130-134`) and Quit in the status menu (`StatusItemController.swift:168`) |

Removing Quit from the footer leaves right-click as the only quit path from the popover. Safer and
still one row: make the header gear a `Menu` holding Settings, Account calendar and Quit. Which of
the two is **an owner decision**.

Keyboard, matching Apple Calendar: `⌘1/⌘2/⌘3` modes, `⌘T` today, `⌘←/⌘→` period, `Return` to open the
focused row, via `.keyboardShortcut` on the existing buttons. **UNVERIFIED:** whether a
`behavior = .transient` `NSPopover` (`StatusItemController.swift:32-33`) receives key events without
becoming key; this has to be tried in the running app before it is promised.

### C.3 The now strip — one block, one primary action

Replaces `PopoverNextMeetingRow` (`:64-92`) and the card chrome of `MeetingHeroCard`
(`AgendaView.swift:142`), keeping the reminder logic and the tested refresh
(`MeetingHeroCard.applyRefreshedReminder`, pinned by `Tests/HallETests/MeetingHeroCardRefreshTests.swift`).

```swift
HStack(alignment: .top, spacing: 10) {
    Capsule().fill(event.calendarColor).frame(width: 3)
    VStack(alignment: .leading, spacing: 3) {
        Text(relative).font(.caption).foregroundStyle(active ? .red : .secondary)  // "Starts in 12 min"
        Text(event.title).font(.title3.weight(.semibold)).lineLimit(2)
        Text(timeRange).font(.callout).foregroundStyle(.secondary)                 // start – end: add the end
        if let reminderLine { Label(reminderLine, systemImage: "bell.badge").font(.caption) }
    }
    Spacer()
    primaryAction                                   // Join (.borderedProminent) if meetingURL, else Record
    Menu { secondaryActions } label: { Image(systemName: "ellipsis.circle") }
}
```

**Use `WorkspaceNavigation.nextMeeting` (`WorkspaceModels.swift:772-776`) as the single source**, not
`TimelineBuilder`: it already excludes declined and cancelled meetings and it spans days, which the
hero's today-only `next` (`TimelineBuilder.swift:72-73`) does not — a user whose next meeting is
tomorrow morning currently sees nothing in the hero but a row in the quick actions. `TimelineBuilder`
stays untouched, so no existing test changes, and the day list keeps showing declined meetings with
their badge (`EventRowView.swift:114-117`), which is correct: declined events belong in the list but
not in a "join this now" affordance.

### C.4 The day list (`AgendaView`)

Order, strictly chronological:

1. **All-day lane** — one compact row listing `timeline.allDay` titles behind a `.caption` label
   reusing `agenda.allDay` (`Localizable.strings:25`); "+N" beyond two.
2. **Timed rows**, merged across sources: `UnifiedEvent` and `AccountMeeting` in one array sorted by
   start (feasible today, `AccountAgenda.swift:225-234`, `:306-310`; it needs a small `AgendaRow`
   enum, not a schema change). Fixes finding 13.
3. A **now separator** between `sections.past` and `sections.upcoming`, which
   `TimelineBuilder.todaySections` already computes. Stop reversing `past`
   (`TimelineBuilder.swift:51`); `Tests/HallETests/TimelineBuilderTests.swift:57-65` asserts a single
   past item, so the reversal is **not** pinned and the change needs no test edit — though adding a
   two-item case would be worth it.
4. Past rows stay visible, title `.secondary`, actions reduced to the transcript affordance. "Did
   this get recorded?" is a first-class question for this app.
5. On open, scroll to the now separator (or to the first upcoming row), so a day that is half over
   does not present its past first. `ScrollViewReader` is already used elsewhere
   (`AccountAgendaView.swift:56-73`).

Row (`EventRowView`): make the open action a real button covering the text, and the inline actions
its **siblings** — a `Button` whose label contains other controls is unreliable to hit and collapses
for assistive technology, and an overlaid transparent button would swallow clicks on the text.

```swift
HStack(alignment: .firstTextBaseline, spacing: 8) {
    Button { onSelect(event) } label: {                        // the open target: time, bar, text
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(start, format: .dateTime.hour().minute()).font(.callout.monospacedDigit())
                .frame(width: 52, alignment: .trailing)
            Capsule().fill(calendarColor).frame(width: 3)      // replaces the three dots at :98-100
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title).font(.body)                  // 13 pt, up from .callout
                if let secondary { Text(secondary).font(.caption).foregroundStyle(.secondary) }
            }                                                  // secondary: end time · location · project
            Spacer(minLength: 4)
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(fullLabel)   // title, start–end, calendar, "recorded", "transcript ready"

    statusGlyph                                                // labelled; see below
    primaryAction                                              // Join when meetingURL exists; Record when now/soon
    if hovering { Menu { … } label: { Image(systemName: "ellipsis.circle") } }
}
```

**UNVERIFIED:** this sketch was not compiled or run. The hit testing, the baseline alignment between
the button's own `HStack` and its siblings, and whether `List(selection:)` (below) lets a row contain
its own buttons without stealing the row's selection gesture all need checking in the app. If
`List(selection:)` proves to fight the inline buttons, keep the popover's `LazyVStack` shape in the
workspace too and add `.focusable()` plus `.accessibilityAction` instead.

- **Join is never hover-gated.** Today it is always visible, either inline (`:43-46`) or as the row
  button (`:161-164`); keep that. Only the "…" overflow appears on hover, as it already does in
  weaker form (`:202`).
- **Selection is distinct from "now".** "Now" keeps the accent leading bar plus
  `accentColor.opacity(0.09)` (`:58-62`); selection uses the **system** selection colour
  (`Color(nsColor: .selectedContentBackgroundColor)` / `.unemphasizedSelectedContentBackgroundColor`),
  not a second accent opacity. In the workspace column, prefer rebuilding the list as
  `List(selection: $model.selection)` — a system component that supplies the persistent highlight,
  arrow-key movement and Return activation for free, and answers finding 6 and the HIG
  lists-and-tables rule at once; the popover can keep a `LazyVStack`.
- **Calendar colour bar** from `EventSource.colorHex` (`UnifiedEvent.swift:54`), falling back to the
  calendar's own colour via `AppState.calendarSources` (`AppState.swift:21-24`,
  `CalendarSource.swift:10`) and only then to `.secondary`.
- **End time and location move into one `.caption` secondary line**, removing the second time column
  (`:85-94`) and the badge row's location (`:119`) — fewer things at 10 pt (finding 22).
- **`statusGlyph` is labelled, not coloured**: `waveform` for "recorded", `text.quote` for
  "transcript ready", each with its own `accessibilityLabel` and `help`, and the correct verb
  (fixing `:234`). **Tension to resolve:** `docs/design/grafito/audit/desktop-smells.md` §5.8 says a
  badge should appear only for Failed/Transcribing/Pending, never a green "Ready". A glyph that is an
  affordance (click to read the transcript) is not that badge, but it must not become a status pill
  — keep it monochrome, and show tone only for the failure case.
- **"Tentative"/"Declined" badges stay** — exceptional states, deliberately kept in the previous pass.
- **The project badge** should show `AliasStore.shared.projectName(for:)` like the hero
  (`AgendaView.swift:152`) instead of the raw id (`EventRowView.swift:111`), already noted as
  deliberately left alone in `mac-clean-popover.md`.

One-click rule here: the primary action is always present for the meeting in progress or next and
for any meeting with a join link; Record starts with the default source (finding 2, owner decision);
the "…" item that silently no-ops is disabled (finding 1).

**Where every current element goes.** Nothing is deleted without a destination.

| Element today | Destination |
|---|---|
| Play / pause (`EventRowView.swift:128-137`) | into the "…" menu, and into the artifact panel it already opens; the row keeps one `statusGlyph`, not three buttons |
| Transcript toggle (`:141-147`) | becomes `statusGlyph`, labelled, monochrome, opening the same panel |
| Open transcript file (`:148-159`) | stays in the "…" menu only (`:171-186`), where it already exists |
| Inline `MeetingArtifactPanel` (`:52-55`) | **kept exactly as is** — it is the row's expanded state and the only in-place transcript reader |
| Join button (`:161-164`, `:250`) | stays, always visible when `meetingURL` exists; the two paths (inline vs trailing) collapse into one `primaryAction` |
| Note button (`:252-254`, `Features.current.prepareNote`) | moves to the "…" menu; it is never the one thing a user came to the popover to do, and `MeetingActionAvailability` already hides it when unavailable |
| Record / Stop (`:255-260`) | stays as `primaryAction` when there is no join link, otherwise in the "…" menu; Stop keeps its red tint |
| Location pin label (`:118-120`) | folds into the `.caption` secondary line as text. `mac-clean-popover.md` kept the `mappin.and.ellipse` icon on purpose ("the icon is what marks it as a place") — dropping it is a **reversal of that decision** and needs the owner's or that cleaner's agreement; the alternative is keeping the `Label` inside the secondary line |
| All-day titles in the new lane | stay clickable, each opening its event like any row; the lane is a row of buttons, not static text |
| `MeetingHeroCard` in the popover Day tab | removed from the list: once the now strip exists, `PopoverRootView.swift:251` must pass `showsHero: false`, or the same meeting is drawn twice |
| `MeetingHeroCard` in the workspace (`WorkspaceRootView.swift:482`) | **keep.** It duplicates the detail column (`:7-25`) only while nothing is selected; with the selected-row state of C.4 and a 350–620 pt list column, it is the one place that shows the next meeting's actions without moving the eye to the third column. Revisit if the hero and the detail column ever disagree |
| Today's `strokeBorder` ring and the 0.18 selected fill (`MonthGridView.swift:79-86`) | both listed as "kept because motivated" in `mac-clean-popover.md`. C.5 keeps both ideas but re-weights them so the two states stop looking alike; that is a **change to a previously kept element** and should be called out in the PR |

### C.5 The month grid (shared by popover and workspace)

```swift
VStack(spacing: 4) {
    HStack { ForEach(weekdaySymbols) { Text($0).font(.caption).foregroundStyle(.secondary) } }
    LazyVGrid(columns: columns, spacing: 2) { ForEach(gridDays) { cell($0) } }   // 5 or 6 rows
}
```

- Rows computed from the month's `dateInterval` instead of a fixed 42 (`:17-23`), finding 16.
- Cell states, separated (finding: today and selected both use accent today, `:79-86`):
  **today, not selected** → accent-coloured day number, no fill; **selected, not today** →
  `.quaternary` fill; **today and selected** → filled `Color.accentColor` circle with the number in
  `Color(nsColor: .alternateSelectedControlTextColor)` (the semantic colour for text on a selected
  surface — not `.white`).
- Density: up to three 4 pt dots in the day's distinct calendar colours, from the `count` already at
  `:31-38`. Dots are never the only signal; the accessibility label carries the number.
- `.accessibilityLabel` = localized full date + count + today/selected; `.help` localized
  (findings 10, 11).
- Keyboard: `.focusable()` on the grid with `onMoveCommand` for the arrows and `⌘T` for today.
  **UNVERIFIED:** `onMoveCommand` behaviour on a `LazyVGrid` on macOS 14.

### C.6 Week mode

Either align it to the locale week using the existing
`TimelineBuilder.periodInterval(scope: .week, anchor:)` (`TimelineBuilder.swift:89-95`, already tested
at `Tests/HallETests/TimelineBuilderTests.swift:154-158`) and keep the label "Week", or keep the
rolling window and relabel it "Next 7 days"/"Próximos 7 días". The first makes the popover
internally consistent with the grid (finding 17). Day headers should reuse the grid's today
treatment, and an empty day should say nothing instead of `Text("—")` (`:278`).

A true **time grid** (day columns, hour rows, overlap columns, a now line) is computable from
`startTs`/`endTs` with **no new data**, but it is a new view with real layout work and does not fit
460 pt. Recommend: agenda list in the popover; a time grid only in the workspace, and only later.

### C.7 The workspace Today column

```
TodayWorkspaceView
├── FinishSetupRow / AttentionSection          (unchanged)
├── dayBar   ‹  [Today | jue 11 dic]  ›   [Today]   [calendar.badge.plus]
│            └── the mini month behind the date title (a .popover on the title, or a
│                DisclosureGroup the user can leave open)
└── AgendaView(day:)                           (C.4, ideally as List(selection:))
```

- Merge the month header (`WorkspaceRootView.swift:422-430`) with `AgendaDayBar` (`:319-354`, used at
  `:479`). Two stacked chevron pairs in a 350–620 pt column, under a five-item toolbar, is the
  densest problem in this view; HIG layout asks for progressive disclosure instead.
- **Why not a system `DatePicker(.graphical)`** behind the date title, which the HIG pickers page
  calls the right style for browsing days in a calendar? Because the mini month's job here is to show
  *where the meetings are*, and a system graphical date picker cannot draw per-day dots or counts.
  Keep the custom `MonthGridView` (it is built from stock `LazyVGrid` + `Button` + semantic colours,
  so it is not a custom control in the HIG sense) and follow the pickers page only on placement:
  in a popover attached to the field it edits, rather than permanently in the column.
- Make "New event" permanent in that strip rather than appearing only after a grid click
  (`:483-485`), finding 19.
- Fix finding 3 (do not clear `selection`) and finding 4 (sync the displayed month).
- The toolbar (`:113-142`) should also honour the macOS rule that every toolbar item exists as a
  menu-bar command; whether the main menu (`AppDelegate.swift:310-331`) covers Record, Import and
  Account calendar is **UNVERIFIED** — that file was not opened.

### C.8 What needs data the app does not have

| Wanted | Status |
|---|---|
| Calendar colour bar per event | **Have it**: `EventSource.colorHex` (`Sources/HallE/Models/UnifiedEvent.swift:54`); fallback `CalendarSource.colorHex` (`Sources/HallE/Models/CalendarSource.swift:10`) |
| Account meetings merged chronologically | **Have it**: `AccountMeeting.startAt/endAt` + parser (`Sources/HallE/Agenda/AccountAgenda.swift:225-234`, `:306-310`) |
| "Has a recording / has a transcript" per row | **Have it**: `AppState.recordingsByEvent` (`Sources/HallE/Support/AppState.swift:55`) and `session.transcriptStatus` |
| Now separator, past/upcoming split | **Have it**: `TimelineBuilder.todaySections` (`Sources/HallE/Agenda/TimelineBuilder.swift:48-52`) |
| Per-day counts and dots | **Have it**: `MonthGridView.count` (`:31-38`), `TimelineBuilder.daySummaries` (`:104-120`) |
| Overlap layout for a time grid | Computable from `startTs`/`endTs`; no new data, new layout code |
| Calendar colour for **account** meetings | **Missing**: `AccountMeeting` has no colour (`AccountAgenda.swift:165-180`). Use one fixed semantic treatment (a `.secondary` bar plus the existing `waveform` / `calendar.badge.person.crop` glyph) until the account model carries one |
| ISO week numbers | Computable (`Calendar.component(.weekOfYear:)`); not shown anywhere today |
| "Day 2 of 4" for a multi-day event | Computable from `startTs`/`endTs` against the day; not shown today |

### C.9 New strings (en / es)

Through `PublicUICopy.text` unless a key exists.

| Use | EN | ES |
|---|---|---|
| Now separator | `Now` | `Ahora` |
| Count, tooltip and a11y | `1 meeting` / `%d meetings` | `1 reunión` / `%d reuniones` |
| Rolling-week tab, if kept | `Next 7 days` | `Próximos 7 días` |
| Row a11y suffix | `Recorded` / `Transcript ready` | `Grabada` / `Transcripción lista` |
| Grid cell a11y suffix | `Today` / `Selected` | `Hoy` / `Seleccionado` |
| Permanent new-event action | `New event` | `Nuevo evento` |

Reuse: `agenda.allDay`, `agenda.empty`, `agenda.empty.day`, `agenda.schedule`,
`popover.day/week/month`, `popover.noMeetings`, `workspace.today`, `meeting.join`, `meeting.record`
(`Sources/HallE/Resources/en.lproj/Localizable.strings:24-33`), and the existing
`PopoverQuickActionCopy` constants pinned by `SpanishParityTests.swift`.

### C.10 Order of work

1. C.1 locale helper and the finding-11 `.locale` fixes — small, low visual risk.
2. Finding 1 (one line), then finding 2 once the owner decides on consent.
3. The row: real button, sibling actions, system selection colour, labelled status glyph (C.4);
   `List(selection:)` in the workspace. This unlocks keyboard and the lost-selection problem.
4. Popover chrome and the merged now strip (C.2, C.3).
5. Month grid (C.5) and the workspace day-bar merge (C.7), with findings 3 and 4.
6. Week alignment (C.6). Time grid later, if at all.

### C.11 Not verified

- Nothing was built or run. All heights, truncation, and whether 620 pt holds the proposed strip plus
  the list are **UNVERIFIED**.
- Keyboard shortcuts inside a `.transient` `NSPopover` (C.2); `onMoveCommand` on a `LazyVGrid` on
  macOS 14 (C.5); `Locale.Components` availability and whether `Calendar.locale` disturbs
  `firstWeekday` (C.1).
- Whether `MeetingAudioPresentation`'s alert can appear behind another window (finding 2).
- The C.4 row sketch: not compiled, not run; hit testing, baseline alignment and the interaction
  between `List(selection:)` and in-row buttons are all open.
- The VoiceOver half of finding 6, and the on-screen symptom of findings 8 and 9 — all three are
  code-reading inferences.
- `Tests/HallETests/` was inspected by name and `grep`; only `TimelineBuilderTests.swift`,
  `PopoverPeriodSelectionTests.swift`, `MeetingHeroCardRefreshTests.swift` and `WorkspaceUXTests.swift`
  were opened, and only the first two in detail.
- `Sources/HallE/AppDelegate.swift` (main menu coverage, C.7) and
  `Sources/HallE/Agenda/AccountAgendaView.swift:330-572` were not opened.
