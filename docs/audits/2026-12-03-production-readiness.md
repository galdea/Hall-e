# Hall-e production-readiness audit — 2026-12-03

Candidate audited: `feat/calendar-create-events` @ `24b4fec` (135 commits ahead of `main` 598e080: Órbita Android shell, screen recording, Mac Spanish copy wave C, the six `fix/audit-*` branches answering the 2026-12-02 audit, and the 2026-12-03 account/sync/phone-transcript work). Fixes from this audit are on `fix/prod-readiness-audit` (based on `24b4fec`).

## Evidence (local only — not hosted verification)

| Check | `24b4fec` | `fix/prod-readiness-audit` (working tree) |
| --- | --- | --- |
| `make test` (Swift) | 957 tests / 107 suites pass | 960 / 107 pass on the final tree |
| `coordinator` `node --test` | 142/142 | 145/145 |
| `android/mobile-ui` `npm test` | — | 26/26 |
| `android/mobile-ui` `npm run verify-assets` | — | **FAILS — `assets/orbita/` not rebuilt (needs `npm ci && npm run build`)** |
| Android Gradle unit tests / compile | **not run — no Android SDK on this Mac** | **not run — Kotlin changes are uncompiled** |
| App launched / real device / real provider | not done | not done |

Live (unauthenticated, read-only) checks, 2026-12-03:
- Pairing coordinator `halle-shared-session-coordinator…workers.dev` — up.
- Staging account service `halle-account-staging…workers.dev` — up (`GET meetings` → 401), **but running older code**: `GET /account/v1/auth/methods` → 404. Both clients call that route before sign-in (`AccountEntryView.swift:190`, `AccountCalendarActivity.kt:31`), so today's builds can't complete sign-in against staging until it's redeployed.
- Production `halle-account…workers.dev` — not deployed (Cloudflare 1042).

## Client ↔ server contract

Mac and Android calls to the **account service** were traced against its routes: no method/path/body/response mismatches found. Not verified: Mac `account/delete`, `transcript-archive/{id}`, `projects` GET/PUT body shapes; and the **pairing worker** (`coordinator/src/worker.mjs`, shared-session phone↔Mac link) was not traced against either client.

## Findings and status

### Blockers
| # | Finding | Status |
| --- | --- | --- |
| 1 | Sessions are a fixed 30 days with no renewal; on expiry (or any 401) the Mac hides the user's own local recordings and refuses to record until an online re-sign-in (`AccountAgendaModel.swift:238,289`) **Mitigated, still open.** Server slides expiry on `GET auth/session` when <15 days remain; Mac adopts it. Android does not adopt it. Any 401, roster removal or service outage still hides local recordings on the Mac and blocks recording — the real fix (local library and recording independent of a live session) is not done. |
| 2 | Google Calendar on Mac can't work on any Mac but the developer's: bundled Desktop client ID has no secret and overrode a user-imported client (`GoogleClientConfig.swift`) | **Regression fixed** (imported client with a secret wins; secret-less config fails fast). Real fix is an **owner decision**: ship the Desktop client secret (Google treats installed-app secrets as non-confidential) or move calendar OAuth to the service web client. |
| 3 | Server: expired archive-upload drafts are counted against the per-owner cap and only the 4 globally oldest are reaped → multi-user permanent `507 archive_quota` | **Fixed** + two-owner regression test |
| 4 | Android: deleting a phone recording leaves its transcript on the phone and in the account | **Partly fixed**: local text + queue row cleared. The cloud import delete (`DELETE /meetings/{m}/imports/{i}`) is **still a TODO** (`MainActivity.kt` ~:852). |

### Majors
| Finding | Status |
| --- | --- |
| Missing `account_transcript_usage` row → permanent 507 (inner JOIN) | Fixed (LEFT JOIN + computed fallback) + test |
| Mac: one 429/5xx on `auth/session` disables features until relaunch | Fixed + test |
| Android: one failing outbox item aborts the whole sync (no pull, no uploads) | Fixed (per-item isolation; 401 still logs out) — uncompiled |
| Android: delete dialog omits the cloud-copy warning for phone transcripts | Fixed — uncompiled |
| Android: no way to delete one synced phone transcript from the cloud | Open |
| Server: per-owner 128 MiB default on a 500 MB D1 Free DB; no global ceiling | Open — **owner config decision** |
| Server: inline `putArchive` buffers up to 24 MiB | Left as-is deliberately (Mac's inline fallback can legitimately exceed a 16 MiB cap); needs hosted measurement |
| Non-roster email gets a fake "code sent" and burns attempts | Open — tied to enrollment decision (`ACCOUNT_ENROLLMENT=verified-public`) |

### UX/UI shipped in this branch
Mac: email-code step shows where the code went, resend, one-time-code field, Sign in disabled when empty; Mac App Store "update" path; Spanish/accessible labels on sync status, menu-bar icon while recording ("Hall-e · grabando"), popover chevrons and gear; storage jargon replaced; onboarding says the account is required; Google Cloud walkthrough hidden unless the shipped client can't connect (or debug/staging).
Android: engine errors and the shared-device screen in Spanish (no "lease"/"handoff"); Spanish is now the default resource locale (`values/`), English in `values-en/`; unknown status → "Estado desconocido"; 48px trash target; calendar days announce meeting count; sign-in retry instead of dead buttons; reassurance line when signed out. **The Órbita web bundle (`assets/orbita/`) must be rebuilt (`npm ci && npm run build` in `android/mobile-ui`) for the Imba/CSS changes to ship.**

### UX backlog (not done)
Date/time pickers for booking on Android (free-text `AAAA-MM-DD HH:mm` today); "Nueva reunión" hidden until a day is tapped (both platforms); Android nav hidden when signed out; Mac Settings entirely behind sign-in; a popover line showing sync state / pending uploads; one shared terminology ("Agenda de mi cuenta" vs "Agenda privada"); fixed font sizes and popover size.

## Not covered by this audit
- Today's Mac audio capture / private-tone verification, EventKit permission fencing and booking-conflict commits (`8c26596`, `a17d60a`, `aeb3f3e`, `b722956`, `8b1a4f2`, `57079a1`).
- Whether the six `fix/audit-*` branches correctly close each 2026-12-02 B/M finding.
- The pairing worker contract (above). App launch, real devices, real provider calls.
- **Review gate:** the fixes were written and reviewed by Claude models. `AGENTS.md` asks for a distinct-provider review (e.g. Codex or Gemini); that gate is **unmet**.
- Source of the Codex thread: inferred from timing and authorship (the thread lives on Codex's cloud host and was not readable here).

## Owner-only steps before other users (agents must not do these)
1. Redeploy **staging** from the candidate and apply `coordinator/account-*.sql` in sorted order; confirm `GET /account/v1/auth/methods` returns `{"google":true,"email":true}`.
2. Decide the Google Desktop client secret question (blocker 2) and set `HALLE_GOOGLE_DESKTOP_CLIENT_ID` (+ secret if chosen) for Mac packaging.
3. Production service per `docs/release.md`: Free account + D1 `halle-account`, fill placeholders in `wrangler.account.library.jsonc` / `.production.jsonc`, set secrets (`ACCOUNT_AUTH_SECRET`, Google web client pair, mail sender), turn **observability on**, pick `ACCOUNT_ARCHIVE_BYTES_PER_OWNER` against the 500 MB D1 ceiling × expected users.
4. Enrollment: keep the roster for the first testers, or set `ACCOUNT_ENROLLMENT=verified-public` for open registration.
5. Package both apps with `HALLE_ACCOUNT_ORIGIN` + `ALLOW_PACKAGED_ACCOUNT_ORIGIN=1`; Android with an SDK (compile + unit tests — this audit could not).
6. Two-device check (`docs/release.md` §59): test account, second calendar, overlapping slot, synthetic phone recording; plus a session older than 15 days renews.
