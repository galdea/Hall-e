# Changelog

Versions live in one place each: macOS in the repository root `VERSION` file
(**0.5.3**), the Windows preview in `windows/Directory.Build.props` (**0.1.1**),
and Android in `android/app/build.gradle.kts` (**0.2.0, version code 3**).

## macOS 0.5.3 — Private account calendar and account deletion

No changelog entries were written for macOS 0.4.x through 0.5.2, and no `v0.5.x`
tag exists; **see `git log`** for that history. The bullets below cover only
macOS-facing commits that `git log 3002329..origin/main -- Sources BundleResources`
proves, from the 0.5.0 candidate commit `3002329` to `eb517fb`. Which of them
shipped in 0.5.1, 0.5.2 or 0.5.3 is not recorded anywhere in the repository.

- Private account calendar on the Mac, with meetings connected to projects and
  cross-device stories validated against the coordinator (`cef0539`, `bf10505`,
  `7c2c8de`).
- Account deletion from the Mac: a typed confirmation removes the account's
  cache, transcript cache and stored session locally once the service accepts
  it; a failed request changes nothing locally (`e2a49e1`).
- Transcripts are requested lazily and fetched when a row is opened, then cached
  per account and evicted when the recording leaves the agenda, on sign-out and
  on deletion (`e2a49e1`).
- The agenda conflict banner shows the server's copy beside the local change; a
  change whose meeting was deleted can be saved as a new meeting, and a pending
  delete can never bring a meeting back (`3b4016c`).
- "Discard recording…" for recordings in review or failed state (`3b4016c`).
- Staging builds are fenced off from the production pairing coordinator and keep
  a separate Keychain path (`3b4016c`, `6c891ee`).
- A phone recording counts as orphaned only when a pulled account calendar
  confirms its meeting is deleted or absent (`764be4a`).
- Project navigation stays readable in narrow windows (`a92732b`).

## macOS 0.3.2 / Windows preview 0.1.1 — Recording reliability

- macOS: prevent delayed processing from recreating deleted recordings, protect active processing from deletion, and cancel deleted recordings' scheduled retries.
- macOS: clear completed/failed recording ownership and require durable Speechmatics submission/job-ID checkpoints before continuing paid work.
- Windows: retain capture ownership after warnings, rejected stop requests, and stop/rollback timeouts, allowing a safe Stop retry.
- Windows: recover interrupted recordings independently so damaged audio cannot block startup; retain original files and cloud job checkpoints.
- Windows: merge metadata updates atomically, ignore stale meeting-selection loads, release completed capture UI state even when metadata saving fails, and time out stalled transcription response bodies.
- Windows: restore readable action-button and selected-tab labels, apply the dark theme to both windows, and check rendered label contrast during installer validation.
- Releases: package Windows from a clean payload, derive its version from shared build properties, and verify installation, update, uninstallation, and the extracted portable ZIP before publishing.
- Download page: verify published installers and checksums before updating links, version labels, and setup links together.

## 0.2.2 — Your calendars, including Teams invitations

- First-run account setup uses macOS Internet Accounts for Google, Microsoft Exchange/Outlook, and other calendars available in Apple Calendar.
- Explicit calendar selection, refresh, permission recovery, and local-cache disconnect controls.
- Import event details and invitation responses; recognize Teams meeting links, including the newer Teams domain.
- Keep advanced direct Google OAuth available; no email or Teams-chat access.

## 0.2.1 — Bring your own key, step by step

- First-run setup explains personal provider accounts and eligible trial credit.
- Direct signup and key-creation guides, explicit Paste buttons, and a configuration checklist help users connect their own keys.
- Spending controls now sit in a shared section for both providers.
- No shared API credentials; personal accounts are not a public release prerequisite.

## 0.2.0 — Public app preparation

- New first-run setup for microphone and Deepgram/Speechmatics API keys.
- Automatic, separately authorized Speechmatics fallback after Deepgram credit exhaustion; durable jobs resume without duplicate submission.
- Anonymous speaker labels and timestamps in the transcript viewer, copied text, and text exports.
- Empty fresh workspaces, a calendar-independent home screen, and simpler settings/project navigation.
- Five-minute gentle reminders, meeting-to-project assignment, and configurable 20+20-second silence stopping.
- Original app icon, MIT license, contribution/privacy guidance, GitHub star and coffee-support links.
- Architecture-specific release archives, checksums, and optional Developer ID notarization workflow.

Public-launch checklist: configure the donation destination, validate real provider calls with test audio, complete a fresh-Mac permissions/install check, and publish a reviewed release from a public repository. Ad-hoc artifacts are not notarized.
