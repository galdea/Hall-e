# macOS: remaining noise and visual hierarchy (branch `design/grafito`, after the copy cleanup)

Read-only audit. Nothing under `Sources/`, `Tests/`, `android/`, `windows/` was edited; nothing was built,
run, or committed. Every line number was re-derived from the working tree on this branch **after**
`09d8ec3` ("limpia textos y adornos") and `3b07783`; the line numbers in
`docs/design/grafito/audit/desktop-smells.md` and `docs/design/grafito/audit/mac-map.md` predate those
commits and are stale — treat those documents as a list of places to look, not as citations.

Paths are repo-relative, and a path with no leading directory is under `Sources/HallE/`. Guide applied: the
LLM-UI-smell guide at `https://gist.github.com/birep/bb865b2799d3f86d55fde62d7911afbb`, fetched for this
audit; smells numbered 1–8 as in the gist. The repo does **not** keep a copy —
`docs/design/grafito/LLM_UI_SMELLS.md` is a six-line pointer to that URL, by the decision in `3b07783`.

**Method caveats, stated once.** There is no snapshot tooling in this repo and I did not build, so every
"the eye lands on…" judgement is inferred from source order, font weight and size, colour and control style
in the view body — not from a rendered screen. Anything I could not confirm from a file is marked
UNVERIFIED. Deployment target is macOS 14 (`Package.swift:7`): `ContentUnavailableView`, `LabeledContent`,
`DisclosureGroup`, `Menu(primaryAction:)`, `GroupBox` and `ViewThatFits` are available; `.searchFocused` is
macOS 15 and is already excluded for that reason at `Sources/HallE/Workspace/WorkspaceRootView.swift:49-52`.
The app is a pure AppKit bootstrap with `.accessory` activation policy
(`Sources/HallE/main.swift:5-9`) — there is no SwiftUI `App`, no `Settings` scene and no Dock icon, which
constrains several of the native replacements below.

---

## 0. The headline finding: "click once and it happens" is broken on both record actions

The owner's report — *"I click Record screen, it quietly asks for a quality, the meeting ends, nothing was
recorded"* — is not one bug. The code contains **three** silent gates on screen recording and a fourth,
larger instance of the same shape on the app's single most important action.

### 0.1 What the Record-screen control is supposed to do, and the three ways it can still record nothing

`Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:588-609` is written as a split button:
`Menu { qualities } label: { … } primaryAction: { Task { await center.start(quality: .default) } }` with
`.menuStyle(.button)`. **Intent:** clicking the body records at `ScreenClipQuality.default` (Light) without
opening anything. I could not confirm that intent against a running app — UNVERIFIED, see the ledger — so
every explanation below stays open.

**Gate A — first use costs three clicks, and the accept button's label lies.**
`ScreenRecordingControlModel.make` routes the idle state to `.consent`, not `.start`, until the preference
is written (`ScreenRecordingViews.swift:237`), which renders `ScreenRecordingConsentRow`
(`ScreenRecordingViews.swift:615-646`):

1. click "Record screen" (`:635-639`) → only sets `expanded = true`. Nothing records.
2. click "I told them — record" / "Ya les avisé: grabar" (`Recording/Screen/ScreenRecordingConsent.swift:76-78`)
   → `onAccept()` → `ScreenRecordingCenter.grantConsent()` (`ScreenRecordingViews.swift:461-464`), whose own
   comment says *"The clip is not started here: the owner picks a quality next."* Nothing records.
3. click "Record screen" again → now it records.

A button whose label is the verb `record` does not record. This happens only on first use — exactly the
session a user does not go back and check.

**Gate B — the system picker is a mandatory second step on *every* clip, and a dismissed picker is silent.**
`ScreenRecordingController.start(quality:)` sets `state = .choosingSurface`
(`Recording/Screen/ScreenRecordingController.swift:287`, `:312`) and the backend presents
`SCContentSharingPicker`. A dismissed picker returns `nil`, and the controller does
`clearActive(); refreshIdle(); return` under the comment *"The user dismissed the picker. Not a failure, and
nothing was written, so there is no clip and no orphan"* (`:317-321`). No message is set, no
`isProblem` is raised, nothing is posted — the control simply goes back to looking ready. Meanwhile:

- the popover is `.transient` (`MenuBar/StatusItemController.swift:32-33`) and the code says it
  *"closes the moment the system picker takes focus"* (`MenuBar/StatusItemController.swift:45-47`, repeated
  at `:144-146`), so the control's own "Choose the window or screen to record…" line
  (`ScreenRecordingViews.swift:40-43`, rendered at `:536-543` via `:244`) goes with it;
- the status item does **not** change during `.choosingSurface`: `setRecordingIndicator`
  (`StatusItemController.swift:63-73`) keys off `isRecordingClip` = `controller.state.isRecording`
  (`ScreenRecordingViews.swift:426`), and `.choosingSurface` is not `.recording`
  (`ScreenRecordingController.swift:57-58`).

**Narrowing, after reading the banner.** The message is not lost everywhere.
`ScreenRecordingCenter.showsInBanner` is true while `isBusy`, which includes `.choosingSurface`
(`ScreenRecordingViews.swift:431-435`, `:226-231`), and `RecordingPromptBanner` renders
`ScreenRecordingBannerRow()` when it is (`Recording/RecordingArtifactViews.swift:22`), which prints
`model.message` (`ScreenRecordingViews.swift:669-670`). That banner is hosted in **two** places:
`MenuBar/PopoverRootView.swift:144` — inside the popover that has just closed — and
`Workspace/WorkspaceRootView.swift:76`, the Workspace window's top inset. So the line survives **only if the
Workspace window happens to be open and visible.** For a menu-bar-first `.accessory` app
(`main.swift:5-9`) used from inside a call, that is the exception, not the rule.

So: click Record screen → the popover closes → a system panel appears with no app context → if it is
dismissed, missed, or lost behind the call window, nothing is recorded, the status item still reads idle, and
the only text that would say so is in a window that is probably not on screen. This explanation fits
"the meeting ends and you find out nothing was recorded" better than the others, and it is *not* fixed by any
change to the split button.

**Gate C — the status-item menu's record item can silently open the popover instead.**
`StatusItemController.swift:259-265`: when consent is not granted the menu item shows the popover and
returns. A menu item that appears to record and does not.

**Gate D — the menu offers two sibling choices rather than a default.**
`ScreenRecordingMenuState.items` returns `ScreenClipQuality.allCases.map(Item.record)`
(`ScreenRecordingViews.swift:302`), rendered as two top-level items "Record screen · light" /
"Record screen · high definition" (`:136-137`, `StatusItemController.swift:147-161`, `:172-179`). That is a
mandatory choice presented at the top level of a menu.

**Recommended fixes, independent of how `Menu(primaryAction:)` actually renders:**
- Replace the split button with a plain `Button("Record screen")` that starts at `.default`, plus a separate
  small `Menu` (chevron, `.borderless`, `.menuIndicator(.visible)`) holding the two qualities. A plain
  `Button` cannot be mistaken for a menu-opener by the user or by me.
- `grantConsent()` should start the clip after writing the preference, and the consent panel's accept button
  should be the same action as Record screen.
- While `.choosingSurface`, change the status-item image/tint (it already has a distinct state at
  `StatusItemController.swift:50-61`) so there is an indicator the popover's closing cannot take away; and
  when the picker returns `nil`, set `model.message`/`isProblem` instead of returning to a mute idle, or post
  a user notification. Today's silent return is the whole failure mode.
- One menu item "Record screen" at `.default`, with High as an Option-key alternate (`NSMenuItem.isAlternate`)
  or a submenu.

**Owner decision required — these reverse recorded ADR clauses.**
`docs/architecture/decisions/0011-meeting-screen-recording.md` decided:
- §Requirements 2 (`:32-35`): a quality choice is offered, the default is the lightest readable one, and
  High *"happens only if the user picks it at the moment of recording, and that choice is never remembered."*
- Option B1 chosen over B2 (`:421-430`): *"A persistent default in Settings … a sticky HD default is the one
  outcome the owner excluded. If it is ever added, the stored value must be Light or ask, never High."*
- The flow is spelled out at `:552-566`: (1) first-time confirmation, (2) `SCContentSharingPicker` in window
  mode *"so the user names the surface, each time, in the system's own UI"*, (3) a two-item quality control
  with Light preselected every time. Consequences `:1172` and `:1198-1204` restate "no persistent quality
  default".

So gate B is a **deliberate** ADR decision, not an oversight: the picker is required by design. Gate D is
also ADR text ("a two-item quality control"). What the ADR does *not* sanction is gates A and C — a consent
answer that does not start, and a menu item that silently opens a popover. My recommendation is therefore:
fix A and C as plain defects; treat B's *indicator* (not its existence) as a defect; and take D and any
Settings-level quality default to the owner, noting that the ADR already allows a stored value of
*Light* or *Ask every time* — which is exactly what the owner now wants.

### 0.2 "Start recording" opens a form in all four unscheduled entry points, and three of them do not say so

`WorkspaceNavigation.startRecording()` is `NewRecordingWindowController.shared.show()` and nothing else
(`Workspace/WorkspaceModels.swift:778-780`). Every way into recording:

| Entry point | file:line | Label shown | What happens |
|---|---|---|---|
| Popover quick action | `MenuBar/PopoverRootView.swift:183` | "Start recording" (no ellipsis) | opens a 560×510 window |
| Workspace toolbar | `Workspace/WorkspaceRootView.swift:123-125` | "Start recording" (no ellipsis) | opens a 560×510 window |
| Status-item menu | `MenuBar/StatusItemController.swift:236`, copy at `MenuBar/MenuCopy.swift:18` | "Start recording…" | opens a 560×510 window |
| Onboarding | `Onboarding/OnboardingView.swift:126-132` | **"Record now" / "Grabar ahora"** | opens a 560×510 window |
| **Per-meeting Record** (hero card, agenda row, row menu) | `Agenda/EventRowView.swift:258` and `:200` → `Features.current.startRecording(for:)` → `Pipelines/RecordingCoordinator.swift:47-51` | "Record" / "Start recording" | **modal `NSAlert`** "Record this meeting?" (`Recording/MeetingAudioPresentation.swift:34-49`) |

Only the status menu carries the ellipsis the HIG requires: *"Append an ellipsis to a menu item's label when
the action requires more information before it can complete"* (HIG, Menus). "Record now" is the worst of the
four: the label promises immediacy and delivers a form.

**The fifth row is the one that is nearly right, and it is the model to copy.** `calendarConsent()`
(`Recording/MeetingAudioPresentation.swift:34-49`) asks once, but it has a real **default**: the first
button, "Record Mac and microphone", is `.alertFirstButtonReturn` — Return starts recording — with Cancel
second and "Microphone only" third. One click plus Return, a safe default pre-selected, the alternative one
step away and never blocking. That is exactly the shape the owner is asking for, and the codebase has
already accepted it. Its remaining flaw is that it is a blocking modal mid-meeting;
`startAutomaticRecording(for:)` at `RecordingCoordinator.swift:53-59` shows the no-prompt variant already
exists too.

**The 560×510 window is not needed for the common case, and the one-click path already exists and ships.**

- The default audio source is already resolved before the window appears
  (`Sources/HallE/Recording/NewRecordingWindowController.swift:39`, `MeetingAudioPresentation.defaultSource`).
- The name is explicitly optional (`:73`, "Meeting name (optional)").
- **The app already starts a recording first and asks for the name afterwards.** `start()` calls
  `AdHocNamePanelController.shared.ask(...)` at `:207-210`, and that panel's first line is literally
  `Label("Recording has started.", systemImage: "record.circle.fill")`
  (`Sources/HallE/Recording/AdHocNamePanelController.swift:111`) with the name field and a prominent Save
  below (`:123`). The non-blocking, record-first, name-later pattern is written, shipped and working — it is
  simply not reachable from the four buttons that say "Start recording".

**Fix:** make those entry points a `Button` that starts immediately with the default source and lets the
existing ad-hoc panel ask for the name, with a separate `Menu` ("Microphone only", per-app sources,
"Record with options…") preserving today's window behind the ellipsis. Stop is already one click everywhere
(`PopoverRootView.swift:181`, `WorkspaceRootView.swift:118`, `WorkspaceDetailViews.swift:284-287`,
`StatusItemController.swift:136`); the asymmetry between one-click Stop and three-surface Start is the
hierarchy error. **UNVERIFIED / owner decision:** the comment at `NewRecordingWindowController.swift:148-150`
cites "ADR 0009 §9" for the ad-hoc ordering, but `docs/architecture/decisions/` contains 0001–0008, 0011 and
0012 — there is no 0009. I could not check the clause.

### 0.3 Where the quality choice should live

HIG, Settings (verified): *"Aim to provide default settings that give the best experience to the largest
number of people"*, and *"prefer letting people modify task-specific options without going to your settings
area."* Quality is a task option: it belongs on the control's own menu (where it is) and, if the owner
reverses ADR 0011 B1, as a *Light / Ask every time* preference in Settings → Recording — the only two values
the ADR's own consequences permit (`0011:1202-1204`).

---

## 1. Menu-bar popover — `Sources/HallE/MenuBar/PopoverRootView.swift` (460×620)

**Eye lands on:** at rest, the only `.borderedProminent` control is "Join" (`:85`), so on a day with a next
meeting the eye goes there; on a day without one nothing is prominent, and "Start recording" (`:183`) sits
inside an `HStack` that has `.font(.caption)` applied to the whole row (`:186`) — the app's primary verb is
rendered at caption size. While recording there are **three** prominent controls at once: Join (`:85`), the
red Stop inside the banner (`Recording/RecordingArtifactViews.swift:62-65`, hosted at `:144`), and, on first
use, the consent row's accept button (`ScreenRecordingViews.swift:627-628`).
**Should land on:** record / stop, then today's agenda, then the next meeting.

**1.0 — two Stop buttons are visible at once while recording.** `quickActions` draws "Stop recording"
(`:181`) and, four points above it, `RecordingPromptBanner` draws its own red `.borderedProminent` "Stop"
(`RecordingArtifactViews.swift:62-65`) — both call `ScreenRecordingCenter.stopMeetingRecording`. Keep the
banner's (it is the one that also carries Extend/Keep/Retry) and delete the quick-action copy, or vice
versa, but not both.

| # | Issue | file:line | Why unmotivated | Native replacement |
|---|---|---|---|---|
| 1.1 | Primary action at `.caption` size | `:183`, `.font(.caption)` on the row at `:186` | the main verb is the smallest control on screen | lift record/stop out of the caption row; `.borderedProminent` idle, `.bordered .tint(.red)` recording |
| 1.2 | Five stacked `Divider()` | `:138`, `:140`, `:142`, `:147`, `:298` | banding a 620pt column into six bands instead of using spacing and type weight (Smell 5, horizontal) | keep one rule above the footer |
| 1.3 | Three navigation rows for one calendar | `:213-216` segmented Day/Week/Month; `:219-229` chevrons + period label; `:230-233` a whole row holding only a `.link` "Today" | three chrome rows above the content in a 460pt popover | one standard calendar header `‹ October 2026 ›` with Today on the same line, segmented control directly above |
| 1.4 | Footer: three equal `.borderless` buttons | `:351-355` | "Account calendar" and "Workspace" both open `WorkspaceWindowController`; "Quit" is already in the right-click menu (`StatusItemController.swift:168`) | one "Open Imba-Context"; Account calendar moves into the window; drop Quit |
| 1.5 | `Text("—")` as an empty state | `:278` | an em dash, while 13 other places use `HalleEmptyState` | omit the row, or one `.secondary` caption |
| 1.6 | Four button styles for peer actions | `.borderedProminent` `:85`; automatic `:183`; `.borderless` `:202`, `:221`, `:228`, `:353-355`; `.link` `:231` | weight carries no meaning | one prominent per surface; `.bordered` secondary; `.borderless` for icon-only chrome; `.link` only for navigation away |
| 1.7 | A permanently disabled control with an instruction under it | `:191` → `ScreenRecordingViews.swift:571-579` + `:536-543`: whenever no meeting is recording, the split button renders `.disabled` with the "start the meeting recording first" line | the gist's "disabled button labelled with an instruction" | hide until a meeting is recording, or let it start the meeting recording too |
| 1.8 | "Never uploaded." pinned beside the button | `ScreenRecordingViews.swift:48-50`, shown at `:576` | privacy guarantee as permanent furniture; the consent text already says it (`ScreenRecordingConsent.swift:59-71`). Flagged as 1.5 in the earlier audit and **not** fixed | delete; it stays in consent and Settings → Privacy |
| 1.9 | Unprovoked purple | `ScreenRecordingViews.swift:555`, `:662`; `StatusItemController.swift:69` | Smell 4 verbatim, and a second "recording" colour beside red | the recording red, or `.secondary` plus the red status item |

**HIG departures (verified).** HIG, The menu bar → menu bar extras: *"Display a menu — not a popover — when
people click your menu bar extra. Unless the app functionality you want to expose is too complex for a menu,
avoid presenting it in a popover."* Imba-Context does both: left click opens the popover, right click builds a menu
(`StatusItemController.swift:77-84`), and the two overlap heavily — next meeting, Join, start/stop recording,
Record screen, Workspace, Settings, Quit all appear in both. An agenda plausibly *is* too complex for a menu,
so the popover is defensible; maintaining a near-duplicate menu beside it is not. HIG, Popovers:
*"limit the amount of functionality in the popover to a few related tasks"* and *"Avoid making a popover too
big"* — this one carries a clock, sync, Settings, a next-meeting card, start/stop, a screen-recording split
button with an inline consent panel, a three-way period switcher, a period stepper, a Today link, an error
banner, a prompt banner, a scrolling agenda and a three-button footer. Also *"Avoid using a popover to show a
warning"* — `syncError` (`:389-398`) is a warning drawn inside it.
HIG also suggests a Dock menu as the fallback when a menu bar extra is hidden; the app is `.accessory`
(`main.swift:8`) with no `applicationDockMenu` anywhere in `Sources/HallE`, so the status item is the only
always-available entry point and has to carry more weight than it currently does.

---

## 2. The calendar — `Sources/HallE/Agenda/MonthGridView.swift`

**Eye lands on:** nothing in particular. Every numeral is `.callout.monospacedDigit()` at the same weight
(`:70-71`), the only colour is a 5pt accent dot (`:73-76`) and a pale accent fill on the selected cell
(`:79-82`). **Should land on:** today, then the selected day, then days that have meetings.

| # | Issue | file:line | Why | Native replacement |
|---|---|---|---|---|
| 2.1 | Always 42 cells / 6 rows | `:22` `(0..<42)` | most months need 5; the sixth row is permanently blank, wasting ~17% of the popover's height | compute the week count from the month's span and render 35 or 42, as Apple Calendar and every standard month view do |
| 2.2 | Today and selection use the same shape and hue | `:79-86`: selected = `RoundedRectangle(6).fill(accent 0.18)`, today = `RoundedRectangle(6).strokeBorder(accent)` | two states, one shape, one colour; when today *is* selected you get fill and stroke on the same rect | selection = accent-filled cell with reversed numeral (System style); today = accent numeral, or a filled circle on the numeral when unselected |
| 2.3 | One dot regardless of density | `:73-76`, while `count(day)` at `:31-38` computes the real number | the count is computed and discarded; a 1-meeting and an 8-meeting day look identical | up to three dots, or numeral + small count, with a fixed dot-row height so cells do not jump |
| 2.4 | Untranslated, hard-coded plural in the tooltip | `:90` `.help(n > 0 ? "\(n) meeting\(n == 1 ? "" : "s")" : "")` | a Spanish user gets "3 meetings" from an otherwise fully bilingual app (`PublicUICopy` / `L10n`); also an empty `.help("")` on every other cell. This is the clearest instance I found; I did not read every file, so it may not be the only one | `PublicUICopy.text` with both forms, no `.help` at all when `n == 0`, and fold the count into `accessibilityLabel` (`:89`), which currently reads the date alone |

**2.5 — the same calendar header is implemented twice, differently.** The grid has no header, so each caller
builds one: `Sources/HallE/MenuBar/PopoverRootView.swift:219-233` (`.borderless` chevrons + `.subheadline`
label + a separate `.link` "Today" row) and `Sources/HallE/Workspace/WorkspaceRootView.swift:422-430`
(`.borderless` chevrons + `.headline` label, no Today). Two spellings of one control. Give `MonthGridView` a
header and delete both.

**2.6 — Today's column stacks two independent date navigators.** `TodayWorkspaceView` renders the month
stepper (`WorkspaceRootView.swift:422-430`), the grid (`:431-435`), a `Divider` (`:436`), then `AgendaDayBar`
(`:479`) — *another* stepper with its own chevrons, its own `.headline` title and its own `.link` "Today"
(`:319-341`). In a 350–420pt column that is two headline-weight date titles and two Today affordances for one
selection. The grid's selected day *is* the selection: delete `AgendaDayBar`.

**2.7 — perf nit.** `count(_:)` (`:31-38`) filters the whole event array once per cell, 42 times per render,
in a view the popover rebuilds on every shared-clock tick. Precompute per month.

---

## 3. Agenda rows and hero card — `Sources/HallE/Agenda/AgendaView.swift`, `EventRowView.swift`

**Eye lands on:** in the hero card, a right-aligned grey caption in the top-right corner (`AgendaView.swift:144-147`)
before the title at `:148`. In a list row, the brightest things are the coloured source dots
(`EventRowView.swift:98-100`) and, on an active row, the accent background and left bar (`:58`, `:61`).
**Should land on:** the meeting title, then its time, then one action.

| # | Issue | file:line | Why | Native replacement |
|---|---|---|---|---|
| 3.1 | Relative time in its own right-aligned row **above** the title | `AgendaView.swift:144-147` (`HStack { Spacer(); Text(relativeText) }`) | an entire row exists to right-align "Starts in 20 min" | title first; relative time on the same line as the start time (`:150`), `.secondary` |
| 3.2 | Same pattern in the inspector | `Workspace/WorkspaceDetailViews.swift:28-34` (`MeetingStateRow`), used at `:64` above the title at `:65` | identical defect in the window | same fix |
| 3.3 | `HalleCard` is fill **and** stroke | `Workspace/HalleUI.swift:40-41` | double container; flagged 1.7 in the earlier audit and not fixed. Only 2 call sites remain (`AgendaView.swift:142`, `ProjectIntelligenceViews.swift:32`) | drop the stroke, or drop `HalleCard` and use `GroupBox`, the native card |
| 3.4 | Hover tint equals the card fill | `EventRowView.swift:58` uses `Color.primary.opacity(0.035)`, the exact value at `HalleUI.swift:40` | a hovered row reads as a card | `.quaternary` or the system selection fill |
| 3.5 | Up to **seven** controls in one agenda row | `EventRowView.swift:124-204` (play `:129`, transcript `:141`, open-file `:148`, `…` menu `:165`) plus `MeetingActionButtons` inline at `:44` (join `:250`, note `:253`, record `:256-258`). The two Join buttons are mutually exclusive via `showJoin` (`:50`) | four `.borderless` icon-only buttons beside three `.bordered`/`.borderedProminent` icon buttons, no labels, in a 350pt column | one icon button (play) + the `…` `Menu`; `MeetingActionButtons` belongs on the hero card and the inspector, not on every active row |
| 3.6 | Row actions duplicated in the row's own menu | transcript `:141` vs `:166-170`; open transcript file `:148-159` vs `:171-178`; start recording `MeetingActionButtons:258` vs menu `:200` | the same action twice, a centimetre apart | one home per action |
| 3.7 | The project badge shows a raw id, not a name | `EventRowView.swift:111` `HalleStatusBadge(text: project, …)` where `project = event.projectId` | `AgendaView.swift:152` and `WorkspaceDetailViews.swift:73` both resolve it through `AliasStore.shared.projectName(for:)`; the row does not, so the agenda shows a slug. Smell 2 (a database field as a label) | resolve through `AliasStore`, and demote from a tinted capsule to `.caption .secondary` text — every classified meeting has a project, so it is not an exceptional state (Smell 3) |
| 3.8 | Permanently half-faded `…` menu | `EventRowView.swift:202` `.opacity(hovering ? 1 : 0.55)` | always present, never fully drawn | full opacity, or reveal on hover only |
| 3.9 | Up to three colour dots before every title | `EventRowView.swift:98-100` | on a row that already has a left accent bar, a background tint, a time column, badges and four icons | one dot, or move source colour into the time column |
| 3.10 | Section headers at `.caption2` | `AgendaView.swift:94-97` | "Upcoming" / "Earlier today" are landmarks drawn smaller than the body | `.subheadline.weight(.semibold)`, or real `Section` headers in a `List` |

---

## 4. Workspace window — `Sources/HallE/Workspace/WorkspaceRootView.swift`

**Eye lands on:** nothing is prominent. The toolbar (`:113-142`) has no `.borderedProminent` item and mixes
label styles; the Today column opens with a `wrench.and.screwdriver` setup row (`:280`) when setup is
incomplete, then an "exclamationmark.circle" attention header (`:366`), then the month stepper — three
competing interruptions before the calendar. **Should land on:** record, then today's meetings.

| # | Issue | file:line | Why | Native replacement |
|---|---|---|---|---|
| 4.1 | Toolbar mixes labelled and icon-only items, no primary | `:113-142`: record (icon+text `:124`), import (`:127`), Account calendar (icon+text `:132`), sync (`:135`), Settings (`.labelStyle(.iconOnly)` `:139`) | the primary verb carries the same weight as Settings; two label styles in one `ToolbarItemGroup` | one label-style convention; record leading and tinted; Settings leaves the toolbar — HIG: *"Avoid adding settings buttons to a window's toolbar, because doing so decreases the space available for essential commands"* |
| 4.2 | Content columns build their own toolbars | Projects `:501-509`; Recordings `:585-601`; project overview `Workspace/ProjectIntelligenceViews.swift:22-29` | three ad-hoc bars inside the content area of a window that already has a real `NSToolbar` | move "New project", "Refresh brief" and sync status into `.toolbar` for the active route |
| 4.3 | Filter bar: four controls, four weights | `:672-747`: `.toggleStyle(.button)` `:677`; two unstyled `Menu` chips `:689-719`; a `Menu` chip `:723`; `.buttonStyle(.link)` Clear `:741` | peers that look unrelated | one style for the four filters; Clear as a `.borderless` `xmark.circle.fill` in the row, the macOS convention |
| 4.4 | Always-on index footer | `:897-914`, `.background(.bar)` | a permanent bar whose only control is "Search all notes again"; the earlier audit reworded it, it is still permanent furniture | move into the search field's menu, or show only when results are empty |
| 4.5 | The empty state is hand-built and is not empty | `:461-476`: `Text(...).font(.title2.bold())` + prose + a button + a "Recent recordings" list | 13 other sites use `HalleEmptyState` (`HalleUI.swift:45-58`, which *is* `ContentUnavailableView`); and an empty state containing a list of recordings contradicts itself | `ContentUnavailableView` with one action; if there are recordings the view is not empty — show the list |
| 4.6 | Bare numbers with icons on project rows | `:538-539` `Label("\(count)", systemImage: "calendar")`, `Label("\(count)", systemImage: "externaldrive")` | a number and a glyph with no noun (Smell 6); the earlier audit removed the valueless "Follow-ups" label but left these | one caption line: "3 meetings · 2 sources" |
| 4.7 | Row action duplicated in a context menu | `PeopleDirectorySheet`: `.link` "Edit…" `:843` **and** `.contextMenu` "Edit person…" `:846-848` | the same action in the row and in its menu | keep the context menu; the row opens the person (`:829`) |
| 4.8 | A sheet re-implements search and a title bar | `:810-824`: a hand-built header with "Done", then a `.roundedBorder` `TextField` | native on macOS 14 is `.searchable` + `.toolbar` | `.searchable` + `ToolbarItem(placement: .confirmationAction)` |

**HIG, Sidebars (verified):** *"A sidebar requires a large amount of vertical and horizontal space. When
space is limited or you want to devote more of the screen to other information or functionality, a more
compact control such as a tab bar may provide a better navigation experience."* The Workspace sidebar
(`:144-150`) holds exactly three routes (`WorkspaceRoute.allCases`) at 180–250pt inside a 1000pt minimum
window (`:73`), and the window is a three-column `NavigationSplitView` (`:63-72`). Three items do not need a
column; a segmented control or toolbar tabs above the list column would return ~200pt to content. This is a
judgement call, not a hard departure — the three-column split is otherwise idiomatic.

---

## 5. Meeting inspector, recording detail, review cards

**Eye lands on (inspector):** the right-aligned grey relative time (`WorkspaceDetailViews.swift:64`), then
the title. **Should land on:** the title, then the one action the meeting needs.

| # | Issue | file:line | Why | Native replacement |
|---|---|---|---|---|
| 5.1 | Hand-rolled sections in a detail pane | `inspectorSection` `WorkspaceDetailViews.swift:165-170`, 5 uses at `:71`, `:111`, `:119`, `:148`, `:154` | the app has 19 `Form`s and 18 `.formStyle(.grouped)`; this pane invents a parallel idiom | `Form`/`Section`, or `GroupBox`; the same file already uses `LabeledContent` correctly at `:267-274` |
| 5.2 | A section whose normal content is a negative | `WorkspaceDetailViews.swift:148-151` "Open commitments" always renders, saying "No open commitments" when empty | Attendees (`:110`) and Description (`:153`) are conditional; this one is not | hide when empty, like its siblings |
| 5.3 | Three competing project affordances stacked | `WorkspaceDetailViews.swift:72-74` chooser, `:75-77` suggestion row, `:82-107` recommendation banner | three ways to answer one question, adjacent | one row that becomes the suggestion when there is one; the banner only when there is neither |
| 5.4 | Four buttons in the detail's action row | `WorkspaceDetailViews.swift:309-333`: "Open transcript" `.borderedProminent` `:318`, "Show transcript in Finder" `:319`, "Show recording folder" `:325`, Delete `:329` | two of the four are Finder reveals | one prominent action + a `Menu` for both reveals; Delete into `.toolbar` or a `.destructive` menu item |
| 5.5 | Rename is a `.link` that injects a form into the flow | `WorkspaceDetailViews.swift:246-248`, field at `:257-265` | `.link` is for navigation; the inline row pushes everything below it down | inline-editable title, or a `pencil` `.borderless` button opening a small sheet |
| 5.6 | `ScreenRecordingControl` has three hosts | `WorkspaceDetailViews.swift:295`, `MenuBar/PopoverRootView.swift:191`, and the banner `ScreenRecordingViews.swift:653` | one control, three consent/quality surfaces | keep the popover and the live banner |
| 5.7 | Clip rows titled on a monospaced file name, three `.link` buttons each | `ScreenRecordingViews.swift:765`, actions `:772-777` | a file name as a row title is Smell 1/2; the file's own comment at `:770-771` admits the labels repeat down the list | "Clip 1 · 2:31" as the title; Play as the row's default action; Reveal/Delete in a `.contextMenu` |
| 5.8 | Icon on a section header | `ScreenRecordingViews.swift:733` | Smell 6 | text-only header |
| 5.9 | **Five distinct panel backgrounds in one 295-line file** | `Workspace/ContextReviewSheet.swift:42` and `:62` (`.quaternary 0.45`, r8), `:140` (`.quaternary 0.35`, r10), `:214` (`orange 0.08`, r8), `:251` (`accent 0.06`, r8), plus a stroked rect at `:235` (r6) | four fill formulas and radii 6/8/10 with no shared token, and these banners render *inside* `inspectorSection` (`WorkspaceDetailViews.swift:88`, `:142`) — card in card. The worst container entropy in the app; see §10 for the full inventory | one `GroupBox` (or one token) for all of them; keep the orange tint only for the genuine failure state |
| 5.10 | Transcript actions as `.link` captions | `RecordingArtifactViews.swift:123`, `:128`, `:162`, `:445` (`.buttonStyle(.link).font(.caption)`) beside `.borderedProminent` at `:144`, `:405`, `:452` | the same surface uses the lightest and heaviest styles for comparable actions | `.bordered` for all of them, one prominent |

---

## 6. Project detail — `Sources/HallE/Workspace/ProjectIntelligenceViews.swift`, `ProjectDetailView.swift`

**Eye lands on:** a right-aligned "Refresh brief" button alone in the first row (`:22-29`), then a bordered
card, then a 2×2 grid of bordered boxes. **Should land on:** the brief.

| # | Issue | file:line | Why | Native replacement |
|---|---|---|---|---|
| 6.1 | A card above a grid of boxes, inside tabs, inside a split view | `HalleCard` `:32` above six `GroupBox`es (`dashboardSection` `:173-180`, used at `:56`, `:69`, `:75`, `:79`, `:87` and in `followUps` `:113`), two laid out 2-up at `:55` and `:74`; all inside `ProjectDetailTabs` (4 tabs, `Workspace/ProjectDetailTabs.swift:6-27`) inside the detail column | Smell 5 "card inception": four levels of chrome before content, and the 2×2 `HStack` grid is the gist's `minmax(280px,1fr)` pattern in SwiftUI | one column: `Text(title).font(.headline)` + content + spacing, a `Divider` only between major blocks; keep `GroupBox` for at most the brief |
| 6.2 | Five negative empty strings at once on a fresh project | `:47` "No brief yet", `:71` "None identified", `:77` "No next steps", `:81` "No agenda", `:90` "No activity" | an unprimed project is five boxes of nothing | one `ContentUnavailableView` with the "Refresh brief" action while there is no snapshot |
| 6.3 | A one-button pseudo-toolbar | `:22-29` | a row of chrome for one action | `.toolbar` item on the detail column |
| 6.4 | `.link` for an in-place disclosure | `:98-101` ("Show all N"), and again at `:161` | `.link` means navigation | `DisclosureGroup`, or a `.borderless` "Show more" |
| 6.5 | **Two adjacent buttons with identical labels** | `Workspace/ProjectDetailView.swift:26-27` and `:30-31`: both read "Project file" / "Archivo del proyecto", differing only in `systemImage` (`doc.richtext` vs `doc.text`) | a regression introduced by the copy pass, which renamed `PROJECT.md` and `CONTEXT.md` to the same string (earlier audit 5.23). The user cannot tell them apart | distinct labels ("Project file" / "Project context"), or one `Menu` holding both |

---

## 7. Settings — `Sources/HallE/Settings/**`, `Sources/HallE/AI/AISettingsView.swift`

**Eye lands on:** the search field at the very top of the sidebar (`SettingsView.swift:73-75`), then a
4-item sidebar, then a segmented control, then the form. **Should land on:** the pane list and the controls.

### 7.1 Two levels of navigation for 11 panes (the structural finding)

`Sources/HallE/Settings/SettingsView.swift:53-106` is a `NavigationSplitView` with a **4-item sidebar**
(`:83-85`) *and* a **segmented pane picker** in the detail (`:94-100`), over 11 panes
(`Sources/HallE/Settings/SettingsNavigation.swift:39-54`), hosted in a plain `NSWindow`
(`Sources/HallE/Settings/SettingsWindowController.swift:11-21`).

HIG, Settings → macOS (verified): *"Typically, a custom settings window contains a toolbar that includes
buttons for switching between views — called panes"*; *"use a noncustomizable toolbar that remains visible
and always indicates the active toolbar button"*; *"Update the window's title to reflect the currently
visible pane"*; *"Dim a settings window's minimize and maximize buttons"*; and, generally,
*"Minimize the number of settings you offer."*

Departures, each citable:
- Two navigation levels where the HIG describes one.
- `.navigationTitle(route.group.title)` (`SettingsView.swift:105`) names the **group**, so it reads "General"
  while the Reminders pane is showing — the inverse of the HIG rule. The window's own title is set once at
  init to "Settings" and never updated (`SettingsWindowController.swift:18`). Whether the `navigationTitle`
  reaches the `NSWindow` through `NSHostingView` at all is UNVERIFIED.
- `.miniaturizable` is in the style mask (`SettingsWindowController.swift:13`).
- A custom search `TextField` in the sidebar (`:73-75`) instead of `.searchable`.
- A 190–240pt sidebar (`:55`) inside an 820pt window (`:60`).

**Native replacement.** There is no `Settings` scene and no SwiftUI `App` (`main.swift:5-9`), and
`TabView(.tabBarOnly)` is macOS 15 — UNVERIFIED but assumed unavailable at this target. The AppKit way to get
the HIG's toolbar of panes is `NSTabViewController` with `tabStyle = .toolbar`, each tab an `NSHostingController`.
Two paths:
- **(a) smaller change:** delete `SettingsGroup`, the segmented picker and `groupSelection`; show the 11 panes
  as one flat sidebar `List` (System Settings style) with `.searchable`, titling the window after the pane.
- **(b) HIG-literal:** merge to ≤7 panes and host them in an `NSTabViewController(tabStyle: .toolbar)`.

Merge candidates, with evidence from the panes as read: `calendars` is one `Section` plus a refresh button
(`Settings/CalendarSettingsView.swift:14-39`) and the Account pane already links to calendars
(`Settings/PrivateAccountSettingsView.swift:29`) — merge. `notes` is two `Section`s
(`Settings/NotesSettingsView.swift:28`, `:47`) — merge into Privacy. `reminders` is three `Section`s
(`Settings/NotificationsSettingsView.swift:33`, `:85`, `:91`) — merge into General. `calls` is a real pane
with four `Section`s (`Settings/BrowserCallsSettingsView.swift:26`, `:49`, `:78`, `:97`) — **keep it
separate**; folding it into Recording would make that pane nine sections. 11 → 8.

**The real density problem is Transcription, not the pane count.** `Settings/TranscriptionSettingsView.swift`
has **eight** `Section(` sites — `:86`, `:102`, `:154`, `:189`, `:230`, `:311`, `:332` in the main `Form`,
plus `:377` in the on-device helper — three of which (`Section("ElevenLabs")` `:154`,
`Section("Deepgram")` `:189`, `Section("Speechmatics")` `:230`) are near-identical key/consent/status blocks.
Native fix: wrap each provider in a `DisclosureGroup`, collapsed unless it holds a key, so the pane opens as
account + provider + language instead of three parallel credential forms. I deliberately do **not**
recommend showing only the provider the `Picker` at `:103` selects: ADR 0005
(`docs/architecture/decisions/0005-speechmatics-transcription-fallback.md`, title only — UNVERIFIED) treats
Speechmatics as a fallback, so a second provider may need to be configurable while another is selected.
`Settings/PrivateAccountSettingsView.swift:38-43` has the mirror problem: five sub-section views
(`AccountAgentTokensSection`, `LegacyLibraryAdoptionSection`, `MacTranscriptArchiveSection`,
`LegacyNotesFolderSection`, and a `DisclosureGroup` for Mac calendars) stacked into one `Form`.

### 7.2 Per-pane noise

| # | Issue | file:line | Why | Native replacement |
|---|---|---|---|---|
| 7.2a | A section header repeating its only control's label | `SettingsView.swift:151-157` `Section("Language") { Picker("Language", …) }`; `AI/AISettingsView.swift:25-26` `Section(provider) { Picker(provider, …) }` | the word twice, two lines apart | drop the `Section`, or `.labelsHidden()` the control; a one-control section needs no header |
| 7.2b | Perpetual green-check status rows, in six panes | `Settings/RecordingSettingsView.swift:143-151`; `AI/AISettingsView.swift:75-79`; `Settings/TranscriptionSettingsView.swift:378-379` and `:423`; `Settings/BrowserCallsSettingsView.swift:136`; `Settings/NotesSettingsView.swift:50`; `Onboarding/OnboardingView.swift:248-251` (5 uses) | Smell 3: a badge for a normal, perpetual state, repeated across the whole Settings surface | `LabeledContent(name) { Text(status) }`; the glyph only on failure |
| 7.2c | A permanently disabled button | `Settings/RecordingSettingsView.swift:40-44` `.disabled(micStatus == .authorized)` | a control dimmed in the good case | show it only when permission is missing, as `Onboarding/OnboardingView.swift:109-118` already does |
| 7.2d | A section with no control | `Settings/RecordingSettingsView.swift:118-128` "What gets captured" holds one caption | Smell 7; the same shape the earlier audit flagged as 9.17 | `Section(footer:)`, or delete |
| 7.2e | Free caption rows instead of section footers | `Settings/RecordingSettingsView.swift:71-74`, `:89-90`, `:97-99`, `:112-113`; `AI/AISettingsView.swift:119-121`; `Settings/NotificationsSettingsView.swift:88`, `:97` | seven loose `Text(...).font(.caption)` rows inside grouped `Form` sections | `Section { … } footer: { Text(…) }` — the native slot, which also fixes indentation |
| 7.2f | Four controls crammed into one Form row | `AI/AISettingsView.swift:52-73`: SecureField + `.borderless` eye + "Paste" + "Save" | three button styles in one row; Paste duplicates ⌘V | field + Save; reveal as a trailing `.borderless` glyph; delete Paste |
| 7.2g | Title Case stragglers | `AI/AISettingsView.swift:217`; `Settings/NotificationsSettingsView.swift:60` | every other label is sentence case | "Test connection", "Send a test notification" |
| 7.2h | `Form`s mixing `Section` headers with `.headline` `Text` headers | `Shared/SharedMeetingsView.swift:19`, `:91`, `:147` (`Section`) vs `:118`, `:181`, `:283` (`.headline` `Text`) | two header idioms in one `Form` | `Section` only |
| 7.2i | Deep link rebuilds the whole Settings tree | `Settings/SettingsWindowController.swift:35-37` replaces `window.contentView` with a new `NSHostingView` | every deep link discards scroll position, search text and pane state | keep one hosting view and drive `SettingsView`'s route from outside |

---

## 8. Onboarding — `Sources/HallE/Onboarding/OnboardingView.swift`

**Eye lands on:** a 29pt rounded display headline (`:235`) — and then competes with three
`.borderedProminent` buttons. **Should land on:** the one next step.

| # | Issue | file:line | Why | Native replacement |
|---|---|---|---|---|
| 8.1 | **Three `.borderedProminent` buttons on step 0** | "Allow microphone" `:116`, "Record now" `:132`, "Continue" `:76` | macOS allows one default button per window; the user cannot tell which is the way forward | Continue stays prominent; the other two become `.bordered` |
| 8.2 | Three position indicators for two steps | app icon + "Imba-Context" `:50-51`; the two-capsule bar `:54-61`; a per-step `header` `:233-237` that repeats the capsule's word (`:44` and `:154` are both "Transcription") | the earlier audit asked for one; three remain | keep the labelled capsules; delete the icon/title row; let `header` carry a distinct sentence |
| 8.3 | A 29pt `.rounded` display font | `:235` `.font(.system(size: 29, weight: .semibold, design: .rounded))` | the only `.rounded` type and the only hard-coded display size in the app; reads as a different product | `.largeTitle` or `.title` |
| 8.4 | Tinted card around the audio test | `:229-230` `Color.accentColor.opacity(0.055)`, r14 | Smell 5; one of the nine panel backgrounds in §10, and the only r14 in the app | `GroupBox`, or spacing + a `Divider` |
| 8.5 | Decorative accent glyph column | `:239-247` `feature(...)`, accent `.title2` symbol in a 30pt frame, `.accessibilityHidden(true)`, used at `:148` | Smell 6: an icon the app itself declares meaningless | text only |
| 8.6 | `.buttonStyle(.plain)` for a real action | `:69-70` "Explore first" | `.plain` is not a macOS button affordance; beside `.bordered` Back and prominent Continue it reads as a label | `.bordered`, or `.link` if genuinely secondary |

---

## 9. Sign-in, shared meetings, account calendar

- `Sources/HallE/Agenda/AccountEntryView.swift:75-80`: three stacked paragraphs before the first control;
  only the first is load-bearing, the third is a Settings tour (Smell 7). **Eye lands on** a `.title.bold()`
  heading above three paragraphs; it should land on the sign-in control.
- `AccountEntryView.swift:50-57`: a second onboarding ("Connect your calendars") *after* onboarding, gated on
  its own `@AppStorage` flag, with the account email as a bare `.secondary` line (`:51`).
- `AccountEntryView.swift:22-26`: the black-on-yellow test banner is behind `DebugFixtures.accountFlow`, so it
  does not ship. No action; noted so it is not re-flagged.
- `Shared/SharedMeetingsView.swift` looked well-behaved in the structural grep — real `Form` + `Section`
  (`:18`, `:90`, `:91`, `:147`), errors as a conditional section (`:210-211`) — but I only read 45 grepped
  lines of 477, so this is an impression, not a verdict. The one problem the grep does establish is 7.2h.
- `Sources/HallE/Agenda/AccountAgendaView.swift` is a sheet that re-implements a window: a `.title2.bold()`
  header (`:30`), a `Divider` (`:34`), a `.headline` owner label (`:37`) and an ad-hoc button row
  (`:45-48`) — the same pseudo-toolbar pattern as 4.2, in a sheet. Native: `.toolbar` inside the sheet, and
  `.navigationTitle`. **Eye lands on** the window-style header; it should land on the meeting list.
- `Sources/HallE/Recording/NewRecordingWindowController.swift:70-131`: if the window survives §0.2, its two
  `.headline` field labels (`:73`, `:78`) should be a `Form` with `LabeledContent`, and its three control
  styles for peer actions — "Test Mac audio" bordered (`:100`), "Open audio recording settings" `.link`
  (`:108`), "Refresh open apps" `.link` (`:111`) — should collapse to one. **Eye lands on** the optional
  name field, which is the least important control on the window.

---

## 10. Cross-cutting counts (current tree)

- `.buttonStyle(` 120 sites: `.borderedProminent` 33, `.bordered` 44, `.borderless` 34, `.link` 38, plus
  `.plain` and automatic. Four weights with no consistent meaning is the single largest source of
  "generated UI" feel, and the `.link`-for-an-in-place-action habit is its most visible symptom.
- `.controlSize(` 53 sites, mostly `.small` — what makes the popover read as cramped.
- `systemImage:` 102 sites; a large share decorate headers and status lines rather than identify actions.
- **Nine ad-hoc panel backgrounds, six distinct fill formulas, radii 6/7/8/10/14, no shared token:**
  `Workspace/HalleUI.swift:40-41` (`primary 0.035`, r10, plus a stroke);
  `Workspace/ContextReviewSheet.swift:42` and `:62` (`.quaternary 0.45`, r8), `:140` (`.quaternary 0.35`, r10),
  `:214` (`orange 0.08`, r8), `:251` (`accent 0.06`, r8), `:235` (stroke only, r6);
  `Recording/RecordingArtifactViews.swift:414` (`orange 0.08`, r7 — same fill as `:214`, different radius);
  `Onboarding/OnboardingView.swift:230` (`accent 0.055`, r14);
  `Agenda/AccountAgendaView.swift:234` (`orange 0.08`, r6). Excluded as legitimately different:
  `Agenda/EventRowView.swift:58-59` (a row tint and clip) and `Recording/RecordingArtifactViews.swift:26`
  (`red 0.08`, the recording banner). One `GroupBox`, or one token, replaces the nine.
- `HalleStatusBadge` is down to 10 sites and most are correctly conditional (`WorkspaceRootView.swift:781`,
  `WorkspaceDetailViews.swift:125`, `:253`, `ProjectIntelligenceViews.swift:36`). The two that are not:
  `EventRowView.swift:111` (project id, §3.7) and `Workspace/ProjectDetailView.swift:153` (alias strength) —
  UNVERIFIED whether the latter is exceptional-only.
- `MetricPill` is gone (0 sites); `HalleCard` down to 2; `GroupBox` 1 helper, 6 uses.
- `HalleEmptyState` (13 sites) wraps `ContentUnavailableView` — the right native primitive, already in place.
  Route the two hand-built empty states (`WorkspaceRootView.swift:462-476`, `PopoverRootView.swift:278`) through it.
- No shadows, no gradients, no `symbolEffect`, no repeating animation anywhere in `Sources/HallE`. The Smell
  1/4/8 ornament problems really are absent (purple at three sites is the one exception). What remains is
  **structural**: containers, control-style entropy, duplicated navigation, and status rows that never change.

---

## 11. Top 30 changes, ranked by visible impact

Ranking weights how often a surface is seen: the popover and the menu bar are used daily, the Workspace most
days, project detail and Settings rarely.

| # | Change | file:line | Needs an owner decision? |
|---|---|---|---|
| 1 | Make "Start recording" start a recording: a plain `Button` on the default source, with a `Menu` for sources and "Record with options…"; the existing ad-hoc name panel already asks afterwards | `Workspace/WorkspaceModels.swift:778-780`; callers `MenuBar/PopoverRootView.swift:183`, `Workspace/WorkspaceRootView.swift:123`, `MenuBar/StatusItemController.swift:236`, `Onboarding/OnboardingView.swift:126` | ADR 0009 §9 is cited at `NewRecordingWindowController.swift:148` but the file does not exist — confirm |
| 2 | Make the consent answer start the clip; fold `.consent` into the Record-screen action | `Recording/Screen/ScreenRecordingViews.swift:461-464`, `:237`, `:615-646` | no — ADR 0011 requires the confirmation, not a dead-end |
| 3 | Give `.choosingSurface` a visible indicator, and stop returning to a mute idle when the picker is dismissed | `MenuBar/StatusItemController.swift:63-73`, `Recording/Screen/ScreenRecordingController.swift:312-320`, `ScreenRecordingViews.swift:426` | no |
| 4 | Popover: lift the record control out of the `.caption` row and make it the one prominent control; delete the duplicate Stop so only the banner's remains | `MenuBar/PopoverRootView.swift:181`, `:183`, `:186`; `Recording/RecordingArtifactViews.swift:62-65` | no |
| 5 | Delete `AgendaDayBar`; the month grid's selected day is the day selection | `Workspace/WorkspaceRootView.swift:319-354`, `:479` | no |
| 6 | Give `MonthGridView` one standard header (`‹ Month Year ›` + Today); delete both ad-hoc ones | `Agenda/MonthGridView.swift:42-57`; delete `MenuBar/PopoverRootView.swift:218-234`, `Workspace/WorkspaceRootView.swift:422-430` | no |
| 7 | Size the month grid to the weeks the month needs | `Agenda/MonthGridView.swift:22` | no |
| 8 | Distinguish today from selection (filled numeral vs filled cell) | `Agenda/MonthGridView.swift:79-86` | no |
| 9 | Replace the split button with a plain `Button` + a separate quality `Menu` | `Recording/Screen/ScreenRecordingViews.swift:588-609` | no |
| 10 | Drop four of five popover `Divider()`s | `MenuBar/PopoverRootView.swift:138`, `:140`, `:142`, `:298` | no |
| 11 | Popover footer: one "Open Imba-Context"; drop "Account calendar" and "Quit" | `MenuBar/PopoverRootView.swift:348-358` | no |
| 12 | Hide the screen-recording control and its caption while `.blocked` | `Recording/Screen/ScreenRecordingViews.swift:571-579`, `:536-543` | no |
| 13 | Delete "Never uploaded." from the control row | `Recording/Screen/ScreenRecordingViews.swift:48-50`, `:576` | no |
| 14 | Cut agenda-row controls to one icon button + the `…` menu; remove the row/menu duplicates | `Agenda/EventRowView.swift:124-204`, `:44` | no |
| 15 | Resolve the project **name** in the row badge and demote it to caption text | `Agenda/EventRowView.swift:111` | no |
| 16 | One menu item "Record screen" at the default quality; High as an Option alternate | `Recording/Screen/ScreenRecordingViews.swift:302`, `MenuBar/StatusItemController.swift:147-161`, `:172-179` | **yes** — ADR 0011 `:559-566` specifies a two-item control |
| 17 | Make the status-menu record item never silently open the popover | `MenuBar/StatusItemController.swift:259-265` | no |
| 18 | Replace purple with the recording red in all three places | `Recording/Screen/ScreenRecordingViews.swift:555`, `:662`, `MenuBar/StatusItemController.swift:69` | no |
| 19 | Move the title above the relative-time caption in the hero card and the inspector | `Agenda/AgendaView.swift:144-148`, `Workspace/WorkspaceDetailViews.swift:28-34`, `:64-65` | no |
| 20 | Toolbar: one label style, record leading and tinted, Settings out of the toolbar | `Workspace/WorkspaceRootView.swift:113-142` | no |
| 21 | Move the three in-content pseudo-toolbars into `.toolbar` | `Workspace/WorkspaceRootView.swift:501-509`, `:585-599`, `Workspace/ProjectIntelligenceViews.swift:22-29` | no |
| 22 | One panel recipe: replace the nine ad-hoc backgrounds (§10) with `GroupBox` or one token | `Workspace/ContextReviewSheet.swift:42`, `:62`, `:140`, `:214`, `:235`, `:251`; `Recording/RecordingArtifactViews.swift:414`; `Workspace/HalleUI.swift:40-41`; `Onboarding/OnboardingView.swift:230`; `Agenda/AccountAgendaView.swift:234` | no |
| 23 | Fix the two buttons labelled "Project file" | `Workspace/ProjectDetailView.swift:26-31` | no |
| 24 | Replace perpetual green-check status rows with `LabeledContent` across six panes | `Settings/RecordingSettingsView.swift:143-151`, `AI/AISettingsView.swift:75-79`, `Settings/TranscriptionSettingsView.swift:378-379`, `:423`, `Settings/BrowserCallsSettingsView.swift:136`, `Settings/NotesSettingsView.swift:50`, `Onboarding/OnboardingView.swift:248-251` | no |
| 25 | Onboarding: one `.borderedProminent`; `.bordered` for the other two | `Onboarding/OnboardingView.swift:76`, `:116`, `:132` | no |
| 26 | Collapse Transcription's three identical provider sections into `DisclosureGroup`s, collapsed unless a key is stored | `Settings/TranscriptionSettingsView.swift:154`, `:189`, `:230` | no |
| 27 | Flatten Settings to one navigation level and title the window after the pane | `Settings/SettingsView.swift:83-105`; `Settings/SettingsNavigation.swift:7-35`; `Settings/SettingsWindowController.swift:13`, `:18` | **yes** — (a) flat sidebar vs (b) `NSTabViewController(tabStyle: .toolbar)` |
| 28 | Collapse the project overview's `GroupBox` grid to one column; `ContentUnavailableView` while there is no brief | `Workspace/ProjectIntelligenceViews.swift:55`, `:74`, `:173-180`, `:32`, `:47`, `:71`, `:77`, `:81`, `:90` | no |
| 29 | Onboarding: delete the icon/title row, the 29pt `.rounded` font, the tinted test card and the `feature` glyph | `Onboarding/OnboardingView.swift:49-53`, `:235`, `:229-230`, `:239-247` | no |
| 30 | Move loose caption rows into `Section(footer:)`; delete the control-less section | `Settings/RecordingSettingsView.swift:71-74`, `:89-90`, `:97-99`, `:112-113`, `:118-128`; `AI/AISettingsView.swift:119-121` | no |

Below the cut, cheap and worth doing alongside: fix the untranslated month tooltip
(`Agenda/MonthGridView.swift:90`); change the row hover tint so it stops matching the card fill
(`Agenda/EventRowView.swift:58`); de-duplicate the people-sheet "Edit…" button and context menu
(`Workspace/WorkspaceRootView.swift:843`, `:846`); move the search footer's rebuild into the search field's
menu (`Workspace/WorkspaceRootView.swift:897-914`); the two Title Case labels (`AI/AISettingsView.swift:217`,
`Settings/NotificationsSettingsView.swift:60`); `.miniaturizable` on the Settings window
(`Settings/SettingsWindowController.swift:13`); precompute the month grid's per-day counts
(`Agenda/MonthGridView.swift:31-38`).

---

## 12. Coverage ledger

**Read in full on this branch:** `MenuBar/PopoverRootView.swift`, `MenuBar/StatusItemController.swift`,
`Recording/Screen/ScreenRecordingViews.swift`, `Workspace/WorkspaceRootView.swift`, `Workspace/HalleUI.swift`,
`Agenda/AgendaView.swift`, `Agenda/EventRowView.swift`, `Agenda/MonthGridView.swift`,
`Settings/SettingsView.swift`, `Settings/SettingsNavigation.swift`, `Settings/SettingsWindowController.swift` (1–45),
`Settings/RecordingSettingsView.swift`, `AI/AISettingsView.swift`, `Onboarding/OnboardingView.swift`,
`Recording/NewRecordingWindowController.swift`, `Recording/Screen/ScreenRecordingConsent.swift` (1–80),
`Recording/Screen/ScreenRecordingController.swift` (`:284-350` plus the API header),
`Recording/RecordingArtifactViews.swift` (1–92), `Recording/MeetingAudioPresentation.swift` (`:33-55`),
`Pipelines/RecordingCoordinator.swift` (`:40-80`),
`Agenda/AccountEntryView.swift` (1–120), `Workspace/WorkspaceDetailViews.swift` (1–330),
`Workspace/ProjectIntelligenceViews.swift` (1–135, `:173-192`), `Workspace/ProjectDetailTabs.swift` (1–70),
`main.swift`, and `docs/architecture/decisions/0011-meeting-screen-recording.md` (the Requirements, Options B,
Flow, Security, Consequences and Not-built sections).

**Structure read by targeted `grep -n` for `Section`/`Form`/`buttonStyle`/`headline`/card backgrounds, copy
not read line by line:** `Settings/TranscriptionSettingsView.swift`, `Settings/PrivacySettingsView.swift`,
`Settings/BrowserCallsSettingsView.swift`, `Settings/CalendarSettingsView.swift`, `Settings/NotesSettingsView.swift`,
`Settings/PrivateAccountSettingsView.swift`, `Settings/NotificationsSettingsView.swift`,
`Recording/RecordingArtifactViews.swift` (beyond line 92), `Workspace/ContextReviewSheet.swift`,
`Workspace/ProjectDetailView.swift`, `Agenda/AccountAgendaView.swift`,
`Recording/AdHocNamePanelController.swift`, `Shared/SharedMeetingsView.swift`, `MenuBar/MenuCopy.swift`,
`Workspace/WorkspaceModels.swift` (`:778-780` only). Findings drawn from these are limited to what the grep
printed; the copy inside them is covered by `docs/design/grafito/audit/desktop-smells.md`, with its stale
line numbers.

**Not opened at all:** `Recording/MeetingNotesView.swift`, `Recording/AudioImportCenter.swift`,
`Workspace/ProjectSyncStatusView.swift`, `Workspace/AccountTranscriptsView.swift`, `Workspace/DirectoryEditors.swift`,
`Agenda/AccountMeetingPhotoStrip.swift`, `Settings/AccountsSettingsView.swift`,
`Settings/MacCalendarSettingsSection.swift` and the other `Settings/*Section.swift` helpers,
`Google/GoogleEventEditor.swift`. Their structural smells are **unaudited, not absent**.

**UNVERIFIED:**
- Everything about rendered appearance: no build, no screenshots, no snapshot tooling in the repo.
- Whether `.menuStyle(.button)` + `primaryAction:` renders as a true split button on macOS 14 as the comment
  at `Recording/Screen/ScreenRecordingViews.swift:586-601` claims. Recommendation 9 is deliberately written so
  that it does not matter.
- Which of gates A–D the owner actually hit. Gate B (the picker) best matches the described outcome, but the
  owner's words name a quality prompt, which points at gate A or D.
- Whether `.navigationTitle` on an `NSHostingView` root reaches the `NSWindow` title at all.
- Whether `TabView(.tabBarOnly)` is macOS 15; I assumed so and recommended `NSTabViewController` instead.
- Whether `Workspace/ProjectDetailView.swift:153`'s alias-strength badge is conditional on a non-normal state.
- ADR 0009, cited at `Recording/NewRecordingWindowController.swift:148`, is absent from
  `docs/architecture/decisions/` (0001–0008, 0011, 0012 exist).
- HIG quotes were taken from `https://developer.apple.com/tutorials/data/design/human-interface-guidelines/<slug>.json`
  for `settings`, `popovers`, `the-menu-bar`, `menus`, `sidebars`; the rendered HTML pages return title-only to
  a plain fetch, so that JSON is the source for every HIG quote in this document.
- Which copy-pinning tests break. `Tests/HallETests/SpanishParityTests.swift` pins
  `StatusItemController.makeMenu` item-for-item per `docs/design/grafito/notes/mac-clean-popover.md`, so
  changes 16 and 17 will need test updates; I did not read the tests.
