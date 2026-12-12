# Slice 2 — the popover and the calendar, as built

Implements `notes/slice2-spec.md` on `design/mac-ux` (on top of slice 1, `4dace6d`). Nothing was
committed; the batch owner commits. Every path here is repo-relative.

**§1–§9 describe the first pass and were corrected where the review pass made them false; §10 is the
review pass itself** (what each finding got: fixed, declined, or left to the owner).

The look stays native: system colours, SF text styles, standard buttons, pull-down menus, a segmented
control and a `ControlGroup`. No palette, no custom font, and the one web-style card the calendar had
(`HalleCard` around the next meeting) is gone from it.

## 1 · What changed, per view

### Popover (`Sources/HallE/MenuBar/PopoverRootView.swift`)

Top to bottom it is now: date · sync · gear → **one focus block** → screen control → one divider →
`Día | Semana | Mes` → one row with the period's title and `‹ Hoy ›` → the sync-error banner, if any →
the list → one footer button. (The recording's health lines were a band here in the first pass; since
the review pass they sit inside the focus block, §10.) Compared with `evidence/slice1/popover-day-light-es.png`:

- **Five dividers became one.** The clock under the date is gone (the menu bar shows the time); the
  sync spinner moved beside the date.
- **The same meeting is no longer drawn twice.** Slice 1 showed "Ahora · Atlas · Product review" with
  `Unirse`, then a card with the same title, `Unirse` and `Grabar`, then (in Week/Month) the row with a
  third set. Now the focus block carries the meeting's Join and Record/Stop, and its row in the list
  draws neither (`EventRowView.suppressesActions`).
- **The primary button records the meeting on screen.** Under "Ahora · <meeting>" slice 1 had `Iniciar
  grabación`, which started an *untitled* recording. The block's prominent button is now `Grabar
  reunión`, which calls `Features.current.startRecording(for:)` and nothing else — the calendar path,
  so `RecordingCoordinator`'s consent + audio-source alert still comes first.
- **No bare chevrons.** `Iniciar grabación ⌄` (a one-item menu with an empty label) is a button plus
  `Opciones…`; while a meeting has the prominent button, the ad-hoc recording lives in a labelled
  pull-down, `Otra grabación` (*Grabar sin reunión*, *Opciones de grabación…*). `Grabar pantalla ⌄` is
  `Grabar pantalla` + a labelled `Grabar en…` pull-down (it was `Calidad` in the first pass, §10). Rows end in `⋯` with the menu indicator hidden.
- **One navigator, in all three tabs**, so switching tabs moves nothing: title on the left
  (`Hoy` / `11–17 de dic.` / `Diciembre de 2026`), `‹ Hoy ›` on the right. Slice 1 had none in Day and
  two extra rows in Week/Month (chevrons around a centred title, then a lone "Hoy" link).
- **The Day tab can show other days** (`‹ ›`), and switching tabs keeps the selected day. Entering
  Month used to throw the selection away.
- **Footer**: one button, `Espacio de trabajo`. `Calendario de la cuenta` and `Salir` moved into the
  gear, which is now a menu: *Ajustes…*, *Calendario de la cuenta*, *Salir de Imba-Context*.

The focus block has one state per situation and exactly one prominent control in each
(`PopoverFocusState` in `Sources/HallE/Agenda/CalendarRules.swift`):

| State | When | Prominent | Beside it |
|---|---|---|---|
| signed out (not a state of the block: the popover draws its sign-in view instead) | no valid session | `Iniciar sesión` | `Detener grabación` if recording |
| A idle | no meeting running or within 30 min | `Iniciar grabación` | `Opciones…`; **under** the buttons, one line "Próxima reunión · 6:25 a. m. · título" (time in primary) that opens it |
| B meeting ready | a meeting is running or starts within 30 min | `Grabar reunión` | `Unirse`; `Otra grabación ⌄` |
| C recording it | recording that meeting | `Detener grabación` (red) | `Unirse` |
| D recording something else | recording, and a meeting is running/near | `Detener grabación`, under the recording | that meeting on its own line, with its `Unirse` beside it |
| E recording | recording, nothing near | `Detener grabación` | — |

"The meeting" is always `WorkspaceNavigation.nextMeeting` — the rule the status menu already used.
When the red banner is showing its own prominent Stop (it does whenever the recorder has a notice),
the block's Stop steps back to bordered, so there is still one prominent control.

Two deviations from the spec, both small:

- `Otra grabación` sits at the trailing edge of the same row as `Grabar reunión` / `Unirse` instead of
  on a second row. It is separated by the row's whole width and saves a line in a 620 pt popover.
- The Week title reads `11–17 de dic.`, not `11 – 17 dic`: that is what the system's interval format
  produces for Chilean Spanish, and hand-building the string is how the English leaked in before.

### The row (`Sources/HallE/Agenda/EventRowView.swift`)

- One calendar-colour dot (was up to three); title in body text; semibold when running.
- The meta line is plain secondary text joined by " · ": the project **name** (the raw id was printed
  in a blue pill), `Provisional` / `Rechazada` as words, the location with its pin. No pills.
- Finished meetings today are dimmed, never hidden.
- At most three trailing controls: transcript, Join, `⋯`. The play and open-file icons are gone from
  the row; *Reproducir grabación* was added to the `⋯` menu so playback is still two clicks, and
  *Abrir el archivo de la transcripción* was already there.
- The transcript glyph is neutral; only a failed transcription is red, and it also changes symbol
  (`exclamationmark.bubble`), so the state is not colour alone. Its tooltip said "Copy transcript" on a
  button that opens the panel; it now states the transcript's state.
- Time and text are a real `Button` (was `onTapGesture`) and the actions are its siblings. That is what
  keyboard and VoiceOver reach needs; whether they actually reach it in the popover was not exercised (§8). Its label reads title, start–end, and — when there is a
  recording — "Grabada" and the transcript state, in the app language.
- The inline Stop called `recorder.stop()` directly; it now goes through
  `ScreenRecordingCenter.stopMeetingRecording()` like every other manual Stop (ADR 0011 D3).

### Day (`Sources/HallE/Agenda/AgendaView.swift`)

All-day rows first, then the day in order. The "Todo el día", "Próximas" and "Agenda" headers are
gone ("Todo el día" was printed twice on one row); only **Más temprano** remains, and it now runs in
the order the day happened (it was newest-first). Account meetings merge into the same list by start
time, in the same columns, instead of a separate 110 pt scroll box above it. `DayAgendaRows` is the one
list used by Day, Week and the list under a month grid.

### Month (`Sources/HallE/Agenda/MonthGridView.swift`)

- 4, 5 or 6 rows — only the weeks the month touches. December 2026 Monday-first is 5, so the day's
  list is no longer pushed out by a row of January.
- Today, selected, and today-and-selected are three different drawings: accent numeral inside an
  accent ring; neutral disc; filled accent disc. Slice 1 drew today as a selected box.
- 1 / 2 / 3 neutral dots for 1 / 2 / 3+ meetings (declined ones draw none). The counts are computed
  in one call per render; it is still days × meetings work, the same cost as before the slice.
- Weekday letters in the app language (`L M M J V S D`), in the Mac's week order.
- Each cell reads its date, its count and `Hoy`, and carries the selected trait; the tooltip is
  localized and only attached where there are meetings.
- Under the grid: one line, `Hoy · viernes, 11 de diciembre`, with an always-present
  `Nuevo evento de Google…` button. It used to appear only after a click on the grid.
- A cell outside the month moves the grid to its month.

### Week (popover)

Still a rolling seven days from the selected day. Headers read `Hoy · viernes 11`, `Mañana · sábado
12`, then `Domingo, 13 dic.`; an empty day is one line (`Sin reuniones` at the trailing edge) instead
of a header and a dash. Today is split like in Day (what is left, then *Más temprano*).

### Workspace, Today column (`Sources/HallE/Workspace/WorkspaceRootView.swift`)

One navigator (month title + `‹ Hoy ›`); the day bar under the grid and two dividers are gone, and so
is the card that repeated the meeting the detail column already shows. The open meeting is marked in
the list. The detail column's default meeting uses the popover's rule for today
(`WorkspaceTodayFocus`), so a declined meeting is never the one put forward.

### Screen control (`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift`)

View only: the bare chevron became a labelled `Grabar en…` pull-down of the same size as the record
button. Same two items from `allCases`, nothing remembered, the record button still records Light.
The model, the consent reminder and the system picker are untouched (ADR 0011).

## 2 · Dates follow the app language, the region stays the Mac's

`AppLanguageStore.locale` returned `Locale(identifier: "es")`, which has no region: choosing Spanish by
hand dropped the Mac's 12/24 h habit. It now replaces only the language code of the system locale
(`AppLocale.composed`). On this Mac (`en_CL`) the Spanish UI therefore shows `5:25 a. m.` where slice 1
showed `4:49`. **This is owner question Q1** — it is implemented as the spec proposed, and it is one
line to reverse.

**The change is app-wide, not a calendar change.** Every hosted root takes this locale
(`.environment(\.locale, …)` in the popover, Workspace, Settings and onboarding), and so does every
caller of `AppLanguageStore.shared.locale` — including the transcript Markdown and share paths
(`TranscriptMarkdownMaterializer`, `TranscriptShareActions`, `MeetingNotesView`,
`RecordingCoordinator`), so times written into **files** change format too when the language is set by
hand. With the language on "System" nothing changes. Only `workspace-recordings-light-es` was opened
outside the calendar (dates read `11 de diciembre de 2026`, nothing clipped); the Settings and
onboarding images were regenerated but not looked at.

Formatters fixed (each built a `String` in the Mac's language): popover period titles, month weekday
letters, month cell label and tooltip, row accessibility label, the meeting inspector's date range,
the recording's "Inicio", the recent-recordings labels, and three ranges in the account calendar. All
go through `CalendarFormat` with the app's locale.

From the spec's "optional" list, the six sites under `Agenda/` and `Workspace/` were also fixed — all
display-only strings: the account sync status time, the import picker's recording label, the project
brief's next-meeting date and "Actualizada …", the account transcripts list, and the project sync
status time. **Not fixed**: `Shared/SharedMeetingsView.swift`, `Settings/NotificationsSettingsView.swift`,
`Settings/AccountAgentTokensSection.swift`, `Transcription/AccountShareLinkControls.swift`,
`Google/GoogleEventEditor.swift`, and the notification text in `Notifications/` — outside the files this
slice was scoped to. The four note/export sites the spec says to leave alone were left alone.

## 3 · Clicks, before → after

Counted from the menu-bar icon (the click that opens the popover is click 1).

| Intent | Slice 1 | Now |
|---|---|---|
| See today's meetings | 1 | 1 |
| Join the meeting that is running | 2 | 2 |
| Record the meeting that is running | 2 + the alert, but only from the card in Day (the button under "Ahora" recorded something else) | 2 + the alert, same button in Day, Week and Month |
| Record without a meeting, nothing running | 2 | 2 |
| Record the *next* meeting when it is more than 30 min away (state A) | — | **3 + the alert** (`⋯` on its row → Iniciar grabación) |
| Record without a meeting, while one is running or near | 2 | **3** (`Otra grabación` → `Grabar sin reunión`) |
| Stop | 2 | 2 |
| Tomorrow's meetings | 2 (Semana, then read down) or 3 (Mes + day) | 2 (`›` in Day) |
| Jump to a date this month | 3 (Mes + day) | 3 |
| Back to today | 2, and not offered in Day | 2, in every tab |
| Open a meeting's details | 2 | 2 |
| New Google event on a day | 4 (Mes, day, then the row that appeared) | 3 for today, 4 for another day |
| Play a meeting's recording | 2 (icon on the row) | **3** (`⋯` → Reproducir grabación) |
| Settings | 2 | **3** (gear → Ajustes…) |
| Account calendar / Quit | 2 | **3** (gear menu) |

The "jump" rows assume the tab last used: **the tab persists across openings while the day resets to
today**, so "a date this month" is 2 if Mes was the last tab and 3 otherwise, and tomorrow is 1 from
Semana. Another month is 4 or more, and `›` in Mes lands on the 1st.

The five rows in bold are the cost of the quieter layout. The status item's right-click menu is
unchanged and still reaches Start recording, Settings and Quit in two.

In the Workspace, picking a day in the grid used to close the meeting open beside it; it no longer
does (`WorkspaceViewModel.openDay`).

## 4 · Bugs fixed (spec §5)

1. Day click closed the open meeting → `openDay` sets only the day.
2. The Workspace never synced the month on screen → `.task(id: monthStart)`, skipped under fixtures.
3. Three "next meeting" rules → `nextMeeting` wherever a meeting is offered.
4. Record under "Now" recorded something else → state B.
5. Day tab fixed to today; Month discarded the selection → one selection for the three tabs.
6. "New event" hidden until a grid click → always present.
7. A visited period never re-synced → it syncs again once its last sync is five minutes old
   (`RangeSyncThrottle`; the first pass cleared the set at every opening, which re-synced Week or
   Month each time the popover opened, §10). Day now also syncs a day that is not today.
8. "Earlier today" ran backwards → ascending. The order on screen now comes from `AgendaDayList.make`;
   `TimelineBuilder.todaySections` lost its `.reversed()` too, but no view calls it any more (only its
   tests do).
9. Wrong-language dates; region dropped → §2.
10. Row not keyboard-openable, colour-only transcript state, wrong tooltip verb, raw project id → the row.
11. Second manual Stop path → through the center.

One rule the spec left open, decided here: `PopoverPeriodSelection.anchor` is always inside
`selectedDay`. Day shows that day, Week the seven days starting on it, Month its month. `shiftMonth`
still lands on the 1st (pinned by an existing test).

## 5 · Conventions applied, and where they come from

Sources are the ones the spec lists in its §1; nothing new was fetched for this pass.

- One prominent button per view, distinguished by style; a button that opens a window takes "…";
  a one-item menu is a button; a pull-down never hides the primary action — Apple HIG, *Buttons*,
  *Menus*, *Pull-down buttons*.
- Segmented control for Day / Week / Month — HIG, *Segmented controls*.
- All-day events on top; event colour = calendar colour — Apple Calendar user guide.
- First weekday and 12/24 h follow the system — Itsycal, Dato, Notion Calendar documentation.
- Mini month + list + Join for the next call in a menu-bar calendar — Itsycal, Dato, Fantastical.
- Never colour alone — HIG, *Color*.

**Design choices, not confirmed conventions** (the spec found no page that states them): today as an
accent numeral vs. selected as a neutral circle; 1–3 density dots; computed 4–6 rows; `Hoy` / `Mañana`
labels; `‹ Hoy ›` as a single navigator; dimming past events (a Google Calendar option, not shown for
Apple's apps).

## 6 · Tests

`swift test` → 1149 tests in 121 suites passed after the review pass (1143 before it; slice 1 ended
at 1112). No test was deleted and no expectation that pre-dates slice 2 was changed. `CalendarRulesTests` and `PopoverPeriodSelectionTests` were also run
once with `TZ=Asia/Tokyo` (31 passed), since the rules format in the system time zone.

- **New** `Tests/HallETests/CalendarRulesTests.swift` (28 tests after the review pass, 23 before): the composed locale keeps the region
  and formats like it; month/week/day titles and ranges in `es_CL` and `en_US`; weekday letters by
  language with the calendar's order; grid rows (Dec 2026 Monday-first = 5, Feb 2026 Sunday-first = 4,
  Aug 2026 = 6); dot count; per-day counts; the cell's label; account meetings merged by start time;
  the five focus states and the 30-minute rule; which states silence the focus row; `nextMeeting`
  skipping declined/cancelled/all-day/finished; the Workspace's default meeting; the row's meta line
  and label.
- `PopoverPeriodSelectionTests` + 4: `shiftDay`, selecting a day outside the month, the
  anchor-inside-selected-day rule, and that re-selecting the anchor's day writes nothing. The four
  existing tests pass unedited.
- `TimelineBuilderTests` + 1: two finished meetings come back ascending. The existing test had a
  single finished meeting and could not tell the order.
- `SpanishParityTests` + 2: the focus block's five new strings and the calendar's twelve, in both
  languages. The existing six pinned popover strings are unchanged.
- `ScreenRecordingUITests`: `recordIn` (the menu's label) added to the bilingual list; `qualityMenuAccessibilityLabel`
  stays pinned and is still used.
- `MeetingHeroCardRefreshTests` passes unedited — `MeetingHeroCard` kept its name and its static
  `applyRefreshedReminder`, though it is now the focus block's text rather than a card.
- `UISnapshotRenderTests` + 1 test, `popoverStatesTheFixturesNeverProduce`: `popover-empty`,
  `popover-busy-{day,week,month}`, `popover-month-selected`, `popover-day-other`. They use a render
  seam on `PopoverRootView.init(mode:selection:agenda:)`; the app never passes those arguments. The
  existing recording test also renders `popover-recording-other` (state D) and `popover-recording-only`
  (state E).

## 7 · Evidence

**Superseded by §10: the images were regenerated after the review pass, and what was opened from
that run is listed there.** What follows is the first pass.

`evidence/slice2/` holds the full harness output (164 images; the harness inherits this Mac's region,
`en_CL`, so English reads `11 Dec` and Spanish `a. m.`). The `evidence/` directory is excluded in this
clone's `.git/info/exclude`, so the images have to be force-added to be committed. Looked at, against
`evidence/slice1`:

- `popover-day`, `popover-week`, `popover-month`, `popover-recording`, `workspace-today` in light-es
  and dark-en: no `Dec`, `December`, `AM` or English weekday letters in the Spanish images; one
  `Unirse` and one record/stop control for the focus meeting; no bare chevron; the month's list starts
  right under a five-row grid.
- `popover-empty-light-es`, `popover-busy-day-light-es`, `popover-busy-week-light-es`,
  `popover-month-selected-dark-en`, `popover-day-other-light-es`, `screen-control-start-light-es`,
  `popover-recording-other-light-es`, `popover-recording-only-dark-en`, `workspace-recordings-light-es`.
- The harness was run three times. `popover-month`, `popover-recording` and `workspace-today` in
  light-es and `popover-week` in dark-en were opened from the first run, not the last; the only source
  changes in between were the footer's font, the six optional formatters and the two new recording
  images. `popover-day-light-es` and the others listed were opened from the final run.

## 8 · Not verified

- **Prominent buttons look bordered in every image.** The harness renders in a window that is never
  key, where AppKit draws `.borderedProminent` without its accent fill — `evidence/slice1` shows the
  same for its prominent `Unirse`. The focus block's hierarchy (accent `Grabar reunión`, red `Detener
  grabación`) has therefore **not been seen**, only coded. Four ways of making the harness draw it
  were tried in the review pass and none worked (§10, visual P1-1).
- The alert appearing on `Grabar reunión`, and any menu's contents (gear, `Otra grabación`, `Grabar en…`,
  `⋯`): a snapshot cannot open them. The code path is the unchanged `Features.current.startRecording(for:)`.
- `ControlGroup` inside a real transient `NSPopover`. It renders as one grouped control in the
  offscreen window; that is not the same host.
- Keyboard reach of the rows and of `‹ Hoy ›` in the popover; no keyboard shortcuts were added.
- Whether a user's explicit 24-hour or first-weekday override in System Settings survives
  `Locale.Components`: the code review simulated both preferences on macOS 15.6.1 and they survived;
  no real System Settings toggle was flipped.
- The focus block's states C, D and E have a picture each, but their buttons were not pressed. The
  sync calls are skipped under fixtures. Nothing here was exercised by launching Imba-Context.
- Separately hosted windows (`SharedMeetingsView`, `NewRecordingView`, the ad-hoc name panel) were not
  checked for inheriting the locale, and the spec's optional formatter list was left as it is.

## 9 · For the owner to ratify or reverse

- **Q1** Spanish UI follows the Mac's region (`5:25 a. m.` here, was `4:49`). Implemented.
- **Q2** Record is the prominent button and Join is bordered. Implemented.
- **Q3** Labelled menu (`Grabar en…` since the review pass) instead of going back to a native split button. Implemented.
- **Q4** The blocked `Grabar pantalla` is still shown, disabled, with its one line. Not changed.
- **Q5** Week stays a rolling seven days. Not changed.
- **Q6** `Salir` and `Calendario de la cuenta` are in the gear menu; Settings is one click further.
- **Q7** The Workspace lost the card above the list, and with it the reminder line there (the popover's
  focus block still shows it).
- The empty day still uses the large system "Nada agendado" placeholder; it is loud for a popover and
  was left as it was.

## 10 · Review pass

Two reviews: `notes/slice2-review-visual.md` (FAIL: 2 P1, 11 P2, 9 P3) and
`notes/slice2-review-code.md` (PASS: 3 P2, 14 P3). Each finding was checked against the code and the
images before anything was changed. Line numbers are the tree as left by this pass.

### Fixed

**Visual P1-2 · `Calidad` looked like a setting and started a recording.** The pull-down is titled
`Grabar en…` / `Record in…` and VoiceOver hears "Grabar la pantalla en la calidad que elijas"
(`ScreenRecordingViews.swift:200`, `:205`, `:867`). The items, `allCases`, "nothing remembered" and the
record button are unchanged (ADR 0011). Pinned by `ScreenRecordingUITests.swift:116`.

**Visual P2-1, P2-2 · State A put a meeting's name over a button that records something else, in
the smallest text of the popover.** The line is now *under* the button row, in `.callout`, with the
time in primary (`PopoverRootView.swift:114`, `:168`). It still opens the meeting. Recording that
meeting stays on its row (`⋯`), and §3 now says so.

**Visual P2-3 · State D had two subjects under one row.** `Detener grabación` sits under the
recording; the meeting has its own line with `Unirse` beside it (`PopoverRootView.swift:139`).

**Visual P2-4 · The Workspace offered Join / Record twice.** The row of the meeting the detail column
is showing — the selected one, or the default the column picks by the clock — is marked and draws no
buttons of its own (`WorkspaceRootView.swift:496`, `AgendaView.swift:18`). The inspector keeps Join,
Record and Note.

**Visual P2-5 · Month in state B showed 1.6 list rows — partly fixed.** The cell pitch went from
38 pt to 32 pt (`MonthGridView.swift:66`): 2.6 rows are visible now. **The last one is still cut
mid-glyph by the footer** (`popover-month-*`), which is what the reviewer complained about; only one
more row was gained. The other half of the reviewer's fix (hiding the disabled screen row) is declined
below, and without it the list cannot end on a whole row in this state.

**Visual P2-6 · Tertiary text carried navigation.** An empty day's header in Week is secondary;
`Sin reuniones` is tertiary (`PopoverRootView.swift:367`).

**Visual P2-7 · The selected day was the weakest mark, and today was colour only.** Selected is a
`Color.primary.opacity(0.14)` disc; today is its accent numeral inside an accent ring
(`MonthGridView.swift:70`, `:101`).

**Visual P2-8, code P3-2 · Two prominent buttons with opposite meanings could coexist.** The compact
pair under a row is never prominent (`EventRowView.swift:354`). The inspector's labelled pair is
unchanged — see "Owner decision".

**Visual P2-9 · The pink band split the period title from its list.** In the popover the recording's
health lines sit under the recording line, inside the focus block, with no fill
(`PopoverRootView.swift:206`, `RecordingArtifactViews.swift:15`). The Workspace keeps the band at the
top of its window. The block's Stop still steps back to bordered when the notice row shows its own.

**Visual P2-11 · The same day came in two orders.** Week now splits today exactly like Day and Month:
what is left, then *Más temprano* (`PopoverRootView.swift:345`). The reviewer preferred the opposite
unification (chronological, past rows dimmed in place). The spec prescribes *Más temprano* for today
in Day (`slice2-spec.md` §4.2, item 2) and says nothing about today's order in Week (§4.5), so this
extends the Day rule to Week; a late afternoon would otherwise open on a screen of finished meetings.
One line to flip. Note that the spec's §4.5 asked for the empty day's header in `.tertiary`; visual
P2-6 measured it at 1.9:1 and it is secondary now.

**Code P2-1 · "Hoy" / "Mañana" were wrong on the day Chile's clocks go forward.** `relativeDay`
compares calendar days instead of counting days between two midnights (`CalendarRules.swift:77`).
Test with an explicit `America/Santiago` calendar on 2026-09-06 and on the April change
(`CalendarRulesTests.swift:366`).

**Code P2-2 · The row's VoiceOver label dropped what the row draws.** It now reads "Ahora", the title,
the time, "Cancelada", the project, `Provisional` / `Rechazada`, the place, and the recording state
(`EventRowView.swift:43`, `:121`; test `CalendarRulesTests.swift:422`). Not run with VoiceOver.

**Code P2-3 · A long event held the focus block.** `WorkspaceNavigation.nextMeeting`
(`WorkspaceModels.swift:790`): of the meetings running, the one that started last; a meeting within 30
minutes wins over a running one only if they overlap and the running one has been going for 30 minutes
or more; a timed event longer than 24 hours is never the focus. **This is narrower than the reviewer's
rule on purpose**: taken literally, at 9:31 in a 9:00–10:00 meeting with a 10:00 next, "Grabar reunión"
would have jumped to the 10:00 one. Back-to-back meetings do not overlap, so the one in progress keeps
the focus. Three tests (`CalendarRulesTests.swift:325`, `:340`, `:352`). The status menu and the
Workspace's default meeting use the same function.

**Cheap P3s fixed**

- Code P3-1: range syncs wait five minutes per period instead of re-running at every opening
  (`RangeSyncThrottle`, `CalendarRules.swift:370`; `PopoverRootView.swift:557`;
  `WorkspaceRootView.swift:436`; test `CalendarRulesTests.swift:462`). Bug fix 7 of §4 still holds: a
  period syncs again once its last sync is old.
- Code P3-4: the Workspace's day header resolves "today" with its own clock (`AgendaView.swift:138`,
  `WorkspaceRootView.swift:477`).
- Code P3-5: another day in the Workspace uses `nextMeeting` too (`WorkspaceRootView.swift:35`).
- Code P3-7: only the rows of today's *Más temprano* are dimmed (`AgendaView.swift:79`,
  `EventRowView.swift:73`).
- Code P3-9: the two sheets are given the app locale (`WorkspaceRootView.swift:104`, `:110`).
  Reasoned, not rendered.
- Code P3-11: the segmented control is named "Vista"; no empty tooltip on empty cells; the selected
  cell carries the trait instead of the word; the recording line reads its elapsed time
  (`PopoverRootView.swift:465`, `:216`; `MonthGridView.swift:86`, `:87`).
- Code P3-12: `PopoverFocusState.signedOut` is gone (`CalendarRules.swift:338`); `todaySections` is
  annotated as test-only (`TimelineBuilder.swift:51`).
- Code P3-13: the day list's sort falls through to the id (`CalendarRules.swift:301`).
- Code P3-14: paging the Workspace's month selects its 1st, as the popover does
  (`WorkspaceRootView.swift:445`).
- Visual P3-2: an empty day in the popover is one `.callout` line (`AgendaView.swift:37`).
- Visual P3-3: the header date is secondary `.subheadline`; the period bar holds the one headline
  (`PopoverRootView.swift:75`).
- Visual P3-5 (half): `Otra grabación` is the same size as the buttons beside it
  (`PopoverRootView.swift:198`).
- Visual P3-7 (half): `Nuevo evento de Google…` ends in an ellipsis (`CalendarRules.swift:169`).
- Visual P3-8: declined meetings draw no dot (`CalendarRules.swift:224`); `Hoy` is disabled when the
  view is already on today (`AgendaView.swift:174`, `PopoverRootView.swift:265`,
  `WorkspaceRootView.swift:415`).

### Not fixed — visual P1-1, the primary action is still in no image

Real, and still open. Four ways of making the offscreen window draw a `.borderedProminent` fill were
tried, each rendered and looked at, and none changed the picture: an `NSWindow` subclass answering
`true` to `isKeyWindow` / `isMainWindow`; `.environment(\.controlActiveState, .key)`; posting
`didBecomeKey` / `didBecomeMain` for the window; and `NSApp.isActive` forced to `true` in the test
process. All four were removed again; the limit is written down in the harness
(`UISnapshotRenderTests.swift:157`). Why none worked is **not established**; the likeliest reading is
that `cacheDisplay` does not draw that fill at all. **It needs one real screenshot per state A–E from
the running app**, which this pass could not take (nothing was launched). Until then "one prominent
control per state" is coded and unseen, and this P1 is open.

### Declined

- **Visual P2-10** (hide the disabled `Grabar pantalla` row while idle). ADR 0011 says the action is
  visible but disabled with one line of explanation, and ADR 0011 stays as is. Owner question Q4.
- **Visual P3-1** (`⋯` in secondary). Tried: a borderless `Menu` ignores `foregroundStyle` on itself
  and on its label, and the image did not change. Not worth a custom control.
- **Visual P3-4** (Week header formats). `Domingo, 13 dic.` is what the system gives for `es_CL`;
  hand-building `domingo 13 dic` is how English leaked into the Spanish UI before.
- **Visual P3-5** (other half: the sync button has a bezel, the gear has none). `SyncHealthButton` is
  shared with the Workspace toolbar.
- **Visual P3-6** (the elapsed `15:37` reads as a clock time). It sits on the recording line beside
  the red dot, in secondary; left as is.
- **Visual P3-7** (other half: the footer and `Nuevo evento…` read as captions). They are standard
  borderless buttons.
- **Visual P3-8** (other half: all-day events count as dots). A day holding only an offsite should
  not look empty.
- **Visual P3-9** (declined and finished rows look alike). The word `Rechazada` carries it, so it is
  not colour alone; a second treatment would be a third grey.
- **Code P3-3** (the silenced focus row loses the one-click Note). Note is in the row's `⋯` and in the
  Workspace inspector.
- **Code P3-6** (month counts in one pass). Same cost as before the slice; the note that claimed
  "counted once" is corrected in §1.
- **Code P3-8** (ten formatters outside the calendar: notifications, Settings, share links, shared
  meetings, the event editor). Outside this slice's files.
- **Code P3-10** (ad-hoc titles use `es_ES` and `HH:mm`). The title is stored with the recording;
  changing how it is written is not a display fix.
- Pre-existing, outside the slice: `lastSyncError` is cleared by the sync that set it
  (`SyncCoordinator.swift:85`, `AppState.swift:202`). Not touched.

### Owner decision

- **Q2, extended.** The popover makes Record prominent. The Workspace inspector still draws Join
  prominent and Record with a red border (`MeetingActionButtons`, not compact). Making them agree
  means extending Q2 to a second surface before it is ratified.
- **Q3.** `Grabar en…` keeps the separate labelled menu; a native split button is still the alternative.
- **Q4.** The disabled screen row stays (visual P2-10).
- **Week order** (visual P2-11): split like Day, or chronological with dimmed past rows.
- **`nextMeeting`**: the overlap rule above, and that a timed event longer than a day is never the focus.
- Q1, Q5, Q6 and Q7 are as in §9.

### Verification of this pass

Run on the final tree, after the last source edit (a comment in the harness):

- `swift build --scratch-path …/.build-macux -j 4` → `Build complete! (1.05s)` (10.16 s on the run
  before, which compiled the last change to `Sources/`).
- `swift test --scratch-path …/.build-macux -j 4`, **five runs, three green and two red**:
  - before the comment edit: `✔ Test run with 1149 tests in 121 suites passed after 3.956 seconds.`
  - after it, in order: `✘ … failed after 16.494 seconds with 4 issues.`, `✘ … failed after 22.728
    seconds with 2 issues.`, `✔ … passed after 19.706 seconds.`, `✔ … passed after 15.077 seconds.`
  - Every failure is in one suite this slice does not touch, "Screen recording · a clip is filed
    against the folder it was written into" (`ScreenRecordingLifecycleTests.swift:279`, `:280`, `:312`,
    `:360`). It passes alone (`--filter ScreenRecordingLifecycleTests` → `✔ Test run with 18 tests in 5
    suites passed after 0.063 seconds.`). The Mac's load average was 35 during those runs (other
    agents' builds), and the suite took 12–13 s instead of milliseconds. Read as a timing flake under
    load, **not proven**: the owner should re-run on a quiet machine.
- `TZ=Pacific/Auckland` and `TZ=America/Santiago swift test … --filter "CalendarRules|PopoverPeriodSelection"`
  → `✔ Test run with 36 tests in 2 suites passed` in both.
- `HALLE_UI_SNAPSHOT_DIR=…/evidence/slice2 swift test … --filter UISnapshotRender` →
  `✔ Test run with 8 tests in 1 suite passed after 218.259 seconds.` 164 images, every one newer than
  the last edit to any Swift file.
- `git diff --numstat -- Tests`: 209 insertions, 0 deletions in the tracked test files.

Opened from that last run, all sixteen: `popover-day`, `popover-week`, `popover-month`,
`popover-recording` and `workspace-today` in light-es and dark-en; `popover-busy-day-light-es`;
`popover-busy-week-light-es`; `popover-empty-light-es`; `popover-recording-other-light-es`;
`popover-month-selected-dark-en`; `screen-control-start-light-es`.

Seen: the next-meeting line under the buttons with the time in primary; Stop under the recording and
Join beside the meeting in state D; the health lines under the recording line and no band above the
list; a ring on today and a visible disc on the selected day (dark; light was seen in the run
before); 2.6 list rows under the grid in state B, the last one cut; `Hoy` disabled on today; no icon
pair on the Workspace row the inspector shows, and that row marked; `Grabar en…`; today split around
*Más temprano* in Week; no `Dec`, `AM` or English weekday letters in the Spanish images.

Still not verified:

- Everything in §8 except the locale override; the prominent fills (above).
- A recording **with a notice**: the notice row's own red Stop and the block's Stop (which steps back
  to bordered) are now one line apart, and no image shows that state. Nor the padding of the notice
  row and of the screen-recording row inside the block.
- Paging the Workspace's month: it now moves the selected day, and with it the detail column's
  default meeting. No test, no image.
- The midnight fix of the Workspace header (code P3-4); the two sheets' locale; the sync throttle
  against a real sync; VoiceOver; any menu's contents.
- `audit/noise-and-hierarchy.md` was read only in its popover section (§1), and `audit/calendar.md`
  Part C only in C.1–C.7.
- Nothing was exercised by launching Imba-Context.

## 11 · Batch owner's verification

- `swift test -j 4` on the final tree, four full runs: three passed (1149 tests in 121
  suites), one failed with 4 issues, all in `ScreenRecordingLifecycleTests`
  ("a clip is filed against the folder it was written into"). Machine load average was
  12–26 from other work. The engine's first-frame wait and the rig's stub (a scheduled
  `onStopped` racing a 2 s wall-clock wait) are the same as before slice 2, and slice 2
  did not touch the engine. Read as a timing flake under load; not proven. Re-run on a
  quiet machine before any release.
- Images opened by the batch owner: popover day/month/recording (light-es), week
  (dark-en), workspace today (light-es).
- Only the images named in these notes are committed.

## 12 · Owner decisions applied (2026-12-11)

- **Record meeting is one click.** The "Record this meeting?" alert is removed; a
  calendar meeting records with the default source. *Record microphone only* is an
  explicit item in the row's menu. The reminder "Tell everyone you are recording." sits
  under the running recording in the popover. `PRIVACY.md` still says a recording
  begins after the person "confirms the recording notice": that sentence is now wrong
  and needs the owner's edit.
- **24-hour clock** in every language (`AppLocale`), whatever the Mac's region.
- **Month list no longer looks cut**: the popover lists fade out over their last
  points instead of ending hard against the footer.
- **Test rig**: `ScreenRecordingLifecycleTests` used a 2 s wall-clock first-frame
  deadline that a starved main actor could lose; it is 60 s now (every case ends the
  wait by an event). Four consecutive full runs passed under a load average above 40.
- Rolling 7-day week and the "Record in…" quality menu were confirmed as they are.
