# Empty Recording Discard Invariant (Cross-Platform Contract)

Status: **Permanent, non-negotiable project invariant**
Scope: **macOS, Windows, Android, and iOS** (single shared contract across all Imba-Context clients)

## Purpose

Automatically move genuinely empty recordings and missed calls (e.g., unanswered ringing, accidental taps with no conversation) to a **recoverable** discard bin so they do not pollute the library, Markdown notes, or ImbaBrain context analysis — while guaranteeing with a **double lock (acoustic telemetry + transcript)** that a real meeting is **never** deleted or pruned because of a transcription failure.

## Architecture: Pure Evaluator + Platform Discard Port

Every client platform implements the same two-layer boundary:

1. **Pure, platform-agnostic evaluator (`EmptyRecordingGuard`)**:
   - Inputs: `session` metadata (`transcriptStatus`, `detectedSpeechSeconds`, `recordingDurationSeconds`, timestamps), `transcript`, `hasUserNotes`, `hasScreenClips`.
   - Outputs (`EmptyRecordingVerdict`):
     - `.keep`
     - `.discardEmpty(reason: String)`
     - `.suspectedTranscriptionFailure(reason: String)`
2. **Platform-agnostic discard port (`EmptyRecordingDiscardPort`)**:
   - Contract: `discard(sessionDirectory: URL, noteURL: URL?) throws`
   - Never permanently unlinks files directly (`rm` / `removeItem`); always routes through a recoverable bin.

## Recoverable Discard Ports by Platform

| Platform | Port Implementation | Backing Storage | Retention / Recovery |
| --- | --- | --- | --- |
| **macOS** | `MacOSTrashDiscardPort` | macOS Trash (`FileManager.default.trashItem`) | Recoverable from Finder Trash until emptied by user |
| **Windows** | `WindowsRecycleBinDiscardPort` | Windows Recycle Bin (`IFileOperation` / `SHFileOperation` with `FOF_ALLOWUNDO`) | Recoverable from Recycle Bin until emptied by user |
| **Android** | `InternalBinDiscardPort` | App-internal `DiscardedRecordings/` directory | **7-day TTL**; user can restore in-app before automatic expiry |
| **iOS** | `InternalBinDiscardPort` | App-internal `DiscardedRecordings/` directory | **7-day TTL**; user can restore in-app before automatic expiry |

## Double-Lock Rule (Identical on All Platforms)

### 1. Acoustic Telemetry During Live Capture
- Every 1-second monitoring tick feeds `SpeechActivityMeter`, which is **classifier-first**:
  - If the on-device speech classifier (macOS: SoundAnalysis `VoiceActivityMonitor`, labels `speech` / `*speaking*` / `conversation`) reports voice on either microphone or system/remote audio, the tick counts as speech.
  - If a source's classifier reports **no voice**, its level is ignored — a loud ring, beep or ringtone above `-45 dB` (e.g. an unanswered WhatsApp call) is **not** speech.
  - The `-45 dB` level fallback applies only to a source whose classifier **never** produced a verdict during the whole capture (unavailable or failed). Momentary unknown ticks (warm-up/settling, stale results) on a source whose classifier does report are ignored, so warm-up cannot push a ring past the 5 s safety lock.
- On recording stop, persist both `detectedSpeechSeconds` and `recordingDurationSeconds` on `RecordingSession` (optional fields, backward-compatible with older sessions).

### 2. Spoken Word Count
- Strip non-verbal sound annotations enclosed in `(...)`, `[...]`, or `{...}` (e.g., `(ringing)`, `[silencio]`, `[música]`, `{applause}`).
- Strip standalone punctuation and symbols, then count tokens containing real alphanumeric characters.

### 3. Decision Matrix

Evaluation runs in strict order:

1. **Preconditions (always `.keep`)**:
   - `session.transcriptStatus != .completed`, OR
   - `hasUserNotes == true` (fail closed if an existing note cannot be read or contains anything beyond empty template boilerplate), OR
   - `hasScreenClips == true` (any screen recording clip exists for the session).
2. **Real conversation (`words > 3`)** → **`.keep`**.
3. **Low/empty transcript (`words <= 3`)**:
   - Let `duration = session.recordingDurationSeconds ?? sessionDurationFallback`.
   - **Safety Lock (NEVER discard or prune)**:
     - If `(session.detectedSpeechSeconds ?? 0) >= 5.0` **OR** `duration >= 180.0` → **`.suspectedTranscriptionFailure`**.
   - **With live VAD (`detectedSpeechSeconds != nil`)**:
     - If `detectedSpeechSeconds < 5.0` **AND** `duration < 90.0` → **`.discardEmpty`**.
     - Otherwise (`90.0 <= duration < 180.0`) → **`.keep`**.
   - **Without live VAD (`detectedSpeechSeconds == nil`, e.g. legacy/imported)**:
     - If `words == 0` **AND** `duration < 90.0` → **`.discardEmpty`**.
     - Otherwise → **`.keep`**.

## Pipeline Ordering & Audio Preservation Prohibition

The guard **must** execute immediately after transcription completes and **strictly BEFORE**:
1. Local audio pruning (`RecordingAudioPruner.pruneAfterConfirmedTranscription`), and
2. Post-transcription publishing (`finalizePostTranscription`, Obsidian note merge, and ImbaBrain `/analyze` dispatch).

### Required Actions by Verdict

- **`.keep`**: Proceed with normal confirmed-transcription pruning (when sync is confirmed) and downstream publishing.
- **`.discardEmpty`**:
  - Move the session directory (and any newly created empty template `.md` note with no user content) via `EmptyRecordingDiscardPort`.
  - Do **not** run `finalizePostTranscription` or ImbaBrain `/analyze`.
  - Clean up like a user deletion (cancel scheduled retry, release the finished-session handle, remove the materialized transcript and any orphaned ad-hoc agenda row) so no ghost entry remains.
  - If the recoverable discard fails (no bin on the volume, permissions), treat the session as `.keep` **without pruning audio**.
  - Notify UI/library observers and log at `.notice` level.
- **Note content check**: app-managed `<!-- hall-e:*:start/end -->` marker blocks are ignored; anything else beyond template boilerplate is user content. If the session has a `notePath` but the vault cannot be resolved, fail closed (`hasUserNotes = true`).
- **`.suspectedTranscriptionFailure`**:
  - **STRICT PROHIBITION**: Do **not** delete, trash, or prune (`RecordingAudioPruner` MUST NOT run) any audio file (`mic.m4a`, `system.m4a`, `playback.m4a`).
  - Mark the transcription job as `.retryableFailed` (and `transcriptStatus = .failed`) with a clear bilingual user-facing message explaining that speech or long audio was detected, the transcript came back empty, and audio was preserved for retry.
  - Do **not** run `finalizePostTranscription` or ImbaBrain `/analyze`.

## macOS Enforcement Points & Regression Guardrails

- `Sources/HallE/Recording/RecordingSession.swift` (`detectedSpeechSeconds`, `recordingDurationSeconds`)
- `Sources/HallE/Recording/RecordingService.swift` (1 s live acoustic telemetry accumulation & persistence at finalize)
- `Sources/HallE/Pipelines/EmptyRecordingGuard.swift` (`EmptyRecordingDiscardPort`, `MacOSTrashDiscardPort`, `EmptyRecordingVerdict`, `EmptyRecordingGuard`)
- `Sources/HallE/Pipelines/RecordingCoordinator.swift` (`applyEmptyRecordingGuardAndPrune` invoked across local, Account Cloud, ElevenLabs, Deepgram, and Speechmatics completion paths)
- `Tests/HallETests/EmptyRecordingGuardTests.swift` (unit tests for all 7 verdict branches + integration test verifying discard and audio preservation)
