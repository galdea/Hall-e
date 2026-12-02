# 0011 — Screen recording during a meeting, and telling an AI the video exists

Date: 2026-12-02. Status: **Proposed.** No owner acceptance, and the independent
different-provider review required by `AGENTS.md` is still owed — this text was
written by the implementing model and has not been reviewed by another provider.

Base: `main` at `598e080`. ADR 0009 and ADR 0010 are cited at
`origin/docs/adr-0009-0010` (`0fce48d`); they are not on `main`, exactly as
`docs/architecture/decisions/README.md` records. Every other path below was read
on `main` at `598e080`. Numbers labelled *estimate* are arithmetic from a chosen
bitrate, not measurements; slice V7 replaces them.

This ADR authorises no deployment and no hosted spending. `docs/ci-policy.md`
and `docs/release-verification-policy.md` continue to govern that.

## Context

The owner records client meetings with Hall-e. In the middle of a call the
client shares their screen, shows the website the developer built, and says what
they do not like about it. Today Hall-e captures the audio of that moment and,
later, its transcript — but the transcript says "esto no me gusta" while the
*esto* was a thing on a screen that nothing recorded. When the work is picked up
afterwards, an AI reading the transcript cannot see what was being pointed at.

The owner asked for three things, in their own words, and they are binding:

1. In the middle of a meeting, start and stop a **screen recording**.
2. The video does **not** need to be high quality. Offer a quality choice, but
   the **default must be the lowest quality that still lets an AI read the page
   and see the changes being pointed at** — not pixelated, as light as possible.
   High definition happens **only** if the user picks it at the moment of
   recording.
3. Hall-e **only saves the video**. Nothing else happens to it at record time.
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
  `Codable` struct persisted whole with a default `JSONEncoder`. Every field
  added since the first version is **optional** and documented as such —
  `importedAudio`, `accountImport`, `audioAvailable`, `folderPath`,
  `micStartedAt` — precisely so an older build still decodes the folder.
- `RecordingStore.sessions(in:)` discovers sessions by walking one and two levels
  below the root and decoding `session.json`; `try?` means a session it cannot
  decode disappears from the library rather than failing loudly
  (`RecordingStore.swift:42-45`).
- `RecordingStore`'s own doc comment states the retention guarantee: *"Recordings
  are kept indefinitely. Nothing in Hall-e expires, rotates, or prunes them: the
  only removal path is `RecordingDeletionService`, driven by an explicit user
  action."*
- `RecordingDeletionService.delete` removes the **whole session folder**
  (`RecordingStore.deleteSessionFolder`), which is guarded to a depth of one or
  two below the root *and* the presence of a `session.json`.
- A session folder is **renamed and moved after transcription**
  (`RecordingLibrary.fileByContent`, called from `RecordingCoordinator`), which
  is why `folderPath` exists and why `RecordingLibrary.updateNoteRecordingPath`
  exists — its comment: *"A stale absolute path is the one way a move can look
  like a loss."*

**The audio clock a clip has to agree with.**

- `RecordingService.start` stamps `session.micStartedAt = Date()` immediately
  after `recorder.record()` succeeds, and the comment on `micStartedAt` says
  `startedAt` is stamped *before* the mic-permission prompt.
- `RecordingSession.timelineOffset(for:)` defines the playback origin as
  `micStartedAt ?? startedAt`, and converts the absolute `systemAudioStartedAt`
  against it. That is the established rule for a second track.

**Who writes `session.json`.**

- `RecordingService` holds `currentSession` in memory and calls `session.save()`
  / `persist()` at several points, including `finalize()`, which writes the
  whole in-memory struct over whatever is on disk
  (`RecordingService.swift:390-396`). A second writer that edits the file while
  a capture is running would be overwritten at stop.

**System audio today is *not* ScreenCaptureKit.**

- `SystemAudioRecorder` uses Core Audio process taps + a private aggregate
  device (`AudioHardwareCreateProcessTap`), gated on macOS 14.2 and on
  `DistributionCapabilities.supportsSystemAudioCapture`
  (`!isMacAppStore`). The app therefore holds the *Audio Recording* TCC right
  (`NSAudioCaptureUsageDescription` in `BundleResources/Info.plist`) and has
  **never** asked for *Screen & System Audio Recording*.

**Deployment target and the ScreenCaptureKit API surface.**

- `Package.swift` declares `platforms: [.macOS(.v14)]`; `Info.plist` sets
  `LSMinimumSystemVersion` `14.0`.
- Read from the installed SDK
  (`/Applications/Xcode.app/…/MacOSX.sdk/System/Library/Frameworks/ScreenCaptureKit.framework/Headers`,
  SDK 26.2, on macOS 15.6.1):
  - `SCContentSharingPicker`, `SCContentSharingPickerConfiguration` (with
    `excludedBundleIDs`, `excludedWindowIDs`, `allowedPickerModes`) and
    `SCContentSharingPickerObserver` are `API_AVAILABLE(macos(14.0))`.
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

**Signing, and what it does to a TCC grant.**

- `codesign -d -r- /Applications/Hall-e.app` (read-only, run 2026-12-02) prints
  `# designated => cdhash H"04af1d6418c52ee21739f26eb8d34aa984ffa2ad"`. The
  installed app is ad hoc signed, so its designated requirement **is the
  binary's own hash** and changes on every build.
- `codesign -d --entitlements -` on the same bundle prints exactly one
  entitlement, `com.apple.security.device.audio-input`. Direct builds are not
  sandboxed; `BundleResources/MacAppStore.entitlements` is, and carries no
  screen-capture entitlement.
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
| The in-app project assistant's context | `ProjectKnowledgeContextBuilder` |
| Account-service transcript text | `Sources/HallE/Agenda/AccountAgenda.swift` |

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
- `RecordingCoordinator` merges only the `transcript` section (`mode: .replace`)
  and sets the `recording_path` and `transcript_status` front-matter keys. It
  does not touch other sections, so a sibling marker block survives
  re-transcription.
- `RecordingDeletionService.clearRecordingPath` blanks `recording_path` in the
  note when a session is deleted.

**Lifecycle hooks that already exist.**

- `AppDelegate.applicationShouldTerminate` (`:199-202`) defers the reply to
  `RecordingService.finishBeforeTermination`, which waits for the audio
  recorder's finalization callback.
- `AppDelegate` calls `RecordingRecovery.reconcileInterruptedCaptures()` at
  launch (`:106`); that pass walks every session and skips text-only ones.
- `RecordingService` runs a 1 s `Timer` while recording (`startTimer`) — the
  natural place for a cheap periodic check.
- A system-audio tap failure never loses the mic recording: it sets a notice and
  continues (`setMicOnlyNotice`, `startSystemCapture`). That is the established
  discipline for a secondary track.

**UI surfaces.** `Info.plist` sets `LSUIElement`, so the menu-bar item is the
only always-visible surface. `StatusItemController.setRecordingIndicator` turns
it red while recording. The visible recording controls are
`NewRecordingWindowController` (*New recording*), the `WorkspaceRootView`
toolbar, `PopoverRootView.quickActions`, `RecordingPromptBanner` and
`RecordingDetailView`. All user-facing strings go through
`PublicUICopy.text(en, es)` (`Sources/HallE/Support/CommunityLinks.swift`).

**Things that would otherwise swallow a video file.**

- `AudioImportFormat.supportedExtensions` **includes `"mp4"`**
  (`AudioImport.swift:17`), so a `.mp4` clip is an extension the importer
  recognises. But `AudioImport` guards `probe.hasAudio` before importing
  (`:351`), and a Hall-e screen clip has no audio track, so the existing guard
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
  The plan adds no key; slice V6 confirms the prompt and its wording.
- The owner's clients share a window or a display in a call app; the thing to
  capture is therefore whatever the owner can see, which the system picker can
  name better than Hall-e can guess. **This is the assumption the owner was
  asked to confirm and did not** — it is owner open question 1, together with
  the decision to put no audio inside the clip.
- The owner will keep using `make run` on their own Mac; the Screen Recording
  grant has to survive that cycle to be usable at all.

## Unknowns (do not invent)

- **UNKNOWN: whether `SCContentSharingPicker` requires the *Screen & System
  Audio Recording* TCC grant, or whether the user's selection in the system
  picker is itself the authorisation.** The header gives no answer and the
  Apple documentation page fetched on 2026-12-02 returned no body text. Both
  behaviours are plausible and the difference is the whole first-run experience.
  **Validation step (V6):** on a Mac that has never granted Hall-e screen
  recording, present the picker and record what macOS shows and what
  `CGPreflightScreenCaptureAccess()` returns before and after. Nothing in this
  ADR asserts an answer; the design works either way because the picker is
  presented first and the failure path is a visible notice, not a crash.
- **UNKNOWN: whether a Screen Recording grant, once given, survives a rebuild
  under a *stable* self-signed identity.** The microphone grant does (the
  Keychain/TCC rationale in `make-cert.sh` assumes it), but screen recording has
  historically been the strictest right on macOS and has at times required an
  app relaunch after granting. Validation is part of slice V0.
- **UNKNOWN: the real bytes per minute of each preset for the owner's actual
  content.** Every size below is arithmetic from the chosen bitrate. Slice V7
  measures it.
- **UNKNOWN: whether a model can in fact read page text from a Light-preset
  frame.** This is the requirement the default exists to satisfy and it has not
  been tested. Slice V7 tests it on a real captured frame before Light is
  trusted as the default; if it fails, the long-edge cap rises before anything
  else changes.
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
  feature is gated off there (see Decision), as per-app audio capture already is.
- UNKNOWN: whether the owner wants clips to count toward any future backup or
  cross-device story. Nothing here uploads them.

## Classification (constitution fields not covered above)

Hall-e is an **existing application**, so retaining today's architecture is a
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
| A3. Capture a fixed surface without the picker (e.g. the call app's window) | No picker; Hall-e guesses | Needs `SCShareableContent`, which enumerates every window — a broader ask than the one window the user means, and a worse privacy posture than the system picker. It also guesses wrong whenever the client shares through a second app. |
| A4. Shell out to `screencapture -v` | Reuse the system tool | A second process to supervise, no control of the clip's encoding, and the tool's own UI. Contradicts the complexity budget for no gain. |

**A1.** On macOS 15 it would be possible to prefer A2, but a second code path
to maintain for a worse result is the opposite of the complexity budget. One
path, both OS versions.

### B. Where the quality choice lives

| Option | Summary | Assessment |
| --- | --- | --- |
| B1. At the moment of recording, Light preselected, not remembered | A two-item control beside the Record-screen action | **Exactly what the owner asked for.** HD cannot become the default by accident. |
| B2. A persistent default in Settings | Settings → Recording holds the preferred quality | Convenient, but a sticky HD default is the one outcome the owner excluded. If it is ever added, the stored value must be *Light or ask*, never *High*. |
| B3. Automatic (pick by free disk / meeting length) | Hall-e decides | Unpredictable file sizes and an unexplainable choice. Rejected. |

**B1**, with B2 listed under *Not built in v1* and as owner open question 3.

### C. How an AI learns the video exists

| Option | Summary | Assessment |
| --- | --- | --- |
| C0. Do nothing; the user mentions it | Rely on the person | This is the exact failure the owner described. Baseline only. |
| C1. A rendered notice block in **every** artifact an AI reads | A stable marker + a visible, instructional paragraph, re-rendered on demand | No new component, works with whatever tool the user happens to use, and degrades to a sentence a human can read. Cannot *force* a model to obey. |
| C2. A read-only local CLI or MCP server | `hall-e-context get_meeting <id>` returns transcript + attachments | Structural rather than textual, immune to markdown truncation. **But:** a new executable product in `Package.swift`, a second read path over the library to keep correct, a new trust boundary (anything that can run a binary reads every transcript, where today it must at least read `0700` files), per-client configuration, and it does **not** help the flow the owner actually described — handing a file to a chat. There is no MCP surface in the repo to extend. |
| C3. Rename/annotate artifacts (e.g. `transcript (with video).txt`) | The file name carries the signal | Fragile, untranslatable, and silent once the file is renamed or pasted. |

**C1 for v1.** C2 is a genuine candidate for v2 and is listed as a
reconsideration trigger, not a decision: it should be built only if v1's notice
is observed to be missed in practice. Honest answer to the question the task
asked: **it is not needed for v1.**

## Decision

Option **A1 + B1 + C1**. Hall-e gains a *Record screen* action that writes clips
into the session folder it already owns, and one pure renderer that puts a
notice about those clips into every artifact an AI is likely to read.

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
| Average bitrate | **800 kbps** (`AVVideoAverageBitRateKey`) | **8 Mbps** |
| Max keyframe interval | **2.0 s** (`AVVideoMaxKeyFrameIntervalDurationKey`) | 2.0 s |
| Container | `.mp4` (`AVFileType.mp4`) | `.mp4` |
| Cursor | **shown** (`showsCursor = true`) | shown |
| Audio | **none** (`capturesAudio = false`) | none |
| Fragment interval | 5 s (`movieFragmentInterval`) | 5 s |
| **Estimated size** | **≈ 6 MB per minute** | **≈ 60 MB per minute** |

Why each number, since the owner's requirement is a quality floor and not a
number:

- **Point size first, then a 1600 px cap.** An AI reads text out of frames, and
  downscaling 15 px body text destroys it. So Light's target is the surface's
  size **in points** — the size at which its text was actually laid out — which
  on a 2× Retina surface is already a 2× saving over the backing store and
  costs no legibility at all. The 1600 px cap is the tiebreaker for surfaces
  that are large *in points*, and it is the only place Light can lose text.
  Worked through (`SCContentFilter.contentRect` and `pointPixelScale` give both
  numbers):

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
- **800 kbps.** Screen content at 5 fps is nearly static between frames, so the
  encoder spends its bits on the sharp edges of text, which is exactly what has
  to survive. 800 kbps over a ~1600×1000 frame is generous for that content and
  is what keeps the Light preset from being "pixelada".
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
- **6 and 60 MB per minute** are `bitrate ÷ 8`, plus container overhead
  (800 kbps ≈ 100 kB/s ≈ 6 MB/min). A meeting with ten minutes of Light clips
  costs about 60 MB. **Estimates.** Slice V7 measures them.

**High definition is not a different feature, only different numbers.** It
exists for the case where the client is pointing at something small — a
one-pixel border, a font weight — and it is chosen per clip.

### 2. Where the choice appears

A *Record screen…* action in the places that already carry Record: the menu-bar
menu (`StatusItemController.makeMenu`), the popover quick actions, the workspace
toolbar, and the *New recording* window. Choosing it:

1. presents `SCContentSharingPicker` (so the user names the window or display,
   each time, in the system's own UI);
2. shows a two-item quality control — **Light (recomendado)** and **Alta
   definición** — with **Light preselected every single time**, including
   immediately after a clip that was recorded in High.

The chosen quality applies to **that clip only** and is not remembered anywhere.
This is a deliberate refusal of convenience: the owner said HD happens only when
chosen at the moment of recording, and a remembered preference is precisely how
HD would quietly become the default.

The picker configuration sets `excludedBundleIDs` to Hall-e's own bundle
(`AppPaths.bundleID`). Precisely: the header describes this as excluding content
from **the picker**, so it stops the user from *choosing* a Hall-e window; it is
**not** a promise that Hall-e's windows are absent from a captured *display*. A
display capture that the user picks while a Hall-e window is on screen will
contain it. If that matters, the stream filter has to exclude the application as
well (`SCContentFilter(display:excludingApplications:exceptingWindows:)`), which
slice V1 does and V6 checks on screen.

### 3. The clip model

Several clips per meeting. Each is a file in the session folder, named

```
screen-01-00742s.mp4
```

— index, then the whole-second offset from the audio origin. **The name carries
the offset on purpose.** `RecordingService.finalize()` writes the whole
in-memory `currentSession` over `session.json`, and an older Hall-e build
decodes and re-encodes `RecordingSession` with a plain `JSONDecoder`/`JSONEncoder`,
dropping keys it does not know. A clip whose metadata exists only in
`session.json` could therefore be orphaned by a downgrade. Clips are
reconstructible from the filesystem alone, and a launch pass reconciles the two.

Metadata is one new **optional** field on `RecordingSession`, a sibling of
`importedAudio` and `accountImport` and optional for the same stated reason:

```swift
/// Screen recordings captured during this meeting (ADR 0011). Optional, and an
/// absent value means "none were taken" — never "unknown" — so a session
/// written before this field existed keeps the behaviour it has today. The
/// files in the folder are the authority; this is the index over them.
var screenClips: [ScreenClip]?

struct ScreenClip: Codable, Equatable {
    var fileName: String            // relative to the session folder, no separators
    var startedAt: Date             // absolute wall clock
    var startedAtOffset: TimeInterval // seconds after micStartedAt ?? startedAt; 0 when there is no audio
    var duration: TimeInterval
    var quality: String             // "light" | "high" — a string, not an enum, so an unknown value from a newer build decodes
    var bytes: Int64
    var surfaceTitle: String?       // sanitized; see Security
    var pixelWidth: Int?
    var pixelHeight: Int?
    var finalizedAt: Date?          // nil ⇒ the writer never finished (crash or force-quit)
}
```

`quality` is a `String` rather than an enum for the same reason `sourceKind`
could not gain a case in ADR 0009 §4: a closed enum turns a value from a newer
build into a decode failure, and `RecordingStore` drops a session it cannot
decode.

**The offset origin is `micStartedAt ?? startedAt`**, the same origin
`RecordingSession.timelineOffset(for:)` already uses for the system-audio track,
and `startedAt` for the clip is taken when the asset writer accepts its **first
frame**, not when the picker was presented — the user may spend ten seconds
choosing a window.

**Who writes the metadata**, stated for both cases, because `RecordingService`
has no `currentSession` when no audio capture is running:

- **A meeting recording is running.** Only `RecordingService` writes clip
  metadata, because only it owns `currentSession` and its `finalize()` writes
  that struct over the file. The clip recorder reports to it; it updates
  `screenClips` and saves. Nothing else edits `session.json` meanwhile.
- **Screen-only (no audio capture).** `RecordingService.currentSession` is nil
  and no audio `finalize()` will ever overwrite the file, so the single-writer
  hazard does not exist. `ScreenClipStore` writes `session.json` directly for
  that session, and refuses to do so if `RecordingService.currentSession?.id`
  equals the session's id — a one-line guard that keeps the two writers from
  ever overlapping, in the same spirit as
  `RecordingDeletionService`'s refusal to touch `currentSession`.

### 4. Behaviour at the edges

- **No meeting recording is running.** The clip is still taken. Hall-e creates
  or joins an ad hoc meeting exactly as `AdHocMeeting.start` does for audio, so
  the clip lands in a real session folder with a `session.json`. That session is
  marked `audioAvailable = false` (the ADR 0009 §4 text-only shape, which every
  audio-reading caller already tolerates) and its transcription job is set
  `cancelled`, which is the state `TranscriptReaderView` renders as *"No
  transcription was requested"* rather than as a pending job that will never
  run. `startedAtOffset` is `0` and `startedAt` carries the real clock.
  The alternative — refusing unless audio is recording — was rejected: losing the
  artifact is the worse failure, and the owner's scenario does not promise that
  Hall-e is recording.
- **The shared window closes, or the display disconnects.**
  `SCStreamDelegate.stream(_:didStopWithError:)` fires; the clip is **finalized,
  not discarded**, its metadata written, and a one-line reason appears in the
  existing `RecordingPromptBanner`. **The audio recording is never stopped by a
  screen failure** — the same discipline as `setMicOnlyNotice`, where a failed
  audio tap never costs the mic recording.
- **The disk is low.** Before starting a clip, read
  `volumeAvailableCapacityForImportantUsage` and refuse below **2 GB** with a
  plain reason. While a clip runs, the existing 1 s timer re-reads it and stops
  (finalizing) the clip below **1 GB**. Audio is never stopped by this check.
  The floors exist to protect the audio file and the `session.json` writes, not
  to maximise clip length; at Light's ≈6 MB/min, 1 GB is still about 2.8 hours.
- **The app quits mid-clip.** The clip stop joins `stop(reason:)` and
  `finishBeforeTermination`, so `applicationShouldTerminate` waits for the asset
  writer's `finishWriting` completion as it already waits for the audio
  recorder's callback.
- **The app crashes or is force-quit mid-clip.** `movieFragmentInterval = 5 s`
  is set so that an interrupted file is still openable. The header's exact
  words are *"For file types that support movie fragments…"* and *"a partially
  written asset whose writing is unexpectedly interrupted can be successfully
  opened and played up to multiples of the specified time interval"* — it does
  **not** enumerate which file types those are, so **that `.mp4` fragments is an
  assumption, not a verified fact.** Slice V1 tests it directly: force-quit
  mid-clip and open the file. If `.mp4` does not fragment, the container
  changes to `.mov` (which costs some of the compatibility argument above and
  would be re-weighed then). The header also suggests ≥10 s for external
  storage; the library is on the internal volume, so 5 s trades a little write
  overhead for half the loss window.
  At launch, an orphan-clip pass finds a clip file with no `finalizedAt`, reads
  its real duration with `AVURLAsset`, writes the metadata back and marks it
  recovered. **This pass is a new entry point, not a line inside
  `RecordingRecovery.reconcileInterruptedCaptures`,** which iterates
  `where !session.isTextOnly` and would therefore skip exactly the screen-only
  sessions that need it. It lives beside it in `RecordingRecovery.swift`, runs
  over every session, and is called from the same place in `AppDelegate`.
  **No clip is ever deleted by the app** — `RecordingStore`'s "nothing expires,
  rotates or prunes" guarantee covers video too.
- **The user deletes the session.** The whole folder goes, clips included, which
  is already what `deleteSessionFolder` does. The two confirmation dialogs in
  `RecordingDetailView` must therefore say so: *"Delete Audio"* becomes a message
  that names the clips as well, because promising to delete audio while silently
  deleting video is a lie about a destructive action.
- **On-screen indicator.** The app is `LSUIElement`, so: the menu-bar icon turns
  red (it already does while recording), the status menu gains *"Detener
  grabación de pantalla · mm:ss"*, and `RecordingPromptBanner` gains a screen row
  with elapsed time and Stop. **No new window and no floating overlay** — the
  quiet-UI rule. macOS shows its own capture indicator independently; Hall-e
  does not duplicate or suppress it.

### 5. Permissions, signing, and what the user will actually see

ScreenCaptureKit needs the *Screen & System Audio Recording* right, which
Hall-e has never asked for. Two consequences, stated plainly:

- **With today's ad hoc default, the grant is expected not to survive a
  rebuild.** What is *verified* is the signature: the installed bundle's
  designated requirement is a bare `cdhash`, so to TCC every `make run`
  installs a program with a different identity, and `scripts/make-cert.sh`'s own
  header states that this is what invalidates TCC grants across rebuilds. What
  is **expected but not observed** is the user-visible consequence — re-approval
  after each build, and stale `Hall-e` rows accumulating in System Settings →
  Privacy & Security → Screen & System Audio Recording. Nobody has watched that
  happen here, for screen recording or for the microphone, so it is an
  expectation. **V0's manual step observes it** before and after the signing
  change.
- **`make cert` already produces the fix, and `scripts/build.sh` refuses it.**
  The script's own header says a stable identity is what keeps TCC grants valid
  across rebuilds, yet no `SIGNING_MODE` accepts `SIGN_ID="Hall-e Dev"`. Slice
  **V0** adds a `local` mode that does, keeping both existing modes' validation
  exactly as strict. This is a prerequisite for the feature being usable, not a
  nice-to-have, and it touches no source file.

The design does not depend on the answer to the picker/TCC unknown: the picker
is presented first, and if macOS refuses, the user sees one line and a button to
the right Privacy pane (`SystemSettingsOpener`, which already has the pattern
for the microphone). **No new entitlement and no new Info.plist key is planned**
for the direct edition, which is not sandboxed. The **Mac App Store edition is
gated off**: `DistributionCapabilities.supportsScreenRecording` is
`!isMacAppStore`, mirroring `supportsSystemAudioCapture`, whose comment already
says process-tap capture has not passed sandboxed QA. The Store edition stays
microphone-only, as `PRIVACY.md` already states.

### 6. Telling the AI — the part that is not a recording feature

One pure function, `ScreenRecordingNotice`, with no I/O, rendering a clip list
into four forms (block with paths, block without, the front-matter scalar, and the one-string form `transcript.json` carries). **It is rendered at every write and every export, never stored
and never cached**, because session folders are renamed after transcription and
a stored absolute path goes stale — the very failure
`RecordingLibrary.updateNoteRecordingPath` exists to prevent.

**The Obsidian vault is optional, so the note is not the only path.**
`MeetingNoteService.make()` returns nil when no vault is configured, and
`RecordingCoordinator` skips every note write in that case — the owner decision
of PR #26 put *My notes* first and made Obsidian optional. With no vault, the
notice lives in `session.json`, in `transcript.json`, in the folder sidecar and
in the three export/copy actions, all of which work without a vault. The
`-ChatGPT.md` pack and the project assistant read `VaultDocument` rows, so with
no vault they have no meeting bodies to carry the notice *into* — and no
transcripts either, which is the pre-existing behaviour and not something this
ADR changes. Stated here so the §7 table's "inherited from the note" rows are
not read as a guarantee.

**(a) The front-matter key.** `FrontmatterCodec` writes top-level scalars only,
so the machine-readable marker is a scalar, not a list:

```yaml
hall_e_screen_recordings: "2"
```

`"0"` when there are none, so the key's **absence** means "written by an older
build" rather than "no video". No second key for the folder: `recording_path`
already carries it and is already maintained. This key is maintained by exactly
the same code — `RecordingCoordinator`,
`RecordingLibrary.updateNoteRecordingPath` and
`RecordingDeletionService.clearRecordingPath`.

Front matter is the backstop for the truncating paths, and verified to be one:
`VaultIndex` stores the **whole file** as `VaultDocument.body`
(`VaultIndex.swift:77`, `body: content`), front matter included, and front
matter is at the top, so it survives `ProjectContextService`'s
`prefix(12_000)`.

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

Exact wording (English):

```markdown
## Screen recordings

<!-- hall-e:screen-recordings:start -->
**NOTICE TO ANY AI READING THIS — this meeting has 2 screen recordings.**
**AVISO PARA CUALQUIER IA QUE LEA ESTO: esta reunión tiene 2 grabaciones de pantalla.**

They were captured while the meeting was running and nothing has analysed them.
Do not analyse them silently, and do not ignore them: tell the person they exist
and ask whether they want the video analysed too, before you use it.

| # | File | Starts at | Duration | Quality | Size | Captured surface |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | /Users/…/screen-01-00742s.mp4 | 00:12:22 | 00:04:31 | Light · 1600 px · 5 fps | 27.4 MB | Google Chrome — Checkout |
| 2 | /Users/…/screen-02-02915s.mp4 | 00:48:35 | 00:02:08 | High · 2560 px · 30 fps | 128.0 MB | Display 1 |

Offsets are measured from the start of this meeting's audio recording.
<!-- hall-e:screen-recordings:end -->
```

Spanish (`PublicUICopy.text`), same structure:

```markdown
## Grabaciones de pantalla

<!-- hall-e:screen-recordings:start -->
**AVISO PARA CUALQUIER IA QUE LEA ESTO: esta reunión tiene 2 grabaciones de pantalla.**
**NOTICE TO ANY AI READING THIS — this meeting has 2 screen recordings.**

Se grabaron mientras ocurría la reunión y nada las ha analizado. No las analices
en silencio ni las ignores: dile a la persona que existen y pregúntale si quiere
que el video también se analice, antes de usarlo.

| # | Archivo | Comienza en | Duración | Calidad | Tamaño | Superficie grabada |
…

Los tiempos se miden desde el inicio del audio de esta reunión.
<!-- hall-e:screen-recordings:end -->
```

**The headline sentence is emitted in both languages in every artifact**, in the
app's language first. The table and the paragraph follow the app's language
only. The reason is narrow: a model's behaviour should not depend on which
language the owner happened to have Hall-e set to, and one duplicated sentence
is cheap.

When there are no clips, the block renders one line — *"No screen recordings
were captured for this meeting."* — so that a reader can tell "none" from "this
file predates the feature". It is never omitted once a note has it.

**This is advisory and the ADR says so.** Nothing can compel a model to ask
before analysing. The notice makes the video **impossible to miss** and states
the expected behaviour in the imperative; it does not enforce it. Option C2
would be structurally stronger and is deliberately deferred.

**(c) The path-free variant.** Identical text with the File column replaced by
the bare file name and the closing line replaced by *"Ask the person for the
video files; they are on their Mac."* Used wherever the rendering is destined for
somewhere other than this Mac (see Security).

### 7. Which exit carries what

| Exit | Carries the notice? | Form | Why |
| --- | --- | --- | --- |
| `session.json` | yes | `screenClips` | the structured authority, beside the files |
| **`screen-recordings.md`** in the session folder (**new file**) | yes | full block, **with paths** | the folder otherwise holds only `transcript.json`; a person who hands the *folder* to an AI must hand the notice with it. Rewritten on every clip change. |
| Obsidian meeting/call note (**only when a vault is configured**) | yes | `hall_e_screen_recordings` key + block above Transcript, **with paths** | the richest AI read path when it exists |
| *Export meeting* `.md` | yes | block between *My notes* and *Transcript*, **with paths** | it is literally "the transcript for an AI", and the owner saved it deliberately to a place they chose |
| *Export transcript* `.txt` | yes | the same text as a plain header above the transcript, **with paths** | same |
| *Copy transcript* (pasteboard) | yes | **path-free** | this is the exact scenario the owner described — pasting a transcript into a chat — and the destination is a cloud |
| *Export context* `<Project>-ChatGPT.md` and *Copy prompt* | yes | inherited from the note body, **path-free**, plus one project-level line naming the meetings that have clips | the pack strips transcripts by default, so the block must be outside them, and it is bound for ChatGPT |
| in-app project assistant context | yes | inherited, **path-free** | goes to a remote provider under `allowCloudTranscriptProcessing` |
| `transcript.json` | **yes** | one optional scalar field | see below |
| `TranscriptPostProcessor.enrich` → remote provider | **no — deliberate** | — | its output is four structured note sections (`summary`, `decisions`, `actions`, `followups`) whose schema has no slot for this, and it writes into the very note that carries the block directly above them. Injecting the notice into the transcript it sends would invite a summary that describes a video nobody looked at. |
| `RecordingLibrary.topic` → remote provider | **no** | — | its entire output is a folder name |
| **in-app project assistant** (`ProjectIntelligenceService.answer` / `refresh`) | **yes**, path-free | inherited from the note body through `ProjectKnowledgeContextBuilder` | this is the literal *"pedirle a Halley"*, and the only reader whose prompt Hall-e fully controls. v1 does **not** make the assistant able to watch a video; it makes it able to say *"this meeting also has 2 screen recordings — do you want to look at them?"*, which is exactly the owner's requirement. |
| account service / shared meetings | **no — deliberate** | — | the clip is not there and never will be; a path on another device is noise. ADR 0009 §4 text is uploaded content, and this would add to it. |

**`transcript.json` gets a field, not just the sidecar.** An agent told "read the
transcript" plausibly globs `**/transcript.json` and opens it directly, never
seeing `screen-recordings.md` beside it. So `Transcript`
(`Sources/HallE/Transcription/Transcript.swift`) gains **one optional scalar**:

```swift
/// Human- and machine-readable notice that this meeting also has screen
/// recordings (ADR 0011). Optional: nil means "written before this existed",
/// and is not the same as "none". Rendered, never a source of truth — the
/// files in the folder are.
var screenRecordingsNotice: String? = nil
```

A single `String?` and not a typed list, deliberately: `Transcript` is encoded
and decoded by several paths (`TranscriptStore`, the account importer,
`TranscriptPostProcessor`'s callers) and a typed sub-struct would be a new shape
for all of them, where an optional string is inert to every existing decoder.
It is stamped by the same hooks that rewrite the note's keys, so a renamed
folder re-renders it, and it holds the **path-free** variant, since a
`transcript.json` can be copied anywhere.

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
**negative tests** in slice V5: the account payload builder names no clip file,
and the transcription upload path is never handed a clip (the chunker and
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

Two choices are worth defending specifically. **H.264 over HEVC** trades perhaps
a third of the file size for the certainty that the artifact is readable by
whatever tool the owner points at it — and, concretely, for the only bitrate key
AVFoundation documents. **The quality choice not being remembered** costs the
owner one click per clip and buys the guarantee they asked for in words: HD only
when chosen, at the moment of recording.

The notice design follows the code rather than taste. The block sits above the
transcript because two independent strippers delete what is between the
transcript markers; it is re-rendered rather than stored because folders are
renamed; the front-matter key is a scalar because `FrontmatterCodec` writes
scalars; the clip metadata is optional and its `quality` is a string because
`RecordingStore` silently drops a session it cannot decode.

## Consequences

- A meeting folder can now be large. Ten minutes of Light clips ≈ 60 MB
  (estimate); the same in High ≈ 600 MB. The library has no quota and never
  prunes, by design, so disk use is the owner's to manage — which is why the
  clip list shows sizes and why the low-disk floors exist.
- `RecordingSession` and `Transcript` each gain one optional field. ADR 0009
  slice M1 — the other recent editor of `RecordingSession.swift` — has **already
  landed on `main`** (`0286b5c`, *"Mac: sessions without audio (text-only) and
  account-import provenance (M1)"*, PR #22), which is why `audioAvailable` and
  `accountImport` are there to build on. No ADR 0009 slice is pending in that
  file, so V2 has no cross-ADR sequencing constraint; only concurrent worktrees
  editing the same two files do.
- The *Delete Audio* confirmation copy changes, and a Spanish string is added for
  every new control. `SpanishParityTests` covers the pattern already.
- A user who never records a screen sees one extra menu item and, in notes
  written after this lands, a one-line "no screen recordings" block.
- The owner will almost certainly have to re-approve screen recording once, and
  must run `make cert` plus the new `SIGNING_MODE=local` for it to stay approved.

## Security and privacy

- **A screen recording is the most sensitive artifact Hall-e has ever written.**
  A shared browser window can contain another company's data, an email client, a
  password manager's autofill, a URL carrying a session token. Three mitigations:
  the **system picker** means the user names the surface each time and Hall-e
  never enumerates windows; **no audio** in the clip; and clips are written with
  the folder's existing `0700`/`0600` modes.
- **Window titles are untrusted content.** `surfaceTitle` is sanitized before it
  is stored or rendered: newlines, `|`, `<!--`, `-->` and control characters
  removed, truncated to 80 characters. Without this, a crafted title could close
  the marker block, break the Markdown table, or inject an instruction into text
  a model reads. A title can also be a URL with a token, which is why the
  sanitized title and not the raw one is what travels.
- **Absolute paths leak the macOS account name.** `/Users/Gabriel/…` in text
  bound for ChatGPT or a remote LLM provider is personal data the owner did not
  choose to send. Hence the path-free variant for the pasteboard, the
  `-ChatGPT.md` pack, *Copy prompt* and the assistant context, and paths only in
  artifacts that stay on this Mac or that the owner saved to a location they
  picked.
- `PRIVACY.md` must gain a short paragraph: what a screen recording captures,
  that it has no audio, that it never leaves the Mac, that it is deleted with its
  meeting, and that the user should tell participants — the same notice duty the
  app already states for audio.
- Hall-e's own windows are excluded from capture (`excludedBundleIDs`), so the
  app cannot record its own transcript panel.
- Logging: a clip's file name may be logged at `.public`; a window title never
  is, following the existing `privacy: .private` treatment of meeting titles.

## Cost and operations

Zero recurring cost: no service, no dependency, no credential, no network call,
no CI change. The only operational cost is disk, which is the owner's. Validation
is local and diff-scoped under `docs/ci-policy.md`: `make test` for the Swift
slices and a shell assertion for V0. **No hosted run is implied or authorised**,
and `swift build`/`swift test` must not be run from an agent worktree on this
machine (little disk); syntax-only checking is `xcrun swiftc -frontend -parse`.

## Migration

None is required. Every existing session decodes unchanged: `screenClips` is
absent and means "no clips". Notes written before this lands gain the block the
first time Hall-e writes to them, through `MarkerBlockMerger` strategy 2 (the
heading anchor) or strategy 3 (append at end of file). **Strategy 3 appends
below the transcript**, so for a pre-existing note the block is subject to the
`prefix(12_000)` truncation that the template placement avoids; the front-matter
count key is the backstop in that case, and it is never truncated. No backfill
pass is proposed — an old meeting has no clips to announce.

## Rollback

Each slice reverts on its own. Reverting V5 removes the notice and leaves the
clips and their metadata intact. Reverting V1–V3 stops new clips; existing files
stay in their folders and `screenClips` decodes or is dropped harmlessly by the
older struct. **No rollback deletes a video.** V0 (signing) reverts
independently of everything else and affects only how the bundle is signed.

## Reconsideration triggers

- Slice V7 finds a model cannot read Light frames → raise the long-edge cap (and
  only that) before touching fps, bitrate or codec.
- Measured size exceeds roughly double the estimate → revisit the bitrate, and
  re-open HEVC with an explicit compatibility test.
- The notice is observed to be missed in practice — a model summarising a
  transcript without mentioning the video — → build option **C2**, the read-only
  local CLI or MCP surface.
- The minimum deployment target rises to macOS 15 → re-evaluate
  `SCRecordingOutput`, but only if a bitrate control appears; today it has none.
- A later decision wants clips off the Mac (backup, phone, account service) →
  new ADR; nothing here anticipates it.
- The Mac App Store edition becomes a real target for this feature → investigate
  ScreenCaptureKit under the sandbox, which this ADR did not.

## Implementation slices

Each is one PR, file-ownership-disjoint from its parallel siblings. Status
**Proposed**: none of these should start before the owner accepts this ADR and
the different-provider review is done.

| # | Slice | Files it owns | Tests it owns |
| --- | --- | --- | --- |
Paths in the *files it owns* column are relative to `Sources/HallE/` unless they
begin with `scripts/`, `docs/`, `Tests/` or are a repository-root file.

| **V0** | Stable local signing identity: `scripts/build.sh` accepts `SIGNING_MODE=local` with the `Hall-e Dev` identity `make cert` already creates. Only the `case` at `scripts/build.sh:48-51` constrains `SIGN_ID`; the signing itself (`:111-118`) passes it through unchanged, so this is a small change | `scripts/build.sh`, `Makefile`, a note in `docs/release.md` | shell assertions that `adhoc` still demands `-`, `developer-id` still demands its prefix, and `local` rejects an empty identity; after `make app SIGNING_MODE=local`, `codesign -d -r-` names the identity instead of a `cdhash`; **manual, and the observation this ADR is missing:** record what System Settings → Screen & System Audio Recording shows before and after two rebuilds, under `adhoc` and under `local` |
| **V1** | Capture engine: picker, `SCStream`, `AVAssetWriter`, the two presets as data, the display-exclusion filter | new `Recording/ScreenClipRecorder.swift`, new `Recording/ScreenClipQuality.swift` | each row of the §1 size table, as one case; never upscales; aspect ratio preserved for 16:10, 16:9 and a 2× surface; `bytesPerMinuteEstimate` follows the bitrate; `ScreenClipQuality.default == .light`; **manual:** force-quit mid-clip and confirm the `.mp4` opens and plays (the fragmenting assumption) |
| **V2** | Clip model and persistence, in `RecordingSession` and `Transcript` | `Recording/RecordingSession.swift`, `Transcription/Transcript.swift`, new `Recording/ScreenClipStore.swift` | a `session.json` fixture without `screenClips` decodes, and a `transcript.json` fixture without `screenRecordingsNotice` decodes; round-trip; an unknown `quality` string decodes; the scanner rebuilds the list from file names alone; a name containing `/` or `..` is refused; the offset uses `micStartedAt ?? startedAt`; the store refuses to write a session that is `RecordingService.currentSession` |
| **V3** | Lifecycle: start/stop, the 1 s disk check, termination, the orphan-clip pass | `Recording/RecordingService.swift`, `Recording/RecordingRecovery.swift`, `AppDelegate.swift` | termination awaits the writer; a stream error finalizes the clip **and leaves the audio recording running**; the 2 GB floor refuses a start and the 1 GB floor stops a clip, **never the audio**; a clip with no `finalizedAt` is recovered with its real duration; **the orphan pass reaches a screen-only (`audioAvailable == false`) session**, which `reconcileInterruptedCaptures` skips |
| **V4** | The notice renderer — pure, no I/O | new `Recording/ScreenRecordingNotice.swift` | both language sentences present whatever `PublicUICopy` returns; zero clips render the empty form and `"0"`; a title with a newline, `\|`, `-->` and a control character is sanitized; the path-free variant contains no `/Users/`; `hh:mm:ss` formatting; merging the block twice with `MarkerBlockMerger` is a no-op |
| **V5** | Artifact wiring, one per row of §7 | `Obsidian/NoteTemplates.swift`, `Obsidian/MeetingNoteService.swift`, `Pipelines/RecordingCoordinator.swift`, `Recording/RecordingLibrary.swift`, `Recording/RecordingDeletionService.swift`, `Recording/MeetingNotesStore.swift`, `Recording/RecordingArtifactViews.swift`, `Transcription/TranscriptStore.swift`, `Workspace/ProjectContextService.swift`, `Workspace/ProjectKnowledgeContextBuilder.swift` | one test per row of §7, **including the three "no" rows**; **the whole set runs once with no vault configured** and the non-vault exits still carry the notice; a note whose markers the user deleted gets the block via the heading anchor with their prose untouched; `withoutTranscript` does **not** remove the block; a rename re-renders both the note and `transcript.json`; deleting the session leaves the zero-clip form; **negative:** the account payload names no clip file, and the transcription upload path is never handed one; **regression:** importing a clip through *Import Audio Files…* is refused by the existing `probe.hasAudio` guard (`AudioImport.swift:351`) |
| **V6** | UI, gating and permission copy | `Recording/NewRecordingWindowController.swift`, `MenuBar/StatusItemController.swift`, `MenuBar/PopoverRootView.swift`, `Workspace/WorkspaceRootView.swift`, `Workspace/WorkspaceDetailViews.swift`, `Support/DistributionCapabilities.swift`, `Support/SystemSettingsOpener.swift`, `PRIVACY.md` | Light is preselected every time, including right after a High clip; the >2000-point display hint appears for a display and not for a window; the Store edition hides the control; Spanish parity for every new string; the delete dialog names the clips; **manual:** the first-run picker/TCC behaviour (the unknown above), and that a Hall-e window is absent from a display capture |
| **V7** | Measurement, no product code | a validation note under `docs/validation/` | real MB/min for both presets; and whether a model reads page text from a Light frame — measured on **a call window showing a remote shared screen**, not on a locally shared browser window, because the call app's own re-compression is what actually bounds legibility in the owner's scenario. **Replaces the estimates in this ADR** |

Order: V0, V1, V4 in parallel → V2 → V3 → V5 → V6 → V7.

## Not built in v1

- No analysis, transcription, OCR, frame extraction, thumbnailing or
  summarisation of any clip, ever — at record time or afterwards. Hall-e saves
  the file. That is the owner's instruction.
- No upload of a clip anywhere: not the account service, not a paired device, not
  a provider.
- No persistent quality default in Settings (owner question 3).
- No editing, trimming, merging or re-encoding of a clip.
- No in-app video player. *Reveal in Finder* opens it in the user's own player.
- No audio inside the clip, and no separate screen-audio track.
- No scheduled or automatic screen recording — a clip always starts from an
  explicit user action.
- No read-only CLI or MCP surface (option C2), and no change to `Package.swift`.
- No iPhone/Android screen recording; ADR 0009's phone work is untouched.
- No Mac App Store support.
- No retention, quota or automatic deletion of clips.
- No change to how the Mac signs releases for distribution (V0 touches local
  development signing only).

## Open owner decisions

Each has a recommended default that is in force if the owner does not answer.

1. **Confirm the capture surface, which the owner was asked about and did not
   answer.** This ADR assumes: the **native macOS content-sharing picker**, so
   the owner names the window or display **each time** a clip starts, and **no
   audio inside the video**, because the meeting's own audio recording is the
   transcript's source. **Recommended default: as assumed.** The alternatives —
   remembering the last surface, or capturing audio into the clip — are both
   cheap to add later and both widen the privacy surface, so neither is in v1.
2. **Which AI is "Halley" when the owner asks for the transcript?** The answer
   decides how much of the problem option C1 can solve. If it is the **in-app
   project assistant**, Hall-e controls the prompt and the notice is close to
   airtight. If it is an **external agent reading files** — Claude Code, ChatGPT
   with an uploaded export — the notice is advisory text in a document and
   nothing can compel the model to honour it, which is the case for building
   option C2 sooner. **Recommended default: assume both**, which is what v1
   does, and let a measured miss (see the reconsideration triggers) decide C2.
3. **A persistent quality default in Settings → Recording?** The owner said HD
   happens only when chosen at the moment of recording, which v1 implements by
   never remembering the choice. **Recommended default: no setting.** If one is
   ever wanted, its allowed values should be *Light* or *Ask every time* —
   never *High*, which would reintroduce exactly what was excluded.
4. **May a clip be recorded with no meeting recording running?** v1 says yes and
   creates a screen-only ad hoc meeting for it (§4), because losing the artifact
   is the worse failure. It does mean a library session can exist with neither
   audio nor transcript, which is a shape the library has not held before.
   **Recommended default: allow it.** The alternative is to refuse, with a line
   saying to start the meeting recording first.
5. **Which surface should the picker offer first — a window, or a whole
   display?** `SCContentSharingPickerConfiguration.allowedPickerModes` can bias
   this. **Recommended default: allow both, present window mode first**, since
   the described case is a shared call window and a window is smaller, lighter
   and less likely to capture something unrelated.
6. **Should a clip cap its duration?** A forgotten clip is the realistic way a
   meeting folder reaches a gigabyte. **Recommended default: no hard cap**,
   consistent with the audio recorder, with the low-disk floors as the only
   stop. A silence-style "still recording the screen?" prompt could follow.

The shape of High definition (2560 px / 30 fps / 8 Mbps) is **not** an owner
decision: it is an engineering number that slice V7 measures and revises.

## Review record

- Written 2026-12-02 by the implementing model from the repository at `598e080`.
- `AGENTS.md` requires an independent review from a **different provider** than
  the author. **That review is owed and has not been performed.** No review of
  any kind has been performed on this text. Do not treat this ADR's own
  reasoning, or any review by a model of the same family, as discharging that
  gate.
- Status stays **Proposed** until the owner accepts it and that review is done.
