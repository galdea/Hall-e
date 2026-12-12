# 0012 — Imba-Context as every user's meeting context: AI access, sharing, teams, screen timeline

Date: 2026-12-04. Status: **Proposed — revision 2** after a same-family architecture review returned BLOCK (see *Revision 2* and *Review record*). Owner product decisions recorded 2026-12-04. The `AGENTS.md` different-provider review is **owed**. **Revision 2 supersedes §3 auth, §6 slices and any statement it contradicts.**

Base: `fix/prod-readiness-audit` (on `feat/calendar-create-events` @ `24b4fec`). Builds on ADR 0009 and 0010 (Proposed, `origin/docs/adr-0009-0010`) and ADR 0011 (Proposed). This ADR authorises no deployment, no secret, no billing change.

## Context

While Imba-Context lived on the owner's Mac, any AI tool could read the meeting transcripts as files. Imba-Context is becoming a multi-user product hosted on Cloudflare: the phone and the Mac sync through the account service, other people will sign up, and transcripts increasingly live in the cloud rather than in one folder. The owner wants Imba-Context to be "the go-to app for users' context of meetings":

1. every meeting's transcript, from phone and Mac, held in one place per user;
2. the user's own AI tools (Claude Code, Codex, Antigravity, others) can tap into it as easily as reading local files;
3. screen recordings are useful context when the user chooses to record;
4. projects can optionally be shared with other Imba-Context users as a team;
5. a transcript is trivially shareable: a Share button, a one-tap Copy, a Download `.md`.

### Owner decisions taken as input (2026-12-04)

| Question | Decision |
| --- | --- |
| Screen video location | Video stays on the device. The cloud holds a **timeline, key-frame screenshots and notes**. No full-video upload. |
| AI access | A **hosted Imba-Context MCP server** the user connects once with their Imba-Context login, **plus** the Mac keeps mirroring Markdown into a local folder. |
| Share link audience | Default: **invited Imba-Context users only**. Optional: a **public read-only link**, revocable, with an expiry. |
| Teams | **Owner + members, text only.** Owner invites by email; members see and add meetings and transcripts in the project; audio and video stay with whoever recorded them; only the owner deletes the project or removes people. |
| Who operates | Codex (connected to Play Console, App Store Connect, Cloudflare) does deploys, secrets and store packaging; Claude Code implements UX/UI and backend. |

## Verified facts

- The account service is one Worker (`coordinator/src/account-worker.mjs`, routes in `account-*.mjs`) on D1, with R2 in the audio-capable profiles (`wrangler.account.{staging,production}.jsonc`) and **no R2** in the Free "library" profile (`wrangler.account.library.jsonc`). It has **no npm dependencies**; tests run with `node --test`.
- **Every table is keyed by `user_id`** (`account_projects (user_id, id)`, `account_meetings (user_id, id)`, …) and every route takes its owner from the session (`account-worker.mjs:95`). The 2026-12-03 audit found no cross-tenant path. There is **no concept of one user reading another user's row** today.
- Sign-in exists for email codes and Google (browser flow `auth/browser/start|finish|callback`), with 30-day sessions now renewed when <15 days remain.
- Transcripts reach the cloud as stored transcripts, Mac transcript archives and phone imports (D1 text, chunked; per-owner quota `ACCOUNT_ARCHIVE_BYTES_PER_OWNER`, default 128 MiB).
- ADR 0011 keeps screen clips on the Mac and uploads nothing; it already produces a timestamped screen notice for an AI (`Sources/HallE/Recording/Screen/ScreenRecordingNotice.swift`).
- The Mac already writes meeting Markdown into the user's notes folder ("My notes first, Obsidian optional", PR #26).
- No copy-to-clipboard, `.md` download or share-sheet action exists for transcripts on either platform (grep, 2026-12-04).

## Assumptions

- Users' AI tools speak MCP over Streamable HTTP and support either OAuth 2.1 (Claude Desktop/claude.ai connectors, Claude Code, Codex) or a bearer header (Claude Code `--header`, Codex `bearer_token_env_var`). Verify per tool before release.
- Teams are small (≤ ~20 members) and few per user.
- A key frame is a JPEG of ≤ ~150 KB; a meeting keeps ≤ 60 of them.

## Unknowns (do not invent)

- Expected user count and transcript volume at launch → decides Workers Free vs Paid and D1 size.
- Whether team members should see **key-frame images** or only the screen notes' text (the "text only" decision covers audio/video; images are in between). Default below: text only.
- Retention for public links (default proposed: 30-day expiry, renewable).
- Legal/privacy review of public links in Chile (Ley 19.628 / new data-protection law) and in store listings.

## Classification (constitution fields)

- **Product/users:** professionals who record client meetings; Spanish-first; owner + invited early users, then open signup.
- **Workflows:** record (phone/Mac) → transcribe → sync → read / copy / share / ask an AI → optionally share a project with a team.
- **Content- vs application-first:** application-first (native apps + API); the only web surface is the read-only share page and OAuth consent page.
- **Rendering:** native UIs; server-rendered minimal HTML for share pages and consent.
- **Auth/roles/tenants:** per-user accounts; new role pair per shared project (owner, member); new third-party clients (AI tools) acting for a user.
- **Data ownership:** the recorder owns their meeting, transcript, audio, video. A project share grants **read + add**, never ownership transfer.
- **Read/write:** read-heavy (AI queries, sync pulls); writes per meeting.
- **Transactions:** membership changes and share revocation must take effect on the next request (no caching of grants).
- **Offline:** apps stay usable offline for local recordings (see audit blocker 1); cloud features need connectivity.
- **Privacy/security:** meeting content is sensitive third-party speech; public links are the riskiest surface.
- **Integrations:** MCP clients; Google sign-in; existing transcription providers.
- **Deployment:** the existing account Worker; Codex operates.
- **Budget:** owner: "whatever you need, we can make it happen"; still minimise recurring services.
- **Scale:** unknown; design for hundreds of users without re-architecture.
- **Maintenance:** one owner plus agents.
- **Lifespan / 12-month change:** open signup, more AI tools, possibly per-team billing.

## Minimum architecture (before naming technology)

1. A **per-user content API** over what already exists (meetings, transcripts, screen notes) — read paths with project scoping.
2. A **grant table** that lets user B read rows owned by user A, checked on every read.
3. A **share-link table** (hashed token → one transcript, mode, expiry, revoked).
4. An **AI-facing read interface** speaking MCP, authenticated as the user.
5. **Screen timeline** text in D1 and key-frame images in object storage.
6. Client-side **Copy / Download .md / Share sheet** that need no server at all.

Everything fits inside the existing Worker and D1. Only items 4 (OAuth state) and 5 (images) need new storage bindings.

## Options

### A. AI access
| Option | Notes |
| --- | --- |
| A1. Do nothing (local mirror only) | Works only on the Mac and only for Mac-visible meetings; fails "every user, phone included". |
| A2. Personal access tokens + REST | Simple; every tool needs custom glue; no MCP discovery. |
| A3. **Hosted MCP with OAuth 2.1, in the account Worker** | One "Connect" in Claude/Codex/Antigravity; works everywhere; adds an OAuth provider and its KV state. |
| A4. Hosted MCP in a separate Worker | Isolation, but a second deployment unit, duplicated auth, cross-Worker D1 binding. |

### B. Teams
| Option | Notes |
| --- | --- |
| B1. Copy content into each member's account | No cross-tenant reads, but duplicates, drift, and revocation can't take back copies. |
| B2. **Grants: owner's project + member rows + read-through checks** | One source of truth; revocation is immediate; every read path must check grants. |
| B3. New "organization" tenant owning shared data | Clean for enterprises; heavy migration of every key; over-scoped now. |

### C. Share links
| Option | Notes |
| --- | --- |
| C1. **Hashed capability token, Worker-rendered page, invited-or-public mode** | Small; revocable; one table. |
| C2. Export to a third-party (Drive, Notion) | Outsources hosting; more OAuth scopes; not "a link from Imba-Context". |

### D. Screen timeline storage
| Option | Notes |
| --- | --- |
| D1. Text-only notes (no images) | Free-tier only; loses "what was on screen". |
| D2. **Notes in D1 + key frames in R2** | Images where they belong; needs R2 in every profile that serves screen frames. |
| D3. Key frames as base64 in D1 | No new binding; blows the D1 size budget quickly. |

## Decision (proposed)

**A3 + B2 + C1 + D2, inside the existing account Worker; plus client-only Copy / Download .md / Share sheet.**

### 1. Content model additions (D1, additive migrations)

```
account_project_members(owner_id, project_id, member_id NULL, email, role CHECK(role IN ('owner','member')),
                        invited_at, accepted_at NULL, removed_at NULL,
                        PRIMARY KEY(owner_id, project_id, email))
account_shared_meetings(owner_id, project_id, meeting_owner, meeting_id, added_by, added_at,
                        PRIMARY KEY(owner_id, project_id, meeting_owner, meeting_id))
account_transcript_shares(share_id, token_digest UNIQUE, owner_id, meeting_id, recording_id,
                          mode CHECK(mode IN ('invited','public')), created_at, expires_at, revoked_at NULL)
account_transcript_share_invites(share_id, email, PRIMARY KEY(share_id, email))
account_screen_timelines(user_id, meeting_id, recording_id, entries_json, frame_count, bytes, updated_at,
                         PRIMARY KEY(user_id, meeting_id, recording_id))
```
- A **shared project** is the owner's existing `account_projects` row plus member rows. Members keep their own meetings (`user_id = member`) and link them in with `account_shared_meetings`; ownership never moves.
- **One access function** `canRead(viewer, meetingOwner, meetingId)` = viewer is owner **or** an accepted, not-removed member of a project the meeting is linked to. Every new read route and every MCP tool goes through it; existing owner-only routes stay unchanged. Tests assert isolation for non-members, removed members, and pending invites.
- **Text only for teams:** `canRead` grants transcripts, notes, titles, times, and screen-timeline text. Audio routes and key-frame image routes keep owner-only checks.
- Account deletion cascades member rows, share rows and timelines; deleting a meeting removes its share links and shared links.

### 2. Share links
- `POST /account/v1/meetings/{m}/recordings/{r}/shares {mode, emails?, expiresInDays?}` → `{url}`; `GET`/`DELETE` to list and revoke. Token: 32 random bytes, base64url; only its SHA-256 is stored.
- `GET /s/{token}` renders a minimal, `noindex`, no-third-party-script read-only HTML page with **Copiar** and **Descargar .md**; `GET /s/{token}.md` serves Markdown. **Invited** mode requires sign-in through the existing browser flow with an invited email. **Public** mode is anyone with the link, default expiry 30 days, max 365.
- Rate limited and `Cache-Control: private, no-store`; revocation is effective on the next request.

### 3. Hosted MCP (`/mcp`, Streamable HTTP, stateless)
- **Auth:** OAuth 2.1 with PKCE and dynamic client registration via Cloudflare's `@cloudflare/workers-oauth-provider` wrapping the account Worker; the consent page reuses Imba-Context sign-in. Grants and tokens live in a **KV namespace** (the library's storage). Tokens are user-scoped, **read-only** at launch, listed and revocable in the apps ("Herramientas de IA conectadas"). A bearer-token fallback for tools without OAuth is a reconsideration item, not built now.
- **Transport:** the MCP JSON-RPC surface (`initialize`, `tools/list`, `tools/call`) is small and stateless; implement it directly (no Durable Object, no session state) so the Worker keeps its zero-runtime-dependency test story except for the OAuth wrapper.
- **Tools (read-only):** `list_projects`, `list_meetings {project?, since?, until?, query?}`, `get_transcript {meetingId, recordingId?, format: markdown|segments}`, `search_transcripts {query, project?, limit}` (D1 `LIKE` first; FTS5 later if needed), `get_screen_timeline {meetingId}`, `get_meeting_notes {meetingId}`. All results pass `canRead`, so team projects appear naturally. Output is the same Markdown as the apps' Copy action.
- **Local mirror:** the Mac continues to write Markdown to the user's notes folder and additionally mirrors cloud-only meetings (phone, team) there, so file-based tools keep working offline.

### 4. Screen timeline
- The Mac uploads, per screen recording, the ADR 0011 notice entries (timestamped text) and up to 60 key-frame JPEGs chosen at scene changes, ≤150 KB each, to `PUT /account/v1/meetings/{m}/recordings/{r}/screen-timeline` (+ `/frames/{n}`). Video never leaves the device.
- Frames go to R2 under `screen/{user}/{meeting}/{recording}/{n}.jpg`; they count toward the owner's quota. Profiles without R2 accept the text timeline and report `features.screenFrames: false`.
- MCP `get_screen_timeline` returns text plus, for the owner, short-lived signed frame URLs.

### 5. Client actions (no server; ship first)
Copy (one tap, Markdown, most prominent), Download `.md`, and the OS share sheet, on Mac and Android, from one Markdown formatter per platform. The cloud **Compartir enlace** action is added to the same toolbar when §2 ships.

### 6. Delivery slices
| Slice | Scope | Depends on |
| --- | --- | --- |
| U1 | Copy / Download .md / Share sheet (Mac, Android) | — (in progress) |
| S5 | `canRead` + members + shared meetings, routes, tests | ADR 0009 project registry |
| S6 | Share links + `/s/{token}` page | S5 (`canRead`) |
| S7 | MCP `/mcp` + OAuth provider + KV + connected-tools UI | S5 |
| S8 | Screen timeline + frames | ADR 0011 capture |
| U2 | Team UI (invite, members, "Compartido conmigo"), share-link UI, AI connect UI | S5–S7 |
| O1 (Codex) | Workers plan, KV + R2 bindings, migrations, secrets, deploy staging → production, store builds | each S slice |


## Revision 2 (2026-12-04, after review)

The review's blocking findings are accepted. The owner's decisions are unchanged; the **order and the auth transport** change.

1. **No web session exists.** The browser flow is a native-app handshake (`account-browser.mjs:80-145`) and sessions are bearer-only (`account-auth.mjs:113`). Invited share links and an OAuth consent page both need a new web session (cookie scope, CSRF, web Google callback). That design is a **separate slice W1** and gates invited links and OAuth.
2. **Owner-only first, cross-tenant last.** New order: **U1** (client Copy/.md/share sheet) → **S6a** owner-only **public** share links (no web session needed) → **S7a** owner-only MCP with **scoped agent tokens in D1** → **W1** web session → **S6b** invited links, **S7b** OAuth for MCP → **S5** teams.
3. **MCP transport for "connect once" (S7a):** the signed-in app mints a read-only agent token (`account_agent_tokens`: hashed like `account_sessions.token_digest`, label, created, last used, revoked) and shows a one-click setup per tool (Claude Code command, Codex config snippet, Antigravity/JSON). No KV, no npm dependency, revocation is immediate (D1). OAuth (S7b) is added after W1 for clients that require it (Claude Desktop/claude.ai connectors). This is ordering, not a change of the owner's decision.
4. **Teams (S5) need their own read model before build:** a member-visible meetings/transcripts list route with member-side version bumps; `canWrite` for members adding content; how a shared project appears in the member's ADR 0009 registry; and old clients must never receive another owner's meetings in `GET meetings`. S5 is designed in a follow-up revision; nothing in S5 ships before that.
5. **Deletion:** every new table is added to `deleteAccount` on every side (owner, member, meeting owner); meeting soft-delete triggers revoke share links; screen frames use opaque blob IDs and are disposed through `account_disposals`; agent tokens are deleted with the account.
6. **Amends earlier ADRs:** ADR 0009 ("no sharing or tenancy") is amended for S5 only; ADR 0011 ("the Mac uploads no files") is amended for S8 key frames only; the production roster (`ACCOUNT_ALLOWED_EMAILS`) must move to ADR 0010 verified enrollment before invited users can sign in.
7. **Share page:** CSP `default-src 'none'; script-src 'sha256-…' (inline copy script hash); style-src 'unsafe-inline'; frame-ancestors 'none'`; `Referrer-Policy: no-referrer`; tokens never logged (log the share id only); D1-based rate limit like sign-in. Turning `ACCOUNT_SHARE_LINKS` off makes `/s/*` return 404; already-sent links cannot be recalled, only made dead.
8. **Search:** `search_transcripts` covers D1-stored text; transcripts held in R2 (>512 KiB) are searched by title/metadata only until FTS5/Vectorize; the tool says so.
9. **Profiles:** library (Free, no R2, no KV) serves U1, S6a, S7a and text timelines; key frames need R2. Workers Paid is a **billing change needing explicit owner authorization**, not an ops task.

## Revision 3 (2026-12-04, owner requests)

Two owner requests, both in scope of "every user has a perfect experience": **(I1)** "Iniciar sesión" opens the provider's account picker (Google, Microsoft/Outlook; Apple open, see below), never an email field first; **(P1)** every meeting accepts photos (e.g. paper notes photographed on the phone while the Mac recorded the call), attached to the same meeting.

### I1. Account-picker sign-in
Verified today: both clients open the system browser for Google, then make the user **type an 8-digit confirmation code** the callback page shows (`account-browser.mjs` callback; `AccountCalendarActivity.kt` `finishGoogle`; Mac `finishGoogle`). The email-code field is shown first.

- **Methods:** `GET auth/methods` → `{google, microsoft, email}`. The clients show one button per available provider ("Continuar con Google", "Continuar con Microsoft"); email code moves behind a secondary "Usar otro correo" link.
- **Automatic return (no typed code):** the callback page (both providers) redirects to `halle-auth://return?code=<8 digits>` and also shows a "Volver a Imba-Context" button with the code as a fallback line. The Mac uses `ASWebAuthenticationSession` (callback scheme `halle-auth`, not ephemeral, so the browser's signed-in Google/Microsoft accounts appear in the picker); Android registers the scheme on the sign-in activity and finishes automatically. The confirmation code keeps its purpose: an attacker who started the attempt and phishes the URL never receives it, because it is delivered to the victim's device. A received code with no pending attempt is ignored. Older clients keep typing the code (unchanged finish route).
- **Microsoft (Outlook, Hotmail, work/school):** same browser flow with `provider:"microsoft"` on `auth/browser/start` (default `google` for older clients); the attempt row stores the provider; one callback URL serves both. Authorize at `login.microsoftonline.com/common/oauth2/v2.0/authorize` (`openid email profile`, PKCE, nonce, `prompt=select_account`); server-side code exchange with `ACCOUNT_MICROSOFT_CLIENT_ID/SECRET`; id_token verified against Microsoft's common JWKS, `iss == https://login.microsoftonline.com/{tid}/v2.0`, `aud`, `nonce`, `exp`. **Email trust (nOAuth):** the Microsoft `email` claim is not verified by default, and this service merges and gates by email. Accept only when `tid` is the consumer tenant (`9188040d-6c67-4c5b-b112-36a304b66dad`, MSA-verified) **or** the optional claim `xms_edov` is `true`; otherwise `403 email_unverified`. Subject: `sub` (pairwise per app).
- **Apple: not built now.** App Store guideline 4.8 may require a privacy-preserving login (e.g. Sign in with Apple) next to Google/Microsoft for the Mac App Store build. Whether Imba-Context's email-code sign-in satisfies it is an **open question for the owner/Codex** (App Review). If required: native `ASAuthorizationAppleIDProvider`, `auth/apple/start|verify` verified against Apple JWKS, entitlement only in `MacAppStore.entitlements`, button gated on `methods.apple`.
- **Opt-in return:** `auth/browser/start` takes `returnTo:"app"`; it is stored with the attempt (companion table `account_browser_attempt_options`, since migrations never `ALTER`). Only those attempts get the redirect; older clients keep the typed-code page.
- **JWKS:** one key cache and issuer check per provider.
- **Linking:** unchanged (`link_required` 409 when the email already belongs to another account); clients explain "Ya tienes Imba-Context con este correo: entra con tu método anterior y vincula éste en Ajustes".
- **Android native picker:** Credential Manager's Google bottom sheet is the better phone experience but needs a new dependency and the Play-signing Android OAuth client; **deferred** to a follow-up. The browser flow shows Google's own account chooser now.
- **Owner/Codex:** Azure app registration (multi-tenant + personal accounts, redirect = the existing callback, `xms_edov` optional claim, secret), env secrets; the 4.8 question. No new binding.

### P1. Meeting photos
- **Storage:** images in R2 (D1 is for text) under an opaque blob ID in the existing `ACCOUNT_AUDIO` bucket (key derived from the blob ID so `account_disposals`, which keeps only the ID, can delete it); rows in D1 `account_meeting_photos(user_id, meeting_id, photo_id, blob_id, content_type, bytes, width, height, source, created_at, deleted_at, PRIMARY KEY(user_id, meeting_id, photo_id))`. Disposed through `account_disposals` on photo delete, meeting delete and account delete. Per-owner cap `ACCOUNT_PHOTO_BYTES_PER_OWNER` (default 256 MiB), ≤ 4 MiB per photo, JPEG/PNG only (magic bytes checked).
- **Routes (owner only):** `PUT /meetings/{m}/photos/{p}` (client UUID, idempotent for outbox retries; raw body), `GET /meetings/{m}/photos/{p}` (bytes, `private, no-store`), `DELETE /meetings/{m}/photos/{p}`. `GET meetings` rows carry `photos:[{id, contentType, bytes, width, height, source, createdAt}]` and a photo change bumps the meeting's sync version. The meeting must exist and not be deleted.
- **Privacy:** clients re-encode before upload (long edge ≤ 2560 px, JPEG q≈0.85) which drops EXIF/GPS. Photos are owner-only: excluded from public share links (text) and from future team access (owner decision: teams are text only).
- **AI access:** MCP `list_meeting_photos {meetingId}` and `get_meeting_photo {meetingId, photoId}` (MCP image content, ≤ 4 MiB) so models can read handwritten notes.
- **Profiles:** `features.meetingPhotos` is true only where the R2 binding exists. The library (Free) profile has no R2; enabling R2 there is an **owner decision** (R2 needs the account's R2 subscription even inside its free tier).
- **Clients:** phone — "Añadir fotos" in the meeting (system photo picker, no storage permission; camera via `ACTION_IMAGE_CAPTURE` into a FileProvider URI), queued offline, thumbnails, delete; Mac — the meeting shows the photos (Quick Look), can add from Finder/drag-and-drop, and they appear in the meeting's Markdown/.md download as a list of attached photos.

### Contracts for S6a / S7a (fixed for client work)
- **Share links:** `POST /account/v1/meetings/{m}/recordings/{r}/shares {expiresInDays?: 1–365, default 30}` → `{shareId, url, expiresAt}` (the URL is shown once; only the hash is stored); `GET …/shares` → `{shares:[{shareId, createdAt, expiresAt, revokedAt}]}`; `DELETE …/shares/{shareId}`. `{r}` is the recording id clients already see in `GET meetings`. Public page `GET /s/{token}` and `GET /s/{token}.md`.
- **Agent tokens + MCP:** `POST /account/v1/agent-tokens {label}` → `{tokenId, token, label, createdAt}` (token `halle_at_…`, shown once); `GET /account/v1/agent-tokens`; `DELETE /account/v1/agent-tokens/{id}`. MCP at `{origin}/mcp` (JSON-RPC over HTTP POST, `Authorization: Bearer halle_at_…`); session bearers are not accepted there and agent tokens are accepted nowhere else.
- **Features:** `shareLinks`, `mcp`, `meetingPhotos`; env switches `ACCOUNT_SHARE_LINKS`, `ACCOUNT_MCP`, `ACCOUNT_MEETING_PHOTOS` (`on`/off).

### Revision 3 review changes (same-family review 2026-12-04: REVISE → accepted)
- **Return target per platform:** `returnTo:"mac"` → `halle-auth://return?code=…&ref=…` (only the `ASWebAuthenticationSession` that started it receives it). `returnTo:"android"` → **Android App Link** `https://<origin>/account/v1/auth/browser/return?code=…&ref=…`; the Worker serves `/.well-known/assetlinks.json` from `ACCOUNT_ANDROID_PACKAGE` + `ACCOUNT_ANDROID_CERT_SHA256` (Play signing cert; Codex). Unverified builds open that URL in the browser, which shows the code (manual fallback). No Android custom scheme. `ref` = first 16 chars of base64url(SHA-256(pollToken)); a client ignores a return whose `ref` does not match its pending attempt. The callback page is HTML (redirect + visible code), not a 302.
- **Photos key:** R2 key `recordings/{blob}/0` (one part, same layout `objectKeys` already deletes); blob IDs are UUIDs, unique across recordings and photos.
- **Photos write order:** D1 row (pending) → R2 put → mark stored, else delete object; same as recordings.
- **Photos deletion:** `deleteAccount` queues photo blobs into `account_disposals` in the same batch before deleting rows; a meeting soft-delete trigger queues its photos; photo DELETE queues its blob. Disposal runs even with `ACCOUNT_MEETING_PHOTOS` off.
- **Sync bump:** via `account_calendar_versions` triggers (as `account-versions.sql`), never `account_meetings.revision`. Trigger files sort after their tables.
- **Limits:** ≤ 4 MiB per photo (matches MCP `get_meeting_photo`), ≤ 50 photos per meeting, per-owner byte quota enforced by an atomic conditional insert; response `Content-Type` from the checked magic bytes + `nosniff`.
- **Microsoft:** the email-trust rule runs on every verify; missing `xms_edov` = reject; real-token behaviour (boolean vs string, guests) to be checked on staging. Recreating the Azure app changes every `sub` → recovery is email-code sign-in and re-link.

## Revision 4 (2026-12-11, draft 4 — S5 member read model for meetings)

Status of this revision: **Draft 4, implemented behind `ACCOUNT_SHARED_PROJECTS`, not released, not accepted.** It answers Revision 2 item 4 for *reading* only. Three same-family reviews returned BLOCK (see *Review record*), the last one only with direct corrections, all applied here and in the code. The `AGENTS.md` different-provider review is **owed**.

### Owner decisions (2026-12-11)

- A member sees the project's meetings: only meetings assigned to that project, text only, never audio or video.
- By default a member sees meetings from the moment they joined. Earlier meetings only when the person who invites grants it to that person, off by default.
- Nothing is shared unless the owner turned it on: each shared project has **one** switch, off by default ("Compartir las reuniones de este proyecto"; the existing auto-share switch becomes this one). With it on, every meeting assigned to the project is shared when it finishes, except those the owner marks private. Turning it on shares only new meetings; earlier ones need an explicit button.
- The summary is shared only if it already exists. No new AI analysis, no new cost.

### Resolutions of the review's blockers (coordinating session, 2026-12-11 — the simplest, most conservative options)

1. Full history opens earlier meetings only when they were shared with the whole project, never a publication made for selected people, and never for the guest role.
2. Every reader of the rule is named and tested: the new list and read, the MCP tools, the export and the project bundle.
3. Sharing a meeting again updates the same record; the "since they joined" cut-off is compared with the meeting's start, not with when it was shared.
4. The server stops serving a meeting by itself when it is deleted, marked private, unassigned from the project or the switch is turned off. It does not depend on the Mac.
5. In this slice only the project's owner shares meetings.

Also: the server checks the meeting really is assigned to the project; these routes are rate-limited; a meeting that cannot be shared is never a silent failure.

### Verified facts (code on `claude/project-invitations-server-674e71`, 2026-12-11)

- `imba_publications(user_id, id, project_id, meeting_id, revision_id, audience_json, artifact_type, transcript_text, summary_md NOT NULL, published_by, published_at, revoked_at)` has no title, no meeting date and no unique key per meeting. Nothing sets `revoked_at`.
- Rows are created by `POST projects/{id}/publications` (accepts a selected audience, `audienceMemberIds`), `POST context/revisions/{id}/approve` and `POST context/meetings/{id}/analyze` (the last two only with auto-share on). No Mac or Android code in this repository calls any of them. `publishMeeting` does not check that the meeting exists, is assigned to the project or is not private.
- Readers of `imba_publications`, all through `filterPublications` or the same checks: `readPublishedMeeting` (`imba-publication.mjs`), `exportContextMarkdown` (same file), the bundle's recent meetings (`account-context-bundle.mjs`), the context MCP (`account-context-mcp.mjs`) and the account MCP tools `list_projects`, `list_meetings`, `search_transcripts`, `get_transcript` (`account-mcp.mjs`). They show `Meeting <id>` and `published_at`.
- `filterPublications` requires a non-owner reader to be in `audience_json` (active members at publication) and then applies the scope; `from_join` compares `published_at` with `history_cutoff_at`, which is set when a `from_join` invitation is accepted; a member invited with `full_project` has none, and a later change to `from_join` sets it to the moment of the change.
- Role and scope are validated independently, so a guest can hold `full_project`.
- Context request bodies are capped at 512 KiB (`account-worker.mjs`). A provider transcript above 512 KiB is held in R2.
- The owner's meeting (`account_meetings`: title, start, `deleted`), its assignment (`account_meeting_projects`) and its transcript (archive chunks, imports, recordings) already reach the account service as that person's private data. `transcriptTextOf(env, [owner, meetingId, recordingId])` reads any of them.
- A per-meeting summary exists on the Mac only when AI and cloud processing are enabled (`TranscriptPostProcessor`, `MeetingInsightsStore`), and is not uploaded.
- `imba_project_auto_share(project_id, user_id, auto_share_project_meetings)` and `imba_meeting_visibility(… visibility_mode 'private_override')` exist and are written by the Mac's two switches; nothing else acts on them from a client.
- `ensureImbaSchema` already adds columns with a tolerant `ALTER TABLE … ADD COLUMN`.
- Account deletion deletes `imba_publications` in the deleted user's namespace; deleting a project deletes its publications; an ownership transfer relinks rows to the new owner's namespace.
- `publications`, `audience-preview` and the export are gated by `IMBA_PUBLICATION_ENABLED`; `approve` and `analyze` are not. Member reads 404 when `ACCOUNT_SHARED_PROJECTS` is off.
- The private mark is keyed `(owner, project, meeting)` and the auto-share row `(project, user)`: any non-guest member can write their own auto-share row.
- Every transcript resolver behind `transcriptTextOf` is bound to owner and meeting and returns nothing for a deleted meeting, a disposing recording or a recording of another meeting.

### Assumptions

- Projects have few members and tens to low hundreds of meetings: one unpaged query, capped at 200.
- Members read on the Mac first; Android is not in this slice.

### Unknowns

- Whether members other than the owner will share their own meetings (`canWrite`, Revision 2 item 4): undesigned, out of this slice.
- Legal/privacy wording for sharing third-party speech with a team (already listed in *Unknowns*).
- Whether guests should ever read meetings: not in this slice.
- What exactly the Mac's archived transcript text contains beyond speech (speaker labels are included): the stored text is served as it is.

### Minimum architecture (draft 3, after the second review)

No new service, binding or credential. **One new small table** instead of new columns on `imba_publications`: the second review showed that sharing a table with the older publications makes six existing readers part of the rule, and that a missed column there shows lapsed records to an owner. A separate table makes those readers blind to shared meetings by construction and gives one-record-per-meeting from its primary key.

The transcript is **not copied**. A shared meeting is a record saying "this meeting of the owner is shared with this project"; the text, the title and the start are read from the owner's own meeting each time, only while the record is valid.

1. **Record.** `imba_shared_meetings(owner_user_id, project_id, meeting_id, recording_id, summary_md NOT NULL DEFAULT '', shared_at, updated_at, PRIMARY KEY(owner_user_id, project_id, meeting_id))`, ids lowercase. `imba_project_auto_share` gains `sharing_since TEXT`, set when the owner's switch goes from off to on.
2. **Share (owner's Mac).** `PUT projects/{id}/meetings/{meetingId}/share {recordingId, summaryMd?}`. Both ids must be account ids and are lowercased. The caller must be the project's owner. The server checks, in the caller's own namespace: the switch is on; the meeting exists, is not deleted and is assigned to this project; it is not marked private under any project; `recordingId` resolves to a readable transcript of that meeting through the existing transcript resolver. The write is an upsert on the primary key.
3. **Withdraw.** `DELETE …/share` deletes the record. The server also deletes records, in the same statement batch or by trigger, when: the owner turns the switch off (all of that project's); a meeting is marked private (that meeting's, in every project); a meeting is deleted; its project assignment is removed or changed; the project is deleted or its ownership transferred; the owner's account is deleted. Nothing waits for a later request, and no summary outlives its record.
4. **Validity at every read**, as a second line of defence: the list and the read join the record to the owner's live meeting, its assignment to this project, the owner's switch and the absence of a private mark. A record that fails is not served.
5. **Who reads what.** Through `resolveAuthorizedProjectCorpus` (`read`): owner → all; guest → none; `full_project` → all; `from_join` → meetings whose start is at or after the member's cut-off; `explicit_subset` → only meeting ids in the member's list. Pending, removed and strangers are refused by the policy point as today.
6. **Routes for readers.** `GET projects/{id}/meetings/shared?ownerUserId=` → `{meetings:[{meetingId, title, startAt, sharedAt, hasSummary}]}`, newest first, at most 200. `GET projects/{id}/meetings/shared/{meetingId}?ownerUserId=` → title, start, summary and the transcript text; the transcript is located only from the record (owner, meeting, recording), never from the request.
7. **Owner status.** `GET context/shared-meetings/mine` → for each project the caller owns with the switch on: `sharingSince`, the shared meeting ids and the ids marked private. One call tells the Mac what is left to share.
8. **Other readers are unchanged and expose nothing new.** The bundle, the export and both MCP surfaces read `imba_publications` only and do not see shared meetings in this slice; tests assert that. Adding them later means going through the same list/read functions.
9. **The older automatic publication is detached from the switch.** `approve` and `analyze` no longer call `autoPublishProjectMeetingIfEnabled` unless `IMBA_LEGACY_AUTO_PUBLISH=on`; no client calls those routes and the copy model they implement contradicts this revision.
10. **Mac, owner.** After transcripts are stored in the account, the Mac asks for the status and shares every meeting of a switched-on project that has a stored transcript, is not private, is not shared yet and starts at or after `sharingSince`, sending the summary when one exists. A failure is shown in the project's sharing box with "Reintentar"; "Compartir las reuniones anteriores" shares the ones before `sharingSince` on request.
11. **Mac, member.** The shared-with-me pane gains "Reuniones" (title, date); opening one shows summary and transcript as plain untrusted text, kept only in the existing disposable per-account cache.
12. **Inviting.** A checkbox "También puede ver las reuniones anteriores" sets `full_project`; off = `from_join`. Invitation texts name meetings only when the project's switch is on.
13. **Refresh model.** Members list on opening the project and on refresh; no sync events in this slice.

**Corrections after the third review (applied in code):**

- **The switch is the owner's own, explicit decision.** It counts only with `auto_share_project_meetings = 1 AND sharing_since IS NOT NULL`, in the share route, in every read and in the status. `sharing_since` is set inside the upsert only by a request that says "on" while it was off or never armed; a request that only edits the internal domains never arms it. A row left on by an earlier build has no `sharing_since` and reads as **off**; the owner turns it on again. When a project changes owner, every switch row of that project is set to off, so nobody inherits one.
- **A removed transcript takes the meeting with it.** If the record's recording no longer resolves, the read refuses the whole meeting (`transcript_removed`), summary included; the owner's Mac then shares the meeting again with its current transcript or withdraws it.
- **One mechanism per event.**

| Event | What deletes the record |
|---|---|
| Owner withdraws | the `DELETE` route |
| Owner's switch off, or its row deleted | trigger on `imba_project_auto_share` |
| Meeting marked private (any project, any letter case) | trigger on `imba_meeting_visibility` |
| Meeting deleted (soft or hard) | trigger on `account_meetings` |
| Assignment removed or changed to another project | triggers on `account_meeting_projects` (a write that keeps the same project deletes nothing) |
| Project no longer shared / deleted, or ownership changes | trigger on `imba_shared_projects` |
| Owner's account deleted | explicit statement in `deleteAccount` (and the triggers above) |

- Trigger bodies only delete records (plus the switch reset on an ownership change). They are in `account-workspace-imba.sql`, which is how a deployed database gets them, and are also created by `ensureImbaSchema`.
- The status route returns the owner's private meeting ids across all projects.
- **Found while building the Mac side — the private mark and the recording have different ids.** The "keep private" control stores its mark under the calendar event's id (its copy in the account, or the event key). A recording made on the Mac is a meeting of its own in the account, with its own id, and that is the meeting that gets shared. The service's private rule (trigger and refusal) therefore would never have matched a real Mac recording; the three reviews and the first server tests assumed one id. Correction, with no new data leaving the Mac: (1) the Mac never shares a meeting that is private under *any* id its event could have been marked with; (2) before any share in a pass, it repeats the mark under the recording's own meeting id, so the service refuses and retires by itself from then on; if that write fails, the meeting is not shared and the owner sees it; (3) the "keep private" control writes the mark on the event's recordings too, on and off. "Stop sharing this meeting" is therefore the private mark, not a bare delete that the next sync would undo. The server test suite now covers a Mac-archived recording (one id for meeting and recording) end to end.
- **Mac, as built.** After each sync the owner's Mac asks the status route once; with no project switched on it does nothing more. Meeting, recording and project ids come from the account's own agenda and the upload receipts, never from an assumption. The summary sent is the one already saved beside the recording; a shared meeting is sent again only when a summary appeared after it was shared (a later rewrite of a summary is not propagated in this slice). At most 40 writes per pass; the rest shows as "still to be shared" and continues. The member's Mac keeps titles and dates in its disposable per-account file and the text of a meeting in memory only.
- **Transcripts over the size cap — the choice.** Sharing copies no transcript, so the share itself has no size limit: a member reads whatever the owner's account stores. The only limit left is the account's own archive; a recording whose transcript the account does not hold (too large, not accepted, not uploaded yet, or transcript sync off on that Mac) cannot be shared, and the owner sees it listed in the project with its reason («Demasiado larga para compartir…»). Sharing in parts was not built: it would need more pieces and there is nothing to split.
- **When this Mac cannot check privacy it does not share.** A recording uploaded by another Mac is shared only from that Mac, and a recording whose calendar event can no longer be found here is held; both are listed for the owner. The event is looked up in the calendar as it is now (as the "keep private" control does), then in the copy kept with the recording.
- **The switch shows what the service has.** A save that fails puts the switch back.
- **Inviting.** "También puede ver las reuniones anteriores" drives the existing history-scope field (`full_project`), which also opens the project's earlier documents; the caption says so. It is not offered for a guest.
- `IMBA_LEGACY_AUTO_PUBLISH` is kept instead of deleting the two older calls only because existing tests describe that older behaviour; removing both is a later clean-up.

### What newly leaves a person's Mac

- The **summary** of a shared meeting, when one already exists, and the fact that the meeting is shared.
- Nothing else. The transcript, title, time and assignment were already in the owner's account; sharing lets the project's members read that stored text. No audio, video, key frames or AI chat.

### Options

| | A. Record in its own table; text read from the owner's stored transcript (proposed) | A″. Same record as new columns on `imba_publications` (draft 2) | A′. Copy of the text (draft 1) | B. Read by assignment alone | C. Postpone |
|---|---|---|---|---|---|
| Product fit | Summary + transcript; explicit per-project switch | Same | Same | No summary; assignment silently shares | Documents only |
| Simplicity | 1 table, 1 column, 5 routes; older readers untouched | No table, but six older readers join the rule | Size cap, purge of copies, duplicates | Fewer writes; every private read needs the grant | Nothing |
| Security | Un-sharing complete at once; older readers blind by construction | A missed column shows lapsed records to an owner | A withdrawn copy must be purged | Overrides "association alone never publishes" | No new surface |
| Operations | One additive table, triggers | Additive columns | More D1 text | None | None |
| Rollback | Switch off; `DELETE FROM imba_shared_meetings` | Delete by kind before any code rollback | Purge text | Switch off | — |

### Decision (proposed)

Option A. Choices made where nobody had decided, each the more conservative one:

- **Guests read no shared meetings** in this slice.
- **Only the owner shares.**
- **A meeting moved out of a shared project and back** is treated like any other meeting assigned to it: with the switch on it is shared again automatically only if it starts at or after `sharingSince`; an older one needs the button. (The second review asked for a decision here; this follows the owner's rule "with the switch on, every meeting assigned to the project is shared, earlier ones by the button".)
- **Turning the switch off and on again** shares nothing by itself: the records were deleted and `sharingSince` is the new moment.
- **AI tools (MCP), export and bundle do not include shared meetings yet.**
- **Existing `full_project` members** see earlier shared meetings as soon as there are any; the invite checkbox says exactly that.
- **A transcript replaced under the same id** is served with its new content; that is what live reading means.
- A member invited with the full history and later reduced to "since joining" gets the moment of the change as cut-off (existing behaviour, unchanged).

### Consequences

- A member's read of a meeting costs one transcript lookup; listing reads no transcript.
- A member cannot read a shared meeting whose stored transcript is missing; they are told so.
- Text a member has already opened may remain in that Mac's disposable cache until its next successful list; nothing can recall what a person copied by hand. The owner is told this where the switch is.
- The Rationale's objection to copying (B1) no longer applies to S5; §1's `account_shared_meetings` sketch is superseded by this revision for meetings.
- **Stated exception to Revision 3's "migrations never `ALTER`":** `sharing_since` is added by `ensureImbaSchema`'s existing tolerant `ADD COLUMN`; the table and triggers are `CREATE … IF NOT EXISTS`, mirrored in `account-workspace-imba.sql`.
- An archived project stays readable by its members (unchanged, not addressed here).

### Security and privacy

- Authorization matrix for the list and the read: owner, member `from_join` (meeting before / after the cut-off), member `full_project` who joined later, `explicit_subset`, guest (including one holding `full_project`), pending approval, removed, stranger, another project, kill switch; and for the record: switch off, private mark (set under this or another project), meeting deleted, meeting unassigned or moved, record withdrawn, ownership transferred, owner account deleted.
- Share and withdraw: owner only; co-admin, member, guest and stranger refused; a meeting of another project or person refused; a recording of another meeting refused; a member's own auto-share row never counts.
- The bundle, export and MCP tools show nothing from `imba_shared_meetings`.
- Title, summary and transcript are third-party text: summary capped at 64 KiB, never rendered as markup or links.
- Rate limits per account through the existing `consumeRateLimit`.
- The privacy notice must say that turning the switch on lets the project's members read those meetings' transcripts and summaries.

### Cost, operations, migration, rollback

- Cost: one small row per shared meeting; no transcript copy. No number claimed.
- Migration: one `CREATE TABLE IF NOT EXISTS`, triggers created only when the meeting tables exist, one tolerant `ADD COLUMN`. Existing rows and readers untouched.
- Rollback: `ACCOUNT_SHARED_PROJECTS` off stops every member read at once; `DELETE FROM imba_shared_meetings` removes everything this revision created. An older Worker does not know the table, so a code rollback shows nothing. **Never drop `imba_shared_meetings` without dropping its triggers first:** the ones on `account_meetings` and `account_meeting_projects` would then fail every meeting write. The general statement under *Rollback* that new tables can be dropped does not apply to this one.
- Before deploy: these are the first triggers on the core meeting tables created for shared projects; run the server suite's meeting-edit tests against the real D1 (or miniflare) once, since a bad trigger would break meeting edits for every account. Not verified locally beyond `node:sqlite`.
- Old clients: unaffected; nothing is added to `GET meetings`.

### Reconsideration triggers

- Members need to share their own meetings → design `canWrite` and what happens to a leaving publisher's records first.
- A meeting gains a second shareable recording → one `recording_id` per record stops being enough.
- AI tools or export need shared meetings → add them through the same list/read functions, with a bound on full text across many meetings.
- Listing latency grows → page in SQL with the cut-off in the query.
- Any second writer of `account_meeting_projects`, or any `INSERT OR REPLACE` on it → re-check the triggers.
- Any leak in the matrix → stop and re-review the rule.

## Rationale

The existing Worker already owns identity, quotas and deletion; adding grant checks there keeps one source of truth and immediate revocation (B2), where copying (B1) cannot un-share. A hosted MCP is the only option that reaches phone-originated and team transcripts from every AI tool (A3), and placing it in the same Worker avoids a second deploy unit and duplicated auth (A4). OAuth matches the owner's "connect once with Imba-Context login"; using Cloudflare's maintained provider avoids hand-rolling security-critical token code. Share links as hashed capabilities (C1) are the smallest revocable design. Images belong in R2 (D2); D1 is sized for text.

## Consequences

- **First cross-tenant read path.** Every new read must use `canRead`; a missed check is a data leak. Mitigation: one function, a route-level test matrix (owner / member / removed / pending / stranger / public link) per route, and an MCP test that a stranger's tool call returns nothing.
- **New bindings:** KV (OAuth state) and R2 in every profile that serves screen frames or MCP. The library (Free, no R2) profile can serve MCP and text timelines only.
- **Dependency:** the Worker gains its first runtime npm dependency (`@cloudflare/workers-oauth-provider`); tests need `npm ci` in `coordinator/`.
- **Cost:** Workers Free caps (100k requests/day, 10 ms CPU) and D1 Free (500 MB/database) will not hold multiple active users with MCP traffic and teams. Recommend **Workers Paid** before open signup; R2 and KV usage is small at the stated frame caps. Exact figures need the unknown user count.
- **Support surface:** public links create a new abuse/report path (takedown = revoke).

## Security and privacy

- Share tokens: 256-bit, stored hashed, constant-time compare, revocable, expiring; `noindex`, `no-store`, CSP `default-src 'none'; style-src 'unsafe-inline'`, no external scripts or fonts.
- MCP tokens: read-only scope at launch; audience-bound to `/mcp`; listed with "last used"; revoking one revokes its refresh token; account deletion revokes all.
- Team grants: invites match a **verified** email; a member removed loses access on the next request; members never receive audio, video or key-frame images.
- Prompt-injection note for docs: transcripts are untrusted third-party speech; MCP tool descriptions say so.
- Privacy notice and store data-safety forms must be updated before S6/S7 ship (public links, AI-tool access, team sharing).

## Cost

Unknown user count → no number is claimed. Drivers: D1 storage (transcripts dominate), Worker requests (MCP polling by AI tools), R2 frames (≤ ~9 MB per screen-recorded meeting at the caps). Decision point recorded in *Unknowns*.

## Operations

Codex applies migrations in sorted order, creates KV and R2 bindings, sets secrets, deploys staging first and runs the two-device check plus: create share link (public/invited), revoke, team invite/accept/remove, connect Claude Code and Codex to staging MCP, call each tool. Observability must be **enabled** on the production Worker.

## Migration

All schema changes are additive `CREATE TABLE IF NOT EXISTS`; existing owner-only routes are untouched. Clients feature-detect via `features` (`teams`, `shareLinks`, `mcp`, `screenTimeline`, `screenFrames`) so older app builds keep working.

## Rollback

Each slice is behind a `features` flag and an env switch (`ACCOUNT_TEAMS`, `ACCOUNT_SHARE_LINKS`, `ACCOUNT_MCP`); turning a switch off removes the routes without data loss. Revoking all share tokens is one `UPDATE`. Dropping the new tables is safe because no existing table references them.

## Reconsideration triggers

- More than ~20 members per project or org-level billing → revisit B3 (organization tenant).
- An AI tool needed by users that cannot do OAuth → add scoped personal tokens (A2) for MCP.
- D1 approaching size limits → move transcript bodies to R2 with D1 metadata.
- Search quality complaints → FTS5 or Vectorize.
- Any `canRead` leak in testing → stop S6/S7 until the access function is re-reviewed.

## Review record

- 2026-12-11: **no review of draft 4 as built.** The last verdict on record is the BLOCK below, whose corrections were direct and were applied; nobody independent has reviewed draft 4, the private-mark id correction found afterwards, or the Mac code. The different-provider review required by `AGENTS.md` is still owed.
- 2026-12-11: same-family (Claude `architecture-reviewer`) review of revision 4 draft 3 — **BLOCK, narrow**; BL1–BL6 judged resolved in design; two new blocking gaps, both direct corrections with no owner decision needed: (N1) the switch and `sharing_since` were under-specified — a member's own row could be inherited on an ownership change, a row already on before deploy had no defined meaning, and a domains-only edit could move the moment; (N2) removing a transcript while keeping the meeting was missing from the withdrawal list. Also required: the assignment trigger must not fire for an unchanged project (N3), the rollback text must forbid dropping the table before its triggers (N4), account deletion needs its own statement (N5), the status must list private meetings across all projects (N6). The "moved out and back" choice was judged consistent with the owner's rule and conservative. All applied in draft 4 and in the code. Not verified by anyone: that D1 accepts these triggers as `node:sqlite` does. Different-provider gate still unmet.
- 2026-12-11: same-family (Claude `architecture-reviewer`) review of revision 4 draft 2 — **BLOCK**; the live-read model (no transcript copy) judged sound and better than draft 1, with no new hole found in the read path. Blocking, five of them direct corrections: (BL1) a departing owner's summary would move to the new owner on transfer or account deletion; (BL2) the "fail closed" claim was false for the owner and for older readers that do not select the new columns, and `readPublishedMeeting` is a second copy of the rule; (BL3) the private mark is stored per project and the switch per member, so the validity check must look at the owner's switch and at a private mark under any project, and lazily purged records could revive; (BL4) a withdrawn record kept its summary until a later request — deletes must be immediate; one case (a meeting moved out and back) was flagged as needing a decision; (BL5) the same switch still armed the older automatic publication that copies the transcript to every active member; (BL6) one record per meeting was not enforced. Recommended a dedicated small table. All applied in draft 3; the moved-out-and-back case is answered from the owner's existing rule and listed under *Decision*. Different-provider gate still unmet.
- 2026-12-11: same-family (Claude `architecture-reviewer`) review of revision 4 — **BLOCK**; direction (option A, no new service or table) judged sound, all blockers repairable in one more revision. Blocking: (B1) skipping the audience check by reader scope leaks publications made to a selected audience and applies to guests — key the rule on the publication (project-wide vs selected), not the reader; (B2) the change lives in `filterPublications`, which is also used by the MCP tools, the bundle's recent meetings and the export — the revision's facts missed them and its test matrix must cover them; (B3) replacing a publication by revoke-and-insert gives it a new `published_at`, so an old meeting becomes visible to `from_join` members — update in place, one row per meeting, and compare a stable instant such as the meeting's start; (B4) withdrawal relies on the Mac calling; the server must withdraw on meeting deletion, private exception and unassignment, and withdrawn rows must not keep the text; (B5) a non-owner publisher's rows on leaving or account deletion are undesigned — publish owner-only in this slice or design it. Also: context request bodies are capped at 512 KiB, so longer transcripts are not publishable as designed; publication is gated by `IMBA_PUBLICATION_ENABLED`, not only `ACCOUNT_SHARED_PROJECTS`; no rate limit was found on these routes; `publishMeeting` does not check that the meeting is assigned to the project. Addressed in draft 2 of the revision. Different-provider gate still unmet.
- 2026-12-04: same-family review of revision 3 — **REVISE** (photo disposal key, deletion triggers, write order, sync bump; Android custom-scheme interception; Microsoft email trust). Accepted in *Revision 3 review changes*. Different-provider gate still unmet.
- 2026-12-04: same-family (Claude `architecture-reviewer`) review of revision 1 — **BLOCK**. Blocking: no reusable web sign-in; `canRead` lacks a member read/sync/write model; deletion/disposal gaps (R2 frames, KV grants, soft-delete triggers); contradicts ADR 0009/0011 and the production roster without amendment; unverified OAuth-provider claims (KV consistency, library profile has no KV). Non-blocking: share-page CSP vs Copy script, rate-limit mechanism, frame quota, LIKE over R2 transcripts, token logging. All addressed by *Revision 2* (reorder + scoped D1 tokens first + teams redesign later). Does **not** discharge the `AGENTS.md` different-provider gate.
