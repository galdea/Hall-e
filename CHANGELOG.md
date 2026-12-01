# Changelog

Versions live in one place each: macOS in the repository root `VERSION` file
(**0.5.3**), the Windows preview in `windows/Directory.Build.props` (**0.1.1**),
and Android in `android/app/build.gradle.kts` (**0.2.0, version code 3**).

## macOS 0.5.3 — Private account calendar and account deletion

**Added after `eb517fb`, in this order on `main`:** per-meeting Record works without a
notes folder (#9); dead settings views, the Deepgram balance watchdog, unused
localisation keys and unreachable routes removed (#10); **Import Audio Files…**
copies audio from outside the app into the library, with a cost preview before
any cloud transcription (#14). The version file, the downgrade guard and the
ADR index arrive with the change that adds this note.

No changelog entries were written for macOS 0.4.x through 0.5.2, and no `v0.5.x`
tag exists; **see `git log`** for that history. The bullets below cover only
macOS-facing commits that `git log a92732b..eb517fb -- Sources BundleResources`
proves, from the 0.5.0 source candidate `a92732b` (which
`docs/store/mac-app-store.md` records as 0.5.0 build 2026102011) to `eb517fb`.
Which of them shipped in 0.5.1, 0.5.2 or 0.5.3 is not recorded: the repository's
only sighting of an intermediate version is `docs/agenda-privada.md`, which notes
an installed Mac app reporting 0.5.1. Bullets whose commit carried no message
body stay at the wording of the commit subject.

- Private account calendar and resumable mobile transcription (`cef0539`).
- Private meetings connected to projects, with cross-device stories validated
  (`bf10505`), and confirmed projects carried between Mac and Android with a
  native round-trip test (`7c2c8de`).
- Isolated account staging with dedicated Mac and Android QA builds (`6c891ee`),
  and hardened private account sync, staging isolation and release guards
  (`b157c50`).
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
- Staging builds cannot reach the production pairing coordinator: the shared
  meetings surface explains why and the coordinator stays unpaired (`3b4016c`).
- Debug-fixture mode uses one fixed, wiped preferences suite instead of a new
  plist per launch (`764be4a`).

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
