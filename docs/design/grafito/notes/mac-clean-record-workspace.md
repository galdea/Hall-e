# mac-clean-record-workspace — LLM-UI-smell cleanup

Scope: `Sources/HallE/Recording/**`, `Sources/HallE/Workspace/**`, `Sources/HallE/Onboarding/**`,
`Sources/HallE/Briefing/**` in `.claude/worktrees/design-grafito`.

**No Grafito design system was applied.** No colours, fonts, radii, button styles, forced
appearance, wordmark or layout redesign. Every change below is a deletion of unmotivated
furniture or a rewrite of copy into plain words. Bindings, actions, accessibility labels and
accessibility identifiers are unchanged.

---

## Per file

### `Sources/HallE/Recording/NewRecordingWindowController.swift`

| What | Old → New |
|---|---|
| Form title (audit 6.1) | deleted `Label("A place for every conversation" / "Un espacio para cada conversación", systemImage: "waveform")` — the window title is already "New recording" / "Nueva grabación" |
| Helper under the title (6.2) | deleted "Choose what to record. The name can wait until afterwards." / "Elige qué grabar. El nombre puede esperar." |
| Helper under the name field (6.2) | deleted "Leave it blank and Imba-Context asks once recording has started." / "Déjalo en blanco y Imba-Context lo pregunta cuando la grabación ya empezó." — the field is already labelled "(optional)" and has a placeholder |
| Footer (6.3) | deleted "Saved on this Mac" / "Se guarda en este Mac" |

Kept: "Tell everyone before recording." (consent), `MeetingAudioPresentation.explanation(for:)`
(says what each audio source captures), the Test-Mac-audio control and its
`recording.testMacAudio*` identifiers.

### `Sources/HallE/Recording/MeetingNotesView.swift`

| What | Old → New |
|---|---|
| Export button (audit 5.10 family, not in the audit's list) | "Export .md" / "Exportar .md" → "Export…" / "Exportar…" |
| Helper text (7.1) | deleted "Keep decisions, questions, and next steps here. Your writing is saved automatically." / "Anota decisiones, preguntas y próximos pasos. Lo que escribas se guarda automáticamente." |
| Saved/private line (7.2) | deleted the whole `Label` — "All changes saved on this Mac" / "Todos los cambios guardados en este Mac" and "Private notes · no account needed" / "Notas privadas · sin cuenta". The **"Show notes folder" button and the error branch were kept.** |

Kept deliberately: the `TextEditor` fill + stroke (7.3). The audit files that stroke under
"Grafito conflicts", not smells, and removing it is a restyle.

### `Sources/HallE/Recording/RecordingArtifactViews.swift`

| What | Old → New |
|---|---|
| Open button (5.10) | "Open .md" / "Abrir .md" → "Open transcript" / "Abrir transcripción" (wording taken from the other cleaner's `TranscriptShareActions`) |
| `provenance` account branch (8.4) | "Imported from your account · \(provider.capitalized)" / "Importado desde tu cuenta · \(provider.capitalized)" → "Imported from your account" / "Importado desde tu cuenta" (provider name dropped) |
| `provenance` stop reason (8.4) | a manually stopped recording now returns "Local recording" / "Grabación local" instead of "Stopped: manually" / "Detenida: manualmente". The other six reasons are unchanged — they explain a capture that ended **without** the user. |
| Provider attribution line (8.3) | deleted "Transcribed with X · speaker labels are anonymous" / "Transcrita con X · las etiquetas de hablante son anónimas" (whole `if let metadata = current?.providerMetadata` block) |
| Speechmatics retry (8.6) | "Starting the separately confirmed attempt…" / "Iniciando el intento confirmado por separado…" → "Uploading again…" / "Subiendo de nuevo…" |
| Speechmatics retry result (8.6) | "Attempt queued. The existing transcript is kept until a replacement completes." / "Intento en cola. La transcripción existente se conserva hasta que se complete un reemplazo." → "Uploading again. The existing transcript is kept." / "Subiendo de nuevo. Se conserva la transcripción existente." (keeps the substance: the existing transcript survives) |

Kept: the red live banner, the mic/Mac-audio level labels, the orange failure box, the
Speechmatics double-charge confirmation (consequential), "I checked; upload a new attempt…".

### `Sources/HallE/Recording/AudioImportCenter.swift`

| What | Old → New |
|---|---|
| Summary badge row (8.1) | deleted all four `HalleStatusBadge`s ("N imported", "N duplicates skipped", "N unsupported", "N failed" / "N importados", "N duplicados omitidos", "N no compatibles", "N con error"). They were shown even at zero and duplicated the sections below, which already hide themselves when empty. |
| Held result (8.2) | "Nothing was sent for transcription. Each recording is in your library with a Transcribe button, which uses your current engine, consent and spending settings." / "No se envió nada a transcribir. Cada grabación está en tu biblioteca con un botón Transcribir, que usa tu motor, consentimiento y límite de gasto actuales." → "Nothing was sent for transcription. Use Transcribe on each recording when you want one." / "No se envió nada a transcribir. Usa Transcribir en cada grabación cuando quieras una." |
| Queued result (8.2) | "Transcription is queued with your current engine, consent and spending settings. Progress and any error appear on each recording, where you can retry." / "La transcripción quedó en cola con…" → "Transcribing. Progress and any error appear on each recording." / "Transcribiendo. El progreso y cualquier error aparecen en cada grabación." |

**Kept against the audit:** the open-panel message "…Select any .halle.json sidecars together with
their audio." / "…Selecciona los archivos .halle.json junto con su audio." In the sandboxed build
the user *must* select the sidecar for its metadata to arrive, so this is an instruction for the
task in front of them, not an explanation of the backend. Also kept: the cost-confirmation sheet
in full (money and consent).

### `Sources/HallE/Recording/Screen/ScreenRecordingViews.swift`

| What | Old → New |
|---|---|
| `ScreenRecordingCopy.neverUploaded` (1.5) | "Saved next to the meeting's audio. Never uploaded." / "Se guarda junto al audio de la reunión. Nunca se sube." → "Never uploaded." / "Nunca se sube." |

Shortened rather than deleted: the consent sheet states the same fact, but it is a **one-time**
gate (`AppPreferences.screenRecordingConsentGranted`), so it is not shown on this flow every time.
The symbol is kept — `Tests/HallETests/ScreenRecordingUITests.swift:182` references it.

**Kept against the audit (1.4):** `.foregroundStyle(.purple)` on "Recording screen". Purple is the
screen-clip colour the menu-bar item also uses (`StatusItemController.swift:69`), so it is a
consistent state colour, and recolouring is a restyle. Also kept: the monospaced clip file name
(a real file name), the whole `ScreenClipsSection`, the consent row.

### `Sources/HallE/Workspace/WorkspaceRootView.swift`

| What | Old → New |
|---|---|
| Empty Today heading (5.1) | "Ready when you are" / "Listo cuando tú quieras" → "No meetings yet" / "Aún no hay reuniones" |
| Empty Today detail (5.2) | "Start a recording from the toolbar. Connect a calendar later if you want your agenda and meeting reminders here." / "Inicia una grabación desde la barra superior. Conecta un calendario después si quieres ver tu agenda y recordatorios aquí." → "Connect a calendar to see your agenda and meeting reminders here." / "Conecta un calendario para ver tu agenda y tus recordatorios aquí." (the sentence pointing at an on-screen button is gone; no new button was added) |
| Project row icon (5.17) | deleted `Image(systemName: "folder.fill")` — the same icon on every row |
| Project health badge (5.14) | now shown only when `ProjectDetailCopy.needsAttention(health)`; also switched from the raw `snapshot.health.capitalized` to the localized `ProjectDetailCopy.health(...)` — **this also fixes a Spanish-parity defect: the list row showed the untranslated English value while the project overview showed the translated one** |
| Empty brief (5.15) | "No generated brief yet" / "Aún sin resumen generado" → "No brief yet" / "Aún sin resumen" |
| Project row metadata (5.16) | deleted the valueless `Label("Follow-ups" / "Seguimientos", systemImage: "checklist")` (it carried no count) |
| Search footer (5.3) | deleted "\(n) notes indexed" / "\(n) notas indexadas"; deleted the button's `.help`, which was "Read every Imba-Context note again and search once more" / "Vuelve a leer todas las notas de Imba-Context y busca de nuevo" — it only restated the button; button "Rebuild index" / "Reconstruir índice" → "Search all notes again" / "Volver a buscar en todas las notas" |
| People list (5.25) | "No email signals" / "Sin señales de correo" → "No email" / "Sin correo" |
| People list a11y hint (5.25) | "Shows their projects and signals" / "Muestra sus proyectos y señales" → "Shows their projects and contact details" / "Muestra sus proyectos y datos de contacto" (both halves edited — the Spanish argument is on the following line; verified against `PersonDetailView`, which shows emails, phones, projects and notes) |
| Recording row badge (5.8) | the transcript-status pill is now hidden when the status is `.completed` ("Ready" / "Lista"); Failed / Transcribing / Pending still show |

Kept deliberately: the two remaining icon+count labels on a project row (calendar, externaldrive).
The audit wants text nouns ("3 meetings · 2 sources"), but the codebase has no plural helper and
"1 meetings" would be worse; the icons do carry the noun. Flagged for the integrator below.
Also kept: the "Rebuild index" action itself — Settings is not in my scope, so the control stays
where it is rather than disappearing.

### `Sources/HallE/Workspace/WorkspaceDetailViews.swift`

| What | Old → New |
|---|---|
| `MeetingStateRow` (5.7) | deleted the `HalleStatusBadge` ("Now" / "Next" / "Ended" via `agenda.now`, `agenda.next`) and `stateLabel` / `stateTone`. The relative line now carries the state in words and **a past meeting reads correctly**: it used to say "Starts 3 h ago" / "Comienza hace 3 h"; it now says "Ended 3 h ago" / "Terminada hace 3 h". Active and future are unchanged ("Ends …" / "Starts …"). |
| Classification confidence (5.4) | deleted "Classification confidence: N%" / "Confianza de la clasificación: N%" |
| Empty commitments (5.5) | "No indexed commitments" / "No hay compromisos indexados" → "No open commitments" / "Sin compromisos abiertos" |
| Section title (5.6) | "Calendar context" / "Contexto del calendario" → "Description" / "Descripción" |
| `inspectorSection` (5.9) | dropped the `symbol:` parameter and the `Label`; headers are now plain `Text`. Call sites updated: Project, Attendees, Recording/Transcript, Open commitments, Description. |
| Transcript status pill, inspector (5.8) | hidden when `.completed` |
| Transcript status pill, recording detail (5.8) | hidden when `.completed` |
| Privacy preview hero (5.12) | deleted `Image(systemName: "hand.raised.fill")` |
| Privacy preview lock line (5.12) | deleted `Label(L10n.text("chatgpt.rawOff"), systemImage: "lock.fill").foregroundStyle(.green)`. **This was also wrong:** it was unconditional, so it claimed "Raw transcripts are excluded" even while the toggle below had included them. The toggle and its orange warning carry the truth. |
| Privacy preview card (5.13) | `HalleCard { … }` → plain `VStack` (bordered box around a four-line summary) |
| Delete confirmation (5.11) | " The service has no confirmed Mac delivery yet." / " El servicio aún no tiene confirmación de entrega en el Mac." → " This transcript may not be saved on this Mac yet." / " Puede que esta transcripción todavía no esté guardada en este Mac." — the other cleaner's wording for the twin string in `AccountAgendaView`, and more honest: `deliveredAt == nil` means unconfirmed, not certainly absent |
| Markdown buttons (5.10) | "Open .md" / "Abrir .md" → "Open transcript" / "Abrir transcripción" (matches `TranscriptShareActions` verbatim); "Reveal .md" / "Mostrar .md" → "Show transcript in Finder" / "Mostrar transcripción en Finder" — **deliberately longer than the other cleaner's "Show in Finder"**, because this one is a visible labelled button sitting in the same `HStack` as "Show recording folder", and a bare "Show in Finder" would not say which of the two it reveals. Theirs labels an icon inside a transcript-only bar, where the shorter form is unambiguous. |
| Reveal button, same row (not in the audit) | "Reveal recording folder" / "Mostrar la carpeta de la grabación" → "Show recording folder" / "Mostrar la carpeta de la grabación" — one verb for the two adjacent buttons that do the same kind of thing |

### `Sources/HallE/Workspace/ProjectIntelligenceViews.swift`

| What | Old → New |
|---|---|
| Metric pills (5.18) | deleted all four `MetricPill`s (meetings / open follow-ups / notes / sources). The unused `openActions` and `notes` computed properties were deleted with them. |
| Health badge (5.14) | shown only when `ProjectDetailCopy.needsAttention(snapshot.health)` |
| Assistant confidence (5.19) | deleted "Assistant confidence: N%" / "Confianza del asistente: N%" |
| Empty brief card (5.20) | the whole `HalleCard` with `wand.and.stars` was deleted: "No project brief yet" / "Aún no hay resumen del proyecto" and "Refresh to build a cited status from linked project data." / "Actualiza para generar un estado con citas a partir de los datos del proyecto." → one line "No brief yet" / "Aún sin resumen" beside the existing Refresh button |
| Section headers (5.21, partial) | `dashboardSection` dropped its `symbol:` parameter; `GroupBox` labels are plain `Text`. The GroupBox and the two-column layout were **kept** (relayout is a restyle). |
| Bullets (5.22) | `Label($0, systemImage: "circle.fill")` → plain `Text($0)` |
| Empty next steps (5.15) | "No generated next steps" / "Sin próximos pasos generados" → "No next steps" / "Sin próximos pasos" |
| Empty agenda (5.15) | "No generated agenda" / "Sin agenda generada" → "No agenda" / "Sin agenda" |
| Empty activity (5.15) | "No indexed activity" / "Sin actividad indexada" → "No activity" / "Sin actividad" |
| Follow-ups empty state (not in the audit) | "Follow-ups appear here when a project note contains a Imba-Context action block." / "Los seguimientos aparecerán aquí cuando una nota del proyecto incluya acciones de Imba-Context." → "Follow-ups from this project's notes appear here." / "Aquí aparecen los seguimientos de las notas de este proyecto." ("action block" is a file format) |
| Assistant empty state (5.26) | "Imba-Context answers from cited meetings, notes, Codex sessions, and imported conversations." / "Imba-Context responde citando reuniones, notas, sesiones de Codex y conversaciones importadas." → "Answers cite the meetings and notes in this project." / "Las respuestas citan las reuniones y notas de este proyecto." |
| Sensitive-content notice (5.27) | "Imported conversations and raw transcripts stay out of cloud prompts until enabled in AI settings." / "Las conversaciones importadas y las transcripciones sin editar no se envían a la nube hasta que lo habilites en los ajustes de IA." → "Raw transcripts and imported chats aren't sent to cloud AI until you allow it in AI settings." / "Las transcripciones completas y los chats importados no se envían a la IA en la nube hasta que lo permitas en los ajustes de IA." (**shortened, not deleted**: it drops the word "prompts" but keeps the scope — *raw* transcripts, *cloud AI*, *until you enable it*. Dropping "raw"/"cloud AI" would have over-claimed, since a signed-in user's transcripts do reach their account.) |
| Sources header (5.27) | deleted "Every source stays with this project." / "Cada fuente queda solo en este proyecto." |
| Detected CLIs (5.27) | deleted the whole row ("Detected local tools (no auth files read): …" / "Herramientas locales detectadas (sin leer credenciales): …") and the now-unused `discoveredTools` state |
| App Store notice (5.27) | "Codex session import is unavailable in the Mac App Store edition because it would read ~/.codex outside a user-selected folder. Import ChatGPT JSON or WhatsApp exports instead." / "…porque leería ~/.codex fuera de una carpeta elegida por ti…" → "Codex session import isn't available in the App Store edition. Import ChatGPT or WhatsApp exports instead." / "La importación de sesiones de Codex no está disponible en la edición de la App Store. Importa exportaciones de ChatGPT o WhatsApp." |
| ChatGPT import subtitle (5.33 family) | "Choose what becomes context for \(name)." / "Elige qué será contexto de \(name)." → "Choose which conversations to add to \(name)." / "Elige qué conversaciones agregar a \(name)." |

**Kept against the audit (5.28):** the three canned question chips. The audit marks them an owner
decision, and they are functional (they fill the field).
Kept: "Only selected conversation text is copied into Imba-Context." (a data disclosure, already short).

### `Sources/HallE/Workspace/ContextReviewSheet.swift`

| What | Old → New |
|---|---|
| Suggestion glyph (5.32) | deleted `Image(systemName: "sparkles")` |
| New-project banner (5.33) | "New project detected: X" → "Possible new project: X" (Spanish already said "Posible proyecto nuevo: X", so this also removes an EN/ES mismatch) |
| Card header (5.33) | deleted `Image(systemName: "tray.and.arrow.down")`; "Confirm project context" / "Confirmar contexto del proyecto" → "Confirm the project" / "Confirmar el proyecto" |
| Segment tag chip (5.35) | `Text("#\(tag)").font(.caption.monospaced())` in a `.secondary.opacity(0.15)` `Capsule()` → plain `.caption` secondary text |
| Segment confidence (5.35) | deleted the "NN%" |
| Assign button (5.33) | "Assign & Learn" / "Asignar y aprender" → "Assign" / "Asignar" |
| Card-in-card (5.34) | removed the inner `.background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))` on each segment; segments are now separated by padding inside the single outer container |
| MD_PENDING badge (5.29) | deleted `HalleStatusBadge(text: "MD_PENDING", tone: .warning)` |
| Pending header (5.30) | "Markdown pending · transcript preserved" / "Markdown pendiente · transcripción conservada" → "Summary failed — transcript saved." / "El resumen falló — transcripción guardada." |
| Pending paragraph (5.30) | deleted "AI synthesis did not complete. Your transcript is safely saved on disk; retry AI or review and finalize the transcript-only Markdown." / "La síntesis con IA no se completó. Tu transcripción está a salvo en disco; …" — the header and the two buttons now say all of it |
| Retry button (5.30) | "Retry AI summary" / "Reintentar resumen con IA" → "Retry summary" / "Reintentar resumen" |
| Fallback button (5.30) | "Approve & finalize without AI" / "Aprobar y finalizar sin IA" → "Save without summary" / "Guardar sin resumen" |
| Draft header (5.30) | "Review before finalizing .md" / "Revisar antes de finalizar .md" (+ `doc.text.magnifyingglass`) → plain text "Review the note" / "Revisa la nota" |
| Draft toggle (slash label) | "Inspect / edit draft" / "Ver / editar borrador" → "Edit draft" / "Editar borrador" |
| Draft paragraph (5.30) | deleted "The transcript is saved. Confirm this draft to write and index the final Markdown file." / "La transcripción está guardada. Confirma este borrador para escribir e indexar el archivo Markdown final." |
| Confirm button (5.30) | "Approve & finalize .md" / "Aprobar y finalizar .md" → "Save note" / "Guardar la nota" |
| Finalized seal (5.31) | deleted `finalizedBadge` entirely (`checkmark.seal.fill` + "Markdown reviewed and finalized" / "Markdown revisado y finalizado"); `.reviewed` and `.indexed` now render `EmptyView()` like the other quiet stages |

The pipeline error itself (`checkpoint.lastError`) and the draft `TextEditor` are untouched.

### `Sources/HallE/Workspace/ProjectDetailView.swift`

| What | Old → New |
|---|---|
| File buttons (5.23) | `Label("PROJECT.md", …)` and `Label("CONTEXT.md", …)` → `Label("Project file" / "Archivo del proyecto", …)` in both branches |
| Identifier row (5.24) | deleted `LabeledContent("Identifier" / "Identificador", value: project.id)` and the footer "The identifier does not change when you rename the project." / "El identificador no cambia cuando renombras el proyecto." |
| Alias strength badge (Smell 3, not in the audit) | `HalleStatusBadge(aliasStrength)` is now hidden when the strength is `.normal` — which is what `ProjectEditorView` always creates, so every keyword carried a "Normal" / "Normal" pill |

Kept: "Export context" / "Exportar contexto" (the audit itself proposes this wording elsewhere).

### `Sources/HallE/Workspace/ProjectDetailTabs.swift`

Added `ProjectDetailCopy.needsAttention(_:)` so the list row and the project overview share one
rule for when a health badge is worth showing (false for `on-track` / `on track` / `unknown` /
empty). Nothing else in that file changed; `ProjectDetailCopy.health` is untouched and its test
(`ProjectDetailTabTests.swift:93-98`) still holds.

### `Sources/HallE/Workspace/DirectoryEditors.swift`

| What | Old → New |
|---|---|
| Keyword header (5.25) | "Classification keywords, one per line" / "Palabras clave de clasificación, una por línea" → "Keywords, one per line" / "Palabras clave, una por línea" |
| Identifier footnote (5.24) | deleted "The identifier does not change when you rename the project." / "El identificador no cambia cuando renombras el proyecto." |
| Person section (5.25) | "Projects and classification signals" / "Proyectos y señales de clasificación" → "Projects" / "Proyectos" |

Kept: the keyword `TextEditor`'s stroke and monospaced font (restyle, not a smell).

### `Sources/HallE/Workspace/ProjectSyncStatusView.swift`

| What | Old → New |
|---|---|
| Unnamed projects (8.8) | "\(n) project(s) on the service have no name and were skipped." / "\(n) proyecto(s) del servicio no tienen nombre y se omitieron." → "…in your account…" / "…de tu cuenta…" |
| Conflict button (8.8) | "Keep the server version" / "Conservar la del servidor" → "Keep the version in my account" / "Conservar la versión de mi cuenta". Verified against `AccountProjectSyncModel.resolveProjectConflict(_:keepServer:)`, which calls `adoptServerRow` — it adopts the account's row in every branch. Wording matches the other cleaner's identical button in `AccountAgendaView`. |
| Refusal (8.8) | "“\(name)” was refused by the account service." / "El servicio de cuentas rechazó «\(name)»." → "Your account refused “\(name)”." / "Tu cuenta rechazó «\(name)»." |

### `Sources/HallE/Workspace/MeetingProjectChooser.swift` (not in the audit)

| What | Old → New |
|---|---|
| Suggestion evidence, confirmed case | "Previously confirmed occurrences with the same title and calendar context: \(n)." / "Reuniones anteriores confirmadas con el mismo título y contexto de calendario: \(n)." → "You chose it for \(n) earlier meeting(s) with this title." / "Lo elegiste en \(n) reunión(es) anteriores con este título." |
| Suggestion evidence, rule case | "Local rule · \(reason)" / "Regla local · \(reason)" → "It matches this project's keywords." / "Coincide con las palabras clave de este proyecto." |

The `reason` string came from `RulesEngine` and is English-only scoring notation
(`"title: Accurate (weak) (shared×2)"`), so a Spanish user was reading raw engine output. The
`.rule(String)` case itself is untouched; only the view stops printing its payload.

### `Sources/HallE/Onboarding/OnboardingView.swift`

| What | Old → New |
|---|---|
| Step counter (3.10) | deleted "\(n) of \(m)" / "\(n) de \(m)". The labelled capsules remain as the single position indicator. |
| Hero glyph (3.7) | `header` dropped its `symbol:` parameter and the 32-pt accent `Image` (was `mic` and `text.bubble`, both `accessibilityHidden`) |
| OAuth caption (3.1) | deleted "No OAuth or calendar permission is required to explore Imba-Context or take local notes. Sign in anytime to sync across devices." / "No necesitas OAuth ni permiso de calendario…". The signed-out branch now shows no caption: the button beside it already reads "Sign in to sync & record" / "Inicia sesión para sincronizar y grabar". The other two branches are unchanged. |
| Local-notes check (3.2) | the green check "Local notes ready (no account required)" / "Notas locales listas (sin cuenta obligatoria)" is gone; only the failure "Local notes folder needs write permission" / "La carpeta de notas locales necesita permiso de escritura" is shown |
| Step 2 title (3.6) | "Your Mac can transcribe this" / "Tu Mac puede transcribirlo" → "Transcription" / "Transcripción" (the audit's own first suggestion). **The detail line was left exactly as it was**: this header renders above both the local and the cloud branch, so any new sentence about where transcription runs would be false for a cloud user. |
| Settings tour 1 (3.5) | deleted "Your existing provider choice is preserved. Local transcription is available from Settings → Transcription." / "Se conserva tu proveedor actual. Puedes elegir transcripción local en Ajustes → Transcripción." |
| Settings tour 2 (3.5) | deleted "Cloud transcription, calendars and reminders are all optional, and all in Settings: Transcription & AI, Account, and Reminders under General." / "La transcripción en la nube, los calendarios y los recordatorios son opcionales y están en Ajustes: …" |
| Calendar discovery row (3.4) | deleted `Label("Apple Calendars" / "Calendarios de Apple", systemImage: "calendar")` + `"· \(calendarSource.state.uiLabel)"` |
| Detected CLIs (3.3) | deleted "Detected local tools (executable check only): …" / "Herramientas locales detectadas (solo ejecutables): …", and with it the `discoveredTools` state and its refresh |
| Mic-test caption (3.11) | "Speak for 8 seconds. This disposable sample stays on your Mac and is deleted after the check." / "Habla durante 8 segundos. Esta muestra temporal queda en tu Mac y se elimina al terminar la prueba." → "Speak for 8 seconds. The sample stays on this Mac and is deleted after the check." / "Habla durante 8 segundos. La muestra queda en tu Mac y se elimina al terminar la prueba." (**shortened, not deleted**: only the word "disposable", which the second half already implies. Both privacy halves are intact — *stays on this Mac* and *is deleted*.) |

Kept against the audit:
- 3.8 (`design: .rounded` title) and 3.9 (the accent-tinted "Try it before a meeting" box) — both
  are restyles, which the owner excluded.
- 3.10's app icon + "Imba-Context" wordline. It is not a position indicator, and it is the app's
  identity on first run; only the counter was redundant.
- Step 1's title "Let Imba-Context hear you" — not flagged by the audit, and it says what the step is.
- Every permission `statusRow`, the "Tell participants before recording" lines, and the
  system-audio explanation (consent and real changing state).

### `Sources/HallE/Briefing/**` — deliberately unchanged

The audit's only Briefing finding is the Markdown footer
`"_Reporte Imba-Context · \(briefing.model) · evidencia: \(briefing.transcriptHash.prefix(12))_"`
(`BriefingRenderer.swift:13`) and the same model name in the HTML header.

Left alone, for the owner to decide:
- This is a **generated report document**, not app UI. The brief's rule is about screens.
- Naming the model that wrote a report, and the transcript it was derived from, is an
  AI-authorship and evidence disclosure for a document that gets shared outside the app.
- `BriefingDesignProfile`'s `"Avenir Next"` / `"Helvetica Neue"` and the report CSS (including the
  uppercase, letter-spaced `h2`) are print design under ADR 0003, and changing them is a restyle,
  which this task excludes.

---

## Changes the integrator must make (I cannot touch `Tests/**`, `Resources/**`, `Support/**`)

### Tests that now fail

1. `Tests/HallETests/WorkspaceAccountsCopyTests.swift:68-86`
   `everyStopReasonIsWrittenInBothLanguages` loops over all seven `RecordingStopReason` values and
   asserts `english.hasPrefix("Stopped: ")`, plus two explicit expectations at the end:
   `provenance(session(stopReason: .manual)) == "Stopped: manually"` / `== "Detenida: manualmente"`.
   `.manual` now returns "Local recording" / "Grabación local". Drop `.manual` from the loop array
   and replace the two trailing expectations with the "Local recording" / "Grabación local" pair
   (the test at `:59-64` for `stopReason: nil` already asserts exactly those strings and still
   passes). `stopReasonIdentifiersNeverMoveWithTheLanguage` is unaffected — raw values did not move.

2. `Tests/HallETests/TextOnlySessionTests.swift:259-266`
   `accountProvenanceIsShownLikeAnImportedFile` asserts `badge.contains("Deepgram")` for a
   text-only session with `accountImport.provider == "deepgram"`, then asserts the opposite once
   the provider is nil. The provider name is no longer printed. Replace the first expectation with
   something like `#expect(badge.contains("account") || badge.contains("cuenta"))` (or render it in
   one explicit language) and delete the second, now-tautological one. The imported-file branch
   (`call.m4a`) is unchanged and still passes.

No other test in `Tests/` references a string I changed. Rather than hand-listing strings, the
sweep was **derived from the diff**, so it cannot have gaps: every `-` line of
`git diff -U0 -- Sources/HallE/{Recording,Workspace,Onboarding}` was parsed for quoted literals,
each literal split on its `\(…)` interpolations, and every resulting fragment of 12 characters or
more (180 of them, English and Spanish) run through `grep -rlF` against `Tests/`. Five fragments
hit, none of them a problem:

| Fragment | Where | Why it is fine |
|---|---|---|
| `Next meeting` / `Próxima reunión` | `SpanishParityTests.swift:39,243` | pins `MenuBar/MenuCopy.swift`, not my file; my `dashboardSection("Next meeting", …)` call site still carries the string — only the `symbol:` argument went |
| `Open commitments` | `ScreenRecordingNoticeIntegrationTests.swift:206` | a Markdown heading produced by `ProjectKnowledgeContextBuilder.swift`, which I did not touch |
| `Seguimientos` | `ProdReadinessMacTests.swift:623` | the same: a Markdown export heading |
| `Reveal recording folder` | `RecordingLibraryTests.swift:266` | a **doc comment**, not an assertion (see the convergence section) |

The sweep is string-based, so it cannot see a test that builds the string itself. The two failing
tests below were found by reading the test bodies, not by this grep: `WorkspaceAccountsCopyTests`
asserts a `"Stopped: "` prefix (9 characters, under the fragment threshold) and
`TextOnlySessionTests` asserts `contains("Deepgram")`, a provider name that never appeared as a
literal in my diff.
`WorkspacePlacesTests.swift:340-345` pins `TranscriptStatus.displayLabel` itself, which I did not
change — only the places that *display* it when the status is `.completed`.

### Localizable.strings

- `"chatgpt.rawOff"` (`en.lproj/Localizable.strings:43` = "Raw transcripts are excluded";
  `es.lproj:43` = "Las transcripciones completas están excluidas") is now **unused** — its only
  call site was the green lock line I deleted. **Delete the key from both files.** No test
  references it.
- `"agenda.now"` and `"agenda.next"` (`en.lproj:24-25`, `es.lproj:24-25`) now have **zero call
  sites in `Sources/` and `Tests/`**: I removed the `MeetingStateRow` badge and the other macOS
  cleaner removed the `MeetingHeroCard` badge in `Agenda/AgendaView.swift` (confirmed by grepping
  the current tree, which holds both diffs). Delete the keys only after both cleanup branches are
  merged, and re-grep first. Their change also leaves `"agenda.empty.today"` unused — that one is
  theirs to report, noted here only because it lands in the same two files.
- No key I use was added, renamed or removed otherwise. `"chatgpt.preview"` ("Privacy preview" /
  "Vista previa de privacidad") is kept as is — the audit (5.12) suggests renaming the sheet to
  "Export context", which is an owner call, not a smell.

### Symbols kept alive only for a test

`ScreenRecordingCopy.neverUploaded` and `ScreenRecordingCopy.recordingNow` are referenced by
`Tests/HallETests/ScreenRecordingUITests.swift:179,182`. Both still exist and are still used in the
UI; `neverUploaded`'s text is shorter. Nothing to do unless the copy list is re-pinned.

### Convergence with the other macOS cleaner — checked against their actual diff

**Snapshot caveat:** this is their working tree as it stood when I read it, and they are still
editing. Re-diff these strings before merging the two branches.

I read their in-tree changes (`git diff -- Sources/HallE/Transcription/TranscriptShareActions.swift
Sources/HallE/Agenda/AccountAgendaView.swift Sources/HallE/Agenda/AgendaView.swift`) and then
changed my strings to match theirs exactly. No mismatch is left in the shared wording:

| Shared phrase | Theirs | Mine |
|---|---|---|
| Open the transcript file | "Open transcript" / "Abrir transcripción" (`TranscriptShareActions`) | same, at `RecordingArtifactViews` and `WorkspaceDetailViews` |
| Reveal it | "Show in Finder" / "Mostrar en Finder" | **intentionally different**: "Show transcript in Finder" / "Mostrar transcripción en Finder", for the reason in the table above |
| Unconfirmed local copy (5.11) | " This transcript may not be saved on this Mac yet." / " Puede que esta transcripción todavía no esté guardada en este Mac." (`AccountAgendaView`) | same |
| Sync conflict button (8.8) | "Keep the version in my account" / "Conservar la versión de mi cuenta" (`AccountAgendaView`) | same, at `ProjectSyncStatusView` |
| "server" / "account service" (8.8) | "In your account", "Not saved in your account", "Your account did not accept this change." | "…in your account…", "Your account refused “X”." — same register |
| Now/Next badge (1.6 / 5.7) | removed from `MeetingHeroCard` | removed from `MeetingStateRow` |

They also shortened `TranscriptShareActions`' repeated help text (8.7) and swapped the agenda
empty-state `sparkles` for `calendar` (1.9); neither touches my files.

Renaming "Reveal recording folder" to "Show recording folder" makes one **doc comment** stale:
`Tests/HallETests/RecordingLibraryTests.swift:266` says "detail view offers *Reveal recording
folder*". It is a comment, not an assertion, so nothing fails; update the word when convenient.
`grep -rn "Reveal recording folder" Sources` confirms that button had no other call site, so the
rename does not split one label across two screens.

### Dead code left in place on purpose

`MetricPill` (`Sources/HallE/Workspace/HalleUI.swift:55-66`) now has **zero call sites** — its only
four uses were the project dashboard pills I deleted. I left the type alone rather than delete it:
`HalleUI.swift` is the shared styling file, another macOS cleaner is working concurrently, and an
unused `struct` produces no warning. Remove it once the macOS cleanup branches are merged and
nothing has picked it up.

`HalleCard` still has two call sites (`ProjectIntelligenceViews.swift:32`, `AgendaView.swift:142`),
so it stays. I did **not** remove its `.stroke(.separator.opacity(0.55))` (audit 1.7): the audit
files that under "Grafito conflicts", it renders in `Agenda/`, which is not my scope, and I cannot
see the result.

### Not mine, still open

`WorkspaceRootView` project rows still use icon+number for meetings and sources (audit 5.16 wants
"3 meetings · 2 sources"). Doing that well needs a plural helper; there is none in `Support/`.
Suggested for the integrator: add one, then convert these and the `MetricPill`-style counts.

---

## For the owner to veto: facts deleted outright, not shortened

Three statements were removed rather than trimmed, because the same fact is stated elsewhere on
the same flow or the element was a perpetual-state badge. If the owner would rather keep any of
them, these are the ones to look at first:

- "Saved on this Mac" / "Se guarda en este Mac" (6.3), the New-recording footer. Removed: the
  window only opens when signed in, and the recording's own view states where the files are.
- "All changes saved on this Mac" / "Todos los cambios guardados en este Mac" and "Private notes ·
  no account needed" / "Notas privadas · sin cuenta" (7.2), the meeting-notes footer. Removed as a
  perpetual state; the "Show notes folder" button beside it still shows where the notes live, and
  the error branch still appears when a save fails.
- "Transcribed with X · speaker labels are anonymous" / "Transcrita con X · las etiquetas de
  hablante son anónimas" (8.3). Removed: the provider is named in Settings → Transcription, where
  it is chosen. **The anonymity half is the one worth a second look** — nothing else in the
  recording view says speaker labels carry no names.

## Checks run

- Working tree: branch `design/grafito`, HEAD `c2b262a`. Only `Sources/HallE/{Recording,Workspace,
  Onboarding}` were edited by me; `Briefing/` untouched. `android/`, `windows/` and the other
  macOS areas (`Agenda/`, `Settings/`, `MenuBar/`, `Shared/`, `Transcription/`, `Notifications/`,
  `AI/`) are other agents' concurrent work and I did not touch them.
- `xcrun swiftc -frontend -parse <file>` passes on every file I edited:
  `NewRecordingWindowController.swift`, `MeetingNotesView.swift`, `RecordingArtifactViews.swift`,
  `AudioImportCenter.swift`, `Screen/ScreenRecordingViews.swift`, `OnboardingView.swift`,
  `WorkspaceRootView.swift`, `WorkspaceDetailViews.swift`, `ProjectIntelligenceViews.swift`,
  `ContextReviewSheet.swift`, `ProjectDetailView.swift`, `ProjectDetailTabs.swift`,
  `DirectoryEditors.swift`, `ProjectSyncStatusView.swift`, `MeetingProjectChooser.swift`.
- `git diff` re-read for every file after editing.
- **Accessibility is intact.** `git diff -U0 … | grep -E '^[-+].*accessibility(Identifier|Label|
  Value|Hint)'` over my three edited directories returns exactly one pair — the people-list hint,
  with its `+` twin. No `accessibilityIdentifier` and no `accessibilityLabel` line was removed, so
  nothing went out with a deleted element.
- Dangling references checked by grep after each deletion: `discoveredTools` (both files),
  `openActions`, `notes`, `providerMetadata`, `finalizedBadge`, `stateLabel`, `stateTone`,
  `chatgpt.rawOff`, `symbol:` call sites for `header`, `inspectorSection` and `dashboardSection`.
- Enums compared with `!=` are plain `String`-backed enums with no associated values, so the
  synthesized `Equatable` applies: `TranscriptStatus`, `RecordingStopReason`, `AliasStrength`.

## Unverified

- **No type-check and no build.** Two other cleaners share `.build/`, so `swift build` /
  `swift test` were not run. `-frontend -parse` is syntax only: it cannot catch a type error, a
  wrong argument label at a call site I missed, or a `ViewBuilder` arity problem.
  In particular, verify: the `Group { … }.font(.caption)` wrapper in `OnboardingView`, the
  `if session.transcriptStatus != .completed` branches inside `HStack`s, and the collapsed
  `case .reviewed, .indexed, .captured, .transcribed, .synthesizing: EmptyView()` switch.
- **No visual check.** Nothing was launched or screenshotted, so spacing after the deletions
  (e.g. the now-empty leading `Spacer()` rows in `MeetingNotesView`, `NewRecordingWindowController`
  and `ProjectSourcesView`, and the `Group` that can render nothing in `OnboardingView`) has not
  been seen on screen.
- The two failing tests above are my reading of the assertions, not an observed failure.
- Whether the Codex / App Store branches are reachable in shipping builds was not determined; I
  only shortened their copy.
- **Files in my four directories that hold user-facing copy and that I did not read in full.**
  From `grep -rlE 'PublicUICopy\.text\(|L10n\.text\(|copy\("' Sources/HallE/{Recording,Workspace,
  Onboarding,Briefing}` (42 files) minus the 15 I edited, these 27 carry copy I did not audit
  line by line:
  `Onboarding/{OnboardingWindowController,SetupAudioCheck}.swift`;
  `Recording/{AdHocMeetingRenameService,AdHocNamePanelController,AudioImport,
  CallDetectionCoordinator,LegacyLibraryAdoption,MacOutputCheck,MeetingAudioPresentation,
  MeetingNotesStore,RecordingDeletionService,RecordingNoticeCopy,RecordingService,
  RecordingStore}.swift`;
  `Recording/Screen/{ScreenCaptureBackendLive,ScreenClip,ScreenClipStore,ScreenRecorderDisk,
  ScreenRecorderPresets,ScreenRecorderSession,ScreenRecorderWriter,ScreenRecordingConsent,
  ScreenRecordingController}.swift`;
  `Workspace/{AccountTranscriptsView,ProjectAssignmentStore,ProjectContextEngineClient,
  WorkspaceModels}.swift`.
  Most are services and stores whose strings are error text. `Briefing/` has no file matching that
  grep at all, which is consistent with leaving it untouched.
  I did then print every copy call of the eight that are user-facing — `AccountTranscriptsView`,
  `AdHocNamePanelController`, `RecordingNoticeCopy`, `MeetingAudioPresentation`, `MacOutputCheck`,
  `SetupAudioCheck`, `CallDetectionCoordinator`, `LegacyLibraryAdoption` — with trailing context
  and no truncation, so the multi-line alert bodies and both language halves were visible, and
  read all of them. They are alerts, consent prompts and errors that each name a state and the
  next step ("Imba-Context could not verify the tone. Check the selected output and Mac audio recording
  permission, then try again."), with no eyebrow, badge, ornament or performative line among them,
  so I changed nothing. Two I specifically checked and kept: `RecordingNoticeCopy`'s "System audio
  requires macOS 14.2 or later" (a real OS requirement, not architecture talk) and
  `CallDetectionCoordinator`'s "Your Google Calendar stays unchanged." (a disclosure about what
  Imba-Context does *not* modify). One borderline case I left alone and
  report instead: `LegacyLibraryAdoption.swift:124` says "Imba-Context could not save account access on this Mac. Reopen
  the app when its database is available." / "Imba-Context no pudo guardar el acceso en este Mac. Vuelve
  a abrir la aplicación cuando su base de datos esté disponible." — "database" is
  implementation vocabulary, but it is also the condition the user is waiting on, and it is a rare
  error branch in a store I have not read in full, so an owner should decide rather than me.
- **Pulsing ornaments, gradients and glows: swept, none found.**
  `grep -rnE 'symbolEffect|repeatForever|Gradient|\.shadow\(|textCase|\.tracking\(|\.kerning\(|
  \.uppercased\(\)'` over my four directories returns **no** animation, gradient, shadow or
  letter-spacing hit at all, and only three `.uppercased()`, all data formatting rather than
  uppercase eyebrows, all left alone:
  `RecordingFolderName.swift:98` (capitalizing a folder name),
  `RecordingArtifactViews.swift:427` (a provider region code, "us" → "US"),
  `ScreenRecordingViews.swift:74` (sentence-casing a preset name, with a comment explaining why it
  is not `localizedCapitalized`).
