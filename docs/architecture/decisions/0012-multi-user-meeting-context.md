# 0012 — Hall-e as every user's meeting context: AI access, sharing, teams, screen timeline

Date: 2026-12-04. Status: **Proposed — revision 2** after a same-family architecture review returned BLOCK (see *Revision 2* and *Review record*). Owner product decisions recorded 2026-12-04. The `AGENTS.md` different-provider review is **owed**. **Revision 2 supersedes §3 auth, §6 slices and any statement it contradicts.**

Base: `fix/prod-readiness-audit` (on `feat/calendar-create-events` @ `24b4fec`). Builds on ADR 0009 and 0010 (Proposed, `origin/docs/adr-0009-0010`) and ADR 0011 (Proposed). This ADR authorises no deployment, no secret, no billing change.

## Context

While Hall-e lived on the owner's Mac, any AI tool could read the meeting transcripts as files. Hall-e is becoming a multi-user product hosted on Cloudflare: the phone and the Mac sync through the account service, other people will sign up, and transcripts increasingly live in the cloud rather than in one folder. The owner wants Hall-e to be "the go-to app for users' context of meetings":

1. every meeting's transcript, from phone and Mac, held in one place per user;
2. the user's own AI tools (Claude Code, Codex, Antigravity, others) can tap into it as easily as reading local files;
3. screen recordings are useful context when the user chooses to record;
4. projects can optionally be shared with other Hall-e users as a team;
5. a transcript is trivially shareable: a Share button, a one-tap Copy, a Download `.md`.

### Owner decisions taken as input (2026-12-04)

| Question | Decision |
| --- | --- |
| Screen video location | Video stays on the device. The cloud holds a **timeline, key-frame screenshots and notes**. No full-video upload. |
| AI access | A **hosted Hall-e MCP server** the user connects once with their Hall-e login, **plus** the Mac keeps mirroring Markdown into a local folder. |
| Share link audience | Default: **invited Hall-e users only**. Optional: a **public read-only link**, revocable, with an expiry. |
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
| C2. Export to a third-party (Drive, Notion) | Outsources hosting; more OAuth scopes; not "a link from Hall-e". |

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
- **Auth:** OAuth 2.1 with PKCE and dynamic client registration via Cloudflare's `@cloudflare/workers-oauth-provider` wrapping the account Worker; the consent page reuses Hall-e sign-in. Grants and tokens live in a **KV namespace** (the library's storage). Tokens are user-scoped, **read-only** at launch, listed and revocable in the apps ("Herramientas de IA conectadas"). A bearer-token fallback for tools without OAuth is a reconsideration item, not built now.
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
- **Automatic return (no typed code):** the callback page (both providers) redirects to `halle-auth://return?code=<8 digits>` and also shows a "Volver a Hall-e" button with the code as a fallback line. The Mac uses `ASWebAuthenticationSession` (callback scheme `halle-auth`, not ephemeral, so the browser's signed-in Google/Microsoft accounts appear in the picker); Android registers the scheme on the sign-in activity and finishes automatically. The confirmation code keeps its purpose: an attacker who started the attempt and phishes the URL never receives it, because it is delivered to the victim's device. A received code with no pending attempt is ignored. Older clients keep typing the code (unchanged finish route).
- **Microsoft (Outlook, Hotmail, work/school):** same browser flow with `provider:"microsoft"` on `auth/browser/start` (default `google` for older clients); the attempt row stores the provider; one callback URL serves both. Authorize at `login.microsoftonline.com/common/oauth2/v2.0/authorize` (`openid email profile`, PKCE, nonce, `prompt=select_account`); server-side code exchange with `ACCOUNT_MICROSOFT_CLIENT_ID/SECRET`; id_token verified against Microsoft's common JWKS, `iss == https://login.microsoftonline.com/{tid}/v2.0`, `aud`, `nonce`, `exp`. **Email trust (nOAuth):** the Microsoft `email` claim is not verified by default, and this service merges and gates by email. Accept only when `tid` is the consumer tenant (`9188040d-6c67-4c5b-b112-36a304b66dad`, MSA-verified) **or** the optional claim `xms_edov` is `true`; otherwise `403 email_unverified`. Subject: `sub` (pairwise per app).
- **Apple: not built now.** App Store guideline 4.8 may require a privacy-preserving login (e.g. Sign in with Apple) next to Google/Microsoft for the Mac App Store build. Whether Hall-e's email-code sign-in satisfies it is an **open question for the owner/Codex** (App Review). If required: native `ASAuthorizationAppleIDProvider`, `auth/apple/start|verify` verified against Apple JWKS, entitlement only in `MacAppStore.entitlements`, button gated on `methods.apple`.
- **Opt-in return:** `auth/browser/start` takes `returnTo:"app"`; it is stored with the attempt (companion table `account_browser_attempt_options`, since migrations never `ALTER`). Only those attempts get the redirect; older clients keep the typed-code page.
- **JWKS:** one key cache and issuer check per provider.
- **Linking:** unchanged (`link_required` 409 when the email already belongs to another account); clients explain "Ya tienes Hall-e con este correo: entra con tu método anterior y vincula éste en Ajustes".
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

## Revision 4 (2026-12-11, draft — S5 member read model for meetings)

Status of this revision: **Draft, not accepted.** It answers Revision 2 item 4 for *reading* only. Nothing here is built. Owner decisions recorded 2026-12-11; the same-family review is recorded under *Review record*; the `AGENTS.md` different-provider review is **owed**.

### Owner decisions (2026-12-11)

- A member sees the project's meetings: only meetings assigned to that project, text only, never audio or video.
- By default a member sees meetings from the moment they joined. Earlier meetings only when the person who invites grants it to that person, off by default.
- A meeting reaches the project by an explicit act of **publishing from the recorder's Mac** ("option A"), not by members reading the recorder's private rows.

### Verified facts (code on `claude/project-invitations-server-674e71`, 2026-12-11)

- Member-readable meeting content exists only as `imba_publications(user_id, id, project_id, meeting_id, revision_id, audience_json, artifact_type, transcript_text, summary_md, published_by, published_at, revoked_at)`. It has no title and no meeting date.
- Rows are created by `POST projects/{id}/publications`, `POST context/revisions/{id}/review` and `POST context/meetings/{id}/analyze` (the last two only with the project's auto-share on). No Mac or Android code in this repository calls any of them.
- `publishMeeting` requires a non-empty transcript **and** a non-empty summary, and refuses media fields.
- A member reads one publication with `GET projects/{id}/publications/{pubId}`; there is no list route. The bundle only counts them.
- `audience_json` is the list of active members at publication time. `filterPublications` and `readPublishedMeeting` require the reader to be in it (unless owner or publisher), so a person who joins later reads no earlier publication even with `full_project`.
- `from_join` compares `published_at` with `history_cutoff_at`, set when the invitation is accepted. Changing a member from `full_project` back to `from_join` sets the cutoff to that moment.
- Nothing sets `revoked_at`: a publication cannot be withdrawn. Deleting the project deletes its publications; deleting an account rewrites `published_by`.
- The inviter already chooses the scope (default `from_join`) in the Mac app, and can change it for a member.
- On the Mac the recorder's meeting, its project assignment and its transcript already reach the account service as that person's private data. A per-meeting summary is produced on the Mac only when AI and cloud processing are enabled (`TranscriptPostProcessor`), and is not uploaded.
- The Mac already has a per-project "Auto-compartir reuniones del proyecto" switch (off by default) and a per-meeting "excepción privada" switch; both only store a setting.

### Assumptions

- Projects have few members and tens to low hundreds of meetings; a paged D1 query is enough.
- Members read on the Mac first; Android is not in this slice.

### Unknowns

- Whether a member who is not the owner should publish their own meetings in this slice (the routes allow it; the Mac UI for a shared-with-me project is read-only today).
- Whether a summary is required to publish. Many meetings will have none.
- Legal/privacy wording for publishing third-party speech to a team (already listed in *Unknowns*).

### Minimum architecture

No new service, table or credential. One additive migration on `imba_publications`, three small routes on the existing Worker, one publish call on the Mac, one list in the existing shared-project pane.

1. **Publish (Mac → existing route).** When a transcript of a meeting assigned to a shared project is ready, and the project's auto-share switch is on and the meeting is not a private exception, the Mac calls `POST projects/{id}/publications` with the transcript text, the summary when there is one, the meeting's title and start time. A "Publicar al proyecto" action on the meeting does the same by hand when auto-share is off. The audience preview that exists is shown before the first manual publish.
2. **Title and date.** `imba_publications` gains `meeting_title TEXT` and `meeting_start_at TEXT`, set at publish, length-capped, treated as untrusted text by readers.
3. **One current publication per meeting.** Publishing a meeting again replaces the earlier row for `(owner, project, meeting_id)` (the earlier one gets `revoked_at`), so a corrected transcript does not appear twice.
4. **Withdraw.** `DELETE projects/{id}/publications/{pubId}` (publisher or owner/admin) sets `revoked_at`. Marking a meeting as a private exception, unassigning it from the project, or deleting it on the Mac withdraws its publication. Members lose it on their next request; a copy already on their Mac's disposable cache is dropped at the next successful list.
5. **Member list.** `GET projects/{id}/publications?ownerUserId=&cursor=` → `{publications:[{id, meetingId, title, startAt, publishedAt, publishedByName, hasSummary}], nextCursor}`, newest first, through `resolveAuthorizedProjectCorpus` (`read`) and `filterPublications`. Guests: decided below.
6. **Scope.** `from_join`: unchanged (publications at or after the cutoff). `full_project`: also opens earlier publications to a member who joined later — the audience check is skipped for a reader whose scope is `full_project`, and only then. `explicit_subset`: unchanged.
7. **Mac reading.** The shared-with-me pane gains a "Reuniones" list (title, date); opening one shows summary and transcript as plain untrusted text, kept in the same disposable per-account cache.

### What newly leaves a person's Mac

- The **summary** of a published meeting (today it stays on the Mac). The transcript, title, time and project assignment already reach the account service as private data; publishing makes a **copy readable by the project's members**.
- Nothing else: no audio, no video, no key frames, no private notes, no AI chat.

### Options

| | A. Mac publishes (chosen by the owner) | B. Members read the recorder's private rows by assignment | C. Do nothing / postpone |
|---|---|---|---|
| Product fit | Summary and transcript; sharing is a visible act | Transcript only; assignment silently becomes sharing | Members see documents only (true today) |
| Simplicity | Uses existing routes and table; adds 2 columns, 2 routes | New cross-tenant read over five private tables | Nothing |
| Security | Keeps "association alone never publishes" and the private exception | Overrides both; every private-table read needs the grant check | No new surface |
| Operations | One additive migration | No migration; more routes to guard | None |
| Rollback | `ACCOUNT_SHARED_PROJECTS` off; publications can be revoked in one `UPDATE` | Same switch | — |
| Reversibility | High: copies are rows that can be deleted | Medium: clients come to depend on live private reads | — |

### Decision (proposed)

Option A as described in *Minimum architecture*, with these defaults where the owner has not spoken:

- **Summary is optional.** A meeting without a summary can be published; the reader is told there is none. (Changes `published_meeting_requires_transcript_and_summary` to require the transcript only.)
- **Guests** read published meetings whose audience names them, as `readPublishedMeeting` already allows; they still get no project documents.
- **Only the owner's and co-admins' Macs publish in this slice.** Members adding meetings (`canWrite`, Revision 2 item 4) stays undesigned.
- **Auto-share stays off by default**, and its text is corrected to say what it does.

### Consequences

- The meaning of `audience_json` narrows: it is the audience at publication for `from_join` readers, and no longer excludes a later member the inviter explicitly gave the full history. The audience preview must say so ("y quien reciba después el historial completo").
- Publishing a summary-less meeting changes HAL-3's "transcript and summary together".
- A withdrawn meeting cannot be recalled from a member who already copied the text; the UI says so before publishing.
- The invitation copy may name meetings again only once this ships.

### Security and privacy

- Every read goes through `resolveAuthorizedProjectCorpus`; test matrix per route: owner, member, guest, pending, removed, stranger, other project, `from_join` before/after cutoff, `full_project` later joiner, withdrawn publication, kill switch.
- Title, summary and transcript are third-party text: capped, never rendered as markup or links.
- Publish and withdraw are rate-limited like other context writes; body size is bounded (transcript ≤ the existing archive cap).
- The privacy notice must state that publishing copies a transcript and summary to the project's members.

### Cost, operations, migration, rollback

- Cost: D1 text grows by one transcript copy per published meeting; no number claimed.
- Migration: additive `ALTER TABLE … ADD COLUMN` through `ensureImbaSchema`; old rows show "Reunión" and `published_at` as date.
- Rollback: turn `ACCOUNT_SHARED_PROJECTS` off (routes 403/404); `UPDATE imba_publications SET revoked_at=…` withdraws everything; the columns can stay.

### Reconsideration triggers

- Members need to add meetings → design `canWrite` (Revision 2 item 4) before any member-side publish.
- Transcript copies approach D1 limits → publish a reference to the archived transcript instead of a copy.
- A leak in the test matrix → stop and re-review the scope rule.

## Rationale

The existing Worker already owns identity, quotas and deletion; adding grant checks there keeps one source of truth and immediate revocation (B2), where copying (B1) cannot un-share. A hosted MCP is the only option that reaches phone-originated and team transcripts from every AI tool (A3), and placing it in the same Worker avoids a second deploy unit and duplicated auth (A4). OAuth matches the owner's "connect once with Hall-e login"; using Cloudflare's maintained provider avoids hand-rolling security-critical token code. Share links as hashed capabilities (C1) are the smallest revocable design. Images belong in R2 (D2); D1 is sized for text.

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

- 2026-12-11: same-family (Claude `architecture-reviewer`) review of revision 4 — **BLOCK**; direction (option A, no new service or table) judged sound, all blockers repairable in one more revision. Blocking: (B1) skipping the audience check by reader scope leaks publications made to a selected audience and applies to guests — key the rule on the publication (project-wide vs selected), not the reader; (B2) the change lives in `filterPublications`, which is also used by the MCP tools, the bundle's recent meetings and the export — the revision's facts missed them and its test matrix must cover them; (B3) replacing a publication by revoke-and-insert gives it a new `published_at`, so an old meeting becomes visible to `from_join` members — update in place, one row per meeting, and compare a stable instant such as the meeting's start; (B4) withdrawal relies on the Mac calling; the server must withdraw on meeting deletion, private exception and unassignment, and withdrawn rows must not keep the text; (B5) a non-owner publisher's rows on leaving or account deletion are undesigned — publish owner-only in this slice or design it. Also: context request bodies are capped at 512 KiB, so longer transcripts are not publishable as designed; publication is gated by `IMBA_PUBLICATION_ENABLED`, not only `ACCOUNT_SHARED_PROJECTS`; no rate limit was found on these routes; `publishMeeting` does not check that the meeting is assigned to the project. **Not yet addressed in the revision text. Nothing built.** Different-provider gate still unmet.
- 2026-12-04: same-family review of revision 3 — **REVISE** (photo disposal key, deletion triggers, write order, sync bump; Android custom-scheme interception; Microsoft email trust). Accepted in *Revision 3 review changes*. Different-provider gate still unmet.
- 2026-12-04: same-family (Claude `architecture-reviewer`) review of revision 1 — **BLOCK**. Blocking: no reusable web sign-in; `canRead` lacks a member read/sync/write model; deletion/disposal gaps (R2 frames, KV grants, soft-delete triggers); contradicts ADR 0009/0011 and the production roster without amendment; unverified OAuth-provider claims (KV consistency, library profile has no KV). Non-blocking: share-page CSP vs Copy script, rate-limit mechanism, frame quota, LIKE over R2 transcripts, token logging. All addressed by *Revision 2* (reorder + scoped D1 tokens first + teams redesign later). Does **not** discharge the `AGENTS.md` different-provider gate.
