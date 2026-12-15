# Recording Continuity Invariant (Audio + Screen)

Status: **Permanent, non-negotiable project invariant**

## Rule

An active recording in Imba-Context (both audio and screen capture) **must never stop automatically** because:

1. **A calendar event reached its scheduled end time (`scheduledEndAt`)** — even if a 1-hour meeting runs for 3+ hours, and even if a legacy `UserDefaults` entry has `stopRecordingAtScheduledEnd = true`.
2. **A browser tab or desktop call ended (`.sourceEnded`)** — closing a Meet/Zoom tab or switching calls must never cut an active capture immediately.

## The Sole Automatic Stop Path

Outside of explicit user action (manual Stop / app termination) or fatal capture failure, the **only** automatic stop mechanism allowed is silence detection:

1. **20 seconds of continuous silence** (no detected voice on microphone or system output).
2. Imba-Context raises the **"¿Sigues en reunión?" / "Are you still in the meeting?"** prompt and notification (with countdown).
3. **20 seconds without user response** (and without voice resuming) → emits `.stop(.silencePrompt)`.
4. If the user responds **"Seguir grabando" / "Keep recording"** (or voice resumes before the countdown expires), recording **continues** without interruption.
5. When `.stop(.silencePrompt)` executes, `RecordingService.stop(reason: .silencePrompt)` closes any active screen recording clips cleanly before finalizing audio.

## Enforcement Points

- `Sources/HallE/Recording/RecordingLifecyclePolicy.swift`:
  - `RecordingLifecyclePolicy.scheduledEndEnabled` defaults to `false`.
  - `RecordingLifecycleState.observe(...)` never emits `.promptForScheduledEnd`, `.stop(.scheduledEnd)`, or `.stop(.sourceEnded)`.
- `Sources/HallE/Recording/RecordingService.swift`:
  - `lifecyclePolicy` forces `scheduledEndEnabled = false` (ignoring legacy `AppPreferences.stopRecordingAtScheduledEnd`) and sets `silenceAutoStop = true`.
  - `handle(_:)` ignores `.promptForScheduledEnd`, `.stop(.scheduledEnd)`, and `.stop(.sourceEnded)` as defense in depth.
- `Sources/HallE/Recording/CallDetectionCoordinator.swift`:
  - `.ended` and `.tabClosed` clean up browser call tracking and debouncer state without ever calling `RecordingService.shared.stop(reason: .sourceEnded)`.
- `Sources/HallE/Settings/RecordingSettingsView.swift`:
  - No UI toggle to stop recording at scheduled calendar end; copy states clearly that recordings never stop on calendar end and only auto-stop after 20 s of silence + an unanswered "¿Sigues en reunión?" prompt.
- `Sources/HallE/Notifications/NotificationScheduler.swift` & `NotificationCopy.swift`:
  - Silence prompt notification passes `autoStop: true` and clearly asks "¿Sigues en reunión?" / "Are you still in the meeting?" with the countdown.

## Regression Guardrails

Any future change touching recording lifecycle, call detection, settings, notifications, or screen capture **must preserve** the regression tests covering this invariant:

- `Tests/HallETests/RecordingLifecycleTests.swift`
- `Tests/HallETests/CallCaptureTests.swift`
- `Tests/HallETests/ScreenRecorderPresetTests.swift`
- `Tests/HallETests/ScreenClipModelTests.swift`
- `Tests/HallETests/ScreenRecorderWriterTests.swift`
