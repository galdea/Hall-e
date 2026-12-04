# Codex handoff — 2026-12-04

Owner split: **Codex** has Play Console, App Store Connect and Cloudflare access and does deploys, secrets, store packaging and anything needing those consoles. **Claude Code** implements UX/UI and backend. Read `AGENTS.md`, `docs/ci-policy.md`, `docs/release-verification-policy.md`, `docs/release.md` first.

Branch: `fix/prod-readiness-audit` (on `feat/calendar-create-events` @ `24b4fec`). Audit: `docs/audits/2026-12-03-production-readiness.md`. Design for what comes next: `docs/architecture/decisions/0012-multi-user-meeting-context.md` (Proposed).

## 1. Verify what Claude Code could not (no Android SDK on that Mac)
1. `cd android && ./gradlew testDebugUnitTest assembleDebug` — the Kotlin in commits `d30770d` and later is **uncompiled**. Fix compile errors minimally; report each.
2. `cd android/mobile-ui && npm ci && npm run build && npm test && npm run verify-assets` — rebuild `app/src/main/assets/orbita/` so the Imba/CSS changes ship. Commit the rebuilt bundle.
3. Install on a real Android phone: sign in, record, transcribe, see it on the Mac; delete a recording; offline launch.

## 2. Independent review (required by `AGENTS.md`, different provider)
Review `git diff 24b4fec..fix/prod-readiness-audit` and ADR 0012. Record the result in the ADR's *Review record* and the audit doc. Claude-on-Claude review does not count.

## 3. Staging
1. Redeploy `halle-account-staging` from this branch (`wrangler.account.staging.jsonc`); apply every `coordinator/account-*.sql` in sorted order.
2. Confirm `GET https://halle-account-staging.gabriel-aldea.workers.dev/account/v1/auth/methods` returns `{"google":true,"email":true}` (today it 404s: staging runs older code).
3. Session renewal check: a session older than 15 days returns a later `expiresAt` from `GET auth/session`.

## 4. Owner decisions to carry out (ask the owner where marked)
- **Mac Google Calendar (blocker):** the shipped Desktop client ID has no secret and Google rejects the exchange (`docs/calendar-setup.md`). Either ship the Desktop client secret in the build (Google treats installed-app secrets as non-confidential) or move calendar OAuth to the service web client. *Ask the owner.* Then verify on a Mac with no imported client.
- **Workers plan:** ADR 0012 recommends Workers Paid before open signup (Free: 100k req/day, D1 500 MB/db). *Ask the owner.*
- **Per-owner storage:** set `ACCOUNT_ARCHIVE_BYTES_PER_OWNER` against D1 size × expected users.
- **Enrollment:** tester roster first, then `ACCOUNT_ENROLLMENT=verified-public`.

## 5. Production service (per `docs/release.md`)
Create D1 `halle-account`, fill placeholders in `wrangler.account.production.jsonc` (or `.library.jsonc`), set secrets (`ACCOUNT_AUTH_SECRET`, Google web client pair, mail sender), **enable observability**, deploy, apply migrations, confirm `auth/methods`.

## 6. Store packaging
- Mac: `HALLE_ACCOUNT_ORIGIN`, `ALLOW_PACKAGED_ACCOUNT_ORIGIN=1`, `HALLE_GOOGLE_DESKTOP_CLIENT_ID` (+ secret per §4); notarize with the calendar entitlement (audit M28).
- Android: production `HALLE_ACCOUNT_ORIGIN`; register the Android OAuth client with the Play App Signing SHA-1; Play data-safety form must mention account sync, AI-tool access and sharing once ADR 0012 slices ship; `SCHEDULE_EXACT_ALARM` declaration.
- Run the two-device check in `docs/release.md` before any customer build.

## 7. Later, per ADR 0012 slice (when Claude Code lands each)
Create the KV namespace (OAuth) and R2 binding (screen frames) per profile; apply new migrations; flip `ACCOUNT_TEAMS` / `ACCOUNT_SHARE_LINKS` / `ACCOUNT_MCP` on staging first; connect Claude Code and Codex to staging `/mcp` and call each tool.

Never: raise Actions budget, use paid runners, deploy production without the owner's go, or ship a build pointing at staging.
