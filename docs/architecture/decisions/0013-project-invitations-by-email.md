# 0013 — Project invitations by email, with a link that lands the invitee inside the project

Date: 2026-12-11. Status: **Proposed — revision 4**. **The only normative scope is the section
"First release (consolidated)" near the end**; sections marked SUPERSEDED are kept as history.
Revision 2 followed a same-family architecture review returned
**BLOCK** on the draft (see *Revision 2* and *Review record*). **Revision 2 supersedes every
statement above it that it contradicts**, in particular the enrolment rule, auto-acceptance and
"no schema migration". Nothing here is implemented. The owner approved the
UX prototype (`docs/design/invitations/prototype/`) on 2026-12-11 and asked to proceed to this
decision. A same-family architecture review is recorded at the end; the `AGENTS.md`
different-provider review is **owed**. This ADR authorises no deployment, secret, billing change,
DNS change or store submission.

Scope: how a project owner invites a person by email, what that person receives, and how they end up
a member with the fewest steps. It builds on ADR 0012 (Proposed), slice S5 "teams", and amends its
Revision 2 item 6 (enrolment) for invitations only.

Read against `main` @ `775216f`. This branch (`design/mac-ux`) is 23 commits behind `main` and does
not contain the shared-projects client code; file references below are to `main`.

## Context

The owner's request: a clean, attractive invitation email; one click takes an existing user into the
project; a person without the app is taken to download it and, ideally on that same path, lands
accepting the project; cover the different cases with the least friction, and make it clear to the
person what is happening.

## Verified facts

- The account service already models sharing: `imba_project_memberships` and
  `imba_project_invitations` (`coordinator/account-workspace-imba.sql`), `createInvitation` /
  `acceptInvitation` (`coordinator/src/imba-memberships.mjs`). An invitation is bound to
  `target_email`, stored as a SHA-256 of a random token, single-use, 7 days by default.
- `acceptInvitation` requires the accepting account to hold the invited address as a **verified**
  email; the route (`POST /account/v1/context/invitations/accept`) takes that from the session, not
  from the request body.
- `createInvitation` **returns the raw token to the caller and sends nothing**. The Mac and Android
  clients show the token with a Copy button and the invitee pastes it
  (`Sources/HallE/Workspace/SharedProjectViews.swift`, `AccountCalendarActivity.kt`).
- The feature is behind `ACCOUNT_SHARED_PROJECTS` (off by default on `main`) plus a local beta toggle.
- **Sign-in is roster-gated.** `sessionFor` accepts a session only if one of the user's emails is in
  `ACCOUNT_ALLOWED_EMAILS` (`account-auth.mjs`). An invited person who is not on the roster cannot
  get a session today. ADR 0012 Revision 2 item 6 says the roster must move to verified enrolment
  before teams ship.
- The only email the service sends is the sign-in code (`sendCode`, plain text, Spanish). Three
  transports exist behind it: the Cloudflare `send_email` binding `ACCOUNT_CODE_EMAIL` (delivers only
  to verified destination addresses), a private Worker binding `ACCOUNT_MAILER`, and Resend over
  HTTPS (`ACCOUNT_RESEND_KEY`, `ACCOUNT_MAIL_FROM`).
- Deep links: Mac registers `halle://` and handles only `halle://pair` (`AppDelegate`); it has no
  universal links (builds are ad-hoc signed, no associated-domains entitlement). Android has one
  **verified** App Link, on the account host, for the auth return path; the account Worker serves
  `assetlinks.json`. Windows registers no protocol.
- The Windows app has no account or sign-in at all.
- There is no web session (ADR 0012 Revision 2 item 1): sessions are bearer-only, held by native apps.
- Distribution: Mac DMGs from GitHub Releases, not notarized by default. Android is on Google Play's
  internal testing track for an owner-only tester list. Windows is an unsigned installer.
- `PRIVACY.md` says nothing about project sharing; ADR 0012 requires the notice and the store
  data-safety forms to be updated before sharing ships.

## Assumptions

- Teams are small (≤ ~20 members) and invitations are rare (a handful per owner per week).
- The "recent connection" the owner refers to for sending is Resend. **Not confirmed.**
- A sending domain the owner controls can be verified (SPF, DKIM, DMARC) at the chosen provider.
- Invitees mostly open the email on the device where they will use the app, or on a phone.

## Unknowns

- Which sending domain and `From` address; provider plan limits and cost; whether Resend is the
  intended provider.
- The final public host for the invitation link (the staging account host is a `workers.dev` name;
  the production account profile is all placeholders).
- When Android leaves the owner-only internal track; whether Mac builds will be notarized. Until
  both change, an invited stranger cannot install cleanly on either platform.
- Whether Windows invitees matter in the first release.
- The product name shown to invitees ("Imba-Context" on mobile, "Imba-Context" on desktop).
- Legal basis and wording for emailing a person who is not yet a user (owner's responsibility).

## Classification (delta to the project profile)

Existing application; multi-user layer exists server-side behind a flag. Authentication: existing
account service; this decision changes **who may obtain a session** (enrolment), which is an
authentication change. Data: invited email addresses and invitation state in D1 (already stored).
Integrations: one outbound email provider, already integrated for sign-in codes. Deployment: the
existing account Worker. Scale: tens of invitations per day at most. Maintenance: one owner-operator.

## Minimum viable architecture — SUPERSEDED by "First release (consolidated)"

No new service, database, queue, dependency or credential:

1. **Send.** `POST …/projects/{id}/invitations` keeps creating the row and, when a mail transport
   able to reach arbitrary addresses is configured, sends one email. The token is no longer returned
   to the client by default (a "copy link" action can request it explicitly).
2. **Link.** `https://<account-host>/i/<token>` — one Worker-rendered, static HTML page (no script
   needed to read it, no third-party resource, `noindex`, `Referrer-Policy: no-referrer`,
   `Cache-Control: no-store`). It shows inviter name, project name and the masked invited address,
   offers to open the app (`halle://invite?t=…`) and the download for the detected platform.
3. **Arrive.** Apps handle the link (Mac: `halle://invite`; Android: verified App Link on the same
   path, so no page hop) and call the existing accept route once signed in.
4. **Continue after install without the link.** New `GET …/context/invitations/pending` returns the
   live invitations addressed to the session's verified emails, and accept can be done by invitation
   id for those. A person who installs later and signs in with the invited address sees
   "Gabriel te invitó a Atlas — Unirme". No token survives the install; none is needed.
5. **Enrol.** A session is eligible if its email is on the roster **or** it has a live invitation or
   an active membership that came from one.

## Options

| | A. Keep copy-and-paste token | B. Email carrying a code to paste | C. Email-bound invitation + link + pending list (recommended) | D. Third-party deferred-link service | E. Web join (browser session) |
|---|---|---|---|---|---|
| Product fit | Fails the request | Half: still a paste | Meets it on Mac and Android | Meets it, incl. install pass-through | Meets it without an app |
| Simplicity | Nothing to build | One email | One email, one page, one list route, two link handlers | New vendor SDK in each app | New web session, CSRF, cookie scope |
| Maintainability | — | Low | Low; all in the existing Worker | Vendor lifecycle risk | A second client surface |
| Cost | 0 | Email volume | Email volume | Vendor fees | Build cost |
| Security | Token travels by chat | Same | Token is not a bearer: accept needs the verified invited email | Tokens transit a third party | Largest new attack surface |
| Privacy | — | Invitee address to mail provider | Same | Plus device/IP data to vendor | Same as C |
| Operations | — | Sending domain | Sending domain | Vendor console | Web sessions to operate |
| Lock-in | — | Mail provider (replaceable) | Mail provider (replaceable) | High | None |
| Rollback | — | Stop sending | Flag off → falls back to A | Remove SDKs | Hard |
| Reversibility | — | High | High | Medium | Low |

Postponing is also credible: sharing is still a flagged beta, and the roster, notarization and Play
track blockers below gate real invitees regardless of this design.

## Decision (proposed)

Adopt **C**, server first, behind the existing `ACCOUNT_SHARED_PROJECTS` flag plus a new
`ACCOUNT_INVITE_EMAIL` switch (off → today's copy-link behaviour).

Deliberately **not** included:

- No Play Install Referrer library and no deferred-link vendor. The pending list covers "installed
  later" on every platform with one click and no dependency.
- No universal links on Mac (needs a Developer ID-signed build and a domain association).
- No web session and no web join (ADR 0012 W1 stays where it is).
- No Windows membership: the page tells a Windows visitor the project opens on Mac or Android.
- No roles in the invite form: member, `from_join`, no approval step for an owner-sent invitation.
- No free-text message in the email.

### Consent and acceptance — SUPERSEDED by "First release (consolidated)"

- Arriving with the token (link click) **is** the acceptance: the app joins and shows
  "Te uniste a Atlas · Salir del proyecto".
- Arriving without it (pending list) needs one click on "Unirme". Nobody is added to a project by
  merely signing in.

### Enrolment rule — SUPERSEDED by "First release (consolidated)"

`eligible(session) = onRoster(email) OR hasLiveInvitation(email) OR hasActiveInvitedMembership(user)`.
An invitation therefore admits exactly one address, for as long as it is live or was accepted.
Removing the member or revoking the invitation ends eligibility on the next request unless the
address is on the roster. An invited user gets the member capabilities of that project only; whether
they may also create their own projects, record and store transcripts is an **owner decision**
(recommended first release: yes, same as any user, because the app is useless otherwise — but this
is what makes an invitation an open-enrolment path, so it needs an explicit yes).

## Security

- The link token alone grants nothing: accept requires a session whose verified email equals the
  invited address. A forwarded or leaked link shows names and a mismatch screen, not access.
- The page reveals inviter name and project name to anyone holding the link. Mask the invited
  address (`a••@estudio.cl`). No other project data on the page.
- Email abuse: per-inviter and per-target rate limits; only owners/admins can invite; inviter and
  project names are length-capped and HTML-escaped; no user-authored body text; one-click
  "no conozco a esta persona" suppression of further invitations from that inviter is a follow-up.
- Enumeration: the create route answers the same whether or not the address has an account.
- `halle://invite` is an unauthenticated entry point: the handler only stores the token and calls
  accept with the user's own session; it must never display server text unescaped.
- Token in the URL path can reach Cloudflare request logs. Accepted because the token is not a
  bearer; revisit if logs are exported.

## Privacy

Invited addresses are stored until the invitation is consumed, revoked or purged (define a purge:
expired rows deleted after 30 days). The mail provider processes the invitee's address, the
inviter's name and the project name. `PRIVACY.md` and the store data-safety forms must say so
before the flag is turned on for anyone but the owner.

## Cost and operations

No new Cloudflare product. Email at invitation volume fits a provider's entry tier (**not
verified** for the chosen provider). Operator work (Codex, per ADR 0012): verify the sending domain,
set `ACCOUNT_MAIL_FROM` and the provider key for the profile that will send, deploy to staging
first. `ACCOUNT_CODE_EMAIL` cannot be the invitation transport (verified destinations only).

## Slices — SUPERSEDED by "First release (consolidated)"

1. **I1 server:** email builder (HTML + text, es/en by inviter language), send on create, `/i/{token}`
   page, `invitations/pending`, accept-by-id for own verified email, enrolment rule, rate limits,
   purge, tests (`node --test`). No client change needed to try it with the existing paste UI.
2. **I2 Mac:** `halle://invite` handler, invite sheet (emails → send), pending card, arrival banner.
3. **I3 Android:** App Link for `/i/*`, the same three surfaces in the web UI.
4. **I4 docs:** `PRIVACY.md`, data-safety forms, ADR 0012 cross-reference.

## Migration and rollback — SUPERSEDED by "First release (consolidated)"

No schema migration is required for I1 beyond an index on `target_email` if absent. Rollback is the
flag: with `ACCOUNT_INVITE_EMAIL` off, creation returns the token again and nothing is sent; with
the enrolment rule off, only roster addresses sign in (already-accepted non-roster members lose
access — state that in the runbook before enabling).

## Reconsideration triggers

- Android install-to-join completion is measurably poor → reconsider Play Install Referrer.
- Mac builds become Developer ID-signed and notarized → reconsider universal links.
- ADR 0012 W1 (web session) lands → reconsider a web join for people who will not install.
- Invitation abuse or deliverability problems → reconsider provider, limits or double opt-in.
- Open sign-up replaces the roster → the enrolment rule here becomes redundant; remove it.

## Revision 2 (2026-12-11) — after the BLOCK

What the review established against `main`, and what changes.

1. **Enrolment is removed from this ADR.** The draft put the rule in `sessionFor`, but the roster
   is consulted before a session exists (`account-auth.mjs`: email start sends no code to a
   non-roster address, verify rejects with `tester_required`, provider start stops on an empty
   roster) and also gates agent tokens. One session admits a user to every area (transcription,
   audio storage, agent tokens), an invitee could invite others, and lock-out on removal would
   strand a person's own recordings with no deletion path. Admitting people by invitation is
   therefore user-opened sign-up and needs its own decision, together with ADR 0010 verified
   enrolment (`ACCOUNT_ENROLLMENT=verified-public` already exists and was not compared).
   **First release: only addresses the operator has already enrolled can accept.** Everyone else
   sees the email and the page, and the page says access is being opened by the owner.
2. **No auto-accept.** A link (or a web page firing `halle://invite`) must never join a person to a
   project on its own: any owner could invite an address, obtain the link and force the join, which
   exposes the member's email to the other members and puts attacker-authored text in their
   context. **Both arrivals — link and pending list — show one confirm card with "Unirme".** This
   contradicted the first prototype ("no se pregunta de nuevo"). **Owner decision, 2026-12-11:
   always confirm.** Nobody joins a project without pressing "Unirme" inside the app.
3. **Inviter identity.** The server stores no user name (`account_users` holds an id; the Google
   scope is `openid email`). First release identifies the inviter by their **verified email**
   address. A display name needs a source, storage, validation (length cap, no URLs) and a
   migration; it is a follow-up. Project names are user-authored and appear in the subject: cap and
   escape them.
4. **Routes added to I1** (none exists on `main`): list a project's invitations, revoke one, resend
   one (rotating the token, since only its hash is stored). Defined behaviours: a second invitation
   to the same address replaces the first; a send failure after the row is written leaves the
   invitation live and reports "created, not sent" so the owner can copy the link.
5. **Server-side bounds.** `ttlMs`, role, scope and `requiresApproval` are client-supplied and
   unbounded today. The server caps the lifetime at 7 days and, for email invitations, fixes role
   `member`, scope `from_join`, no approval.
6. **The create response keeps returning the token.** Shipped clients decode it as non-optional,
   and it is not a bearer.
7. **Sending.** Invitations go from a **separate subdomain** from sign-in codes, so complaints
   cannot break sign-in. Add per-inviter, per-target and a global daily cap (the existing limiter
   has only a fixed 10-minute window, so this is new code). Bounces and complaints: at minimum
   suppress further sends to an address that hard-bounced or complained; the mechanism depends on
   the provider and is **unknown**. Staging's mail Worker accepts only sign-in codes, so staging
   needs its own transport decision before I1 can be tried end to end.
8. **Schema.** A migration is needed: an index on `target_email`. Purge covers every terminal
   state (consumed, revoked, expired) after 30 days, and account deletion removes invitations
   addressed to the deleted account's emails.
9. **The page is static** and does not report join status. The token stays in the path; if Worker
   log export or observability is ever enabled, move it to the fragment first (ADR 0012 says tokens
   are never logged).
10. **Android.** `/i/*` needs a new verified App Link filter (a new store build) and a new
    unauthenticated root route in the Worker.

### Conflicts with ADR 0012 to resolve in its next revision

Teams are last in 0012's order and "nothing in S5 ships" before a follow-up revision; 0012 names
the flag `ACCOUNT_TEAMS` while `main` uses `ACCOUNT_SHARED_PROJECTS`; 0012 says only the owner
invites while `main` lets admins invite. This ADR does not settle those.

### Prototype statements this decision does not deliver

"Esta página te avisa cuando entres"; an invitation "attached" to Google Play; "entra y quedas
dentro" (it is one click on Unirme); "Pedirle otra a Gabriel" and "pedirle que invite este correo"
(unauthenticated writes and a notification channel that do not exist); Windows listed as supported;
the inviter shown by name; the invited address shown in full (the page masks it). The prototype is
corrected for the factual ones; the rest are marked there as later.

### First release, restated — SUPERSEDED by "First release (consolidated)"

Email (inviter's verified address, project name, one button), static `/i/{token}` page, pending
list, accept by id with a confirm card, list/revoke/resend, server caps, purge, index. Mac
`halle://invite` handler and Android App Link open the same confirm card. No enrolment change, no
auto-accept, no install referrer, no vendor, no web session, no Windows.

### Must be known before implementation starts

Mail provider and sending subdomain; the production host for the link; whether the inviter is shown by email or a display name is added first; the owner's
legal basis for emailing people who are not users. Notarization, the Play track, Windows, es/en and
the single product name can wait.

## Revision 3 (2026-12-11) — owner answers

Recorded from the owner the same day. Where they differ from Revision 2, Revision 3 wins.

1. **Mail provider: Resend.** Already coded as a transport (`ACCOUNT_RESEND_KEY`,
   `ACCOUNT_MAIL_FROM`). **Open consequence:** Resend sends to arbitrary recipients only from a
   domain whose DNS the sender controls; a `pages.dev` or `workers.dev` name cannot be a sending
   domain. The invitation subdomain (Revision 2 item 7) therefore needs a real domain of the
   owner's. **Still unknown: which domain.** Until it exists, invitations can be built and tested
   end to end only with the owner's own address as recipient.
2. **Link host: a Cloudflare Pages name for now** — `imba-context.pages.dev` "or something
   similar"; availability of that exact name is **not verified**, and creating the project is an
   operator action, not authorised here. The link is `https://<pages-host>/i/<token>`.
   Consequences: the page is no longer rendered by the account Worker. Minimum that keeps it
   static and script-free to read: a Pages Function on `/i/*` that asks the account service for the
   public preview (inviter, project name, masked address, state) and renders the HTML. The Android
   App Link then needs `/.well-known/assetlinks.json` on the Pages host as well. The host is
   configuration (`ACCOUNT_INVITE_ORIGIN`), so moving to a final domain later is a setting plus one
   App Link filter, and old emails keep working only while the old host still serves `/i/*`.
3. **Inviter shown by name ("idealmente").** Adds `display_name` to the account user (migration),
   set by the person themselves: the invite sheet asks "Tu nombre" once and remembers it. Not taken
   from Google or Microsoft, which would mean widening the OAuth scope beyond `openid email`.
   Validation: 1–60 characters, no control characters, no `http`, `www.` or `@`; shown escaped.
   Without a name the email falls back to the verified address. The email always shows the
   inviter's address in small print next to the name, so a chosen name cannot impersonate someone.
4. **Legal basis: a template was requested and drafted** at
   `docs/design/invitations/legal-basis-template.md`. It is a working template written by an
   engineer's assistant, not legal advice; it needs a lawyer's review before the flag is turned on
   for anyone outside the owner's own addresses.
5. **Confirm always** (Revision 2 item 2) stands.

Still open before implementation: the sending domain; the exact Pages project name; the
re-review of Revisions 2–3; the different-provider review.

## Revision 4 (2026-12-11) — after the second review

The second same-family review found B1–B6 resolved and returned a narrow **BLOCK** on Revision 3
item 2 (link host) and on sending to anyone who cannot sign in. Changes:

- **Link host.** Revision 3 item 2 is withdrawn. `/i/*` is served by the account Worker, exactly
  like the existing unauthenticated `/s/*` share route (rate-limited, `no-store`). No Pages
  Function, no public preview API, no extra deployment unit. `ACCOUNT_INVITE_ORIGIN` defaults to
  `ACCOUNT_PUBLIC_ORIGIN`. The owner asked for "a Cloudflare address for now … or something
  similar"; the account Worker's own Cloudflare address is that. If a friendlier visible name is
  wanted before a domain exists, the comparison to make is a static redirect on the existing
  `hall-e` Pages project, not a new project. Decide the final link host together with the sending
  domain: every host change strands emails already sent unless the old host keeps serving `/i/*`
  for 7 days.
- **Token in logs.** Production enables Worker observability, so the token in the path may be
  recorded. Accepted on the same terms as `/s/*`: the invitation token grants nothing without a
  session holding the invited verified address. The earlier "move it to the fragment" mitigation
  is withdrawn (a fragment cannot reach a server-rendered page). The page answers invalid, expired,
  revoked and consumed tokens with one identical "esta invitación ya no sirve" page.
- **No email to people who cannot sign in.** While sign-in is roster-gated, the service sends only
  when the target address is already eligible to sign in; otherwise the invitation is created and
  the owner is told "creada, no enviada: esta persona aún no tiene acceso". `ACCOUNT_INVITE_EMAIL`
  stays off outside the owner's own addresses until an enrolment decision and a sending domain
  exist.
- **Display name.** Stored in its own table created with `CREATE TABLE IF NOT EXISTS` and added to
  the account-deletion list; a set-name route; exposed in the invitation email and page only.
  Validation also rejects bidirectional and zero-width characters. The email `From` display name is
  always the product, never the inviter. Project names get the same URL filter (they reach the
  subject).
- **Legal template and footer** now promise only what this release does; the suppression link is a
  listed follow-up, not a footer promise.

## First release (consolidated) — the normative scope

Server (account Worker, D1), in this order:

1. Bounds on `createInvitation` for all callers: lifetime ≤ 7 days; for the email flow role
   `member`, scope `from_join`, no approval. Index on `target_email`. A new invitation to the same
   address replaces the previous live one.
2. Purge of invitations 30 days after they are consumed, revoked or expired; account deletion also
   removes invitations addressed to the deleted account's emails.
3. Routes: list a project's invitations; revoke; resend (rotates the token, which invalidates the
   earlier link); `invitations/pending` for the session's verified emails; accept by id for those.
   The create response keeps returning the token.
4. `GET /i/{token}`: static, script-free page — inviter (name if set, always the address), project
   name, masked invited address, "Abrir la app" (`halle://invite?t=…`) and the download for the
   platform. One identical page for every dead token.
5. Display name: table, set route, validation.
6. Email builder (HTML + text, Spanish first) behind `ACCOUNT_INVITE_EMAIL`, through Resend, sent
   only to addresses already eligible to sign in; per-inviter, per-target and global daily caps.

Clients:

7. Mac: `halle://invite` opens a confirm card; invite sheet (emails → send; asks "Tu nombre" once);
   pending card; list with Reenviar / Quitar.
8. Android: App Link filter for `/i/*` on the account host (new store build) and the same surfaces.

**Joining always takes one press of "Unirme" inside the app.**

Not in this release: any enrolment change, auto-accept, install referrer, deferred-link vendor, web
session, universal links, Windows, a second Pages project, free text in the email, a suppression
link, bounce/complaint automation, English email.

Before any invitation is sent to a person outside the owner's own addresses: a sending domain, an
enrolment decision (its own ADR, with ADR 0010), a lawyer's review of the legal template, the
`PRIVACY.md` update, and the different-provider review.

Rollback: `ACCOUNT_INVITE_EMAIL` off → nothing is sent and creation behaves as today;
`ACCOUNT_SHARED_PROJECTS` off → the whole feature is hidden. No user loses access to their own
data in either case, because nobody is admitted by this ADR.

## Review record

- 2026-12-11: same-family (Claude `architecture-reviewer`) review of the draft — **BLOCK**.
  Blocking: the enrolment rule sat at the wrong layer and could not admit an invitee; it was
  transitive and unbounded; lock-out stranded the invitee's own data; the inviter name has no
  server source; list/revoke/resend routes were missing; auto-accept allowed a forced join.
  Revision 2 answers each.
- 2026-12-11: second same-family review, of revision 3 — B1–B6 resolved; **BLOCK**, narrowly, on
  the Pages-hosted link and preview API, on emailing people who cannot sign in, on stale
  contradictory text, and on legal-template promises the release did not keep. Revision 4 answers
  each. Revision 4 has **not** been re-reviewed.
- Different-provider review (`AGENTS.md`): **owed**.
