# Desktop LLM-UI-smell audit: Imba-Context macOS (`Sources/HallE`) and Windows (`windows/HallE.Windows`)

Read-only; nothing was written to either repository. Paths are relative to ``. Every quoted English macOS string has a Spanish twin on the same or next line (`PublicUICopy.text(en, es)` / `copy(en, es)`), so each copy fix needs both. Coverage was partial for many files; the ledger at the end says which, and findings are confirmed only where both the string and its modifier chain were printed.

## Headline

- **macOS ornament is nearly clean.** No `.shadow(`, no gradients, no `repeatForever`/`symbolEffect`/pulse anywhere in `Sources/HallE`. Only two materials exist (`Recording/AudioImportCenter.swift:248`, `Agenda/AccountTranscriptRemoval.swift:191`), both on transient overlays.
- **The macOS smells are mostly Smell 2 (context leakage) and Smell 7 (helper text repeating the control)**, plus a few perpetual badges and decorative symbols.
- **Windows has every container smell**: a three-card layout with bordered cards inside cards, a permanent "Windows Preview" badge, a tagline, a perpetual "Ready", and copy that narrates implementation guarantees.
- **Not smells, but Grafito conflicts**: the Windows dark-teal/mint palette and the macOS system-default look (listed separately at the end).

---

## macOS

### 1. Menu-bar popover (`Sources/HallE/MenuBar/PopoverRootView.swift`)

| # | Smell | Location | Exact text / chain | Why unmotivated | Fix |
|---|---|---|---|---|---|
| 1.1 | 3 Fake telemetry | `:61` (key `popover.synced`, `Resources/en.lproj/Localizable.strings:36`) | `"· " + "synced %@"` under the date, always shown when not syncing | Normal, perpetual state; the failure already has its own banner at `:396-405` and `SyncHealthButton` | Delete the line; keep the spinner while syncing and the error banner |
| 1.2 | 1 Furniture | `:356` | `Text(L10n.text("app.name")).font(.caption2).foregroundStyle(.tertiary)` → "Imba-Context" in the footer | App name stamped on its own popover | Delete |
| 1.3 | 7 Redundant | `:132-133` | Headline "Sign in to Imba-Context" directly above button "Sign in" | Heading repeats the button | Keep the button only |
| 1.4 | 4 Palette | `Recording/Screen/ScreenRecordingViews.swift:554-555` | `Label(ScreenRecordingCopy.recordingNow, systemImage: "rectangle.on.rectangle").foregroundStyle(.purple)` | Unprovoked purple for a recording state; second "recording" colour next to red | Use the recording red (or secondary text) |
| 1.5 | 2 Leakage | `ScreenRecordingViews.swift:48`, shown at `:576` | "Saved next to the meeting's audio. Never uploaded." beside the Record-screen menu | Storage and privacy guarantee attached to a button; the consent sheet already says it (`ScreenRecordingConsent.swift:60-65`) | Delete from the control row |
| 1.6 | 3 Badge | `Agenda/AgendaView.swift:145-146` | `HalleStatusBadge(text: active ? "Now" : "Next", tone: active ? .recording : .info)` in `MeetingHeroCard` | The hero card always shows one of the two, and `:148` already says "Ends …/Starts …" | Drop the badge; keep the relative-time line (optionally red only when active) |
| 1.7 | 5 Card | `AgendaView.swift:142` → `Workspace/HalleUI.swift:40-41` | `HalleCard`: `.background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))` + `.overlay(RoundedRectangle(...).stroke(.separator.opacity(0.55)))` | Fill plus stroke; Grafito asks for depth by tone, not borders | Remove the stroke in `HalleCard` (affects all call sites) |
| 1.8 | 1 Eyebrow (mild) | `AgendaView.swift:95` | `Text(text.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)` for "Upcoming", "Earlier today", "All-day", "Schedule" | Uppercase micro-headers (not mono) | Sentence case, `.caption` secondary |
| 1.9 | 6 Icon / 7 Copy | `AgendaView.swift:32-33` (`Localizable.strings:30-31`) | `HalleEmptyState(symbol: "sparkles", …)` with "Nothing scheduled" / "Enjoy the open time." | `sparkles` is decoration; the detail line is filler | Symbol `calendar`; drop the detail on today, or use "No meetings on this day." for all days |
| 1.10 | 6 Icon | `Agenda/EventRowView.swift:119` | `Label(location, systemImage: "mappin.and.ellipsis")` at `.caption2` | Borderline: the icon does mark "location" | Keep, or plain text |

Passes: red recording row (`:181-183`), orange sync-error banner (`:396-405`), "Tentative"/"Declined" badges (`EventRowView.swift:112-117`, exceptional states), `.monospacedDigit()` on times.

### 2. Status item and right-click menu (`MenuBar/StatusItemController.swift`, `MenuBar/MenuCopy.swift`)

No smell found in the copy: "Next meeting: …", "Stop recording", "Start recording…", "Record WhatsApp call…", "Open Workspace…", "Import audio files…", "Settings…", "Refresh", "Quit Imba-Context". The only animation hit is `popover.animates = false` (`StatusItemController.swift:34`). The menu-building code itself was extraction-only.

### 3. Onboarding (`Onboarding/OnboardingView.swift`)

| # | Smell | Location | Exact text / chain | Why | Fix |
|---|---|---|---|---|---|
| 3.1 | 2 Leakage | `:139` | "No OAuth or calendar permission is required to explore Imba-Context or take local notes. Sign in anytime to sync across devices." | "OAuth" is the developer's constraint | "You can record and take notes without an account." |
| 3.2 | 2 / 3 | `:142-144` | `statusRow(…, "Local notes ready (no account required)", "Local notes folder needs write permission")` | A green check for a state that is true by default (`localNotesWritable: true` at `:23`) | Show only the failure branch |
| 3.3 | 2 Leakage | `:213` | "Detected local tools (executable check only): \(…)" | Reassurance about how discovery is implemented | Delete from onboarding |
| 3.4 | 2 Leakage | `:205-208` | `Label("Apple Calendars", systemImage: "calendar")` + `Text("· \(calendarSource.state.uiLabel)")` (labels "Detected"/"Requires permission"/"Ready", `Discovery/LocalSourceDiscovery.swift:17-19`) | Passive discovery status on a step about transcription | Delete; the calendar section in Settings owns it |
| 3.5 | 7 Wall of helper text | `:190`, `:196`, `:220` | "Your existing provider choice is preserved. Local transcription is available from Settings → Transcription." / "Cloud transcription, calendars and reminders are all optional, and all in Settings: Transcription & AI, Account, and Reminders under General." / "Imba-Context needs your account to sync with your phone. You’ll sign in when Imba-Context opens." | Three caption paragraphs touring Settings on a two-step setup | Keep at most the last one |
| 3.6 | 7 Performative | `:154` | Title "Your Mac can transcribe this" | Slogan in place of a step name; the step label is already "Transcription" (`:45`) | "Transcription" or "Choose your meeting language" |
| 3.7 | 6 Decorative symbol | `:261` | `Image(systemName: symbol).font(.system(size: 32)).foregroundStyle(Color.accentColor)` above each step title (`"mic"`, `"text.bubble"`) | Hero icon with no function (`accessibilityHidden(true)`) | Remove; Grafito wordmark top-left instead |
| 3.8 | 8 Style | `:262` | `.font(.system(size: 29, weight: .semibold, design: .rounded))` | Only use of rounded design in the app; not the Grafito type | IBM Plex Sans title style |
| 3.9 | 5 Card | `:255-256` | `.padding(16)…​.background(Color.accentColor.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))` around "Try it before a meeting" | Tinted box around an optional test | Flat section with spacing, or a raised Grafito tone |
| 3.10 | 7 Redundant | `:51-52` + `:54` + `:56-63` | App icon + "Imba-Context" title, "1 of 2" counter, and a two-capsule progress bar with step names | Three position indicators for two steps | Keep one (the labelled capsules) |
| 3.11 | 7 Redundant | `:232` | "Speak for 8 seconds. This disposable sample stays on your Mac and is deleted after the check." | Second sentence is a privacy guarantee for a local mic test | "Speak for 8 seconds." |

Passes: `statusRow` for mic and speech permission (real, changing state), the "Tell participants before recording" lines.

### 4. Sign-in (`Agenda/AccountEntryView.swift`)

| # | Smell | Location | Exact text | Why | Fix |
|---|---|---|---|---|---|
| 4.1 | 2 Leakage | `:79` | "When signed in, finished recordings automatically upload to your Imba-Context account for cloud transcription and cross-device sync. You can switch to on-device Apple Speech or your own API keys anytime in Settings → Transcription." | Consequential, so keep it, but "on-device Apple Speech or your own API keys" is provider talk | "Signed in, finished recordings upload to your account to be transcribed. You can keep transcription on this Mac in Settings." |
| 4.2 | 6 Icon | `:75-76` | `Label("Sign in to Imba-Context", systemImage: "person.crop.circle").font(.title.bold())` | Decorative glyph on a title | Plain title or wordmark |
| — | Not user-facing | `:22`, `:160` | "Imba-Context Test · synthetic accounts only" (behind `DebugFixtures.accountFlow`); "Request one code per device. Open Imba-Context Staging Code.command on the Mac to read it." (behind `usesStagingMailbox`) | Debug/staging only | No action |

### 5. Workspace window

**Today** (`Workspace/WorkspaceRootView.swift`)

| # | Smell | Location | Exact text / chain | Why | Fix |
|---|---|---|---|---|---|
| 5.1 | 7 Performative | `:463` | `Text("Ready when you are").font(.title2.bold())` | Marketing greeting as empty state | "No meetings yet" or just the Start-recording action |
| 5.2 | 7 Redundant | `:464` | "Start a recording from the toolbar. Connect a calendar later if you want your agenda and meeting reminders here." | First sentence points at a button already on screen | Put a Start-recording button here; keep only the calendar sentence |
| 5.3 | 2 Leakage | `:905`, `:909`, `:911` | "\(n) notes indexed"; button "Rebuild index"; help "Read every Imba-Context note again and search once more" — a permanent search footer | Exposes the index as a user concept | Remove the footer; move "Rebuild index" to Settings |

**Meeting inspector** (`Workspace/WorkspaceDetailViews.swift`)

| # | Smell | Location | Exact text | Why | Fix |
|---|---|---|---|---|---|
| 5.4 | 2 / 3 | `:80` | "Classification confidence: \(…%)" | Classifier score shown as telemetry | Delete; show the suggestion row only when a decision is needed |
| 5.5 | 2 Leakage | `:143` | "No indexed commitments" | "indexed" is the database's word | "No open commitments", or hide the empty section |
| 5.6 | 2 Leakage | `:148` | Section "Calendar context" | "context" is pipeline vocabulary | "Description" |
| 5.7 | 3 Badge | `:30` | `HalleStatusBadge(text: stateLabel(…), tone: stateTone(…))` next to the relative time at `:32` | A state pill on every meeting; label values not printed (only "Ended" seen at `:37`) | Unverified in detail; likely collapse into the relative-time text |
| 5.8 | 3 Badge | `:124`, `:246`, and `WorkspaceRootView.swift:781` | `HalleStatusBadge(text: session.transcriptStatus.displayLabel, …)`; labels "Ready"/"Failed"/"Transcribing"/"Pending" (`WorkspaceModels.swift:353-356`) | A green "Ready" pill on every finished recording | Badge only for Failed/Transcribing/Pending |
| 5.9 | 6 Icons | `:70`, `:110`, `:142`, `:148` via `:159-161` | `Label(title, systemImage: symbol).font(.headline)` on every inspector section (`folder`, `person.2`, `checklist`, `text.alignleft`) | Icon on every header | Text-only headers |
| 5.10 | 2 Leakage | `:306`, `:309`; also `Agenda/EventRowView.swift:157`, `:177`, `:184`; `Recording/RecordingArtifactViews.swift:118`; `Transcription/TranscriptShareActions.swift:211-229` | "Open .md", "Reveal .md", "Open Markdown file", "Reveal .md in Finder", "Download as Markdown" | The file format is the label; "Open .md" is the prominent button at `:308` | "Open transcript" / "Show in Finder" |
| 5.11 | 2 Leakage | `:369`; `Agenda/AccountAgendaView.swift:124` | " The service has no confirmed Mac delivery yet." / " This Mac has no confirmed delivery of the transcript." | Sync-protocol state inside a delete confirmation | "This transcript isn't saved on this Mac yet." |

**Export preview sheet** (`WorkspaceDetailViews.swift:179-185`)

| # | Smell | Location | Exact text / chain | Why | Fix |
|---|---|---|---|---|---|
| 5.12 | 6 / 3 | `:179`, `:184` | `Image(systemName: "hand.raised.fill").font(.title).foregroundStyle(Color.accentColor)` + "Privacy preview"; `Label("Raw transcripts are excluded", systemImage: "lock.fill").foregroundStyle(.green)` | Decorative hero glyph; a green lock line shown unconditionally at `:184`, duplicating the toggle at `:190` | Title "Export context"; drop the lock line |
| 5.13 | 5 Card | `:180` | `HalleCard { … four Labels … }` | Bordered box around a four-line summary | Plain lines above the toggles |

**Projects list and project detail**

| # | Smell | Location | Exact text / chain | Why | Fix |
|---|---|---|---|---|---|
| 5.14 | 3 Badge | `WorkspaceRootView.swift:528`; `Workspace/ProjectIntelligenceViews.swift:46` | `HalleStatusBadge(text: snapshot.health…capitalized, tone: projectHealthTone(…))` → "On track" (green) / "At risk" / "Blocked" | "On track" is the normal state; the value is LLM-generated | Badge only for At risk/Blocked |
| 5.15 | 2 Leakage | `WorkspaceRootView.swift:535`; `ProjectIntelligenceViews.swift:101`, `:105`, `:114` | "No generated brief yet", "No generated next steps", "No generated agenda", "No indexed activity" | "generated"/"indexed" describe the pipeline | "No brief yet", "No next steps", "No agenda", "No activity" (or hide empties) |
| 5.16 | 6 Icons | `WorkspaceRootView.swift:539-541` | `Label("Follow-ups", systemImage: "checklist")` (no count), `Label("\(count)", systemImage: "calendar")`, `Label("\(count)", systemImage: "externaldrive")` at `.caption2`/`.tertiary` | Icon and number with no noun; "Follow-ups" has no value at all | "3 meetings · 2 sources"; remove the valueless label |
| 5.17 | 6 Icon | `WorkspaceRootView.swift:522` | `Image(systemName: "folder.fill").font(.title3).foregroundStyle(Color.accentColor)` on every row | Same icon on every row carries nothing | Remove |
| 5.18 | 3 Fake telemetry | `ProjectIntelligenceViews.swift:28-34` → `HalleUI.swift:55-65` | Four `MetricPill`s ("meetings", "open follow-ups", "notes", "sources"), each `.background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))` | Dashboard KPI tiles for four small counts | One caption line, or remove (tabs already exist, `ProjectDetailTabs.swift:44-51`) |
| 5.19 | 2 / 3 | `ProjectIntelligenceViews.swift:54` | "Assistant confidence: " + percent | Model self-score | Delete |
| 5.20 | 6 / 5 | `ProjectIntelligenceViews.swift:61-70` | `HalleCard { Image(systemName: "wand.and.stars").font(.title2).foregroundStyle(Color.accentColor) … "No project brief yet" / "Refresh to build a cited status from linked project data." }` | AI-magic glyph in a card; the copy explains the mechanism and repeats the "Refresh brief" button (`:38`) | One line "No brief yet" next to the button |
| 5.21 | 5 Cards | `ProjectIntelligenceViews.swift:199-202` (used at `:80`, `:93`, `:99`, `:103`, `:111`) | `GroupBox { … } label: { Label(title, systemImage: symbol) }` in two 2-column rows | Five bordered boxes with icon labels | Headers, spacing and dividers; one column |
| 5.22 | 6 Icon | `ProjectIntelligenceViews.swift:209` | `Label($0, systemImage: "circle.fill").font(.callout)` as bullets | A filled SF Symbol as a bullet | Text bullet or plain rows |
| 5.23 | 2 Leakage | `Workspace/ProjectDetailView.swift:26`, `:30` | Buttons `"PROJECT.md"` / `"CONTEXT.md"` | Internal file names as labels | "Open project file" |
| 5.24 | 2 Leakage | `ProjectDetailView.swift:135`, `:138` (also `DirectoryEditors.swift:24`) | "Identifier" + "The identifier does not change when you rename the project." | Exposes the slug | Remove the row and the sentence |
| 5.25 | 2 Jargon | `DirectoryEditors.swift:22`, `:75`; `WorkspaceRootView.swift:832`, `:839` | "Classification keywords, one per line"; "Projects and classification signals"; "No email signals"; "Shows their projects and signals" | Classifier vocabulary | "Keywords"; "No email" |
| 5.26 | 2 Leakage | `ProjectIntelligenceViews.swift:278` | "Imba-Context answers from cited meetings, notes, Codex sessions, and imported conversations." | Lists the retrieval sources | "Ask about this project's meetings and notes." |
| 5.27 | 2 Leakage | `:312` (`lock.fill`), `:383`, `:404` (`terminal`), `:414` | "Imported conversations and raw transcripts stay out of cloud prompts until enabled in AI settings."; "Every source stays with this project."; "Detected local tools (no auth files read): …"; "Codex session import is unavailable in the Mac App Store edition because it would read ~/.codex outside a user-selected folder. …" | Prompt assembly, isolation guarantees, discovery internals, sandbox rules | Delete `:383` and `:404`; shorten `:414` to "Not available in the App Store edition."; move `:312` into the AI toggle description |
| 5.28 | 7 Canned prompts | `ProjectIntelligenceViews.swift:293-295` | Chips "What should I do next?" / "Build my next project agenda" / "What is at risk?" | Borderline: stock AI-chat furniture, though functional | Owner decision |

**Project context and pipeline review** (`Workspace/ContextReviewSheet.swift`)

| # | Smell | Location | Exact text / chain | Why | Fix |
|---|---|---|---|---|---|
| 5.29 | 2 / 1 | `:201` | `HalleStatusBadge(text: "MD_PENDING", tone: .warning)` | A raw enum constant as a badge, beside a label saying the same at `:194` | Delete the badge |
| 5.30 | 2 Leakage | `:194`, `:204`, `:223`, `:239`, `:254`, `:269`, `:285` | "Markdown pending · transcript preserved"; "AI synthesis did not complete. Your transcript is safely saved on disk; retry AI or review and finalize the transcript-only Markdown."; "Approve & finalize without AI"; "Review before finalizing .md"; "The transcript is saved. Confirm this draft to write and index the final Markdown file."; "Approve & finalize .md"; "Markdown reviewed and finalized" | The whole card narrates pipeline stages | "Summary failed — transcript saved." [Retry summary] [Save without summary]; "Review the note" [Save note]; drop the finalized line |
| 5.31 | 3 / 6 | `:284` | `Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)` + "Markdown reviewed and finalized" | A "verified" seal for the normal end state | Remove |
| 5.32 | 6 Icon | `:20` | `Image(systemName: "sparkles")` before "Suggested project: \(name)" | AI-sparkle decoration | Remove or use `folder` |
| 5.33 | 2 / 7 | `:127`, `:88`, `:49` | Button "Assign & Learn"; header "Confirm project context"; "New project detected: \(suggested)" | "Learn"/"context"/"detected" describe the classifier | "Assign"; "Which project is this?"; "New project: …?" |
| 5.34 | 5 Card-in-card (confirmed) | `:145` inside `:149` | Segment `.background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))` inside container `.background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))` | Card in card | One container; divide segments with spacing |
| 5.35 | 1 Mono tag / 3 | `:98-102`, `:105` | `Text("#\(tag)").font(.caption.monospaced())…background(.secondary.opacity(0.15), in: Capsule())`; `Text("\(Int(round(segment.confidence * 100)))%")` | Mono hashtag chip and confidence percent | Plain caption; drop the percent |

`DurablePipelineReviewCard` sits inside `inspectorSection`, which is a plain `VStack` (`WorkspaceDetailViews.swift:159-164`), so that placement is not card-in-card.

### 6. New recording window (`Recording/NewRecordingWindowController.swift`)

| # | Smell | Location | Exact text | Why | Fix |
|---|---|---|---|---|---|
| 6.1 | 7 Performative | `:73` | `Label("A place for every conversation", systemImage: "waveform").font(.title2.weight(.semibold))` | Tagline as the title of a form | "New recording" (already the window title, `:11`) or no header |
| 6.2 | 7 Redundant | `:75`, `:81` | "Choose what to record. The name can wait until afterwards." and "Leave it blank and Imba-Context asks once recording has started." | Both explain an "(optional)" field | Keep the placeholder; delete both |
| 6.3 | 2 Leakage | `:55` | "Saved on this Mac" permanently beside Cancel/Start | Storage guarantee as footer furniture | Delete |

Passes: "Tell everyone before recording." (`:125`), source explanations (`MeetingAudioPresentation.swift:23-30`).

### 7. Meeting notes (`Recording/MeetingNotesView.swift`)

| # | Smell | Location | Exact text / chain | Why | Fix |
|---|---|---|---|---|---|
| 7.1 | 7 Redundant | `:27` | "Keep decisions, questions, and next steps here. Your writing is saved automatically." | Explains a text box | Delete |
| 7.2 | 3 / 2 | `:43-44` | `Label(saved ? "All changes saved on this Mac" : "Private notes · no account needed", systemImage: saved ? "checkmark" : "lock")` | Perpetual saved-state line; the alternate is a privacy slogan | Show only the error branch (`:36-40`) |
| 7.3 | 5 | `:32-33` | `.background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))` + `.overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.18)))` | Fill plus border | Tone only |

### 8. Recording, transcript and import surfaces

| # | Smell | Location | Exact text / chain | Why | Fix |
|---|---|---|---|---|---|
| 8.1 | 3 Badges | `Recording/AudioImportCenter.swift:349-356` | Four `HalleStatusBadge`s: "\(n) imported", "\(n) duplicates skipped", "\(n) unsupported", "\(n) failed" — always all four, including zeros | Neutral pills for zero counts | One sentence; mention only non-zero problems |
| 8.2 | 2 Leakage | `AudioImportCenter.swift:108`, `:387`, `:390` | "… Select any .halle.json sidecars together with their audio."; "Nothing was sent for transcription. Each recording is in your library with a Transcribe button, which uses your current engine, consent and spending settings."; "Transcription is queued with your current engine, consent and spending settings. Progress and any error appear on each recording, where you can retry." | Sidecar format and queue/engine narration | "Imported. Transcribe from each recording." / "Transcribing — progress shows on each recording." |
| 8.3 | 2 Leakage | `Recording/RecordingArtifactViews.swift:310` | "Transcribed with \(metadata.provider.capitalized) · speaker labels are anonymous" | Provider attribution on every transcript | Delete, or move to a details popover |
| 8.4 | 2 Leakage | `RecordingArtifactViews.swift:193`; `:561-566` (seen at `:199` "Stopped: \(…)") | "Imported from your account · \(provider.capitalized)"; stop reasons "scheduled end", "audio source ended", "silence confirmation", "audio finished", "recorder error", "shared recording moved or disconnected" | Provider name and internal stop-reason enums | "From your account"; show a stop reason only for errors |
| 8.5 | 2 Leakage | `Transcription/MeetingTranscriptionAction.swift:79` | "Review the uncertain provider submission in Transcript before retrying." | Queue-state language | "Check whether the last upload went through before retrying." |
| 8.6 | 2 Leakage | `RecordingArtifactViews.swift:497`, `:504` | "Starting the separately confirmed attempt…"; "Attempt queued. The existing transcript is kept until a replacement completes." | Internal attempt vocabulary | "Uploading again…" |
| 8.7 | 7 Redundant help | `Transcription/TranscriptShareActions.swift:205-206`, `:214-215`, `:222-223`, `:228-229` | "Copy transcript as Markdown" / "Copy the transcript as Markdown, ready to paste"; "Open Markdown file" / "Open the ready .md file on this Mac"; "Reveal .md in Finder" ×2; "Download as Markdown" / "Download as a .md file" | Help text restates the label | One label each |
| 8.8 | 2 Leakage | `Agenda/AccountAgendaView.swift:194`, `:199`, `:203`, `:228`; `Workspace/ProjectSyncStatusView.swift:107`, `:119`, `:223` | "The account service did not accept this change."; "On the server"; "Not saved on the server"; "Keep the server version"; "… project(s) on the service have no name and were skipped."; "“\(name)” was refused by the account service." | "server"/"account service" is architecture | "your account" / "the other device's version" |
| 8.9 | 2 Queue state | `Agenda/AccountAgendaModel.swift:527`, `:897`, `:925`, `:1085`; `Agenda/AccountTranscriptRemoval.swift:159` | "Signed out locally. Server revocation is queued."; "Transcript saved on this Mac. Delivery confirmation is queued."; "Recording queued for cloud transcription."; "Meetings synced. Some transcripts are waiting for local storage or delivery confirmation."; "Deletion queued" | The server's state, not the person's — the guide's own example | "Signed out."; "Saved."; "Transcribing…"; "Synced."; "Deleting…" |

Passes: orange failure boxes (`RecordingArtifactViews.swift:420`, `AccountAgendaView.swift:234`), the red recording banner (`RecordingArtifactViews.swift:26`), mic/Mac-audio level labels (`:31-35`), the Speechmatics double-charge confirmation (`:472`, consequential).

### 9. Settings

| # | Smell | Location | Exact text / chain | Why | Fix |
|---|---|---|---|---|---|
| 9.1 | 7 Slogan | `Settings/TranscriptionSettingsView.swift:85` | Section header "Your meetings, on your Mac" | Marketing line as a header | "Transcription" |
| 9.2 | 2 Leakage | `TranscriptionSettingsView.swift:86-87` | "Recording, notes, and supported on-device transcription need no account or API key. Cloud transcription is optional and uses your own provider account with your permission." / "Local speech requires macOS permission and an available language model. …" | Product positioning before the first control | Delete both |
| 9.3 | 2 Leakage | `:129`, `:135` | Toggle "Durable capture pipeline (review draft before finalizing .md)" + "Preserves transcripts on AI failure (MD pending) and waits for your review before writing final Markdown." | An internal feature flag (`ImbaDurablePipelineFlag`) exposed by its engineering name | "Review notes before saving", or hide the flag |
| 9.4 | 2 Leakage | `:100`, `:102` | "… transcribe automatically with your Imba-Context account (ElevenLabs Scribe v2) and sync across your Mac and phone with no extra setup. …" / "Your connected Imba-Context service currently runs in library-only mode (no cloud audio uploads). …" | Vendor model name and server mode | "Finished recordings are transcribed with your account." / "Cloud transcription isn't available on your account." |
| 9.5 | 2 / 7 | `:126`, `:334`, `:336`, `:351`, `:354`, `:359`, `:365` | "Automatic uses a connected, authorized cloud provider when available; … Existing remote jobs keep their original provider."; "For cloud transcription, one provider is enough. Save & test checks authentication without uploading audio or creating a paid job. …"; "Next: finish setup and make a short recording to confirm end-to-end transcription and provider credit. …"; "Shared by Deepgram and Speechmatics. Completed, in-flight, and ambiguous requests count toward the guard."; "This is an estimated local spending guard, not your provider balance. …"; "Your keys are stored in macOS Keychain. No developer keys or shared credits are included." (`lock.shield`); "Raw transcripts stay local. Summary, decisions, action items, and follow-ups are generated only when AI and cloud transcript processing are enabled in Settings → Transcription & AI → AI." | Seven caption paragraphs of mechanism and disclaimers | One line per provider; keep only cost and consent facts |
| 9.6 | 1 Furniture / 7 | `:160`, `:199`, `:247`, `:340` | "ElevenLabs Scribe v2 · recommended for Chilean Spanish"; "Deepgram · optional"; "Speechmatics · optional provider or backup"; "Spending guard · both providers" | Middot-tagged headers | "ElevenLabs", "Deepgram", "Speechmatics", "Monthly spending limit" |
| 9.7 | 3 Checklist | `:318-333` | "Setup checklist" with "ElevenLabs key checked and authorized" / "Deepgram key checked and authorized" / "Speechmatics key checked and authorized" (and the "needs …" variants); also `:195`, `:242` | Restates the per-provider status already shown in each section (`:185`, `:226`, `:283`) | Remove; keep the per-provider line |
| 9.8 | 7 Redundant | `:10`, `:167`, `:206`, `:254`, `:185`, `:226` | "Copy your API key from the provider’s website first, then press Paste."; "Paste your copied ElevenLabs key, then choose Save & test." (same for Deepgram/Speechmatics); "Paste your key and choose Save & test. …" | Instructions for a Paste button and a Save & test button | Delete |
| 9.9 | 2 Leakage | `Settings/MacCalendarSettingsSection.swift:16-24` | `Text("EventKit status")` + `HalleStatusBadge(text: primary.state.uiLabel, tone: … .success …)` + "\(n) read-only" | Names the Apple framework; green "Ready" badge is the normal state | Remove the row; show a message only when denied |
| 9.10 | 2 Leakage | `Settings/RecordingSettingsView.swift:67-72` | Five icon labels — "A red menu-bar icon shows while recording" (`record.circle`), "Audio is saved locally, outside your vault" (`internaldrive`), "Manual recordings show a consent reminder" (`exclamationmark.bubble`), "Completed meetings show playback and transcript controls in the calendar" (`play.circle`), "When enabled, Imba-Context asks at the scheduled end whether to record for five more minutes." (`calendar.badge.clock`) — then "Recordings live in \(path) and are linked to the meeting note via its recording_path." | Feature tour with icons inside a settings form; `recording_path` is a frontmatter field | Delete the first four and the `recording_path` line; the fifth belongs under its toggle (`:63`) |
| 9.11 | 2 / 6 | `RecordingSettingsView.swift:98-112` | "Audio is automatically removed once your transcript is saved and synced — transcripts and notes are kept permanently" (`checkmark.shield`); "Ready-to-open .md transcripts are automatically saved in \(path)"; "Each recording is filed under its project, e.g. Recordings/Accurate"; "New recordings are named after their transcript and participants" (`text.badge.checkmark`) | Four icon bullets about file layout; "e.g. Recordings/Accurate" uses what looks like a real project name as the example | Keep the audio-removal sentence as plain text; delete the rest; replace the example name |
| 9.12 | 2 Leakage | `RecordingSettingsView.swift:90`, `:122` | "Speech resuming cancels the countdown. … If voice analysis is unavailable, fresh audio levels detect silence; missing audio never counts as silence."; "Recordings made before this feature keep their calendar title. Renaming sends each stored transcript to your configured AI provider, so it only runs when you ask for it." | Algorithm description; "before this feature" is release history | Keep only "Renaming sends each transcript to your AI provider." |
| 9.13 | 2 / 6 | `Settings/PrivacySettingsView.swift:33-63` | Seven icon labels incl. "Codex indexing reads only linked project folders" (`terminal`), "Browser call signals stay here and carry no audio" (`network.badge.shield.half.filled`), "Deepgram, Speechmatics and AI each ask separately" (`checkmark.shield`) | Borderline: a Privacy pane is where disclosure belongs, but it reads as an architecture list with shield icons | Keep the pane; drop the icons; rewrite in the user's terms |
| 9.14 | 2 Jargon | `PrivacySettingsView.swift:18`, `:21`, `:90`, `:93` | "Calendar cache, projects & briefs"; "Browser call signals"; "Clear calendar cache"; "Clear cached events? Accounts and settings are kept; the next sync refetches them." | "cache"/"signals"/"refetches" | "Calendar copy", "Reset calendar data" |
| 9.15 | 2 Leakage | `Settings/BrowserCallsSettingsView.swift:68`, `:71`, `:75`, `:118`, `:102`, `:200` | "Native host installed"; "The native host accepts messages only from this exact extension ID and queues them locally for Imba-Context. It has no network access and never receives audio."; "Chrome extension and native messaging setup are available in the standard direct-download edition."; "… Per-app system audio capture has not been validated for App Sandbox."; section "Permission health"; "Connected: Chrome can now send local call signals to Imba-Context." | Native messaging, App Sandbox validation, "health" | "Chrome extension connected"; "Not available in the App Store edition."; "Permissions" |
| 9.16 | 2 / 7 | `BrowserCallsSettingsView.swift:32`, `:35` | "Best-effort prompt when Zoom uses the microphone" / "… WhatsApp …" | "Best-effort" is engineer hedging | "Asks when Zoom starts using the microphone" |
| 9.17 | 7 Redundant | `Settings/NotificationsSettingsView.swift:101` | Section "Actions" containing only `Label("Join, open agenda, prepare note, and snooze are available from supported notifications.", systemImage: "bell.badge")` | A section with no control | Delete the section |
| 9.18 | 6 Icons | `Settings/SettingsView.swift:184`, `:187` | `Label("Imba-Context on GitHub", systemImage: "star")`, `Label("Support Imba-Context", systemImage: "cup.and.saucer")` | Star and coffee cup as decoration | Plain links |
| 9.19 | 2 Leakage | `Settings/AccountsSettingsView.swift:24-37` | "Advanced Google client settings"; "Google OAuth client configured" (`checkmark.seal.fill`); "No Google OAuth client configured"; "Import the Desktop OAuth client JSON you downloaded from Google Cloud Console." | Developer setup in user Settings; verified-seal icon | Whether this pane ships to end users is unknown; if it does, hide behind an advanced disclosure and drop the seal |
| 9.20 | 2 Leakage | `AI/AISettingsView.swift:116`, `:74` | "Off by default. When disabled, remote providers receive project notes with raw transcript sections removed, but not imported ChatGPT, Codex, or WhatsApp conversation text. Local Ollama and LM Studio providers can use that local context without uploading it."; "Key stored in macOS Keychain" | Prompt-assembly rules as helper text | "Lets cloud AI read full transcripts and imported chats." |
| 9.21 | 6 (nit) | `AISettingsView.swift:196`, `:198`, `:103` | `"✓ \(r.latencyMs) ms — \(r.detail)"` / `"✗ …"`, coloured by `hasPrefix("✓")` | Result glyphs, not decoration; the latency in ms is telemetry | "Connected" / the error text |
| 9.22 | 2 Leakage | `Settings/SettingsNavigation.swift:193`, `:196` | "Your Imba-Context account keeps its own calendar on that service: …"; "This Mac sends the account no audio. Audio reaches that service from a phone, which uploads a recording for it to transcribe" | "that service" architecture walk-through | Shorten to what is stored and who can read it |
| 9.23 | 2 Leakage | `Notifications/NotificationCopy.swift:194`, `:203`, `:211`, `:227`; `Notifications/NotificationPlanner.swift:26` | "The meeting started more than 10 minutes ago; the wake catch-up window has passed."; "The pending one-shot expired; refresh the agenda to re-arm the wake catch-up."; "A wake catch-up request was accepted once; delivery has not been confirmed."; "No pending request is registered yet; refresh the agenda to reconcile reminders."; "Catch-up requested; delivery unconfirmed" | Scheduler internals; where they render was not opened (the comment at `AgendaView.swift:111-115` says Settings → Notifications) | Collapse to "Reminder set for 9:50" / "No reminder: <one plain reason>" |

### 10. Devices and shared meetings (`Shared/SharedMeetingsView.swift`, `Shared/SharedMeetingCoordinator.swift`)

| # | Smell | Location | Exact text | Why | Fix |
|---|---|---|---|---|---|
| 10.1 | 2 Leakage | `SharedMeetingsView.swift:92`, `:201`, `:466` | "… Selected titles, projects, optional links and times are encrypted and sent to the coordinator; device and recording-segment status is visible there. …"; "Only meeting details and recording-segment status are shared. Full audio stays on the device that captured it."; "The meeting will be shared as metadata only. …" | "coordinator", "recording-segment status", "metadata" | "Paired devices see meeting titles, projects and times. Audio stays on the device that records it." — once |
| 10.2 | 3 Status | `SharedMeetingsView.swift:207` | `Section("Status") { Label(status, systemImage: "checkmark.circle") }` | A check-marked status section for success messages (e.g. `SharedMeetingCoordinator.swift:386`) | Transient inline text, no section, no check |
| 10.3 | 2 Leakage | `SharedMeetingsView.swift:104`, `:150`, `:188`; `SharedMeetingCoordinator.swift:152-155` | "Retry Keychain check"; "Linked-device details are unavailable until Keychain access is restored."; "Recording stopped because this Mac could not renew its shared-session permission."; "The saved shared-device link is unreadable. It was kept unchanged; retry the Keychain check or contact support." | Credential-storage mechanics | "Couldn't read this Mac's pairing. Try again." |
| 10.4 | 2 | `SharedMeetingsView.swift:129` | "Create workspace & invitation" | "workspace" here is a backend object | "Create invitation" |

### 11. macOS alerts and notifications

No marketing copy, emoji or ornament found. `ScreenRecordingConsent.swift:60-65`, `CallDetectionCoordinator.swift:171-195`, `MeetingAudioPresentation.swift:38-43` and `NotificationCopy.swift:75-146` are plain, consequential text. One nit: `NotificationCopy.swift:36` action title "Open meeting / Project" (slash-joined label).

Out of scope: `Recording/Screen/ScreenRecordingNotice.swift:102-147` ("FOR AN AI READING THIS…") is text written into a transcript file for an AI reader, not UI.

### 12. Briefing (`Briefing/`)

`BriefingRenderer.swift:13` writes the footer `"_Reporte Imba-Context · \(briefing.model) · evidencia: \(briefing.transcriptHash.prefix(12))_"` — Smell 2 (model name and transcript hash). `BriefingDesignProfile.swift:22` hard-codes `"Avenir Next"` / `"Helvetica Neue"` (Grafito conflict). The HTML/CSS block at `BriefingRenderer.swift:26-37` was not read, so its styling is unknown.

---

## Windows (`windows/HallE.Windows`)

| # | Smell | Location | Exact text / markup | Why | Fix |
|---|---|---|---|---|---|
| W1 | 3 Perpetual badge | `MainWindow.xaml:38-40` | `<Border Background="{StaticResource MintDarkBrush}" CornerRadius="6" Padding="7,3">` → `Text="Windows Preview"` (mint, 11, SemiBold) | Permanent pill beside the wordmark | Delete; version goes in Settings/About |
| W2 | 7 Tagline | `MainWindow.xaml:42` | `Text="Local-first meeting capture and library"` | Marketing subtitle in the title bar | Delete |
| W3 | 2 Leakage | `MainWindow.xaml:320` | `Text="Windows 0.1 preview · Local recording and notes work without cloud APIs"` (permanent footer) | Build label and architecture claim | Delete |
| W4 | 2 Leakage | `MainWindow.xaml:126` | `Text="Microphone only is the default. Imba-Context never starts capture on launch."` | Implementation guarantees under a heading | Delete |
| W5 | 3 Perpetual status | `MainWindow.xaml:131`, `:319`; `MainWindow.xaml.cs:118`, `:140`, `:1115` | `Text="Ready"` ×2; "Ready. Nothing records until you start a recording."; "Ready · {n} microphone(s) available."; "Imba-Context is ready. Microphone-only capture remains the default." | "Ready" shown twice at rest | Empty at rest; show state only while recording or on error |
| W6 | 1 Eyebrow | `MainWindow.xaml:207` | `Text="Selected meeting"` (muted, 11) above the date | Micro-label above a header | Delete; the meeting title is the header |
| W7 | 7 Redundant labels | `MainWindow.xaml:143`, `:147`, `:161`, `:165`, `:187`, `:222`, `:226` | 11px muted captions "Title", "Project", "Microphone", "Capture", "Input level", "Meeting title", "Project" above every control | Seven micro-labels; in Grafito the secondary inputs become chips opening a sheet | Placeholders or chips |
| W8 | 5 Cards and card-in-card (confirmed) | `MainWindow.xaml:59`, `:109`, `:199` (all `CardBorder`, `App.xaml:270-276`: `BorderThickness 1`, `CornerRadius 12`); nested `:174-178` in `:109`; `:233-246` (`Background="#0A1E18"`, border, `CornerRadius="9"`) in `:199`; `:332` and `:340` in `:325`, itself in overlay `:324` | Three bordered cards on a bordered header and footer (`:23`, `:313`), with bordered boxes inside them | Card inception; depth by borders | One surface with tonal steps; primary workspace large, library flat |
| W9 | 7 Welcome wall | `MainWindow.xaml:328`, `:329`, `:334-335`, `:342`, `:345`, `:350` | "Welcome to Imba-Context for Windows"; "This first Windows preview is focused on meeting recording, projects, a searchable local library, autosaved notes, audio playback and transcription. Advanced integrations from the macOS edition are not part of this preview."; "Private by default" / "Imba-Context starts with microphone-only capture. Recording, projects and notes stay local and need no API key. Nothing records or uploads when the app opens."; "Optional all-computer-audio capture is broader than one app: …"; "Transcription is optional. Imba-Context can use installed Windows speech models locally, or Deepgram / Speechmatics only after you configure a validated key and provider-specific consent in Settings."; button "Continue with microphone default" | Scope statement, slogan box, warning box, provider paragraph, and a button naming a default | One line + [Start]; the all-audio warning stays where the option is chosen (`:174`) |
| W10 | 2 Leakage | `SettingsWindow.xaml:23`, `:33`, `:65`, `:94`, `:135`, `:147`, `:160` | "Local speech is optional. Cloud providers are used only after a validated key and explicit provider consent."; "Recording and notes do not depend on transcription and work without API keys."; "Save & test checks authentication only. It does not upload meeting audio. The key is saved with Windows user-level protected storage only after validation succeeds."; "Choose the processing region before validation. Imba-Context preserves a saved remote job ID so retry can resume polling instead of duplicating an upload."; "Microphone-only capture is always the default. … Imba-Context asks for a separate confirmation before every such recording."; "Windows preview scope: … Imba-Context does not claim complete macOS feature parity in this edition."; "Keys are never stored in Imba-Context settings.json." | Every card opens with an architecture paragraph; `:147` is a spec disclaimer in a bordered box; `:160` names a config file | Delete `:23`, `:33`, `:147`, `:160`; shorten `:65` to "Checks the key without uploading audio."; delete the second sentence of `:94` |
| W11 | 5 Cards | `SettingsWindow.xaml:30`, `:62`, `:91`, `:132` (`CardBorder`), `:53` nested in `:30` (confirmed), `:146` standalone | Four bordered cards plus a nested bordered box | Card grid for a settings form | Plain grouped sections |
| W12 | 2 Jargon | `SettingsWindow.xaml:69`, `:98`, `:101`; `SettingsWindow.xaml.cs:81`, `:158`, `:279-280` | "I consent to send meeting audio to Deepgram only when I explicitly start Deepgram transcription."; "I confirm training use is disabled for Imba-Context Speechmatics transcription."; "No compatible Windows SAPI speech model is installed. …"; "… key validated and saved securely. No meeting audio was uploaded for this test."; "Validated key is saved for this Windows user." | Consent stays, but in plain words; "SAPI" is an API name | "Allow sending audio to Deepgram"; "No Windows speech model installed."; "Key saved." |
| W13 | 7 "safely" tic | `MainWindow.xaml.cs:470`, `:533`, `:965`, `:1160`, `:1189`, `:895` | "Recording. Use Stop to finish and safely close the audio file."; "Stopping safely…"; "Cancelling safely…"; title "Close Imba-Context safely"; "Imba-Context could not complete the safe close operation. …"; "Transcription cancelled. Audio and any saved remote job metadata were preserved." | Reassurance adverbs and file-handle narration | "Recording"; "Stopping…"; "Cancelling…"; "Close Imba-Context?"; "Cancelled." |
| W14 | 7 | `MainWindow.xaml:257`, `:150`, `:280` | `Content="Transcribe / retry"`; `Content="+ Project"`; `Text="Notes autosave locally"` | Slash label; glyph-prefixed label; perpetual autosave claim | "Transcribe" (switch to "Retry" on failure); "New project"; show only "Unsaved changes…"/"Autosave failed" |
| W15 | 7 Redundant | `UI/ProjectNameDialog.cs:44` | "Projects keep related meetings together in your local library." under "Create a project" | Explains the dialog | Delete |

Windows passes: no `DropShadowEffect`, gradients, `Storyboard`/`RepeatBehavior`, mono fonts, `CharacterSpacing` or emoji in the lines scanned. The library row's `StatusLabel` (`UI/UiModels.cs:22-30`) shows the duration by default and a label only for exceptional states — correct per Smell 3.

---

## Grafito conflicts (not numbered smells)

- **Windows palette**: `App.xaml:5-16` is the dark-teal/mint scheme (`#071A15`, `#0D251E`, `#123228`, mint `#9AF7D5`), plus hard-coded `#091F18` (`MainWindow.xaml:23`, `:313`; `SettingsWindow.xaml:20`, `:153`), `#0A1E18`, `#3A301A`/`#715F2F`, and `Segoe UI` (`App.xaml:21`). All of it is replaced by Grafito tokens.
- **macOS tokens**: `Workspace/HalleUI.swift` holds only `cornerRadius = 10`, system `.accentColor`/`.green`/`.orange`/`.red`, and system fonts. There are no Grafito colours, no IBM Plex Sans / Martian Mono, and radii in use are 6–14 (against 14–28 and pills).
- **Borders as depth on macOS**: `HalleUI.swift:41`, `Recording/MeetingNotesView.swift:33`, `Workspace/ContextReviewSheet.swift:263`, `Workspace/DirectoryEditors.swift:23`, `Agenda/MonthGridView.swift:85` (stroke seen in extraction only).

## Coverage ledger

- **Read in full**: `MenuBar/PopoverRootView.swift`, `MenuBar/MenuCopy.swift`, `Workspace/HalleUI.swift`, `Onboarding/OnboardingView.swift` (36–298), `Agenda/AgendaView.swift`, `Agenda/EventRowView.swift`, `Resources/en.lproj/Localizable.strings`, `windows/HallE.Windows/MainWindow.xaml`, and the smell guide.
- **Line-filtered grep only**: `App.xaml`, `SettingsWindow.xaml`, `MainWindow.xaml.cs`, `SettingsWindow.xaml.cs`, `App.xaml.cs`, `UI/ProjectNameDialog.cs`, `UI/UiModels.cs`. Layout nesting in `SettingsWindow.xaml` comes from `<Border` lines; single-word strings set in code-behind may be missing.
- **String extraction plus printed ranges**:
  - `Workspace/WorkspaceRootView.swift` 10–40, 105–165, 272–300, 355–395, 452–480, 516–600, 762–800, 822–850, 895–915
  - `Workspace/WorkspaceDetailViews.swift` 8–35, 62–84, 114–150, 159–164, 172–196, 222–312, 406–418, 505–516
  - `Workspace/ProjectIntelligenceViews.swift` 20–125, 195–222, 286–350, 378–420
  - `Workspace/ContextReviewSheet.swift` 14–66, 84–150, 188–290
  - `Recording/NewRecordingWindowController.swift` 50–128; `Recording/AudioImportCenter.swift` 236–250, 342–358; `Recording/MeetingNotesView.swift` 12–48; `Recording/RecordingArtifactViews.swift` 20–66, 416–422, 536–541
  - `Recording/Screen/ScreenRecordingViews.swift` 545–600; `Recording/Screen/ScreenRecordingConsent.swift` 48–80
  - Settings: `PrivacySettingsView` 12–66, `RecordingSettingsView` 62–75 and 96–113, `TranscriptionSettingsView` 82–104, 126–137, 338–366, `MacCalendarSettingsSection` 12–28, `SettingsView` 174–191, `NotificationsSettingsView` 99–103, `BrowserCallsSettingsView` 100–120
  - `Shared/SharedMeetingsView.swift` 88–95, 198–210; `Agenda/AccountEntryView.swift` 18–24, 72–82, 157–162; `Agenda/AccountTranscriptRemoval.swift` 150–194; `Workspace/ProjectDetailView.swift` 22–36, 150–160
- **String extraction only** (English strings seen, modifier chains and nesting not): every other file under `Settings/`, `Agenda/`, `Shared/`, `Notifications/`, `Transcription/` (the five view/copy files), `Recording/` (`AdHocNamePanelController`, `MeetingAudioPresentation`, `RecordingNoticeCopy`, `CallDetectionCoordinator`, `MacOutputCheck`), `Recording/Screen/` (`ScreenRecordingNotice`, `ScreenRecorderPresets`), `Workspace/` (`ProjectSyncStatusView`, `AccountTranscriptsView`, `MeetingProjectChooser`, `DirectoryEditors`, `ProjectDetailTabs`, `WorkspaceModels`, `ProjectContextEngineClient`), `Google/GoogleEventEditor.swift`, `AI/AISettingsView.swift`, `Briefing/*`, `Discovery/LocalSourceDiscovery.swift`, `Pipelines/RecordingCoordinator.swift`, `Agenda/AccountAgendaModel.swift`, `MenuBar/StatusItemController.swift`, `AppDelegate.swift`. The extractor drops single lowercase words and `"""` multi-line literals; the multi-line literals at `Settings/AccountsSettingsView.swift:74-88` and `Briefing/BriefingRenderer.swift:26-37` were not read.
- **Not opened**: `Resources/es.lproj/Localizable.strings`; `Resources/CallCaptureExtension` (Chrome extension UI, if any); `Transcription/CloudProcessingConsent.swift` body (the extractor returned no strings; only enum-case lines were printed); `Workspace/ProjectSourceImportCoordinator.swift`, `Workspace/ProjectSourceImporters.swift`, `Workspace/ProjectIntelligenceService.swift`, `Workspace/ProjectContextService.swift`, `Workspace/ProjectKnowledgeContextBuilder.swift`; `AI/PromptTemplateStore.swift` and the provider files; `Google/` other than the editor; `Backfill/*`; `Recording/Screen/ScreenRecorderCenter.swift` and other non-view screen files; the Windows `Services/*.cs`. User-facing error strings in these are unknown.
- **Unknown**: where `NotificationCopy` diagnostic strings render; the label values of `MeetingStateRow` (`WorkspaceDetailViews.swift:30`); the styling of `SyncHealthButton` beyond `WorkspaceDetailViews.swift:8-18`; whether `AccountsSettingsView` is reachable in shipping builds; any card nesting inside `MeetingArtifactPanel` (`RecordingArtifactViews.swift:539`).
- **Line numbers** describe the working tree as read; another agent's uncommitted changes were limited to Android files and `docs/audits/` at the time of `git status`.