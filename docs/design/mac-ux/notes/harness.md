# A permission-free way to see the Mac UI

`Tests/HallETests/UISnapshotRenderTests.swift` renders Imba-Context's SwiftUI root views
offscreen and writes one PNG per view, per appearance, per language. It exists because
the app is AppKit shells hosting SwiftUI roots with no previews and no snapshot tests, so
until now the only way to look at a screen was to launch the app against the owner's real
library.

Every path below is repo-relative.

## How to run it

```sh
HALLE_UI_SNAPSHOT_DIR=<absolute path> \
  swift test --scratch-path .build-macux --filter UISnapshotRender
```

Without `HALLE_UI_SNAPSHOT_DIR` every test in the suite is **skipped**, so an ordinary
`swift test` is unaffected. The variable must be an absolute path; the directory is
created if it is missing. Keep the `--filter`: the suite is serialised and takes about
two and a half minutes, and it leaves a staged recording state behind in the process.

The baseline images the owner compares against live in
`docs/design/mac-ux/evidence/before/`.

## What makes it safe

- **No real data.** The harness installs `HALLE_DEBUG_FIXTURES=1` and a
  `HALLE_DEBUG_DATA_DIR` pointing at a fresh `NSTemporaryDirectory()` subfolder *before
  it touches any singleton*, then asserts that `AppPaths.appSupport`,
  `AppPaths.recordingsDir` and `AppDatabase.shared.dbQueue.path` are all inside it. If
  any of them is not, the bootstrap trips a `precondition` and renders nothing. The
  sample meetings are the app's own `Support/DebugFixtures.swift` fixtures — the two
  `@example.test` accounts and four invented meetings.
- **No Keychain prompt.** Every render runs inside
  `KeychainStore.$backendOverride.withValue(EmptyKeychainBackend())`, which answers "no
  secret stored" without reaching the login keychain, so the authorization dialog
  `KeychainStore`'s own header warns about cannot appear.
- **No capture, no picker, no microphone.** `ScreenRecorderCenter.install(nil)` leaves the
  fallback controller with `UnavailableScreenCaptureBackend`. `RecordingService.start` is
  never called; the recording UI is staged through a debug-only seam (below).
- **No window the owner can see.** The process sets `.accessory` activation policy (what
  `main.swift` uses) and orders each window in at (-30000, -30000). `NSApp.activate` is
  never called.
- **`UserDefaults`.** Fixtures do not isolate preferences, but the test process has its
  own defaults domain — not `cl.gabriel.hall-e`. The three keys the harness does write
  (`appLanguage` through `AppLanguageStore`, `workspacePlace`, `onboardingStep`) are
  saved and restored around each use.

## Technique

An `NSHostingController` inside an offscreen `NSWindow` whose `appearance` is set
explicitly (`.aqua` / `.darkAqua`). The window is ordered in — a window that is never
ordered in leaves `NavigationSplitView` and `List` blank — then `cacheDisplay(in:to:)`
draws into an `NSBitmapImageRep` pinned at **2x**, so the pixel size does not follow
whatever display the machine has.

Three things each cost a wrong run before they were right:

- **Settling has to suspend, not spin.** `AppState`'s GRDB observations deliver with
  `.async(onQueue: .main)`, and nothing is delivered while the main actor sits in
  `RunLoop.run`. The harness alternates a run-loop turn with a real `await Task.sleep`;
  spinning alone renders the empty "No accounts yet" state.
- **The background is painted by SwiftUI** (`.background(Color(nsColor:
  .windowBackgroundColor))` around the hosted view). `cacheDisplay` keeps none of the
  window's own drawing, and compositing a fill underneath afterwards silently did
  nothing: the PNGs came out fully transparent, which every viewer shows as white, so
  dark renders looked like white text on white.
- **Every image is read back and audited** before the test moves on — opaque, and dark
  where dark was asked for. A file-size check is not enough; 56 transparent images
  passed one.

Language is applied twice: `PublicUICopy.$languageOverride` covers the synchronous
render, and `AppLanguageStore.shared.language` covers any re-render that lands after an
`await` (a task-local is not inherited by work SwiftUI starts later). The store also
drives `.environment(\.locale, …)`, so dates and times flip language too.

**The images are not byte-stable.** The fixtures are built relative to `Date()` and the
popover renders a live clock, so two runs differ in the times they show. Compare them by
eye, not with a checksum.

## File names

`<view>-<light|dark>-<en|es>.png`, e.g. `popover-day-light-en.png`. Four files per view.

## What each image shows

Four files each (light/dark × en/es). The `before/` baseline holds 112; the harness as
it stands now writes 132, the extra cases being the screen control's four failure
states, the running-with-no-picture state and the ad-hoc name panel.

**The menu-bar popover** — 460 × 620, exactly the size the app gives it.

| Name | What it is |
| --- | --- |
| `popover-day` | Day mode, idle: header clock, Start recording, the screen-recording control in its blocked state with its reason, the Day/Week/Month picker, the hero card for the meeting in progress, All-day and Upcoming, footer. |
| `popover-week` | Week mode — the rolling 7-day window, not a calendar week. |
| `popover-month` | Month mode: the month grid plus the selected day's list. |
| `popover-recording` | The same popover while a meeting's audio is being recorded: the red Stop row, the microphone banner, and the screen control no longer blocked — showing its first-use consent row, which is what a new install would see. Rendered last, from a staged recording state. |

**The screen-recording control**, on its own at the 432-point width the popover's
quick-actions row gives it, tall enough not to clip.

| Name | Affordance |
| --- | --- |
| `screen-control-consent` | First use ever: the collapsed one-time confirmation that stands in for the quality menu. |
| `screen-control-consent-open` | The same reminder opened, so its two sentences and both buttons are readable. |
| `screen-control-start` | Ready: the record button (pressing it records Light), the quality chevron beside it, and "Never uploaded." In `before/` this is one native split control; the slice-1 images show the button and the chevron separately. |
| `screen-control-choosing` | Waiting on the system content picker. |
| `screen-control-recording` | A clip is running: elapsed time and Stop. |
| `screen-control-recording-no-picture` | A clip is running and the surface has sent no picture yet — the same row with the warning line under it. |
| `screen-control-finishing` | The file is being closed. |
| `screen-control-blocked` | No meeting recording: disabled, with "Start the meeting recording first…" and nothing else. |
| `screen-control-failed` | Idle again, with the last failure in the problem tint. |
| `screen-control-picker-dismissed`, `screen-control-no-picture`, `screen-control-permission-denied` | The three silent non-starts, each with whatever control the owner gets to act on it. |
| `ad-hoc-name-panel` | The floating panel the one-click start opens, at its real 420-point width: the consent line, the name field and its two buttons. |

**The workspace window** — 1180 × 760, one per place: `workspace-today`,
`workspace-recordings`, `workspace-projects`.

**Settings** — one per pane: `settings-general`, `settings-recording`, `settings-calls`,
`settings-transcription`, `settings-ai`, `settings-account`, `settings-calendars`,
`settings-devices`, `settings-notes`, `settings-privacy`. The app's window is 820 × 600;
these come out 820 × 628, because the hosting controller sizes the window to its own
view rather than keeping the size it was given. Nothing is cut off — there is 28 points
more room at the bottom than the app opens with.

**Onboarding** — 720 × 690, the window's own size: `onboarding-step1` (microphone),
`onboarding-step2` (transcription).

**New Recording** — 560 × 510: `new-recording`, the window the Start recording button
opens.

## What could not be rendered

- **Settings → Reminders.** `NotificationsSettingsView` asks
  `UNUserNotificationCenter.current()` for its settings in `.task`. In a process without
  an application bundle that call raises an uncaught `NSInternalInconsistencyException`
  — not a Swift error, so it cannot be caught — and takes the whole test run down. It is
  excluded by name in the harness. The same call reached through the agenda's hero card
  (`NotificationScheduler.reminderDiagnostics`) is guarded instead, because that one is
  on the path of every popover and workspace image. The pane could probably be rendered
  by using that same guard at `NotificationsSettingsView.swift:111`; it was left out
  rather than widening the production change for one image.
- **The status item, its menu, and the right-click menu.** They live in `NSStatusBar`,
  not in a view, so there is nothing to host offscreen. Their copy is already pinned by
  `Tests/HallETests/SpanishParityTests.swift`.
- **The ad-hoc name panel and the standalone Shared Meetings window** are not covered.
- **Anything behind a real capture**: the `SCContentSharingPicker`, a real clip, a real
  waveform. The screen-recording images are the control's states, not a recording.

## Known differences from the running app

- **No window toolbar.** The workspace's `.toolbar` items are missing from its images.
  The capture is of the window's content view, and toolbar items live in the window
  frame above it, which is the likely cause — but that is not verified. Settings' own
  pane picker is part of its content and does appear.
- **The popover sits on a window background**, not on the `NSPopover` material the app
  gives it, so its backdrop is flatter than the real thing.
- **The clock is live.** Times, "Ends in 29m" and the fixture meetings are all relative
  to the moment of the run.
- **Elapsed counters read 00:00.** Nothing is actually recording.
- **Paths on screen are the harness's temporary directory**, not the owner's library —
  which is the point. `settings-recording` and `settings-privacy` print it, and it carries
  a fresh UUID every run.

## One thing the baseline already shows

In the Spanish images, dates and ranges that the app formats itself stay in English next
to Spanish chrome: `popover-week-*-es` reads "11 Dec – 17 Dec" under "Semana", and
`workspace-today-*-es` shows "11 Dec 2026 at 2:19 AM" and `M T W T F S S` beside
"Diciembre de 2026". The harness is not the cause — the app hosts these root views
unwrapped (`StatusItemController.swift:35`, `WorkspaceWindowController.swift:58`), so the
images show what the app draws. Worth a look alongside the redesign.

## The seams this needed in `Sources/`

Five, all small, none changing what the app does:

| File | Change |
| --- | --- |
| `Sources/HallE/Recording/Screen/ScreenRecordingViews.swift` | `ScreenRecordingControl` gained `init(injectedModel:)`, defaulting to `nil`. With `nil` — every call site in the app — it reads `ScreenRecordingCenter.shared.model` exactly as before. |
| `Sources/HallE/Recording/Screen/ScreenRecordingViews.swift` | `ScreenRecordingConsentRow` is internal instead of private and gained `init(expanded:onAccept:)`, defaulting to `false` — the app still starts collapsed. |
| `Sources/HallE/Recording/RecordingService.swift` | `#if DEBUG` `stageRecordingForRendering(_:elapsed:)`: sets `currentSession` and `state = .recording` so the recording UI can be drawn. It opens no microphone, no system-audio tap and no file. Deliberately one-way — returning to `.idle` would let `RecordingCoordinator` pick up queued transcription jobs. |
| `Sources/HallE/Recording/NewRecordingWindowController.swift` | `NewRecordingView` is internal instead of private, so the harness can host it without `show()`, which activates the app and orders a real window in. |
| `Sources/HallE/Notifications/NotificationScheduler.swift` | `reminderDiagnostics` returns an empty snapshot when `Bundle.main.bundleIdentifier` is `nil`. In the app that is never true — an application bundle is what `UNUserNotificationCenter.current()` resolves itself from, and it raises an uncaught exception without one. It also short-circuits a scheduler built with an injected client in a test; no existing test depends on that, and the suite passes. |

Nothing in ADR 0011 moves: the harness renders the affordances, it does not change them.
There is still no remembered quality, the first-use confirmation still stands in for the
quality menu, the system picker is still the only way to name a surface, and the screen
control still never starts a meeting's audio.
