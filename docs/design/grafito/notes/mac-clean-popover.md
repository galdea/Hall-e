# mac-clean-popover — smell cleanup in `Sources/HallE/MenuBar/**` and `Sources/HallE/Agenda/**`

Scope: the macOS app keeps its native look. No colours, fonts, radii, button styles, appearance,
wordmark or layout were introduced. Every change below is a deletion or a copy rewrite.
Branch `design/grafito`, worktree `.claude/worktrees/design-grafito`.
Nothing was committed, staged or built; git state untouched.

Worklist: the macOS sections of `docs/design/grafito/audit/desktop-smells.md` that fall in my paths
(1.1, 1.2, 1.3, 1.6, 1.8, 1.9, 4.1, 4.2, the Agenda parts of 5.10, 5.11, 8.8, 8.9), verified against
the current code, plus four smells the audit missed.

---

## 1. `Sources/HallE/MenuBar/PopoverRootView.swift`

| Audit | What | Old | New |
|---|---|---|---|
| 1.1 | Perpetual "synced HH:mm" line under the clock (`PopoverClockLabel`) | `else if let lastSyncAt { Text("· " + L10n.format("popover.synced", …)) }` | branch deleted; only `if isSyncing { ProgressView() }` remains |
| 1.1 | `PopoverClockLabel.lastSyncAt` property and its argument at the header call site | `PopoverClockLabel(isSyncing:lastSyncAt:)` | `PopoverClockLabel(isSyncing:)` |
| 1.2 | Footer app name | `Text(L10n.text("app.name")).font(.caption2).foregroundStyle(.tertiary)` | deleted (the `Spacer()` keeps the buttons right-aligned) |
| 1.3 | Signed-out stub heading above the button | EN `Sign in to Imba-Context` / ES `Iniciar sesión en Imba-Context` headline | deleted; the `Sign in` / `Iniciar sesión` button stays |

Kept: the syncing spinner, the orange `syncError` banner (`:396`), `SyncHealthButton`, the red
recording row, `ScreenRecordingControl`, the Day/Week/Month picker, every action and identifier.

`AppState.lastSyncAt` itself is still read by `Sync/RefreshScheduler.swift:80`, so it stays.

## 2. `Sources/HallE/MenuBar/StatusItemController.swift`, `MenuBar/MenuCopy.swift`

Reviewed in full, **unchanged**. No smell in the copy, and `Tests/HallETests/SpanishParityTests.swift`
pins `StatusItemController.makeMenu` item-for-item in both languages plus every
`PopoverQuickActionCopy` value.

## 3. `Sources/HallE/Agenda/AgendaView.swift`

| Audit | What | Old | New |
|---|---|---|---|
| 1.9 | Decorative empty-state glyph | `HalleEmptyState(symbol: "sparkles", …)` | `symbol: "calendar"` |
| 1.9 | Filler detail line on today | `detail: isToday ? L10n.text("agenda.empty.today") : L10n.text("agenda.empty.day")` | `detail: isToday ? "" : L10n.text("agenda.empty.day")` — today shows the title only |
| 1.8 | Uppercase micro-headers ("UPCOMING", "EARLIER TODAY", "ALL-DAY", "SCHEDULE") | `Text(text.uppercased())` | `Text(text)` — renders "Upcoming" / "Próximas", "Earlier today" / "Más temprano", "All-day" / "Todo el día", "Schedule" / "Agenda". Font and colour untouched |
| 1.6 | Perpetual Now/Next pill in `MeetingHeroCard` | `HalleStatusBadge(text: active ? L10n.text("agenda.now") : L10n.text("agenda.next"), tone: …)` | deleted; the relative line ("Ends …" / "Starts …", "Termina …" / "Comienza …") already says which it is |

Kept: the `bell.badge` reminder line (a real pending reminder, and it disappears once fired), the
project name line, `MeetingActionButtons`, `HalleCard` (see hand-off), the `calendar.badge.plus`
icon on the "New Google event" row (it is the action's icon, and
`accessibilityIdentifier("dayAgenda.newGoogleEvent")` is untouched).

`L10n.text("agenda.empty.day")` is still used for non-today days, so the string stays.

## 4. `Sources/HallE/Agenda/EventRowView.swift` (audit 5.10)

| Old EN / ES | New EN / ES | Where |
|---|---|---|
| `Open .md` / `Abrir .md` | `Open transcript file` / `Abrir el archivo de la transcripción` | icon button `.help` + `.accessibilityLabel` (`:157-158`), and the same item in the `…` menu (`:177`) |
| `Reveal .md` / `Mostrar .md` | `Show transcript in Finder` / `Mostrar la transcripción en Finder` | `…` menu (`:184`) |

Wording was checked against the other mac cleaners' live diff, which had landed by then:
`Workspace/WorkspaceDetailViews.swift:316` and `Recording/RecordingArtifactViews.swift:118` chose
`Open transcript` / `Abrir la transcripción`, and `WorkspaceDetailViews.swift:319` chose
`Show transcript in Finder` / `Mostrar la transcripción en Finder`. The Finder label here is now
**identical** to theirs. The open label deliberately differs by one word: this `…` menu already has a
`Transcript` / `Transcripción` item two rows above that opens the in-app panel, so a bare
"Open transcript" beside it would read as the same command. Integrator: either accept the one-word
difference or rename the in-app item.

Kept: `Tentative` / `Declined` badges (exceptional responses), the project badge, the active-meeting
accent bar and tint, the `mappin.and.ellipse` location label (the icon is what marks it as a place),
the re-transcription confirmation copy (consequential), every `accessibilityLabel` and action.

## 5. `Sources/HallE/Agenda/AccountEntryView.swift` (audit 4.1, 4.2)

- 4.2 — `Label("Sign in to Imba-Context", systemImage: "person.crop.circle").font(.title.bold())`
  → `Text(…)` with the same font. Copy unchanged in both languages; only the decorative glyph went.
- 4.1 — shortened, **substance kept** (it is a privacy-relevant disclosure shown before sign-in):
  - EN old: *"When signed in, finished recordings automatically upload to your Imba-Context account for cloud transcription and cross-device sync. You can switch to on-device Apple Speech or your own API keys anytime in Settings → Transcription."*
  - EN new: *"Signed in, finished recordings upload automatically to your Imba-Context account to be transcribed. You can keep transcription on this Mac in Settings → Transcription."*
  - ES old: *"Al iniciar sesión, las grabaciones terminadas se suben automáticamente a tu cuenta de Imba-Context para transcribirse en la nube y sincronizarse entre tus dispositivos. Puedes cambiar a Apple Speech en este Mac o a tus propias claves API cuando quieras en Ajustes → Transcripción."*
  - ES new: *"Con la sesión iniciada, las grabaciones terminadas se suben automáticamente a tu cuenta de Imba-Context para transcribirse. Puedes mantener la transcripción en este Mac en Ajustes → Transcripción."*
  - Dropped only the provider talk ("Apple Speech", "your own API keys"). What leaves the Mac, that
    it happens **automatically** with no per-recording prompt, and where to turn it off all remain.

Kept untouched: the `accountQA.banner` debug banner (`:22`, behind `DebugFixtures.accountFlow`), the
staging-mailbox line (`:160`), the spam-folder sentence, the App Store update branch, and every
`accessibilityIdentifier`/`accessibilityLabel` on the sign-in controls.

## 6. `Sources/HallE/Agenda/AccountAgendaView.swift` (audit 5.11, 8.8, plus two found here)

| Line | Old EN / ES | New EN / ES |
|---|---|---|
| `:30` (found) | `Label("Private account calendar", systemImage: "calendar.badge.person.crop")` | `Text("Private account calendar")` — decorative glyph on a window title |
| `:124` (5.11) | ` This Mac has no confirmed delivery of the transcript.` / ` No hay entrega confirmada de la transcripción en el Mac.` | ` This transcript may not be saved on this Mac yet.` / ` Puede que esta transcripción todavía no esté guardada en este Mac.` |
| `:194` (8.8) | `The account service did not accept this change.` / `El servicio de cuentas no aceptó este cambio.` | `Your account did not accept this change.` / `Tu cuenta no aceptó este cambio.` |
| `:199` (8.8) | `On the server` / `En el servidor` | `In your account` / `En tu cuenta` |
| `:203` (8.8) | `Not saved on the server` / `No está guardada en el servidor` | `Not saved in your account` / `No está guardada en tu cuenta` |
| `:228` (8.8) | `Keep the server version` / `Conservar la versión del servidor` | `Keep the version in my account` / `Conservar la versión de mi cuenta` |
| `:314` (found) | `The service marked this transcript for review.` / `El servicio marcó esta transcripción para revisión.` | `This transcript is marked for review.` / `Esta transcripción está marcada para revisión.` |
| `:535` (found, same family as 8.8) | `… from the account service …` / `… del servicio de cuentas …` | `… in your Imba-Context account …` / `… de tu cuenta de Imba-Context …` |

`:124` guards `recording.hasTranscript && recording.deliveredAt == nil`, which covers **two**
sub-states (read in `Agenda/AccountTranscriptLibrary.swift:243-390`): the transcript was never
materialized on this Mac, **and** it was materialized but the `POST …/delivered` receipt has not come
back (the key is still in `cache.pendingDeliveries`). A flat "isn’t saved on this Mac" would be false
in the second sub-state, so the sentence says **may not be**, which holds in both. `:535` keeps every fact of the deletion
warning (permanent, all devices signed out, cannot be undone) and the retention paragraph after it.

Kept: the conflict banner's orange tint and all three resolution buttons, the delete dialogs, the
`folder` and `waveform` row icons (they distinguish projects from recordings), "You can undo for
10 seconds.", the typed-DELETE confirmation.

## 7. `Sources/HallE/Agenda/AccountAgendaModel.swift` (audit 8.9)

| Line | Old EN / ES | New EN / ES |
|---|---|---|
| `:527` | `Signed out locally. Server revocation is queued.` / `Sesión cerrada en el Mac. Queda pendiente la revocación en el servidor.` | `Signed out on this Mac. The session in your account is not closed yet; Imba-Context will retry.` / `Sesión cerrada en este Mac. La sesión en tu cuenta aún no se cierra; Imba-Context lo volverá a intentar.` |
| `:897` | `Transcript saved on this Mac. Delivery confirmation is queued.` / `Transcripción guardada en este Mac. Su confirmación de entrega está pendiente.` | `Transcript saved on this Mac.` / `Transcripción guardada en este Mac.` |
| `:925` | `Recording queued for cloud transcription.` / `Grabación puesta en cola para transcripción en la nube.` | `Transcribing this recording in the cloud…` / `Transcribiendo esta grabación en la nube…` |
| `:1085` | `Meetings synced. Some transcripts are waiting for local storage or delivery confirmation.` / `Reuniones sincronizadas. Hay transcripciones pendientes de guardarse en el Mac o confirmar su entrega.` | `Meetings synced. Imba-Context hasn’t finished with some transcripts yet and will retry.` / `Reuniones sincronizadas. Imba-Context aún no termina con algunas transcripciones y lo volverá a intentar.` |

`:527` is **not** collapsed to "Signed out.", against the audit's suggestion: it only fires when
`vault.revocations` is non-empty, i.e. the sign-out could not revoke the token. The retry is
`retryRevocations()`, called from exactly two places (`:526` in `signOut`, `:1004` at the top of
`synchronize`), so it happens on a later sync, **not** on a network-reachability event — the copy
therefore says "will retry" and promises no timing.

`:1085` fires when `receiveAccountTranscripts` returns `complete == false`, which, like `:124`, covers
both "not written to the Mac" and "written but the delivery receipt failed". The new sentence is
true of both and keeps the retry fact. `:925` keeps the fact that the audio goes to the cloud; only
"queued" went. `:897` was checked: that branch means the key **is** in `pendingDeliveries`, i.e. the
transcript really is on disk, so "Transcript saved on this Mac." is accurate.

## 8. `Sources/HallE/Agenda/AccountTranscriptRemoval.swift` (audit 8.9)

`:159` `Deletion queued` / `Eliminación pendiente` → `Deleting…` / `Eliminando…`. The undo button
before `request.notBefore` is untouched.

## 9. `Sources/HallE/Agenda/AccountMeetingPhotoStrip.swift` (found, not in the audit)

`:64` `Drag photos here, or use Add photos.` / `Arrastra fotos aquí o usa Agregar fotos.`
→ `Drag photos here.` / `Arrastra fotos aquí.` The second half repeated the "Add photos" button
sitting two lines above it; the drop target is the half nothing else announces. The
"A meeting holds up to N photos." cap line is kept — it only shows when the meeting is full.

---

## The integrator must do this (files I may not touch)

### `Sources/HallE/Resources/en.lproj/Localizable.strings` + `es.lproj/Localizable.strings`

| Key | Action | EN | ES |
|---|---|---|---|
| `popover.synced` | **delete from both files** | `synced %@` | `sincronizado %@` |
| `agenda.empty.today` | **delete from both files** | `Enjoy the open time.` | `Disfruta el tiempo libre.` |

Both keys have no remaining reader in `Sources/` (checked with
`grep -rn 'L10n.*"<key>"' Sources/`). No test references either key; no script or test asserts the
set of keys in `Localizable.strings` (`scripts/build.sh:108` only checks the two files exist, which
they still do).

Keep, still in use elsewhere and therefore **not** to be deleted:
- `app.name` — `Workspace/WorkspaceRootView.swift:148`
- `agenda.now`, `agenda.next` — `Workspace/WorkspaceDetailViews.swift:37` (that badge is audit 5.7,
  another cleaner's call)
- `agenda.empty`, `agenda.empty.day`, `agenda.schedule`, `agenda.allDay`, `agenda.noAccounts*`

### `Sources/HallE/Support/Localization.swift`

`L10n.format(_:_:)` (`:64`) has **no caller left in `Sources/`** after the `popover.synced` removal.
Optional dead-code deletion; harmless to keep, and it is the integrator's file either way.

### `Tests/**`

No test needed changing. Greps run: `popover.synced`, `agenda.empty*`, `agenda.now`, `agenda.next`,
`app.name`, `Sign in to Imba-Context`, `Open .md`, `Reveal .md`, `sparkles`, `Nothing scheduled`,
`revocation`, `Delivery confirmation`, `queued for cloud`, `waiting for local storage`,
`Deletion queued`, `account service`, `On the server`, `Keep the server version`,
`no confirmed delivery`, `Private account calendar`, `.message ==`, `.message.contains`.
`MeetingHeroCardRefreshTests.swift` only exercises `MeetingHeroCard.applyRefreshedReminder`, which is
untouched. `SpanishParityTests.swift` only pins `StatusMenuCopy` / `PopoverQuickActionCopy`, both
unchanged. `WorkspaceUXTests.swift:57-59` pins `workspace.today`, untouched.

---

## Hand-offs to other cleaners / out of my paths

- **1.4, 1.5** — `Recording/Screen/ScreenRecordingViews.swift:554-555` (`.purple` on the recording
  label) and `:48` ("Saved next to the meeting's audio. Never uploaded."). The popover renders
  `ScreenRecordingControl`, so both show inside my surface, but the file is not mine.
- **1.7** — `Workspace/HalleUI.swift:41`: `HalleCard`'s fill **plus** stroke. `MeetingHeroCard` is one
  of its four call sites. Dropping the stroke is a shared-file change and also a styling decision, so
  I left it; flag it to whoever owns `HalleUI.swift`.
- **5.10 remaining file** — `Transcription/TranscriptShareActions.swift:211`, `:214`, `:222-223`,
  `:228-229` still say `Open .md` / `Abrir .md`, `Open Markdown file`, `Reveal .md in Finder`,
  `Download as Markdown` / `Download as a .md file`, and the help text there still restates each
  label (audit 8.7). That file is outside my paths and was unmodified when I finished; it should pick
  up `Open transcript` + `Show transcript in Finder` and drop the duplicated help.

## Found but deliberately left alone (in my paths)

- `EventRowView.swift:111` — `HalleStatusBadge(text: project, tone: .info)` shows the raw
  `event.projectId`, while `MeetingHeroCard` resolves the same value through
  `AliasStore.shared.projectName(for:)`. Showing a slug is leakage, but fixing it changes displayed
  data rather than copy, so it is a behaviour change outside this pass.
- `AccountAgendaView.swift:280` — `Label("Recording" + " · " + recording.status, …)` prints the raw
  account status string (`review`, `failed`, …), untranslated. Same family as audit 5.29. Mapping it
  needs the full value set from the account service, which I could not confirm.
- `MonthGridView.swift:90` — `.help(n > 0 ? "\(n) meeting\(n == 1 ? "" : "s")" : "")` is
  English-only; a pre-existing EN/ES parity gap, not a smell.
- `MacTranscriptArchive.swift:249` — *"Your account service hasn’t enabled transcript sync yet. Your
  Mac will check again when you sync."* ("account service"), and `:315` — *"The upload changed while
  it was in progress. Imba-Context will check the saved parts and resume automatically."* (resumable-upload
  internals). Both are failure-path text the audit did not list; same family as 8.8/8.9 and worth a
  later pass.
- `Agenda/AccountAgenda.swift:436-534` — error strings that still say "the account service" and
  `returned HTTP \(status) (\(code))`. Leakage, but they are diagnostics on failure paths the audit
  did not list; rewriting them risks losing the diagnostic, so they want their own decision.

## Kept because motivated (not smells)

Syncing spinner, sync-error banner, recording red, Tentative/Declined badges, the pending-reminder
line, the active-meeting accent bar, `MonthGridView`'s today stroke and selected-day fill, the photo
cap and upload-failure lines, every consent/deletion/retention disclosure, the `accountQA.banner`
debug banner, and all accessibility labels, identifiers, hints and keyboard shortcuts.

## Coverage ledger (my two directories)

- **Read in full:** `MenuBar/PopoverRootView.swift`, `MenuBar/MenuCopy.swift`,
  `Agenda/AgendaView.swift`, `Agenda/EventRowView.swift`, `Agenda/AccountEntryView.swift`,
  `Agenda/AccountAgendaView.swift`, `Agenda/MonthGridView.swift`; plus `Workspace/HalleUI.swift` and
  `Agenda/AccountTranscriptLibrary.swift:243-390` read-only for semantics.
- **Read in part:** `MenuBar/StatusItemController.swift` (`:100-200`, the menu builder),
  `Agenda/AccountAgendaModel.swift` (the four message sites and `retryRevocations`),
  `Agenda/AccountTranscriptRemoval.swift:145-170`, `Agenda/AccountMeetingPhotoStrip.swift:30-80`.
- **Grep only:** the remaining `Agenda/` files — `AccountAgenda.swift`, `AccountAgentTokens.swift`,
  `AccountBrowserSignIn.swift`, `AccountCloudTranscription.swift`, `AccountProjectSync.swift`,
  `AccountProjectSyncModel.swift`, `AccountRecordingAudio.swift`, `AccountShareLinks.swift`,
  `AccountTranscriptCache.swift`, `AccountTranscriptImport.swift`, `MacArchiveTransfer.swift`,
  `MacTranscriptArchive.swift`, `MeetingPhotoEncoder.swift`, `TimelineBuilder.swift`. Greps used:
  `systemImage:`, `HalleStatusBadge|HalleCard|MetricPill|HalleEmptyState`, `.uppercased()`,
  `.monospaced()`, the copy constructors, and a leak-word filter
  (`server|service|queue|pipeline|index|provider|metadata|endpoint|partition|cache|upload`).
  **These greps are line-based**, so a literal that begins on a continuation line can have been
  missed; a second pass over those files is the obvious place for a missed smell.
- **Not opened:** nothing in my two directories, but no file outside them was reviewed.
- Every line number quoted above is **pre-edit** (the tree as I found it, `design/grafito`).

## Checks run

- `xcrun swiftc -frontend -parse <file>` — **OK** on all eight touched files:
  `MenuBar/PopoverRootView.swift`, `Agenda/AgendaView.swift`, `Agenda/EventRowView.swift`,
  `Agenda/AccountEntryView.swift`, `Agenda/AccountAgendaView.swift`,
  `Agenda/AccountAgendaModel.swift`, `Agenda/AccountTranscriptRemoval.swift`,
  `Agenda/AccountMeetingPhotoStrip.swift`.
- Signature change hand-checked: `PopoverClockLabel` has exactly one call site
  (`PopoverRootView.swift:201`), updated. `HalleEmptyState`'s signature was **not** changed, only the
  arguments at `AgendaView.swift:29-33`; its other 10 call sites are untouched.
- `git -C … diff -- Sources/HallE/MenuBar Sources/HallE/Agenda` re-read in full after the edits.
- Dead-key / dead-symbol greps over `Sources/` and `Tests/` as listed above.

## Unverified

- **No build and no run.** Two other cleaners share `.build/`, so `swift build` / `swift test` /
  `make app` were not attempted. `-frontend -parse` is syntax only: type-checking, and therefore the
  `HalleEmptyState(detail: "")` call and the two edited `HStack`s, are unverified by a compiler.
- **Not seen on screen.** The empty description that `HalleEmptyState(detail: "")` passes to
  `ContentUnavailableView` renders as an empty `Text`; I expect no visible gap, but that was not
  confirmed in the running app. Worth one look at the popover's Day tab on a free day
  (`HALLE_DEBUG_FIXTURES=1 HALLE_DEBUG_SHOW_POPOVER=1`, debug build) before merge.
- Layout after the two deletions inside `HStack`s (popover footer, hero card) was reasoned about,
  not observed: both now lead with `Spacer()`, which keeps the remaining content where it was.
