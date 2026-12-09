# IMBA Context — Chilean Spanish E2E Audio & Paired ASR Benchmark Report

**Status:** ElevenLabs S12–S19B synthesis & Speechmatics pilot **complete**; Deepgram **blocked on HTTP 401** (`INVALID_AUTH` / `Deactivated token`)  
**Corpus Mode:** Synthetic-only (`real_meeting_audio_included: false`)  
**Fixtures Manifest:** [chilean-fixtures.json](manifests/chilean-fixtures.json) · **Pinned Checksums:** [pinned-audio-checksums.json](manifests/pinned-audio-checksums.json) · **Voice Inventory:** [voice-inventory.json](manifests/voice-inventory.json)

## 1. Account, Voice Inventory & Credit Summary

| Provider | Observed State | Credits / Usage | Notes / Blocker |
| --- | --- | --- | --- |
| **ElevenLabs** | Signed in via Chrome (`galdea@imba.cl`, Free `$0/mo`) | **5,368** credits used in session (`1,453 -> 6,821`), **3,179 / 10,000** remaining ($0 spent) | Discovered **50** strict Chilean voices (`es-CL` / `accent=chilean`, all `free=true`, `rate=1`); excluded **626** non-Chilean search hits. Pinned **50** standardized probes (`probe-*.mp3`) + **9** multi-speaker `.m4a` fixtures (`S12`–`S19B`). |
| **Speechmatics** | Keychain `cl.gabriel.hall-e` / `speechmatics#batch-transcription` (`us1`, `model_training_confirmed_off=1`) | Preflight `200 OK`; pilot spent **35s** (0.58 min) on `melia-1` (`language=es`, `diarization=speaker`) | Completed 3-clip pilot (`S12`, `S14`, `S16`). |
| **Deepgram** | Keychain `deepgram#prerecorded-transcription` & `-fallback` | `0` billable minutes (rejected at auth) | **Blocked:** primary returned `HTTP 401 INVALID_AUTH`; fallback returned `HTTP 401 Deactivated token`. |
| **Real Historical Audio** | Excluded (`real_meeting_audio_included: false`) | N/A | Synthetic-only enforced; real Chilean human speech validation remains pending until consented corpus + active Deepgram key. |

## 2. Pinned Synthetic Audio Fixtures (`S12`–`S19B`)

| ID | Path | Duration | SHA-256 | Voices Used |
| --- | --- | --- | --- | --- |
| `S12` | `scripts/imba-e2e/audio/S12-reassignment.m4a` | 14.71s | `9ab311d2e99747ce437771ee40bb3681d173de198d230fa511423397e5d11f75` | Lore, Andrés |
| `S13` | `scripts/imba-e2e/audio/S13-time-correction.m4a` | 12.50s | `80a50aad53eb63f1236600250e41013aaba548967c4a0e56cdb951f19db0dce1` | Emma, Lore |
| `S14` | `scripts/imba-e2e/audio/S14-amount-lucas.m4a` | 13.33s | `6fccdf3137f0aad6c1988baf2e1d91257afc04e60262e91f7e813eeb8e4b6339` | Andrés, Emma |
| `S15` | `scripts/imba-e2e/audio/S15-conditional.m4a` | 12.76s | `0567dbb9e7df7c939f947a944cd1f888d5428c83088161b9cb2f338a7a2f53a9` | Lore, Andrés |
| `S16` | `scripts/imba-e2e/audio/S16-overlap-link.m4a` | 8.51s | `f976e0d3f9cd206dda8add37adb5fcae8fb313897b8636db471e0988e56ff5a0` | Lore, Emma, Andrés |
| `S17` | `scripts/imba-e2e/audio/S17-webc-riela.m4a` | 14.09s | `7cd4a7597fa50807380197a9c16b4441c382eef79e9d4ee45b00edb632a808fc` | Andrés, Lore |
| `S18` | `scripts/imba-e2e/audio/S18-personal-filter.m4a` | 15.16s | `ce7080e83a043373d4173d55bca5409e550ea6a19c4e1f45d9a57f2493c583b6` | Lore, Emma |
| `S19A` | `scripts/imba-e2e/audio/S19A-pair-meeting1.m4a` | 7.54s | `defae7b2ce84e3599dfc594848dc252061c7c81449f9df15deb1a9f2924fa2b2` | Lore, Andrés |
| `S19B` | `scripts/imba-e2e/audio/S19B-pair-meeting2-cata.m4a` | 10.58s | `fd23afbade9febf879c2124adbd18b1bd457e17a9159e46da05c3114b17262f4` | Lore, Andrés, Ignacio |

## 3. Pilot Benchmark Results (`S12`, `S14`, `S16`) — Speechmatics `melia-1` vs. Deepgram

- **Deepgram (`nova-3`, `es-419`):** Not scored (`HTTP 401 INVALID_AUTH` on all 3 clips).
- **Speechmatics (`melia-1`, `language=es`, `diarization=speaker`, `prefer_current_speaker=true`):**

| Clip | Category | Duration | Latency | WER (norm) | Speakers (Obs / Exp) | Key Observations |
| --- | --- | --- | --- | --- | --- | --- |
| `S12` | Clear baseline | 14s | 6,100 ms | **0.0000** (0/43) | **2 / 2** (`S1, S2, S1`) | Exact verbatim match including `"po"`, `"Dani"`, `"bacán"`. |
| `S14` | Fast overlap & lucas correction | 13s | 5,083 ms | **0.2941** (10/34) | **2 / 2** (`S1, S2, S1`) | Normalized `"pa"` -> `"para"`, `"erís"` -> `"Era"`, `"cincuenta mil pesos"` -> `"50 1.000 $"`, `"50 lucas"` preserved. |
| `S16` | 3-speaker rapid overlap | 8s | 4,556 ms | **0.1429** (4/28) | **1 / 3** (`-2` delta) | Collapsed all 3 voices into `S1`; misheard `"Pe, ¿vai a mandar el link?"` as `"Te, voy a mandar el link."` (flips speaker intent). |

> **Note:** Conclusions remain synthetic-only and single-provider until Deepgram credentials are rotated and a consented real Chilean human speech sample is evaluated separately.

## 4. Next Step to Complete Paired Comparison

Update the Deepgram Keychain item (`cl.gabriel.hall-e` / `deepgram#prerecorded-transcription`) or pass `DEEPGRAM_API_KEY=...`, then run:

```bash
node scripts/imba-e2e/benchmark-asr.mjs --preflight
node scripts/imba-e2e/benchmark-asr.mjs --run --allow-spend --pilot-only
node scripts/imba-e2e/benchmark-asr.mjs --run --allow-spend
```
