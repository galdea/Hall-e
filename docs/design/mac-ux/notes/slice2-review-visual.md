# Slice 2 — adversarial visual + UX review

Read-only review of the uncommitted slice-2 tree on `design/mac-ux` (HEAD = slice 1). Nothing under
`Sources/` or `Tests/` was edited; this file is the only thing written.

**Verdict: FAIL.** Two P1, eleven P2, nine P3. The slice is a clear improvement over slice 1 (the
duplicate card, the bare chevrons, the English dates, the sixth week row and the three navigator rows
are all really gone), but the thing it exists for — "one primary action, obvious in two seconds" — is
not shown by any image, and a new control (`Calidad`) looks like a setting and acts like a command.

## 0 · What was and was not done

- **No build, no test, no harness run.** The evidence PNGs (05:44–05:45) are newer than every modified
  source file (latest 05:43:23), so they were taken as the current tree's output. That is a timestamp
  argument, not a re-render.
- **Opened and looked at, slice 2** — light-es and dark-en of every one of: `popover-day`, `-week`,
  `-month`, `-month-selected`, `-busy-day`, `-busy-week`, `-busy-month`, `-empty`, `-day-other`,
  `-recording`, `-recording-other`, `-recording-only`, `workspace-today`, `workspace-recordings`,
  `screen-control-start`. Spot checks: `popover-busy-week-dark-es`, `popover-recording-other-dark-es`,
  `popover-month-selected-light-en`, `workspace-today-light-en`.
- **Opened, slice 1** — `popover-day`, `-week`, `-month`, `-recording`, `workspace-today`,
  `workspace-recordings`, `screen-control-start` in light-es; `popover-day`, `-month`,
  `workspace-today` in dark-en. **Not opened**: slice-1 `popover-week-dark-en`,
  `popover-recording-dark-en`, `workspace-recordings-dark-en`, `screen-control-start-dark-en`, and
  every slice-2 light-en / dark-es image not listed above.
- **Measured** with a throwaway PIL script: text/background contrast and the time column's right edge.
  The harness draws on an opaque window (`#ECECEC` / `#323232`), not the popover's material, so the
  ratios are indicative of the snapshot, not of the shipped popover.
- **Code read** for the click counts and claims: `PopoverRootView.swift`, `EventRowView.swift`,
  `AgendaView.swift`, `MonthGridView.swift`, parts of `CalendarRules.swift`, `WorkspaceRootView.swift`,
  the `ScreenRecordingViews.swift` diff. Nothing was clicked; no menu was opened.
- Disk at the end of the review: 1.7 GiB free on `/` (it was 4.1 GiB at the start; this review wrote
  only this file). That is under the 2.0 GiB stop line for any build or harness run.

## 1 · PASS / FAIL per question

| Question | Result | Why |
|---|---|---|
| Native — would pass as an Apple menu-bar app | **PASS, with exceptions** | System colours, SF styles, segmented control, `ControlGroup`, pull-downs. Exceptions: P2-9, P3-1, P3-2 |
| Hierarchy in 2 s: now / next / the one action | **FAIL** | P1-1, P2-1, P2-2, P2-3 |
| Duplicated actions | popover **PASS**, workspace **FAIL** | P2-4 |
| Floating bare chevrons | **PASS** | none left in any image opened |
| Mixed languages in dates | **PASS** | no `Dec`, `December`, `AM`, `M T W T F S S` in any es image opened; see P3-6 for one ambiguous number |
| Clipped / truncated text | **FAIL (minor)** | P2-5; the state-A caption truncates by design |
| Time columns aligned | **PASS** | right edge of start and end times at x = 160/161 px in every row sampled, `11:30 a.m.` not shrunk |
| Contrast in dark | **FAIL** | P2-6, P2-7 |
| Today vs selected in the month grid | **FAIL on strength** | three drawings exist, but P2-7 |
| Wasted dividers | **PASS** | one divider; but see P2-9 |
| Click counts vs `slice2-calendar.md` §3 | **hold by code reading, not exercised** | §3 below |
| Conventions of `slice2-spec.md` applied | **mostly** | §4 below |

## 2 · Findings

### P1 — fix before this is called done

**P1-1 · The primary action is not visible in any image.** Every `popover-*` PNG draws `Grabar
reunión` / `Unirse`, `Iniciar grabación` / `Opciones…` and `Detener grabación` / `Unirse` as identical
grey bezels (`popover-day-light-es`, `popover-day-dark-en`, `popover-recording-*`). The notes admit it
(§8: the offscreen window is never key). So the slice's central claim — exactly one prominent control
per state, accent for Record, red for Stop — has **zero visual evidence**, and "what is the one
primary action" cannot pass review. As drawn, state B is two equal buttons and the eye goes to the
title. *Fix:* make the harness window key for the popover renders (or render with
`controlActiveState` forced active) and regenerate; failing that, one real screenshot per state A–E
attached to the notes. Do not commit the claim without a picture of it.

**P1-2 · `Calidad` looks like a setting and starts a recording.** `screen-control-start-*`:
`[Grabar pantalla] [Calidad ⌄]`. A pull-down titled with a noun, whose items are nouns
(`<nombre de la calidad> · unos N MB por minuto`, `ScreenRecordingViews.swift:96-101`; the menu was not opened, the wording is read from the code), reads as "choose a quality,
then press Record". Each item actually calls `center.start(quality:)`
(`ScreenRecordingViews.swift:863-868`) — it begins the capture flow. This is the slice-1 owner bug
mirrored (then: pressed Record, got a menu; now: opened a menu, got a recording), and it contradicts
the convention the notes cite ("a pull-down holds commands related to the button"): the commands are
not worded as commands. *Fix (ADR 0011 intact, nothing remembered):* title the menu with the verb —
`Grabar en…` / `Record in…` — so the existing items read as the end of a command; or keep `Calidad`
and prefix each item `Grabar en …`. Pin the
new strings in `ScreenRecordingUITests`.

### P2 — should fix in this slice

**P2-1 · State A repeats the slice-1 §8 mistake in a quieter voice.** `popover-busy-day-light-es`,
`popover-day-other-*`, `popover-month-selected-*`: the line `Próxima reunión · 6:34 a. m. · Quarterly
roadmap review…` sits directly above the prominent `Iniciar grabación`, which starts an *untitled*
recording (`PopoverRootView.swift:97-104`). Slice 1 §8 required "the primary action record the meeting
that is on screen"; for any meeting more than 30 minutes out it still does not, and recording that
meeting costs `⋯` → *Iniciar grabación* (3 clicks + alert), a path the notes' click table does not
list. *Fix:* put the caption **below** the button row (so it reads as information, not as the button's
subject), or give the line its own trailing borderless `Grabar` that calls
`Features.current.startRecording(for:)`.

**P2-2 · "What is next" is the smallest text in the popover.** Same images: the only answer to "what
is next" in state A is one 10 pt secondary line (3.84:1 light, 5.08:1 dark), truncated mid-title, with
no affordance that it is clickable (`PopoverRootView.swift:159-168`). The disabled screen-recording
row under it is larger. *Fix:* `.callout`, time in `.primary`, title allowed to truncate, e.g.
`6:34 a. m.  Quarterly roadmap review…` with `Próxima` as the caption above — the same shape as
state B, one size down.

**P2-3 · State D: two buttons, two different subjects, one row.** `popover-recording-other-light-es`
/ `-dark-en` / `-dark-es`: `● Atlas · Product review 15:37`, then `Ahora / Vendor call`, then
`[Detener grabación] [Unirse]`. Stop acts on Atlas, Join on Vendor call; both sit under "Vendor call"
(`PopoverRootView.swift:135-142`). *Fix:* Stop on the recording line (trailing, beside the elapsed
time) and Join on the meeting's line — each control next to the thing it acts on.

**P2-4 · The workspace still offers the meeting's actions twice.** `workspace-today-*`: the inspector
has `Unirse` / `Grabar`; the "now" row has an unlabelled icon pair doing the same
(`EventRowView.swift:87`, `:111-114`). Removing the card was justified by exactly this duplication.
The spec chose to keep the inline pair (§4.6); the picture says it was the wrong call. *Fix:* pass
`suppressesActions` for the row whose meeting the detail column is showing.

**P2-5 · Month in state B leaves 1.6 rows of list, cut mid-glyph.** `popover-month-light-es` /
`-dark-en`: under the grid the third row is sliced through `7:14 a. m.` and `Studio · Provisional` by
the footer, with no edge to say it scrolls. The top block takes 350 of 1240 px, the grid 5 × 38 pt.
*Fix:* drop the cell pitch to ~32 pt (24 pt disc, dots tucked 1 pt under), and stop reserving three
lines for a disabled control (P2-10). A `Divider` above the footer only while the list overflows is
acceptable; a fade is not native.

**P2-6 · Tertiary text carries navigation.** `popover-week-*`, `popover-busy-week-*`: the empty days'
headers and `Sin reuniones` measure **1.86:1** (light) and **2.20:1** (dark); out-of-month numerals
the same. The header says *which day* — that is content, not decoration
(`PopoverRootView.swift:339-343`). *Fix:* header `.secondary`, `Sin reuniones` `.tertiary`.

**P2-7 · The selected day is fainter than everything around it; today is colour-only.**
`popover-month-selected-light-es` / `-dark-en` / `-light-en`: the selected disc is `#DCDCDC` on
`#ECECEC` (**1.16:1**) and `#464646` on `#323232` (**1.36:1**) — `unemphasizedSelectedContentBackgroundColor`
is the *inactive-window* selection colour, used here as the active one (`MonthGridView.swift:89-92`).
Today-not-selected is an accent numeral, semibold, nothing else (3.40:1 / 3.19:1,
`MonthGridView.swift:83-87`) — the notes' own §5 cites "never colour alone". The selection, which
decides what the list below shows, is the weakest mark in the grid. *Fix:* selected =
`Color.primary.opacity(0.12)` disc or a 1.5 pt `.secondary` ring; today-not-selected = accent numeral
**plus** a shape (an accent ring, or bold weight with an accent dot under the numeral in the dot row).
Workspace grid inherits both.

**P2-8 · Prominence is inverted between the focus block and every other record/join pair.** Code, not
image: `MeetingActionButtons` makes **Join** `.borderedProminent` and Record a red-tinted bordered
button (`EventRowView.swift:320-342`); the focus block makes **Record** prominent and Join bordered
(`PopoverRootView.swift:120-123`). A second meeting that is running or within 30 minutes draws the
inline pair in its row (`EventRowView.swift:87`), so the popover can show two prominent buttons with
opposite meanings; the workspace "now" row always does. Not rendered by any fixture — **unverified
visually**. *Fix:* one rule (Q2 says Record), applied in `MeetingActionButtons`; inline row buttons
never prominent.

**P2-9 · The recording-health band splits the day title from its list.** `popover-recording-*`:
`Hoy  ‹ Hoy ›`, then a full-bleed pink band `Micrófono · Sin muestras · Audio del Mac desactivado`,
then the rows (`PopoverRootView.swift:443-445`). The band is about the recording two blocks up, and a
tinted edge-to-edge strip is the least native thing left in the popover. Carried from slice 1, but
slice 2 moved the title above it and made it worse. *Fix:* render it inside the focus block, directly
under the recording line, as a plain `Label` in `.caption` with the orange glyph; no fill.

**P2-10 · Three lines of the top block are a control that cannot be used.** Every idle image:
disabled `Grabar pantalla`, disabled `Calidad`, and a sentence explaining why. It is the second thing
the eye reaches and it is never actionable in states A and B. This is owner question Q4; the images
answer it. *Fix:* hide the row until a meeting recording is running (the popover already redraws on
that state), or collapse it to the one caption line.

**P2-11 · The same day reads in two different orders.** `popover-busy-day-*` puts 1:44 and 3:44 at
the bottom under `Más temprano`; `popover-busy-week-*` shows the same day chronologically with those
rows first, dimmed (`PopoverRootView.swift:315-322`, `splitToday: false`). Switching Día → Semana
reshuffles today. *Fix:* pick one. Chronological with dimmed past rows (the Week treatment) is the
calendar convention and needs no header; scroll today to the first unfinished row.

### P3 — polish

1. **`⋯` is the heaviest mark on every row** — a primary-coloured `ellipsis.circle` on each line
   outweighs the time and the transcript glyph (all `popover-*`). `.foregroundStyle(.secondary)`, or
   show on hover/focus only.
2. **`Nada agendado` is title-size in a 460 pt popover** (`popover-empty-*`, `popover-recording-only-*`,
   `AgendaView.swift:29`). One `.callout` secondary line, top-aligned, as Month already does
   (`PopoverRootView.swift:370`).
3. **Two bold dates, nothing says which owns the list** — `popover-day-other-*`: header `Viernes, 11
   de diciembre` and title `Lunes, 14 de diciembre`, both `.headline`. And on today: header date,
   title `Hoy`, button `Hoy`, and in Month a second full date. Demote the header date to
   `.subheadline` secondary, or drop it when the title already says today.
4. **Week headers use three formats** — `Hoy · viernes 11`, `Mañana · sábado 12`, `Domingo, 13 dic.`
   (capital, comma, month, trailing period; `CalendarRules.swift:110-118`). The spec asked for
   `domingo 13 dic`. One pattern: weekday + day, month only when it changes.
5. **Mixed control sizes in one row** — `Otra grabación` is `.small` beside two regular buttons
   (`PopoverRootView.swift:185`); the header's sync button has a bezel and the gear has none.
6. **`15:37` beside the recording title** reads as a clock time in a UI that prints `5:34 a. m.`
   everywhere else. Prefix a glyph or use `0:15:37`.
7. **Footer and `Nuevo evento de Google` are grey text that reads as captions**, not buttons
   (3.84:1, no bezel, no hover shown). By the convention the notes cite, the latter opens an editor
   and should end in `…`.
8. **Dots count declined and all-day entries** (`CalendarRules.swift:213-225` filters only
   `cancelled`), while "next meeting" excludes declined. A day with one declined invitation shows a
   meeting dot and a `1 reunión` tooltip. The `Hoy` navigator button is also enabled when already on
   today.
9. **Declined vs finished look the same** — both a grey title; only the word `Rechazada` separates
   them, and the declined row keeps a primary-coloured time (`popover-busy-day-*`).

### Carried or out of slice scope (seen, not charged to slice 2)

- `Grabar pantalla — primero lee el aviso…` is literal copy, a sentence inside a button (slice 1).
- `workspace-recordings-*` is pixel-identical in layout to slice 1: `Falló` / `Transcribiendo` pills
  (the calendar rows lost theirs) and a filter bar that wraps to two uneven rows.
- Inspector: an unlabelled `5:44 a. m.` floating right under `Grabación`; `Termina dentro de 28 min`
  floating above the title.

## 3 · Click counts against `slice2-calendar.md` §3

Counted from the menu-bar icon, by reading the code. **None was pressed.**

| Intent | Claimed | Found |
|---|---|---|
| Record the meeting happening now | 2 + alert | 2 + alert, any tab (`PopoverRootView.swift:120`). In practice 3: the alert needs a choice. Honest as written |
| Record with no meeting (nothing within 30 min) | 2 | 2 (`:102`) |
| Record with no meeting while one is running/near | 3 | 3 (`:181-184`) |
| Join the running meeting | 2 | 2 (`:170-176`); in state A, 2 through the row's video glyph |
| Tomorrow | 2 | 2 from Día (`›`) or Mes (cell); 1 from Semana. The tab persists across openings while the day resets (`:457-463`), so the count depends on the tab last used — not stated |
| A date this month | 3 | 3 from Día/Semana, 2 if Mes was the last tab; another month is 4+ and `›` lands on the 1st |
| Open details | 2 | 2: row, focus text or state-A caption → `.halleOpenMeeting` → `StatusItemController` |
| Settings / Quit / Account calendar | 3 | 3 — a regression from 2, declared |
| **Not in the table:** record the *next* meeting when it is > 30 min away | — | 3 + alert (`⋯` → Iniciar grabación); the prominent button under its name records something else (P2-1) |

## 4 · Spec conventions — applied?

Applied, seen in the images: all-day rows first; one calendar-colour dot; meta line as plain text, no
pills; past rows dimmed, not hidden; `Más temprano` ascending; 5-row December; weekday letters
`L M M J V S D` Monday-first on this Mac; 1–3 neutral dots; one divider; segmented control;
`‹ Hoy ›` as one `ControlGroup` in all three tabs and the workspace; title-left navigator with no
layout jump between tabs; `Opciones…` with ellipsis; gear as a menu; footer reduced to one button;
`Hoy · viernes, 11 de diciembre` + always-present new-event button under the grid; Spanish dates
(`11–17 de dic.`, `Diciembre de 2026`, `5:34–6:14 a. m.`).

Not applied, or applied against the picture:

- "One prominent button per view" — coded, **not shown** (P1-1), and contradicted by
  `MeetingActionButtons` (P2-8).
- "Never colour alone" — today-not-selected is colour + weight only (P2-7).
- "A pull-down holds commands" — `Calidad` holds commands worded as options (P1-2).
- Week header format differs from §4.5 (P3-4); `Otra grabación` on the same row (declared).
- Selected row in the workspace (`isSelected`, `EventRowView.swift:145`): **no image shows it** — the
  harness renders the default meeting, which sets no selection — so "the open meeting is marked in the
  list" is unverified, and the meeting the detail column shows by default is not marked at all.
- First weekday = Sunday, account-meeting rows, the sync-error banner, the signed-out popover, hover
  states, every menu's contents, and the real popover material: no image, not verified.
