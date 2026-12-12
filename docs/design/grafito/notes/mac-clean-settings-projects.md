# macOS cleanup — Settings, AI, Shared, Notifications, Transcription, Discovery

Key: `mac-clean-settings-projects`. Scope: every view/copy file under `Sources/HallE/` **except**
`MenuBar/`, `Agenda/`, `Recording/`, `Workspace/`, `Onboarding/`, `Briefing/` (other cleaners),
and except `Support/**`, `Resources/**`, `AppDelegate.swift`, `Package.swift`, `Tests/**` (integrator).

**No Grafito design system was applied.** No colours, fonts, radii, button styles, forced
appearance, wordmark or layout redesign. Almost every change is a deletion or a copy rewrite. The
three structural exceptions, all small: about fifteen `Label(…, systemImage:)` → `Text(…)` swaps
where the glyph was decoration; one new `@State` (`testSucceeded` in `AISettingsView`, replacing a
glyph-sniffing colour test); and one `Toggle` rewritten into its label-closure form in
`RecordingSettingsView` so an orphaned sentence could sit under its own control. All English edits
have their Spanish twin in the same `PublicUICopy.text(en, es)` / `copy(en, es)` call, except where
noted under "pre-existing Spanish-parity gaps".

---

## Settings/TranscriptionSettingsView.swift

| What | Old → new |
|---|---|
| Whole intro section deleted (9.1, 9.2) | `Section("Your meetings, on your Mac" / "Tus reuniones, en tu Mac")` with its two positioning paragraphs — gone. The real state (permission, language model) is already in "On-device transcription". |
| Account cloud caption (9.4) | EN "When Automatic is selected below, finished recordings transcribe automatically with your Imba-Context account (ElevenLabs Scribe v2) and sync across your Mac and phone with no extra setup. Turn this off or pick On this Mac to stay local." → "When Automatic is selected below, finished recordings are uploaded to your Imba-Context account and transcribed by ElevenLabs, and the transcript syncs to your phone. Turn this off, or pick On this Mac, to keep transcription here." · ES twin rewritten to match. Only "Scribe v2" and "with no extra setup" were dropped: **the third party that receives the audio (ElevenLabs) and the Automatic precondition are kept**, since this is the only place on the pane that names either. |
| Library-only branch (9.4) | EN "Your connected Imba-Context service currently runs in library-only mode (no cloud audio uploads). …" → "Cloud transcription isn’t available on your account. Imba-Context will use Apple Speech on this Mac, or an API key below." · ES "Tu servicio de Imba-Context funciona actualmente en modo solo biblioteca …" → "La transcripción en la nube no está disponible en tu cuenta. Imba-Context usará Apple Speech en este Mac o una clave API de abajo." |
| Automatic explanation (9.5) | third sentence "Existing remote jobs keep their original provider." / "Los trabajos remotos existentes conservan su proveedor." deleted; rest shortened. |
| Durable-pipeline flag (9.3) | Toggle EN "Durable capture pipeline (review draft before finalizing .md)" → "Review notes before saving them" · ES "Pipeline durable de captura (revisar borrador antes de finalizar .md)" → "Revisar las notas antes de guardarlas". Caption EN "Preserves transcripts on AI failure (MD pending) and waits for your review before writing final Markdown." → "Keeps the transcript if the summary fails, and waits for your review before saving the note." · ES likewise. **Binding and `ImbaDurablePipelineFlag.defaultsKey` untouched.** |
| Provider section headers (9.6) | "ElevenLabs Scribe v2 · recommended for Chilean Spanish" → `Section("ElevenLabs")`; "Deepgram · optional" → `Section("Deepgram")`; "Speechmatics · optional provider or backup" → `Section("Speechmatics")`. These are brand names, so the bilingual wrapper is gone with them. |
| Paste `.help(…)` ×3 (9.8) | deleted (they restated the Paste and Save & test buttons). |
| Untested key lines (9.8, 9.7) | The whole ElevenLabs and Deepgram `Text(verified ? "Saved key accepted by X." : "Paste your key and choose Save & test. …")` line is deleted. The `setupStatus(…)` row directly below each already says both halves ("X key checked and audio processing allowed." / "Test your key to finish connection setup." / "Allow audio processing to finish setup."), so the two were saying one thing twice. Speechmatics keeps its line, because it has no `setupStatus` row and that line is what explains its disabled Save & test button. |
| Duplicate status row | The ElevenLabs `setupStatus` that sat **inside the Deepgram section** is deleted. |
| Setup checklist (9.7) | The three `setupStatus` rows and the section title deleted. **The "Checking …" spinner is kept** — it is the only in-flight indicator for a key check. One caption survives, shortened: "One provider is enough. Save & test checks the key without uploading audio or creating a paid job." / "Basta con un proveedor. Guardar y probar verifica la clave sin subir audio ni crear un trabajo pagado." |
| Spending section (9.6, 9.5) | Header "Spending guard · both providers" → "Monthly spending limit" / "Límite mensual de gasto"; row label "Cloud transcription monthly guard" → "Limit" / "Límite"; the two disclaimer paragraphs merged into one that keeps the cost facts; link labels "Deepgram trial & pricing" → "Deepgram pricing" / "Precios de Deepgram" (same for Speechmatics); the `lock.shield` Label became plain Text, text shortened to "Your keys are stored in the macOS Keychain. Imba-Context includes no keys or credits of its own." / "Tus claves se guardan en el Llavero de macOS. Imba-Context no incluye claves ni créditos propios." |
| Enrichment section (9.5) | Header "Transcript enrichment" → "Summaries" / "Resúmenes". Body: "Raw transcripts stay local. Summary, decisions, action items, and follow-ups are generated only when AI and cloud transcript processing are enabled in Settings → Transcription & AI → AI." → "Summaries, decisions and follow-ups are written only when you turn on both AI features and cloud transcript processing under Transcription & AI → AI. Until then no transcript reaches an AI provider." · ES twin to match. **Both conditions (the two `AISettingsView` toggles) are kept, and the "stays local" claim is scoped to AI providers** rather than stated flatly — the account-cloud caption above it, and transcript sync, both send transcripts off this Mac. |
| Local speech | dropped "Availability depends on your Mac and language; no unrelated language will be substituted."; "Audio stays on this Mac. Local transcripts do not identify individual speakers. Cloud providers can add anonymous speaker labels when connected and authorized." → "Audio stays on this Mac, and the transcript does not identify individual speakers." / "El audio permanece en este Mac y la transcripción no identifica hablantes individuales." |
| `setupInstructions` | the filler line "Already have an account? Use a key from your own account." / "¿Ya tienes una cuenta? …" deleted. |

**Deliberately kept:** `TranscriptionSettingsCopy.clipboardEmpty` (it is the alert body from
`pasteKey`, and `TranscriptionRecordingCopyTests` pins it verbatim); all three cloud
*audio-confirmation* strings (consent); the Deepgram "Audio is sent only for transcription … Model
improvement is opted out." paragraph; the Speechmatics 7-day retention and Model-Training lines;
the Keychain-wait explanation (it explains a system dialog); the Speechmatics "Choose a region
below, then save and test your key." line (it is what explains the disabled Save & test button);
`setupStatus`'s checkmark/circle glyph (real two-state indicator); the `↗` on external links.

## Settings/RecordingSettingsView.swift (9.10, 9.11, 9.12)

- Deleted four icon Labels from "How recording works": "A red menu-bar icon shows while recording",
  "Audio is saved locally, outside your vault", "Manual recordings show a consent reminder",
  "Completed meetings show playback and transcript controls in the calendar" (ES twins likewise).
- The fifth moved under its own toggle: `Toggle("Stop at the scheduled meeting end, after asking
  me")` now carries the secondary line "Imba-Context asks whether to record for five more minutes." /
  "Imba-Context te pregunta si quieres grabar cinco minutos más." Binding unchanged.
- "Recordings live in <path> and are linked to the meeting note via its recording_path." →
  "Recordings are saved in <path>." / "Las grabaciones se guardan en <path>."
- Silence paragraph → "Speech resuming cancels the countdown. Voice detection runs on this Mac." /
  "Si la voz vuelve, la cuenta regresiva se cancela. La detección de voz se ejecuta en este Mac."
- Library section: the audio-removal Label became plain Text and lost `checkmark.shield`; the
  ".md transcripts saved in <path>", "filed under its project, e.g. Recordings/Accurate" and
  "named after their transcript and participants" Labels are deleted (this also removes the
  real-looking project name "Accurate").
- Rename caption → "Renaming sends each transcript to your AI provider." / "Renombrar envía cada
  transcripción a tu proveedor de IA." (kept: data leaves the device).

**Kept:** "Only Imba-Context’s Join button triggers automatic recording … Enable this only when recording
is permitted and participants are informed." (consent); `RecordingSettingsCopy` untouched — pinned
by `TranscriptionRecordingCopyTests`.

## Settings/PrivacySettingsView.swift (9.13, 9.14)

- "What leaves this Mac": every `Label(…, systemImage:)` → `Text(…)`. Removed glyphs: `lock.fill`,
  `iphone`, `icloud`/`icloud.slash`, `checkmark.shield`, `calendar`,
  `network.badge.shield.half.filled`, `terminal`, `square.and.arrow.down`. **Every sentence kept.**
- "Recordings and transcripts stay here until you grant each cloud consent" → "… until you allow
  each cloud provider" / "… hasta que autorices cada proveedor en la nube".
- "Browser call signals stay here and carry no audio" → "Detected browser calls stay on this Mac
  and carry no audio" / "Las llamadas detectadas en el navegador se quedan en este Mac y no llevan
  audio"; data row "Browser call signals" → "Browser calls" / "Llamadas del navegador".
- "Codex indexing reads only linked project folders" → "Codex sessions are read only from the
  project folders you link" / "Las sesiones de Codex se leen solo desde las carpetas de proyecto
  que vinculas".
- "Calendar cache, projects & briefs" → "Calendar, projects and briefs" / "Calendario, proyectos y
  resúmenes".
- Button "Clear calendar cache" → "Reset calendar data" / "Restablecer los datos del calendario";
  dialog "Clear cached events? Accounts and settings are kept; the next sync refetches them." →
  "Delete the calendar events saved on this Mac? Your accounts and settings are kept, and the next
  sync brings the events back." (ES likewise); confirm button "Clear cache" → "Delete events" /
  "Eliminar eventos". Destructive action and `clearCache()` unchanged.

## Settings/BrowserCallsSettingsView.swift (9.15, 9.16)

- "Best-effort prompt when Zoom/WhatsApp uses the microphone" → "Asks when Zoom/WhatsApp starts
  using the microphone" / "Pregunta cuando Zoom/WhatsApp empieza a usar el micrófono".
- Deleted the perpetual "Native host installed" / "Host nativo instalado" badge (the Status row
  above already says Connected / Not connected). Its `HStack` collapsed to the bare button.
- "The native host accepts messages only from this exact extension ID and queues them locally for
  Imba-Context. It has no network access and never receives audio." → "Imba-Context accepts messages only from
  this exact extension ID. They never carry audio or page content." / "Imba-Context acepta mensajes solo
  de este ID de extensión exacto. Nunca llevan audio ni el contenido de la página." (security fact
  kept, "native host" dropped).
- "Chrome extension and native messaging setup are available in the standard direct-download
  edition." → "Available in the direct-download edition." / "Disponible en la edición de descarga
  directa." (Not "Not available in the App Store edition.": `DistributionCapabilities
  .supportsChromeNativeMessaging` is `!isMacAppStore && !AppPaths.isStaging`, so this branch also
  fires in **staging** builds, where an App Store sentence would be false.)
- App Store detection blurb shortened to "Call detection isn’t available in the App Store edition.
  Recordings capture your microphone only." (ES likewise).
- Section "Permission health" → "Permissions" / "Permisos".
- "This edition records microphone audio only. Per-app system audio capture has not been validated
  for App Sandbox." → first sentence only.
- `BrowserCallsCopy.extensionConnected`: "Connected: Chrome can now send local call signals to
  Imba-Context." → "Connected: Chrome can now tell Imba-Context when a call starts." / "Conectado: Chrome ya
  puede avisar a Imba-Context cuando empieza una llamada." The "Connected"/"Conectado" prefix is
  preserved, so `BrowserCallsCopy.isSuccessStatus` and
  `NotificationsCallsAICopyTests.bothRenderingsOfTheCallOutcomesReadAsSuccess` still pass.
- **Kept:** the `questionmark.circle.fill` on the System-audio row — it is the unknown-state member
  of the same indicator column as the granted/denied icons beside it.

## Settings/MacCalendarSettingsSection.swift (9.9)

- Deleted the `"EventKit status"` row: the label, the `HalleStatusBadge(primary.state.uiLabel)` and
  the "\(n) read-only" / "\(n) solo lectura" count. Replaced with a failure-only line:
  "Calendar access is turned off for Imba-Context." / "El acceso a Calendario está desactivado para
  Imba-Context." (orange), shown only when `primary.state == .denied`.
- Selected-calendars Label → plain Text, no `checkmark.circle.fill`, no green; copy
  "\(n) calendars selected · meetings appear in your workspace." → "\(n) calendars selected" /
  "\(n) calendarios seleccionados" (singular forms kept in both languages).
- "Disconnecting removes Imba-Context’s imported calendar cache. Your accounts and events remain in
  macOS." → "Disconnecting removes the calendars Imba-Context imported. Your accounts and events stay in
  macOS." / "Al desconectar se eliminan los calendarios que Imba-Context importó. …"

## Settings — smaller files

- **NotificationsSettingsView.swift** (9.17): the whole `Section("Actions" / "Acciones")` deleted —
  it held one `bell.badge` Label and no control.
- **SettingsView.swift** (9.18): the three About links lost their glyphs (`arrow.down.circle`,
  `star`, `cup.and.saucer`) and became plain `Link(title, destination:)`. Destinations unchanged.
  The sidebar `Label(group.title, systemImage: group.symbol)` is **kept** (functional navigation).
- **SettingsNavigation.swift** (9.22): `accountDisclosure(hasAccount: true)` rewritten — "keeps its
  own calendar on that service" → "stores"; "Audio reaches that service from a phone, which uploads
  a recording for it to transcribe" → "; a phone signed in to it can upload recordings to be
  transcribed". Still 3 lines, still contains "no audio", still no retention claim, so all three
  `SettingsNavigationTests` account-disclosure tests hold.
- **AccountsSettingsView.swift** (9.19): `checkmark.seal.fill` dropped from "Google OAuth client
  configured" (now plain green Text). The pane is already behind a DisclosureGroup and only appears
  in DEBUG/staging or when the shipped client cannot sign in, so no further hiding was done.
- **AccountAgentTokensSection.swift**: `Label("Access created: …", systemImage: "checkmark.seal")` →
  `Text(…)`.
- **MacTranscriptArchiveSection.swift**: "The account could not accept this recording’s transcript
  or metadata." → "Your account could not accept this transcript." / "Tu cuenta no pudo aceptar
  esta transcripción."
- **CalendarSettingsView.swift**: the perpetual `HalleStatusBadge("Primary" / "Principal")` on the
  primary calendar → plain caption text. (`HalleStatusBadge` itself lives in `Workspace/HalleUI.swift`
  — not touched.)
- **NotesSettingsView.swift**: dropped the "Optional. " / "Opcional. " prefix; the toggle above is
  the opt-in.

## AI/AISettingsView.swift (9.20, 9.21)

- The `✓`/`✗` glyphs are gone. Added `@State private var testSucceeded` and the colour now reads
  that instead of `testResult.hasPrefix("✓")`. It is set from `result.ok` (not hard-coded true), so
  a provider that connects but returns an empty reply still reads red, with its own message
  "Connected, but the provider sent no reply." / "Conectado, pero el proveedor no respondió nada.";
  a thrown error shows `error.localizedDescription` alone. The latency in ms and the echoed `detail` are
  no longer shown (`ConnectionTestResult.latencyMs` / `.detail` are still defined and still
  returned by the providers; only the UI stopped printing them).
- Privacy caption: "Off by default. When disabled, remote providers receive project notes with raw
  transcript sections removed, but not imported ChatGPT, Codex, or WhatsApp conversation text.
  Local Ollama and LM Studio providers can use that local context without uploading it." →
  "While this is off, cloud providers receive project notes without transcript text, and never your
  imported conversations. A local provider can read all of it without uploading anything." / ES
  twin rewritten to match. Substance (what leaves the device) kept; provider product names dropped.
- "Key stored in macOS Keychain" → "Key saved" / "Clave guardada"; "No key stored" → "No key saved".
- `AISettingsCopy` (provider / apiKeyPrompt / testConnection) untouched — pinned by
  `NotificationsCallsAICopyTests`.

## Shared/ (10.1 – 10.4)

**SharedMeetingsView.swift**
- Pairing blurb: "… Selected titles, projects, optional links and times are encrypted and sent to
  the coordinator; device and recording-segment status is visible there. …" → "Pair Imba-Context on
  devices you trust. The meeting titles, projects, links and times you select are sent encrypted,
  and paired devices can see which one is recording; audio stays on the device that records it." /
  "Vincula Imba-Context en dispositivos de confianza. Los títulos, proyectos, enlaces y horarios de
  reunión que elijas se envían cifrados, y los dispositivos vinculados pueden ver cuál está
  grabando; el audio permanece en el dispositivo que lo graba." Encryption kept, "coordinator"
  dropped, **and the fact that linked devices see recording status is kept here** — it was
  previously said in three places (this blurb, the `:201` duplicate, and the coordinator's
  "Recording on this Mac" status), all of which I shortened, so it now lives exactly once.
- The duplicate "Only meeting details and recording-segment status are shared. Full audio stays on
  the device that captured it." line deleted — the pairing blurb now says it once.
- New-meeting sheet: "The meeting will be shared as metadata only. …" → "Only the meeting’s details
  are shared, never audio. Start recording on the device that should capture it." / "Solo se
  comparten los detalles de la reunión, nunca el audio. …"
- Keychain wording (10.3): "Could not check this Mac’s saved device link." → "Couldn’t read this
  Mac’s pairing."; button "Retry Keychain check" → "Try again" / "Reintentar"; "Checking for a
  saved device link…" and "Waiting for the saved-device check to finish…" (×2) → "Checking this
  Mac’s pairing…" / "Revisando el vínculo de este Mac…"; "Linked-device details are unavailable
  until Keychain access is restored." → "Linked devices are unavailable until this Mac’s pairing
  can be read." (same shape for the shared-meetings branch).
- Button "Create workspace & invitation" / "Crear espacio de trabajo e invitación" → "Create
  invitation" / "Crear invitación" (10.4).
- Status section (10.2): `Section("Status") { Label(status, systemImage: "checkmark.circle") }` →
  `Section { Text(status) }` — no title, no check. The error section keeps its warning glyph.

**SharedMeetingCoordinator.swift** — plain-language rewrites of five messages:
"The shared meeting service could not complete this action (code)." → "Imba-Context couldn’t complete
this action (code)."; "Recording stopped because this Mac could not renew its shared-session
permission." → "… lost its turn to record this meeting."; "Imba-Context is still checking this Mac's
saved shared-device link. Retry after that check finishes." → "… this Mac's pairing. Try again when
that finishes."; "Imba-Context could not verify this Mac's saved shared-device link. Retry the Keychain
check before pairing or recording." → "Imba-Context couldn't read this Mac's pairing. Try again before
pairing or recording."; "The saved shared-device link is unreadable. It was kept unchanged; retry
the Keychain check or contact support." → "This Mac's pairing can't be read. Nothing was changed —
try again, or contact support." Two status messages shortened: "Devices linked. Shared meeting
details are encrypted; audio stays on the device that records it." → "Devices linked." (the view
says it once now); "Recording on this Mac. Audio stays here; the linked devices can see the
recording status." → "Recording on this Mac. Audio stays here."

`SharedMeetingsCopy` was **not** touched — `SharedMeetingsCopyTests` pins four of its members
verbatim.

## Notifications/ (9.23)

`NotificationCopy.Diagnostic` — these render per meeting in Settings → General → Reminders
(`NotificationsSettingsView` upcoming-reminders list), so they are state, not ornament; rewritten,
not deleted:
- `catchUpWindowPassed`: "The meeting started more than 10 minutes ago; the wake catch-up window
  has passed." → "… ago, so no reminder will arrive." / "La reunión empezó hace más de 10 minutos,
  así que no llegará ningún recordatorio."
- `expired`: "The pending one-shot expired; refresh the agenda to re-arm the wake catch-up." →
  "The reminder expired. Refresh the agenda to set it again." / "El recordatorio expiró. Actualiza
  la agenda para programarlo de nuevo."
- `catchUpClaimed`: "A wake catch-up request was accepted once; delivery has not been confirmed." →
  "macOS accepted this reminder but has not confirmed it arrived." / "macOS aceptó este
  recordatorio, pero no ha confirmado que llegara."
- `notRegistered`: "No pending request is registered yet; refresh the agenda to reconcile
  reminders." → "No reminder is set yet. Refresh the agenda to set it." / "Todavía no hay un
  recordatorio programado. Actualiza la agenda para programarlo."
- `delivered`: "macOS confirmed delivery for this meeting time." → "macOS delivered this reminder."

`NotificationPlanner.ReminderDiagnostic` state title `.catchUpClaimed`: "Catch-up requested;
delivery unconfirmed" → "Delivery unconfirmed", ES "Recuperación solicitada; envío sin confirmar" →
"Envío sin confirmar".

**Untouched on purpose** (pinned verbatim by `SpanishParityTests.reminderDiagnosticsCopyRenders…`):
`permissionUnavailable`, `scheduled(at:)`, `allDay`, `quietHours`. `NotificationCopy.openAgenda`
("Open meeting / Project") is left as is — it is a notification *action* title baked into
`UNNotificationCategory`, and `SpanishParityTests` compares the action-title arrays.

## Transcription/

- **TranscriptShareActions.swift** (5.10, 8.7): button "Open .md" / "Abrir .md" → "Open transcript"
  / "Abrir transcripción"; its accessibilityLabel "Open Markdown file" → "Open transcript". Reveal
  button accessibilityLabel + help "Reveal .md in Finder" → "Show in Finder" / "Mostrar en Finder".
  Download accessibilityLabel "Download as Markdown" and help "Download as a .md file" → "Download
  transcript" / "Descargar transcripción". The three `.help(…)` that restated a visible label are
  deleted (Copy, Open); the icon-only buttons keep theirs. Errors "Could not open/locate the
  Markdown file." → "Could not open/find the transcript." Every accessibilityLabel and action is
  still present.
- **MeetingTranscriptionAction.swift** (8.5): "Review the uncertain provider submission in
  Transcript before retrying." → "Check whether the last upload went through before retrying." /
  "Revisa si el último envío se completó antes de reintentar."
- **TranscriptionEngineResolver.swift** (vendor model names, 9.4 family): picker labels
  "ElevenLabs Scribe v2" → "ElevenLabs", "Deepgram Nova-3" → "Deepgram", "Speechmatics Melia 1
  (fallback)" → "Speechmatics", "Automatic (local or connected cloud)" → "Automatic" /
  "Automático", "On this Mac (Apple Speech)" → "On this Mac" / "En este Mac"; language
  "Automatic (Mac language for local speech)" → "Automatic (your Mac’s language)" / "Automático
  (el idioma de tu Mac)". `SolvedTranscriptionEngine.displayName` likewise, with `.accountCloud`
  "Imba-Context Account Cloud" → "your Imba-Context account" / "tu cuenta Imba-Context" and `.sfSpeech` → "this Mac"
  / "este Mac" — it is only interpolated mid-sentence, at
  `Recording/AudioImportCenter.swift:303-304` (another cleaner's file; the lowercase forms read
  correctly there). Verified with an unfiltered `grep -rn "displayName" Sources/HallE Tests`: that
  is the only caller of `SolvedTranscriptionEngine.displayName`, and no test asserts on it. **If
  anyone adds a standalone use of it (a picker row, a badge), re-capitalise those two cases** —
  "your Imba-Context account" / "this Mac" are written to sit mid-sentence. Raw values, `Codable`
  conformance and routing are untouched.
  The consent record `purpose: "… (Scribe v2)"` and the ElevenLabs audio-confirmation dialog keep
  the model name — they are a stored consent and a consent disclosure.

## Also changed (smells the audit did not list)

Found by a second pass that grepped `errorDescription`, `informativeText`, `messageText` and bare
`return "…"` literals across all my directories, not just the files the audit named.

- **`Pipelines/DurableCapturePipeline.swift:118-127`** — the error text behind the toggle I renamed:
  "AI synthesis failed (\(detail)); transcript was preserved and MD marked pending." → "The summary
  failed (\(detail)). Your transcript was saved."; "Context draft must be explicitly reviewed before
  finalizing Meeting MD." → "Review the note before it is saved." (`DurableCapturePipelineTests`
  matches on the enum cases, never on these strings.)
- **`Transcription/DeepgramCreditMonitor.swift`** — "The monthly spend guard was reached." → "The
  monthly spending limit was reached." and "Projected $X would pass the $Y monthly guard." → "$X
  would pass your $Y monthly limit.", so the alert agrees with the Settings section I renamed to
  "Monthly spending limit". The ES body already said "límite mensual de gasto".

## Scanned, nothing changed

`Intelligence/`, `Sync/`, `Persistence/`, `Models/`, `Obsidian/`, `Google/`, `Backfill/`,
`Discovery/`, `FeatureHooks/`, `Transcription/CloudProcessingConsent.swift`,
`Transcription/{AudioPreflight,TranscriptionProvider,CloudCredentialValidation}.swift`,
`Pipelines/RecordingCoordinator.swift`, `Notifications/NotificationScheduler.swift`.
Notes on a few:
- `Backfill/*` is a developer CLI driven by `HALLE_DEEPGRAM_OP` that `emit`s to stdout — not UI.
- `Google/GoogleEventEditor.swift` reads clean. Two things I left and did **not** fix:
  the calendar picker shows `"\(summary) · \(entry.id)"`, i.e. a raw calendar id (changing it risks
  making duplicate calendar names indistinguishable), and the section header "Saved but not
  confirmed. Retrying checks for this same event first." is a sentence-as-header — but it is a real
  exceptional state, so it stayed.
- `Transcription/TranscriptionProvider.swift:19` still says "… Imba-Context will not use another language
  as a substitute." — the same reassurance I removed from the Settings pane, but here it is the
  body of an error that explains why nothing happened, so it earns its place.
- `Transcription/CloudCredentialValidation.swift:48-63`, `Sync/MacCalendarProvider.swift:128-133`,
  `Intelligence/AliasStore.swift:307-316`, `Obsidian/VaultWriter.swift`, `Discovery/…:177-181`:
  plain, consequential error text; nothing performative or decorative.
- `Pipelines/RecordingCoordinator.swift`, `FeatureHooks/`, `Persistence/`, `Obsidian/` otherwise
  contain only short `NSAlert` strings that are already plain.

## For the integrator (files I may not touch)

1. **`Resources/{en,es}.lproj/Localizable.strings` — nothing required by me.** Every string I
   changed is an inline `PublicUICopy.text(en, es)` / `copy(en, es)` pair, not an `L10n` key. I
   added, renamed and deleted **no** `.strings` key.
2. **`Tests/**` — no test should need editing for my changes.** Checked individually:
   `TranscriptionRecordingCopyTests` (pins `TranscriptionSettingsCopy` and `RecordingSettingsCopy`
   — both untouched), `SharedMeetingsCopyTests` (`SharedMeetingsCopy` — untouched),
   `NotificationsCallsAICopyTests` (`NotificationsSettingsCopy`, `AISettingsCopy` untouched;
   `BrowserCallsCopy.extensionConnected` reworded but keeps its "Connected"/"Conectado" prefix, so
   `isSuccessStatus` still returns true), `SpanishParityTests` (the four pinned `Diagnostic`
   members untouched; `NotificationPlanner` titles are only checked non-empty and EN≠ES),
   `NotificationPlannerTests` (same), `SettingsNavigationTests` (the three account-disclosure
   assertions still hold: 1 line vs 3, disjoint sets, contains "no audio", no retention words),
   `PrivateHTTPTests` (reads seven source files for `URLSession.shared`; I touched none of them).
   Also checked **mechanically**: every string literal of 8+ characters removed by my diff (273 of
   them) was `grep -rF`'d against `Tests/`. Five matched; all five are comments, `@Suite` titles or
   `@Test` names, never assertions — `"Descargar .md"` in a doc comment at
   `TranscriptShareBuilderTests.swift:5`, `"ElevenLabs Scribe v2"` in the suite name at
   `ElevenLabsTranscriptionProviderTests.swift:5`, `"EventKit status"` in two `@Test` display names
   in `LocalSourceDiscoveryTests.swift`, `"Imba-Context Account Cloud"` in a comment at
   `ProdReadinessMacTests.swift:205`, and the bare word `"calendar"`. `grep -rl
   "repositoryRoot\|Sources/HallE" Tests/` returns exactly two files: `PrivateHTTPTests` (reads
   seven provider/API files for `URLSession.shared` — I touched none of them) and
   `PermissionStringsTests` (reads `scripts/build.sh` — untouched).
   **Still not a test run** — see "Not verified" below.
3. **`Discovery/LocalSourceDiscovery.swift:15-22`, `DiscoveredSourceState.uiLabel`, is now a
   one-caller symbol and is English-only** ("Detected" / "Requires permission" / "Ready" — no
   Spanish twin). I removed the Settings call site; the only remaining one is
   `Onboarding/OnboardingView.swift:207`, which audit item 3.4 tells the onboarding cleaner to
   delete. **If they do, `uiLabel` becomes dead code** — please delete it then, or keep it and give
   it a `PublicUICopy.text` pair. I deliberately did not delete it from under another agent.
4. **Pre-existing Spanish-parity gaps I did not widen or fix** — bare English `String` literals
   with no `PublicUICopy.text` wrapper, so a Spanish user reads them in English today. Wrapping
   them is a separate, larger change than this cleanup; worth one ticket:
   `Shared/SharedMeetingCoordinator.swift` (5 status messages, ~11 error descriptions),
   `Pipelines/DurableCapturePipeline.swift` (3), `Transcription/CloudCredentialValidation.swift`
   (~9), `Transcription/{TranscriptionProvider,AudioPreflight}.swift`,
   `Obsidian/VaultWriter.swift`, `Discovery/LocalSourceDiscovery.swift`, and the English-only
   `detail:` override in `DeepgramCreditMonitor.handle(_:)` that replaces an otherwise bilingual
   notification body. I kept each of these English rather than translating half of a set.
5. **`Settings/BrowserCallsSettingsView.swift` no longer reads
   `ChromeNativeHostInstaller.chromeManifestURL`** (that was the "Native host installed" badge).
   The property is still used inside `Recording/BrowserCallMessageQueue.swift`, so nothing is dead.

## Checks run

- `xcrun swiftc -frontend -parse <file>` on **every** file I touched, plus a sweep over all
  `git diff --name-only -- Sources/HallE/` entries: **all parse clean** (the sweep also covers the
  other two cleaners' files, which also parsed).
- `git -C … diff -- <path>` re-read for each file.
- Grepped `Sources/` and `Tests/` before every symbol-level change (`uiLabel`, `chromeManifestURL`,
  `SolvedTranscriptionEngine.displayName`, `latencyMs`, `accountDisclosure`, `catchUpClaimed`,
  `Diagnostic.*`, `HalleStatusBadge` call sites).

## Not verified

- **No build and no test run.** `swift build` / `swift test` share `.build/` with two other cleaners
  working in this worktree, and the task forbids a full build. `-frontend -parse` catches syntax
  only — it does **not** catch type errors or dangling references. Specifically unproven by me:
  that `Section("ElevenLabs")` resolves to the `LocalizedStringKey` overload (it should; the same
  file already passes plain strings to `TextField`), and that no overload ambiguity arises from the
  `Label` → `Text` swaps inside `Form`/`Section`.
- **Nothing was rendered.** I did not launch the app, so the visual result of removing the
  "EventKit status" row, the Setup-checklist rows and the Actions section is unseen.
- Whether `Settings/AccountsSettingsView.swift` ships to end users at all is still unknown (the
  audit flagged this too); I only removed its seal glyph.
