# Mac UX change: what constrains it, and how to verify it

Read-only investigation. Nothing was built, run, installed or modified; no git state
changed. Every path below is repo-relative.

- **Tree:** worktree on branch `design/grafito`, HEAD `a9ab70b`, `git status --porcelain`
  **empty** (clean).
- `git merge-base main HEAD` is `a9ab70b` itself, so this branch is an **ancestor of
  `main`** — the Grafito commits are already on `main`, and `main` has moved ahead
  (`775216f` at the time of reading). Any line number taken from
  `docs/design/grafito/audit/mac-map.md` or `repo-rules.md` was written against
  `main@db0b5cd` and is **not** re-verified by those documents; every citation below was
  re-read at `a9ab70b`.
- The screen-recording split button is **not new on this branch**: `primaryAction` was
  introduced by `d741579` (2026-12-02), which is on `main`.

---

## 1. Rules that constrain this change

### 1.1 Which files carry rules

| File | What it binds |
| --- | --- |
| `CLAUDE.md` (7 lines) | Only a pointer: "Read @AGENTS.md and @docs/ci-policy.md before work." (`CLAUDE.md:3`) and the managed release-verification pointer (`:6`). |
| `AGENTS.md` (17 lines) | Actions spending (`:1-7`), release verification (`:9-13`), **model routing and independent review** (`:15-17`). |
| `GEMINI.md`, `.agents/rules/release-verification.md` | Same pointers. |
| `CONTRIBUTING.md` | `:7` "Run `make test` and `make app` on macOS with Swift 6. For UI/audio changes, **launch the packaged app and try the affected workflow**." `:10` "Use fictional fixtures… Preserve existing user data and keep cloud processing opt-in." |
| `docs/ci-policy.md` | `:8` "for styling, inspect the affected UI and run relevant checks… Run the affected critical E2E flow when behavior crosses UI/API/data boundaries." `:10` "Record the commit or working-tree state, command and result… A matching HEAD alone is insufficient in a dirty tree." `:23` forbids `[skip ci]`. |
| `docs/release-verification-policy.md` | `:11` "Save a local receipt **outside the candidate tree**… Check the candidate state again after execution." |
| `PRIVACY.md:33-35` | User-facing promises about the screen-recording flow (quoted in §1.4). |
| `docs/architecture/decisions/` | ADRs 0001–0008, 0011, 0012 (0009/0010 are on another branch per `decisions/README.md:17-18`). |

**There is no Imba-Context rule file about UI copy tone, calendar design or CHANGELOG
editing.** The `imba-console` `CLAUDE.md` that appears in an agent's session context is a
different repository and does not apply here. The Architecture Constitution lives in the
operator's global configuration, outside this repository; it is not a repo file and is
not quotable from here.

**Binding sentence on review** — `AGENTS.md:17`:

> "Assign repository implementation, multi-file fixes and UI polish primarily to Claude
> Code… For independent technical review, use an eligible provider distinct from the
> author/candidate rather than two models from the same provider, and follow the
> quota-handoff rules without silently substituting a required separate-provider gate."

`docs/operations/2026-12-04-codex-handoff.md:3` splits the work — "**Codex** has Play
Console, App Store Connect and Cloudflare access and does deploys, secrets, store
packaging… **Claude Code** implements UX/UI and backend" — and `:12-13` makes the review
gate concrete: "Independent review (required by `AGENTS.md`, different provider)… **Claude-on-Claude
review does not count.**" `:48` adds: "Never: raise Actions budget, use paid runners,
deploy production without the owner's go, or ship a build pointing at staging."

### 1.2 ADR 0011 — the binding text for the recording-start flow

`docs/architecture/decisions/0011-meeting-screen-recording.md`. Status (`:3-6`):

> "Date: 2026-12-02. Status: **Proposed.** Revision 2… The different-provider review
> required by `AGENTS.md` is **still owed**."

So the feature that ships today was implemented against an ADR that is **Proposed, not
Accepted**, and whose own slice table says (`:1149-1151`): "Status **Proposed**: none of
these should start before the owner accepts this ADR and the different-provider review is
done." That is a pre-existing process debt, not one this change creates.

Requirement, stated as binding (`:32-36`):

> "The video does **not** need to be high quality. Offer a quality choice, but the
> **default must be the lowest quality that still lets an AI read the page**… High
> definition happens **only** if the user picks it at the moment of recording, and that
> choice is **never remembered**."

Where the choice lives (`:425`, option B1, chosen at `:429`):

> "B1. At the moment of recording, Light preselected, not remembered | A two-item control
> beside the Record-screen action | **Exactly what the owner asked for.** HD cannot become
> the default by accident."

(`:426`) "B2. A persistent default in Settings… a sticky HD default is the one outcome the
owner excluded. **If it is ever added, the stored value must be *Light or ask*, never
*High*.**" — and `:1172` lists "No persistent quality default in Settings" under *Not built
in v1*.

The three steps of the flow (`:552-563`):

> "1. the **first time ever**, shows a one-time confirmation…
> 2. presents `SCContentSharingPicker` **opened in window mode**… so the user names the
> surface, each time, in the system's own UI;
> 3. shows a two-item quality control — **Light (recomendado)** and **Alta definición** —
> with **Light preselected every single time**… The chosen quality applies to **that clip
> only** and is not remembered anywhere."

Availability (`:545-550`):

> "**The action is only live while a meeting audio recording is running.** With no capture
> running it is visible but disabled, with one line of explanation… There is no screen-only
> session and no ad hoc meeting created for a clip."

Reversed owner decision (`:1211-1218`): "**A clip may *not* be recorded with no meeting
recording running.** The draft recommended allowing it… the decisions supplied to this
revision say the opposite, and they govern."

Security (`:1053-1060`): "**A one-time, first-use confirmation.** Before the very first
screen clip ever, Imba-Context shows a confirmation… It is acknowledged once and remembered as a
single boolean **in `OnboardingState`**, the established home for exactly this."

### 1.3 What a "one click starts recording with a default quality" change would and would not contradict

Classified one candidate change at a time:

| Candidate change | Contradicts? | Evidence |
| --- | --- | --- |
| (a) **One click records in Light**, quality still offered as a secondary affordance | **No.** This is what B1 asks for, and the popover already *intends* it: `Sources/HallE/Recording/Screen/ScreenRecordingViews.swift:588-600` is a `Menu(..., primaryAction:)` split button whose `primaryAction` (`:598-600`) calls `center.start(quality: .default)`; the comment at `:583-587` says so. Whether it behaves that way on screen is **UNVERIFIED** — see below. | ADR `:425`, `:559-563` |
| (b) A **remembered** quality, or a Settings default | **Yes.** `:36` "never remembered"; `:429`, `:1172`, `:1202-1204`. A Settings default would additionally need the value constrained to *Light / Ask*, per `:426`. | — |
| (c) **Dropping the first-use confirmation** to save a click | **Yes.** `:554`, `:1053-1060`. The confirmation is also an accepted finding of the 2026-12-02 independent review (`:1232-1236`). | — |
| (d) **Skipping the system picker** (capturing a guessed surface) | **Yes.** `:414` rejects A3 on privacy grounds; `:1194-1197` records the picker as an owner decision; `:1049` repeats it as the security mitigation. | — |
| (e) **Auto-starting the meeting audio** so one click can record a screen | **Yes**, and this is the trap a least-clicks redesign walks into. `:546-550` and `:1211-1218` forbid a clip without a running meeting recording and forbid creating an ad hoc meeting for one. Note the audio side is *also* multi-click today (§1.5), so the temptation is real. | — |

**Where the owner's reported failure can come from.** The owner describes a quality list
appearing and nothing recording until a quality is clicked. I did not run the app, so
**the runtime behaviour of the popover's split button is UNVERIFIED and is the prime
suspect**: `Menu(..., primaryAction:)` with `.menuStyle(.button)` is a split control *by
intent* (`ScreenRecordingViews.swift:583-601`), but if a click lands on its disclosure
half — or if the style degrades to a plain pull-down — the user sees exactly the two-item
list they described and records nothing. That cannot be settled by reading. **Nor can a
fixtures run settle it:** `ScreenRecorderCenter.installLive()` is at `AppDelegate.swift:123`,
*after* the fixtures early return at `:101`, and no meeting is recording under fixtures, so
only the `.blocked` or `.consent` affordances can be reached that way. Reproducing it needs
a real (or staging) build with a meeting recording actually running. UNVERIFIED whether
`DebugFixtures.load()` seeds any recording session at all (`Support/DebugFixtures.swift:24-…`
inserts accounts and events; I did not read it to the end).

Four further first clicks provably do not record, each for a different reason:

1. **First use, from the right-click status menu.** `Sources/HallE/MenuBar/StatusItemController.swift:259-265`: `startScreenClip` finds the consent gate at `.ask`, calls `showPopover()` and **returns without recording**. The comment at `:255-258` says this is deliberate, but from the user's seat a menu item did nothing visible except open a popover.
2. **First use, in the popover.** The `.consent` affordance (`ScreenRecordingViews.swift:563-564`) replaces the quality control with `ScreenRecordingConsentRow` (`:615`), whose collapsed "Record screen" button only toggles a disclosure: `:634-641` — `Button { expanded = true }`. Accepting is a *second* click (`:627-629`), and `grantConsent()` explicitly does **not** start the clip (`:459-464`). So the first screen recording costs at least three clicks.
3. **The status menu never offers a single "Record screen".** `ScreenRecordingViews.swift:295-303` returns `ScreenClipQuality.allCases.map(Item.record)`, so the menu always shows **two** peer items, "Record screen · Light" and "Record screen · High definition" (`:135-137`). There is no default-weighted entry and no submenu — two equal choices where the ADR asked for one preselected default.
4. **No meeting running** → `.blocked`: the same split button, `.disabled(model.affordance == .blocked)` (`ScreenRecordingViews.swift:571-580`, `:604`), with the reason rendered beneath it (`:536-543`) and pinned by `ScreenRecordingControllerTests.swift:24`. Correct per ADR, but it is the second commonest way a click produces nothing.

A fix for 1–3 that keeps Light as the one-click default is **inside** ADR 0011, not
against it. Removing (2) altogether, or making the menu's primary entry record Light with
HD demoted to a submenu, is the smallest change that is still ADR-compliant.

**Traceability defect worth fixing while here:** the source cites "ADR 0011 D2 / D3 / D4 /
D5 / D6 / D7 / D8" in **102 places** under `Sources/` — `AppDelegate.swift:121` ("D2"),
`:130` ("D5"), `:274` ("D8"), `MenuBar/StatusItemController.swift:45` ("D7"),
`Settings/PrivacySettingsView.swift:63` ("D7"), `Transcription/Transcript.swift:71` ("D6")
— but the ADR contains **no `D<n>` identifiers at all** (`grep -c '\bD[1-9]\b'` on the
ADR = 0; its decision is sectioned `§1`–`§8`, and `StatusItemController.swift:144` shows
the correct form, "ADR 0011 §2 and §4"). Every D-comment points at a numbering that does
not exist. The ADR file is **byte-identical on `main`** (`git diff HEAD main --
docs/architecture/decisions` is empty), so this is not branch drift; UNVERIFIED whether an
earlier revision used D-numbers.

### 1.4 Consent, privacy and copy that a redesign must preserve

`PRIVACY.md:33`:

> "During a meeting's audio recording, you can choose a window or display in the macOS
> picker and start a separate, silent video clip. Tell the participants before recording
> what they share. Imba-Context keeps the video in the meeting's folder on this Mac."

`PRIVACY.md:35`: "Imba-Context never uploads or analyzes the video." Any flow change that
removes the picker, adds audio to a clip, or uploads a clip makes these sentences false.
(The word "screen" does not appear in `PRIVACY.md`; the paragraph is at `:33-35`.)

**Implementation diverges from the ADR on consent storage.** ADR `:1058-1059` says the
boolean lives in `OnboardingState`; the code stores it in `UserDefaults.standard` under
`"screenRecordingConsentGranted"` via
`Sources/HallE/Recording/Screen/ScreenRecordingConsent.swift:24-27`. This matters for
verification (§3.4): fixtures do **not** isolate `UserDefaults`.

Consent copy is pinned verbatim in both languages
(`ScreenRecordingConsent.swift:49-104`), including "I told them — record" / "Ya les avisé:
grabar" (`:76-78`).

Quiet-launch rule, stated in code rather than in a policy file:
`Sources/HallE/Recording/Screen/ScreenCaptureBackendLive.swift:21-24` — Imba-Context never calls
`CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess`, "the app must not raise
a permission prompt of its own accord (the quiet-launch rule of PR #20)";
`AppDelegate.swift:120-123` repeats it for `installLive()`. ADR `:1081-1083` carries the
same rule. A UX change must not add a launch-time or window-open-time permission request.

### 1.5 The audio-recording start flow (same class of problem, no ADR against fixing it)

I found **no ADR** constraining how the meeting *audio* recording starts. Today:

- Status menu "Start recording…" → `StatusItemController.swift:236` →
  `WorkspaceNavigation.startRecording()` (`Sources/HallE/Workspace/WorkspaceModels.swift:778-780`)
  → `NewRecordingWindowController.shared.show()`.
- The popover's own Start button does the same (`MenuBar/PopoverRootView.swift:183`).
- That window (`Recording/NewRecordingWindowController.swift:37-131`) presents an optional
  title field, an audio-source picker, an explanation, a "Test Mac audio" button, a
  "Refresh open apps" link and a notice label, before a "Start recording" button at `:57`.

So *starting a meeting* is a menu click, a window, and a second click — with no safe
default path. Fixing this needs no ADR change; it is only pinned by copy tests (§2).

### 1.6 Calendar and copy

**No ADR constrains the calendar/agenda presentation.** ADR 0007 is about server paging
and account deletion (`0007-…:10`, `:28-29`), not layout. ADR 0012's calendar-adjacent
decisions are server-side (`0012-…:144-147` screen timeline;
`:149-150` "Copy (one tap, Markdown, most prominent), Download `.md`, and the OS share
sheet"). ADR 0008 is the Android Orbita shell.

Agenda behaviour that **is** pinned by tests rather than ADRs: the popover re-anchors to
today on every reopen (`MenuBar/StatusItemController.swift:101` posts
`.hallePopoverWillShow`; `PopoverRootView.swift:160-162` handles it;
`Tests/HallETests/PopoverPeriodSelectionTests.swift:18-54`), and "Week" is a rolling
7-day window starting at the anchor, deliberately not a calendar week
(`PopoverRootView.swift:113-118`). **A calendar-standards redesign that makes Week a
Mon–Sun calendar week changes behaviour the code documents as intentional** — worth an
explicit owner decision, and `PopoverPeriodSelectionTests.swift:54` (`weekShiftMovesThe
AnchorByWholeWeeks`) will need rewriting.

Copy rule: there is no tone document. English+Spanish parity is mandatory, but it is
enforced only over **hand-enumerated** string lists — a new string nobody adds to a suite
is checked by nothing (§4).

### 1.7 What the repo's process requires to change an ADR

**No file in the repository defines an amendment procedure.** What the repository
demonstrates:

- **Amendment in place, with a revision marker.** ADR 0011 was revised without a new
  number: `:3-6` declares "Revision 2, applying the owner requirements and accepted review
  findings", and `:1228-1249` is a *Review record* listing revision 1, the 2026-12-02
  independent review ("changes requested"), what each finding changed, and what is still
  owed.
- **New ADR for a reversal.** `0006-public-app-and-authorized-fallback.md:3`: "Supersedes
  the explicit-only routing decision in ADR 0005."
- **The index is written as the record of status, not as a gate.**
  `decisions/README.md:5`: "The ADRs themselves are the record — this file only lists
  them." That README is stale: it says 0011 is "**Not on `main`**" (`:19`) while the file
  is in this tree, and it does not list 0012.
- **Independent review is the one hard gate**, and it is a *different provider* gate
  (`AGENTS.md:17`), repeated by ADR 0011 at `:5-6` and `:1245-1249`: "Do not treat this
  ADR's own reasoning, or a review by a model of the same family as the author, as
  discharging it."

**Practical reading:** a change in the (a) class needs no ADR change — it implements B1
better. A change in classes (b)–(e) needs a revision to ADR 0011 (or a superseding ADR)
**plus** an owner decision recorded in it **plus** a review by a provider other than the
author, and ADR 0011 is still Proposed and still owes its first such review.

---

## 2. Tests that pin UI flow or copy

109 files under `Tests/HallETests/`. The ones a popover / agenda / recording / onboarding /
settings change will hit:

### 2.1 Screen recording

| File | What it pins |
| --- | --- |
| `ScreenRecordingUITests.swift` | `:20-23` the consent gate's two states. `:25-35` **`theFirstUseConfirmationReplacesTheQualityMenu`** — with `hasConsent: false` the affordance *must* be `.consent`, "the menu is unreachable until the reminder is answered". `:51-64` the full state→affordance table. `:99-102` `ScreenClipQuality.allCases.first == .light` and `.default == .light`. `:104-112` the exact quality labels in both languages ("Light · about 11 MB per minute" / "Ligera · unos 11 MB por minuto"). `:124-151` the clip summary line, word for word, both languages, and that it names no app and no path. `:155-168` the session-delete sentence. `:175-210` every control string translated (24 strings). `:214-219` the confirmation must contain "never uploaded" / "Nunca se sube" and "Tell the people". |
| `ScreenRecordingUIWiringTests.swift` | `:38-79` the delete confirmation's clip count comes from the folder, not from `session.screenClips`. `:100-120` the UI must drive the **installed** controller (`ScreenRecorderCenter.install`), re-resolved on every read. |
| `ScreenRecordingControllerTests.swift` (20 tests) | `:16` Store build has no screen recording. `:24-44` the "start the meeting first" reason, bilingual. `:54` no meeting → refuses to start. `:118` **the offset is measured after the picker, not before** — pins that a picker step exists. `:135` a meeting ending while the picker is up stops the clip. `:175` **`highDefinitionIsNeverRemembered`**. `:193` dismissing the picker leaves no trace. `:250-282` stopping the meeting finalizes a running clip, and finalizing before the audio stops "is what the UI should call". |
| `ScreenRecorderPresetTests.swift` (20 tests) | The two presets' geometry, bitrate and H.264 settings (`:23-142`), the disk floors and their bilingual messages (`:171-200`), `:213` display capture requires the excluding filter, `:226` **the >2000-point display hint shows only for large displays**. |
| `ScreenRecordingLifecycleTests.swift`, `ScreenClipModelTests.swift`, `ScreenRecorderRecoveryTests.swift`, `ScreenRecorderWriterTests.swift`, `ScreenRecorderEngineTests.swift`, `ScreenRecordingNoticeTests.swift`, `ScreenRecordingNoticeWiringTests.swift`, `ScreenRecordingNoticeIntegrationTests.swift` | Model, numbering, recovery, writer and the artifact notice. Not UI, but they fail if the clip model or the stop ordering moves. |

### 2.2 Popover, status item and main menu

| File | What it pins |
| --- | --- |
| `SpanishParityTests.swift:33-53` | **The exact, ordered list of status-menu item titles in both languages**, as a literal array of 13 strings. Adding, removing or renaming any status-menu item fails this. Note the assertion is made with `screen: nil` (the default), so it covers the pre-ADR-0011 menu shape only — the screen items are not in the array. |
| `SpanishParityTests.swift:56-79` | The recording-state menu, again as literals. |
| `SpanishParityTests.swift:82-91` | Key equivalents must not move with language: `["", "", "", "w", "", "", ",", "r", "", "q"]`. **Inserting a menu item shifts this array.** |
| `SpanishParityTests.swift:96-108` | The status item's accessibility description for idle / recording / screen-recording. |
| `SpanishParityTests.swift:113-129` | The main menu, as literal title arrays in both languages. |
| `PopoverPeriodSelectionTests.swift` | `:18-44` reopening the popover lands on today from any browsed day or month; `:44-53` idempotent on the current day; `:54` week shifts by whole weeks. |

### 2.3 Workspace, settings, onboarding, projects

| File | What it pins |
| --- | --- |
| `SettingsNavigationTests.swift` (343 lines) | Settings has **exactly four places** (`:25`); every pane has exactly one home (`:31`); every legacy identifier and deep link still resolves (`:50-166`); search terms in both languages (`:196-240`); **pane titles stay short enough for the segmented picker** (`:290`); identifiers never move with the language (`:336`). |
| `OnboardingStateTests.swift` | `:47` only the first-ever launch opens a window; `:52-66` the "finish setup" offer appears only while something is missing and is remembered once dismissed; `:67` stored keys stay compatible with earlier builds. |
| `WorkspaceUXTests.swift` | `:8` route identity and presentation; `:53` English and Spanish resources resolve. |
| `RecordingsFilterBarTests.swift` (176 lines) | Every filter-bar label as a word, in both languages, idle and chosen, plus the truncation rule (`:123-151`). A restyle of that bar will touch these. |
| `ProjectDetailTabTests.swift`, `MeetingHeroCardRefreshTests.swift`, `WorkspacePlacesTests.swift`, `PublicWorkspaceTests.swift`, `SetupReadinessTests.swift` | Four project tabs and their migration; the hero card's reminder re-read; workspace places; public defaults; setup readiness. |
| `RecordingAndCallCopyTests.swift`, `TranscriptionRecordingCopyTests.swift`, `NotificationsCallsAICopyTests.swift`, `WorkspaceAccountsCopyTests.swift`, `SharedMeetingsCopyTests.swift` | Bilingual copy suites for the recording banner, settings panes, reminders/calls/AI, workspace/accounts and shared meetings. |
| `MacCalendarTests.swift` | Mac calendar selection, disconnect, revoked permission, booking conflicts, Teams link parsing — **data, not layout**; a calendar *visual* redesign does not touch them. |

### 2.4 Tests that read source or build files as text (break on refactors, not on behaviour)

Three, confirmed by what each file actually references: `PermissionStringsTests.swift`
(`:20` `#filePath`, `:69` reads `scripts/build.sh`), `PrivateHTTPTests.swift` (`:38` reads
`Sources/HallE`, `:82` `#filePath`) and `ProjectSyncTests.swift` (`:353` `#filePath`).
`AudioImportTests.swift` and `ProdReadinessMacTests.swift` matched my first grep only on
`contentsOfDirectory` over a temp dir (`ProdReadinessMacTests.swift:90`) and do **not**
read repository source.

Specifically: `PermissionStringsTests.swift:19-22` walks up from `#filePath` to the repo
root; `:33-42` asserts `NSAudioCaptureUsageDescription` does not name WhatsApp, contains
"Imba-Context" and "consent"; `:46-63` asserts the four usage keys exist in
`BundleResources/Info.plist` and in **both** `BundleResources/{en,es}.lproj/InfoPlist.strings`,
that English matches the base plist exactly, and that Spanish differs; `:68-73` asserts
`scripts/build.sh` still contains `InfoPlist.strings` and `$locale.lproj` — i.e. **editing
the build script's resource staging can fail a test**.

---

## 3. How to build and look at the app without touching real data

Everything in this section is **documented, not executed**. I did not build or run
anything. Treat every command as UNTESTED here.

### 3.1 The debug hooks, and one that does not work as the old map says

All of them are read from `ProcessInfo.processInfo.environment`. **Only the fixtures
switch is `#if DEBUG`-gated**, and the gating is narrower than it looks — I checked the
`#if` lines in each file:

- `#if DEBUG`: `Support/DebugFixtures.swift:11-17` (`isActive`), `Support/AppPaths.swift:19-27`
  and `:113-117` (the data-dir and caches redirect), `Agenda/AccountAgendaModel.swift:30-50`,
  the whole of `Support/DebugAccountService.swift:1-48`, and `AppDelegate.swift:20-28`
  (the Deepgram migration ops).
- `#if !MAC_APP_STORE` (so **alive in a release direct-download build**):
  `AppDelegate.swift:30-76`, which is where `HALLE_DEBUG_AUDIO_PROCESSES` and
  `HALLE_DEBUG_CAPTURE_WHATSAPP` live.
- **No conditional compilation at all**: `AppDelegate.swift:148`, `:177`, `:186-195`
  (`SHOW_SETTINGS`, `SHOW_POPOVER`, `SHOW_WORKSPACE`), `MenuBar/StatusItemController.swift:32`
  and `:106` (the popover pin and float), `MenuBar/PopoverRootView.swift:101`
  (`POPOVER_MODE`), `Settings/SettingsView.swift:15` (`SETTINGS_TAB`) — these files contain
  no `#if` lines whatsoever.

So in a **release** build: `SHOW_*`, `POPOVER_MODE` and `SETTINGS_TAB` still work, but
`HALLE_DEBUG_FIXTURES=1` produces a **half-state** — no sample data, no sign-in bypass and
**the real `~/Library/Application Support/Hall-e`**, yet the raw env checks at `:148` and
`:177` still suppress the onboarding window, the refresh scheduler and call detection. Do
not set `HALLE_DEBUG_FIXTURES=1` on a release build expecting isolation; it gives the
opposite. (In a DEBUG fixtures run, `:148` and `:177` are unreachable anyway — the early
return at `:101` comes first.)

| Variable | Effect | Where |
| --- | --- | --- |
| `HALLE_DEBUG_FIXTURES=1` (DEBUG only) | Inserts sample accounts/meetings (`DebugFixtures.swift:19-22`, loaded at `AppDelegate.swift:91`); bypasses sign-in (`DebugFixtures.swift:10`); **redirects Application Support to a temp dir** (`Support/AppPaths.swift:19-27`) and Caches under it (`:113-117`); takes the early return at `AppDelegate.swift:93-102`, which opens the Workspace window and skips the whole recovery/sync/`installLive()` path; suppresses the account refresh loop unless `HALLE_DEBUG_ACCOUNT_FLOW=1` (`:93-95`). |
| `HALLE_DEBUG_DATA_DIR=<path>` | Overrides the fixture root; without it the root is `$TMPDIR/Imba-Context-Preview-<pid>` | `AppPaths.swift:21-23` |
| `HALLE_DEBUG_SHOW_POPOVER=1` | Sets `popover.behavior = .applicationDefined` instead of `.transient` (`MenuBar/StatusItemController.swift:32-33`), raises the popover window to `.floating` (`:106-108`), and shows it at launch (`AppDelegate.swift:98-100` under fixtures, `:190-192` otherwise) |
| `HALLE_DEBUG_POPOVER_MODE=day\|week\|month` | Initial popover tab | `MenuBar/PopoverRootView.swift:100-103` |
| `HALLE_DEBUG_SHOW_WORKSPACE=1` | Opens the Workspace window | `AppDelegate.swift:193-195` |
| `HALLE_DEBUG_SHOW_SETTINGS=1` | Opens Settings | `AppDelegate.swift:187-189` |
| `HALLE_DEBUG_SETTINGS_TAB=<section id>` | Preselects a Settings pane, resolved by `SettingsSection.resolve(identifier:)` | `Settings/SettingsView.swift:13-18` |
| `HALLE_DEBUG_ACCOUNT_FLOW=1` + `HALLE_DEBUG_ACCOUNT_ORIGIN` + `HALLE_DEBUG_ACCOUNT_CERT` | Synthetic account service | `Support/DebugFixtures.swift:9`, `Support/DebugAccountService.swift:17-20` |
| `HALLE_DEBUG_AUDIO_PROCESSES=1`, `HALLE_DEBUG_CAPTURE_WHATSAPP=<secs>` | Diagnostics that run and `exit(0)`; **`CAPTURE_WHATSAPP` actually records audio** (`AppDelegate.swift:46-74`) — never set it for screenshots. Gated `#if !MAC_APP_STORE`, **not** `#if DEBUG`, so they are live in a shipped direct-download build | `AppDelegate.swift:30-76` |
| `HALLE_STAGING=1` (build-time) | Separate bundle id `cl.gabriel.hall-e.staging`, separate Application Support, Keychain service and preference domain | `scripts/build.sh:20-27`, `Support/AppPaths.swift:5-15`, pinned by `Tests/HallETests/StagingIsolationTests.swift:7-38` |

**Correction to `docs/design/grafito/audit/mac-map.md:158-159`:** under
`HALLE_DEBUG_FIXTURES=1` the delegate takes an **early `return` at
`AppDelegate.swift:101`**, before the block at `:186-195`. So with fixtures on,
`HALLE_DEBUG_SHOW_SETTINGS=1` and `HALLE_DEBUG_SHOW_WORKSPACE=1` have **no effect** —
Workspace is opened unconditionally at `:97`, and Settings can only be opened by clicking
the gear in the popover header (`PopoverRootView.swift:202`) or by right-click menu
→ Settings. `HALLE_DEBUG_SETTINGS_TAB` still applies once the window opens, because it is
read in `SettingsView.init` (`SettingsView.swift:15`). Without fixtures the two hooks do
work, but then the app runs against the **real** `~/Library/Application Support/Hall-e`.
A one-line fix (moving the `:186-195` block above the early return) would make the Settings
window screenshot-able in an isolated run; that is a source change and out of scope here.

### 3.2 Can the binary run unsigned from `.build`?

- `swift build` produces a bare executable at `.build/debug/HallE`. There is no `.app`;
  `scripts/build.sh:95` assembles `dist/Imba-Context.app` and ad-hoc-signs it
  (`:16-17` default `SIGNING_MODE=adhoc`, `SIGN_ID=-`; signing at `:144-150`).
- AppKit is bootstrapped manually (`Sources/HallE/main.swift:5-9`) with
  `.accessory` policy, so an unbundled run should still produce a menu-bar item and no
  Dock icon. Resource loading falls back to `Bundle.module` when there is no
  `Contents/Resources/HallE_HallE.bundle` (`Support/Localization.swift:67-74`), so
  `Localizable.strings` resolve from the build directory.
- **The Makefile explicitly warns against it.** `Makefile:63-64`: "Always launch via
  LaunchServices (`open`) — notifications/TCC break when the executable is run directly."
  Expect no working user notifications and TCC attribution to the **launching terminal**,
  not to Imba-Context, in a direct run. For visual-only checks of the popover/workspace that is
  acceptable; for anything touching microphone, calendar or screen capture it is not.
- `Bundle.main.bundleIdentifier` is `nil` in an unbundled run (it is logged at
  `AppDelegate.swift:78`). `AppPaths.bundleID` still resolves to the production constant
  (`AppPaths.swift:7-12`), so the picker's self-exclusion list is unaffected; what
  `UserDefaults.standard` resolves to with a nil bundle id is **UNVERIFIED**.
- `make install` / `make run` are **not** a safe option: they replace
  `/Applications/Imba-Context.app`, refuse while Imba-Context is running (`Makefile:51-61`) and run
  `scripts/check-account-release.py mac`, which demands a public production
  `HALLE_ACCOUNT_ORIGIN` and a real Google client id
  (`scripts/check-account-release.py:27-33`).

**Recommended: build a bundled `.app` rather than running the raw binary.**
`CONFIG=debug` is supported (`scripts/build.sh:18`); `BUILD_DIR` / `--scratch-path` keep
SwiftPM out of the shared `.build` (`:73-76`); the bundle lands at `dist/Imba-Context.app` with
the executable renamed to `Contents/MacOS/Imba-Context` (`:95-98`). `HALLE_STAGING=1` gives a
separate bundle id, Application Support directory and Keychain service (`:20-27`,
`AppPaths.swift:5-15`, pinned by `StagingIsolationTests.swift:7-38`), and because
`UserDefaults` is keyed on the bundle id it should also separate the preference domain —
**separate from production, but shared with any "Imba-Context Staging" the owner already has
installed**, and the test at `StagingIsolationTests.swift:18` names only Application
Support and the Keychain service, not preferences. `HALLE_STAGING=1` also makes
`make install` skip the account-release check (`Makefile:57-59`), though installing is not
needed for screenshots.

**A working precedent exists for the scratch-path part:**
`docs/design/grafito/notes/mac-clean-integrate.md:270-274` records
`swift build --scratch-path …/.build-grafito` and `swift test --scratch-path … -j 4`
reaching exit 0 on this branch's final tree — so the out-of-tree scratch path is tested,
even though nothing in the repo records a *launched* verification run.

### 3.3 Permission prompts a run would trigger

- **Launch: none, by design.** `AppDelegate.swift:104-108` adopts an existing notification
  authorization but never asks; `:120-123` installs the screen-recording engine without
  asking; `ScreenCaptureBackendLive.swift:21-24` never calls
  `CGRequest/PreflightScreenCaptureAccess`. Under fixtures, sync, call detection and the
  account loop are all suppressed (`AppDelegate.swift:93-102`, `:177-182`).
- **Calendar:** `NSCalendarsFullAccessUsageDescription` is declared
  (`PermissionStringsTests.swift:12-17`); whether anything requests it under fixtures is
  **UNVERIFIED** — do not exercise calendar settings in an isolated run.
- **Microphone / system audio:** only on an explicit record action. Do not press Start in
  a verification run.
- **Screen recording:** only when the content-sharing picker is presented, i.e. only after
  three deliberate clicks.
- **`screencapture` itself needs Screen Recording permission for the calling terminal**,
  granted once in System Settings → Privacy & Security. If window ids are obtained through
  System Events / `osascript`, that is a **second, different** prompt — Accessibility —
  also against the terminal.

### 3.4 What fixtures do *not* isolate

- **`UserDefaults`.** `Sources/HallE/Models/AppPreferences.swift:6` is
  `UserDefaults.standard`, and the file's own header (`:3`) says "domain
  cl.gabriel.hall-e". `HALLE_DEBUG_FIXTURES` redirects **only** Application Support and
  Caches (`AppPaths.swift:19-27`, `:113-117`). So a fixtures run can read and write the
  user's real preferences — including `screenRecordingConsentGranted`
  (`ScreenRecordingConsent.swift:24-27`), `appLanguage`, onboarding flags and the project
  tab selection. **`HALLE_STAGING=1` is the only mechanism in the repo that moves the
  preference domain.**
- **Keychain.** Not touched by the fixtures switch; `StagingIsolationTests.swift:18`
  confirms the staging bundle is what separates the Keychain service.

Consequence for this audit's purpose: to check the *first-use* screen-recording flow you
would otherwise have to clear a real preference key. Build with `HALLE_STAGING=1` instead.

### 3.5 A concrete sequence (UNTESTED — do not run without the owner's go-ahead)

```sh
cd <worktree>
SCRATCH="$TMPDIR/halle-ux"            # anywhere outside the worktree
mkdir -p "$SCRATCH/build" "$SCRATCH/data" "$SCRATCH/shots"

# Debug + staging bundle, built into a scratch path so the shared .build is untouched.
CONFIG=debug HALLE_STAGING=1 BUILD_DIR="$SCRATCH/build" ./scripts/build.sh
# -> dist/Imba-Context Staging.app, executable Contents/MacOS/Imba-Context

# Launch with the hooks. `open --env` exists (man open, "--env" example), but passing
# these specific variables through LaunchServices is UNVERIFIED; the repo's own usage
# comments (AppDelegate.swift:33, :46) show direct execution of the bundled binary
# instead, which the Makefile:63-64 comment warns breaks notifications and TCC.
open -n --env HALLE_DEBUG_FIXTURES=1 \
        --env HALLE_DEBUG_DATA_DIR="$SCRATCH/data" \
        --env HALLE_DEBUG_SHOW_POPOVER=1 \
        --env HALLE_DEBUG_POPOVER_MODE=month \
     "dist/Imba-Context Staging.app"

# Capture. The repo's own worked example is docs/store/mac-screenshots/provenance.md:9-15:
#   "screencapture -x -o -l 58064; -o omits the window shadow", with the window named by
#   Quartz window ID plus owner PID.
screencapture -x -o -l <quartz-window-id> "$SCRATCH/shots/popover-month.png"
```

**How to get `<quartz-window-id>` is an open question.** `provenance.md:11` records a
Quartz ID and the owning PID but not the command that produced them. `osascript` /
System Events exposes AppKit window indexes, not Quartz IDs, and would itself need an
Accessibility (not Screen Recording) TCC grant for the terminal — so that route is
**UNVERIFIED and probably wrong**. A `CGWindowListCopyWindowInfo` one-liner is the usual
answer, but note that the app deliberately never calls that API
(`ScreenCaptureBackendLive.swift:20`); using it from a *separate* helper is fine, from
Imba-Context it is not. Settle this before relying on the sequence.

Workspace is opened automatically by the fixtures path (`AppDelegate.swift:97`), so it
needs no hook; capture its window id the same way. **Settings cannot be opened by an env
var while fixtures are on** (§3.1) — click the gear in the popover header
(`PopoverRootView.swift:202`), then re-run `screencapture -l` for the new window. There is
**no hook at all** for Onboarding, the New Recording window, the ad-hoc name panel or the
standalone Shared Meetings window; those need clicks.

Record, per `docs/ci-policy.md:10` and `docs/release-verification-policy.md:11`: the HEAD
SHA, the clean/dirty state, the exact command, and the resulting file paths — in a receipt
**outside** the worktree.

### 3.6 Existing scripts

**No script in `scripts/` launches the app or captures screenshots.** `scripts/` holds
`build.sh`, `release.sh`, `release-ci.sh`, `package-dmg.sh`, `package-mac-app-store.sh`,
`verify-release.sh`, `smoke-install.sh`, `check-install-version.sh`,
`check-account-release.py`, `make-cert.sh`, `generate-icons.py`, `fix-toolchain.sh`,
`version.sh`, `release-notes.sh`, `imba-e2e/`, and `scripts/tests/` (four shell tests, run
by `make script-tests`: `check-install-version-test.sh`, `release-notes-test.sh`,
`entitlements-test.sh`, `build-signing-mode-test.sh`). The only capture recipe anywhere in
the repo is the prose in `docs/store/mac-screenshots/provenance.md:9-15`. Adding
`scripts/ux-shots.sh` would be a genuine gap-filler.

---

## 4. Localisation: how strings work and the rule

Two mechanisms, with a clear split:

1. **`PublicUICopy.text(english, spanish)`** —
   `Sources/HallE/Support/CommunityLinks.swift:31-33`, returning one of two inline
   literals based on `isSpanish` (`:26-29`), which resolves `"system"` against
   `Locale.autoupdatingCurrent`. The language comes from `AppPreferences.appLanguage`
   unless a `@TaskLocal languageOverride` is installed (`:15-19`). **This is the dominant
   mechanism** — essentially all new UI copy, including every string in
   `ScreenRecordingCopy` and `ScreenRecordingConsent`.
2. **`L10n.text(key)`** — `Support/Localization.swift:50-62`, resolving a key against
   `<lang>.lproj` inside the resource bundle, falling back to the key itself as the value.
   Backed by `Sources/HallE/Resources/{en,es}.lproj/Localizable.strings`, **41 lines
   each**. Used sparingly (e.g. `PopoverRootView.swift:203` `common.settings`).
   `AppResources.bundle` (`Localization.swift:67-74`) prefers
   `Contents/Resources/HallE_HallE.bundle` so a signed bundle resolves correctly.
3. **System permission dialogs** are a third path: `BundleResources/Info.plist` plus
   `BundleResources/{en,es}.lproj/InfoPlist.strings`, staged by `scripts/build.sh:115-121`
   (not by SwiftPM).

Language changes live, without relaunch: `AppLanguageStore.language.didSet` posts
`.halleAppLanguageChanged` (`Localization.swift:21-30`); AppKit objects that bake copy in
rebuild on it (`AppDelegate.swift:86-90` for the main menu), and the popover is keyed on
the language so SwiftUI rebuilds it (`PopoverRootView.swift:151-152`).

**Parity enforcement, as actually written.** `SpanishParityTests` does not read the
`.strings` files; it renders through `PublicUICopy.$languageOverride.withValue(...)`
(`SpanishParityTests.swift:26-28`) and compares **literal expected arrays** for the status
menu (`:39-51`), the recording menu (`:61-71`), key equivalents (`:90`), the status item's
accessibility description (`:103-107`) and the main menu (`:121-128`). The per-area suites
(`ScreenRecordingUITests.swift:175-210`, `RecordingAndCallCopyTests`,
`TranscriptionRecordingCopyTests`, `NotificationsCallsAICopyTests`,
`WorkspaceAccountsCopyTests`, `SharedMeetingsCopyTests`,
`SettingsNavigationTests.swift:241-275`) assert, per string: non-empty in English,
non-empty in Spanish, and **`english != spanish`**. Every list is written by hand, so the
suites catch an *untranslated* string only if someone adds it to a list.

**There is no key-set parity test over the two `Localizable.strings` files.** The only
check is `WorkspaceUXTests.swift:53-60`, which asserts a single key
(`L10n.text("workspace.today")` → "Today" / "Hoy"). It also writes
`AppPreferences.appLanguage` directly (`:54-58`) rather than using the `@TaskLocal`
override, against the convention the other suites state — a latent parallel-execution
hazard.

**The rule a developer must follow:**

1. Write the string as `PublicUICopy.text("English", "Español")` — never a bare literal in
   a view, and never English-only. Use `L10n.text` only for a key that already exists in
   both `.strings` files.
2. Never let the two renderings be identical: `english != spanish` is asserted, so even a
   near-cognate must be translated (a deliberate false positive risk on words like "OK").
3. Add the new accessor to the relevant suite's string list (e.g.
   `ScreenRecordingUITests.swift:176-202`) — the suites enumerate strings by hand and do
   not discover them.
4. Never read the language by writing `AppPreferences.appLanguage` in a test; use
   `PublicUICopy.$languageOverride.withValue`, because suites run in parallel
   (`ScreenRecordingUITests.swift:12-16` states exactly this).
5. Identifiers (settings section ids, menu key equivalents, notification category ids)
   must **not** move with the language — `SettingsNavigationTests.swift:336`,
   `SpanishParityTests.swift:82-91`.
6. A new system permission string must be added to `BundleResources/Info.plist` **and**
   both `InfoPlist.strings`, with English matching the plist exactly
   (`PermissionStringsTests.swift:46-63`).

---

## 5. Status item / popover lifecycle — why UI changes here are risky

`Sources/HallE/MenuBar/StatusItemController.swift`.

1. **The popover's hosting controller is built once, for the app's lifetime**
   (`:35`, and the comment at `:97-100`: "The popover keeps one hosting controller for the
   app's lifetime, so its SwiftUI state survives every close"). Every `@State` in
   `PopoverRootView` therefore persists across closes — which is exactly why the reopen
   has to be announced explicitly (`:101` posts `.hallePopoverWillShow`;
   `PopoverRootView.swift:160-162` resets to today). **Any new popover state must decide
   what it does on reopen**, or it will silently keep a stale value for days.
2. **The popover is `.transient`** (`:32-33`) **except** under `HALLE_DEBUG_SHOW_POPOVER=1`,
   where it becomes `.applicationDefined` and `.floating` (`:106-108`). So **the debug
   screenshot mode does not exercise the one behaviour that breaks real flows**: a
   transient popover closes the instant another app takes focus — including the instant
   `SCContentSharingPicker` appears. The code says so at `:45-47` and `:144-146`, and
   `ScreenRecordingViews.swift:472-476` explains that the status item is "the only
   indicator left once the transient popover closes behind the system picker". A reviewer
   screenshotting with the hook on will not see the close.
3. **Work started from a popover button survives the popover closing.** The actions are
   detached `Task { await center.start(...) }` on `ScreenRecordingCenter.shared`, a
   `@MainActor @Observable` singleton (`ScreenRecordingViews.swift:588-600`,
   `:444-451`), and the center re-renders views through a `revision` counter plus a
   `.halleScreenRecordingChanged` notification (`:477-480`). So the clip keeps recording,
   but **the view that started it is gone**, and the only feedback left is the status item
   (`StatusItemController.swift:40-42`, `:63-73`: purple tint + `rectangle.on.rectangle`)
   and the right-click menu's Stop item (`:147-161`). A redesign that moves the recording
   indicator *into* the popover and out of the status item would remove the only feedback
   a user has mid-call.
4. **The right-click menu is attached and immediately detached** around a synthetic click
   (`:197-201`, and again at `:186-189`): `statusItem.menu = menu; button.performClick(nil);
   statusItem.menu = nil`. This is load-bearing — leaving the menu attached would stop left
   click from toggling the popover. `makeMenu` is deliberately a static, state-in /
   `NSMenu`-out function so its copy can be asserted without a status bar (`:111-115`), and
   `SpanishParityTests` depends on that signature.
5. **There are two different menus.** Signed out (and not recording), `showMenu()` returns
   a two-item stub (`:182-190`) and never reaches `makeMenu`. The screen-recording items
   are passed in as `screen: .live()` (`:195`) and are appended only when
   `!screen.items.isEmpty` (`:147`), with `ScreenRecordingMenuState.items`
   (`ScreenRecordingViews.swift:295-303`) returning `[]` for the Mac App Store build,
   `[.stop]` while a clip runs, `[.unavailable]` with no meeting, and otherwise **one item
   per quality**.
6. **The status item image carries the only VoiceOver announcement of recording state**
   (`:53-56`), pinned by `SpanishParityTests.swift:96-108`. Replacing the SF Symbols with
   custom artwork must preserve `accessibilityDescription` and the `isTemplate` rule at
   `:59` (the red dot is drawn as-is; the other two take `contentTintColor`).
7. **`setRecordingIndicator` re-reads rather than trusting its argument** (`:63-68`),
   because both the audio and the clip notifications land on the same handler. A new
   indicator state must be added here, not in a caller.
8. **`AppDelegate` keeps the only strong reference** (`statusItemController` set at
   `AppDelegate.swift:96` and `:142`); on the fixtures path the delegate returns at `:101`,
   so anything added after that line does not run in a fixtures screenshot session.

---

## Drift against `main`

`git diff --stat HEAD main` over `docs/architecture/decisions`, `AGENTS.md`, `CLAUDE.md`,
`docs/ci-policy.md`, `docs/release-verification-policy.md`, `PRIVACY.md`,
`Tests/HallETests`, `Sources/HallE/MenuBar` and `Sources/HallE/Recording/Screen` shows
**only five new test files on `main`** (`AuditFindingsRegressionTests.swift`,
`SharedProjectsTests.swift`, and additions to `CloudFallbackPolicyTests.swift`,
`DurableCapturePipelineTests.swift`, `ProdReadinessMacTests.swift`; 2113 insertions, 0
deletions). **No ADR, policy, privacy or Mac UI file differs**, so every binding quotation
above is current on `main` as well as here. The new `AuditFindingsRegressionTests.swift`
(974 lines) was **not read**; it may pin further behaviour.

## Unverified / not checked

- **No build, no run, no screenshot.** The whole of §3 is a documented procedure, not a
  tested one. Specifically unverified: that `open --env` delivers these variables to the
  app; how to obtain the Quartz window id; the behaviour of the popover's split button on
  screen (§1.3), which is the owner's actual complaint.
- Whether `UserDefaults.standard` resolves to a usable domain for an unbundled
  `.build/debug/HallE` run, and whether the staging build's preference domain really
  follows its bundle id (inferred, not tested).
- Whether any code path requests calendar access under `HALLE_DEBUG_FIXTURES=1`.
- Whether `DebugFixtures.load()` seeds a recording session (so whether a fixtures run can
  ever reach the `.start` affordance).
- Whether an earlier revision of ADR 0011 used the `D<n>` identifiers that 102 source
  comments cite.
- Test rows in §2 marked by file name plus suite comment — `ScreenRecordingLifecycleTests`,
  `ScreenClipModelTests`, the recovery/writer/engine/notice suites, `WorkspacePlacesTests`,
  `PublicWorkspaceTests`, `SetupReadinessTests` and the five bilingual copy suites — were
  identified from their `@Suite` names and headers, not read assertion by assertion.
- Of the sibling notes, I read only `mac-clean-popover.md:240-269` and
  `mac-clean-integrate.md:270-274` (the build/test evidence quoted in §3.2).
  `mac-clean-integrate.md` (1283 lines), `mac-clean-record-workspace.md`,
  `mac-clean-settings-projects.md` and `docs/design/grafito/audit/desktop-smells.md` were
  not read in full. `docs/user-stories-qa-matrix.md` and `docs/validation/` were not read.
- `docs/user-stories-qa-matrix.md` and `docs/validation/` were not read.
