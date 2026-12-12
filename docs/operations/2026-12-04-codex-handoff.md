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

## 7. New in this branch (ADR 0012 rev 3: share links, AI connection, meeting photos, Microsoft sign-in)
Code is merged on `fix/prod-readiness-audit` (server `feat/rev3-server`, Mac `feat/rev3-mac`, Android `feat/rev3-android`). Everything is **off until you switch it on**; do it on staging first.
1. **Migrations:** apply every `coordinator/account-*.sql` in sorted order (new: `account-agent-tokens.sql`, `account-photos.sql`, `account-shares.sql`; changed: `account-browser.sql`, `account-versions.sql`). No database has applied an intermediate version of `account-photos.sql`; if one ever did, drop and recreate `account_meeting_photos` before deploying.
2. **Switches (staging first):** `ACCOUNT_SHARE_LINKS=on`, `ACCOUNT_MCP=on` (both need `ACCOUNT_PUBLIC_ORIGIN`). Photos are on wherever the `ACCOUNT_AUDIO` R2 binding exists (`ACCOUNT_MEETING_PHOTOS=off` disables; `ACCOUNT_PHOTO_BYTES_PER_OWNER`, default 256 MiB). **Owner decision:** the library (Free) profile has no R2, so photos are off there; adding R2 needs the account's R2 subscription.
3. **Microsoft sign-in (Outlook/Hotmail/work):** Entra app registration — multi-tenant + personal Microsoft accounts; redirect `ACCOUNT_PUBLIC_ORIGIN + /account/v1/auth/browser/callback` (same as Google); **add optional ID-token claim `xms_edov`** (otherwise every work/school account gets 403 `email_unverified`); secrets `ACCOUNT_MICROSOFT_CLIENT_ID`, `ACCOUNT_MICROSOFT_CLIENT_SECRET`. Recreating the app registration changes every user's Microsoft subject → users recover with email code + re-link.
4. **Android App Link return:** set `ACCOUNT_ANDROID_PACKAGE` (comma list: `app.halle.companion`, plus staging/preview variants that need it) and `ACCOUNT_ANDROID_CERT_SHA256` (Play App Signing SHA-256, uppercase colon form; plus upload/debug certs for test builds). Check `GET /.well-known/assetlinks.json`. The Android build's `HALLE_ACCOUNT_ORIGIN` host must equal `ACCOUNT_PUBLIC_ORIGIN`'s.
5. **Staging verification (two devices):**
   - Sign in on Mac and phone with **Google** and **Microsoft** buttons; confirm Imba-Context reopens by itself (no typed code). Personal Outlook account accepted; a work account without `xms_edov` refused with a clear message.
   - Mac: "Crear enlace" on a transcript → open the link in a private window → Copiar / Descargar .md → "Desactivar" → link 404s.
   - Mac Settings → "Conectar IA" → create token → paste the Claude Code command and the Codex snippet → in each tool call `list_meetings`, `get_transcript`, `search_transcripts`, `list_meeting_photos`, `get_meeting_photo` → revoke → the tool gets 401.
   - Phone: open a meeting recorded on the Mac → "Agregar fotos" (gallery + camera) → photos appear on the Mac; delete one on either side.
   - Run `scripts/account-workerd-smoke.mjs` (needs miniflare) once before a release candidate — not run by Claude Code.
6. **Store/privacy:** Play data-safety and App Store privacy must now mention photos uploaded to the account, public share links and AI-tool access. **Open question (App Review 4.8):** with Google/Microsoft sign-in, does the Mac App Store build need Sign in with Apple? Ask the owner; the design is in ADR 0012 rev 3.

Never: raise Actions budget, use paid runners, deploy production without the owner's go, or ship a build pointing at staging.
