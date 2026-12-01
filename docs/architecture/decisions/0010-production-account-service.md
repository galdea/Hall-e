# 0010 — Production account service

Date: 2026-12-01. Status: **Proposed.** An independent cross-provider review is due before anything is deployed. This ADR authorises no deployment, no account change and no spending; `docs/ci-policy.md` and `docs/release-verification-policy.md` continue to govern that.

Base: `main` at `eb517fb`.

## Context

ADR 0009 routes the phone's transcriptions to the Mac through the account service. That service exists only as staging. Before the first real recording of a real meeting goes through it, a production instance has to exist, with a real email sender, a real Google client, provider keys, a spending ceiling, monitoring and a privacy notice that matches what it does. The owner is the only intended user for now.

## Verified facts

- **Staging exists and is isolated.** `coordinator/wrangler.account.staging.jsonc` deploys `halle-account-staging` on `workers.dev` with D1 `halle-account-staging`, private R2 `halle-account-audio-staging`, a `ACCOUNT_MAILER` service binding to `halle-account-staging-mail`, a 15-minute cron, `observability.enabled: false`, `preview_urls: false`, `ACCOUNT_DELETION_ENABLED: "yes"` and `ACCOUNT_STAGING_TESTER_EMAILS` holding two synthetic addresses. The mailbox Worker has its own config and schema (`coordinator/staging/mailbox.sql`, `coordinator/staging/README.md`).
- **There is no production config file, no custom domain and no production D1 or R2 bucket in the repository.** `coordinator/wrangler.account.local.jsonc` is local-only.
- **The entry point and its expected configuration are documented** in `docs/agenda-privada.md`: `ACCOUNT_DB`, `ACCOUNT_AUDIO`, `ACCOUNT_AUTH_SECRET`, `ACCOUNT_MAILER` or `ACCOUNT_RESEND_KEY` + `ACCOUNT_MAIL_FROM`, `ACCOUNT_GOOGLE_CLIENT_ID`, `ACCOUNT_GOOGLE_CLIENT_SECRET`, `ACCOUNT_PUBLIC_ORIGIN`, `ACCOUNT_ENABLE_TRANSCRIPTION`, `ACCOUNT_DEEPGRAM_KEY`, `ACCOUNT_SPEECHMATICS_KEY`, `ACCOUNT_SPEECHMATICS_REGION`, `ACCOUNT_SPEECHMATICS_TRAINING_OPT_OUT`. The registered Google redirect must be `ACCOUNT_PUBLIC_ORIGIN` + `/account/v1/auth/browser/callback`. Clients are pointed at an origin with `HALLE_ACCOUNT_ORIGIN` at packaging time; a user-entered origin wins.
- **Mail has two code paths** (`coordinator/src/account-auth.mjs:183-192`): a service binding `ACCOUNT_MAILER`, or Resend via `ACCOUNT_RESEND_KEY` with `ACCOUNT_MAIL_FROM`. Codes expire after ten minutes and allow five attempts.
- **The production entry point is `coordinator/src/account-worker.mjs`.** Staging does not replace it: `account-staging-worker.mjs` wraps that same default export and only adds the synthetic-tone processor and an extra cron trigger. The admission gate is in shared code — `stagingTesters(env)` in `coordinator/src/account-auth.mjs:28`, read both when a session is resolved (`:83`) and when a code or Google identity is accepted (`:203`) — so an allow-list set on a production Worker behaves identically, and removing an address cuts off its sessions on the next request. An undefined variable means open enrolment; a defined but empty one admits nobody.
- **The only limits today are on authentication** (`account_auth_limits`, `coordinator/account-auth.sql:33`): 30 challenges per IP and 5 per email address per window (`account-auth.mjs:231-234`). There is **no per-user quota and no spending cap anywhere on the server**. Uploads are bounded per object: parts up to 8 MiB, audio up to 256 MiB (`coordinator/src/account-recording.mjs:5`), transcripts to 512 KiB inline and 8 MiB stored (ADR 0007).
- **The Mac has a spend guard the service lacks:** `CloudTranscriptionSpendLedger.authorize` refuses a job whose projected month exceeds `AppPreferences.cloudTranscriptionMonthlyLimitUSD` (`Sources/HallE/Transcription/DeepgramSpendLedger.swift:58`), and the UI calls it an estimate, not a provider balance (`Sources/HallE/Settings/TranscriptionSettingsView.swift:221`).
- **The cron processes at most one job per invocation** and skips up to 16 unconfigured jobs (`docs/agenda-privada.md`); staging runs it every 15 minutes.
- **Measured in staging on 2026-11-22:** 32 parts of 8 MiB in 74 s, `complete` in 27.8 s, its repetition in 0.3 s, audio removed 5 s after deleting the meeting (`coordinator/scripts/account-staging-limit-measure.mjs`).
- **Owner cost ledger (owner-supplied, not re-derived here):** Speechmatics 0.129 USD per hour of audio, about 2 USD per month at the owner's volume; about 58 MB of audio per recorded hour; about 10 GB per year in R2; Workers paid plan 5 USD per month if not already held.
- **Policy in force:** paid Actions overage is 0 USD with Stop usage enabled; no budget increase, paid service or subscription change is authorised (`docs/ci-policy.md`).

## Assumptions

- Phase 1 has exactly one real user, the owner, and the allow-list stays closed.
- The owner's volume stays near the ledger figure (derived: about 15.5 hours of audio per month at 0.129 USD/h for 2 USD; derived figure, not measured).
- Transcripts, not audio, are the asset to protect (ADR 0009, owner decision 1).
- Cloudflare remains the platform; the service is small enough that no queue or second runtime is justified.

## Unknowns (do not invent)

- UNKNOWN: whether the Cloudflare account already has the Workers paid plan, and which plan D1 and R2 are billed under.
- UNKNOWN: preferred transcription provider and processing region for the service.
- UNKNOWN: whether a custom domain is wanted or `workers.dev` is acceptable for phase 1.
- UNKNOWN: whether anyone other than the owner will ever sign in; if yes, terms, support and deletion requests change.
- UNKNOWN: the owner's email sender preference and whether a domain is available to authenticate.
- UNKNOWN: the exact current D1 Time Travel retention and R2 free-tier allowance on the owner's plan; both must be read from the vendor page at provisioning time.

## Options

| Option | Summary | Assessment |
| --- | --- | --- |
| A. Do nothing; stay on staging | Keep using synthetic testers; the phone's real recordings never leave the device through the service | Zero cost and zero exposure, but ADR 0009 delivers nothing: no real transcription ever reaches the Mac through the chosen route |
| B. Promote staging in place | Flip the staging Worker to real senders, real keys and the owner's address | Cheapest path, but it destroys the only safe test environment and mixes synthetic and real data in one D1 and one bucket |
| C. Separate production instance, staging retained | New Worker name, new D1, new private R2 bucket, own config file and secrets; staging keeps its fixtures | More setup, one more deploy target; keeps a place to test and keeps real data out of fixtures |
| D. Managed backend elsewhere | Move identity and storage to a third-party backend | Rejected: a second vendor, a second data processor in the privacy notice and a migration, for a single-user service that already works |

## Decision

**Option C**, rolled out in phases, with the owner as the only deployer.

### What must exist before the first real user

**Identity and origin.** A production Worker `halle-account` with its own `coordinator/wrangler.account.production.jsonc`: `workers_dev` or a custom domain (UNKNOWN which; the choice fixes `ACCOUNT_PUBLIC_ORIGIN` and the Google redirect), `preview_urls: false`, `observability.enabled: true` (staging has it off), its own D1 `halle-account` and private R2 `halle-account-audio`, and a cron. All `coordinator/account-*.sql` files applied in alphabetical order to the new D1, including ADR 0009's.

**Email.** Codes are the fallback sign-in path, so one sender must exist. Each needs a domain with SPF, DKIM and DMARC and an `ACCOUNT_MAIL_FROM` on it. Prices read from the vendors' own pages on 2026-12-01; re-check them at provisioning, because a page can change between this ADR and the deploy.

| Sender | Fit | Cost as published on 2026-12-01 |
| --- | --- | --- |
| Cloudflare Email Sending (Beta) | Reuses the platform; a service binding like staging's `ACCOUNT_MAILER` | Available on Free and Paid plans; sends to *verified destination addresses* are free on both, and sending to any other recipient requires the Workers Paid plan (5 USD per month). For a phase-1 allow-list of one verified address, this can be 0 USD beyond the plan. Beta status is the risk |
| Resend | Already supported by `ACCOUNT_RESEND_KEY`, no new code | Free: 0 USD for 3,000 emails per month; Pro: 20 USD for 50,000 |
| Amazon SES | Most mature, most setup | 0.10 USD per 1,000 outbound emails à la carte, plus higher tiers (Essentials 0.16, Pro 0.22); new accounts get free-tier credits |

At phase-1 volume — a handful of sign-in codes a month — all three are effectively 0 USD, so the choice turns on operability, not price. The staging mailbox Worker is not deployed to production.

**Google.** A Google Cloud project with an OAuth **web** client (not the Mac's installed client), scopes `openid email` only, the consent screen published for external users, and the single authorised redirect `ACCOUNT_PUBLIC_ORIGIN/account/v1/auth/browser/callback`. Client id and secret become Worker secrets.

**Secrets.** `ACCOUNT_AUTH_SECRET` (fresh, not the staging one), `ACCOUNT_GOOGLE_CLIENT_ID`, `ACCOUNT_GOOGLE_CLIENT_SECRET`, the mail key if Resend or SES is chosen, and the provider key for whichever transcription service is selected. Each is set by the owner with `wrangler secret put <NAME> --config coordinator/wrangler.account.production.jsonc`. **No secret is ever pasted into a chat, a file in the repository or a commit**; an agent never runs these commands.

**Spending cap and quotas (new code).** The server has none today, so production adds:

- A per-user monthly ledger `account_spend(user_id, month, estimated_cents, committed_cents)` in a new re-runnable SQL file, written in the same batch that claims a job, mirroring the Mac's ledger shape.
- **How the estimate is computed, since `account_recordings` stores `size` but no duration** (`coordinator/account-recording.sql`): projected minutes come from the stored byte count and the phone's encoder rate — about 58 MB per hour of AAC in the owner's ledger, so roughly 16 kB per second — multiplied by the provider's published per-hour price. That is an estimate and is labelled as one, exactly as the Mac's guard is (`TranscriptionSettingsView.swift:221`). When the provider returns the job, its reported duration replaces the estimate in `committed_cents`, so the month's figure converges on what will actually be billed. The provider's own dashboard, not this ledger, remains the authority on money.
- Two ceilings as Worker variables: `ACCOUNT_MONTHLY_BUDGET_USD` for the service and `ACCOUNT_USER_MONTHLY_MINUTES` per user. A job whose projected cost would cross either ceiling is **held**, not failed, reusing the hold the processor already performs for an unconfigured provider: the row stays `queued`, gets `detail='quota_hold'` and has `next_at` pushed forward — to the start of the next month rather than a minute (`coordinator/src/account-recording.mjs:638-641`). No client needs to change, because `queued` is a status they already display, and nothing is lost. The statuses in use are `uploading`, `queued`, `submitting`, `processing`, `completed`, `review`, `failed` and `disposing`; there is no `pending`.
- Abuse bounds beyond the existing auth limits: recordings started per user per day, bytes uploaded per user per day, and a cap on concurrent unfinished uploads. Values are set when the owner's real volume is known; the ledger is what makes them measurable.

**Monitoring and alerts.** Workers observability on, with the existing rule that logs carry no personal data (errors are reduced to a class; the deletion audit line is a six-byte hash). Cloudflare notification on Worker error rate and on cron failure, to the owner's address. A daily check of recordings stuck in `queued`, `submitting`, `processing` or `review`, and of rows held for the budget.

**Backups.** D1 Time Travel covers the rows (retention UNKNOWN; read it at provisioning). R2 has no equivalent, so objects are not point-in-time recoverable. With ADR 0009, the durable copy of a transcript is the Mac library, and audio is explicitly not an asset to protect; the one gap is a transcript over 512 KiB that lives only in R2 before the Mac imports it. The operational answer is that the Mac import is the backup, and it must run before the owner deletes anything in the cloud.

**Privacy and store disclosures.** The privacy notice must state: audio is uploaded only after explicit consent per recording; the processor is the chosen provider with its region and its own retention; transcripts are stored by the service and copied permanently into the Mac library; audio is never deleted automatically; account deletion removes service-side rows and objects but not the Mac library copies. Play data safety has to match: audio and text collected, transferred to a processor, deletion available in the app. The Spanish copy already in the clients is the source of wording.

### Cost estimate (every figure an estimate, unverified unless marked)

| Item | Estimate | Basis |
| --- | --- | --- |
| Transcription | about 2 USD per month | Owner's ledger at 0.129 USD per audio hour; derived volume about 15.5 h per month |
| R2 storage | about 0 USD in year one at about 10 GB | Owner's ledger. The figure is cumulative and grows about 10 GB every year, because nothing deletes audio automatically (ADR 0009); the free allowance is UNKNOWN and must be read at provisioning, and the year the total crosses it is the year this line stops being 0 |
| Workers paid plan | 5 USD per month, or 0 if already held | Owner's ledger; UNKNOWN whether already held |
| D1 | expected within the included allowance at single-user volume | Not measured |
| Email sender | about 0 USD at phase-1 volume | Vendor pages read 2026-12-01: Resend free to 3,000 emails per month; SES 0.10 USD per 1,000; Cloudflare Email Sending free to verified destinations. Re-check at provisioning |
| Domain | UNKNOWN | Only if a custom domain is chosen |

Order of magnitude for phase 1: a few US dollars per month, dominated by the Workers plan and transcription. This does not authorise any of it.

### Phased rollout

1. **Phase 0 — parity on staging.** ADR 0009 and the quota code pass the existing suites and the workerd smoke; the limit measurement is repeated. **Staging cannot prove the provider path:** its wrapper replaces `scheduled` and forces `ACCOUNT_ENABLE_TRANSCRIPTION: "no"`, answering the tone fixture locally (`coordinator/src/account-staging-worker.mjs`), so no real provider has ever run against this service. `docs/agenda-privada.md` already lists that as outstanding.
2. **Phase 1a — one synthetic recording through the real provider in production.** Before any real meeting audio: upload synthetic audio, let the production cron submit it to the configured provider, confirm the text, the region, the training opt-out, the spend ledger entry and the delivery into the Mac library, then delete it.
3. **Phase 1b — production, owner only.** Deploy with the allow-list set to the owner's real address. The allow-list is the existing `ACCOUNT_STAGING_TESTER_EMAILS` variable, which gates code delivery, Google identity creation and session resolution in shared code regardless of environment (`account-auth.mjs:28`, `:83`, `:203`); its name is misleading in production and renaming it is a follow-up, not a blocker. Real meeting, real audio, real provider, end to end to the Mac library. `ACCOUNT_DELETION_ENABLED` stays `yes`.
4. **Phase 2 — steady state.** Run for a measured period: cost per month against the ledger, held jobs, failures, sync lag. Only then consider widening the allow-list, which turns every UNKNOWN about other users into a question that must be answered first.

### Who deploys

The owner, from their own machine, authenticated with Wrangler. Agents prepare configuration files and code and never deploy, never set secrets, never change billing and never raise a budget.

## Rationale

B is the cheapest path and the wrong one: staging is the only place where a change can be exercised with synthetic identities and the tone fixture, and merging real recordings into that D1 and bucket would end both the fixture path and any honest test of deletion. D is a second vendor and a second data processor for a service with one user. A costs nothing and delivers nothing, since the route the owner chose terminates in a service that does not exist. C keeps the complexity budget honest: the same code, the same schema files and one more set of bindings, with the parts that genuinely do not exist yet — a spend ceiling, per-user quotas, monitoring and disclosures — written once rather than retrofitted after the first bill. Promoting to production is also the moment the service stops being a prototype in the privacy sense, so the disclosure work belongs in the same decision as the deploy.

## Migration

1. Create the production D1 and private R2 bucket, and commit `coordinator/wrangler.account.production.jsonc` with `main: src/account-worker.mjs`, `preview_urls: false` and `observability.enabled: true`.
2. Apply every `coordinator/account-*.sql` file in alphabetical order to the new D1, including ADR 0009's and the spend ledger. Nothing is copied from staging: production starts empty, so there is no data migration and no synthetic row to clean up.
3. The owner sets each secret with `wrangler secret put --config coordinator/wrangler.account.production.jsonc`, then the non-secret variables, with the allow-list holding only their own address.
4. Deploy, then sign in from the Mac and the phone against the new origin (`HALLE_ACCOUNT_ORIGIN` at packaging, or entered by hand) and run one real recording end to end into the Mac library.
5. Leave staging exactly as it is. It keeps its fixture, its synthetic testers and its own secrets.

## Rollback

Rollback is a redeploy of the previous Worker version. No step is destructive, no migration drops a column or a table, and production starts from an empty database, so a rollback never has to restore data. If the service has to be withdrawn, the owner disables the Worker and keeps D1 and R2, exactly as `docs/agenda-privada.md` already describes for staging; the clients fall back to the local agenda and library, and transcripts already imported under ADR 0009 stay in the Mac library.

## Checklist of inputs only the owner can provide

Secrets are never requested in chat. For each item, the owner either sets it with `wrangler secret put` or states a non-secret value that can be committed as a variable.

| # | Input | How it is provided |
| --- | --- | --- |
| 1 | Cloudflare plan confirmation (Workers paid or not) and the account to use | Stated; account id goes in the config file |
| 2 | Origin choice: `workers.dev` or a custom domain, with DNS | Stated; becomes `ACCOUNT_PUBLIC_ORIGIN` |
| 3 | Google Cloud project, OAuth web client, consent screen, authorised redirect | Client id and secret via `wrangler secret put` |
| 4 | Email sender choice and account, sending domain with SPF/DKIM/DMARC | `ACCOUNT_MAIL_FROM` as a variable; API key via `wrangler secret put` |
| 5 | Transcription provider, region, and training opt-out confirmation | Region and opt-out as variables; key via `wrangler secret put` |
| 6 | `ACCOUNT_AUTH_SECRET` for production | Generated by the owner, `wrangler secret put` |
| 7 | Allow-listed email addresses for phase 1 | Stated; variable |
| 8 | Monthly budget and per-user minutes | Stated; variables |
| 9 | Approval of the privacy notice text and the Play data-safety update | Stated |
| 10 | Whether anyone besides the owner may ever sign in | Stated; closes an UNKNOWN |

## Consequences

- A second deploy target, a second D1 and a second bucket to keep in step with staging; schema files are shared, so drift shows up as a failed apply rather than silently.
- Real audio and real transcripts exist on infrastructure the owner operates, with a named processor. That is a privacy-notice obligation, not only a technical one.
- The service gains its first spending ceiling. A held job is a visible, recoverable state rather than an unexpected bill.
- Observability on in production means logs exist; the no-personal-data rule in the Worker becomes load-bearing.

## Security

- Production secrets are distinct from staging's; `ACCOUNT_AUTH_SECRET` is not reused, so a staging leak cannot mint production sessions.
- The allow-list is the admission control for phase 1; removing every address cuts off agenda access on the next request, which is the existing behaviour.
- The Google client is web-only with `openid email`; no calendar scope is requested, and signing in grants no access to an external calendar.
- Rate limits stay on the auth path, and the new quotas bound the expensive paths. Upload bounds are unchanged.
- The deletion endpoint remains behind `ACCOUNT_DELETION_ENABLED` and a typed confirmation (ADR 0007).

## Operations

Cron every 15 minutes, one job per invocation, as in staging; raise it only against measurement. Weekly: check held jobs, the spend ledger against the provider's own dashboard, and any stuck recordings. The provider dashboard is the authority on money; the ledger is an estimate, exactly as the Mac's UI says of its own guard.

## Reconsideration triggers

- A second real user, which changes support, terms, deletion requests and the allow-list model.
- Monthly cost exceeding the ledger estimate by a wide margin, or a held job that the owner considers a failure rather than a safeguard.
- A provider change, a region requirement, or a processor that cannot be disclosed.
- A sustained volume that makes one cron job per invocation too slow, which would reopen Cloudflare Queues (already evaluated in `docs/agenda-privada.md`).
- Any requirement for point-in-time recovery of R2 objects, which this decision does not provide.

## References

Pricing pages read on 2026-12-01, to be re-checked at provisioning: [Resend pricing](https://resend.com/pricing) · [Amazon SES pricing](https://aws.amazon.com/ses/pricing/) · [Cloudflare Email Routing and Email Sending](https://developers.cloudflare.com/email-routing/)

## Open owner decisions found while writing this

1. Custom domain or `workers.dev` for production.
2. Email sender choice, and whether a sending domain is available.
3. Transcription provider and region for the service, and the training opt-out confirmation.
4. Monthly budget ceiling and per-user minute quota values.
5. Whether the Workers paid plan is already held.
6. Whether anyone other than the owner may ever sign in.
7. Whether to rename `ACCOUNT_STAGING_TESTER_EMAILS` before production or keep the misleading name.
