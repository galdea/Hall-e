# Imba-Context — Chilean Spanish E2E Audio & ASR Benchmark Report

**Status:** Full 9-clip (`S12–S19B`) ElevenLabs `scribe_v2` vs. Speechmatics `melia-1` synthetic benchmark **complete**; Deepgram `nova-3` **deferred** (`HTTP 401 INVALID_AUTH / Deactivated token`, skipped via `--skip-deepgram`)  
**Corpus Mode:** Synthetic-only (`real_meeting_audio_included: false`)  
**Fixtures Manifest:** [chilean-fixtures.json](manifests/chilean-fixtures.json) · **Pinned Checksums:** [pinned-audio-checksums.json](manifests/pinned-audio-checksums.json) · **Voice Inventory:** [voice-inventory.json](manifests/voice-inventory.json) · **Machine Report:** [benchmark-report.json](benchmark-report.json)

## 1. Account, Provider & Credit Summary

| Provider | Model / Config | Status & Spend | Notes / Blocker |
| --- | --- | --- | --- |
| **ElevenLabs TTS (Fixtures)** | `eleven_multilingual_v2` (`es-CL` voices) | **5,368** credits used (`1,453 -> 6,821`), **3,179 / 10,000** remaining ($0 spent) | **50** strict Chilean voices inventoried; **50** probes + **9** multi-speaker `.m4a` clips (`S12`–`S19B`, ~107s) pinned by SHA-256. |
| **ElevenLabs Scribe (STT)** | `scribe_v2` (`language_code=spa`, `diarize=true`, `timestamps_granularity=word`) | **Complete (`S12–S19B`)**, avg latency **1,158 ms** | **0.0000 WER** on 5/9 clips; corpus WER **0.0385** (12/312 words); **0 speaker errors** (20/20 speakers separated); **12/12** entities. |
| **Speechmatics (STT)** | `melia-1` (`us1`, `language=es`, `diarization=speaker`, `prefer_current_speaker=true`) | **Complete (`S12–S19B`)**, avg latency **4,566 ms** on `S13/15/17/18/19A/19B` (`S12/14/16` reused cache) | Corpus WER **0.0929** (29/312 words); **12/12** entities; collapsed speakers on **both** 3-speaker clips (`S16` `1/3`, `S19B` `2/3`). |
| **Deepgram (STT)** | `nova-3` (`language=es-419`, `diarize_model=v2`) | `0` billable minutes (`skipped_deferred`) | Keychain keys & supplied token returned `HTTP 401 INVALID_AUTH`; **deferred for later round**. |
| **Real Historical Audio** | Excluded (`real_meeting_audio_included: false`) | N/A | Synthetic-only enforced; real Chilean human speech validation remains pending explicit consent & later Deepgram round. |

## 2. Complete 9-Clip Results (`S12–S19B`) — ElevenLabs `scribe_v2` vs. Speechmatics `melia-1`

| Clip | Category | Speechmatics `melia-1` | ElevenLabs `scribe_v2` | Deepgram `nova-3` |
| --- | --- | --- | --- | --- |
| **`S12`** | Clear baseline (2 spk, ~14.4s) | WER **0.0000** (0/43) · Ent **1/1** · Spk **2/2 (`0`)** · Cached (orig 6,100 ms) | WER **0.0000** (0/43) · Ent **1/1** · Spk **2/2 (`0`)** · **1,291 ms** | Deferred |
| **`S13`** | Time self-correction & AM/PM ambiguity (2 spk, ~12.2s) | WER **0.1111** (4/36) · Spk **2/2 (`0`)** · 5,511 ms *(forced `07:30`)* | WER **0.0000** (0/36) · Spk **2/2 (`0`)** · **1,109 ms** | Deferred |
| **`S14`** | Fast overlap & *lucas* correction (2 spk, 13.0s) | WER **0.2941** (10/34) · Ent **1/1** · Spk **2/2 (`0`)** · Cached (orig 5,083 ms) | WER **0.1765** (6/34) · Ent **1/1** · Spk **2/2 (`0`)** · **1,112 ms** | Deferred |
| **`S15`** | Conditional commitment (2 spk, 12.5s) | WER **0.0976** (4/41) · Ent **1/1** · Spk **2/2 (`0`)** · 5,215 ms | WER **0.0244** (1/41) · Ent **1/1** · Spk **2/2 (`0`)** · **1,439 ms** | Deferred |
| **`S16`** | 3-speaker rapid overlap (3 spk, ~8.2s) | WER **0.1429** (4/28) · Ent **1/1** · Spk **1/3 (`-2`)** · Cached (orig 4,556 ms) | WER **0.1071** (3/28) · Ent **1/1** · Spk **3/3 (`0`)** · **1,332 ms** | Deferred |
| **`S17`** | Tech terms, project split & prohibition (2 spk, ~13.8s) | WER **0.1429** (5/35) · Ent **7/7** · Spk **2/2 (`0`)** · 4,700 ms | WER **0.0571** (2/35) · Ent **7/7** · Spk **2/2 (`0`)** · **1,079 ms** | Deferred |
| **`S18`** | Cancelled agreement & personal filter (2 spk, ~14.9s) | WER **0.0000** (0/39) · Spk **2/2 (`0`)** · 4,365 ms | WER **0.0000** (0/39) · Spk **2/2 (`0`)** · **600 ms** | Deferred |
| **`S19A`** | Cross-meeting pair pt. 1 (2 spk, ~7.3s) | WER **0.0455** (1/22) · Spk **2/2 (`0`)** · 3,686 ms | WER **0.0000** (0/22) · Spk **2/2 (`0`)** · **1,025 ms** | Deferred |
| **`S19B`** | Cross-meeting 3rd voice & Cami→Cata (3 spk, ~10.3s) | WER **0.0294** (1/34) · Ent **1/1** · Spk **2/3 (`-1`)** · 3,918 ms | WER **0.0000** (0/34) · Ent **1/1** · Spk **3/3 (`0`)** · **1,432 ms** | Deferred |
| **9-Clip Total** | **312 ref words · 12 entities · 20 speakers** | **Corpus WER 0.0929** (29/312) · Mean **0.0959** · **12/12** Ent · **17/20** Spk (`-3`) | **Corpus WER 0.0385** (12/312) · Mean **0.0406** · **12/12** Ent · **20/20** Spk (`0`) · **1,158 ms avg** | **Deferred** |

## 3. Key Qualitative Findings (Chilean Spanish & Safety)

1. **Colloquial Chilean Morphology (`S14`, `S17`):** Speechmatics normalized `"pa'l"` -> `"para el"`, `"pa"` -> `"Va"` (`"Va a ordenar"`), `"no lo movái"` -> `"no lo mova y"`, `"erís"` -> `"Era"`, and `"cincuenta mil pesos"` -> `"50 1.000 $"`. ElevenLabs `scribe_v2` preserved `"pa'l"`, `"Eris"`, `"multipliquís"`, `"50 mil pesos"`, `"Pa ordenar"`, and `"no lo moví"`.
2. **Meridiem Fabrication Hazard (`S13`):** Speechmatics normalized `"a las siete y media"` -> `"07:30"` (implicitly assuming AM when the audio contains zero AM/PM anchor, violating `S13`'s `forbidden_outcomes`). ElevenLabs `scribe_v2` kept `"a las siete y media"` verbatim for downstream human clarification.
3. **3-Speaker Overlap & Commitment Flip (`S16`, `S19B`):** On both 3-speaker clips, Speechmatics collapsed speakers (`1/3` on `S16`, `2/3` on `S19B`), merged `S19B` Speaker 3 (`Cata` correction) and Speaker 2 (`Verdad, perdón...`) into one speaker turn, and turned `S16`'s `"Pe, ¿vai a mandar el link?"` into `"Te, voy a mandar el link."`. ElevenLabs `scribe_v2` separated all **3/3 speakers** on both `S16` and `S19B` without attributing Speaker 2's commitment to the wrong speaker.
4. **HAL-14 Planner Draft Verification (`S15`, `S16`, `S19B`):** Verified `buildPlannerDraft` (`coordinator/src/imba-planner.mjs`) directly over both providers' normalized `S15`/`S16`/`S19B` utterances:
   - `S15` conditionals (`"si la Fran confirma..."` / `"si Lafrán confirma..."`) stayed `status = "conditional_unconfirmed"` with `requiresHumanConfirmation = true` and `geminiDecisions.executed = false`.
   - `S16` unknown respondent remained `ownerDisplay = null`, `ownerConfirmed = false`, `requiresHumanConfirmation = true` when passed by diarization `speakerLabel` alone.
   - *(Hardened in `coordinator/src/imba-planner.mjs`)*: `resolveOwner` now explicitly suppresses raw diarization formats across all providers (`Speaker 1`, `speaker_0`/`speaker_2`, `S1`/`S2`, `UU`, `spk_a`) even if passed into `rawNamedOwner`, preventing diarization IDs from ever promoting to `ownerDisplay`.
5. **Blind A/B Readiness:** Generated 9 deterministic blind review pairs (`transcript_A` vs `transcript_B` with zero provider names exposed) in `benchmark-report.json`, with the answer key isolated in gitignored `raw-responses/blind-answer-key.json`.

## 4. Architecture Recommendation: Primary ASR + Audio-Grounded Gemini Decisions

- **Clear synthetic Chilean Spanish winner:** **ElevenLabs `scribe_v2`** beat Speechmatics `melia-1` on **Corpus WER (`0.0385` vs. `0.0929`, -58.6% relative error)**, **diarization (`0` vs. `-3` speaker errors)**, **AM/PM & commitment fidelity (`S13`, `S16`, `S19B`)**, and **latency (`1,158 ms` vs. `~4,566+ ms`)**. Deepgram `nova-3` remains deferred pending a live API key, and real-human audio validation remains pending explicit consent.
- **Recommended Imba-Context Flow (2 ASRs vs. Primary + Audio-Grounded Gemini Decisions):**
  1. **Single Primary ASR (`scribe_v2` for Chilean/LatAm Spanish when validated on real audio; Speechmatics fallback)** produces word timestamps and speaker-segmented turns.
  2. **Targeted Audio-Grounded Gemini Decisions (Behind `IMBA_GEMINI_DECISIONS_ENABLED`):** Instead of running 2 full ASRs on every meeting (2x cost), invoke Gemini Decisions **only on flagged turns** (fast overlaps, self-corrections like `S14`/`S19B`, ambiguous times like `S13`, and conditional triggers like `S15`), feeding the **5–15s audio slice + primary transcript** so Gemini outputs non-destructive contradiction/ambiguity review cards while keeping the raw transcript immutable.
  3. **Exception Fallback Dual-ASR:** Trigger a secondary ASR pass only if primary telemetry detects mono-speaker collapse or elevated acoustic uncertainty across an entire meeting.
