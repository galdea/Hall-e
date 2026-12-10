# macOS desktop UI map for the Grafito restyle (`/Users/Gabriel/Hall-e`, main @ db0b5cd)

Read-only investigation; nothing was built, run or modified. Anything I could not confirm from files is marked UNKNOWN or UNVERIFIED. Paths are relative to `/Users/Gabriel/Hall-e` unless absolute.

## 1. Shape of the app

- **Lifecycle:** AppKit owns it; there is no SwiftUI `App`, `WindowGroup`, `Settings` or `MenuBarExtra` scene. `Sources/HallE/main.swift:5-9` bootstraps `NSApplication` with `.accessory` policy, and `BundleResources/Info.plist:25` sets `LSUIElement`.
- **AppKit vs SwiftUI:** AppKit is only shells (window controllers, `NSPopover`, `NSStatusItem`, `NSMenu`, `NSAlert`, open/save panels). All content is SwiftUI hosted through `NSHostingView` / `NSHostingController`. 55 files import SwiftUI and 51 import AppKit, many for non-UI reasons.
- **Appearance:** nothing is forced. There are zero hits for `NSAppearance`, `.appearance =`, `preferredColorScheme` or `colorScheme` in `Sources/HallE`, so the app follows the system light/dark setting.
- **Custom fonts:** none. No `Font.custom`, `NSFont(name:`, `CTFontManager`, `ATSApplicationFontsPath`, or .ttf/.otf files.
- **Previews and snapshots:** none. No `#Preview`, `PreviewProvider`, `ImageRenderer`, or snapshot library.

## 2. Surface inventory

### Hosted surfaces (the eight root hosting sites)

| # | Surface | Shell (file:line) | Root view | Shows |
|---|---|---|---|---|
| 1 | Menu-bar status item | `MenuBar/StatusItemController.swift:12`, image at `:51-61`, tint at `:69` | SF Symbols | Idle, recording (red) and screen-clip (`.systemPurple`) states |
| 2 | Popover, 460x620 | `StatusItemController.swift:29-35` | `PopoverRootView` (`MenuBar/PopoverRootView.swift:101`) | Clock header, next meeting with Join, start/stop recording, `ScreenRecordingControl`, Day/Week/Month agenda, footer; signed-out stub at `:130-139` |
| 3 | Workspace window, 1180x760 | `Workspace/WorkspaceWindowController.swift:58-59` | `WorkspaceRootView` (`Workspace/WorkspaceRootView.swift:45`) | Three-column `NavigationSplitView`: Today / Recordings / Projects (`WorkspaceModels.swift:10`), toolbar search, record button, top banners |
| 4 | Settings window, 820x600 | `Settings/SettingsWindowController.swift:11-19`, `:36` | `SettingsView` (`Settings/SettingsView.swift:6`) | Sidebar of 4 groups plus a segmented pane picker |
| 5 | Onboarding window, 720x690 | `Onboarding/OnboardingWindowController.swift:8`, `:23` | `OnboardingView` (`Onboarding/OnboardingView.swift:10`) | Two steps (Microphone, Transcription) with app icon header and step bar |
| 6 | New Recording window, 560x510 | `Recording/NewRecordingWindowController.swift:9`, `:24` | private `NewRecordingView` (`:37`) | Title, audio source, output check, start |
| 7 | Ad-hoc name panel, 420x170 | `Recording/AdHocNamePanelController.swift:17`, `:42` | private `AdHocNameView` (`:95`) | Floating non-activating `NSPanel` asking for a recording name |
| 8 | Devices & shared meetings window, 900x760 | `Shared/SharedMeetingWindowController.swift:21-34` | `SharedMeetingsView` (`Shared/SharedMeetingsView.swift:7`) | Pairing QR, devices, shared meetings; also embedded as the Settings "Devices" pane |

Workspace and Settings are both wrapped by the sign-in gate `AccountEntryView` (`Agenda/AccountEntryView.swift:6`, sign-in views at `:70` and `:107`). It has a black-on-yellow test banner at `:24`.

### Settings panes (`SettingsView.swift:109-126`, routes in `Settings/SettingsNavigation.swift:7-66`)

| Group | Panes |
|---|---|
| General | `GeneralSettingsView` (`SettingsView.swift:142`), `RecordingSettingsView` (`RecordingSettingsView.swift:20`), `BrowserCallsSettingsView` (`:5`), `NotificationsSettingsView` (`:14`) |
| Transcription & AI | `TranscriptionSettingsView` (`:35`), `AISettingsView` (`AI/AISettingsView.swift:4`) |
| Account | `PrivateAccountSettingsView` (`:4`), `CalendarSettingsView` (`:4`), `SharedMeetingsView` |
| Privacy & data | `NotesSettingsView` (`:8`), `PrivacySettingsView` (`:5`) |

Sub-sections live in `AccountsSettingsView`, `LinkedGoogleCalendarsView`, `MacCalendarSettingsSection`, `AccountAgentTokensSection`, `MacTranscriptArchiveSection`, `LegacyLibraryAdoptionSection`, `LegacyNotesFolderSection` and `EarlierMacProjectsSection`. All 18 `.formStyle(.grouped)` uses are in this area.

### Workspace content views

- `Workspace/WorkspaceRootView.swift`: `TodayWorkspaceView` `:410`, `ProjectsWorkspaceView` `:494`, `RecordingsWorkspaceView` `:573`, `PeopleDirectorySheet` `:801`, `WorkspaceSearchResultsView` `:873`, `FinishSetupRow` `:269`, `AttentionSection` `:358`.
- `Workspace/WorkspaceDetailViews.swift`: `MeetingInspectorView` `:52`, `RecordingDetailView` `:208`, `ActionDetailView` `:446`, `PersonDetailView` `:472`, `VaultDocumentDetailView` `:508`.
- `Workspace/ProjectIntelligenceViews.swift`: `ProjectOverviewDashboard` `:9`, `ProjectKnowledgeView` `:235`, `ProjectAssistantView` `:262`, `ProjectSourcesView` `:373`.
- `Workspace/ProjectDetailView.swift` (`:7`, `:66`, `:126`), `Workspace/ContextReviewSheet.swift` (three banner/card views at `:5`, `:71`, `:157`), `Workspace/ProjectSyncStatusView.swift`, `Workspace/AccountTranscriptsView.swift`.
- `Recording/RecordingArtifactViews.swift`: `RecordingPromptBanner` `:10`, `RecordingTransportView` `:94`, `TranscriptReaderView` `:208`, `MeetingArtifactPanel` `:514`.
- `Recording/Screen/ScreenRecordingViews.swift` (`:527`, `:653`, `:690`), `Recording/MeetingNotesView.swift`.
- `Agenda/AgendaView.swift` (`MeetingHeroCard` `:116`), `Agenda/EventRowView.swift`, `Agenda/MonthGridView.swift`, `Agenda/AccountMeetingPhotoStrip.swift`.

### Sheets and popovers (SwiftUI)

- **Workspace root:** `WorkspaceRootView.swift:83` (`GoogleEventEditor`), `:86` (`AccountAgendaView`), `:259`, `:555-556` (`ProjectEditorView`), `:606`, `:609`, `:850-851` (`PersonEditorView`).
- **Workspace detail:** `WorkspaceDetailViews.swift:154` (`MeetingProjectChooser`), `ProjectDetailView.swift:48`, `:166`, `ProjectIntelligenceViews.swift:432`, `ProjectSyncStatusView.swift:26`, `AccountTranscriptsView.swift:72`.
- **Agenda:** `AccountAgendaView.swift:90`, `:96`, `AccountTranscriptImport.swift:60`, `EventRowView.swift:80`.
- **Other:** `SharedMeetingsView.swift:276-277`, `PrivateAccountSettingsView.swift:56` (`AccountDeletionSheet`), `LinkedGoogleCalendarsView.swift:59`, `AudioImportCenter.swift:254`.
- **The one SwiftUI popover:** `Transcription/AccountShareLinkControls.swift:49`.
- About 20 `.alert` / `.confirmationDialog` sites, which are system-drawn.

### System-drawn surfaces that tokens cannot restyle

- **`NSAlert`:** `Pipelines/RecordingCoordinator.swift:199`, `Recording/AdHocNamePanelController.swift:71`, `:85`, `Recording/MeetingAudioPresentation.swift:37`, `:56`, `Recording/CallDetectionCoordinator.swift:110`, `:123`, `:143`, `:157`, `Shared/SharedMeetingCoordinator.swift:481`, `FeatureHooks/AppFeatureHooks.swift:72`, `Persistence/AppDatabase.swift:32`, `Obsidian/ObsidianURIOpener.swift:38`, `RecordingArtifactViews.swift:402`, `MeetingNotesView.swift:100`.
- **Open/save panels:** `AccountsSettingsView.swift:53`, `AudioImportCenter.swift:105`, `ProjectIntelligenceViews.swift:474/496/504/518`, `VaultAccess.swift:18`, `AccountMeetingPhotoStrip.swift:209`, `TranscriptShareActions.swift:263`, `MeetingNotesView.swift:94`.
- **Menus:** `AppDelegate.swift:310-331` (main menu), `StatusItemController.swift:119`, `:183` (status menu).
- **Other:** user notifications; the HTML strings in `Google/LoopbackServer.swift:106` and `Briefing/BriefingRenderer.swift:35`, which carry their own CSS colours.

## 3. How styling is done today

- **Only shared styling file:** `Sources/HallE/Workspace/HalleUI.swift` (65 lines).

| Type (line) | What it does | Use sites outside the file |
|---|---|---|
| `HalleUI` (`:3-6`) | `cornerRadius = 10`, `sectionSpacing = 18` | 1 |
| `HalleStatusTone` (`:8-19`) | Maps tones to system colours | 7 |
| `HalleStatusBadge` (`:21`) | Capsule badge | 18 sites in 10 files |
| `HalleCard` (`:34`) | `Color.primary.opacity(0.035)` fill plus `.separator` stroke | 4 |
| `HalleEmptyState` (`:45`) | Empty-state wrapper | 12 |
| `MetricPill` (`:55`) | Metric pill | 4 |

- **`extension Color { init?(hex:) }`** at `Settings/AccountsSettingsView.swift:92-104` is only a hex parser. It is used for calendar dots at `CalendarSettingsView.swift:32` and `EventRowView.swift:99`.
- **No theme or token layer.** There are no custom `ButtonStyle`, `LabelStyle` or `ToggleStyle` types. The only `ViewModifier`s are non-visual (`AudioImportSupport`, `SharedClockReader`).
- **Colours are almost all semantic system colours:**
  - `.foregroundStyle(.secondary)` 270, `.red` 34, `.orange` 26, `.green` 4, `.tertiary` 5, `.purple` 2.
  - `Color.accentColor` 19, `Color.secondary` 8, `Color.primary` 6, `Color.orange` 6.
  - Materials at 3 sites: `AudioImportCenter.swift:248`, `WorkspaceRootView.swift:916` (`.bar`), `AccountTranscriptRemoval.swift:191`.
- **Hard-coded colour literals in view code: effectively zero.** The hex strings found are data, not UI: the account palette at `Google/GoogleAccountManager.swift:9` (includes `#8B5CF6` violet), `Sync/MacCalendarProvider.swift:184`, `Support/DebugFixtures.swift`, and `Briefing/BriefingDesignProfile.swift:20-21`.
- **Fonts are all system text styles:**
  - `.caption` 241, `.callout` 73, `.headline` 36, `.caption2` 30, `.title2` 20, `.subheadline` 10, `.title3` 8.
  - Three explicit `.system(size:)` uses (32, 29 rounded, body monospaced), `.monospacedDigit()` 17, `.monospaced()` 6.
- **Radii:** 8 (x10), 6 (x8), 10 (x3), 12 (x2), 7, 2, 14; `Capsule()` x3.
- **Controls are stock:** `.borderedProminent` 33, `.borderless` 30, `.link` 24, `.plain` 22, `.bordered` 11, `.controlSize(.small)` 47, `.roundedBorder` text fields 10, segmented pickers 5.
- **Motion and effects:** zero gradients, shadows, blurs, `symbolEffect` or repeating animations. No emoji matches from my grep (the emoji range grep partly errored in zsh, so treat that as UNVERIFIED).

### Styling call sites per file (top 25)

These count colour/foreground/background/fill/stroke/tint, font, and radius/shape modifiers. They are mostly semantic, not literals.

| Total | Colour | Font | Radius | File (under `Sources/HallE/`) |
|---|---|---|---|---|
| 72 | 36 | 35 | 1 | `Workspace/ProjectIntelligenceViews.swift` |
| 54 | 26 | 26 | 2 | `Recording/RecordingArtifactViews.swift` |
| 49 | 23 | 18 | 8 | `Workspace/ContextReviewSheet.swift` |
| 48 | 22 | 24 | 2 | `Onboarding/OnboardingView.swift` |
| 46 | 23 | 23 | 0 | `Settings/TranscriptionSettingsView.swift` |
| 44 | 22 | 22 | 0 | `Workspace/WorkspaceRootView.swift` |
| 42 | 25 | 17 | 0 | `Shared/SharedMeetingsView.swift` |
| 38 | 16 | 21 | 1 | `Agenda/AccountAgendaView.swift` |
| 37 | 19 | 18 | 0 | `Workspace/WorkspaceDetailViews.swift` |
| 30 | 16 | 14 | 0 | `Settings/BrowserCallsSettingsView.swift` |
| 28 | 12 | 13 | 3 | `Recording/AudioImportCenter.swift` |
| 28 | 10 | 18 | 0 | `MenuBar/PopoverRootView.swift` |
| 27 | 10 | 17 | 0 | `Recording/Screen/ScreenRecordingViews.swift` |
| 19 | 8 | 11 | 0 | `Recording/NewRecordingWindowController.swift` |
| 19 | 6 | 13 | 0 | `Workspace/ProjectSyncStatusView.swift` |
| 19 | 10 | 9 | 0 | `Settings/RecordingSettingsView.swift` |
| 18 | 9 | 9 | 0 | `Settings/MacCalendarSettingsSection.swift` |
| 18 | 9 | 6 | 3 | `Agenda/AccountMeetingPhotoStrip.swift` |
| 17 | 7 | 10 | 0 | `Agenda/AccountEntryView.swift` |
| 16 | 9 | 5 | 2 | `Agenda/EventRowView.swift` |
| 15 | 7 | 8 | 0 | `Transcription/AccountShareLinkControls.swift` |
| 14 | 7 | 7 | 0 | `Settings/NotesSettingsView.swift` |
| 14 | 6 | 3 | 5 | `Workspace/HalleUI.swift` |
| 13 | 6 | 7 | 0 | `Settings/NotificationsSettingsView.swift` |
| 13 | 5 | 8 | 0 | `Workspace/AccountTranscriptsView.swift` |

## 4. Resources and icons

- **SwiftPM resources** (`Package.swift:21-26`): `Resources/en.lproj`, `Resources/es.lproj`, `Resources/CallCaptureExtension`, `Resources/GentleRing.wav`. They land in `HallE_HallE.bundle`.
- **Bundle assembly** (`scripts/build.sh`): copies every `*.bundle` into `Contents/Resources`, then a required-resource loop fails the build if a listed file is missing. It also stages `BundleResources/<locale>.lproj/InfoPlist.strings`, `Info.plist` and `AppIcon.icns`.
- **Adding fonts touches three places:** the `Package.swift` resources list, the required-resource loop in `scripts/build.sh`, and `THIRD_PARTY_NOTICES.md` (IBM Plex Sans and Martian Mono licences).
- **Font format is UNVERIFIED.** The prototype assets are `.woff2` variable fonts (`/private/tmp/claude-501/s/296468733538/scratchpad/proto/assets/`). Whether CoreText registers woff2 directly is not confirmed; TTF/OTF originals may be needed.
- **App icon:** `BundleResources/AppIcon.icns` (885 KB) is generated by `scripts/generate-icons.py` (needs Pillow). It composes the Android launcher art `android/app/src/main/res/drawable-nodpi/hall_e_launcher_full.webp` over the colour in `android/app/src/main/res/values/ic_launcher_background.xml`.
  - The Mac icon is therefore coupled to the Android art (the robot).
  - The rejected branch changed `ic_launcher_background.xml` (3 lines) but did not change `BundleResources/` or the script, so the checked-in `.icns` on main is unaffected.
- **Menu-bar icon:** not an asset. SF Symbols `calendar.badge.clock`, `record.circle.fill` and `rectangle.on.rectangle` (`StatusItemController.swift:51-61`), with `.systemRed` / `.systemPurple` tint at `:69`.
- **In-app logo:** none. Onboarding shows `NSApplication.shared.applicationIconImage` plus the text "Hall-e" (`OnboardingView.swift:51-52`).

## 5. Build, run, test

- **Toolchain:** Swift 6.2.4 with Xcode at `/Applications/Xcode.app`; the package is tools 6.0, language mode v5, macOS 14+. The only dependency is GRDB (`Package.resolved`; a checkout already exists in `.build/checkouts`, otherwise it needs network once).
- **`make build`** runs `swift build` (debug). **`make test`** runs three shell tests in `scripts/tests/`, then `swift test`.
- **Test suite:** 109 test files, about 1,065 `@Test`/`func test` declarations, Swift Testing in 106 files and XCTest in 2.
- **Test secrets/network:** I found no test that needs secrets or live network. URLs are string fixtures, and `MacArchiveBackupDryRunTests.swift:9` is gated on `HALLE_PRIVATE_BACKUP_DRY_RUN`. Keychain use in tests was not exhaustively audited: UNVERIFIED.
- **Duration: UNKNOWN.** I did not build, because `.build/` lives inside the repo and its `.lock` / `build.db` were touched at 20:28-20:29 today, so another agent may be using it. The only evidence is `.github/workflows/release.yml`: `timeout-minutes: 35`, `swift test -j 4`.
- **`make app`** runs `scripts/build.sh`: release config, ad-hoc signed with `BundleResources/Release.entitlements` (audio-input, calendars). It needs no certificate or secrets.
  - `SIGNING_MODE=local-cert` (after `make cert`) keeps TCC grants across rebuilds; ad-hoc makes macOS re-ask each build.
- **`make install` / `make run` are not harmless.** They replace `/Applications/Hall-e.app`, refuse while Hall-e is running, and run `scripts/check-account-release.py mac`. That script requires `HALLE_ACCOUNT_ORIGIN` (public production HTTPS), `ALLOW_PACKAGED_ACCOUNT_ORIGIN=1` and `HALLE_GOOGLE_DESKTOP_CLIENT_ID`. `HALLE_STAGING=1` skips that check and builds "Hall-e Staging".
- **CI:** `release.yml` triggers only on tags `v*` and `workflow_dispatch`. A restyle needs local checks only under `docs/ci-policy.md`.

### Visual verification

There is no snapshot tooling, but there is a headless debug path. It is `#if DEBUG` only (`Support/DebugFixtures.swift:11-17`), so it is dead in `make app`, whose default is `CONFIG=release`. Use `CONFIG=debug ./scripts/build.sh` or run `.build/debug/HallE` directly; the direct run is UNTESTED by me.

| Env var | Effect | Where |
|---|---|---|
| `HALLE_DEBUG_FIXTURES=1` | Sample data, sign-in bypass, sync suppressed, temp data dir | `Support/AppPaths.swift:18-26`, `AppDelegate.swift:91-100` |
| `HALLE_DEBUG_DATA_DIR` | Overrides the fixture data dir | `AppPaths.swift:21` |
| `HALLE_DEBUG_SHOW_WORKSPACE=1` | Opens the Workspace window | `AppDelegate.swift:193` |
| `HALLE_DEBUG_SHOW_SETTINGS=1` | Opens Settings | `AppDelegate.swift:187` |
| `HALLE_DEBUG_SETTINGS_TAB=<section id>` | Picks the Settings pane | `SettingsView.swift:15` |
| `HALLE_DEBUG_SHOW_POPOVER=1` | Pins and floats the popover for screenshots | `StatusItemController.swift:30-33`, `:104` |
| `HALLE_DEBUG_POPOVER_MODE=day\|week\|month` | Picks the popover tab | `PopoverRootView.swift:106` |
| `HALLE_DEBUG_ACCOUNT_FLOW=1` | Synthetic account flow | `DebugFixtures.swift:9` |

- **Capture** would be `screencapture -l <windowID>`, which needs Screen Recording permission for the calling terminal.
- **No hook exists** for Onboarding, New Recording, the ad-hoc name panel, or the standalone Shared Meetings window (the Devices pane is reachable with `HALLE_DEBUG_SETTINGS_TAB=devices`).
- **Offscreen PNG is possible in principle:** `NSHostingView` plus `bitmapImageRepForCachingDisplay` / `cacheDisplay`, or `ImageRenderer`, from a test or a debug hook. The catch is that the root views read singletons (`AppState.shared`, `AccountAgendaModel.shared`, `RecordingService.shared`, `AppDatabase.shared`). Rendering them in `swift test` without the fixture data dir is UNVERIFIED and risks touching real app-support data. A debug-only env hook that renders each root to PNG is the safer seam.

## 6. Smallest seam for Grafito

Tokens alone will not reach most of the UI: there are almost no literals to replace, and `HalleUI.swift` types have only about 45 use sites, against roughly 270 `.secondary` and 470 system text styles. I would do it in four layers.

1. **Force one appearance.** Set `NSApp.appearance = NSAppearance(named: .darkAqua)` at launch in `AppDelegate`. Grafito is a single dark palette, so this makes every system-drawn surface (alerts, menus, panels, popover chrome, grouped Forms, sheets) at least dark and coherent. Nothing forces an appearance today.
2. **Grow `HalleUI.swift` into the token file** (or add `Sources/HallE/Support/Grafito.swift` beside it):
   - Colours: bg `#313338`, surfaces `#3d4046` / `#484b52`, fg `#eef0f3`, dim `#bfc3ca`, faint `#adb2ba`, blue `#60a5fa`, red `#ff4d4d`, paper `#f6f4f0`, ink `#1d1a17`.
   - Radii: 14 / 16 / 24 / 28 / pill.
   - Font accessors plus a one-time `CTFontManagerRegisterFontsForURL` call.
   - Button styles: paper pill (primary), raised pill, quiet chip.
   - Re-point `HalleStatusTone`, `HalleCard` (drop the stroke: depth by tone), `HalleStatusBadge` and `MetricPill`. That restyles about 45 sites for free.
3. **One root modifier, `.grafitoRoot()`**, setting `.tint`, default `.font`, `.foregroundStyle` and background. Apply it at the eight hosting sites listed in section 2 (Settings has two call sites, `:19` and `:36`). Set `window.backgroundColor` and titlebar treatment in the same controllers.
   - UNVERIFIED: whether `.sheet` / `.popover` content inherits it (sheets are separate windows; expect to re-apply at the roughly 25 sheet roots or via a wrapper).
   - UNVERIFIED: whether `.formStyle(.grouped)` backgrounds can be overridden centrally (probably `.scrollContentBackground(.hidden)` per Form, 18 sites).
4. **Per-site work for what does not inherit:**
   - Explicit `.font(.caption)` etc. keep San Francisco. I believe semantic text styles cannot be remapped globally to a custom family, so about 470 sites need either a mechanical replace to token fonts or a decision to keep SF on desktop. That is an owner decision.
   - `.borderedProminent` (33) should move to the paper-pill style.
   - Radii 6/8/10 (about 25 sites) should move to tokens.
   - `.purple` at `ScreenRecordingViews.swift:555`, `:662` and `.systemPurple` at `StatusItemController.swift:69` are the only purple in the UI.
   - The yellow banner at `AccountEntryView.swift:24`.

**Not reachable by tokens:** `NSAlert`, open/save panels, both `NSMenu`s, system confirmation dialogs, notifications. The status item needs a new template image if the IMBA mark replaces SF Symbols. The app icon needs new art via `generate-icons.py`, and it is coupled to the Android launcher art.

**Wordmark:** `imba-wordmark.js` is polyline geometry (`STROKES`, `DOTS`). Porting it to a SwiftUI `Shape` with `.trim` is feasible, but there is no existing Swift implementation.

**Process note:** forcing dark and custom fonts is a visual change, not an architecture one, so the architecture preflight in the global instructions does not appear to apply.

## 7. Panel priority by user visibility

1. Popover (`MenuBar/PopoverRootView.swift`, `Agenda/AgendaView.swift`, `EventRowView.swift`, `MonthGridView.swift`) and the status item. This is the surface used daily.
2. New Recording window and ad-hoc name panel, plus `RecordingPromptBanner`. This is the record flow, and the closest match to the Grafito prototype's one-screen record layout.
3. Workspace shell and Today (`WorkspaceRootView.swift`), then Recordings and recording detail (`WorkspaceDetailViews.swift`, `RecordingArtifactViews.swift`, `MeetingNotesView.swift`).
4. Sign-in gate (`Agenda/AccountEntryView.swift`). It is the first thing a signed-out user sees in Workspace and Settings.
5. Onboarding (`OnboardingView.swift`).
6. Projects (`ProjectIntelligenceViews.swift`, `ProjectDetailView.swift`, `ContextReviewSheet.swift`, `ProjectSyncStatusView.swift`). These have the highest call-site counts and the most card and metric-pill density (`ProjectOverviewDashboard`, `MetricPill`), so they are the likeliest place for card-in-card smells.
7. Settings panes: Transcription, then Recording, Calls, Reminders, Account, the rest.
8. Devices & shared meetings; `AccountAgendaView` and other sheets and editors.
9. Screen-recording controls and clips (`ScreenRecordingViews.swift`).

## 8. Conflicts and risks

- **Dirty tree overlap with Mac UI: none.** `git status` (re-checked at the end) shows only `M android/app/src/main/java/app/halle/companion/PhoneFileSpeech.kt`, `M android/app/src/test/java/app/halle/companion/PhoneFileSpeechTest.kt` and `?? docs/audits/2026-12-02-app-audit.md`. No Swift, `BundleResources`, `Package.swift` or script files are dirty.
- **Shared `.build/`:** it was written minutes before this investigation, so another agent may be building. Coordinate, or use `--scratch-path` / `BUILD_DIR` outside the repo.
- **Rejected worktree:** `design/imba-context-mobile` has 95 files changed against main and none under `Sources/`, `BundleResources/`, `Package.swift` or `scripts/`. It has no reusable Mac work and no Mac conflict.
- **Tests that pin copy or structure and will break under a smell/copy cleanup:**
  - `Tests/HallETests/NotificationsCallsAICopyTests.swift`, `RecordingAndCallCopyTests.swift`, `SharedMeetingsCopyTests.swift`, `TranscriptionRecordingCopyTests.swift`, `WorkspaceAccountsCopyTests.swift`, `SpanishParityTests.swift`.
  - `WorkspaceUXTests.swift`, `WorkspacePlacesTests.swift`, `PublicWorkspaceTests.swift`, `SettingsNavigationTests.swift`, `RecordingsFilterBarTests.swift`, `MeetingHeroCardRefreshTests.swift`, `PopoverPeriodSelectionTests.swift`, `OnboardingStateTests.swift`.
  - `PermissionStringsTests.swift:69` reads `scripts/build.sh`, which matters if the resource loop is edited for fonts.
  - `PrivateHTTPTests.swift:38-50` reads `Sources/HallE` files.
  - `StatusItemController.makeMenu` is asserted in tests (`StatusItemController.swift:112-118` comment); exact assertions were not read.
- **Owner decision to flag:** the approved prototype itself uses uppercase, letter-spaced monospace eyebrows (`/private/tmp/claude-501/s/296468733538/scratchpad/proto/v1/index.html:54` `.kicker`, `:175` field labels, `:151` nav labels). `/private/tmp/claude-501/s/296468733538/scratchpad/gist/LLM_UI_SMELLS.md` Smell 1 bans exactly that. Not resolved here.
- **Naming:** the Mac app is branded "Hall-e" everywhere (window titles, Info.plist, onboarding). Whether the IMBA wordmark replaces "Hall-e" text on desktop is UNKNOWN.