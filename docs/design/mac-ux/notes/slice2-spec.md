# Slice 2 — spec: the popover and the calendar (Day / Week / Month)

Read-only pass on `design/mac-ux` at `4dace6d`. Nothing under `Sources/` or `Tests/` was edited; **no build,
test or snapshot run was made for this spec**. Line numbers were re-derived on this tree (`audit/calendar.md`
predates slice 1: its numbers are stale and three of its proposals are superseded, see §6). Images opened:
`evidence/slice1/popover-{day,week,month}-light-es.png`, `popover-{day,week,month}-dark-en.png`,
`popover-recording-light-es.png`, `workspace-today-{light-es,dark-en}.png`,
`evidence/before/screen-control-start-light-en.png`.

## 0. What the slice-1 images show

- **Same meeting twice**: "Ahora · Atlas · Product review" + `Unirse`, then a card with the same title +
  `Unirse` + `Grabar`; while recording, two `Unirse` and two Stops. And the `Iniciar grabación` under "Ahora"
  starts an untitled ad-hoc recording, not that meeting (`PopoverRootView.swift:188`).
- **Bare chevrons**: `⌄` beside `Iniciar grabación` (`PopoverRootView.swift:189-198`, `Menu` with an `EmptyView()`
  label) and `Grabar pantalla` (`ScreenRecordingViews.swift:857-873`); rows end in `⊙⌄` (`EventRowView.swift:209-210`).
- **English in the Spanish UI**: `11 Dec – 17 Dec`, `December 2026`, `M T W T F S S`, `11 Dec 2026 at 4:49 AM`.
- **Chrome**: three navigation rows in Week/Month, two stacked navigators in the workspace, "Todo el día" twice
  on one row, a clock under the date, a sixth empty week row, today drawn as a "selected" box.

## 1. Conventions researched

| Convention | Source | Status |
|---|---|---|
| One prominent button for the most likely action ("one or two per view"); distinguish by style, not size; a button that opens another view takes "…" | <https://developer.apple.com/design/human-interface-guidelines/buttons.md>, <https://developer.apple.com/design/human-interface-guidelines/menus.md> | confirmed |
| Pull-down = commands related to the button; never hide the primary action in it; "only one or two items → consider buttons". Pop-up = exclusive options with a default | <https://developer.apple.com/design/human-interface-guidelines/pull-down-buttons.md>, <https://developer.apple.com/design/human-interface-guidelines/pop-up-buttons.md> | confirmed |
| Segmented control: related choices affecting a view, equal widths, nouns (HIG pictures Calendar's Day/Week/Month/Year) | <https://developer.apple.com/design/human-interface-guidelines/segmented-controls.md> | confirmed; popovers not addressed |
| Popover: few related tasks, no warnings; 10 pt is the macOS minimum (Footnote/Caption 1/2 all 10 pt); never colour alone; ⌘T / ⌘←→ / ⌘1–4 in Apple Calendar | <https://developer.apple.com/design/human-interface-guidelines/popovers.md>, <https://developer.apple.com/design/human-interface-guidelines/typography.md>, <https://developer.apple.com/design/human-interface-guidelines/color.md>, <https://support.apple.com/guide/calendar/keyboard-shortcuts-ical002/mac> | read in `audit/calendar.md` Part B, not re-fetched |
| Apple Calendar: all-day section on top; event colour = calendar colour; declined hidden by default | <https://support.apple.com/guide/calendar/change-calendar-view-icl1018/mac>, <https://support.apple.com/guide/calendar/symbols-used-in-calendar-symbls/mac> | confirmed |
| First weekday and 12/24 h follow the system setting | Itsycal <https://mowglii.com/itsycal/help>, Dato <https://sindresorhus.com/dato>, Notion Calendar <https://www.notion.com/help/notion-calendar-settings> | confirmed |
| Menu-bar calendar = mini month + upcoming-events list + Join for the next call; Space = today, arrows navigate | Itsycal, Dato (same URLs); Fantastical <https://flexibits.com/fantastical/help/calendar-views> | confirmed |
| Past events dimmed | Google Calendar option, third-party write-up only <https://zapier.com/blog/google-calendar-settings-for-productivity> | Apple / Fantastical / Notion **unconfirmed** |
| Today vs selected styling; event dots and their density; 5 vs 6 rows; now line; Today/Tomorrow labels; `‹ Today ›` as one navigator; conflict display; Notification Center widget; Cron layout | no fetched page states them (Apple pages: "not stated"; Fantastical mini-window page: 404) | **unconfirmed** — §3–§4 are design choices here |

## 2. Locale: measured, then the rule

Measured with a throwaway Foundation script on this Mac (macOS 15.6.1, system `en_CL`, `firstWeekday` 2):

- `Locale(identifier: "es")` — what `Localization.swift:36-42` returns — formats `11:40`; `es_CL` → `11:40 a.m.`;
  `en_CL` → `11:40 AM`. Choosing Spanish therefore switches this Mac to 24-hour times today (`4:49` in the ES
  images, `4:49 AM` in the EN ones).
- Setting a calendar's `locale` **moves** `firstWeekday` (`Calendar.current` 2 → 1 after `locale = en_US`).
- Replacing `languageComponents` wholesale drops the region (`es_CL` + en → `en`); replacing only the
  language code keeps it (`es_CL`→`en_CL`, `en_CL`→`es_CL`) and leaves `firstWeekday` unchanged.
- `(a..<b).formatted(.interval.day().month(.abbreviated).locale(l))` → `11 – 17 dic` / `Dec 11 – 17`.
- **Unverified**: whether a user's explicit 24-hour or first-weekday override survives `Locale.Components`.

```swift
// Sources/HallE/Support/Localization.swift — body of `var locale` (:36-42)
case .system: .autoupdatingCurrent
case .english, .spanish:
    var c = Locale.Components(locale: .autoupdatingCurrent)
    c.languageComponents.languageCode = Locale.LanguageCode(language.rawValue)
    c.languageComponents.script = nil
    if c.languageComponents.region == nil { c.languageComponents.region = Locale.autoupdatingCurrent.region }
    return Locale(components: c)
```

Date maths and week order stay on `Calendar.current`. Weekday symbols come from a copy
(`var s = Calendar.current; s.locale = AppLanguageStore.shared.locale`), indexed by `Calendar.current.firstWeekday`.
Consequence for the owner (Q1): on this Mac the Spanish UI goes from `4:49` to `4:49 a. m.`

### 2.1 Formatters that ignore the app language

`Text(date, format:/style:)` under a hosted root (`PopoverRootView.swift:151`, `WorkspaceRootView.swift:81`,
`SettingsView.swift:61`, `OnboardingView.swift:81`) already follows the language (proof: "Viernes, 11 de
diciembre"). The lines below build a `String` or read `Calendar.current`, so they render in the system
language. Method: grep over `Sources/HallE` (minus the three protected capture files), keeping hits with no
`locale` within two lines. The four `Text(date, style:)` hits outside the calendar files are all inside the
workspace tree; whether sheets and the separately hosted windows (`SharedMeetingsView`, `NewRecordingView`,
`AdHocNamePanelController`, none of which sets `\.locale`) inherit it was **not checked**.

**Fix in this slice** (add `.locale(AppLanguageStore.shared.locale)` or use `Text(_, format:)`):

| file:line | Draws |
|---|---|
| `MenuBar/PopoverRootView.swift:378`, `:381` | "December 2026"; "11 Dec – 17 Dec" (use the `.interval` style) |
| `Agenda/MonthGridView.swift:26`, `:89`, `:90` | weekday letters; cell a11y label; English-only tooltip `"\(n) meeting(s)"` |
| `Agenda/EventRowView.swift:70` | row a11y label |
| `Workspace/WorkspaceDetailViews.swift:66`, `:267` | inspector "11 Dec 2026 at 4:49 AM – 5:29 AM"; recording "Started" |
| `Workspace/WorkspaceRootView.swift:471` | recent-recording labels |
| `Agenda/AccountAgendaView.swift:159`, `:240`, `:265` | account-calendar ranges (`start.formatted() + " — " + …`) |

**Same fix, other surfaces (listed, optional here):** `Agenda/AccountAgendaModel.swift:1089`,
`Agenda/AccountTranscriptImport.swift:126`, `Workspace/ProjectIntelligenceViews.swift:61`, `:406`,
`Workspace/AccountTranscriptsView.swift:46`, `Workspace/ProjectSyncStatusView.swift:62`,
`Shared/SharedMeetingsView.swift:285`, `:350`, `Settings/NotificationsSettingsView.swift:75`, `:188`,
`Settings/AccountAgentTokensSection.swift:139`, `Transcription/AccountShareLinkControls.swift:127`,
`Google/GoogleEventEditor.swift:208-212`; notification text: `Notifications/NotificationPlanner.swift:187`,
`Notifications/NotificationScheduler.swift:468`, `:569`. Written into notes/exports, matched by grep and **not
opened** — leave alone: `Workspace/ProjectIntelligenceService.swift:138`,
`Workspace/ProjectKnowledgeContextBuilder.swift:54`, `Recording/MeetingNotesStore.swift:40`,
`Transcription/TranscriptShareFormatter.swift:249`.

Right language, region-less until the rule above lands: `AgendaView.swift:136-137`, `:199-200`;
`WorkspaceRootView.swift:346-347`, `:541-542`, `:939-940`; `WorkspaceDetailViews.swift:39-40`.

## 3. Popover (460×620), top to bottom

```
header      Text(today: weekday, day, month).font(.headline)          [SyncHealthButton]  [gear Menu]
focus       ONE block, one prominent control                           (§3.1)
screen      ScreenRecordingControl()                                   (§3.3)
Divider                                                                (the only one: today's :140)
navigator   Picker(.segmented  Día | Semana | Mes)
            Text(periodTitle).font(.headline)      Spacer      ControlGroup { ‹   Hoy   › }
banners     syncError, RecordingPromptBanner()                         (unchanged)
content     Day | Week | Month                                         (§4)
footer      trailing Button("Espacio de trabajo")
```

Removed: the clock line (`:55-58`; the syncing spinner moves beside the sync button); dividers `:138`, `:142`,
`:147`, `:313`; the "Hoy"-only row (`:245-248`); footer "Calendario de la cuenta" and "Salir"
(`:366-370`), which move into the gear — a `Menu` labelled `gearshape`: Settings…, Account calendar, Quit Imba-Context.

### 3.1 Focus block — one primary action per state

`focus = WorkspaceNavigation.nextMeeting(in: appState.agenda, now:)` (`WorkspaceModels.swift:772`), the only
rule for "the meeting that matters". `near` = starts in under 30 min (threshold of `EventRowView.swift:38`).

| State | Text | Prominent (exactly one) | Secondary | Ad-hoc recording |
|---|---|---|---|---|
| Signed out | — | `Iniciar sesión` | `Detener grabación` if recording | as today (`:126-131`) |
| A. No focus, or not `near` | one `.caption` line "Próxima reunión · 15:00 · Title" — "mañana 9:00" / the date when not today (opens it) | `Iniciar grabación` → `WorkspaceNavigation.startRecording()` | `Opciones…` `.bordered` button → `showRecordingOptions()` | is the primary |
| B. Focus now/`near`, idle | `Ahora` / "Comienza en 12 min"; title `.title3` semibold; `4:49 – 5:29 · Atlas` `.callout` secondary; reminder line | `Grabar reunión` → `Features.current.startRecording(for: focus)` — **the consent + source alert stays** | `Unirse` `.bordered` (`video.fill`), if `meetingURL` is valid | separate second row: one small `.bordered` pull-down `Menu("Otra grabación")`: `Grabar sin reunión`, `Opciones de grabación…` |
| C. Recording `focus` | red `record.circle.fill`, title, elapsed | `Detener grabación` (`.tint(.red)`) → `ScreenRecordingCenter.stopMeetingRecording()` | `Unirse` `.bordered` | hidden |
| D. Recording something else, focus now/`near` | recording line; meeting as caption + title | `Detener grabación` | `Unirse` `.bordered` | hidden; no `Grabar reunión` |
| E. Recording, no near focus | recording line | `Detener grabación` | — | hidden |

- **Record outranks Join** (slice 1 §8); Join stays one click. This demotes today's prominent Join (`:85`) — Q2.
- The block's text area is a plain `Button` → `openMeeting` (`:165-168`). Regular control size; delete
  `.font(.caption)` on the row (`:201`).
- New copy, en / es: `Record meeting` / `Grabar reunión`; `Other recording` / `Otra grabación`;
  `Record without a meeting` / `Grabar sin reunión`; `Options…` / `Opciones…`. Existing `PopoverQuickActionCopy`
  constants stay (pinned by `SpanishParityTests.swift:370-395`, `RecordingQuickStartTests.swift:189-202`).
- Build it from `MeetingHeroCard` (`AgendaView.swift:116-207`): drop `HalleCard` (fill + stroke, a web-style
  card), add the end time (`:150` shows only the start), keep `reminderLine`, `relativeText` and the static
  `applyRefreshedReminder` so `MeetingHeroCardRefreshTests` passes unedited. Delete `PopoverNextMeetingRow`
  (`:64-92`); `AgendaView.showsHero` / `heroEvent` (`:7`, `:16-19`) become dead once both hosts pass `false`.

### 3.2 No second copy of the focus meeting's buttons

- Popover passes `showsHero: false` (`PopoverRootView.swift:266`). Not sufficient alone: the "now" row still
  draws inline `MeetingActionButtons` via `active || soon` (`EventRowView.swift:46-49`, visible in
  `popover-week-*`). Add `var suppressesActions = false` to `EventRowView`; the popover sets it on the row whose
  `dedupKey == focus.dedupKey`, in all three modes, **only in states B–D** (in A the row keeps its Join icon —
  otherwise the next meeting would have no Join anywhere). Such a row keeps its "now" bar, and draws neither inline
  buttons nor the trailing Join icon (`:164-167`).
- One Stop path: `EventRowView.swift:264` calls `recorder.stop()`; `ScreenRecordingViews.swift:19` names
  `stopMeetingRecording` "the ONLY manual Stop path". Use the helper. (It only forwards to
  `RecordingService.stop(reason:)` today, `:692-694`: consistency, not a known data-loss bug.)
- `RecordingPromptBanner` has its own red prominent Stop (`RecordingArtifactViews.swift:60-65`), not visible in
  `popover-recording-light-es.png`; its condition was **not read**. If both can show, the block's Stop turns `.bordered`.

### 3.3 Paired controls are one native control

- `Iniciar grabación` + chevron (`:188-198`) is a one-item menu → the `Opciones…` button (A) or the labelled
  `Otra grabación` menu (B). No `Menu` with an `EmptyView()` label anywhere.
- Screen quality (`ScreenRecordingViews.swift:840-873`): slice 1 removed the native split button on purpose
  (it rendered correctly — `evidence/before/screen-control-start-light-en.png` — but a press on its disclosure
  half recorded nothing). Keep the plain record button; replace the chevron with a **labelled** small
  `.menuStyle(.button)` pull-down, new copy `Quality` / `Calidad`, same two items from `allCases`, nothing
  remembered (ADR 0011 D4). Going back to the split control is Q3.
- Row overflow (`EventRowView.swift:209-210`): `.menuIndicator(.hidden)`, full opacity.

### 3.4 One navigator for all three modes

- `ControlGroup { ‹ ; "Hoy" ; › }` (rendering in a popover **unverified**; fallback: an `HStack` of three
  `.bordered` small buttons) trailing, title leading, present in Day too (no layout jump; Day can show
  another day — today `:266` always renders today).
- Titles: Day → `Hoy` / `Mañana` / `Ayer`, else `viernes, 11 de diciembre`; Week → `11 – 17 dic`; Month →
  `diciembre de 2026`. New strings: `Tomorrow` / `Mañana`, `Yesterday` / `Ayer`.
- `PopoverPeriodSelection`: add `shiftDay(_:)`. Switching tabs keeps `selectedDay`; delete the forced
  `goToToday()` on entering Month (`:153-157`). Opening the popover still resets to today (`:160-162`).
  `shiftMonth` keeps landing on the 1st (pinned, `PopoverPeriodSelectionTests.swift:31-42`). Clicking an
  out-of-month cell also moves `anchor`.
- Clear `syncedPeriods` (`:106`, `:395-402`) on `.hallePopoverWillShow`.

## 4. Day, Week, Month

### 4.1 The row (`EventRowView`), shared

- **Time column**: fixed width, right-aligned, monospaced digits; start `.callout`, end `.caption` secondary
  below (as `:88-97`). All-day rows print `Todo el día` there, once.
- **One** 8 pt calendar-colour dot (`:101-103` draws up to three): source `colorHex` → `CalendarSource.colorHex`
  → `.secondary`. Title `.body`; semibold when now.
- **Meta line is plain `.caption` secondary text** joined by " · ": project *name* via
  `AliasStore.shared.projectName(for:)` (`:114` prints the raw id in a pill), location (keep the
  `mappin.and.ellipse` glyph), `Provisional` / `Rechazada` as words. No `HalleStatusBadge` pills in rows.
- **Now**: 3 pt accent bar + `accentColor.opacity(0.09)` (unchanged, `:61-65`). **Past** (today, `endTs <= now`):
  time and title `.secondary`, never hidden. **Selected** (workspace, new `isSelected`):
  `Color(nsColor: .unemphasizedSelectedContentBackgroundColor)`.
- **At most three trailing controls**: transcript glyph (labelled; tone only when failed; fix the tooltip verb
  at `:242`), Join icon (unsuppressed rows with a link), `ellipsis.circle` menu. Remove the play and
  open-file icon buttons (`:132-140`, `:151-162`); both already live in the menu / panel.
- **Open target**: time + text become a `.plain` `Button` (today `onTapGesture`, `:66-67`); actions stay
  siblings. Localized a11y label: title, start–end, recorded / transcript state.

### 4.2 Day (`AgendaView`)

1. All-day rows first, **no** "Todo el día" header (`:43`, `:75-80`).
2. Today: upcoming rows with **no** "Próximas" header; then `Más temprano` (`.subheadline` semibold, secondary)
   and past rows, dimmed, **ascending** — drop `.reversed()` at `TimelineBuilder.swift:51`.
3. Another day: one chronological list, no "Agenda" header (`:49`).
4. Account meetings (`:41`, `:59-73`; popover `:261-264`, `:345-359`) merge into the timed list by start time,
   same time column, their glyph in the dot's place. Delete the popover's 110 pt scroll box.
5. 2 pt between rows, 12 pt before `Más temprano`, no dividers. Empty state as today (`:23-36`).

### 4.3 Month (`MonthGridView`)

- **Rows** = `ceil((leadingOffset + daysInMonth) / 7)` (today always 42 cells, `:22`). December 2026,
  Monday-first: 1 + 31 → **5 rows**; February 2026, Sunday-first → 4.
- Weekday header `.caption` secondary, symbols per §2.
- **Cell**: number `.callout.monospacedDigit()` on a 28 pt circle, fixed 6 pt dot row below. No stroke (`:83-86`).
  - today, not selected → number `Color.accentColor`, semibold, no fill;
  - selected, not today → circle `Color(nsColor: .unemphasizedSelectedContentBackgroundColor)`;
  - today and selected → circle `Color.accentColor`, number `Color(nsColor: .alternateSelectedControlTextColor)`;
  - outside the month → `.tertiary`, still clickable.
- **Dots**: 1 / 2 / 3 dots of 4 pt for 1 / 2 / 3+ items, `Color.secondary` (accent is reserved for today).
  Counts computed once per month (`count(_:)` filters the agenda per cell, `:31-38`).
- A11y label: localized date + "3 reuniones" + `Hoy` / `Seleccionado`; tooltip = localized count, none at zero.
  New strings: `1 meeting` / `1 reunión`, `%d meetings` / `%d reuniones`, `Selected` / `Seleccionado`.

### 4.4 Under the grid (popover Month and workspace)

No `Divider` (`PopoverRootView.swift:313`). One line: `Hoy · viernes, 11 de diciembre` in `.subheadline`
semibold, `Spacer`, an always-present `.borderless` `calendar.badge.plus` button labelled
`Nuevo evento de Google` (today the row appears only after a grid click: `:323`; `WorkspaceRootView.swift:483-485`).
Then §4.2's list for that day.

### 4.5 Week (popover)

- Stays a **rolling 7 days from the anchor** (`:115-118`) under the same tab label (Q5).
- Day header `.subheadline` semibold: `Hoy · viernes 11`, `Mañana · sábado 12`, then `domingo 13 dic`; today's
  in `Color.accentColor`, the rest `.secondary`.
- An empty day is one line: header in `.tertiary`, `Sin reuniones` trailing. Delete `Text("—")` (`:293`).
- Rows per §4.1, all-day first, account meetings merged, 14 pt between days, no dividers.

### 4.6 Workspace Today column (`WorkspaceRootView.swift:410-491`)

- One navigator: month title `.headline` leading + the same `ControlGroup { ‹ Hoy › }`. Delete `AgendaDayBar`
  (`:319-354`, used `:479`) and the dividers (`:436`, `:480`); the §4.4 line names the selected day.
- `showsHero: false` (`:482`): the card repeats, with its own Join/Record, the meeting the detail column
  already shows. The "now" row keeps its inline actions here.
- The detail column's default meeting (`:11-17`) uses `WorkspaceNavigation.nextMeeting` for today.

## 5. Bugs that must be fixed

| # | Bug | Where | Fix |
|---|---|---|---|
| 1 | Clicking a day closes the open meeting | `WorkspaceRootView.swift:432` → `openToday(date:)` sets `selection = nil` (`WorkspaceModels.swift:525-530`) | new `openDay(_:)` that sets only `agendaDay`; `openToday` unchanged for other callers |
| 2 | Workspace never syncs the month shown | `shiftMonth` `WorkspaceRootView.swift:451-454`; only a one-day sync at `:444-448` | `.task(id: monthStart)` → `SyncCoordinator.shared.syncRange`, skipped under `DebugFixtures.isActive` |
| 3 | Three "next meeting" rules | `PopoverRootView.swift:71` vs `AgendaView.swift:16-19` and `WorkspaceRootView.swift:11-17` (`TimelineBuilder.swift:72-73`: today only, declined included) | `nextMeeting` wherever a meeting is *offered* (§3.1, §4.6) |
| 4 | Record under "Now" records something else | `PopoverRootView.swift:188` | §3.1 B |
| 5 | Day tab is today only; entering Month discards the selection | `:266`, `:153-157` | §3.4 |
| 6 | "New event" hidden until a grid click | `:323`; `WorkspaceRootView.swift:440-443`, `:483-485` | §4.4; delete `eventActionDay` / `actionDay` |
| 7 | A visited period never re-syncs | `PopoverRootView.swift:106`, `:395-402` | §3.4 |
| 8 | "Earlier today" runs backwards | `TimelineBuilder.swift:51` | §4.2 |
| 9 | Wrong-language dates; region dropped | §2.1; `Localization.swift:36-42` | §2 |
| 10 | Row not keyboard-openable; colour-only transcript state; wrong tooltip verb; raw project id | `EventRowView.swift:66-70`, `:148`, `:242`, `:114` | §4.1 |
| 11 | Second manual Stop path | `EventRowView.swift:264` | §3.2 |

Already fixed in slice 1: the "…" menu's Start recording is disabled while recording (`EventRowView.swift:207-208`).

## 6. What NOT to change; owner questions

- The task's hard rules stand (calendar record path and its alert, ADR 0011, protected files, native look).
  From `audit/calendar.md`, C.4 "Record starts with the default source", C.2 "record row unchanged" and C.6's
  locale week are **not** taken; its finding 1 is already fixed.
- `TimelineBuilder.build` / `covers` / `periodInterval` / `daySummaries` semantics; declined meetings stay in
  lists; 460×620 `.transient`; the right-click menu, `MeetingArtifactPanel`, the "…" menu's items,
  `RecordingPromptBanner`, `SyncHealthButton`, the workspace toolbar, the account-calendar sheet's layout.
- Later slices: time grid, overlap/conflict display, week numbers, popover keyboard shortcuts (key handling in
  a `.transient` `NSPopover` is unverified).

Owner questions: **Q1** adopt §2 (Spanish UI follows the Mac's region: `4:49 a. m.` here) or keep `4:49`?
**Q2** Record prominent and Join bordered, or the reverse? **Q3** labelled `Calidad` menu, or the native split
button with its slice-1 risk? **Q4** hide the blocked `Grabar pantalla` until a meeting is recording?
**Q5** Week Mon–Sun vs rolling 7 days — left as it is today. **Q6** `Salir` / `Calendario de la cuenta` into
the gear menu? **Q7** the workspace loses the hero card and its reminder line — acceptable?

## 7. Verification the implementer owes

- Tests: `PopoverPeriodSelectionTests` (+ `shiftDay`), `TimelineBuilderTests` (+ two past items ascending),
  `SpanishParityTests` / `RecordingQuickStartTests` (new copy, both languages), `MeetingHeroCardRefreshTests`
  unedited. New pure tests: month rows (Dec 2026 Monday-first = 5, Feb 2026 Sunday-first = 4); composed locale
  keeps the region (`es_CL` + en → `en_CL`); focus state for the six rows of §3.1.
- Snapshots vs `evidence/slice1`: in `*-es` no `Dec`, `December`, `AM` or English weekday letters; one `Unirse`
  and one record/stop control for the focus meeting; no bare `⌄`; month list not cut by a sixth row. The harness
  inherits the machine's region (`en_CL` here) — state it with the evidence.
- Not provable by snapshot: the alert appearing on `Grabar reunión`, menu contents, keyboard reach of rows.
