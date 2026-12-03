# Privacy in Hall-e

Hall-e stores recordings, transcripts, built-in meeting notes, project data, and its SQLite database on your Mac under `~/Library/Application Support/Hall-e`. Built-in notes use stable recording IDs in the separate `Meeting Notes` directory, so deleting an audio folder does not delete your writing. Settings use macOS preferences. API keys and Google refresh tokens use macOS Keychain. Exported files and a notes folder you select may sync using your own cloud drive.

## Mac App Store edition

The sandboxed Mac App Store edition stores recordings, notes, projects, and its database in its macOS app container, separate from the direct-download edition's Application Support folder. Hall-e does not automatically import that recording library or database. macOS may carry over preferences for the same app identifier; credentials remain in Keychain and access follows macOS signing and permission rules. A notes folder must be selected again if its saved sandbox access is unavailable. Recording is microphone-only; app-audio capture and desktop/browser call detection are unavailable. The Store edition does not include Chrome integration or import from `~/.codex`.

Hall-e retired its OpenClaw/Gemini structured meeting-report integration on 2026-10-20 because it was unavailable and unreliable. Current Hall-e releases do not automatically create or retry these reports and provide no OpenClaw activation setting. Previously created report files remain local. This does not remove separately configured generic AI-provider features, which continue to use their own provider settings and consent; some transcript processing can run automatically when enabled.

Hall-e stores its ordinary library locally. Optional features can send data when you enable cloud transcription or AI, connect an online calendar, pair devices, or use account sync in the account-enabled edition. Android editions have a separate [privacy notice](https://hall-e.pages.dev/android-privacy.html).

## Private account calendar in development builds

The account edition requires a verified Hall-e sign-in on first use. The service packaged with both apps receives your verified email, sign-in method and an opaque account identifier. Google sign-in requests identity and email. When the service offers email sign-in, it sends a temporary code through the operator's mail provider. The operator stores hashed session credentials. Linking another sign-in method requires an active session and proof of the new method.

In the private transcript-library edition, choosing to copy completed Mac transcripts to your account shares the meeting title, dates, project and transcript text, including saved speaker labels and timings when available. The account service stores these in Cloudflare D1 so you can open them on either signed-in device. Audio stays on the device. The copy action preserves your local files. You can remove the account copy or delete your Hall-e account.

Creating a meeting here shares its title, scheduled times and meeting link with the account service. When you link a Google calendar, its email address is available to your other signed-in devices. Each device authorizes calendar access directly with Google. If you enable private audio sync, your completed phone recordings upload to account storage for playback on your signed-in devices. Transcription requires a separate provider choice. Connected devices cache these fields and the available transcripts. Copying a local calendar occurrence requires selecting it explicitly. A separate action can copy the text of a selected finished Mac transcript into an account meeting. The original local files are retained. The account service can read shared data to present meetings and process recordings.

Assigning an account meeting to a project shares the chosen project name and its account-scoped identifier with your other signed-in devices. This action does not publish a meeting or invite anyone. The Mac's local suggestions use confirmed assignments and local project rules. Its alias directory, contact addresses, file paths and meeting history stay on the Mac.

Android recording requires a user action and microphone permission. In the private transcript-library edition, you can authorize transcription on the phone for one recording or for future recordings in your account. Google ML Kit recognizes English or Spanish from the saved audio while Hall-e is open. You can retry interrupted recognition with the original recording. Hall-e keeps the audio on the phone and syncs the completed text to your account. For a new meeting, it also sends the title, times and any assigned project. ML Kit may download a language model and sends Google SDK usage and performance metrics. [Google ML Kit privacy information](https://developers.google.com/ml-kit/terms).

If your edition supports private audio storage and you choose it, Hall-e queues finished recordings for upload and keeps a local original. Sending the audio to Deepgram or Speechmatics for transcription requires a separate choice. Provider keys stay on the server. An interrupted local recording can require manual recovery. Signing out hides the account on the device and revokes its session when online. Files pending synchronization remain in storage scoped to that account. Revocation takes effect on the server and cannot erase a copy that was already received.

Deleting an account meeting removes it from the shared calendar. A deletion marker lets disconnected clients learn about the removal. The private transcript library removes the synced transcript when you delete its meeting. Services with cloud recording hide the associated recording immediately and schedule cleanup of the stored audio and transcript. Provider-side copies and local originals have their own retention. This feature uses separate storage and credentials from paired workspaces. See the [implementation and QA guide](docs/agenda-privada.md) for the scope and limits of this branch.

Deleting your account removes its sign-in methods, sessions, meetings and synced transcripts from the account service. If you stored audio there, the service queues it for deletion. This option is available only when the service operator enables it. Provider-side copies follow each provider's retention. Local recordings and each device's personal library are not affected.

## Local setup and recording

During a meeting’s audio recording, you can choose a window or display in the macOS picker and start a separate, silent video clip. Tell the participants before recording what they share. Hall-e keeps the video in the meeting’s folder on this Mac. You can delete a clip on its own. Deleting the meeting’s local recording also deletes its clips.

Hall-e never uploads or analyzes the video. When a clip exists, local transcripts, notes and project context include its filename and timing with a request for an AI reader to ask before analyzing it. You decide whether to share the video separately. An external reader controls how it responds to that notice.

Mac editions without account integration work with a local library on first use. Supported Apple Speech transcription is explicitly constrained to on-device recognition; an unavailable local model produces a setup/retry state rather than an unapproved cloud upload. The optional eight-second setup check records a temporary microphone sample only after you start it. It never uses cloud transcription or enters the recording library, and Hall-e deletes it after completion or cancellation. A sample may remain in the system temporary directory after an unexpected app or system crash.

In the direct-download edition, you explicitly choose the app whose audio to record for online meetings. Its other playing tabs/windows may be included. A missing app or failed audio tap never silently expands capture to all system audio. Hall-e shows a microphone-only warning when meeting audio is unavailable. The Mac App Store edition is microphone-only, as described above.

## Shared meetings across paired devices

Pairing is optional. The `https://hall-e.pages.dev/pair` page reads an invitation from the URL fragment in your browser and does not send that fragment to a website, analytics service, or third-party resource. You choose when to open Hall-e or copy the one-time invitation. Invitations expire after 10 minutes and become invalid after one use. Hall-e asks you to confirm before connecting a device.

When paired devices create or update a shared meeting, they send data to Hall-e's HTTPS shared-session coordinator. The meeting title, project name, optional meeting URL, and scheduled times are encrypted on the paired devices with AES-GCM; the coordinator stores the encrypted payload and cannot decrypt it. Only devices holding the shared key can read that meeting payload. The coordinator does see device names, random workspace/device/session IDs, invitation and device-token hashes, recording lease ownership/state and expiry, and segment device IDs, start/end times, and status. It does not receive calendar contents, invitees, audio, transcripts, or the decryption key.

The coordinator expires a workspace after seven days without activity. Invitation tokens are single-use and expire after 10 minutes; device credentials expire within 90 days. Unlinking a device revokes its future coordinator access and removes its saved credentials. It cannot erase meeting details already cached on another device or recordings already saved locally. Shared meeting metadata is not an audio backup or a recording transfer. A recording begins only after a person acts on the device that will record, grants microphone access, and confirms the recording notice. On Android, Hall-e records that phone's microphone only; on Mac, capture follows the Mac edition's microphone or selected-app behavior above. The shared coordinator never starts capture remotely and never receives audio. Optional transcription or AI providers remain separate and require their own configured consent.

## What leaves your Mac

- **Deepgram:** recording audio, only after you enable its audio permission. Hall-e requests model-improvement opt-out.
- **Speechmatics:** recording audio, only after its separate permission, supported region selection, and confirmation that Model Training is off. Batch data may be retained for up to seven days. Region changes require renewed consent.
- **Optional configured AI providers:** transcript text or selected project context may go to the provider you configure when an enabled feature processes it under its existing consent. In particular, `TranscriptPostProcessor` may run automatically after a fresh transcription when AI Providers are enabled and cloud transcript consent is active; it does not require a new invocation or consent prompt for each transcript. Other features may be user-initiated. The former OpenClaw/Gemini structured-report pipeline was retired from Hall-e on 2026-10-20; existing report files are retained locally and are not sent again by that pipeline.
- **Optional Google Calendar:** Calendar reads use the existing account or device permission. If you authorize a Google organizer for writing and submit an event, Hall-e sends its title, dates, description and guest email addresses directly to Google Calendar. Google sends invitations. An unconfirmed submission stays in local app storage for recovery with the same event ID. The Hall-e coordinator does not receive Google calendar tokens or the invitation list.
- **Links:** Update/download, Star, and coffee/support links open a website in your browser. They never install, star, or donate automatically.

For new recordings, Automatic uses a configured, authorized cloud provider when available, otherwise Apple Speech locally. Selecting On this Mac keeps new transcription local even when cloud accounts exist. Previously accepted remote jobs retain their provider checkpoint to avoid duplicate submissions. Cloud processing requires the corresponding permission. Silence monitoring uses Apple's local sound analysis. Cloud speaker labels are anonymous voice clusters, not verified identities; local speech does not identify individual speakers.

## Control and deletion

Disable a provider's audio toggle to stop new uploads. Revoking consent cannot retract data already sent. Use the provider dashboard for provider-side data controls, credit limits, and key revocation.

Recordings can be deleted in Hall-e. Built-in meeting notes, locally cached provider responses, exported notes, and backups remain separately. Use the notes-folder button before deleting audio, or find built-in notes under `Meeting Notes` in Hall-e's Application Support folder. To remove all local Hall-e files, quit the app and remove its Application Support folder after backing up anything you want to keep; also remove the app's settings and its Keychain entries for a complete reset. Files in your chosen notes folder and provider-side jobs require separate deletion.

Only record and upload meetings when participants have received the notice or consent your situation requires.

Provider references: [Deepgram model improvement](https://developers.deepgram.com/docs/the-deepgram-model-improvement-partnership-program), [Speechmatics security and compliance](https://docs.speechmatics.com/administration/security-and-compliance).

## Calendars connected through macOS

With explicit Calendar permission, Hall-e imports only calendars you select from macOS EventKit. macOS handles Google/Microsoft/other account sign-in. Hall-e does not receive account passwords and does not read email or Teams chats. Imported event titles, times, locations, notes, attendees, responses, and meeting URLs are cached locally for the agenda, project organization, and reminders. Calendar event content may be processed by separately enabled optional AI features under their existing controls. Calendar permission is named Full Access by macOS; Hall-e performs no event writes.

Disconnecting removes the imported Mac-calendar cache, leaving source events and macOS accounts unchanged. Separately created recordings, notes, and project assignments remain. Revoking macOS Calendar permission clears imported cache on the next refresh or return to Hall-e. Do not connect the same calendar through both the macOS and advanced Google paths if you want to avoid possible duplicate meetings.
