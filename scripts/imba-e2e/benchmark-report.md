# IMBA Context — Chilean Spanish E2E Audio & ASR Benchmark Report

**Status:** ElevenLabs `scribe_v2` vs. Speechmatics `melia-1` synthetic pilot **complete**; Deepgram `nova-3` **blocked on HTTP 401** (`INVALID_AUTH` / `Invalid credentials.`)  
**Corpus Mode:** Synthetic-only (`real_meeting_audio_included: false`)  
**Fixtures Manifest:** [chilean-fixtures.json](manifests/chilean-fixtures.json) · **Pinned Checksums:** [pinned-audio-checksums.json](manifests/pinned-audio-checksums.json) · **Voice Inventory:** [voice-inventory.json](manifests/voice-inventory.json)

## 1. Account, Provider & Credit Summary

| Provider | Model / Config | Status & Spend | Notes / Blocker |
| --- | --- | --- | --- |
| **ElevenLabs TTS (Fixtures)** | `eleven_multilingual_v2` (`es-CL` voices) | **5,368** credits used (`1,453 -> 6,821`), **3,179 / 10,000** remaining ($0 spent) | **50** strict Chilean voices inventoried; **50** probes + **9** multi-speaker `.m4a` clips (`S12`–`S19B`) pinned by SHA-256. |
| **ElevenLabs Scribe (STT)** | `scribe_v2` (`language_code=spa`, `diarize=true`, `timestamps_granularity=word`) | Completed 3-clip pilot (`35s`, avg latency **1,245 ms**) | Zero-error diarization on `S12` (2/2), `S14` (2/2), and `S16` (3/3); lowest WER across all 3 pilot clips. |
| **Speechmatics (STT)** | `melia-1` (`us1`, `language=es`, `diarization=speaker`, `prefer_current_speaker=true`) | Preflight `200 OK`; cached raw outputs reused from initial 35s pilot (orig avg latency **5,246 ms**) | Exact baseline on `S12`, higher WER on Chilean contractions (`S14`), and collapsed 3 speakers into 1 on `S16`. |
| **Deepgram (STT)** | `nova-3` (`language=es-419`, `diarize_model=v2`) | `0` billable minutes (rejected at auth) | **Blocked:** Keychain keys and supplied token returned `HTTP 401 INVALID_AUTH` (`Deactivated token` / `Invalid credentials.`). |
| **Real Historical Audio** | Excluded (`real_meeting_audio_included: false`) | N/A | Synthetic-only enforced; real Chilean human speech validation remains pending consented corpus + active Deepgram key. |

## 2. Paired Pilot Results (`S12`, `S14`, `S16`) — ElevenLabs `scribe_v2` vs. Speechmatics `melia-1`

| Clip | Category | Speechmatics `melia-1` | ElevenLabs `scribe_v2` | Deepgram `nova-3` |
| --- | --- | --- | --- | --- |
| **`S12`** | Clear baseline (2 spk, 14s) | WER **0.0000** (0/43) · Spk **2/2** · Latency 6,100 ms | WER **0.0000** (0/43) · Spk **2/2** · Latency **1,291 ms** | Blocked (`401 INVALID_AUTH`) |
| **`S14`** | Fast overlap & *lucas* correction (2 spk, 13s) | WER **0.2941** (10/34) · Spk **2/2** · Latency 5,083 ms | WER **0.1765** (6/34) · Spk **2/2** · Latency **1,112 ms** | Blocked (`401 INVALID_AUTH`) |
| **`S16`** | 3-speaker rapid overlap (3 spk, 8s) | WER **0.1429** (4/28) · Spk **1/3 (`-2`)** · Latency 4,556 ms | WER **0.1071** (3/28) · Spk **3/3 (`0`)** · Latency **1,332 ms** | Blocked (`401 INVALID_AUTH`) |
| **Pilot Total (35s)** | **3 clips** | Mean WER **0.1457** · Speaker errors **-2** (`S16`) | Mean WER **0.0945** · Speaker errors **0** | Not scored |

### Key Qualitative Findings (Chilean Spanish)
1. **Colloquial Chilean Morphology (`S14`):** Speechmatics normalized `"pa'l"` to `"para el"`, misheard `"erís"` as `"Era"`, and rendered `"cincuenta mil pesos"` as `"50 1.000 $"`. ElevenLabs `scribe_v2` preserved `"pa'l"`, `"Eris rápido pa' notar"`, `"multipliquís"`, and `"50 mil pesos"`.
2. **Overlap Diarization & Commitment Safety (`S16`):** Under rapid 3-speaker overlap (`8.51s`), Speechmatics collapsed all 3 speakers into `S1` (`1/3`) and transcribed `"Pe, ¿vai a mandar el link?"` as `"Te, voy a mandar el link."` (inverting a question to Pe into a self-commitment). ElevenLabs `scribe_v2` separated all **3 speakers (`3/3`)** and preserved `"Pe, ¿vais a mandar el link?"`.
3. **Entity Scorer Note (`S14`):** Both providers actually captured `"50 lucas"` + `"50 mil"` / `"50 1.000 $"`; the automated scorer flagged `50000` missing because `scoreTranscriptEntities` checks `"50 lucas"` / `"50.000"` / `"50000"` / `"cincuenta mil"` rather than `"50 mil"`.

## 3. Architecture Recommendation: Primary ASR + Audio-Grounded Gemini Decisions

- **Best Chilean Spanish ASR on tested pilot:** **ElevenLabs `scribe_v2`** (mean WER `0.0945` vs. `0.1457`, `3/3` overlap diarization vs. `1/3`, and `~1.25s` latency vs. `~5.25s`). Deepgram `nova-3` remains untested pending a non-deactivated API key.
- **Should Hall-e run 2 ASRs + Gemini Decisions?** Running two full paid ASR pipelines on every meeting **doubles ASR cost** and rarely improves clean segments. Instead, the highest-ROI architecture is:
  1. **Single Primary ASR (`scribe_v2` for Chilean Spanish when validated on real audio; Speechmatics/Deepgram fallback)** to produce word timestamps + speaker turns.
  2. **Selective Audio-Grounded Gemini Decisions Pass (Flag-Gated):** Run Gemini Decisions **only on flagged low-confidence spans, speaker overlaps, amounts/dates, and conditional commitments** (like `S14` amount corrections or `S16` overlapping turn boundaries), feeding the **actual short audio slice + primary transcript** to Gemini so it proposes non-destructive corrections/ambiguity flags for human review (`HAL-14`) without paying 2x ASR on the whole recording.
  3. **Exception for Critical / High-Disagreement Clips:** Only invoke a second ASR (e.g., Speechmatics + Scribe) if primary diarization flags single-speaker collapse or high acoustic noise, then let Gemini Decisions adjudicate against the audio clip.
