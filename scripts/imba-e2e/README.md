# Imba-Context E2E Chilean Spanish Audio & Paired ASR Benchmark

Tooling and manifests under `scripts/imba-e2e/` implement:
1. **Synthetic Chilean Spanish Fixtures (`S12`–`S19B` + `voice-probe-cl-v1`)** in [`manifests/chilean-fixtures.json`](manifests/chilean-fixtures.json), with `ground_truth` (verbatim text, speaker roles, entities, expected decisions, forbidden outcomes) strictly separated from app/ASR inputs.
2. **ElevenLabs Voice Inventory & Synthesis (`elevenlabs-synthesize.mjs`)** using only included free credits (`<= 8,547` remaining observed on Free plan), `ffmpeg` multi-speaker overlap assembly, and SHA-256 pinning (`manifests/pinned-audio-checksums.json`, audio stored in gitignored `scripts/imba-e2e/audio/`).
3. **Paired Deepgram vs. Speechmatics Batch Spanish Benchmark (`benchmark-asr.mjs`)** with:
   - `--preflight`: verifies Keychain/env credentials and checks `/balances` + `/usage` before any spend.
   - `--run --allow-spend`: sends identical `.m4a` bytes to Deepgram (`nova-3`, `language=es-419`, `diarize_model=v2`, `mip_opt_out=true`) and Speechmatics (`language=es`, `operating_point=enhanced`, `diarization=speaker`, `prefer_current_speaker=true`).
   - `--score-dir <dir> --blind-export`: reads the pinned per-clip response cache and exports complete A/B pairs with anonymous speaker labels. Omit `--blind-export` for WER, entity matches and speaker counts. The planner has separate checks. Historical caches without request settings can be scored offline. Live cache reuse also requires matching request settings.

## Guardrails

- **No Apple TTS** for E2E fixtures.
- **No paid ElevenLabs top-ups/overages**, and **no unverified Deepgram/Speechmatics spend**.
- **No real historical meeting audio** uploaded without explicit consent, local audio/transcript listening correction, and verified provider retention/credits.
- **No ground truth leakage** into Imba-Context or ASR requests.

## Local Verification

```bash
node --test scripts/imba-e2e/test-imba-e2e.mjs
node scripts/imba-e2e/elevenlabs-synthesize.mjs --dry-run
```
