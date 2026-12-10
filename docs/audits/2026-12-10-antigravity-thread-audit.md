# Audit of the Antigravity thread 22e6a2f6 — 2026-12-10

Scope: the commits that thread left on local `main` (`a9ab70b..b96a5b3`, 81 files, ~15.5k lines):
phone/Mac recording and transcription fixes, and IMBA shared projects Phases 1–4 (coordinator, Mac,
Android). Fixes are on branch `audit/imba-thread-22e6` (8 commits on top of `b96a5b3`).

Reviewers: four independent read-only audits (coordinator authz; schema/migration/deletion; Mac capture;
Android capture). The thread's code was authored by Gemini, so these Claude reviews are a different
provider from the author. The fixes below were written by Claude and still need a non-Claude review
(AGENTS.md) before release.

Verdict: audited, fixed and locally verified. End-to-end incomplete, release gate and deploy pending.

## Owner decisions applied

- Production scope: push and deploy (Worker + D1), with the owner's go at each outward step.
- Shared projects ship **off** in production (`ACCOUNT_SHARED_PROJECTS` unset).
- Device e2e may use a cloud provider.
- Android silent default: keep the zero-config cloud default and label it honestly in Ajustes.

## Findings fixed

### Coordinator (some affected personal, non-shared projects regardless of the flag)
- Any account could forge a membership tombstone and lock any user out of their own project (and make clients purge caches); a member could revoke the owner. Fixed: tombstones read only from the owning namespace; membership tombstones cannot be written through the generic sync route.
- Project-id collision: a copied project UUID could hijack another account's project and serve its transcripts via MCP. Fixed: `imba_shared_projects` refuses an id another account uses; MCP checks publication ownership.
- A co-admin could widen their own historical scope past `from_join`. Fixed.
- The `sharedProjects` flag was advertised but unenforced (routes used a different, default-on variable). Fixed: one switch, enforced in the central policy point, so routes, sync, adapters, planner and MCP all obey it.
- MCP served soft-deleted meetings and listed an account's own publications as extra meetings. Fixed (legacy parity).
- Concurrent schema migration after deploy raised `duplicate column name` → 503 burst. Fixed.
- Existence oracle (403 vs 404). Fixed: non-members get 404.
- Removing `ON DELETE CASCADE` was a no-op on existing D1 databases (no table rebuild). Instead of a risky rebuild, project deletion now removes shared rows explicitly, identically on old and new databases.
- Account-deletion relink: stale-prep race resurrected a deleted account's data; missing conflict guards made deletion permanently 503; departed user's id/email left behind; `last_admin_required` gave no remedy. Fixed.
- Guests could pull the full corpus through `/bundle` and MCP; a member could rewrite and hide another's context item; duplicate ids and revision races escaped as 503 or lost updates; one invitation could be accepted twice. Fixed.
- Audio storage advertised without an R2 bucket. Fixed.

Not changed by design: relinking per-user visibility/auto-share settings (they belong to the acting user, not the project owner).

### Mac
- AI-off auto-approve could leave a note stuck with no `.md` and no retry. Fixed (Save note retry).
- 409 `manifest_conflict` fell back to a BYO provider → double transcription/billing. Fixed.
- Imports shown as US$0 could be silently sent to a paid provider. Fixed (no automatic fallback for imports, as before the thread).
- Rejections not remembered across retries; unbounded 429/5xx retry against a monthly quota; auto-approve for AI-on users without transcript consent; revocation purge target taken from the response body; name-only cache folder deletion. Fixed.

### Android
- A chunk that failed transiently was skipped silently, the transcript published as complete, and the source audio then deleted. Fixed: retryable; genuine skips leave a visible gap marker and block pruning.
- An on-device transcript that "succeeds" with almost no text (seen live: 46 characters for 8 minutes) could also authorise deleting the audio. Fixed: pruning requires ≥ 60 characters per recorded minute.
- Checkpoint cleared before the text was durable (re-introduced the "stuck at chunk 1/9" class); temp chunks leaked; recognition cancelled on in-app navigation; direct uploads starved calendar sync. Fixed.
- An explicit on-device choice was still uploaded in the background. Fixed.
- Non-reproducible mobile-ui bundle (`verify-assets` could never pass). Fixed.
- 503-parked uploads needed a manual tap; shared-projects preview toggle unscoped and settable logged out; unavailable shared project shown as owned. Fixed.

## Verification (local only — not hosted evidence)

Candidate: `audit/imba-thread-22e6` on top of `b96a5b3`.

| Check | Result |
|---|---|
| `cd coordinator && node --test` | 254 pass, 0 fail (28 new regression tests; 19+ fail on `b96a5b3`) |
| `swift test` | 1089 tests in 120 suites + XCTest, 0 failures (before the last Mac test addition) |
| `cd android && ./gradlew :app:testDebugUnitTest` | 366 tests, 0 failures, 1 pre-existing skip |
| `cd android/mobile-ui && npm test && npm run verify-assets` | 79 pass; assets match a clean rebuild |
| `./gradlew :app:assembleRelease` (production origin, upload key) | built and installed on Pixel 7 Pro, data kept |
| `make run` (production origin) | built and installed in /Applications |
| `scripts/account-workerd-smoke.mjs`, `account-native-smoke.mjs` | **not completed**: workerd process killed (exit 137) on this Mac, identically on `b96a5b3`; tooling, not a regression |

### Device e2e (partial)
- Phone capture of a 71 s synthetic Spanish dialogue: recorded and saved (`1575fa94`, 82.5 s).
- Checkpoint resume verified on real data: the 67-minute 10:00 recording resumed at chunk 3/9 instead of restarting.
- Transcription of the test clip **did not complete**: it queued behind on-device recognition of the 67-minute recording, which runs ~6–9 min per 8-minute chunk with very little text.
- Mac capture not exercised (no scriptable start; owner chose phone only).

## Blockers before calling this production-ready

1. **Phone cloud transcription is broken in production.** Every private audio upload from the phone gets HTTP 503 (three recordings parked), and the Mac got `400 provider_not_allowed` from account cloud. The 503 is the worker's catch-all for an exception inside the upload route; the cause needs the production Worker logs. Until fixed, phones fall back to on-device recognition, which is slow and nearly empty on real meetings.
2. Non-Claude review of the fix commits (AGENTS.md).
3. Hosted exact-SHA release gate: Actions allowance appears exhausted (100% used); unknown via API.
4. Mac e2e (one short recording through capture → transcription → note) not run.
5. No ADR records the shared-projects authorization model; recommend one before enabling the flag.

## Codex deploy brief (Cloudflare / production `halle-account`)

1. From the pushed commit, deploy `wrangler.account.production.jsonc`; apply every `coordinator/account-*.sql` in sorted order (repeatable; no table rebuilds).
2. Keep `ACCOUNT_SHARED_PROJECTS` **unset** (shared projects off). `IMBA_SHARED_PROJECTS_ENABLED="off"` is an extra kill switch.
3. Diagnose the production 503 on `PUT/POST /account/v1/meetings/:id/recordings/:rec/...` from the phone: read Worker logs for the exception; check the `ACCOUNT_AUDIO` R2 binding exists in the deployed Worker, transcription provider secrets, and `ACCOUNT_ENABLE_TRANSCRIPTION`. Check why account cloud answers `provider_not_allowed` for elevenlabs, speechmatics and deepgram (allowed-provider configuration).
4. Confirm `GET /account/v1/auth/methods` and a real two-device sign-in after deploy.
5. Never raise the Actions budget or use paid runners.
