# mac-clean-integrate — integration of the three macOS smell cleanups

Worktree `.claude/worktrees/design-grafito`, branch `design/grafito`.
Nothing was committed, staged, stashed or pushed; no CI dispatched; `android/` and `windows/`
untouched.

**No Grafito design system was applied to macOS.** My own edits are: five dead `.strings` keys
deleted in both languages, three dead symbols removed, one empty-state render guard, two copy
rewrites (one EN+ES, one ES-only), one **colour reverted** that a cleaner had changed, and three
test files updated. No colour, font, radius, button style, appearance, wordmark or layout was
introduced. The styling scan over the whole branch diff is in §6.

Scope I took: the work the three cleaners handed to the integrator — `Resources/{en,es}.lproj/
Localizable.strings`, `Support/**`, dead symbols their deletions orphaned, the `Tests/**` updates
— plus a smell pass over `Support/**` and `AppDelegate.swift`, plus one EN/ES wording divergence
between two cleaners.

---

## 1. `Localizable.strings` — five keys deleted from **both** files

Each was verified to have zero readers in `Sources/` and `Tests/` in the current tree.

| Key | EN (deleted) | ES (deleted) | Orphaned by |
|---|---|---|---|
| `popover.synced` | `synced %@` | `sincronizado %@` | popover: the perpetual "synced HH:mm" line in `PopoverRootView` |
| `agenda.empty.today` | `Enjoy the open time.` | `Disfruta el tiempo libre.` | popover: the filler detail on an empty Today in `AgendaView` |
| `agenda.now` | `Now` | `Ahora` | popover (`MeetingHeroCard`) **and** record-workspace (`MeetingStateRow`) both dropped their badge |
| `agenda.next` | `Next` | `Siguiente` | same two badges |
| `chatgpt.rawOff` | `Raw transcripts are excluded` | `Las transcripciones completas están excluidas` | record-workspace: the unconditional green lock line in the privacy preview (it was also *false* when the toggle was on) |

Both files are now 41 lines; **key sets are identical**, verified by diffing the two key lists.

### Keys that look dead but were **kept**

`popover.day`, `popover.week`, `popover.month` have no literal reader, but
`MenuBar/PopoverRootView.swift:6` builds them: `L10n.text("popover.\(rawValue)")`. That is the
**only** interpolated key in the app (`grep -rn 'L10n\.text("[^"]*\\('` returns one line), so a
literal grep over the rest is sound.

### Pre-existing dead keys — reported, **not** deleted

Nine keys already had zero readers at `HEAD`, i.e. before this cleanup. Removing them is not part
of a smell pass, so they stay and are listed for the owner:
`settings.calendars`, `settings.notifications`, `sidebar.focus`, `sidebar.organize`,
`workspace.inbox`, `workspace.meetings`, `workspace.people`, `workspace.projects`,
`workspace.search`.
Checked with `git grep -cF '"<key>"' HEAD -- Sources Tests` → 0 for each.

## 2. Dead code the cleanup orphaned

| Symbol | File | Why it went |
|---|---|---|
| `L10n.format(_:_:)` | `Support/Localization.swift:64-68` | its only caller was the `popover.synced` line |
| `DiscoveredSourceState.uiLabel` | `Discovery/LocalSourceDiscovery.swift:15-22` | settings removed the Settings call site, onboarding removed the other; it was also English-only, with no Spanish twin, and its doc comment leaked "Imba-Context spec" |
| `MetricPill` | `Workspace/HalleUI.swift:55-66` | its only four call sites were the project-dashboard pills record-workspace deleted |

Each re-grepped over `Sources` and `Tests` immediately before deletion: one hit, the definition.

**`HalleCard`'s fill and stroke were left alone** (audit 1.7). Three cleaners flagged it and all
three declined it: it is a styling decision, which the owner excluded. Two call sites remain
(`ProjectIntelligenceViews.swift`, `AgendaView.swift`).

## 3. `HalleEmptyState` with an empty detail

`AgendaView` now passes `detail: ""` on an empty Today. `ContentUnavailableView`'s description
closure is a `ViewBuilder`, so the empty string is now simply not rendered instead of producing a
blank `Text("")` line:

- old: `} description: { Text(detail) }`
- new: `} description: { if !detail.isEmpty { Text(detail) } }`

No colour, font, radius or frame changed; `.frame(maxWidth: .infinity, maxHeight: .infinity)` is
the modifier that was already there. The other ten `HalleEmptyState` call sites all pass a
non-empty detail and render exactly as before.

## 4. `Support/**` — smell pass (my own, not handed to me)

**Read in full:** `Localization.swift`, `CommunityLinks.swift` (which also holds `PublicUICopy`),
`DistributionCapabilities.swift`, `SystemSettingsOpener.swift`.
**Read in part:** `KeychainStore.swift:35-60` — the `KeychainError: LocalizedError` block, the
file's only user-facing copy; the remaining ~380 lines are the Keychain backend and its test seam.
**Grepped only** (for `PublicUICopy.text(`, `L10n.text(`, `copy(`, `messageText`, `informativeText`
and bare capitalised literals of 15+ characters): `AppState.swift`, `AppPaths.swift`,
`DebugFixtures.swift`, `DebugAccountService.swift`, `HalleDate.swift`, `SharedClock.swift`,
`LaunchAtLogin.swift`, `Log.swift`, `PrivateHTTP.swift` — no user-facing copy in any of them; the
hits are env-var names, directory names and the `DebugFixtures` sample data.
`Support/` turns out to hold almost no user-facing copy: one string.

**One rewrite** — `DistributionCapabilities.sharedMeetingsUnavailableExplanation`, shown at
`Shared/SharedMeetingsView.swift:20`:

| | Old | New |
|---|---|---|
| EN | Device pairing and shared meetings are turned off in this staging build because they use the production pairing service. | Device pairing and shared meetings are turned off in this staging build. |
| ES | La vinculación de dispositivos y las reuniones compartidas están desactivadas en esta versión de staging porque usan el servicio de vinculación de producción. | La vinculación de dispositivos y las reuniones compartidas están desactivadas en esta versión de staging. |

Only the backend reason went; the fact and the condition stay. `StagingIsolationTests.swift:43`
asserts `!…isEmpty` only, so it still passes.

**Kept, deliberately:** `KeychainStore.KeychainError.errorDescription` — `"Keychain error: <system
message>"` and `"The saved Keychain item is not valid UTF-8."`. "Keychain" is a user-facing macOS
noun the app already uses in Settings, and both are rare corrupt-state diagnostics on a failure
path; rewriting them would cost the diagnostic without removing any ornament. They are, however,
English-only (same family as the parity gaps settings reported in its §4).

`AppDelegate.swift` was swept too: its only copy is `MainMenuCopy`, which `SpanishParityTests`
pins item for item. Unchanged.

### `Sources/HallE/Resources/` — the whole directory, not just the two `.lproj`

`ls -R` gives four things: `en.lproj/`, `es.lproj/`, `GentleRing.wav`, and
`CallCaptureExtension/` (`manifest.json`, `options.html`, `options.js`, `service-worker.js`,
`README.md`) — the Chrome extension, which the audit listed as never opened. **Scanned, unchanged.**
Its one user-facing page (`options.html`) is plain and functional: a title, a privacy sentence
naming exactly what is sent ("URL, title, tab ID, and time … never uploads browsing data or
audio"), a hostname field and an "Approve domain" button. No eyebrow, badge, ornament, emoji or
marketing line. `options.js`'s three status strings are literal. **It is English-only** — it is a
Chrome extension page outside the Mac app's bilingual surface, which is a pre-existing gap, not
something this pass widened.

### Which cleaner owned each `*Copy.swift`

| File | Cleaner | Outcome |
|---|---|---|
| `MenuBar/MenuCopy.swift` | popover | unchanged (pinned by `SpanishParityTests`) |
| `Recording/RecordingNoticeCopy.swift` | record-workspace | unchanged (read in full; plain) |
| `Notifications/NotificationCopy.swift` | settings | 5 `Diagnostic` members rewritten; the 4 pinned ones untouched |
| `Settings/TranscriptionSettingsCopy`, `RecordingSettingsCopy` (in their views) | settings | unchanged (pinned by `TranscriptionRecordingCopyTests`) |
| `Shared/SharedMeetingsCopy` | settings | unchanged (pinned by `SharedMeetingsCopyTests`) |
| `Settings/BrowserCallsCopy` | settings | `extensionConnected` reworded, "Connected"/"Conectado" prefix kept |
| `AI/AISettingsCopy`, `Settings/NotificationsSettingsCopy` | settings | unchanged (pinned by `NotificationsCallsAICopyTests`) |
| `Workspace/ProjectDetailCopy` (in `ProjectDetailTabs.swift`) | record-workspace | gained `needsAttention(_:)`; `health(_:)` untouched |
| `MainMenuCopy` (in `AppDelegate.swift`) | **integrator (me)** | unchanged |
| `Recording/Screen/ScreenRecordingCopy` | record-workspace | `neverUploaded` shortened |

## 5. EN/ES convergence between cleaners

Two cleaners landed the **same English** with **different Spanish** for the Finder action. Made
identical, matching "Abrir transcripción" (no article):

| File | Old ES | New ES |
|---|---|---|
| `Agenda/EventRowView.swift:184` | `Mostrar la transcripción en Finder` | `Mostrar transcripción en Finder` |

(`Workspace/WorkspaceDetailViews.swift:319` already said `Mostrar transcripción en Finder`.)

The two **documented** deliberate differences were kept:
- `EventRowView` says `Open transcript file` / `Abrir el archivo de la transcripción`, because the
  same `…` menu already has a `Transcript` item that opens the in-app panel.
- `TranscriptShareActions` says `Show in Finder` / `Mostrar en Finder` on an icon-only button
  inside a transcript-only bar, where the shorter form is unambiguous.

Swept for leftovers: `grep -rn 'Open transcript\|in Finder\|Abrir transcrip\|Markdown\|\.md"'` over
`Sources` — no user-facing `.md` or `Markdown` label remains; the surviving hits are file paths,
suffix tests and type names (`TranscriptMarkdownMaterializer`, `openMarkdown`), which are code.

## 6. Styling-drift scan over the **whole** branch diff

`git -C … diff --stat -- Sources Tests` → **55 files changed, 398 insertions, 628 deletions**
(net −230 lines).

Every `+` line was filtered through
`grep -E 'foregroundStyle|\.font\(|Color\.|cornerRadius|\.padding\(|\.frame\(|\.background\(|\.tint\(|buttonStyle|RoundedRectangle|Capsule|gradient|shadow|opacity'`
(35 hits on the final tree) and each hit read against its `-` twin. **No new colour, font, radius, appearance,
wordmark or layout redesign.** Every hit is a modifier the file already carried at `HEAD`, moved
onto the element that replaced a deleted `Label`/badge. The four the advisor flagged as suspects,
checked individually:

| Suspect | Verdict |
|---|---|
| `MacCalendarSettingsSection` denied-only line | **a new colour slipped in and was reverted.** The cleaner wrote `.foregroundStyle(.orange)`, but at `HEAD` the `denied` state rendered `HalleStatusBadge(tone: .error)`, i.e. red. It now reads `.foregroundStyle(HalleStatusTone.error.color)` — the same token the state had before, named rather than re-picked |
| `RecordingSettingsView` `Toggle` label closure | the native macOS two-line toggle form; it exists so an orphaned sentence can sit under *its own* control. Binding unchanged |
| `OnboardingView` `Group { … }.font(.caption).foregroundStyle(.secondary)` | the two lines inside carried exactly those two modifiers each before; the `Group` just hoists them |
| `CalendarSettingsView` `Primary` badge → caption | `HalleStatusBadge` → `Text(…).font(.caption).foregroundStyle(.secondary)`, the file's existing secondary-caption idiom |
| `HalleUI.swift` `.frame(maxWidth:.infinity, maxHeight:.infinity)` (mine) | the same modifier, unchanged — it only moved one line because the body was reformatted onto several lines (§3). The `.padding`/`.background(…RoundedRectangle(cornerRadius: 8))` on the `-` side belong to the deleted `MetricPill` |

### The mechanical check — per file, `+`-only modifier tokens

Reading hits by eye does not prove a negative, so the scan was redone mechanically. For each of the
55 changed files: extract every `.someModifier(` token from the `-` lines and from the `+` lines of
`git diff -U0`, keep the ones that appear **only** on `+`, and drop any that
`git show HEAD:<file>` already contained. **Three files survive, and none is a restyle:**

| File | `+`-only token | Verdict |
|---|---|---|
| `Workspace/ProjectIntelligenceViews.swift` | `.needsAttention(` | not a view modifier — a call to `ProjectDetailCopy.needsAttention(_:)` |
| `Workspace/WorkspaceRootView.swift` | `.needsAttention(`, `.health(` | same; `.health(` replaces the raw `snapshot.health.capitalized`, which is the Spanish-parity fix |
| `Settings/CalendarSettingsView.swift` | `.font(` | **kept, deliberately.** `HalleStatusBadge("Primary")` → `Text(…).font(.caption).foregroundStyle(.secondary)`. The file had no `.font(` before, but the badge it replaces applied `.font(.caption2.weight(.medium))` internally. Reverting to a bare `Text` would make "Primary" *more* prominent than the badge was — a visual change in the wrong direction — and five other files in this cleanup made the identical de-badging swap. It is a system text style, not a new font |

### Forced appearance, custom fonts, pulsing, gradients

`grep -nE 'preferredColorScheme|NSAppearance|\.custom\(|fontDesign|design: \.|labelStyle|controlSize|accentColor|\.tint\(|cornerRadius|buttonStyle|symbolEffect|repeatForever|LinearGradient|RadialGradient|\.shadow\('`
over the `+` lines of the diff returns **one** hit: `ProgressView().controlSize(.mini)` in
`PopoverRootView`, the unchanged syncing spinner, reflowed onto one line when the "synced HH:mm"
branch beside it was deleted.
**No forced appearance, no custom font, no pulsing ornament, no gradient, no glow, no new radius,
no button style, no accent or tint change.** Checked over the whole of `Sources/HallE` too, not
just the diff: `symbolEffect`, `repeatForever`, `LinearGradient`, `RadialGradient` and `.shadow(`
have **zero** occurrences anywhere, and the four surviving `.uppercased()` calls are all data
formatting (a provider region code, two sentence-casings, a consent processor name) — no uppercase
eyebrow and no emoji is left in the app.

**Accessibility:** `git diff -U0 -- Sources Tests | grep -E '^[-+].*accessibility(Identifier|Label|
Value|Hint)'` returns 5 `-`/`+` pairs and **no unpaired `-`**. No `accessibilityIdentifier` was
touched at all; the five labels/hints changed are copy rewrites with their twin on the next line.

## 7. `Tests/**`

Three files changed. The two copy tests pin the new truth and **keep their original intent**; no
parity assertion was loosened.

### `Tests/HallETests/WorkspaceAccountsCopyTests.swift` — `everyStopReasonIsWrittenInBothLanguages`

`RecordingArtifactViews.provenance` now returns `Local recording` / `Grabación local` for
`.manual`, because stopping a recording yourself needs no explanation.

- `.manual` dropped from the loop array (the loop still asserts, for the other six reasons, the
  `Stopped: ` / `Detenida: ` prefix, a non-empty reason and EN ≠ ES — the parity intent is intact).
- The two trailing expectations re-pinned:

| | Old | New |
|---|---|---|
| EN | `Stopped: manually` | `Local recording` |
| ES | `Detenida: manualmente` | `Grabación local` |

- Doc comment updated to say why `.manual` is out of the loop.
- `stopReasonIdentifiersNeverMoveWithTheLanguage` untouched: it reads `rawValue`, which did not move.

### `Tests/HallETests/TextOnlySessionTests.swift` — `accountProvenanceIsShownLikeAnImportedFile`

The provider name is no longer printed (audit 8.3: the user did not pick it per recording and
cannot act on it there). The test was not language-pinned, so the new assertions are
language-agnostic:

- `#expect(badge.contains("Deepgram"))` → `#expect(badge.contains("account") || badge.contains("cuenta"), badge)` **plus** `#expect(!badge.contains("Deepgram"), badge)`
- the old `#expect(!…contains("Deepgram"))` after clearing the provider — now tautological — became
  `#expect(RecordingTransportView.provenance(session) == badge)`, which is the stronger claim:
  clearing the provider changes nothing, because it was never shown.
- Doc comment rewritten ("with the processor when the service named one" was no longer true).
- The imported-file and both-sources branches are untouched and still assert `call.m4a`.

### `Tests/HallETests/RecordingLibraryTests.swift:265`

Stale doc comment only, from record-workspace's `Reveal recording folder` → `Show recording
folder` rename: `detail view offers *Reveal recording folder*` → `*Show recording folder*`. Not an
assertion.

### Tests checked and **not** changed

`SpanishParityTests` (pins `StatusMenuCopy`, `PopoverQuickActionCopy`, four `NotificationCopy
.Diagnostic` members, `MainMenuCopy` — all untouched), `TranscriptionRecordingCopyTests`,
`SharedMeetingsCopyTests`, `NotificationsCallsAICopyTests`, `SettingsNavigationTests`,
`ProjectDetailTabTests`, `MeetingHeroCardRefreshTests`, `WorkspaceUXTests`, `WorkspacePlacesTests`,
`PopoverPeriodSelectionTests`, `OnboardingStateTests`, `StagingIsolationTests`,
`PermissionStringsTests` (reads `scripts/build.sh`, untouched), `PrivateHTTPTests` (reads seven
provider files, none touched), `LocalSourceDiscoveryTests` (`"EventKit status"` appears only in two
`@Test` display names, not assertions).

## 8. Commands run, and their results

Tree state: branch `design/grafito`, `HEAD = c2b262ad6c60c7e18de793521bf3b313d797502f`, **dirty**
(this is the three cleanups plus my integration, uncommitted). An isolated scratch path was used so
the other agents' `.build/` was never touched. All commands run from the worktree root.

| # | Command | Result |
|---|---|---|
| 1 | `plutil -lint Sources/HallE/Resources/{en,es}.lproj/Localizable.strings` | **OK / OK** — both still parse after the deletions |
| 2 | `diff <(keys of en) <(keys of es)` | **identical, same order** — 41 keys each, parity intact |
| 3 | `swift build --scratch-path …/.build-grafito` | **exit 0**, 0 `error:`. First run fetched and compiled GRDB 7.8.0; 120 warnings, all pre-existing Swift-6-mode warnings in files nobody touched (`NSLock` in async contexts, main-actor-isolated statics) |
| 4 | `swift build …` again on the final tree | **exit 0**, nothing to rebuild |
| 5 | `swift test --scratch-path …/.build-grafito -j 4` (first attempt) | **exit 1 — my own mistake**, not a product regression: `TextOnlySessionTests.swift:265-266` passed a `String` variable where `#expect`'s second parameter is a `Comment`. Fixed by interpolating (`"\(badge)"`), which is how the other copy tests already pass a message |
| 6 | `swift test --scratch-path …/.build-grafito -j 4` (after the fix) | **exit 0**, 0 `error:` |
| 7 | `swift build && swift test …` once more, after the `MacCalendarSettingsSection` colour revert (§6) | **exit 0**, 0 `error:` in both logs — this is the run that describes the final tree |

### Test counts, final run (the suite uses both runners, each printing its own summary)

- **Swift Testing: `✔ Test run with 1060 tests in 118 suites passed after 12.944 seconds.`**
- **XCTest: `Test Suite 'All tests' passed` — `Executed 5 tests, with 0 failures (0 unexpected)`**
- **Total: 1065 tests, 0 failed, 0 skipped, exit 0.** The whole suite ran; nothing was filtered or
  cut short. No test was deleted, disabled or loosened.

`git diff --stat -- Sources Tests` on the final tree:
**55 files changed, 398 insertions(+), 628 deletions(-)** — net **−230** lines, and the insertions
are overwhelmingly shortened replacements for the lines removed on the same hunk.

## 9. Left open — for the owner, not done here

- **`MacCalendarSettingsSection`'s other lost states.** At `HEAD` the deleted row gave
  `.requiresPermission` and `.expired` a warning badge; now only `.denied` says anything. Checked
  and judged covered: the pane is a numbered flow whose steps 1–3 are always on screen, and the
  button beside them reads "Allow Calendar access" / "Permitir acceso a Calendario" whenever the
  app is not connected. The denial is the one state macOS will not re-prompt for, which is why it
  keeps a line and sits next to "Calendar privacy settings…". No code change was needed; if the
  owner disagrees, widen the `== .denied` condition.
- **`.build-grafito` is not git-ignored** (`git check-ignore .build-grafito` → exit 1). It shows as
  untracked in `git status`. I did **not** edit `.gitignore`. Either add it there or delete the
  directory before committing.
- The nine pre-existing dead `.strings` keys in §1.
- `MacCalendarSettingsSection`'s denied tone moving from red to orange (§6).
- `Agenda/AccountAgenda.swift:436-534` — error strings still saying "the account service" and
  `returned HTTP \(status) (\(code))`; and `Agenda/MacTranscriptArchive.swift:249` ("Your account
  service hasn't enabled transcript sync yet") and `:315` (resumable-upload internals). The popover
  cleaner reported them as a later pass; I did not expand into them, because rewriting a diagnostic
  risks losing the diagnostic and they are not in the audit.
- `Agenda/AccountAgendaView.swift:280` prints the raw account status string (`review`, `failed`),
  untranslated; `Agenda/EventRowView.swift:111` shows the raw `event.projectId` slug. Both are
  displayed-data changes, not copy, so out of a smell pass.
- `MonthGridView.swift:90` `.help(…)` is English-only — a pre-existing parity gap.
- The English-only `String` literals settings listed in its §4 (`SharedMeetingCoordinator`,
  `DurableCapturePipeline`, `CloudCredentialValidation`, `TranscriptionProvider`, `AudioPreflight`,
  `VaultWriter`, `LocalSourceDiscovery`, `DeepgramCreditMonitor`'s `detail:`), plus `KeychainStore`
  from §4 above. Wrapping them in `PublicUICopy.text` is a separate ticket.
- Three facts deleted outright rather than shortened, listed by record-workspace for a veto: the
  New-recording "Saved on this Mac" footer, the meeting-notes "All changes saved on this Mac ·
  Private notes" footer, and "Transcribed with X · speaker labels are anonymous" — **the anonymity
  half of the last one is the one worth a second look**, nothing else in the recording view says
  speaker labels carry no names.
- `WorkspaceRootView` project rows still use icon+number for meetings and sources (audit 5.16 wants
  "3 meetings · 2 sources"); there is no plural helper in `Support/` and "1 meetings" would be
  worse.

## 10. Not verified

- **Nothing was rendered.** The app was not launched, so no deletion was seen on screen. The three
  worth one look before merge: the popover's Day tab on a free day (empty `HalleEmptyState`
  detail), Settings → Recording's new two-line Toggle, and Settings → Calendars with Calendar
  access denied (the reverted red line).
- The three cleaners' own claims about files outside my edits were not re-derived from scratch; I
  verified the integrator items they handed over (every key, every symbol, every test above) and
  scanned the whole diff for styling drift, but did not re-audit their copy choices line by line.

---

## Appendix A — authoritative old → new string table, both languages

**This appendix, not the three cleaners' notes, is the source of truth.** It is generated
mechanically from the final `git diff -U0 -- Sources/HallE` on the tree described in §8, so it
cannot drift from the code: every `-` line is what the tree said at `HEAD` and every `+` line is
what it says now. (The cleaners' notes *have* drifted — `mac-clean-popover.md` records
"Abrir la transcripción" where the tree now says "Abrir transcripción"; see §5.)

Filter: every added or removed line in `Sources/HallE` that contains a quoted literal of 3+
characters. **51 files, 409 removed lines, 270 added lines.** A removed line with no `+` beside it
is a deletion; the `PublicUICopy.text(en, es)` / `copy(en, es)` / `label(en, es)` pairs carry both
languages on the same line or the next one, so each entry shows EN and ES together.

Not reproduced here: `Resources/{en,es}.lproj/Localizable.strings` (the five deleted keys are the
table in §1) and `Tests/**` (§7).

#### `Sources/HallE/AI/AISettingsView.swift`

```diff
-                        Text(keyIsSet ? PublicUICopy.text("Key stored in macOS Keychain", "Clave guardada en el Llavero de macOS")
-                                      : PublicUICopy.text("No key stored", "Ninguna clave guardada"))
+                        Text(keyIsSet ? PublicUICopy.text("Key saved", "Clave guardada")
+                                      : PublicUICopy.text("No key saved", "Ninguna clave guardada"))
-                            .foregroundStyle(testResult.hasPrefix("✓") ? .green : .red)
-                Text(PublicUICopy.text("Off by default. When disabled, remote providers receive project notes with raw transcript sections removed, but not imported ChatGPT, Codex, or WhatsApp conversation text. Local Ollama and LM Studio providers can use that local context without uploading it.",
-                                       "Desactivado de forma predeterminada. Cuando está desactivado, los proveedores remotos reciben las notas de proyecto sin las secciones de transcripción en bruto, pero no el texto de las conversaciones importadas de ChatGPT, Codex o WhatsApp. Los proveedores locales Ollama y LM Studio sí pueden usar ese contexto local sin subirlo."))
+                Text(PublicUICopy.text("While this is off, cloud providers receive project notes without transcript text, and never your imported conversations. A local provider can read all of it without uploading anything.",
+                                       "Mientras esto está desactivado, los proveedores en la nube reciben las notas de proyecto sin el texto de las transcripciones, y nunca tus conversaciones importadas. Un proveedor local puede leerlo todo sin subir nada."))
-            testResult = "✓ \(r.latencyMs) ms — \(r.detail)"
+                ? PublicUICopy.text("Connected", "Conectado")
+                : PublicUICopy.text("Connected, but the provider sent no reply.",
+                                    "Conectado, pero el proveedor no respondió nada.")
-            testResult = "✗ \(error.localizedDescription)"
```

#### `Sources/HallE/Agenda/AccountAgendaModel.swift`

```diff
-        message = vault.revocations.isEmpty ? "" : PublicUICopy.text("Signed out locally. Server revocation is queued.", "Sesión cerrada en el Mac. Queda pendiente la revocación en el servidor.")
+        message = vault.revocations.isEmpty ? "" : PublicUICopy.text("Signed out on this Mac. The session in your account is not closed yet; Imba-Context will retry.", "Sesión cerrada en este Mac. La sesión en tu cuenta aún no se cierra; Imba-Context lo volverá a intentar.")
-            message = PublicUICopy.text("Transcript saved on this Mac. Delivery confirmation is queued.", "Transcripción guardada en este Mac. Su confirmación de entrega está pendiente.")
+            message = PublicUICopy.text("Transcript saved on this Mac.", "Transcripción guardada en este Mac.")
-        message = PublicUICopy.text("Recording queued for cloud transcription.",
-                                    "Grabación puesta en cola para transcripción en la nube.")
+        message = PublicUICopy.text("Transcribing this recording in the cloud…",
+                                    "Transcribiendo esta grabación en la nube…")
-                message = PublicUICopy.text("Meetings synced. Some transcripts are waiting for local storage or delivery confirmation.",
-                                            "Reuniones sincronizadas. Hay transcripciones pendientes de guardarse en el Mac o confirmar su entrega.")
+                message = PublicUICopy.text("Meetings synced. Imba-Context hasn’t finished with some transcripts yet and will retry.",
+                                            "Reuniones sincronizadas. Imba-Context aún no termina con algunas transcripciones y lo volverá a intentar.")
```

#### `Sources/HallE/Agenda/AccountAgendaView.swift`

```diff
-                Label(label("Private account calendar", "Calendario privado de la cuenta"), systemImage: "calendar.badge.person.crop").font(.title2.bold())
+                Text(label("Private account calendar", "Calendario privado de la cuenta")).font(.title2.bold())
-                ? label(" This Mac has no confirmed delivery of the transcript.", " No hay entrega confirmada de la transcripción en el Mac.") : ""
+                ? label(" This transcript may not be saved on this Mac yet.", " Puede que esta transcripción todavía no esté guardada en este Mac.") : ""
-                Text(label("The account service did not accept this change.", "El servicio de cuentas no aceptó este cambio.")).bold()
+                Text(label("Your account did not accept this change.", "Tu cuenta no aceptó este cambio.")).bold()
-                    Text(label("On the server", "En el servidor")).font(.caption.bold()).foregroundStyle(.secondary)
+                    Text(label("In your account", "En tu cuenta")).font(.caption.bold()).foregroundStyle(.secondary)
-                    case .missing: Text(label("Not saved on the server", "No está guardada en el servidor")).italic()
+                    case .missing: Text(label("Not saved in your account", "No está guardada en tu cuenta")).italic()
-                                                   : label("Keep the server version", "Conservar la versión del servidor")) {
+                                                   : label("Keep the version in my account", "Conservar la versión de mi cuenta")) {
-                        Text(label("The service marked this transcript for review.", "El servicio marcó esta transcripción para revisión.")).font(.caption)
+                        Text(label("This transcript is marked for review.", "Esta transcripción está marcada para revisión.")).font(.caption)
-            Text(text("This permanently removes the account’s meetings, transcripts and audio from the account service and signs out every device that uses it. It cannot be undone.",
-                      "Esto elimina para siempre del servicio de cuentas las reuniones, transcripciones y audio de la cuenta, y cierra la sesión en todos los dispositivos que la usan. No se puede deshacer."))
+            Text(text("This permanently removes the meetings, transcripts and audio in your Imba-Context account and signs out every device that uses it. It cannot be undone.",
+                      "Esto elimina para siempre las reuniones, transcripciones y audio de tu cuenta de Imba-Context, y cierra la sesión en todos los dispositivos que la usan. No se puede deshacer."))
```

#### `Sources/HallE/Agenda/AccountEntryView.swift`

```diff
-            Label(PublicUICopy.text("Sign in to Imba-Context", "Iniciar sesión en Imba-Context"),
-                  systemImage: "person.crop.circle").font(.title.bold())
+            Text(PublicUICopy.text("Sign in to Imba-Context", "Iniciar sesión en Imba-Context")).font(.title.bold())
-            Text(PublicUICopy.text("When signed in, finished recordings automatically upload to your Imba-Context account for cloud transcription and cross-device sync. You can switch to on-device Apple Speech or your own API keys anytime in Settings → Transcription.",
-                                   "Al iniciar sesión, las grabaciones terminadas se suben automáticamente a tu cuenta de Imba-Context para transcribirse en la nube y sincronizarse entre tus dispositivos. Puedes cambiar a Apple Speech en este Mac o a tus propias claves API cuando quieras en Ajustes → Transcripción."))
+            Text(PublicUICopy.text("Signed in, finished recordings upload automatically to your Imba-Context account to be transcribed. You can keep transcription on this Mac in Settings → Transcription.",
+                                   "Con la sesión iniciada, las grabaciones terminadas se suben automáticamente a tu cuenta de Imba-Context para transcribirse. Puedes mantener la transcripción en este Mac en Ajustes → Transcripción."))
```

#### `Sources/HallE/Agenda/AccountMeetingPhotoStrip.swift`

```diff
-                    Text(t("Drag photos here, or use Add photos.",
-                           "Arrastra fotos aquí o usa Agregar fotos."))
+                    Text(t("Drag photos here.", "Arrastra fotos aquí."))
```

#### `Sources/HallE/Agenda/AccountTranscriptRemoval.swift`

```diff
-            } else { Text(PublicUICopy.text("Deletion queued", "Eliminación pendiente")).font(.caption) }
+            } else { Text(PublicUICopy.text("Deleting…", "Eliminando…")).font(.caption) }
```

#### `Sources/HallE/Agenda/AgendaView.swift`

```diff
-                        HalleEmptyState(symbol: "sparkles", title: L10n.text("agenda.empty"),
-                                        detail: isToday ? L10n.text("agenda.empty.today") : L10n.text("agenda.empty.day"))
+                        HalleEmptyState(symbol: "calendar", title: L10n.text("agenda.empty"),
+                                        detail: isToday ? "" : L10n.text("agenda.empty.day"))
-                    HalleStatusBadge(text: active ? L10n.text("agenda.now") : L10n.text("agenda.next"),
```

#### `Sources/HallE/Agenda/EventRowView.swift`

```diff
-                    .help(PublicUICopy.text("Open .md", "Abrir .md"))
-                    .accessibilityLabel(PublicUICopy.text("Open .md", "Abrir .md"))
+                    .help(PublicUICopy.text("Open transcript file", "Abrir el archivo de la transcripción"))
+                    .accessibilityLabel(PublicUICopy.text("Open transcript file", "Abrir el archivo de la transcripción"))
-                        Label(PublicUICopy.text("Open .md", "Abrir .md"), systemImage: "doc.text")
+                        Label(PublicUICopy.text("Open transcript file", "Abrir el archivo de la transcripción"), systemImage: "doc.text")
-                        Label(PublicUICopy.text("Reveal .md", "Mostrar .md"), systemImage: "folder")
+                        Label(PublicUICopy.text("Show transcript in Finder", "Mostrar transcripción en Finder"), systemImage: "folder")
```

#### `Sources/HallE/Discovery/LocalSourceDiscovery.swift`

```diff
-        case .detected: "Detected"
-        case .requiresPermission, .denied, .expired: "Requires permission"
-        case .ready, .offline, .partialCoverage: "Ready"
```

#### `Sources/HallE/MenuBar/PopoverRootView.swift`

```diff
-                    Text("· " + L10n.format("popover.synced", lastSyncAt.formatted(date: .omitted, time: .shortened)))
-                Text(PublicUICopy.text("Sign in to Imba-Context", "Iniciar sesión en Imba-Context")).font(.headline)
-            Text(L10n.text("app.name")).font(.caption2).foregroundStyle(.tertiary)
```

#### `Sources/HallE/Notifications/NotificationCopy.swift`

```diff
-            PublicUICopy.text("The meeting started more than 10 minutes ago; the wake catch-up window has passed.",
-                              "La reunión empezó hace más de 10 minutos; la ventana de recuperación al despertar ya pasó.")
+            PublicUICopy.text("The meeting started more than 10 minutes ago, so no reminder will arrive.",
+                              "La reunión empezó hace más de 10 minutos, así que no llegará ningún recordatorio.")
-            PublicUICopy.text("The pending one-shot expired; refresh the agenda to re-arm the wake catch-up.",
-                              "El aviso pendiente expiró; actualiza la agenda para rearmar la recuperación al despertar.")
+            PublicUICopy.text("The reminder expired. Refresh the agenda to set it again.",
+                              "El recordatorio expiró. Actualiza la agenda para programarlo de nuevo.")
-            PublicUICopy.text("macOS confirmed delivery for this meeting time.",
-                              "macOS confirmó la entrega para este horario de reunión.")
+            PublicUICopy.text("macOS delivered this reminder.",
+                              "macOS entregó este recordatorio.")
-            PublicUICopy.text("A wake catch-up request was accepted once; delivery has not been confirmed.",
-                              "Se aceptó una recuperación al despertar; la entrega aún no se confirma.")
+            PublicUICopy.text("macOS accepted this reminder but has not confirmed it arrived.",
+                              "macOS aceptó este recordatorio, pero no ha confirmado que llegara.")
-            PublicUICopy.text("No pending request is registered yet; refresh the agenda to reconcile reminders.",
-                              "Todavía no hay una solicitud pendiente registrada; actualiza la agenda para reconciliar los recordatorios.")
+            PublicUICopy.text("No reminder is set yet. Refresh the agenda to set it.",
+                              "Todavía no hay un recordatorio programado. Actualiza la agenda para programarlo.")
```

#### `Sources/HallE/Notifications/NotificationPlanner.swift`

```diff
-            case .catchUpClaimed: "Catch-up requested; delivery unconfirmed"
+            case .catchUpClaimed: "Delivery unconfirmed"
-            case .catchUpClaimed: "Recuperación solicitada; envío sin confirmar"
+            case .catchUpClaimed: "Envío sin confirmar"
```

#### `Sources/HallE/Onboarding/OnboardingView.swift`

```diff
-                Text(copy("\(step + 1) of \(stepCount)", "\(step + 1) de \(stepCount)")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
-            header("mic", copy("Let Imba-Context hear you", "Permite que Imba-Context te escuche"), copy("You control when recording starts and stops. Imba-Context shows a red recording indicator while it is listening.", "Tú decides cuándo comienza y termina la grabación. Imba-Context muestra un indicador rojo mientras está escuchando."))
+            header(copy("Let Imba-Context hear you", "Permite que Imba-Context te escuche"), copy("You control when recording starts and stops. Imba-Context shows a red recording indicator while it is listening.", "Tú decides cuándo comienza y termina la grabación. Imba-Context muestra un indicador rojo mientras está escuchando."))
-                     ? copy("Imba-Context is already recording. Stop it from the menu bar when you’re done.", "Imba-Context ya está grabando. Detenla desde la barra de menús cuando termines.")
-                     ? copy("You can start a recording straight away — setup stays open behind it.", "Puedes empezar a grabar de inmediato: la configuración queda abierta detrás.")
-                     : copy("No OAuth or calendar permission is required to explore Imba-Context or take local notes. Sign in anytime to sync across devices.", "No necesitas OAuth ni permiso de calendario para explorar Imba-Context o tomar notas locales. Inicia sesión cuando quieras para sincronizar entre dispositivos."))
-                              copy("Local notes ready (no account required)", "Notas locales listas (sin cuenta obligatoria)"),
+                        Text(copy("Imba-Context is already recording. Stop it from the menu bar when you’re done.", "Imba-Context ya está grabando. Detenla desde la barra de menús cuando termines."))
+                        Text(copy("You can start a recording straight away — setup stays open behind it.", "Puedes empezar a grabar de inmediato: la configuración queda abierta detrás."))
-            header("text.bubble", copy("Your Mac can transcribe this", "Tu Mac puede transcribirlo"), copy("Start with Apple’s on-device speech recognition. Choose the language you usually speak in meetings.", "Empieza con el reconocimiento de voz local de Apple. Elige el idioma que usas habitualmente en tus reuniones."))
+            header(copy("Transcription", "Transcripción"), copy("Start with Apple’s on-device speech recognition. Choose the language you usually speak in meetings.", "Empieza con el reconocimiento de voz local de Apple. Elige el idioma que usas habitualmente en tus reuniones."))
-                Text(copy("Your existing provider choice is preserved. Local transcription is available from Settings → Transcription.", "Se conserva tu proveedor actual. Puedes elegir transcripción local en Ajustes → Transcripción.")).font(.caption).foregroundStyle(.secondary)
-            // Reminders are the exception to "asked where they are used": a
-            Text(copy("Cloud transcription, calendars and reminders are all optional, and all in Settings: Transcription & AI, Account, and Reminders under General.", "La transcripción en la nube, los calendarios y los recordatorios son opcionales y están en Ajustes: Transcripción e IA, Cuenta, y Recordatorios dentro de General.")).font(.caption).foregroundStyle(.secondary)
-                        Label(copy("Apple Calendars", "Calendarios de Apple"), systemImage: "calendar")
-                        Text("· \(calendarSource.state.uiLabel)")
-                    Text(copy("Detected local tools (executable check only): \(detectedNames.joined(separator: ", "))",
-                              "Herramientas locales detectadas (solo ejecutables): \(detectedNames.joined(separator: ", "))"))
-            Text(copy("Speak for 8 seconds. This disposable sample stays on your Mac and is deleted after the check.", "Habla durante 8 segundos. Esta muestra temporal queda en tu Mac y se elimina al terminar la prueba.")).font(.caption).foregroundStyle(.secondary)
+            Text(copy("Speak for 8 seconds. The sample stays on this Mac and is deleted after the check.", "Habla durante 8 segundos. La muestra queda en tu Mac y se elimina al terminar la prueba.")).font(.caption).foregroundStyle(.secondary)
```

#### `Sources/HallE/Pipelines/DurableCapturePipeline.swift`

```diff
-            return "AI synthesis failed (\(detail)); transcript was preserved and MD marked pending."
+            return "The summary failed (\(detail)). Your transcript was saved."
-            return "Context draft must be explicitly reviewed before finalizing Meeting MD."
+            return "Review the note before it is saved."
```

#### `Sources/HallE/Recording/AudioImportCenter.swift`

```diff
-                HalleStatusBadge(text: PublicUICopy.text("\(report.imported.count) imported", "\(report.imported.count) importados"),
-                HalleStatusBadge(text: PublicUICopy.text("\(report.duplicates.count) duplicates skipped", "\(report.duplicates.count) duplicados omitidos"),
-                HalleStatusBadge(text: PublicUICopy.text("\(report.unsupported.count) unsupported", "\(report.unsupported.count) no compatibles"),
-                HalleStatusBadge(text: PublicUICopy.text("\(report.failed.count) failed", "\(report.failed.count) con error"),
-                        "Nothing was sent for transcription. Each recording is in your library with a Transcribe button, which uses your current engine, consent and spending settings.",
-                        "No se envió nada a transcribir. Cada grabación está en tu biblioteca con un botón Transcribir, que usa tu motor, consentimiento y límite de gasto actuales.")
+                        "Nothing was sent for transcription. Use Transcribe on each recording when you want one.",
+                        "No se envió nada a transcribir. Usa Transcribir en cada grabación cuando quieras una.")
-                        "Transcription is queued with your current engine, consent and spending settings. Progress and any error appear on each recording, where you can retry.",
-                        "La transcripción quedó en cola con tu motor, consentimiento y límite de gasto actuales. El progreso y cualquier error aparecen en cada grabación, donde puedes reintentar."))
+                        "Transcribing. Progress and any error appear on each recording.",
+                        "Transcribiendo. El progreso y cualquier error aparecen en cada grabación."))
```

#### `Sources/HallE/Recording/MeetingNotesView.swift`

```diff
-                    Button(copy("Export .md", "Exportar .md")) { export() }
+                    Button(copy("Export…", "Exportar…")) { export() }
-            Text(copy("Keep decisions, questions, and next steps here. Your writing is saved automatically.", "Anota decisiones, preguntas y próximos pasos. Lo que escribas se guarda automáticamente."))
-                    Label(saved ? copy("All changes saved on this Mac", "Todos los cambios guardados en este Mac") : copy("Private notes · no account needed", "Notas privadas · sin cuenta"),
-                          systemImage: saved ? "checkmark" : "lock")
```

#### `Sources/HallE/Recording/NewRecordingWindowController.swift`

```diff
-                Text(copy("Saved on this Mac", "Se guarda en este Mac")).font(.caption).foregroundStyle(.secondary)
-            Label(copy("A place for every conversation", "Un espacio para cada conversación"), systemImage: "waveform")
-            Text(copy("Choose what to record. The name can wait until afterwards.", "Elige qué grabar. El nombre puede esperar."))
-                Text(copy("Leave it blank and Imba-Context asks once recording has started.", "Déjalo en blanco y Imba-Context lo pregunta cuando la grabación ya empezó."))
```

#### `Sources/HallE/Recording/RecordingArtifactViews.swift`

```diff
-                        Button(PublicUICopy.text("Open .md", "Abrir .md")) {
+                        Button(PublicUICopy.text("Open transcript", "Abrir transcripción")) {
-                return PublicUICopy.text("Imported from your account · \(provider.capitalized)",
-                                         "Importado desde tu cuenta · \(provider.capitalized)")
-            PublicUICopy.text("Stopped: \($0.displayName)", "Detenida: \($0.displayName)")
+            return PublicUICopy.text("Stopped: \(reason.displayName)", "Detenida: \(reason.displayName)")
-                Text(PublicUICopy.text("Transcribed with \(metadata.provider.capitalized) · speaker labels are anonymous",
-                                       "Transcrita con \(metadata.provider.capitalized) · las etiquetas de hablante son anónimas"))
-        message = PublicUICopy.text("Starting the separately confirmed attempt…",
-                                    "Iniciando el intento confirmado por separado…")
+        message = PublicUICopy.text("Uploading again…", "Subiendo de nuevo…")
-                message = PublicUICopy.text("Attempt queued. The existing transcript is kept until a replacement completes.",
-                                            "Intento en cola. La transcripción existente se conserva hasta que se complete un reemplazo.")
+                message = PublicUICopy.text("Uploading again. The existing transcript is kept.",
+                                            "Subiendo de nuevo. Se conserva la transcripción existente.")
```

#### `Sources/HallE/Recording/Screen/ScreenRecordingViews.swift`

```diff
-        PublicUICopy.text("Saved next to the meeting's audio. Never uploaded.",
-                          "Se guarda junto al audio de la reunión. Nunca se sube.")
+        PublicUICopy.text("Never uploaded.", "Nunca se sube.")
```

#### `Sources/HallE/Resources/en.lproj/Localizable.strings`

```diff
-"agenda.now" = "Now";
-"agenda.next" = "Next";
-"agenda.empty.today" = "Enjoy the open time.";
-"popover.synced" = "synced %@";
-"chatgpt.rawOff" = "Raw transcripts are excluded";
```

#### `Sources/HallE/Resources/es.lproj/Localizable.strings`

```diff
-"agenda.now" = "Ahora";
-"agenda.next" = "Siguiente";
-"agenda.empty.today" = "Disfruta el tiempo libre.";
-"popover.synced" = "sincronizado %@";
-"chatgpt.rawOff" = "Las transcripciones completas están excluidas";
```

#### `Sources/HallE/Settings/AccountAgentTokensSection.swift`

```diff
-            Label(t("Access created: \(created.label)", "Acceso creado: \(created.label)"), systemImage: "checkmark.seal")
+            Text(t("Access created: \(created.label)", "Acceso creado: \(created.label)"))
```

#### `Sources/HallE/Settings/AccountsSettingsView.swift`

```diff
-                        Label(PublicUICopy.text("Google OAuth client configured", "Cliente OAuth de Google configurado"),
-                              systemImage: "checkmark.seal.fill")
+                        Text(PublicUICopy.text("Google OAuth client configured", "Cliente OAuth de Google configurado"))
```

#### `Sources/HallE/Settings/BrowserCallsSettingsView.swift`

```diff
-                         detail: PublicUICopy.text("Best-effort prompt when Zoom uses the microphone",
-                                                   "Aviso sin garantía cuando Zoom usa el micrófono"))
+                         detail: PublicUICopy.text("Asks when Zoom starts using the microphone",
+                                                   "Pregunta cuando Zoom empieza a usar el micrófono"))
-                         detail: PublicUICopy.text("Best-effort prompt when WhatsApp uses the microphone",
-                                                   "Aviso sin garantía cuando WhatsApp usa el micrófono"))
+                         detail: PublicUICopy.text("Asks when WhatsApp starts using the microphone",
+                                                   "Pregunta cuando WhatsApp empieza a usar el micrófono"))
-                Text(PublicUICopy.text("Browser and desktop-call detection are unavailable in the Mac App Store edition. Recordings capture microphone input only; direct downloads retain the optional call integrations.",
-                                       "La detección de llamadas del navegador y de escritorio no está disponible en la edición de la Mac App Store. Las grabaciones capturan solo la entrada del micrófono; las descargas directas conservan las integraciones de llamadas opcionales."))
+                Text(PublicUICopy.text("Call detection isn’t available in the App Store edition. Recordings capture your microphone only.",
+                                       "La detección de llamadas no está disponible en la edición de la App Store. Las grabaciones capturan solo tu micrófono."))
-                Button(PublicUICopy.text("Connect extension", "Conectar la extensión")) { connectExtension() }
-                    Text(PublicUICopy.text("Native host installed", "Host nativo instalado")).font(.caption).foregroundStyle(.green)
-            Text(PublicUICopy.text("The native host accepts messages only from this exact extension ID and queues them locally for Imba-Context. It has no network access and never receives audio.",
-                                   "El host nativo acepta mensajes solo de este ID de extensión exacto y los pone en cola localmente para Imba-Context. No tiene acceso a la red y nunca recibe audio."))
+            Button(PublicUICopy.text("Connect extension", "Conectar la extensión")) { connectExtension() }
+            Text(PublicUICopy.text("Imba-Context accepts messages only from this exact extension ID. They never carry audio or page content.",
+                                   "Imba-Context acepta mensajes solo de este ID de extensión exacto. Nunca llevan audio ni el contenido de la página."))
-                Text(PublicUICopy.text("Chrome extension and native messaging setup are available in the standard direct-download edition.",
-                                       "La extensión de Chrome y la configuración de mensajería nativa están disponibles en la edición estándar de descarga directa."))
+                Text(PublicUICopy.text("Available in the direct-download edition.",
+                                       "Disponible en la edición de descarga directa."))
-        Section(PublicUICopy.text("Permission health", "Estado de los permisos")) {
+        Section(PublicUICopy.text("Permissions", "Permisos")) {
-                Text(PublicUICopy.text("This edition records microphone audio only. Per-app system audio capture has not been validated for App Sandbox.",
-                                       "Esta edición graba solo el audio del micrófono. La captura de audio del sistema por app no se ha validado para App Sandbox."))
+                Text(PublicUICopy.text("This edition records microphone audio only.",
+                                       "Esta edición graba solo el audio del micrófono."))
-        PublicUICopy.text("Connected: Chrome can now send local call signals to Imba-Context.",
-                          "Conectado: Chrome ya puede enviar señales locales de llamadas a Imba-Context.")
+        PublicUICopy.text("Connected: Chrome can now tell Imba-Context when a call starts.",
+                          "Conectado: Chrome ya puede avisar a Imba-Context cuando empieza una llamada.")
```

#### `Sources/HallE/Settings/CalendarSettingsView.swift`

```diff
-                                HStack { Circle().fill(Color(hex: calendar.colorHex ?? "") ?? .secondary).frame(width: 9, height: 9); Text(calendar.summary); if calendar.isPrimary { HalleStatusBadge(text: PublicUICopy.text("Primary", "Principal")) } }
+                                HStack { Circle().fill(Color(hex: calendar.colorHex ?? "") ?? .secondary).frame(width: 9, height: 9); Text(calendar.summary); if calendar.isPrimary { Text(PublicUICopy.text("Primary", "Principal")).font(.caption).foregroundStyle(.secondary) } }
```

#### `Sources/HallE/Settings/MacCalendarSettingsSection.swift`

```diff
-                    Text(PublicUICopy.text("EventKit status", "Estado de EventKit"))
-                        Text(PublicUICopy.text("\(passiveDiscovery.count) read-only", "\(passiveDiscovery.count) solo lectura"))
+            // and the "Allow Calendar access" button already tell every other
+                Text(PublicUICopy.text("Calendar access is turned off for Imba-Context.",
+                                       "El acceso a Calendario está desactivado para Imba-Context."))
-                Label(count == 0 ? PublicUICopy.text("Choose at least one calendar to show meetings.",
-                                                     "Elige al menos un calendario para ver reuniones.")
-                                 : PublicUICopy.text("\(count) calendars selected · meetings appear in your workspace.",
-                                                     ? "1 calendario seleccionado · las reuniones aparecen en tu espacio de trabajo."
-                                                     : "\(count) calendarios seleccionados · las reuniones aparecen en tu espacio de trabajo."),
-                      systemImage: count == 0 ? "calendar" : "checkmark.circle.fill")
+                Text(count == 0 ? PublicUICopy.text("Choose at least one calendar to show meetings.",
+                                                    "Elige al menos un calendario para ver reuniones.")
+                                : PublicUICopy.text(count == 1 ? "1 calendar selected" : "\(count) calendars selected",
+                                                    count == 1 ? "1 calendario seleccionado" : "\(count) calendarios seleccionados"))
-                Text(PublicUICopy.text("Disconnecting removes Imba-Context’s imported calendar cache. Your accounts and events remain in macOS.",
-                                       "Al desconectar se elimina la caché de calendarios importados de Imba-Context. Tus cuentas y eventos siguen en macOS."))
+                Text(PublicUICopy.text("Disconnecting removes the calendars Imba-Context imported. Your accounts and events stay in macOS.",
+                                       "Al desconectar se eliminan los calendarios que Imba-Context importó. Tus cuentas y eventos siguen en macOS."))
```

#### `Sources/HallE/Settings/MacTranscriptArchiveSection.swift`

```diff
-        case .rejected: t("The account could not accept this recording’s transcript or metadata.", "La cuenta no pudo aceptar la transcripción o los datos de esta grabación.")
+        case .rejected: t("Your account could not accept this transcript.", "Tu cuenta no pudo aceptar esta transcripción.")
```

#### `Sources/HallE/Settings/NotesSettingsView.swift`

```diff
-                Text(copy("Optional. Imba-Context also writes a Markdown note per meeting — transcript, summary, decisions and action items — into a folder you choose. An Obsidian vault, or any folder.",
-                          "Opcional. Imba-Context también escribe una nota Markdown por reunión —transcripción, resumen, decisiones y tareas— en la carpeta que elijas. Un almacén de Obsidian o cualquier carpeta."))
+                Text(copy("Imba-Context writes one note per meeting — transcript, summary, decisions and action items — into a folder you choose. An Obsidian vault, or any folder.",
+                          "Imba-Context escribe una nota por reunión —transcripción, resumen, decisiones y tareas— en la carpeta que elijas. Un almacén de Obsidian o cualquier carpeta."))
```

#### `Sources/HallE/Settings/NotificationsSettingsView.swift`

```diff
-            Section(PublicUICopy.text("Actions", "Acciones")) { Label(PublicUICopy.text("Join, open agenda, prepare note, and snooze are available from supported notifications.",
-                                                                                        "Unirse, abrir la agenda, preparar una nota y posponer están disponibles desde las notificaciones compatibles."), systemImage: "bell.badge") }
```

#### `Sources/HallE/Settings/PrivacySettingsView.swift`

```diff
-                dataRow(copy("Calendar cache, projects & briefs", "Caché de calendario, proyectos y resúmenes"),
+                dataRow(copy("Calendar, projects and briefs", "Calendario, proyectos y resúmenes"),
-                    dataRow(copy("Browser call signals", "Señales de llamadas del navegador"),
+                    dataRow(copy("Browser calls", "Llamadas del navegador"),
-                Label(copy("Recordings and transcripts stay here until you grant each cloud consent",
-                           "Las grabaciones y transcripciones se quedan aquí hasta que des cada permiso de nube"),
-                      systemImage: "lock.fill")
-                Label(copy("A paired device receives meeting titles, projects, links and times — never audio",
-                           "Un dispositivo vinculado recibe títulos, proyectos, enlaces y horas de reuniones, nunca audio"),
-                      systemImage: "iphone")
+                Text(copy("Recordings and transcripts stay here until you allow each cloud provider",
+                          "Las grabaciones y transcripciones se quedan aquí hasta que autorices cada proveedor en la nube"))
+                Text(copy("A paired device receives meeting titles, projects, links and times — never audio",
+                          "Un dispositivo vinculado recibe títulos, proyectos, enlaces y horas de reuniones, nunca audio"))
-                    Label(line, systemImage: connected ? "icloud" : "icloud.slash")
-                Label(copy("Deepgram, Speechmatics and AI each ask separately",
-                           "Deepgram, Speechmatics y la IA preguntan por separado"), systemImage: "checkmark.shield")
-                Label(copy("Imba-Context reads your Mac calendars. Creating a Google event sends its details and guests to Google with the organizer’s permission.",
-                           "Imba-Context lee tus calendarios del Mac. Al crear un evento de Google, envía los detalles y los invitados a Google con el permiso del organizador."),
-                      systemImage: "calendar")
+                Text(copy("Deepgram, Speechmatics and AI each ask separately",
+                          "Deepgram, Speechmatics y la IA preguntan por separado"))
+                Text(copy("Imba-Context reads your Mac calendars. Creating a Google event sends its details and guests to Google with the organizer’s permission.",
+                          "Imba-Context lee tus calendarios del Mac. Al crear un evento de Google, envía los detalles y los invitados a Google con el permiso del organizador."))
-                    Label(copy("Browser call signals stay here and carry no audio",
-                               "Las señales de llamadas se quedan aquí y no llevan audio"),
-                          systemImage: "network.badge.shield.half.filled")
+                    Text(copy("Detected browser calls stay on this Mac and carry no audio",
+                              "Las llamadas detectadas en el navegador se quedan en este Mac y no llevan audio"))
-                    Label(copy("Codex indexing reads only linked project folders",
-                               "La indexación de Codex solo lee las carpetas de proyecto vinculadas"),
-                          systemImage: "terminal")
+                    Text(copy("Codex sessions are read only from the project folders you link",
+                              "Las sesiones de Codex se leen solo desde las carpetas de proyecto que vinculas"))
-                Label(copy("ChatGPT and WhatsApp data arrives only in files you pick",
-                           "Los datos de ChatGPT y WhatsApp solo llegan en archivos que tú eliges"),
-                      systemImage: "square.and.arrow.down")
+                Text(copy("ChatGPT and WhatsApp data arrives only in files you pick",
+                          "Los datos de ChatGPT y WhatsApp solo llegan en archivos que tú eliges"))
-                Button(copy("Clear calendar cache", "Borrar la caché del calendario"), role: .destructive) {
+                Button(copy("Reset calendar data", "Restablecer los datos del calendario"), role: .destructive) {
-                .confirmationDialog(copy("Clear cached events? Accounts and settings are kept; the next sync refetches them.",
-                                         "¿Borrar los eventos en caché? Las cuentas y los ajustes se conservan; la próxima sincronización los vuelve a traer."),
+                .confirmationDialog(copy("Delete the calendar events saved on this Mac? Your accounts and settings are kept, and the next sync brings the events back.",
+                                         "¿Eliminar los eventos de calendario guardados en este Mac? Tus cuentas y ajustes se conservan, y la próxima sincronización vuelve a traer los eventos."),
-                    Button(copy("Clear cache", "Borrar caché"), role: .destructive) { clearCache() }
+                    Button(copy("Delete events", "Eliminar eventos"), role: .destructive) { clearCache() }
```

#### `Sources/HallE/Settings/RecordingSettingsView.swift`

```diff
-                Toggle(copy("Stop at the scheduled meeting end, after asking me", "Detener al final programado de la reunión después de preguntarme"), isOn: $stopAtScheduledEnd)
+                    Text(copy("Stop at the scheduled meeting end, after asking me", "Detener al final programado de la reunión después de preguntarme"))
+                    Text(copy("Imba-Context asks whether to record for five more minutes.", "Imba-Context te pregunta si quieres grabar cinco minutos más."))
-                Label(copy("A red menu-bar icon shows while recording", "Un ícono rojo en la barra de menús aparece mientras grabas"), systemImage: "record.circle")
-                Label(copy("Audio is saved locally, outside your vault", "El audio se guarda en este Mac, fuera de tu almacén"), systemImage: "internaldrive")
-                Label(copy("Manual recordings show a consent reminder", "Las grabaciones manuales muestran un recordatorio de consentimiento"), systemImage: "exclamationmark.bubble")
-                Label(copy("Completed meetings show playback and transcript controls in the calendar", "Las reuniones terminadas muestran controles de reproducción y transcripción en el calendario"), systemImage: "play.circle")
-                Label(copy("When enabled, Imba-Context asks at the scheduled end whether to record for five more minutes.", "Si lo activas, Imba-Context te pregunta al final programado si quieres grabar cinco minutos más."), systemImage: "calendar.badge.clock")
-                Text(copy("Recordings live in \(AppPaths.recordingsDir.path) and are linked to the meeting note via its recording_path.", "Las grabaciones están en \(AppPaths.recordingsDir.path) y se vinculan a la nota de la reunión mediante su recording_path."))
+                Text(copy("Recordings are saved in \(AppPaths.recordingsDir.path).", "Las grabaciones se guardan en \(AppPaths.recordingsDir.path)."))
-                Text(copy("Speech resuming cancels the countdown. Keep recording dismisses the prompt until speech resumes and another quiet period occurs. Voice detection runs on this Mac. If voice analysis is unavailable, fresh audio levels detect silence; missing audio never counts as silence.", "Si la voz vuelve, la cuenta regresiva se cancela. Seguir grabando descarta el aviso hasta que la voz vuelva y ocurra otro periodo de silencio. La detección de voz se ejecuta en este Mac. Si el análisis de voz no está disponible, los niveles de audio recientes detectan el silencio; la falta de audio nunca cuenta como silencio."))
+                Text(copy("Speech resuming cancels the countdown. Voice detection runs on this Mac.", "Si la voz vuelve, la cuenta regresiva se cancela. La detección de voz se ejecuta en este Mac."))
-                Label(copy("Audio is automatically removed once your transcript is saved and synced — transcripts and notes are kept permanently",
-                           "El audio se elimina automáticamente al guardarse y sincronizarse la transcripción — tus transcripciones y notas se conservan permanentemente"),
-                      systemImage: "checkmark.shield")
-                Label(copy("Ready-to-open .md transcripts are automatically saved in \(AppPaths.transcriptsDir.path)",
-                           "Los archivos .md listos para abrir se guardan automáticamente en \(AppPaths.transcriptsDir.path)"),
-                      systemImage: "doc.text")
+                Text(copy("Audio is deleted once its transcript is saved and synced. Transcripts and notes are kept.",
+                          "El audio se elimina cuando su transcripción se guarda y sincroniza. Las transcripciones y las notas se conservan."))
-                Label(copy("Each recording is filed under its project, e.g. Recordings/Accurate",
-                           "Cada grabación se archiva en su proyecto, p. ej. Recordings/Accurate"),
-                      systemImage: "folder")
-                Label(copy("New recordings are named after their transcript and participants",
-                           "Las grabaciones nuevas se nombran según su transcripción y participantes"),
-                      systemImage: "text.badge.checkmark")
-                Text(copy("Recordings made before this feature keep their calendar title. Renaming sends each stored transcript to your configured AI provider, so it only runs when you ask for it.", "Las grabaciones hechas antes de esta función conservan su título del calendario. Renombrar envía cada transcripción guardada a tu proveedor de IA configurado, así que solo se ejecuta cuando tú lo pides."))
+                Text(copy("Renaming sends each transcript to your AI provider.", "Renombrar envía cada transcripción a tu proveedor de IA."))
```

#### `Sources/HallE/Settings/SettingsNavigation.swift`

```diff
-                "Your Imba-Context account keeps its own calendar on that service: meeting titles and times, project names, and transcript text you copy into a meeting. Every device signed in to the account can read it",
-                "Tu cuenta de Imba-Context guarda su propio calendario en ese servicio: títulos y horas de las reuniones, nombres de proyecto y el texto de transcripción que copies a una reunión. Todos los dispositivos con la sesión iniciada pueden leerlo"),
+                "Your Imba-Context account stores meeting titles and times, project names, and any transcript text you copy into a meeting. Every device signed in to the account can read it",
+                "Tu cuenta de Imba-Context guarda títulos y horas de reuniones, nombres de proyecto y el texto de transcripción que copies a una reunión. Todos los dispositivos con la sesión iniciada pueden leerlo"),
-                "This Mac sends the account no audio. Audio reaches that service from a phone, which uploads a recording for it to transcribe",
-                "Este Mac no envía audio a la cuenta. El audio llega a ese servicio desde un teléfono, que sube una grabación para que la transcriba"),
+                "This Mac sends the account no audio; a phone signed in to it can upload recordings to be transcribed",
+                "Este Mac no envía audio a la cuenta; un teléfono con la sesión iniciada sí puede subir grabaciones para transcribirlas"),
```

#### `Sources/HallE/Settings/SettingsView.swift`

```diff
-                    Label(copy("Check for updates", "Buscar actualizaciones"), systemImage: "arrow.down.circle")
-                    Label(copy("Imba-Context on GitHub", "Imba-Context en GitHub"), systemImage: "star")
-                    Label(copy("Support Imba-Context", "Apoya Imba-Context"), systemImage: "cup.and.saucer")
+                Link(copy("Check for updates", "Buscar actualizaciones"), destination: CommunityLinks.latestRelease)
+                Link(copy("Imba-Context on GitHub", "Imba-Context en GitHub"), destination: CommunityLinks.github)
+                Link(copy("Support Imba-Context", "Apoya Imba-Context"), destination: CommunityLinks.support)
```

#### `Sources/HallE/Settings/TranscriptionSettingsView.swift`

```diff
-            Section(copy("Your meetings, on your Mac", "Tus reuniones, en tu Mac")) {
-                Text(copy("Recording, notes, and supported on-device transcription need no account or API key. Cloud transcription is optional and uses your own provider account with your permission.", "Las grabaciones, las notas y la transcripción local compatible no necesitan cuenta ni clave API. La transcripción en la nube es opcional y usa tu propia cuenta, con tu autorización."))
-                Text(copy("Local speech requires macOS permission and an available language model. If it is unavailable, you can keep recording and transcribe later, or connect a cloud provider.", "La transcripción local requiere permiso de macOS y un modelo de idioma disponible. Si no está disponible, puedes grabar y transcribir después, o conectar un proveedor en la nube."))
-                         ? copy("When Automatic is selected below, finished recordings transcribe automatically with your Imba-Context account (ElevenLabs Scribe v2) and sync across your Mac and phone with no extra setup. Turn this off or pick On this Mac to stay local.",
-                                "Cuando eliges Automático abajo, las grabaciones terminadas se transcriben automáticamente con tu cuenta Imba-Context (ElevenLabs Scribe v2) y se sincronizan entre tu Mac y tu teléfono sin configurar claves. Desactívalo o elige En este Mac para quedarte en local.")
-                         : copy("Your connected Imba-Context service currently runs in library-only mode (no cloud audio uploads). Imba-Context will use Apple Speech on this Mac or any optional API key below.",
-                                "Tu servicio de Imba-Context funciona actualmente en modo solo biblioteca (sin subida de audio a la nube). Imba-Context usará Apple Speech en este Mac o una clave API opcional abajo."))
+                         ? copy("When Automatic is selected below, finished recordings are uploaded to your Imba-Context account and transcribed by ElevenLabs, and the transcript syncs to your phone. Turn this off, or pick On this Mac, to keep transcription here.",
+                                "Cuando eliges Automático abajo, las grabaciones terminadas se envían a tu cuenta Imba-Context y las transcribe ElevenLabs, y la transcripción se sincroniza con tu teléfono. Desactívalo, o elige En este Mac, para transcribir aquí.")
+                         : copy("Cloud transcription isn’t available on your account. Imba-Context will use Apple Speech on this Mac, or an API key below.",
+                                "La transcripción en la nube no está disponible en tu cuenta. Imba-Context usará Apple Speech en este Mac o una clave API de abajo."))
-                Text(copy("Automatic uses a connected, authorized cloud provider when available; otherwise it uses Apple Speech on this Mac. Select On this Mac to keep new transcription local even when you have connected a cloud account. Existing remote jobs keep their original provider.", "Automático usa un proveedor en la nube conectado y autorizado cuando está disponible; en caso contrario, usa Apple Speech en este Mac. Elige En este Mac para mantener las nuevas transcripciones locales aunque tengas una cuenta conectada. Los trabajos remotos existentes conservan su proveedor."))
+                Text(copy("Automatic uses a connected cloud provider when one is available, otherwise Apple Speech on this Mac. On this Mac keeps new transcription here.", "Automático usa un proveedor en la nube conectado cuando hay uno disponible; si no, Apple Speech en este Mac. En este Mac mantiene aquí las nuevas transcripciones."))
-                Toggle(copy("Durable capture pipeline (review draft before finalizing .md)",
-                            "Pipeline durable de captura (revisar borrador antes de finalizar .md)"),
+                Toggle(copy("Review notes before saving them",
+                            "Revisar las notas antes de guardarlas"),
-                Text(copy("Preserves transcripts on AI failure (MD pending) and waits for your review before writing final Markdown.",
-                          "Conserva las transcripciones si falla la IA (MD pendiente) y espera tu revisión antes de escribir el Markdown final."))
+                Text(copy("Keeps the transcript if the summary fails, and waits for your review before saving the note.",
+                          "Conserva la transcripción si falla el resumen y espera tu revisión antes de guardar la nota."))
-            Section(copy("ElevenLabs Scribe v2 · recommended for Chilean Spanish", "ElevenLabs Scribe v2 · recomendado para español chileno")) {
+            Section("ElevenLabs") {
-                        .help(copy("Paste your copied ElevenLabs key, then choose Save & test.", "Pega la clave de ElevenLabs que copiaste y elige Guardar y probar."))
-                Text(elevenLabsVerified ? copy("Saved key accepted by ElevenLabs.", "ElevenLabs aceptó la clave guardada.") : copy("Paste your key and choose Save & test. Scoped STT-only keys are supported.", "Pega tu clave y elige Guardar y probar. Se admiten claves con solo permiso STT."))
-            Section(copy("Deepgram · optional", "Deepgram · opcional")) {
+            Section("Deepgram") {
-                        .help(copy("Paste your copied Deepgram key, then choose Save & test.", "Pega la clave de Deepgram que copiaste y elige Guardar y probar."))
-                Text(deepgramVerified ? copy("Saved key accepted by Deepgram.", "Deepgram aceptó la clave guardada.") : copy("Paste your key and choose Save & test. Existing keys can be tested above.", "Pega tu clave y elige Guardar y probar. Las claves existentes se pueden probar arriba."))
-                            ready: copy("ElevenLabs key checked and authorized", "Clave de ElevenLabs verificada y autorizada"),
-                            pending: copy("ElevenLabs needs a checked key and audio permission", "ElevenLabs necesita una clave verificada y permiso de audio"))
-            Section(copy("Speechmatics · optional provider or backup", "Speechmatics · proveedor opcional o respaldo")) {
+            Section("Speechmatics") {
-                        .help(copy("Choose a region, paste your Speechmatics key, then choose Save & test.", "Elige una región, pega tu clave de Speechmatics y elige Guardar y probar."))
-            Section(copy("Setup checklist", "Lista de configuración")) {
-                            ready: copy("ElevenLabs key checked and authorized", "Clave de ElevenLabs verificada y autorizada"),
-                            pending: copy("ElevenLabs needs a checked key and audio permission", "ElevenLabs necesita una clave verificada y permiso de audio"))
-                            ready: copy("Deepgram key checked and authorized", "Clave de Deepgram verificada y autorizada"),
-                            pending: copy("Deepgram needs a checked key and audio permission", "Deepgram necesita una clave verificada y permiso de audio"))
-                            ready: copy("Speechmatics key checked and authorized", "Clave de Speechmatics verificada y autorizada"),
-                            pending: copy("Speechmatics needs a checked key, region, training setting, and audio permission", "Speechmatics necesita una clave verificada, región, ajuste de entrenamiento y permiso de audio"))
-                Text(copy("For cloud transcription, one provider is enough. Save & test checks authentication without uploading audio or creating a paid job. It does not verify your balance or guarantee access to every transcription model. On this Mac keeps new transcription local.", "Para la transcripción en la nube basta con un proveedor. Guardar y probar verifica la autenticación sin subir audio ni crear un trabajo pagado. No verifica tu saldo ni garantiza acceso a todos los modelos de transcripción. En este Mac mantiene locales las nuevas transcripciones."))
-                Text(copy("Next: finish setup and make a short recording to confirm end-to-end transcription and provider credit. You can change keys anytime in Settings → Transcription.", "Siguiente: termina la configuración y haz una grabación corta para confirmar la transcripción completa y el crédito del proveedor. Puedes cambiar las claves cuando quieras en Ajustes → Transcripción."))
+                Text(copy("One provider is enough. Save & test checks the key without uploading audio or creating a paid job.", "Basta con un proveedor. Guardar y probar verifica la clave sin subir audio ni crear un trabajo pagado."))
-            Section(copy("Spending guard · both providers", "Límite de gasto · ambos proveedores")) {
+            Section(copy("Monthly spending limit", "Límite mensual de gasto")) {
-                    Text(copy("Cloud transcription monthly guard", "Límite mensual de transcripción en la nube"))
+                    Text(copy("Limit", "Límite"))
-                Text(copy("Shared by Deepgram and Speechmatics. Completed, in-flight, and ambiguous requests count toward the guard.", "Compartido por Deepgram y Speechmatics. Las solicitudes completadas, en curso y ambiguas cuentan para el límite."))
+                Text(copy("Shared by Deepgram and Speechmatics. It is an estimate, not your provider balance: prices and credits depend on your own account.", "Compartido por Deepgram y Speechmatics. Es una estimación, no el saldo de tu proveedor: los precios y los créditos dependen de tu propia cuenta."))
-                Text(copy("This is an estimated local spending guard, not your provider balance. Trial credits, prices, and limits depend on your account. Failed recordings remain available to retry.", "Es un límite de gasto local estimado, no el saldo de tu proveedor. Los créditos de prueba, los precios y los límites dependen de tu cuenta. Las grabaciones fallidas quedan disponibles para reintentar."))
+                Link(copy("Deepgram pricing", "Precios de Deepgram"), destination: URL(string: "https://deepgram.com/pricing")!)
+                Link(copy("Speechmatics pricing", "Precios de Speechmatics"), destination: URL(string: "https://www.speechmatics.com/pricing")!)
+                Text(copy("Your keys are stored in the macOS Keychain. Imba-Context includes no keys or credits of its own.", "Tus claves se guardan en el Llavero de macOS. Imba-Context no incluye claves ni créditos propios."))
-                Link(copy("Deepgram trial & pricing", "Deepgram: prueba y precios"), destination: URL(string: "https://deepgram.com/pricing")!)
-                Link(copy("Speechmatics trial & pricing", "Speechmatics: prueba y precios"), destination: URL(string: "https://www.speechmatics.com/pricing")!)
-                Label(copy("Your keys are stored in macOS Keychain. No developer keys or shared credits are included.", "Tus claves se guardan en el Llavero de macOS. No se incluyen claves del desarrollador ni créditos compartidos."), systemImage: "lock.shield")
-            Section(copy("Transcript enrichment", "Enriquecimiento de transcripciones")) {
-                Text(copy("Raw transcripts stay local. Summary, decisions, action items, and follow-ups are generated only when AI and cloud transcript processing are enabled in Settings → Transcription & AI → AI.", "Las transcripciones sin procesar permanecen locales. El resumen, las decisiones, las tareas y los seguimientos se generan solo cuando la IA y el procesamiento de transcripciones en la nube están activados en Ajustes → Transcripción e IA → IA."))
+            Section(copy("Summaries", "Resúmenes")) {
+                Text(copy("Summaries, decisions and follow-ups are written only when you turn on both AI features and cloud transcript processing under Transcription & AI → AI. Until then no transcript reaches an AI provider.", "Los resúmenes, las decisiones y los seguimientos se escriben solo cuando activas las funciones de IA y el procesamiento de transcripciones en la nube en Transcripción e IA → IA. Hasta entonces ninguna transcripción llega a un proveedor de IA."))
-                Text(copy("macOS may offer the language in Keyboard → Dictation. Return here after enabling or downloading it and check again. Availability depends on your Mac and language; no unrelated language will be substituted.", "macOS puede ofrecer el idioma en Teclado → Dictado. Vuelve después de activarlo o descargarlo y revisa de nuevo. La disponibilidad depende del Mac y del idioma; no se sustituirá por un idioma diferente."))
+                Text(copy("macOS may offer the language in Keyboard → Dictation. Return here after enabling or downloading it and check again.", "macOS puede ofrecer el idioma en Teclado → Dictado. Vuelve después de activarlo o descargarlo y revisa de nuevo."))
-            Text(copy("Audio stays on this Mac. Local transcripts do not identify individual speakers. Cloud providers can add anonymous speaker labels when connected and authorized.", "El audio permanece en este Mac. Las transcripciones locales no identifican hablantes individuales. Los proveedores en la nube pueden agregar etiquetas anónimas de hablantes si los conectas y autorizas."))
+            Text(copy("Audio stays on this Mac, and the transcript does not identify individual speakers.", "El audio permanece en este Mac y la transcripción no identifica hablantes individuales."))
-            Text(copy("Already have an account? Use a key from your own account.", "¿Ya tienes una cuenta? Usa una clave de tu propia cuenta."))
```

#### `Sources/HallE/Shared/SharedMeetingCoordinator.swift`

```diff
-            default: return "The shared meeting service could not complete this action (\(code))."
+            default: return "Imba-Context couldn’t complete this action (\(code))."
-        case .lostLease: return "Recording stopped because this Mac could not renew its shared-session permission."
-        case .credentialsLoading: return "Imba-Context is still checking this Mac's saved shared-device link. Retry after that check finishes."
-        case .credentialsUnavailable: return "Imba-Context could not verify this Mac's saved shared-device link. Retry the Keychain check before pairing or recording."
-        case .invalidStoredCredentials: return "The saved shared-device link is unreadable. It was kept unchanged; retry the Keychain check or contact support."
+        case .lostLease: return "Recording stopped because this Mac lost its turn to record this meeting."
+        case .credentialsLoading: return "Imba-Context is still checking this Mac's pairing. Try again when that finishes."
+        case .credentialsUnavailable: return "Imba-Context couldn't read this Mac's pairing. Try again before pairing or recording."
+        case .invalidStoredCredentials: return "This Mac's pairing can't be read. Nothing was changed — try again, or contact support."
-            statusMessage = "Devices linked. Shared meeting details are encrypted; audio stays on the device that records it."
+            statusMessage = "Devices linked."
-            statusMessage = "Recording on this Mac. Audio stays here; the linked devices can see the recording status."
+            statusMessage = "Recording on this Mac. Audio stays here."
```

#### `Sources/HallE/Shared/SharedMeetingsView.swift`

```diff
-                Text(PublicUICopy.text("Pair Imba-Context on trusted devices to coordinate meetings. Selected titles, projects, optional links and times are encrypted and sent to the coordinator; device and recording-segment status is visible there. Audio stays on the device that records it.",
-                                       "Vincula Imba-Context en dispositivos de confianza para coordinar reuniones. Los títulos, proyectos, enlaces opcionales y horarios seleccionados se cifran y se envían al coordinador; ahí se ve el estado de los dispositivos y de los segmentos de grabación. El audio permanece en el dispositivo que lo graba."))
+                Text(PublicUICopy.text("Pair Imba-Context on devices you trust. The meeting titles, projects, links and times you select are sent encrypted, and paired devices can see which one is recording; audio stays on the device that records it.",
+                                       "Vincula Imba-Context en dispositivos de confianza. Los títulos, proyectos, enlaces y horarios de reunión que elijas se envían cifrados, y los dispositivos vinculados pueden ver cuál está grabando; el audio permanece en el dispositivo que lo graba."))
-                    ProgressView(PublicUICopy.text("Checking for a saved device link…", "Buscando un vínculo de dispositivo guardado…"))
+                    ProgressView(PublicUICopy.text("Checking this Mac’s pairing…", "Revisando el vínculo de este Mac…"))
-                        Label(PublicUICopy.text("Could not check this Mac’s saved device link.",
-                                                "No se pudo revisar el vínculo de dispositivo guardado en este Mac."), systemImage: "exclamationmark.triangle.fill")
+                        Label(PublicUICopy.text("Couldn’t read this Mac’s pairing.",
+                                                "No se pudo leer el vínculo de este Mac."), systemImage: "exclamationmark.triangle.fill")
-                        Button(PublicUICopy.text("Retry Keychain check",
-                                                 "Reintentar revisión del Llavero")) { Task { await coordinator.retryCredentialLoad() } }
+                        Button(PublicUICopy.text("Try again", "Reintentar")) { Task { await coordinator.retryCredentialLoad() } }
-                                                    : PublicUICopy.text("Create workspace & invitation", "Crear espacio de trabajo e invitación")) {
+                                                    : PublicUICopy.text("Create invitation", "Crear invitación")) {
-                    Text(PublicUICopy.text("Waiting for the saved-device check to finish…",
-                                           "Esperando a que termine la revisión del dispositivo guardado…")).foregroundStyle(.secondary)
+                    Text(PublicUICopy.text("Checking this Mac’s pairing…",
+                                           "Revisando el vínculo de este Mac…")).foregroundStyle(.secondary)
-                    Text(PublicUICopy.text("Linked-device details are unavailable until Keychain access is restored.",
-                                           "Los detalles de los dispositivos vinculados no están disponibles hasta restablecer el acceso al Llavero.")).foregroundStyle(.secondary)
+                    Text(PublicUICopy.text("Linked devices are unavailable until this Mac’s pairing can be read.",
+                                           "Los dispositivos vinculados no están disponibles hasta poder leer el vínculo de este Mac.")).foregroundStyle(.secondary)
-                    Text(PublicUICopy.text("Waiting for the saved-device check to finish…",
-                                           "Esperando a que termine la revisión del dispositivo guardado…")).foregroundStyle(.secondary)
+                    Text(PublicUICopy.text("Checking this Mac’s pairing…",
+                                           "Revisando el vínculo de este Mac…")).foregroundStyle(.secondary)
-                    Text(PublicUICopy.text("Shared meetings are unavailable until Keychain access is restored.",
-                                           "Las reuniones compartidas no están disponibles hasta restablecer el acceso al Llavero.")).foregroundStyle(.secondary)
+                    Text(PublicUICopy.text("Shared meetings are unavailable until this Mac’s pairing can be read.",
+                                           "Las reuniones compartidas no están disponibles hasta poder leer el vínculo de este Mac.")).foregroundStyle(.secondary)
-                Text(PublicUICopy.text("Only meeting details and recording-segment status are shared. Full audio stays on the device that captured it.",
-                                       "Solo se comparten los detalles de la reunión y el estado de los segmentos de grabación. El audio completo permanece en el dispositivo que lo capturó."))
-                Section(PublicUICopy.text("Status", "Estado")) { Label(status, systemImage: "checkmark.circle").foregroundStyle(.secondary) }
-            Text(PublicUICopy.text("The meeting will be shared as metadata only. Start recording separately on the device that should capture its local microphone.",
-                                   "La reunión se compartirá solo como metadatos. Inicia la grabación por separado en el dispositivo que debe capturar su micrófono local."))
+            Text(PublicUICopy.text("Only the meeting’s details are shared, never audio. Start recording on the device that should capture it.",
+                                   "Solo se comparten los detalles de la reunión, nunca el audio. Inicia la grabación en el dispositivo que deba capturarla."))
```

#### `Sources/HallE/Support/DistributionCapabilities.swift`

```diff
-        PublicUICopy.text("Device pairing and shared meetings are turned off in this staging build because they use the production pairing service.",
-                          "La vinculación de dispositivos y las reuniones compartidas están desactivadas en esta versión de staging porque usan el servicio de vinculación de producción.")
+        PublicUICopy.text("Device pairing and shared meetings are turned off in this staging build.",
+                          "La vinculación de dispositivos y las reuniones compartidas están desactivadas en esta versión de staging.")
```

#### `Sources/HallE/Support/Localization.swift`

```diff
-        let locale = code == "system" ? Locale.autoupdatingCurrent : Locale(identifier: code)
```

#### `Sources/HallE/Transcription/DeepgramCreditMonitor.swift`

```diff
-                "The monthly spend guard was reached. Raise it in Settings → Transcription to continue.",
+                "The monthly spending limit was reached. Raise it in Settings → Transcription to continue.",
-                         detail: "Projected $\(String(format: "%.2f", projected)) would pass the $\(String(format: "%.2f", limit)) monthly guard. Raise it in Settings → Transcription to continue.")
+                         detail: "$\(String(format: "%.2f", projected)) would pass your $\(String(format: "%.2f", limit)) monthly limit. Raise it in Settings → Transcription to continue.")
```

#### `Sources/HallE/Transcription/MeetingTranscriptionAction.swift`

```diff
-            PublicUICopy.text("Review the uncertain provider submission in Transcript before retrying.",
-                              "Revisa el envío pendiente de confirmar en Transcripción antes de reintentarlo.")
+            PublicUICopy.text("Check whether the last upload went through before retrying.",
+                              "Revisa si el último envío se completó antes de reintentar.")
```

#### `Sources/HallE/Transcription/TranscriptShareActions.swift`

```diff
-                : PublicUICopy.text("Copy transcript as Markdown", "Copiar la transcripción como Markdown"))
-            .help(PublicUICopy.text("Copy the transcript as Markdown, ready to paste",
-                                    "Copia la transcripción como Markdown, lista para pegar"))
+                : PublicUICopy.text("Copy transcript", "Copiar transcripción"))
-                    Label(PublicUICopy.text("Open .md", "Abrir .md"), systemImage: "doc.text")
+                    Label(PublicUICopy.text("Open transcript", "Abrir transcripción"), systemImage: "doc.text")
-                .accessibilityLabel(PublicUICopy.text("Open Markdown file", "Abrir archivo .md"))
-                .help(PublicUICopy.text("Open the ready .md file on this Mac",
-                                        "Abrir el archivo .md listo en este Mac"))
+                .accessibilityLabel(PublicUICopy.text("Open transcript", "Abrir transcripción"))
-                .accessibilityLabel(PublicUICopy.text("Reveal .md in Finder", "Mostrar .md en Finder"))
-                .help(PublicUICopy.text("Reveal .md in Finder", "Mostrar .md en Finder"))
+                .accessibilityLabel(PublicUICopy.text("Show in Finder", "Mostrar en Finder"))
+                .help(PublicUICopy.text("Show in Finder", "Mostrar en Finder"))
-                .accessibilityLabel(PublicUICopy.text("Download as Markdown", "Descargar .md"))
-                .help(PublicUICopy.text("Download as a .md file", "Descargar como archivo .md"))
+                .accessibilityLabel(PublicUICopy.text("Download transcript", "Descargar transcripción"))
+                .help(PublicUICopy.text("Download transcript", "Descargar transcripción"))
-            failure = PublicUICopy.text("Could not open the Markdown file.", "No se pudo abrir el archivo .md.")
+            failure = PublicUICopy.text("Could not open the transcript.", "No se pudo abrir la transcripción.")
-            failure = PublicUICopy.text("Could not locate the Markdown file.", "No se pudo encontrar el archivo .md.")
+            failure = PublicUICopy.text("Could not find the transcript.", "No se pudo encontrar la transcripción.")
```

#### `Sources/HallE/Transcription/TranscriptionEngineResolver.swift`

```diff
-        case .auto: PublicUICopy.text("Automatic (local or connected cloud)", "Automático (local o nube conectada)")
-        case .elevenlabs: "ElevenLabs Scribe v2"
-        case .deepgram: "Deepgram Nova-3"
-        case .speechmatics: "Speechmatics Melia 1 (fallback)"
-        case .sfSpeech: PublicUICopy.text("On this Mac (Apple Speech)", "En este Mac (Apple Speech)")
+        case .auto: PublicUICopy.text("Automatic", "Automático")
+        case .elevenlabs: "ElevenLabs"
+        case .deepgram: "Deepgram"
+        case .speechmatics: "Speechmatics"
+        case .sfSpeech: PublicUICopy.text("On this Mac", "En este Mac")
-        case .auto: PublicUICopy.text("Automatic (Mac language for local speech)", "Automático (idioma del Mac para voz local)")
+        case .auto: PublicUICopy.text("Automatic (your Mac’s language)", "Automático (el idioma de tu Mac)")
-        case .accountCloud: PublicUICopy.text("Imba-Context Account Cloud", "Nube de cuenta Imba-Context")
-        case .elevenlabs: "ElevenLabs Scribe v2"
-        case .deepgram: "Deepgram Nova-3"
-        case .speechmatics: "Speechmatics Melia 1"
-        case .sfSpeech: PublicUICopy.text("On this Mac (Apple Speech)", "En este Mac (Apple Speech)")
+        case .accountCloud: PublicUICopy.text("your Imba-Context account", "tu cuenta Imba-Context")
+        case .elevenlabs: "ElevenLabs"
+        case .deepgram: "Deepgram"
+        case .speechmatics: "Speechmatics"
+        case .sfSpeech: PublicUICopy.text("this Mac", "este Mac")
```

#### `Sources/HallE/Workspace/ContextReviewSheet.swift`

```diff
-                Image(systemName: "sparkles")
-                Text(PublicUICopy.text("New project detected: \(suggested)", "Posible proyecto nuevo: \(suggested)"))
+                Text(PublicUICopy.text("Possible new project: \(suggested)", "Posible proyecto nuevo: \(suggested)"))
-                    Image(systemName: "tray.and.arrow.down")
-                    Text(PublicUICopy.text("Confirm project context", "Confirmar contexto del proyecto"))
+                    Text(PublicUICopy.text("Confirm the project", "Confirmar el proyecto"))
-                            Text("\(Int(round(segment.confidence * 100)))%")
-                            Button(PublicUICopy.text("Assign & Learn", "Asignar y aprender")) {
+                            Button(PublicUICopy.text("Assign", "Asignar")) {
-                    PublicUICopy.text("Markdown pending · transcript preserved",
-                                      "Markdown pendiente · transcripción conservada"),
+                    PublicUICopy.text("Summary failed — transcript saved.",
+                                      "El resumen falló — transcripción guardada."),
-                HalleStatusBadge(text: "MD_PENDING", tone: .warning)
-                "AI synthesis did not complete. Your transcript is safely saved on disk; retry AI or review and finalize the transcript-only Markdown.",
-                "La síntesis con IA no se completó. Tu transcripción está a salvo en disco; reintenta con IA o revisa y finaliza el Markdown solo con la transcripción."
-                Button(PublicUICopy.text("Retry AI summary", "Reintentar resumen con IA")) {
+                Button(PublicUICopy.text("Retry summary", "Reintentar resumen")) {
-                Button(PublicUICopy.text("Approve & finalize without AI", "Aprobar y finalizar sin IA")) {
+                Button(PublicUICopy.text("Save without summary", "Guardar sin resumen")) {
-                    PublicUICopy.text("Review before finalizing .md",
-                                      "Revisar antes de finalizar .md"),
-                    systemImage: "doc.text.magnifyingglass"
+                Text(PublicUICopy.text("Review the note", "Revisa la nota"))
-                       : PublicUICopy.text("Inspect / edit draft", "Ver / editar borrador")) {
+                       : PublicUICopy.text("Edit draft", "Editar borrador")) {
-                "The transcript is saved. Confirm this draft to write and index the final Markdown file.",
-                "La transcripción está guardada. Confirma este borrador para escribir e indexar el archivo Markdown final."
-                Button(PublicUICopy.text("Approve & finalize .md", "Aprobar y finalizar .md")) {
+                Button(PublicUICopy.text("Save note", "Guardar la nota")) {
-            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
-            Text(PublicUICopy.text("Markdown reviewed and finalized", "Markdown revisado y finalizado"))
```

#### `Sources/HallE/Workspace/DirectoryEditors.swift`

```diff
-            Text(PublicUICopy.text("Classification keywords, one per line", "Palabras clave de clasificación, una por línea")).font(.headline)
+            Text(PublicUICopy.text("Keywords, one per line", "Palabras clave, una por línea")).font(.headline)
-            Text(PublicUICopy.text("The identifier does not change when you rename the project.", "El identificador no cambia cuando renombras el proyecto.")).font(.caption).foregroundStyle(.secondary)
-            Section(PublicUICopy.text("Projects and classification signals", "Proyectos y señales de clasificación")) { ForEach(projects) { project in Toggle(project.name, isOn: Binding(get: { projectIDs.contains(project.id) }, set: { if $0 { projectIDs.insert(project.id) } else { projectIDs.remove(project.id) } })) } }
+            Section(PublicUICopy.text("Projects", "Proyectos")) { ForEach(projects) { project in Toggle(project.name, isOn: Binding(get: { projectIDs.contains(project.id) }, set: { if $0 { projectIDs.insert(project.id) } else { projectIDs.remove(project.id) } })) } }
```

#### `Sources/HallE/Workspace/MeetingProjectChooser.swift`

```diff
-                Text(PublicUICopy.text("Previously confirmed occurrences with the same title and calendar context: \(count).",
-                                       "Reuniones anteriores confirmadas con el mismo título y contexto de calendario: \(count)."))
+                Text(PublicUICopy.text("You chose it for \(count) earlier meeting(s) with this title.",
+                                       "Lo elegiste en \(count) reunión(es) anteriores con este título."))
-                Text(PublicUICopy.text("Local rule · " + reason, "Regla local · " + reason)).font(.caption)
+                // The engine's own reason ("title: Accurate (shared×2)") is
+                Text(PublicUICopy.text("It matches this project's keywords.",
+                                       "Coincide con las palabras clave de este proyecto.")).font(.caption)
```

#### `Sources/HallE/Workspace/ProjectDetailTabs.swift`

```diff
+    /// A health badge is for a state that asks for a decision. "On track" and
+        case "on-track", "on track", "unknown", "": false
```

#### `Sources/HallE/Workspace/ProjectDetailView.swift`

```diff
-                            Label("PROJECT.md", systemImage: "doc.richtext")
+                            Label(PublicUICopy.text("Project file", "Archivo del proyecto"), systemImage: "doc.richtext")
-                            Label("CONTEXT.md", systemImage: "doc.text")
+                            Label(PublicUICopy.text("Project file", "Archivo del proyecto"), systemImage: "doc.text")
-                LabeledContent(PublicUICopy.text("Identifier", "Identificador"), value: project.id)
-                Text(PublicUICopy.text("The identifier does not change when you rename the project.",
-                                       "El identificador no cambia cuando renombras el proyecto."))
```

#### `Sources/HallE/Workspace/ProjectIntelligenceViews.swift`

```diff
-                    MetricPill(value: "\(meetingIndex.count(for: project))",
-                               label: PublicUICopy.text("meetings", "reuniones"))
-                    MetricPill(value: "\(openActions.count)",
-                               label: PublicUICopy.text("open follow-ups", "seguimientos abiertos"))
-                    MetricPill(value: "\(notes.count)", label: PublicUICopy.text("notes", "notas"))
-                    MetricPill(value: "\(model.sources(for: project).count)",
-                               label: PublicUICopy.text("sources", "fuentes"))
-                                Text(PublicUICopy.text("Assistant confidence: ", "Confianza del asistente: ")
-                            Image(systemName: "wand.and.stars").font(.title2).foregroundStyle(Color.accentColor)
-                                Text(PublicUICopy.text("No project brief yet", "Aún no hay resumen del proyecto")).font(.headline)
-                                Text(PublicUICopy.text("Refresh to build a cited status from linked project data.",
-                                                       "Actualiza para generar un estado con citas a partir de los datos del proyecto."))
+                    Text(PublicUICopy.text("No brief yet", "Aún sin resumen")).foregroundStyle(.secondary)
-                    dashboardSection(PublicUICopy.text("Next meeting", "Próxima reunión"), symbol: "calendar.badge.clock") {
+                    dashboardSection(PublicUICopy.text("Next meeting", "Próxima reunión")) {
-                    dashboardSection(PublicUICopy.text("Blockers and risks", "Bloqueos y riesgos"), symbol: "exclamationmark.triangle") {
+                    dashboardSection(PublicUICopy.text("Blockers and risks", "Bloqueos y riesgos")) {
-                    dashboardSection(PublicUICopy.text("Next steps", "Próximos pasos"), symbol: "arrow.forward.circle") {
+                    dashboardSection(PublicUICopy.text("Next steps", "Próximos pasos")) {
-                                     empty: PublicUICopy.text("No generated next steps", "Sin próximos pasos generados"))
+                                     empty: PublicUICopy.text("No next steps", "Sin próximos pasos"))
-                    dashboardSection(PublicUICopy.text("Suggested agenda", "Agenda sugerida"), symbol: "list.bullet.clipboard") {
+                    dashboardSection(PublicUICopy.text("Suggested agenda", "Agenda sugerida")) {
-                                     empty: PublicUICopy.text("No generated agenda", "Sin agenda generada"))
+                                     empty: PublicUICopy.text("No agenda", "Sin agenda"))
-                dashboardSection(PublicUICopy.text("Activity", "Actividad"), symbol: "clock.arrow.circlepath") {
+                dashboardSection(PublicUICopy.text("Activity", "Actividad")) {
-                        Text(PublicUICopy.text("No indexed activity", "Sin actividad indexada")).foregroundStyle(.secondary)
+                        Text(PublicUICopy.text("No activity", "Sin actividad")).foregroundStyle(.secondary)
-        dashboardSection(PublicUICopy.text("Follow-ups", "Seguimientos"), symbol: "checklist") {
+        dashboardSection(PublicUICopy.text("Follow-ups", "Seguimientos")) {
-                Text(PublicUICopy.text("Follow-ups appear here when a project note contains a Imba-Context action block.",
-                                       "Los seguimientos aparecerán aquí cuando una nota del proyecto incluya acciones de Imba-Context."))
+                Text(PublicUICopy.text("Follow-ups from this project's notes appear here.",
+                                       "Aquí aparecen los seguimientos de las notas de este proyecto."))
-            ForEach(values, id: \.self) { Label($0, systemImage: "circle.fill").font(.callout) }
-                                            detail: PublicUICopy.text("Imba-Context answers from cited meetings, notes, Codex sessions, and imported conversations.",
-                                                                      "Imba-Context responde citando reuniones, notas, sesiones de Codex y conversaciones importadas."))
+                                            detail: PublicUICopy.text("Answers cite the meetings and notes in this project.",
+                                                                      "Las respuestas citan las reuniones y notas de este proyecto."))
-                    Label(PublicUICopy.text("Imported conversations and raw transcripts stay out of cloud prompts until enabled in AI settings.",
-                                            "Las conversaciones importadas y las transcripciones sin editar no se envían a la nube hasta que lo habilites en los ajustes de IA."),
+                    Label(PublicUICopy.text("Raw transcripts and imported chats aren’t sent to cloud AI until you allow it in AI settings.",
+                                            "Las transcripciones completas y los chats importados no se envían a la IA en la nube hasta que lo permitas en los ajustes de IA."),
-                Text(PublicUICopy.text("Every source stays with this project.",
-                                       "Cada fuente queda solo en este proyecto."))
-                    Image(systemName: "terminal")
-                    Text(PublicUICopy.text("Detected local tools (no auth files read): \(availableCLIs.joined(separator: ", "))",
-                                           "Herramientas locales detectadas (sin leer credenciales): \(availableCLIs.joined(separator: ", "))"))
-                Text(PublicUICopy.text("Codex session import is unavailable in the Mac App Store edition because it would read ~/.codex outside a user-selected folder. Import ChatGPT JSON or WhatsApp exports instead.",
-                                       "La importación de sesiones de Codex no está disponible en la edición de la Mac App Store porque leería ~/.codex fuera de una carpeta elegida por ti. Importa JSON de ChatGPT o exportaciones de WhatsApp."))
+                Text(PublicUICopy.text("Codex session import isn’t available in the App Store edition. Import ChatGPT or WhatsApp exports instead.",
+                                       "La importación de sesiones de Codex no está disponible en la edición de la App Store. Importa exportaciones de ChatGPT o WhatsApp."))
-                    Text(PublicUICopy.text("Choose what becomes context for \(project.name).",
-                                           "Elige qué será contexto de \(project.name).")).foregroundStyle(.secondary)
+                    Text(PublicUICopy.text("Choose which conversations to add to \(project.name).",
+                                           "Elige qué conversaciones agregar a \(project.name).")).foregroundStyle(.secondary)
```

#### `Sources/HallE/Workspace/ProjectSyncStatusView.swift`

```diff
-                Text(Self.label("\(plan.unnamed.count) project(s) on the service have no name and were skipped.",
-                                "\(plan.unnamed.count) proyecto(s) del servicio no tienen nombre y se omitieron."))
+                Text(Self.label("\(plan.unnamed.count) project(s) in your account have no name and were skipped.",
+                                "\(plan.unnamed.count) proyecto(s) de tu cuenta no tienen nombre y se omitieron."))
-                                        : Self.label("Keep the server version", "Conservar la del servidor")) {
+                                        : Self.label("Keep the version in my account", "Conservar la versión de mi cuenta")) {
-            return Self.label("“\(name)” was refused by the account service.",
-                              "El servicio de cuentas rechazó «\(name)».")
+            return Self.label("Your account refused “\(name)”.",
+                              "Tu cuenta rechazó «\(name)».")
```

#### `Sources/HallE/Workspace/WorkspaceDetailViews.swift`

```diff
-    private func stateLabel(now: Date) -> String { event.startTs <= now && now < event.endTs ? L10n.text("agenda.now") : event.startTs > now ? L10n.text("agenda.next") : PublicUICopy.text("Ended", "Terminada") }
-            ? PublicUICopy.text("Ends \(relative)", "Termina \(relative)")
-            : PublicUICopy.text("Starts \(relative)", "Comienza \(relative)")
+            return PublicUICopy.text("Ends \(relative(event.endTs))", "Termina \(relative(event.endTs))")
+            return PublicUICopy.text("Starts \(relative(event.startTs))", "Comienza \(relative(event.startTs))")
+        return PublicUICopy.text("Ended \(relative(event.endTs))", "Terminada \(relative(event.endTs))")
-                inspectorSection(PublicUICopy.text("Project", "Proyecto"), symbol: "folder") {
+                inspectorSection(PublicUICopy.text("Project", "Proyecto")) {
-                    } else if let confidence = event.projectConfidence { Text(PublicUICopy.text("Classification confidence: \(confidence.formatted(.percent.precision(.fractionLength(0))))", "Confianza de la clasificación: \(confidence.formatted(.percent.precision(.fractionLength(0))))")).font(.caption).foregroundStyle(.secondary) }
-                    inspectorSection(PublicUICopy.text("Attendees", "Asistentes"), symbol: "person.2") {
+                    inspectorSection(PublicUICopy.text("Attendees", "Asistentes")) {
-                            : PublicUICopy.text("Recording", "Grabación"),
-                        symbol: session.isTextOnly ? "text.quote" : "waveform"
+                            : PublicUICopy.text("Recording", "Grabación")
-                inspectorSection(PublicUICopy.text("Open commitments", "Compromisos abiertos"), symbol: "checklist") {
-                    if related.isEmpty { Text(PublicUICopy.text("No indexed commitments", "No hay compromisos indexados")).foregroundStyle(.secondary) }
+                inspectorSection(PublicUICopy.text("Open commitments", "Compromisos abiertos")) {
+                    if related.isEmpty { Text(PublicUICopy.text("No open commitments", "Sin compromisos abiertos")).foregroundStyle(.secondary) }
-                    inspectorSection(PublicUICopy.text("Calendar context", "Contexto del calendario"), symbol: "text.alignleft") {
+                    inspectorSection(PublicUICopy.text("Description", "Descripción")) {
-            HStack { Image(systemName: "hand.raised.fill").font(.title).foregroundStyle(Color.accentColor); VStack(alignment: .leading) { Text(L10n.text("chatgpt.preview")).font(.title2.weight(.semibold)); Text(project.name).foregroundStyle(.secondary) }; Spacer() }
+            HStack { VStack(alignment: .leading) { Text(L10n.text("chatgpt.preview")).font(.title2.weight(.semibold)); Text(project.name).foregroundStyle(.secondary) }; Spacer() }
-                Label(L10n.text("chatgpt.rawOff"), systemImage: "lock.fill").foregroundStyle(.green)
-            // "completas" is what `chatgpt.rawOff` calls these one row above, so
+            // "completas" is the one Spanish word for these: the toggle and its
-                            Label(PublicUICopy.text("Open .md", "Abrir .md"), systemImage: "doc.text")
+                            Label(PublicUICopy.text("Open transcript", "Abrir transcripción"), systemImage: "doc.text")
-                        Button(PublicUICopy.text("Reveal .md", "Mostrar .md")) {
+                        Button(PublicUICopy.text("Show transcript in Finder", "Mostrar transcripción en Finder")) {
-                    Button(PublicUICopy.text("Reveal recording folder", "Mostrar la carpeta de la grabación")) {
+                    Button(PublicUICopy.text("Show recording folder", "Mostrar la carpeta de la grabación")) {
-                    ? PublicUICopy.text(" The service has no confirmed Mac delivery yet.", " El servicio aún no tiene confirmación de entrega en el Mac.") : ""
+                    ? PublicUICopy.text(" This transcript may not be saved on this Mac yet.", " Puede que esta transcripción todavía no esté guardada en este Mac.") : ""
```

#### `Sources/HallE/Workspace/WorkspaceRootView.swift`

```diff
-                    Text(PublicUICopy.text("Ready when you are", "Listo cuando tú quieras")).font(.title2.bold())
-                    Text(PublicUICopy.text("Start a recording from the toolbar. Connect a calendar later if you want your agenda and meeting reminders here.", "Inicia una grabación desde la barra superior. Conecta un calendario después si quieres ver tu agenda y recordatorios aquí."))
+                    Text(PublicUICopy.text("No meetings yet", "Aún no hay reuniones")).font(.title2.bold())
+                    Text(PublicUICopy.text("Connect a calendar to see your agenda and meeting reminders here.", "Conecta un calendario para ver tu agenda y tus recordatorios aquí."))
-                        Image(systemName: "folder.fill").font(.title3).foregroundStyle(Color.accentColor)
-                                    HalleStatusBadge(text: snapshot.health.replacingOccurrences(of: "-", with: " ").capitalized,
-                                Text(PublicUICopy.text("No generated brief yet", "Aún sin resumen generado"))
+                                Text(PublicUICopy.text("No brief yet", "Aún sin resumen"))
-                                Label(PublicUICopy.text("Follow-ups", "Seguimientos"), systemImage: "checklist")
+                // "Ready" on every finished recording says nothing; the three
-                                Text(person.emails.first ?? PublicUICopy.text("No email signals", "Sin señales de correo"))
+                                Text(person.emails.first ?? PublicUICopy.text("No email", "Sin correo"))
-                        .accessibilityHint(PublicUICopy.text("Shows their projects and signals",
-                                                             "Muestra sus proyectos y señales"))
+                        .accessibilityHint(PublicUICopy.text("Shows their projects and contact details",
+                                                             "Muestra sus proyectos y datos de contacto"))
-                Text(PublicUICopy.text("\(model.appState.vaultDocuments.count) notes indexed",
-                                       "\(model.appState.vaultDocuments.count) notas indexadas"))
-                Button(PublicUICopy.text("Rebuild index", "Reconstruir índice")) { rebuildIndex() }
+                Button(PublicUICopy.text("Search all notes again", "Volver a buscar en todas las notas")) { rebuildIndex() }
-                    .help(PublicUICopy.text("Read every Imba-Context note again and search once more",
-                                            "Vuelve a leer todas las notas de Imba-Context y busca de nuevo"))
```
