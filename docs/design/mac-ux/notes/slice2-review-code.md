# Slice 2 — adversarial correctness review (code)

Read-only review of the uncommitted slice-2 tree on `design/mac-ux` (HEAD `4dace6d`, slice 1). Nothing under
`Sources/` or `Tests/` was edited; this file is the only thing written. No git state was changed.

**Verdict: PASS, with three P2 fixes owed.** No P1. The recording entry points, ADR 0011 and the hard rules
hold; no test was deleted or loosened. P2-1 (wrong "Hoy" / "Mañana" on Chile's DST day) is reproduced with
Foundation; P2-2 and P2-3 are read from the code and were not exercised in a running app.

## 0 · What was run, and what was only read

| Command | Result line |
|---|---|
| `swift test --scratch-path …/.build-macux -j 4 --filter 'CalendarRulesTests\|PopoverPeriodSelectionTests\|TimelineBuilderTests\|SpanishParityTests\|ScreenRecordingUITests\|MeetingHeroCardRefreshTests\|RecordingQuickStartTests'` | `✔ Test run with 107 tests in 7 suites passed after 0.089 seconds.` |
| same, `TZ=America/Santiago`, three calendar suites | `✔ Test run with 46 tests in 3 suites passed after 0.010 seconds.` |
| same, `TZ=Pacific/Auckland` | `✔ Test run with 46 tests in 3 suites passed after 0.010 seconds.` |

- The **full suite and the snapshot harness were not run** (disk: 2.7 GiB free during the review, floor 2.0).
  The notes' "1143 tests passed" is not re-verified here.
- Three throwaway Foundation scripts were run with the `swift` interpreter from the session scratchpad (no
  build directory, deleted afterwards). They copy function bodies out of `CalendarRules.swift`; they do not
  link the app. Used for P2-1, the timing in P3-6 and the two "verified" lines in §4.
- Images opened from `evidence/slice2` (all newer than the newest source file, 05:44–05:47 vs 05:43):
  `popover-busy-day-light-es`, `popover-week-light-es`, `popover-recording-light-es`,
  `popover-recording-other-light-es`, `popover-month-selected-dark-en`, `workspace-today-light-es`,
  `new-recording-light-es`, `ad-hoc-name-panel-light-es`.
- Nothing was launched. No button was pressed, no menu opened, no alert seen, VoiceOver not run.
- 13 `halle-ui-snapshots-*` directories (3.5 MB) sit in `$TMPDIR`; none are mine, none were removed.

## 1 · Checked and holding

- **Calendar-meeting record keeps its alert.** `PopoverRootView.swift:120` calls
  `Features.current.startRecording(for:)` → `AppFeatureHooks.swift:39-41` → `RecordingCoordinator.swift:47-51`
  → `MeetingAudioPresentation.calendarConsent()` (`:98`). None of those three files is in the diff. Same path
  from the row (`EventRowView.swift:341`, `:289`).
- **Ad-hoc one-click path intact**: `PopoverRootView.swift:102` (state A) and `:182` (state B menu) call
  `WorkspaceNavigation.startRecording()` unchanged.
- **Row-menu Start disabled while recording**: `EventRowView.swift:289-290`; inline Record `:341-342`.
- **Every manual Stop goes through the center**: `PopoverRootView.swift:206`, `:416`, `EventRowView.swift:337-339`.
- **ADR 0011**: `ScreenRecordingViews.swift:843-876` — record button still `.default`, the menu still lists
  `allCases`, nothing is written back; consent, picker and model code untouched. Protected files not in
  `git status`.
- **Tests**: `git diff --numstat -- Tests` shows 188 insertions, 0 deletions across the five existing files.
- **Selection rule**: `anchor` inside `selectedDay` holds for `select`, `shiftDay`, `shiftWeek`, `shiftMonth`,
  `resetToToday` (`PopoverRootView.swift:24-61`); month shift lands on the 1st; out-of-month cell moves the grid.
- **Day click keeps the inspector**: `WorkspaceModels.swift:535-537` sets only `agendaDay`.

## 2 · Findings

### P1

None.

### P2

**P2-1 · "Hoy" / "Mañana" are wrong on the day DST starts in Chile** — `CalendarRules.swift:74-82`

`relativeDay` counts days between two `startOfDay` values. In `America/Santiago` (this Mac's zone, per
`/etc/localtime`) the DST day starts at 01:00 — midnight does not exist — so the next midnight is 23 h away
and `dateComponents([.day])` returns 0. Replica of the function, run here:

```
America/Santiago 2026-9-6: startOfDay=2026-09-06T01:00:00-03:00 | now=dstDay: yesterday→-1 today→0 tomorrow→0
America/Santiago 2027-9-5: … tomorrow→0        Europe/Madrid, America/New_York: tomorrow→1
```

- Scenario: Sunday 6 Sep 2026. Day tab `›` shows Monday titled **Hoy**; Week lists "Hoy · domingo 6" and
  "Hoy · lunes 7"; the month's day line says "Hoy · lunes, 7 de septiembre"; the idle line
  `Próxima reunión · 9:00 · …` (`:122-131`) drops "mañana" for a Monday meeting. By the same arithmetic
  (47 h = one whole day; derived, not printed by the probe) Tuesday reads "Mañana".
- Not caught: `CalendarRulesTests.swift:93-109` only uses December, so the Santiago rerun passes.
- Fix: compare calendar days, not elapsed days — `calendar.isDate(day, inSameDayAs: now)` for today, then
  `calendar.date(byAdding: .day, value: ±1, to: now)` with `isDate(_:inSameDayAs:)` for tomorrow / yesterday.
  Add a test with a `Calendar` in `America/Santiago` on 2026-09-06.

**P2-2 · The row's VoiceOver label dropped the reply, project and location** — `EventRowView.swift:94-108`, `:40-50`

The open target is now a `Button` with an explicit `.accessibilityLabel`, which replaces its content. The label
carries title, time and recording state only. `Rechazada` / `Provisional`, the project, the location, a
cancelled meeting's strikethrough and the "running now" state are drawn inside that button
(`:98-99`, `:178-210`) and are no longer read. At HEAD the row was `.accessibilityElement(children: .contain)`,
so the badges were reachable.

- Scenario: VoiceOver on a declined 15:00 meeting reads "Optional town hall, 3:00–3:45 p. m." — nothing says it
  was declined; a running meeting reads like any other.
- Not run with VoiceOver; this is how SwiftUI treats an explicit label on a button.
- Fix: extend `EventRowText.accessibilityLabel` with `metaParts`, the location, "Cancelada" and
  `PopoverQuickActionCopy.now` when active, and extend `CalendarRulesTests.swift:354-370`.

**P2-3 · A long timed event holds the focus block and its primary button** —
`WorkspaceModels.swift:779-783`, `CalendarRules.swift:325-327`, `PopoverRootView.swift:89-127`

`nextMeeting` returns the earliest-*started* meeting that has not ended, and `isNear` is true for anything
running. Nothing in `Sources/HallE` reads Google's `eventType`, so focus-time and out-of-office entries are
not filtered (whether the API delivers them as timed rows was not checked; any long timed event behaves the
same).

- Scenario A: a block 9:00–13:00 and a client call at 10:00. From 8:30 the focus block is about the long
  event ("Comienza…", then "Ahora") and its **Grabar reunión** records *it*; the 10:00 call never reaches the
  block.
- Scenario B: a timed multi-day event (Mon 9:00 → Fri 18:00). All week the block offers to record it, and the
  slice-1 one-click *Iniciar grabación* sits inside `Otra grabación` (three clicks). The block's time line
  (`AgendaView.swift:192-196`) prints a time-only range for it.
- The rule is slice 1's (the status menu uses it too); slice 2 is what hangs the prominent action on it.
- Fix: among running meetings prefer the one that started last, prefer a meeting starting within `nearWindow`
  over one that has been running longer than that, and ignore events longer than 24 h. Keep it in
  `WorkspaceNavigation.nextMeeting` so the status menu stays in step; add the overlap case to
  `theFocusMeetingIsTheStatusMenusNextMeeting`.

### P3

1. **Range syncs are no longer throttled** — `PopoverRootView.swift:457-463`, `:526-532`;
   `WorkspaceRootView.swift:426-430`. `syncedPeriods.removeAll()` on every `.hallePopoverWillShow` means a
   popover left on Semana or Mes calls `SyncCoordinator.syncRange` (all accounts, over the network) at each
   opening; Day does it on each `›`; the Workspace on each appearance of the Today column and each month page.
   The primary sync has a 60 s gate (`RefreshScheduler.swift:80`); this has none. Fix: `[String: Date]` instead
   of the `Set`, re-sync a period only when its last sync is older than a few minutes; same gate on the
   Workspace `.task`.
   *Pre-existing, outside the slice, but hit more often now:* every `performSync` ends in a `defer` that calls
   `updateSyncStatus(isSyncing: false)` (`SyncCoordinator.swift:85`), and `AppState.swift:202` assigns
   `lastSyncError = error` unconditionally — so the orange banner (`PopoverRootView.swift:443`) is cleared by
   the sync that set it, and by every range sync. `accountErrors` survives. Fix: only assign `lastSyncError`
   when the caller passes one, or clear it explicitly at the start of a primary sync.
2. **More than one prominent / Stop control** — `EventRowView.swift:87`, `:328`, `:337`. Any *other* row that is
   running or within 30 min draws inline buttons with a `.borderedProminent` Join; in state D, when the
   recording belongs to another calendar meeting in the list, that row shows a second Stop. "Exactly one
   prominent control per state" (`CalendarRules.swift:303-305`) holds only for the block. Fix: a `prominent`
   flag on `MeetingActionButtons` that the popover's rows turn off.
3. **The silenced focus row loses the one-click Note** — `EventRowView.swift:111-114`, `:330-332`. The block
   carries Join and Record/Stop, not *Nota*; it is still in `⋯`. Fix: keep the Note button on a suppressed
   row, or add it to the block.
4. **Workspace header goes stale at midnight** — `WorkspaceRootView.swift:460-467`. `day = model.agendaDay ?? .now`
   is evaluated in a view that does not read the clock. A window left open overnight shows
   "Ayer · viernes, 11…" above Saturday's list, and *Nuevo evento de Google* opens on Friday, until something
   re-renders the column. Fix: pass `Date?` to `SelectedDayHeader` and resolve it with its own clock.
5. **Another day in the Workspace still offers declined meetings** — `WorkspaceRootView.swift:33-36`
   (`timeline.next`). The notes say a declined meeting "is never the one put forward"; true for today only.
   Fix: run `WorkspaceNavigation.nextMeeting` over that day's events in both branches.
6. **Month counts are still days × (events + account meetings) per render** — `CalendarRules.swift:213-225`,
   `MonthGridView.swift:30`. Same cost as HEAD's per-cell `count`, not "counted once per month"; and the grid
   now reads the clock (`:16`, `:47`), so it also re-runs every 30 s tick and on each day click.
   `AccountMeeting.occurs` parses two ISO strings per call: a replica measured 41 ms for 35 days × 200
   meetings, 205 ms for × 1000 (interpreter). Fix: parse each meeting once and bucket by day in a single pass.
7. **Past-dimming keys off the wrong day** — `EventRowView.swift:86`. In yesterday's list only the meeting that
   ended after midnight is dimmed (its `endTs` is "today"); the rest of that day is not. Fix: let the list say
   whether it is today's (`DayAgendaRows` already knows) instead of testing `endTs`.
8. **Formatters that still ignore the app language** (display strings; none in the slice's diff, all left as
   they were): `Notifications/NotificationPlanner.swift:187`, `NotificationScheduler.swift:468`, `:569`
   (notification text), `Settings/NotificationsSettingsView.swift:75`, `:188`,
   `Settings/AccountAgentTokensSection.swift:139`, `Transcription/AccountShareLinkControls.swift:127`,
   `Shared/SharedMeetingsView.swift:285`, `:350`, `Google/GoogleEventEditor.swift:212`. Fix: the same
   `CalendarFormat.time` / `dateTime` with `AppLanguageStore.shared.locale`.
9. **Sheets sit outside the locale** — `WorkspaceRootView.swift:99-108`: `.sheet` is applied after
   `.environment(\.locale, …)`, so `GoogleEventEditor` (now one click from the always-present button) and the
   account-calendar sheet should render `DatePicker` / `Text(date, format:)` in the system language.
   Pre-existing; reasoned, not rendered. Fix: set `.environment(\.locale, language.locale)` on each sheet's
   content.
10. **Ad-hoc recording titles ignore the new rule** — `AdHocMeeting.swift:35-44` builds
    "Grabación — 11 dic, 16:49" with `es_ES` and `HH:mm`; it now sits in the focus block
    (`PopoverRootView.swift:191`) above a list in `4:49 p. m.`. Pre-existing string, new inconsistency.
    Fix: format with `AppLanguageStore.shared.locale` (new recordings only; stored titles stay).
    The English placeholder in `ad-hoc-name-panel-light-es.png` is a harness literal
    (`UISnapshotRenderTests.swift:484`), not this function.
11. **Accessibility nits** — segmented `Picker("")` has no name (`PopoverRootView.swift:436`, pre-existing):
    give it "Vista" / "View"; `.help("")` on empty month cells (`MonthGridView.swift:80`): apply `.help` only
    when `count > 0`; month cells say "Seleccionado" in the label: use `.accessibilityAddTraits(.isSelected)`;
    the recording line's combined label hides the elapsed time (`PopoverRootView.swift:196-197`): append it.
12. **Dead code** — `PopoverFocusState.signedOut` is never produced by the view (`PopoverRootView.swift:90`,
    `:94-95`): pass `signedIn:` from the root or delete the case. `TimelineBuilder.todaySections` has no
    caller, and the new ordering test (`TimelineBuilderTests.swift:70-79`) covers it rather than
    `AgendaDayList.make`, which the screen uses (covered at `CalendarRulesTests.swift:238-256`): delete the
    function and its two tests, or say in the test that it is kept for compatibility.
13. **Sort tie** — `CalendarRules.swift:291-293`: equal start and equal title has no tie-break. Fix: fall
    through to `a.id < b.id`.
14. **Workspace paging hides the selection** — after `‹ ›` the grid shows a month that does not contain the
    selected day while the line below still names it (`WorkspaceRootView.swift:433-435`). Fix: select the 1st
    of the new month, as the popover's `shiftMonth` does, through `model.openDay`.

## 3 · Edge cases traced, no defect found (reasoned from code, not executed unless noted)

- Month shift from the 31st (`Jan 31 → Feb 1`), December → January, out-of-month cell: correct.
- Popover re-show: selection back to today, tab kept, duplicate `onChange` sync de-duplicated by key.
- First weekday: order from `Calendar.current.firstWeekday`, letters from a localized copy
  (`CalendarRules.swift:139-146`); tested for Monday and Sunday starts.
- Grid on a DST month: cells are built by adding days to the grid start, lookups go through `startOfDay`.
- All-day and multi-day all-day: `TimelineBuilder.covers` unchanged; all-day rows first, one "Todo el día".
- Midnight-spanning timed event: listed on both days, sorted by its real start; see P3-7 for its dimming.
- Zero-length and end-before-start events: `timeRange` falls back to the start time (tested).
- Identical start times: `nextMeeting` breaks ties by `dedupKey`; see P3-13 for the list.
- 12-hour times fit the 68 pt column in the images opened (`10:29 a. m.`, `11:30 AM`).
- `new-recording-light-es` shows no date or time, so the missing `\.locale` on that window has nothing to
  mis-format today.

## 4 · Verified here that the notes list as unverified

- **A forced 24-hour clock and first weekday survive the composed locale.** With the preferences simulated in a
  volatile defaults domain (nothing written to disk): `current … hourCycle=zeroToTwentyThree … → 16:49`,
  `composed es id=es_CL@fw=sun;hours=h23 … → 16:49`. Without them on this Mac: `composed es → 4:49 p.m.`.
  macOS 15.6.1 only; a real System Settings toggle was not flipped.
- Assigning a locale to a calendar copy left `firstWeekday` at 2 on this Mac.

## 5 · Still unverified

- Everything in §8 of `slice2-calendar.md` (prominent fill, alert on *Grabar reunión*, menu contents,
  `ControlGroup` and keyboard reach in a real transient popover) — unchanged by this review.
- P2-2, P2-3 and all P3 items except 6's timing: read, not exercised.
- Whether `RecordingService.currentSession` changes every second (it would re-render the focus block and the
  list with it) was not checked.
