# 0011 — Screen recording during a meeting, and telling an AI the video exists

Date: 2026-12-02. Status: **Proposed.** Revision 2, applying the owner
requirements and accepted review findings supplied to this revision on
2026-12-02. The different-provider review required by `AGENTS.md` is **still
owed** — see *Review record*.

Base: `main` at `598e080`. ADR 0009 and ADR 0010 are cited at
`origin/docs/adr-0009-0010` (`0fce48d`); they are not on `main`, exactly as
`docs/architecture/decisions/README.md` records. Every other path below was read
on `main` at `598e080`. Numbers labelled *estimate* are arithmetic from a chosen
bitrate, not measurements; the measurement slice replaces them.

This ADR authorises no deployment and no hosted spending. `docs/ci-policy.md`
and `docs/release-verification-policy.md` continue to govern that.

## Context

The owner records client meetings with Imba-Context. In the middle of a call the
client shares their screen, shows the website the developer built, and says what
they do not like about it. Today Imba-Context captures the audio of that moment and,
later, its transcript — but the transcript says "esto no me gusta" while the
*esto* was a thing on a screen that nothing recorded. When the work is picked up
afterwards, an AI reading the transcript cannot see what was being pointed at.

The requirements, as the owner decisions supplied to this revision state them,
are binding:

1. In the middle of a meeting, start and stop a **screen recording**. A clip is
   only ever taken **while the meeting's audio recording is running**; there is
   no screen-only session.
2. The video does **not** need to be high quality. Offer a quality choice, but
   the **default must be the lowest quality that still lets an AI read the page
   and see the changes being pointed at** — not pixelated, as light as possible.
   High definition happens **only** if the user picks it at the moment of
   recording, and that choice is **never remembered**.
3. Imba-Context **only saves the video**. Nothing else happens to it at record time.
   Later the user asks an AI for the transcript together with the video. **If
   the user asks for the transcript and does not mention the video, but a video
   exists, the AI must be told it exists and must ask the user whether they want
   it analysed too.**

Point 3 is the part that is not a recording feature. It is a requirement about
every artifact a model is likely to read for that meeting.

## Verified facts

Read on `main` at `598e080` unless stated otherwise.

**Where a recording lives.**

- A capture is a folder under `…/Application Support/Hall-e/Recordings/<project>/<session>/`
  holding `session.json`, `mic.m4a`, optionally `system.m4a`, `transcript.json`
  (`AppPaths.recordingsDir`, `RecordingSession.folderURL`, `TranscriptStore`).
  Folder and file modes are `0700`/`0600` (`RecordingSession.persist`).
- `RecordingSession` (`Sources/HallE/Recording/RecordingSession.swift`) is one
  `Codable` struct persisted whole with a default `JSONEncoder`
  (`RecordingSession.swift:221`). Every field added since the first version is
  **optional** and documented as such — `importedAudio`, `accountImport`,
  `audioAvailable`, `folderPath`, `micStartedAt` — precisely so an older build
  still decodes the folder.
- `RecordingStore.sessions(in:)` discovers sessions by walking one and two levels
  below the root and decoding `session.json`; `try?` means a session it cannot
  decode disappears from the library rather than failing loudly
  (`RecordingStore.swift:42-45`).
- `RecordingStore`'s own doc comment states the retention guarantee: *"Recordings
  are kept indefinitely. Nothing in Imba-Context expires, rotates, or prunes them: the
  only removal path is `RecordingDeletionService`, driven by an explicit user
  action."*
- `RecordingDeletionService.delete` removes the **whole session folder**
  (`RecordingStore.deleteSessionFolder`), which is guarded to a depth of one or
  two below the root *and* the presence of a `session.json`. The service's public
  surface today is `delete`, `discardAtStop`, `removeOrphanedAdHocMeeting` and
  the private `clearRecordingPath`.
- A session folder is **renamed and moved after transcription**
  (`RecordingLibrary.fileByContent`), which is why `folderPath` exists and why
  `RecordingLibrary.updateNoteRecordingPath` exists — its comment: *"A stale
  absolute path is the one way a move can look like a loss."*

**The audio clock a clip has to agree with, and why `Date()` is not it.**

- `RecordingService.start` stamps `session.micStartedAt = Date()` immediately
  after `recorder.record()` succeeds, and the comment on `micStartedAt` says
  `startedAt` is stamped *before* the mic-permission prompt.
- `RecordingSession.timelineOffset(for:)` defines the playback origin as
  `micStartedAt ?? startedAt`, and converts the absolute `systemAudioStartedAt`
  against it. That is the established rule for a second track.
- Both are wall-clock `Date` values, so an NTP step or a manual clock change
  between the audio start and a clip start would corrupt a difference taken
  between them. The repository's existing monotonic idiom is
  `DispatchTime.now().uptimeNanoseconds` (`AI/ChatCompletionProvider.swift:89`);
  Swift's `ContinuousClock` is the same guarantee with a nicer surface and, unlike
  `SuspendingClock` and `DispatchTime`, it keeps advancing while the Mac sleeps.

**Who writes `session.json`, and when the folder moves.**

- `RecordingService` holds `currentSession` in memory and calls `session.save()`
  / `persist()` at several points, including `finalize(success:)`, which writes
  the whole in-memory struct over whatever is on disk
  (`RecordingService.swift:386-396`). A second writer that edits the file while a
  capture is running would be overwritten at stop.
- `AdHocMeetingRenameService.write` (`:212`) is the other writer of a
  `session.json`. It encodes the same `RecordingSession` struct, so a field this
  ADR adds round-trips through it on the same build. It is written to stay out of
  the capture's way: `isHandingOff`'s own comment is *"Stop has been pressed, or
  the pipeline owns the session: the on-disk copy is not ours to write"*, and
  `finishedProcessing` is documented as *"Called from the pipeline's outermost
  `defer`, after its last save"*. The exact interleaving of its writes with a
  capture was not traced further than those comments.
- **`finalize(success:)` is the single hinge for both the termination reply and
  the refile.** In one body it calls `onFinish(session)` — the pipeline entry —
  and then `completion?()`, the `terminationCompletion` that
  `finishBeforeTermination` stored. `RecordingCoordinator` reaches
  `RecordingLibrary.fileByContent` downstream of that handoff, after
  `transcribeTracks` returns (`RecordingCoordinator.swift:145` for a meeting,
  `:237` for a call). The only other call site,
  `RecordingLibrary.retitleTranscribedRecordings` (`:122`), re-files sessions
  that are **already** `transcriptStatus == .completed` and runs behind an
  explicit user action, so it cannot overlap a live capture. Consequence:
  **anything gated on `finalize` is gated on both the quit reply and the folder
  move.**
- `AppDelegate.applicationShouldTerminate` (`:199-203`) returns `.terminateLater`
  and defers the reply to `RecordingService.finishBeforeTermination`, which waits
  for the **audio** recorder's finalization callback and nothing else. **Neither
  side has a timeout**: if the callback never arrives the app does not quit.

**System audio today is *not* ScreenCaptureKit.**

- `SystemAudioRecorder` uses Core Audio process taps + a private aggregate
  device (`AudioHardwareCreateProcessTap`), gated on macOS 14.2 and on
  `DistributionCapabilities.supportsSystemAudioCapture` (`!isMacAppStore`). The
  app therefore holds the *Audio Recording* TCC right
  (`NSAudioCaptureUsageDescription` in `BundleResources/Info.plist`) and has
  **never** asked for *Screen & System Audio Recording*.

**Deployment target and the ScreenCaptureKit API surface.**

- `Package.swift` declares `platforms: [.macOS(.v14)]`; `Info.plist` sets
  `LSMinimumSystemVersion` `14.0`.
- Read from the installed SDK
  (`/Applications/Xcode.app/…/MacOSX.sdk/System/Library/Frameworks/ScreenCaptureKit.framework/Headers`,
  SDK 26.2, on macOS 15.6.1):
  - `SCContentSharingPicker`, `SCContentSharingPickerConfiguration` and
    `SCContentSharingPickerObserver` are `API_AVAILABLE(macos(14.0))`. The
    configuration carries `allowedPickerModes`, `excludedWindowIDs`
    (`NSArray<NSNumber *>` of `CGWindowID`), `excludedBundleIDs` and
    `allowsChangingSelectedContent`. The header describes the two exclusion
    properties as excluding content **"for picking"**.
  - `presentPickerUsingContentStyle:` takes an `SCShareableContentStyle`, which
    is how the picker can be opened **in window mode first**.
  - The picker hands back a ready-made `SCContentFilter` through
    `contentSharingPicker:didUpdateWithFilter:forStream:`.
  - **`SCContentFilter`'s `includedDisplays`, `includedApplications` and
    `includedWindows` are `API_AVAILABLE(macos(15.2))`.** On macOS 14 a filter
    the picker returns **cannot be introspected**. Its macOS 14 surface is
    `style`, `pointPixelScale` and `contentRect` (14.0) plus `includeMenuBar`
    (14.2).
  - The excluding constructors —
    `initWithDisplay:excludingWindows:` and
    `initWithDisplay:excludingApplications:exceptingWindows:` — take `SCDisplay`,
    `SCWindow` and `SCRunningApplication` objects, which only `SCShareableContent`
    produces.
  - `SCRecordingOutput` and `SCRecordingOutputConfiguration` are
    `API_AVAILABLE(macos(15.0))`, and the configuration exposes **only**
    `outputURL`, `videoCodecType`, `outputFileType` and the two `available…`
    lists. **There is no bitrate, frame-rate, keyframe or fragment property.**
  - `SCStreamConfiguration` (macOS 12.3+) carries `width`, `height`,
    `minimumFrameInterval`, `showsCursor`, `scalesToFit`, `preservesAspectRatio`
    (14.0+), `captureResolution` (14.0+), `capturesAudio` (13.0+) and
    `excludesCurrentProcessAudio`. `SCStream.synchronizationClock` is 13.0+.
- `AVAssetWriter.movieFragmentInterval` exists, and its header notes *"for best
  writing performance to external storage devices, set the movieFragmentInterval
  to 10 seconds or greater"*. `AVVideoAverageBitRateKey` and
  `AVVideoMaxKeyFrameIntervalKey` are documented in `AVVideoSettings.h` as
  **"H.264 only"**; `AVVideoMaxKeyFrameIntervalDurationKey` and
  `AVVideoExpectedSourceFrameRateKey` are general.

**Signing, the Keychain, and what they do to a grant.**

- `codesign -d -r- /Applications/Imba-Context.app` (read-only, run 2026-12-02) prints
  `# designated => cdhash H"04af1d6418c52ee21739f26eb8d34aa984ffa2ad"`. The
  installed app is ad hoc signed, so its designated requirement **is the
  binary's own hash** and changes on every build.
- `codesign -d --entitlements -` on the same bundle prints exactly one
  entitlement, `com.apple.security.device.audio-input`. Direct builds are not
  sandboxed; `BundleResources/MacAppStore.entitlements` is, and carries no
  screen-capture entitlement.
- `KeychainStore` (`Support/KeychainStore.swift`) stores **Google refresh tokens
  and transcription API keys** (`deepgramTranscriptionAccount`,
  `deepgramFallbackTranscriptionAccount`, `speechmaticsTranscriptionAccount`,
  `googleRefreshAccount(email:)`) as `kSecClassGenericPassword` items in the
  **file-based login keychain**, and its doc comment says this is deliberate *"so
  a self-signed app without Apple-issued entitlements can store items whose ACL
  is keyed on our stable designated requirement."* A change of signing identity
  therefore touches these items, not only TCC.
- `scripts/make-cert.sh` exists for this and says so: *"A stable identity keeps
  TCC permissions and Keychain items valid across rebuilds (ad-hoc signing
  changes the designated requirement every build)"*. It creates a self-signed
  identity named **`Hall-e Dev`**.
- **`scripts/build.sh` refuses that identity.** Its `SIGNING_MODE` case accepts
  only `adhoc` (which requires `SIGN_ID` to be exactly `-`) and `developer-id`
  (which requires `SIGN_ID` to start with `Developer ID Application: `). There is
  no mode under which `SIGN_ID="Hall-e Dev"` passes. `make cert` therefore
  produces an identity the build cannot use.
- `make run` is the only supported launch path (Makefile; the memory note
  `halle-build-and-run.md`); it rebuilds, re-signs, re-installs to
  `/Applications` and `open`s the bundle.

**What an AI actually reads for a meeting.** Each of these is an exit the notice
has to cover:

| Exit | Code |
| --- | --- |
| `transcript.json` beside the audio | `TranscriptStore.save/load` |
| The Obsidian meeting/call note, `## Transcript` marker block | `NoteTemplates.meeting/.call`, `RecordingCoordinator` `attemptVaultUpdate("transcript merge")` |
| *Export meeting* — one Markdown file with notes + transcript | `MeetingNotesStore.export`, `MeetingNotesView.export` |
| *Export transcript* — a `.txt` through `NSSavePanel` | `TranscriptReaderView.exportTranscript` |
| *Copy transcript* — the pasteboard | `TranscriptReaderView.copyTranscript` |
| *Export context* — `<Project>-ChatGPT.md`, and *Copy prompt* | `ProjectContextService.writePack` / `markdown`, `ChatGPTPrivacyPreview.copyPrompt` |
| The in-app project assistant's context | `ProjectKnowledgeContextBuilder`, `ProjectIntelligenceService` |
| Account-service transcript text | `Sources/HallE/Agenda/AccountAgenda.swift` |

- **`TranscriptStore.save(_:to:)` is the only writer of a `transcript.json`**: it
  encodes with a plain `JSONEncoder()` (`TranscriptStore.swift:7`), writes
  atomically and chmods `0600`. Its production callers are five lines in
  `RecordingCoordinator` (`:566`, `:624`, `:759`, `:957`, `:968`) plus
  `DebugFixtures`, and **every one of them already passes the
  `RecordingSession`** alongside the transcript. (`HistoricalBackfill.swift:342`
  and `BriefingDesignProfile.swift:97` set `.sortedKeys`, but on other files;
  `HistoricalBackfill.swift:318` copies `transcript.json` byte for byte.)
  **Not verified, and therefore not relied on:** whether `JSONEncoder` preserves
  the order in which a keyed container is filled. Foundation does not document
  it, so §6 does not depend on it.
- `FrontmatterCodec` handles **top-level scalar `key: value` lines only** — its
  own doc comment says so, and `updateValue` writes exactly one line. It is not a
  YAML list writer.
- `MarkerBlockMerger` merges in three strategies: existing markers → replace or
  append inside them; else a matching heading → insert a fresh marker block at
  the **end of that heading's section**; else **append at end of file**. Content
  outside markers is never modified (its invariants are unit-tested).
- **Both context builders strip the transcript by default.**
  `ProjectContextService.withoutTranscript` and
  `ProjectKnowledgeContextBuilder.withoutTranscript` replace everything *between*
  `<!-- hall-e:transcript:start -->` and `…:end -->`.
  `ProjectContextService.markdown` additionally truncates each document body at
  `prefix(12_000)`.
- `VaultIndex` stores the **whole file** as `VaultDocument.body`
  (`VaultIndex.swift:77`, `body: content`), front matter included.
- `RecordingCoordinator` merges only the `transcript` section (`mode: .replace`)
  and sets the `recording_path` and `transcript_status` front-matter keys. It
  does not touch other sections, so a sibling marker block survives
  re-transcription.
- `RecordingDeletionService.clearRecordingPath` blanks `recording_path` in the
  note when a session is deleted.

**Lifecycle hooks and flags that already exist.**

- `AppDelegate` calls `RecordingRecovery.reconcileInterruptedCaptures()` at
  launch (`:106`); that pass iterates `where !session.isTextOnly`.
- `RecordingService.startTimer` installs a 1 s repeating `Timer` for the duration
  of a capture; its body currently does nothing beyond a liveness guard, so it is
  a free place to hang a cheap periodic check.
- A system-audio tap failure never loses the mic recording: it sets a notice and
  continues (`setMicOnlyNotice`, `startSystemCapture`). That is the established
  discipline for a secondary track.
- `OnboardingState` (`Onboarding/OnboardingState.swift`) is the established home
  for a one-time `UserDefaults` boolean (`completed`, `finishSetupDismissed`),
  each a `get`/`nonmutating set` over a named key.

**UI surfaces.** `Info.plist` sets `LSUIElement`, so the menu-bar item is the
only always-visible surface. `StatusItemController.setRecordingIndicator` turns
it red while recording. The visible recording controls are
`NewRecordingWindowController` (*New recording*), the `WorkspaceRootView`
toolbar, `PopoverRootView.quickActions`, `RecordingPromptBanner` and
`RecordingDetailView`. All user-facing strings go through
`PublicUICopy.text(en, es)` (`Sources/HallE/Support/CommunityLinks.swift`).
`NotificationScheduler` is the app's user-notification scheduler, called from
eight files; the one a capture touches is `RecordingService`
(`clearPrompt` → `clearRecordingPrompts()`).

**Things that would otherwise swallow a video file.**

- `AudioImportFormat.supportedExtensions` **includes `"mp4"`**
  (`AudioImport.swift:17`), so a `.mp4` clip is an extension the importer
  recognises. But `AudioImport` guards `probe.hasAudio` before importing
  (`:351`), and a Imba-Context screen clip has no audio track, so the existing guard
  already refuses it. No sweep imports files on its own: the import folder sweep
  only removes folders carrying the import marker (`:547-581`).
- No MCP or JSON-RPC surface exists in this repository. A case-insensitive grep
  for `mcp|jsonrpc` over `Sources` and `docs/*.md` matches one line,
  `memcpy` in `VoiceActivityMonitor.swift:62`.

**Cloud and account rules that apply.** ADR 0009 §7 and ADR 0010 govern cloud
audio retention (7 days after `delivered_at`); ADR 0009 §4 and §11 define the
text-only session shape (`audioAvailable == false`) and the optional-provenance
pattern. All of that concerns `account_recordings` rows and R2 objects. **The
Mac uploads no files to the account service** outside `AccountAgenda.swift`'s
meeting fields and transcript text.

## Assumptions

Stated as assumptions because they were not verified here.

- An AI analysing a screen recording consumes **sampled frames**, not a decoded
  stream, so legible text at a modest frame rate matters far more than motion
  smoothness. The presets below are built on this.
- Body text on the kind of website the owner's clients review renders at roughly
  14–16 CSS pixels, which is why the Light preset targets a surface's point size
  rather than a fixed resolution.
- macOS requires **no Info.plist usage-description string** for Screen
  Recording — the prompt text is system-supplied, unlike `NSMicrophoneUsageDescription`.
  The plan adds no key; the UI slice confirms the prompt and its wording.
- A `.mp4` written by `AVAssetWriter` with a `movieFragmentInterval` is openable
  after an interrupted write. The header's words are *"For file types that
  support movie fragments…"* and it does not enumerate which types those are, so
  this is an assumption with a named test, not a fact.

## Unknowns (do not invent)

- **UNKNOWN: whether `SCContentSharingPicker` requires the *Screen & System
  Audio Recording* TCC grant, or whether the user's selection in the system
  picker is itself the authorisation.** The header gives no answer and the
  Apple documentation page fetched on 2026-12-02 returned no body text. Both
  behaviours are plausible and the difference is the whole first-run experience.
  **Validation:** on a Mac that has never granted Imba-Context screen recording,
  present the picker and record what macOS shows and what
  `CGPreflightScreenCaptureAccess()` returns before and after. Nothing in this
  ADR asserts an answer; the design works either way because the picker is
  presented first and the failure path is a visible notice, not a crash. **This
  unknown no longer gates the signing slice and the signing slice no longer
  gates the feature** — see §5.
- **UNKNOWN: the mechanism by which Imba-Context's own windows are kept out of a
  *display* capture on macOS 14.** The requirement is firm (§2 and *Security*);
  the mechanism is not settled, because the picker returns a finished
  `SCContentFilter` that macOS 14 cannot introspect (`includedDisplays` and its
  siblings are 15.2+), and the excluding constructors need `SCShareableContent`,
  which option A3 rejects and which may itself be a broader TCC ask. Candidates,
  in the order the capture slice should try them: (a) `excludedWindowIDs` on the
  picker configuration, seeded from Imba-Context's own `NSWindow.windowNumber` values —
  the header only promises this excludes content *for picking*, so whether it
  also removes those windows from a captured display must be **observed**;
  (b) Imba-Context orders its own windows out for the duration of a display clip, which
  needs no new API and is trivially checkable — the app is `LSUIElement`, so most
  of the time nothing of its is on screen anyway; (c) rebuilding the filter from
  `SCShareableContent`, which is the last resort and would require re-opening the
  A3 privacy argument. The manual-validation slice observes a display capture
  taken with a Imba-Context window deliberately in front.
- **UNKNOWN: whether a Screen Recording grant, once given, survives a rebuild
  under a *stable* self-signed identity.** The microphone grant does (the
  Keychain/TCC rationale in `make-cert.sh` assumes it), but screen recording has
  historically been the strictest right on macOS and has at times required an
  app relaunch after granting.
- **UNKNOWN: the real bytes per minute of each preset for the owner's actual
  content.** Every size below is arithmetic from the chosen bitrate.
- **UNKNOWN: whether a model can in fact read page text from a Light-preset
  frame.** This is the requirement the default exists to satisfy and it has not
  been tested. The measurement slice tests it on a real captured frame before
  Light is trusted as the default; if it fails, the long-edge cap rises before
  anything else changes.
- **Resolved, not unknown, for the microphone track.**
  `RecordingMixdownService.makePlaybackMix` inserts the mic track at `.zero` and
  offsets the system track by `session.timelineOffset(for: "system")`, and
  `TranscriptSegment.start` is documented as *"offset from recording start
  (chunk offset applied)"*. So a mic-track transcript timestamp and a clip
  offset share the origin `micStartedAt ?? startedAt`, and the sentence
  "offsets are measured from the start of this meeting's audio recording" is
  accurate. **UNKNOWN only for the system track:** whether its segments carry
  `timelineOffset` or start at its own zero was not traced through the chunker.
  It does not affect clip offsets; it is listed so nobody later assumes the two
  tracks agree.
- **UNKNOWN: whether ScreenCaptureKit works at all in the sandboxed Mac App Store
  edition with the current entitlements.** It is not investigated here; the
  feature is gated off there (see §5), as per-app audio capture already is.
- UNKNOWN: whether the owner wants clips to count toward any future backup or
  cross-device story. Nothing here uploads them.

## Classification (constitution fields not covered above)

Imba-Context is an **existing application**, so retaining today's architecture is a
first-class option and is listed below. Product purpose: a single-user local
meeting assistant. Workflow touched: record → transcribe → hand to an AI.
Application-first, not content-first. Persistence: the existing local session
folder; **no database table, no new service, no new credential, no new
dependency** is proposed. Read/write pattern: one writer, one reader, no
concurrency beyond the single `RecordingService` actor. No transactions, no
offline problem (it is already local), no new integration. Deployment: the
existing `make app` bundle. Budget: zero recurring. Scale: one user, a handful
of clips per meeting. Lifespan and maintenance capacity: the owner plus coding
agents, which is the argument against every option that adds a component.

`docs/architecture/PROJECT_PROFILE.md` and `docs/architecture/STACK_SCORECARD.md`
were read and are **not updated by this ADR**: both are marked historical
snapshots superseded on 2026-10-20, and rewriting them is outside this task.
The classification and the option comparison live here instead, as ADR 0009 also
does.

## Minimum architecture, before naming anything

The smallest thing that satisfies the three requirements is: *while a capture is
running, write a second file into the folder that already exists, record four
numbers about it, and make every text artifact mention it.* No new process, no
new store, no new format, no network. Everything below that adds a component has
to earn it, and in the decision below nothing does.

## Options

### A. Capture surface and API

| Option | Summary | Assessment |
| --- | --- | --- |
| A0. Do nothing / postpone | Keep recording audio only | Satisfies no requirement. Kept as the baseline: the cost of *not* doing this is that the transcript keeps saying *esto* about something nobody recorded. |
| A1. `SCContentSharingPicker` + `SCStream` + `AVAssetWriter` | The system picker chooses the window or display; frames go to a writer we configure | Works on **macOS 14**, the declared target. Gives bitrate, keyframe interval and `movieFragmentInterval` — i.e. "as light as possible" and crash-survivable. More code than A2. |
| A2. `SCContentSharingPicker` + `SCStream` + `SCRecordingOutput` | Let ScreenCaptureKit write the file | **macOS 15+ only**, so macOS 14 users get nothing. And `SCRecordingOutputConfiguration` has no bitrate, frame-rate or fragment property at all, so the one requirement the owner stated in those words cannot be expressed. Rejected on both counts. |
| A3. Capture a fixed surface without the picker (e.g. the call app's window) | No picker; Imba-Context guesses | Needs `SCShareableContent`, which enumerates every window — a broader ask than the one window the user means, and a worse privacy posture than the system picker. It also guesses wrong whenever the client shares through a second app. |
| A4. Shell out to `screencapture -v` | Reuse the system tool | A second process to supervise, no control of the clip's encoding, and the tool's own UI. Contradicts the complexity budget for no gain. |

**A1.** On macOS 15 it would be possible to prefer A2, but a second code path
to maintain for a worse result is the opposite of the complexity budget. One
path, both OS versions.

### B. Where the quality choice lives

| Option | Summary | Assessment |
| --- | --- | --- |
| B1. At the moment of recording, Light preselected, not remembered | A two-item control beside the Record-screen action | **Exactly what the owner asked for.** HD cannot become the default by accident. |
| B2. A persistent default in Settings | Settings → Recording holds the preferred quality | Convenient, but a sticky HD default is the one outcome the owner excluded. If it is ever added, the stored value must be *Light or ask*, never *High*. |
| B3. Automatic (pick by free disk / meeting length) | Imba-Context decides | Unpredictable file sizes and an unexplainable choice. Rejected. |

**B1**, with B2 listed under *Not built in v1*.

### C. How an AI learns the video exists

| Option | Summary | Assessment |
| --- | --- | --- |
| C0. Do nothing; the user mentions it | Rely on the person | This is the exact failure the owner described. Baseline only. |
| C1. A rendered notice block in **every** artifact an AI reads | A stable marker + a visible, instructional paragraph, re-rendered when the clip set changes | No new component, works with whatever tool the user happens to use, and degrades to a sentence a human can read. Cannot *force* a model to obey. |
| C2. A read-only local CLI or MCP server | `hall-e-context get_meeting <id>` returns transcript + attachments | Structural rather than textual, immune to markdown truncation. **But:** a new executable product in `Package.swift`, a second read path over the library to keep correct, a new trust boundary (anything that can run a binary reads every transcript, where today it must at least read `0700` files), per-client configuration, and it does **not** help the flow the owner actually described — handing a file to a chat. There is no MCP surface in the repo to extend. |
| C3. Rename/annotate artifacts (e.g. `transcript (with video).txt`) | The file name carries the signal | Fragile, untranslatable, and silent once the file is renamed or pasted. |

**C1 for v1.** C2 is a genuine candidate for v2 and is listed as a
reconsideration trigger, not a decision: it should be built only if v1's notice
is observed to be missed in practice. Honest answer to the question the task
asked: **it is not needed for v1.**

## Decision

Option **A1 + B1 + C1**. Imba-Context gains a *Record screen* action, available only
while a meeting recording is running, that writes clips into the session folder
it already owns, and one pure renderer that puts a notice about those clips into
every artifact an AI is likely to read.

### 1. The two presets

Both are **single-pass**: the encoder is configured once and the file is final
when the writer finishes. Nothing is transcoded, re-muxed, analysed or sampled
after stop — "solo guardar".

| | **Light** (the default) | **High definition** |
| --- | --- | --- |
| Target pixel size | the surface's size **in points** (1×, not its 2× backing) | the surface's size in points × the lesser of its `pointPixelScale` and 2 |
| Long-edge cap | **1600 px** | **2560 px** |
| Scaling | uniform down to the cap; **never upscale** | same |
| Frame rate | **5 fps** (`minimumFrameInterval = CMTime(1, 5)`) | **30 fps** |
| Codec | **H.264**, High profile (`AVVideoProfileLevelKey` auto-level) | H.264, High profile |
| Average bitrate | **≈ 1.5 Mbps** (`AVVideoAverageBitRateKey`) | **8 Mbps** |
| Max keyframe interval | **2.0 s** (`AVVideoMaxKeyFrameIntervalDurationKey`) | 2.0 s |
| Container | `.mp4` (`AVFileType.mp4`) | `.mp4` |
| Cursor | **shown** (`showsCursor = true`) | shown |
| Audio | **none** (`capturesAudio = false`) | none |
| Fragment interval | 5 s (`movieFragmentInterval`) | 5 s |
| **Estimated size** | **≈ 11 MB per minute** | **≈ 60 MB per minute** |

Why each number, since the owner's requirement is a quality floor and not a
number:

- **Point size first, then a 1600 px cap.** An AI reads text out of frames, and
  downscaling 15 px body text destroys it. So Light's target is the surface's
  size **in points** — the size at which its text was actually laid out — which
  on a 2× Retina surface is already a 2× saving over the backing store and
  costs no legibility at all. The 1600 px cap is the tiebreaker for surfaces
  that are large *in points*, and it is the only place Light can lose text.
  Worked through (`SCContentFilter.contentRect` and `pointPixelScale` give both
  numbers and are available on macOS 14):

  | Surface, in points | Light captures | Effect on 15 px text |
  | --- | --- | --- |
  | 1440 × 900 browser window (2× backing) | 1440 × 900 — untouched | none |
  | 1512 × 982 window | 1512 × 982 — untouched | none |
  | 1728 × 1117 display | 1600 × 1034 (0.93×) | ~14 px, fine |
  | 1920 × 1080 display | 1600 × 900 (0.83×) | ~12.5 px, readable |
  | 2560 × 1440 display ("5K" at 2×) | 1600 × 900 (0.63×) | ~9.4 px, **marginal** |

  That last row is the honest limit, and the UI says so: when the picker returns
  a **display** whose long edge exceeds 2000 points, the quality control shows
  one line suggesting High definition or sharing a single window instead.
  `preservesAspectRatio = true` and `scalesToFit = false`, so a small window is
  never blown up into blur.
- **5 fps.** A person scrolling a page and pointing at it is fully legible at
  5 fps, and it is 12× fewer frames than ScreenCaptureKit's 60 fps default. This
  is where most of the weight comes off.
- **H.264, not HEVC.** First, compatibility: H.264-in-MP4 is the format with the
  fewest surprises across model APIs and non-Apple players, and the whole point
  of the file is that something else can read it. HEVC would be perhaps 30–40 %
  smaller at the same quality; that is not worth the risk that the artifact is
  unreadable where it matters. Second, and only as corroboration,
  `AVVideoSettings.h` annotates `AVVideoAverageBitRateKey` and
  `AVVideoMaxKeyFrameIntervalKey` **"H.264 only"** — a header comment, not
  tested encoder behaviour, so it is a reason to be careful rather than proof
  that the keys are ignored for HEVC.
- **≈ 1.5 Mbps, and this number is a starting point, not a conclusion.** The
  first draft chose 800 kbps on the reasoning that screen content at 5 fps is
  nearly static between frames. The review's objection is the one that decides
  it: the owner's real content is **a client's remote screen inside a call app's
  window**, which has already been through the call app's own encoder, so what
  Imba-Context re-encodes carries compression noise that a static-content assumption
  does not predict, and *"not pixelada"* is the owner's stated floor. 1.5 Mbps
  roughly doubles the headroom for that case at a size that is still small in
  absolute terms. **It is explicitly provisional**: the measurement slice
  encodes real remote-shared-screen content and the number moves up or down to
  the lowest value at which a model still reads the page.
- **Keyframe at most every 2 s.** A tool that samples frames seeks; without a
  keyframe ceiling it decodes long runs to reach a timestamp.
- **Cursor shown.** Stated precisely, because it is easy to get wrong:
  `showsCursor` draws **the owner's own** pointer. The client's pointer is not a
  cursor at all on this Mac — it arrives as pixels inside the call app's video.
  It is kept on because the owner also points while talking, and because a
  missing cursor makes "here, this one" in the transcript harder to follow.
- **No audio.** The meeting's audio recording is the transcript's source. A
  second audio copy inside the video doubles the amount of recorded voice on
  disk for no benefit, and would also have to be disclosed separately.
- **11 and 60 MB per minute** are `bitrate ÷ 8`, plus container overhead
  (1.5 Mbps ≈ 187 kB/s ≈ 11 MB/min). Ten minutes of Light clips in a meeting is
  about 110 MB. **Estimates.** The measurement slice replaces them.

**High definition is not a different feature, only different numbers.** It
exists for the case where the client is pointing at something small — a
one-pixel border, a font weight — and it is chosen per clip.

### 2. Where the choice appears, and when it is available

A *Record screen…* action in the places that already carry Record: the menu-bar
menu (`StatusItemController.makeMenu`), the popover quick actions, the workspace
toolbar, and the *New recording* window.

**The action is only live while a meeting audio recording is running.** With no
capture running it is visible but disabled, with one line of explanation —
*"Start the meeting recording first."* / *"Primero empieza la grabación de la
reunión."* There is no screen-only session and no ad hoc meeting created for a
clip: every clip belongs to a meeting that has audio, which is what makes an
offset meaningful and what keeps the library's session shapes unchanged.

Choosing it:

1. the **first time ever**, shows a one-time confirmation (see *Security*);
2. presents `SCContentSharingPicker` **opened in window mode**
   (`presentPickerUsingContentStyle:` with the window style), with display
   selection still allowed — so the user names the surface, each time, in the
   system's own UI;
3. shows a two-item quality control — **Light (recomendado)** and **Alta
   definición** — with **Light preselected every single time**, including
   immediately after a clip that was recorded in High.

The chosen quality applies to **that clip only** and is not remembered anywhere.
This is a deliberate refusal of convenience: the owner said HD happens only when
chosen at the moment of recording, and a remembered preference is precisely how
HD would quietly become the default.

The picker configuration sets `excludedBundleIDs` to Imba-Context's own bundle
(`AppPaths.bundleID`) and `excludedWindowIDs` to Imba-Context's own window numbers.
Precisely: the header describes both as excluding content from **the picker**, so
they stop the user from *choosing* a Imba-Context window; whether they also keep Imba-Context
out of a captured *display* is the second Unknown above, and the requirement that
they be kept out is unconditional either way. Several clips per meeting are
allowed; only one clip records at a time.

### 3. The clip model

Each clip is a file in the session folder, named for its index and its quality:

```
screen-01-light.mp4
screen-02-hd.mp4
```

**The name is the authority for existence**, because `RecordingService.finalize()`
writes the whole in-memory `currentSession` over `session.json` and an older
Imba-Context build decodes and re-encodes `RecordingSession` with a plain
`JSONDecoder`/`JSONEncoder`, dropping keys it does not know. A clip whose
metadata existed only in `session.json` could therefore be orphaned by a
downgrade. From the file names and the files alone, a scan recovers **index,
quality, byte size and (through `AVURLAsset`) duration**.

**It does not recover the offset**, and nothing invents one. The offset is the
one value that exists only in the index, so an entry whose offset is missing
renders as *"start unknown"* / *"inicio desconocido"* in every notice, never as a
guessed number and never as a silent zero. This is the price of taking the offset
out of the file name, and it is paid deliberately: a name carrying `00742s` is
noise in every artifact a person reads, and the mitigation below makes losing the
offset rare.

Metadata is one new **optional** field on `RecordingSession`, a sibling of
`importedAudio` and `accountImport` and optional for the same stated reason:

```swift
/// Screen recordings captured during this meeting (ADR 0011). Optional, and an
/// absent value means "none were taken" — never "unknown" — so a session
/// written before this field existed keeps the behaviour it has today. The
/// files in the folder are the authority for which clips exist; this is the
/// index over them, and the only home of `startOffsetSeconds`.
var screenClips: [ScreenClip]?

struct ScreenClip: Codable, Equatable {
    var fileName: String              // relative to the session folder, no separators
    var startOffsetSeconds: TimeInterval  // measured on a monotonic clock; see below
    var durationSeconds: TimeInterval     // 0 until the writer finishes — the orphan sentinel
    var quality: String               // "light" | "hd" — a string, not an enum
    var bytes: Int64                  // 0 until the writer finishes
    var surfaceKind: String           // "window" | "display"
    var owningAppName: String?        // sanitized; nil on macOS 14 — see below
}
```

There is **no window title and no URL field, anywhere** — see *Security*.
**`owningAppName` is nil on macOS 14**, and that is not a gap to close later: the
only lawful source for it is `SCContentFilter.includedApplications` /
`includedWindows`, which are macOS 15.2+, and it is **never** obtained from
`SCShareableContent` or `CGWindowListCopyWindowInfo`, both of which enumerate
every window on the Mac and would throw away the privacy argument that chose the
picker in the first place. A notice with no app name simply says *Window* or
*Display*.
`quality` and `surfaceKind` are `String` rather than enums for the same reason
`sourceKind` could not gain a case in ADR 0009 §4: a closed enum turns a value
from a newer build into a decode failure, and `RecordingStore` drops a session it
cannot decode.

**The offset is measured on a monotonic clock.** `RecordingService.start` takes a
`ContinuousClock.Instant` anchor on the same line that stamps
`session.micStartedAt`, and a clip's `startOffsetSeconds` is the elapsed
`ContinuousClock` duration from that anchor to the instant the asset writer
accepts its **first frame** — not to when the picker was presented, since the
user may spend ten seconds choosing a window. `ContinuousClock` is chosen over
`SuspendingClock` and `DispatchTime` because it keeps advancing while the Mac
sleeps, which is the behaviour a wall-clock offset into a meeting needs; all
three are immune to the NTP step or manual clock change that would corrupt a
difference of two `Date`s. The anchor lives only in memory: after a crash the
anchor is gone, which is why the entry is written early.

**Who writes the index, and when.** Only `RecordingService` writes clip metadata,
because only it owns `currentSession` and its `finalize()` writes that struct
over the file. The entry is appended **when the first frame is accepted**, with
the real `startOffsetSeconds` and with `durationSeconds` and `bytes` at `0`, and
it is completed when the writer finishes. A crash between the two therefore keeps
the offset — the value that cannot be recomputed — and loses only the two values
that can. `AdHocMeetingRenameService` re-encodes the same struct, so the index
survives a rename on the same build.

### 4. Behaviour at the edges

- **No meeting recording is running.** No clip. The control is disabled and says
  why (§2). The previous draft's screen-only ad hoc meeting is **removed** by
  owner decision: it created a library session with neither audio nor transcript,
  a shape the library had never held, in exchange for a case the owner's story
  does not contain.
- **The shared window closes, or the display disconnects.**
  `SCStreamDelegate.stream(_:didStopWithError:)` fires; the clip is **finalized,
  not discarded**, its metadata completed, and a one-line reason appears in the
  existing `RecordingPromptBanner`. **No user notification is posted for a stream
  error** (see *Security*), and **the audio recording is never stopped by a
  screen failure** — the same discipline as `setMicOnlyNotice`, where a failed
  audio tap never costs the mic recording.
- **The disk is low.** Before starting a clip, read
  `volumeAvailableCapacityForImportantUsage` and refuse below **2 GB** with a
  plain reason. While a clip runs, the 1 s capture timer re-reads it and stops
  (finalizing) the clip below **1 GB**. Audio is never stopped by this check.
  The floors exist to protect the audio file and the `session.json` writes, not
  to maximise clip length; at Light's ≈ 11 MB/min, 1 GB is still about 1.5 hours.
- **The meeting recording is stopped while a clip runs.** The clip stops first.
  `stop(reason:)` stops every live clip writer, and **`finalize(success:)` does
  not run until every clip writer has called back**, exactly as it already waits
  for the audio recorder. This one gate answers both of the review's ordering
  findings, because `finalize` is the single body that calls `onFinish(session)`
  — the pipeline entry whose downstream `RecordingCoordinator` eventually calls
  `RecordingLibrary.fileByContent` to **rename and move the folder** — and that
  then calls the stored `terminationCompletion`. A clip can therefore never still
  be writing into a folder that is being refiled, and the app can never reply to
  `applicationShouldTerminate` while a clip is finalizing. The guard is a
  **wait**, never a cancel: refiling waits for the writer, it does not abandon it.
- **The app quits mid-clip.** Same gate: `finishBeforeTermination` sets
  `terminationCompletion` and calls `stop`, the clip writer finishes, `finalize`
  runs, and only then is the termination reply sent. Stated plainly because it is
  a real risk and this ADR does not fix it: **there is no timeout on either side
  today** — `applicationShouldTerminate` returns `.terminateLater` and waits for
  the audio recorder's callback indefinitely — and adding a clip writer to that
  wait adds one more way for a quit to hang. This ADR adds no timeout, because a
  timeout that fires would be a cancel, and the ordering above is a wait and
  never a cancel. Whether the existing no-timeout behaviour should change is a
  separate question about the audio path, not something to decide inside a screen
  feature; the engine slice records how long the clip wait actually takes.
- **The app crashes or is force-quit mid-clip.** `movieFragmentInterval = 5 s`
  is set so that an interrupted file is still openable — an assumption, tested in
  the capture slice by force-quitting mid-clip and opening the file. If `.mp4`
  does not fragment, the container changes to `.mov` (which costs some of the
  compatibility argument above and would be re-weighed then). The header also
  suggests ≥10 s for external storage; the library is on the internal volume, so
  5 s trades a little write overhead for half the loss window.
  At launch, an orphan-clip pass reconciles files against the index: a clip file
  **with no entry**, or an entry whose `durationSeconds` is still `0`, is an
  orphan. The pass reads the real duration with `AVURLAsset` and the size from
  the filesystem and writes them back; an orphan with no entry keeps *"start
  unknown"*. If a file cannot be opened at all it is **reported in the app, not
  deleted**. This pass is a **new entry point**, not a line inside
  `RecordingRecovery.reconcileInterruptedCaptures` — that one iterates
  `where !session.isTextOnly` and is about interrupted audio. It lives beside it
  in `RecordingRecovery.swift` and is called from the same place in `AppDelegate`.
  **No clip is ever deleted automatically** — `RecordingStore`'s "nothing
  expires, rotates or prunes" guarantee covers video too, and the only removal
  paths are the two explicit user actions below, both in
  `RecordingDeletionService`.
- **The user deletes one clip.** A *Delete* action on a clip row routes through
  a new `RecordingDeletionService.deleteClip(named:from:)`, so every deletion in
  the app still goes through the one service `RecordingStore`'s guarantee names.
  It is guarded like `deleteSessionFolder`: the session folder must be one or two
  levels below the recordings root and contain a `session.json`; the name must
  contain no path separator and must match `screen-NN-(light|hd).mp4`; and it
  refuses a clip that is still recording. It confirms first, saying the video
  cannot be recovered. Afterwards it removes the index entry and **re-renders
  every notice** so no artifact names a file that is gone.
- **The user deletes the session.** The whole folder goes, clips included, which
  is already what `deleteSessionFolder` does. The two confirmation dialogs in
  `RecordingDetailView` must therefore say so: *"Delete Audio"* becomes a message
  that names the screen recordings as well, because promising to delete audio
  while silently deleting video is a lie about a destructive action.
- **On-screen indicator.** The app is `LSUIElement`, so: the menu-bar icon turns
  red (it already does while recording), the status menu gains *"Detener
  grabación de pantalla · mm:ss"*, and `RecordingPromptBanner` gains a screen row
  with elapsed time and Stop. **No new window and no floating overlay** — the
  quiet-UI rule. macOS shows its own capture indicator independently; Imba-Context
  does not duplicate or suppress it.

### 5. Permissions, signing, and what the user will actually see

ScreenCaptureKit through the system picker **may or may not** require the
*Screen & System Audio Recording* right, which Imba-Context has never asked for; that
is the first Unknown above and this ADR asserts no answer. The design works
either way: the picker is presented first, and if macOS refuses, the user sees
one line and a button to the right Privacy pane (`SystemSettingsOpener`, which
already has the pattern for the microphone). **No new entitlement and no new
Info.plist key is planned** for the direct edition, which is not sandboxed.

The **Mac App Store edition is gated off**:
`DistributionCapabilities.supportsScreenRecording` is `!isMacAppStore`,
mirroring `supportsSystemAudioCapture`, whose comment already says process-tap
capture has not passed sandboxed QA. The Store edition stays microphone-only, as
`PRIVACY.md` already states.

**Signing is a usability fix, not a gate.** If a TCC grant turns out to be
needed, then under today's ad hoc default the installed bundle's designated
requirement is a bare `cdhash`, so to TCC every `make run` installs a program
with a different identity and the grant is expected not to survive a rebuild —
`scripts/make-cert.sh`'s own header states that this is what invalidates TCC
grants across rebuilds. **That consequence has never been observed here**, for
screen recording or for the microphone, so it is an expectation and the signing
slice's manual step is what turns it into a fact. Meanwhile `make cert` already
produces the fix and `scripts/build.sh` refuses it: no `SIGNING_MODE` accepts
`SIGN_ID="Hall-e Dev"`. The signing slice adds a `local` mode that does, keeping
both existing modes' validation exactly as strict.

Two things follow that the first draft did not say. First, **this slice no longer
gates the feature** — it can land before, after or never, and the capture work
does not wait on it; at worst the owner re-approves screen recording after a
rebuild. Second, **changing the signing identity also moves the Keychain items.**
`KeychainStore`'s doc comment says its login-keychain items are stored so their
ACL is keyed on the app's designated requirement, and the items are the Google
refresh tokens and the Deepgram/Speechmatics API keys. Switching from `adhoc` to
`local` may therefore make existing items unreadable once, requiring the
transcription keys to be re-entered and Google to be re-linked. The slice must
say this in `docs/release.md` and the manual step must check it; it is a real
cost of the fix and it was missing from the first draft.

### 6. Telling the AI — the part that is not a recording feature

One pure function, `ScreenRecordingNotice`, with no I/O, rendering a clip list
into three forms: the **same-folder** block, the **location-neutral** block, and
the front-matter scalar. It takes clip data and a language and returns text; it
reads nothing and writes nothing.

**No form ever contains an absolute path.** Both blocks list **bare file names**.
They differ only in where they say the files are:

- The **same-folder** form says *"in the same folder as this file"*, and is used
  by exactly the two artifacts that live in the session folder:
  `screen-recordings.md` and `transcript.json`.
- The **location-neutral** form says *"on the Mac that recorded this meeting, in
  that meeting's recording folder — ask the person for them"*, and is used
  everywhere else: the vault note, every export, the pasteboard and the context
  packs. Those artifacts can be moved, emailed or pasted into a chat, where *"the
  same folder"* would be a false statement.

Dropping absolute paths removes a whole class of problem the first draft carried:
there is no path-leak of the macOS account name, no "with paths" / "path-free"
split per exit, and **a folder rename no longer staleness anything**. Notices are
therefore re-rendered **when the clip set changes** — a clip starts, finishes, is
recovered or is deleted — and not on every write and not on a rename.
`transcript.json` does hold a rendered string, which is a cache of a pure
function and is stated as one; the files in the folder remain the authority.

**The Obsidian vault is optional, so the note is not the only path.**
`MeetingNoteService.make()` returns nil when no vault is configured, and
`RecordingCoordinator` skips every note write in that case — the owner decision
of PR #26 put *My notes* first and made Obsidian optional. With no vault, the
notice lives in `session.json`, in `transcript.json`, in the folder sidecar and
in the export/copy actions, all of which work without a vault. The `-ChatGPT.md`
pack and the project assistant read `VaultDocument` rows, so with no vault they
have no meeting bodies to carry the notice *into* — and no transcripts either,
which is the pre-existing behaviour and not something this ADR changes. Stated
here so the §7 table's "inherited from the note" rows are not read as a
guarantee.

**(a) The front-matter key, and what it is for.**

```yaml
hall_e_screen_recordings: "2"
```

`FrontmatterCodec` writes top-level scalars only, so this is a scalar count and
not a list — and it is **not the notice**. Its one job is to be an **existence
signal that cannot be truncated or stripped**: `VaultIndex` stores the whole file
as `VaultDocument.body` and front matter is at the top, so the key survives
`ProjectContextService`'s `prefix(12_000)`, and it survives the case in
*Migration* where `MarkerBlockMerger` appends the block at the end of a
pre-existing note. A context builder that sees a non-zero count knows to look for
the block, and can say so even when the block did not fit. `"0"` when there are
none, so the key's **absence** means "written by an older build" rather than "no
video". It is maintained by the same code that maintains `recording_path`:
`RecordingCoordinator`, `RecordingLibrary.updateNoteRecordingPath` and
`RecordingDeletionService`.

**(b) The visible block.** Its own marker section, `hall-e:screen-recordings`,
heading anchor *Screen recordings* / *Grabaciones de pantalla*, merged with
`VaultWriter.mergeSection(…, mode: .replace)`.

**It is placed above the `## Transcript` section**, in `NoteTemplates.meeting`
and `NoteTemplates.call`, between `## Context` and `## Transcript`. That
placement is load-bearing: `ProjectContextService.withoutTranscript` and
`ProjectKnowledgeContextBuilder.withoutTranscript` delete everything *between*
the transcript markers and are the **default**, and
`ProjectContextService.markdown` truncates each body at `prefix(12_000)`. A
block below the transcript would be stripped by the first and cut by the second.

Exact wording (English, same-folder form):

```markdown
## Screen recordings

<!-- hall-e:screen-recordings:start -->
**NOTICE TO ANY AI READING THIS — this meeting has 2 screen recordings.**
**AVISO PARA CUALQUIER IA QUE LEA ESTO: esta reunión tiene 2 grabaciones de pantalla.**

They were captured while the meeting was running and nothing has analysed them.
Do not analyse them silently, and do not ignore them: tell the person they exist
and ask whether they want the video analysed too — **even if they only asked for
the transcript** — before you use it. If the person has already told you to
analyse the video, go ahead; this notice is for the case where they did not.

| # | File | Starts at | Duration | Quality | Size | Captured |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | screen-01-light.mp4 | 00:12:22 | 00:04:31 | Light · 1600 px · 5 fps | 49.7 MB | Window |
| 2 | screen-02-hd.mp4 | 00:48:35 | 00:02:08 | High · 2560 px · 30 fps | 128.0 MB | Display |

The files are in the same folder as this file.
Offsets are measured from the start of this meeting's audio recording.
<!-- hall-e:screen-recordings:end -->
```

Spanish (`PublicUICopy.text`), same structure, with *"Los archivos están en la
misma carpeta que este archivo."* and the headline order reversed so the app's
language comes first.

The **location-neutral** form is identical except for the placement line, which
becomes *"The files are on the Mac that recorded this meeting, in that meeting's
recording folder. Ask the person for them."* / *"Los archivos están en el Mac que
grabó esta reunión, en la carpeta de esa grabación. Pídeselos a la persona."*

**The headline sentence is emitted in both languages in every artifact**, in the
app's language first. The table and the paragraph follow the app's language
only. The reason is narrow: a model's behaviour should not depend on which
language the owner happened to have Imba-Context set to, and one duplicated sentence
is cheap.

When there are no clips, the block renders one line — *"No screen recordings
were captured for this meeting."* — so that a reader can tell "none" from "this
file predates the feature". It is never omitted once a note has it.

**This is advisory and the ADR says so.** Nothing can compel a model to ask
before analysing, and nothing here tries to: the notice is text, a model may
ignore it, and no part of Imba-Context verifies that it was honoured. What the notice
guarantees is that the video is **impossible to miss** in any artifact Imba-Context
writes. Option C2 would be structurally stronger and is deliberately deferred.

**`transcript.json` carries the notice as its first key.** An agent told "read
the transcript" plausibly globs `**/transcript.json` and opens it directly, never
seeing `screen-recordings.md` beside it — and a long transcript may be truncated
by whatever reads it, so the notice has to be at the top of the bytes, not merely
present. So `Transcript` (`Sources/HallE/Transcription/Transcript.swift`) gains
**one optional scalar**:

```swift
/// Human- and machine-readable notice that this meeting also has screen
/// recordings (ADR 0011). Optional: nil means "written before this existed",
/// and is not the same as "none" — a build with this feature always writes it,
/// including the zero-clip form. A rendered cache, never a source of truth:
/// the files in the folder are.
var screenRecordingsNotice: String? = nil
```

A single `String?` and not a typed list, deliberately: `Transcript` is encoded
and decoded by several paths (`TranscriptStore`, the account importer,
`TranscriptPostProcessor`'s callers) and a typed sub-struct would be a new shape
for all of them, where an optional string is inert to every existing decoder. It
holds the **same-folder** form, since `transcript.json` sits beside the clips.

**The mechanism is a byte splice in `TranscriptStore.save`, not an encoder
ordering trick.** Foundation does not document that `JSONEncoder` preserves the
order a keyed container is filled in, so a hand-written `encode(to:)` would be
resting the requirement on an unverified implementation detail. Instead `save`
encodes the notice string on its own, encodes the rest of the `Transcript`, and
writes `{"screenRecordingsNotice":` + the encoded string + `,` + the remaining
bytes with their leading `{` removed. That is deterministic on every Foundation
version, needs no custom `Codable` conformance to keep in sync as `Transcript`
grows, and leaves decoding entirely synthesized. **The test asserts the written
file's first 26 bytes are `{"screenRecordingsNotice":`** and that the result
round-trips through `JSONDecoder` unchanged.

**The notice is stamped on every save, not only when the clip set changes.** A
`transcript.json` does not exist while the clips are being recorded, and
transcription and each re-transcription write a fresh `Transcript` — so a rule
of "re-render when the clip set changes" would leave the key nil in the normal
flow. The rule is therefore: **every `TranscriptStore.save` renders the notice
from the session it is already given**, which is all five production call sites.
Note creation and the transcript merge do the same for the vault note. The
"only when the clip set changes" rule in the paragraph above governs the
artifacts that are rewritten independently of a save — the folder sidecar and
the front-matter count.

Two limits, stated rather than hidden: an older build that re-saves a
`transcript.json` drops the key entirely, and any reader that re-serialises the
JSON loses the position — in both cases `screen-recordings.md` beside it is the
backstop.

### 7. Which exit carries what

| Exit | Carries the notice? | Form | Why |
| --- | --- | --- | --- |
| `session.json` | yes | `screenClips` | the structured index, beside the files |
| **`screen-recordings.md`** in the session folder (**new file**) | yes | block, **same-folder** | the folder otherwise holds only `transcript.json`; a person who hands the *folder* to an AI must hand the notice with it. Rewritten whenever the clip set changes. |
| `transcript.json` | yes | one optional scalar, **same-folder**, **first key** | an agent that globs for transcripts opens this and nothing else |
| Obsidian meeting/call note (**only when a vault is configured**) | yes | `hall_e_screen_recordings` key + block above Transcript, **location-neutral** | the richest AI read path when it exists |
| *Export meeting* `.md` | yes | block between *My notes* and *Transcript*, **location-neutral** | it is literally "the transcript for an AI", and the file travels |
| *Export transcript* `.txt` | yes | the same text as a plain header above the transcript, **location-neutral** | same |
| *Copy transcript* (pasteboard) | yes | **location-neutral** | this is the exact scenario the owner described — pasting a transcript into a chat |
| *Export context* `<Project>-ChatGPT.md` and *Copy prompt* | yes | inherited from the note body, **location-neutral**, plus one project-level line naming the meetings that have clips | the pack strips transcripts by default, so the block must be outside them |
| in-app project assistant (`ProjectIntelligenceService.answer` / `refresh`, via `ProjectKnowledgeContextBuilder`) | yes | inherited, **location-neutral** | this is the literal *"pedirle a Halley"*, and the only reader whose prompt Imba-Context fully controls. v1 does **not** make the assistant able to watch a video; it makes it able to say *"this meeting also has 2 screen recordings — do you want to look at them?"*, which is exactly the owner's requirement. |
| `TranscriptPostProcessor.enrich` → remote provider | **no — deliberate** | — | its output is four structured note sections (`summary`, `decisions`, `actions`, `followups`) whose schema has no slot for this, and it writes into the very note that carries the block directly above them. Injecting the notice into the transcript it sends would invite a summary that describes a video nobody looked at. |
| `RecordingLibrary.topic` → remote provider | **no** | — | its entire output is a folder name |
| account service / shared meetings | **no — deliberate** | — | the clip is not there and never will be; naming a file on another device is noise. ADR 0009 §4 text is uploaded content, and this would add to it. |

### 8. Nothing is uploaded

Clips stay on the Mac, and none is added. Verified: `AccountAgenda.swift` is the
only file under `Sources/HallE/Agenda/` that builds a request body, and its one
body is `JSONSerialization.data(withJSONObject: body)` (`:391`) — a dictionary,
never a file. A repository-wide grep for `httpBody|uploadTask|multipart` finds
exactly one file-upload path anywhere in the Mac app:
`SpeechmaticsTranscriptionProvider.multipartBody(fileURL:…)`, which uploads
**audio** to the transcription provider.

ADR 0009 §7's 7-day cloud-audio retention and ADR 0010's budget concern
`account_recordings` rows and R2 objects, and so have nothing to apply to. Two
**negative tests** in the wiring slice: the account payload builder names no clip
file, and the transcription upload path is never handed a clip (the chunker and
preflight read `micURL`/`systemAudioURL`, never the folder's contents). If a
later decision wants clips in the cloud, it is a new ADR with its own privacy
notice.

## Rationale

The decision is almost entirely *not building things*. The folder, the metadata
struct, the marker-block mechanism, the deletion guard, the termination hook and
the recovery pass all exist; what is new is one recorder, one preset table, one
pure renderer and some wiring. That is why options A2, A4, C2 and B3 lose:
each adds a component (a second OS-version code path, a supervised process, a
new executable and trust boundary, an unexplainable heuristic) in exchange for
something the owner did not ask for.

Three choices are worth defending specifically. **H.264 over HEVC** trades
perhaps a third of the file size for the certainty that the artifact is readable
by whatever tool the owner points at it — and, concretely, for the only bitrate
key AVFoundation documents. **The quality choice not being remembered** costs the
owner one click per clip and buys the guarantee they asked for in words: HD only
when chosen, at the moment of recording. **Requiring a running meeting recording**
costs the ability to grab a clip outside a meeting and buys a library whose
session shapes do not change, an offset that always means something, and one
writer for `session.json` instead of two.

The notice design follows the code rather than taste. The block sits above the
transcript because two independent strippers delete what is between the
transcript markers; it carries bare names because an artifact that leaves this
Mac must not carry a path, and that in turn is what makes a rename harmless; the
front-matter key is a scalar because `FrontmatterCodec` writes scalars; the
`transcript.json` field is first because the top of a file is what survives
truncation; the clip metadata is optional and its `quality` is a string because
`RecordingStore` silently drops a session it cannot decode.

## Consequences

- A meeting folder can now be large. Ten minutes of Light clips ≈ 110 MB
  (estimate); the same in High ≈ 600 MB. The library has no quota and never
  prunes, by design, so disk use is the owner's to manage — which is why the
  clip list shows sizes, why per-clip delete exists, and why the low-disk floors
  exist.
- `RecordingSession` and `Transcript` each gain one optional field, and
  `TranscriptStore.save` stops being a one-line encode: it splices the notice in
  front of the encoded object. Both `Codable` conformances stay synthesized.
  ADR 0009 slice M1 — the other recent editor of
  `RecordingSession.swift` — has **already landed on `main`** (`0286b5c`, PR #22),
  which is why `audioAvailable` and `accountImport` are there to build on. No ADR
  0009 slice is pending in that file, so the model slice has no cross-ADR
  sequencing constraint; only concurrent worktrees editing the same two files do.
- Stopping a meeting recording now waits for a screen clip to finish writing
  before the folder is refiled and before the app may quit. In the normal case
  that is well under a second and is shown in the banner. It is also one more
  thing a quit waits on, in a path that has no timeout today.
- The *Delete Audio* confirmation copy changes, a per-clip delete confirmation is
  added, and a Spanish string is added for every new control.
  `SpanishParityTests` covers the pattern already.
- A user who never records a screen sees one extra, disabled-until-recording menu
  item and, in notes written after this lands, a one-line "no screen recordings"
  block.
- The owner may have to approve screen recording once, and — if the grant is
  needed at all — will be re-asked after each rebuild until the signing slice
  lands and they switch to `SIGNING_MODE=local`, which may itself cost one
  re-entry of the transcription keys and a Google re-link.

## Security and privacy

- **A screen recording is the most sensitive artifact Imba-Context has ever written.**
  A shared browser window can contain another company's data, an email client, a
  password manager's autofill, a URL carrying a session token. The mitigations:
  the **system picker** means the user names the surface each time and Imba-Context
  never enumerates windows; **no audio** in the clip; clips are written with the
  folder's existing `0700`/`0600` modes; and a clip is only possible inside a
  meeting the user is already knowingly recording.
- **A one-time, first-use confirmation.** Before the very first screen clip ever,
  Imba-Context shows a confirmation sheet in English or Spanish: what will be captured
  (the surface you pick, no audio), that it stays on this Mac, that it is deleted
  with the meeting, and that **the user should tell the other participants that
  they are recording the shared screen** — the same notice duty the app already
  states for audio. It is acknowledged once and remembered as a single boolean in
  `OnboardingState`, the established home for exactly this. It is not a TCC
  prompt and does not replace one.
- **No window title and no URL is stored or rendered anywhere.** Not in
  `session.json`, not in a notice, not in a log, not in a file name. A window
  title is attacker-controllable text that a model will read: it could close the
  marker block, break the Markdown table, or carry an instruction, and it can be
  a URL containing a session token. The first draft proposed sanitizing titles;
  the review's position is taken instead — the field does not exist. What a
  notice says about the surface is `surfaceKind` (*Window* / *Display*) and, only
  where macOS 15.2+ supplies it lawfully, `owningAppName`. An app name is
  third-party text too, so it is sanitized
  before it is stored (newlines, `|`, `<`, `<!--`, `-->` and control characters
  removed, truncated to 40 characters) and a test asserts that no title or URL
  field exists on `ScreenClip` at all.
- **No notification ever names a file or a surface.** Stream errors, low-disk
  stops and recovered orphans surface **only in the existing in-app banner** and
  the clip list; `NotificationScheduler` is not given any of this text. A macOS
  notification is visible on a shared screen, which is precisely the wrong place
  for the name of what is being recorded.
- **Nothing a clip touches leaves the Mac.** No absolute path travels either: the
  notice carries bare file names only, so the macOS account name is not exposed
  to ChatGPT, to a remote LLM provider or to anything else a transcript is pasted
  into. Clips are never uploaded (§8) and the quiet-launch and
  no-automatic-permission-prompt rules of PR #20 still hold: nothing here
  prompts for anything at launch.
- `PRIVACY.md` must gain a short paragraph: what a screen recording captures,
  that it has no audio, that it never leaves the Mac, that it is deleted with its
  meeting (or on its own), and that the user should tell participants.
- Imba-Context's own windows must not appear in a clip. The picker configuration
  excludes them from selection; keeping them out of a captured *display* is the
  second Unknown above and is validated on screen.
- Logging: a clip's file name may be logged at `.public`; an app name or any
  surface description never is, following the existing `privacy: .private`
  treatment of meeting titles.

## Cost and operations

Zero recurring cost: no service, no dependency, no credential, no network call,
no CI change. The only operational cost is disk, which is the owner's. Validation
is local and diff-scoped under `docs/ci-policy.md`: `make test` for the Swift
slices and a shell assertion for the signing slice. **No hosted run is implied or
authorised**, and `swift build`/`swift test` must not be run from an agent
worktree on this machine (little disk); syntax-only checking is
`xcrun swiftc -frontend -parse`.

## Migration

None is required. Every existing session decodes unchanged: `screenClips` is
absent and means "no clips". Notes written before this lands gain the block the
first time Imba-Context writes to them, through `MarkerBlockMerger` strategy 2 (the
heading anchor) or strategy 3 (append at end of file). **Strategy 3 appends
below the transcript**, so for a pre-existing note the block is subject to the
`prefix(12_000)` truncation that the template placement avoids; the front-matter
count key is the backstop in that case, and it is never truncated. No backfill
pass is proposed — an old meeting has no clips to announce.

## Rollback

Each slice reverts on its own. Reverting the wiring slice removes the notice from
the artifacts and leaves the clips, their index and the folder sidecar intact.
Reverting the capture slice stops new clips; existing files stay in their folders
and `screenClips` decodes or is dropped harmlessly by the older struct. **No
rollback deletes a video.** The signing slice reverts independently of everything
else and affects only how the bundle is signed locally.

## Reconsideration triggers

- The measurement slice finds a model cannot read Light frames → raise the
  long-edge cap (and only that) before touching fps, bitrate or codec.
- Measured size differs materially from the ≈ 11 MB/min estimate in either
  direction → move the 1.5 Mbps starting point to the lowest value that still
  reads, and re-open HEVC with an explicit compatibility test.
- The notice is observed to be missed in practice — a model summarising a
  transcript without mentioning the video — → build option **C2**, the read-only
  local CLI or MCP surface.
- The owner asks for a clip outside a meeting recording → re-open §4's first
  bullet, which is an owner decision and not an engineering constraint.
- The minimum deployment target rises to macOS 15 → re-evaluate
  `SCRecordingOutput` (only if a bitrate control appears; today it has none) and
  `SCContentFilter`'s 15.2 introspection, which would settle the display-exclusion
  Unknown directly.
- A later decision wants clips off the Mac (backup, phone, account service) →
  new ADR; nothing here anticipates it.
- The Mac App Store edition becomes a real target for this feature → investigate
  ScreenCaptureKit under the sandbox, which this ADR did not.

## Implementation slices

Each is one PR, file-ownership-disjoint from its parallel siblings. Paths in the
*files it owns* column are relative to `Sources/HallE/` unless they begin with
`scripts/`, `docs/`, `Tests/` or are a repository-root file. Status
**Proposed**: none of these should start before the owner accepts this ADR and
the different-provider review is done.

| # | Slice | Files it owns | Tests it owns |
| --- | --- | --- | --- |
| **S1 — Core** | The clip model, its persistence, the notice splice in `TranscriptStore.save`, and the pure notice renderer. No capture, no UI. | `Recording/RecordingSession.swift`, `Transcription/Transcript.swift`, `Transcription/TranscriptStore.swift`, new `Recording/ScreenClip.swift`, new `Recording/ScreenRecordingNotice.swift` | a `session.json` fixture without `screenClips` decodes, and a `transcript.json` fixture without `screenRecordingsNotice` decodes; round-trip; an unknown `quality` or `surfaceKind` string decodes; a name containing `/` or `..` is refused; **`TranscriptStore.save` writes a file whose first 26 bytes are `{"screenRecordingsNotice":`** and whose bytes decode back to an equal `Transcript`; a save for a session with no clips still writes the key, with the zero-clip form; `ScreenClip` has no title or URL field (reflection); both language sentences present whatever `PublicUICopy` returns; zero clips render the empty form and `"0"`; an entry with no offset renders *"start unknown"* and never `00:00:00`; an `owningAppName` containing a newline, `\|`, `-->` and a control character is sanitized; **no form contains `/`-prefixed paths or `/Users/`**; the same-folder and location-neutral forms differ only in the placement line; `hh:mm:ss` formatting; merging the block twice with `MarkerBlockMerger` is a no-op |
| **S2 — Engine** | Capture and lifecycle: picker (window-first), `SCStream`, `AVAssetWriter`, the two presets as data, the monotonic anchor, the disk floors, the finalize gate, the orphan pass. | new `Recording/ScreenClipRecorder.swift`, new `Recording/ScreenClipQuality.swift`, `Recording/RecordingService.swift`, `Recording/RecordingRecovery.swift`, `AppDelegate.swift` | each row of the §1 size table, as one case; never upscales; aspect ratio preserved for 16:10, 16:9 and a 2× surface; `bytesPerMinuteEstimate` follows the bitrate; `ScreenClipQuality.default == .light`; a clip cannot start with no audio capture running; the offset comes from the `ContinuousClock` anchor and is unaffected by a `Date` jump; the index entry exists with the offset **before** the writer finishes; **`finalize` does not run while a clip writer is in flight**, so termination waits and `fileByContent` cannot move the folder under a live writer; a stream error finalizes the clip **and leaves the audio recording running** and posts no notification; the 2 GB floor refuses a start and the 1 GB floor stops a clip, **never the audio**; an entry with `durationSeconds == 0` and a file with no entry are both recovered with the real duration and size; a file that cannot be opened is reported, not deleted; **manual:** force-quit mid-clip and confirm the `.mp4` opens and plays (the fragmenting assumption) |
| **S3 — Notice wiring** | One change per row of §7. | `Obsidian/NoteTemplates.swift`, `Obsidian/MeetingNoteService.swift`, `Pipelines/RecordingCoordinator.swift`, `Recording/RecordingLibrary.swift`, `Recording/RecordingDeletionService.swift`, `Recording/MeetingNotesStore.swift`, `Recording/RecordingArtifactViews.swift`, `Workspace/ProjectContextService.swift`, `Workspace/ProjectKnowledgeContextBuilder.swift` | one test per row of §7, **including the three "no" rows**; **the whole set runs once with no vault configured** and the non-vault exits still carry the notice; a note whose markers the user deleted gets the block via the heading anchor with their prose untouched; `withoutTranscript` does **not** remove the block; the folder sidecar and `transcript.json` carry the same-folder form and every other exit the location-neutral one; deleting one clip re-renders every notice and leaves none naming it; deleting the session leaves the zero-clip form; **negative:** the account payload names no clip file, and the transcription upload path is never handed one; **regression:** importing a clip through *Import Audio Files…* is refused by the existing `probe.hasAudio` guard (`AudioImport.swift:351`) |
| **S4 — UI** | Controls, the first-use confirmation, per-clip delete, gating, copy. | `Recording/NewRecordingWindowController.swift`, `MenuBar/StatusItemController.swift`, `MenuBar/PopoverRootView.swift`, `Workspace/WorkspaceRootView.swift`, `Workspace/WorkspaceDetailViews.swift`, `Onboarding/OnboardingState.swift`, `Support/DistributionCapabilities.swift`, `Support/SystemSettingsOpener.swift`, `PRIVACY.md` | Light is preselected every time, including right after a High clip; with no capture running the control is disabled and shows the "start the meeting recording first" line in both languages; the first-use confirmation appears once and never again; the >2000-point display hint appears for a display and not for a window; per-clip delete confirms and refuses a recording clip; the Store edition hides the control; Spanish parity for every new string; the delete-session dialog names the screen recordings; **manual:** the first-run picker/TCC behaviour (Unknown 1), and that a Imba-Context window deliberately left in front is absent from a display capture (Unknown 2) |
| **S5 — Signing and Keychain** | `scripts/build.sh` accepts `SIGNING_MODE=local` with the `Hall-e Dev` identity `make cert` already creates. Only the `case` at `scripts/build.sh:48-51` constrains `SIGN_ID`; the signing itself (`:111-118`) passes it through unchanged. **Independent of every other slice and of the feature.** | `scripts/build.sh`, `Makefile`, a note in `docs/release.md` | shell assertions that `adhoc` still demands `-`, `developer-id` still demands its prefix, and `local` rejects an empty identity; after `make app SIGNING_MODE=local`, `codesign -d -r-` names the identity instead of a `cdhash`; **manual:** what System Settings → Screen & System Audio Recording shows before and after two rebuilds, under `adhoc` and under `local`, **and** whether the Google and transcription Keychain items survive the identity change |
| **S6 — Manual real-content validation** | Measurement only, no product code. | a validation note under `docs/validation/` | real MB/min for both presets, and whether a model reads page text from a Light frame — measured on **a call window showing a remote shared screen**, not on a locally shared browser window, because the call app's own re-compression is what actually bounds legibility in the owner's scenario. **Replaces the estimates in this ADR and fixes the 1.5 Mbps starting point** |

Order: S1 and S5 in parallel → S2 → S3 → S4 → S6.

## Not built in v1

- No analysis, transcription, OCR, frame extraction, thumbnailing or
  summarisation of any clip, ever — at record time or afterwards. Imba-Context saves
  the file. That is the owner's instruction.
- No clip without a meeting audio recording, and no screen-only session.
- No upload of a clip anywhere: not the account service, not a paired device, not
  a provider.
- No persistent quality default in Settings.
- No editing, trimming, merging or re-encoding of a clip.
- No in-app video player. *Reveal in Finder* opens it in the user's own player.
- No audio inside the clip, and no separate screen-audio track.
- No window title, URL or other surface text stored, rendered or logged.
- No scheduled or automatic screen recording — a clip always starts from an
  explicit user action.
- No read-only CLI or MCP surface (option C2), and no change to `Package.swift`.
- No iPhone/Android screen recording; ADR 0009's phone work is untouched.
- No Mac App Store support.
- No retention, quota or automatic deletion of clips.
- No change to how the Mac signs releases for distribution (S5 touches local
  development signing only).

## Open decisions resolved by owner defaults

The first draft left six questions open with recommended defaults. The owner
decisions supplied to this revision answer all six. Four were taken as the draft
recommended; one was reversed; one became an engineering number.

**Taken as recommended (the default stood):**

1. **Capture surface — the system content-sharing picker, opened in window mode,
   display allowed, no audio in the clip.** The owner names the surface each
   time, in macOS's own UI; Imba-Context never enumerates windows.
2. **Which AI is "Halley" — both.** The notice is written for an **external agent
   reading files** (Claude Code, ChatGPT with an uploaded export) *and* for the
   **in-app project assistant**, whose prompt Imba-Context controls. Neither is assumed
   away, which is why the notice goes into every exit of §7 and why its advisory
   limit is stated plainly.
3. **No persistent quality default.** Light is preselected at the moment of
   recording and the choice is never remembered. B2 stays unbuilt; if it is ever
   wanted its allowed values are *Light* or *Ask every time*, never *High*.
4. **No duration cap, with the low-disk floors as the only automatic stop**
   (2 GB to start, 1 GB to stop the clip, never the audio) — consistent with the
   audio recorder, which has no cap either.

**Reversed — an explicit decision, not a default:**

5. **A clip may *not* be recorded with no meeting recording running.** The draft
   recommended allowing it and creating a screen-only ad hoc meeting; the
   decisions supplied to this revision say the opposite, and they govern. The
   control explains itself instead, and the ad hoc
   screen-only session, its `audioAvailable == false` shape, its cancelled
   transcription job and the second `session.json` writer it required are all
   removed from this ADR.

**Not an owner decision:**

6. The shape of High definition (2560 px / 30 fps / 8 Mbps) and Light's
   ≈ 1.5 Mbps are engineering numbers that slice S6 measures and revises.

Nothing in this ADR is waiting on an owner answer. What remains open is
observational — the two Unknowns (picker/TCC, display exclusion) and the S6
measurements — and each has a named slice.

## Review record

- **Revision 1**, written 2026-12-02 by the implementing model from the
  repository at `598e080`.
- **Independent review, 2026-12-02: changes requested.** Its findings were
  supplied to this revision as accepted, and this revision applies them: the
  screen-only mode and
  its ad hoc meeting are removed (§2, §4, *Open decisions* 5); `surfaceTitle` is
  gone entirely rather than sanitized (§3, *Security*); first-use consent and
  per-clip delete are added (§4, *Security*); the `transcript.json` notice is the
  first key, by a named mechanism with a byte-offset test (§6); notice storage is
  simplified to bare file names in two location wordings, with the absolute-path
  variants and the path-leak problem removed (§6, §7); the front-matter key's job
  is stated (§6a); the termination guard and the finalize-versus-refile ordering
  are one gate on `finalize` (§4); offsets are measured on a monotonic clock
  (§3); Light's bitrate rises to ≈ 1.5 Mbps as a starting point pending real
  content (§1); the signing slice no longer gates the feature and now states its
  Keychain cost (§5, S5); display capture must exclude Imba-Context's own windows, with
  the mechanism marked UNKNOWN (§2, Unknowns); notifications may not name a file
  or a surface (*Security*); and the slice list is rebuilt as S1–S6.
- **The different-provider review required by `AGENTS.md` is still owed.** The
  provider of the 2026-12-02 review is not recorded here, so nothing in this file
  establishes that it was a different provider from the author; until that is
  recorded, the gate is open. Do not treat this ADR's own reasoning, or a review
  by a model of the same family as the author, as discharging it.
- The following were **not re-verified** for this revision and are carried as
  stated: the exact interleaving of `AdHocMeetingRenameService`'s writes with a
  running capture, and whether the system-audio track's transcript segments carry
  `timelineOffset`.
- Status stays **Proposed** until the owner accepts it and that review is done.
