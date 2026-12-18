# 0010 — Production account service

Date: 2026-12-01. Status: **Proposed - owner decisions recorded 2026-12-02; different-provider review still owed.** Revised 2026-12-01 after an independent architecture review (verdict *accept-with-conditions*). That review came from the same model family as the author, so it **does not discharge** the `AGENTS.md` independent cross-provider review gate, which is still owed on this revised text. Revised on 2026-12-02 to follow the owner's ADR 0009 decisions (7-day cloud-audio retention, every phone recording uploaded, recording deletion); **none of this ADR's own open decisions has been answered yet**, and they stay at their recommended defaults (see *Open owner decisions*). This ADR authorises no deployment, no account change and no spending; `docs/ci-policy.md` and `docs/release-verification-policy.md` continue to govern that.

Base: `main` at `eb517fb`.

### Owner decisions of 2026-12-02 that change this ADR (made in ADR 0009)

- **Cloud audio is deleted 7 days after the Mac confirms delivery** (`delivered_at`), replacing the 30 days previously recommended. The privacy notice and the R2 cost line below follow it.
- **Every phone recording is uploaded and transcribed**, through ad hoc meetings for captures without a calendar event. Transcription volume is therefore the owner's whole phone recording volume; the derived 15.5 h/month figure below is to be re-measured in phase 2, and the per-recording consent wording of the privacy notice depends on ADR 0009 open decision 8.
- **Recordings and meetings can be deleted everywhere** (ADR 0009 section 10), including jobs already submitted to a provider; any charge already incurred stays in the spend ledger.
- The code items of this ADR are cut into ADR 0009's slices **S4a** (admission, provider list, `ACCOUNT_RELAXED_LIMITS`, and `wrangler.account.production.jsonc` committed but not deployed) and **S4b** (spend ledger). Neither slice deploys anything.

## Context

ADR 0009 routes the phone's transcriptions to the Mac through the account service. That service exists only as staging. Before the first real recording of a real meeting goes through it, a production instance has to exist, with admission control that fails closed, an operator-chosen provider, a spending ceiling that cannot be bypassed by a missing variable, monitoring and a privacy notice that matches what it does. The owner is the only intended user for now.

## Verified facts

- **Staging exists and is isolated.** `coordinator/wrangler.account.staging.jsonc` deploys `halle-account-staging` on `workers.dev` with D1 `halle-account-staging`, private R2 `halle-account-audio-staging`, an `ACCOUNT_MAILER` service binding to `halle-account-staging-mail`, a 15-minute cron, `observability.enabled: false`, `preview_urls: false`, `ACCOUNT_DELETION_ENABLED: "yes"` and `ACCOUNT_STAGING_TESTER_EMAILS` holding two synthetic addresses.
- **There is no production config file, no custom domain and no production D1 or R2 bucket in the repository.** `coordinator/wrangler.account.local.jsonc` is local-only.
- **The entry point and its expected configuration are documented** in `docs/agenda-privada.md`: `ACCOUNT_DB`, `ACCOUNT_AUDIO`, `ACCOUNT_AUTH_SECRET`, `ACCOUNT_MAILER` or `ACCOUNT_RESEND_KEY` + `ACCOUNT_MAIL_FROM`, `ACCOUNT_GOOGLE_CLIENT_ID`, `ACCOUNT_GOOGLE_CLIENT_SECRET`, `ACCOUNT_PUBLIC_ORIGIN`, `ACCOUNT_ENABLE_TRANSCRIPTION`, `ACCOUNT_DEEPGRAM_KEY`, `ACCOUNT_SPEECHMATICS_KEY`, `ACCOUNT_SPEECHMATICS_REGION`, `ACCOUNT_SPEECHMATICS_TRAINING_OPT_OUT`. The registered Google redirect must be `ACCOUNT_PUBLIC_ORIGIN` + `/account/v1/auth/browser/callback`.
- **The admission gate is shared code and it fails open.** `stagingTesters(env)` returns `null` when `ACCOUNT_STAGING_TESTER_EMAILS` is `undefined`, and the comment says so: "Omission keeps the ordinary account service open" (`coordinator/src/account-auth.mjs:27-32`). It is read when a session is resolved (`:83`, `:203`) and when a code or Google identity is accepted. A **defined but empty** roster admits nobody, and that is also the only state in which the Google path stops before Google is involved (`testers?.length === 0` → `403 tester_required`, `:226`). Production would therefore serve anyone who completes sign-in if the variable were missing or mistyped at deploy.
- **An email-code sign-in cannot reach an account created by Google without an explicit link.** `establishSession` looks up `account_emails` for a new identity and rejects with `409 link_required` when the address already belongs to another `user_id` and no link session was supplied (`account-auth.mjs:105-106`); a Google sign-in inserts the address into `account_emails` (`:119`). A link requires an existing authenticated session (`:224-225`). So "Google only, add email later" does not recover the *existing* account: if the Google identity is lost, the email path returns `409`, and the remedies are operator surgery on `account_identities` / `account_emails` in production D1, or a fresh account under another allow-listed address, which starts empty and loses any transcript not yet delivered to the Mac.
- **`sendCode` rejects with `503 mail_unavailable`** when neither `ACCOUNT_MAILER` nor `ACCOUNT_RESEND_KEY` + `ACCOUNT_MAIL_FROM` is configured (`account-auth.mjs:183-192`). Google sign-in works independently of the mailer. Codes expire after ten minutes and allow five attempts.
- **The client, not the operator, chooses the provider and region.** The upload manifest is rejected unless `spec.provider` is `"deepgram"` with an empty region or `"speechmatics"` with `eu1`/`us1` (`account-recording.mjs:130-143`), and that value is stored on the row and used by the processor. There is no server-side allowed-provider setting.
- **`account_recordings` stores `size` but no duration** (`coordinator/account-recording.sql`), so nothing on the server knows how long a recording is until the provider answers.
- **The job claim is a conditional `UPDATE` whose effect is read from `meta.changes`** (`account-recording.mjs:645-655`), and the established way to write a dependent row in the same batch is `INSERT … SELECT … WHERE blob_id=? AND claim=?`, as `account_recording_transcripts` does (`:671-680`). A D1 batch does not make a later statement conditional on an earlier one; the condition has to be in the statement.
- **A submission whose network call fails becomes `review` / `submission_uncertain`** precisely because a POST may have been accepted and paid (`:661-665`). A poll failure becomes `processing` / `poll_retry`.
- **The only limits today are on authentication** (`account_auth_limits`, `coordinator/account-auth.sql:33`): 30 challenges per IP and 5 per email address per window. There is **no per-user quota and no spending cap anywhere on the server**. Uploads are bounded per object: parts up to 8 MiB, audio up to 256 MiB, transcripts to 512 KiB inline and 8 MiB stored.
- **The Mac has a spend guard the service lacks:** `CloudTranscriptionSpendLedger.authorize` refuses a job whose projected month exceeds `AppPreferences.cloudTranscriptionMonthlyLimitUSD` (`Sources/HallE/Transcription/DeepgramSpendLedger.swift:58-76`), records `rateUSDPerHour` and `rateObservedAt` per entry, and the UI calls it an estimate, not a provider balance (`TranscriptionSettingsView.swift:221`).
- **In-repo provider rates.** Deepgram: USD 0.0058/minute Nova-3 multilingual + USD 0.0020/minute diarization = **USD 0.0078/minute, about 0.468 USD per audio hour**, observed 2026-08-09 (ADR 0001). Speechmatics: **USD 0.129 per hour**, observed 2026-09-01 (ADR 0005). Both are in-repo observations to be re-checked at provisioning; Deepgram is roughly 3.6× Speechmatics per hour, which is why the provider choice is a budget input and not a detail.
- **Speechmatics retains Batch jobs for up to seven days** (ADR 0005, observed 2026-09-01). Deepgram's retention is not recorded anywhere in this repository.
- **Deepgram requests are sent `mip_opt_out`** (`account-recording.mjs:500`); Speechmatics readiness requires a region and an opt-out flag (`:339-347`). There is **no provider-side deletion of a finished job**: the only `DELETE` calls in `account-recording.mjs` are to R2 and D1.
- **The cron processes at most one job per invocation** and skips up to 16 unconfigured jobs (`docs/agenda-privada.md`); staging runs it every 15 minutes.
- **Staging cannot exercise the provider path.** `account-staging-worker.mjs` wraps the production default export, replaces `scheduled` and forces `ACCOUNT_ENABLE_TRANSCRIPTION: "no"`, answering the tone fixture locally. **No real provider has ever run against this service.**
- **Measured in staging on 2026-11-22:** 32 parts of 8 MiB in 74 s, `complete` in 27.8 s, its repetition in 0.3 s, audio removed 5 s after deleting the meeting (`coordinator/scripts/account-staging-limit-measure.mjs`).
- **Owner cost ledger (owner-supplied, not re-derived here):** Speechmatics 0.129 USD per audio hour, about 2 USD per month at the owner's volume; about 58 MB of audio per recorded hour; about 10 GB per year in R2; Workers paid plan 5 USD per month if not already held.
- **Policy in force:** paid Actions overage is 0 USD with Stop usage enabled; no budget increase, paid service or subscription change is authorised (`docs/ci-policy.md`).

## Assumptions

- Phase 1 has exactly one real user, the owner, and the allow-list stays closed.
- The owner's volume stays near the ledger figure (derived: about 15.5 hours of audio per month at 0.129 USD/h for 2 USD; derived, not measured). At Deepgram's rate the same volume is about 7.3 USD per month. Since 2026-12-02 every phone recording is uploaded, so this figure must cover the owner's whole phone recording volume; whether it does is UNKNOWN until phase 2 measures it.
- Transcripts, not audio, are the asset to protect (ADR 0009, owner decision 1).
- Cloudflare remains the platform; the service is small enough that no queue or second runtime is justified.

## Unknowns (do not invent)

- UNKNOWN: whether the Cloudflare account already has the Workers paid plan, and which plan D1 and R2 are billed under.
- UNKNOWN: preferred transcription provider and processing region for the service.
- UNKNOWN: whether a custom domain is wanted or `workers.dev` is acceptable for phase 1.
- UNKNOWN: whether anyone other than the owner will ever sign in; if yes, terms, support and deletion requests change.
- UNKNOWN: the owner's email sender preference and whether a domain is available to authenticate.
- UNKNOWN: the exact current D1 Time Travel retention and R2 free-tier allowance on the owner's plan.
- UNKNOWN: **how long each provider retains audio and transcripts of a finished job, and whether its API supports deleting one.** Speechmatics' seven-day Batch retention is recorded in ADR 0005 and must be re-read; Deepgram's is not recorded anywhere here. No figure is asserted. Both must be read from the providers' current terms before phase 1b, because the answer goes in the privacy notice.
- UNKNOWN: **whether Google requires an OAuth consent screen for `openid email` to be published for external users, or whether it may stay in testing with the owner as the sole test user.** Not verified here; publishing requirements and test-user token lifetimes change. Must be read from Google's current documentation before the client is configured.
- UNKNOWN: what Cloudflare's platform-level invocation logs record for a request beyond the Worker's own log lines (see Monitoring).

## Options

| Option | Summary | Assessment |
| --- | --- | --- |
| A. Do nothing; stay on staging | Keep synthetic testers; the phone's real recordings never leave the device through the service | Zero cost and zero exposure, but ADR 0009 delivers nothing |
| B. Promote staging in place | Flip the staging Worker to real senders, real keys and the owner's address | Cheapest path, but it destroys the only safe test environment and mixes synthetic and real data in one D1 and one bucket |
| C. Separate production instance, staging retained | New Worker name, new D1, new private R2 bucket, own config file and secrets; staging keeps its fixtures | More setup, one more deploy target; keeps a place to test and keeps real data out of fixtures |
| D. Managed backend elsewhere | Move identity and storage to a third-party backend | Rejected: a second vendor, a second data processor in the privacy notice and a migration, for a single-user service that already works |

## Decision

**Option C**, rolled out in phases, with the owner as the only deployer.

### Preconditions that fail closed (not follow-ups)

The service spends money and holds other people's recorded voices. Three settings therefore fail closed, with **one polarity for all three: closed unless a configuration explicitly opens them.** The previous draft gated only the roster, and only when a *second* variable was present, so a dropped variable still meant open enrolment — which is the failure the finding was about.

The permissive behaviour is kept where it is wanted by a single explicit flag, `ACCOUNT_RELAXED_LIMITS: "yes"`, added to `wrangler.account.local.jsonc`, `wrangler.account.staging.jsonc` and the test harness, and **absent from the production config**. Dropping a variable anywhere then fails closed; dropping the flag only makes a development environment stricter.

1. **Admission.** The allow-list is renamed to `ACCOUNT_ALLOWED_EMAILS` **in the same change**, with `ACCOUNT_STAGING_TESTER_EMAILS` accepted as a legacy alias so staging and existing local configs keep working unchanged. An **undefined or unparsable roster is a `503 roster_unconfigured` on every authenticated and sign-in route** unless `ACCOUNT_RELAXED_LIMITS` is set, in which case the current open default stands. Staging defines its roster already, so its behaviour does not change either way.
2. **Spending.** An undefined, unparsable or non-positive `ACCOUNT_MONTHLY_BUDGET_USD` **holds every job** (`quota_hold`) rather than meaning unlimited, again unless `ACCOUNT_RELAXED_LIMITS` is set — which is what keeps staging's tone fixture and the local harness running without a budget. A missing budget in production is a configuration error that costs nothing, not one that costs an unknown amount.
3. **Provider.** A new `ACCOUNT_ALLOWED_PROVIDERS` names the providers the operator permits, as a comma-separated list with optional regions. An upload manifest naming anything else is rejected with `400 provider_not_allowed`, and an **undefined list rejects every upload** unless `ACCOUNT_RELAXED_LIMITS` is set — which is what keeps staging accepting its synthetic uploads, since staging never reaches a real provider anyway. Today the client picks the provider and the region freely, and the two providers differ by about 3.6× in price, so this is a budget control as much as a data-protection one.

A deployment check asserts all of it against the production configuration: an unlisted address is refused; the Worker with the roster removed refuses everyone; with the budget removed every job is held; with the provider list removed every upload is rejected; and `ACCOUNT_RELAXED_LIMITS` is **not** present.

### What must exist before the first real user

**Identity and origin.** A production Worker `halle-account` with its own `coordinator/wrangler.account.production.jsonc`: `workers_dev` or a custom domain (UNKNOWN which; the choice fixes `ACCOUNT_PUBLIC_ORIGIN` and the Google redirect), `preview_urls: false`, `observability.enabled: true`, its own D1 `halle-account` and private R2 `halle-account-audio`, a cron, and **no** `ACCOUNT_RELAXED_LIMITS`. All `coordinator/account-*.sql` files applied in alphabetical order to the new D1, including ADR 0009's and the spend ledger.

**Google.** A Google Cloud project with an OAuth **web** client (not the Mac's installed client), scopes `openid email` only, and the single authorised redirect `ACCOUNT_PUBLIC_ORIGIN/account/v1/auth/browser/callback`. Whether the consent screen must be published for external users or may stay in testing with the owner as the sole test user is UNKNOWN and must be read from Google's current documentation before the client is configured; the choice affects token lifetimes and therefore how often the owner re-authenticates. Client id and secret become Worker secrets.

**Email — required at phase 1, not deferred.** The reviewer proposed shipping Google-only and adding a mail sender when the fallback is actually needed. **That is rejected on the code.** `establishSession` rejects an email sign-in for an address Google already registered with `409 link_required` (`account-auth.mjs:105-106`), and linking needs a live session (`:224-225`). So a mailer added *after* the Google identity is lost does not help: the only remaining remedy is editing `account_identities` and `account_emails` in production D1 by hand. The cheap, in-design answer is to configure a sender at phase 1b and **link the email identity once while the Google session is alive**, after which both paths reach the same account. At an allow-list of one this is a handful of messages a month.

| Sender | Fit | Cost as published on 2026-12-01 |
| --- | --- | --- |
| Cloudflare Email Sending (Beta) | Reuses the platform; a service binding like staging's `ACCOUNT_MAILER` | Sends to *verified destination addresses* are free on Free and Paid plans; any other recipient requires the Workers Paid plan (5 USD/month). Whether that mode also removes the need for an authenticated sending domain is **UNKNOWN** and was not verified; if it does not, this option costs the same domain setup as the others. Beta status is the further risk |
| Resend | Already supported by `ACCOUNT_RESEND_KEY`, no new code | Free: 0 USD for 3,000 emails per month; Pro: 20 USD for 50,000 |
| Amazon SES | Most mature, most setup | 0.10 USD per 1,000 outbound emails à la carte; new accounts get free-tier credits |

Each needs a domain with SPF, DKIM and DMARC and an `ACCOUNT_MAIL_FROM` on it, except Cloudflare's verified-destination mode. Prices were read from the vendors' pages on 2026-12-01 and must be re-checked at provisioning. At phase-1 volume all three are effectively 0 USD, so the choice turns on operability. The staging mailbox Worker is not deployed to production.

**Secrets.** `ACCOUNT_AUTH_SECRET` (fresh, not the staging one), `ACCOUNT_GOOGLE_CLIENT_ID`, `ACCOUNT_GOOGLE_CLIENT_SECRET`, the mail key if Resend or SES is chosen, and the key for each allowed provider. Each is set by the owner with `wrangler secret put <NAME> --config coordinator/wrangler.account.production.jsonc`. **No secret is ever pasted into a chat, a file in the repository or a commit**; an agent never runs these commands.

**Spending ceiling (new code).**

- A per-user monthly ledger `account_spend(user_id, month, estimated_cents, committed_cents)` in a new re-runnable SQL file. `month` is **UTC** (`YYYY-MM` from the same clock the rest of the module uses), stated so a month boundary is never ambiguous.
- **Both providers are priced,** from the in-repo observations above: Deepgram 0.468 USD/h (ADR 0001, 2026-08-09), Speechmatics 0.129 USD/h (ADR 0005, 2026-09-01), each as a Worker variable so a rate change is a config change, each carrying its observation date exactly as the Mac ledger's `rateUSDPerHour` / `rateObservedAt` do.
- **Duration, not bytes.** The upload manifest gains a declared `durationMs`, validated for plausibility against `size` — rejected if the implied bitrate falls outside a stated band — because the byte-rate shortcut (about 58 MB/h, 16 kB/s) depends on the client's encoder and the Mac import slice may upload a different one. When `durationMs` is absent, as it is from any client predating this change, the server uses the **larger** of the byte estimate and a stated conservative ceiling. An estimate is labelled an estimate, exactly as the Mac's guard is.
- **Atomicity.** The budget test goes **inside the claim `UPDATE`'s `WHERE`** as a sub-select against the month row, and the ledger insert is a conditional `INSERT … SELECT … WHERE blob_id=? AND claim=?` in the same batch — the pattern `account_recording_transcripts` already uses. A D1 batch does not make a later statement conditional on an earlier one, so neither statement may assume the other succeeded. This applies to **`submitting` claims only**; a poll of an already-submitted job is already paid and must never be held.
- **A held job is `queued` with `detail='quota_hold'` and `next_at` at the start of the next UTC month**, reusing the hold the processor already performs for an unconfigured provider (`account-recording.mjs:638-641`). No client changes, because `queued` is a status they already display, and nothing is lost. The statuses in use are `uploading`, `queued`, `submitting`, `processing`, `completed`, `review`, `failed` and `disposing`.
- **A `review` / `submission_uncertain` job counts in `committed_cents` at its estimate**, because the POST may have been accepted and billed (`:661-665`). Discarding the recording does **not** release it: a discard removes the text, not a charge that may already have been made, so the estimate stays in that month's `committed_cents` and only falls out when the month rolls over. The ledger is allowed to over-count here; the provider's dashboard is the authority.
- **Releasing held jobs.** Raising `ACCOUNT_MONTHLY_BUDGET_USD` mid-month does not by itself free a job parked until the first. The release is an explicit operator step documented in the runbook: set `next_at = now` for the user's `quota_hold` rows. With one user this is one `wrangler d1 execute` statement; it is **not** an endpoint, and the ADR does not invent one.
- **Per-user quotas are deferred.** With exactly one admitted user, a per-user minute cap and per-day upload/byte/concurrency bounds duplicate the service ceiling. They become necessary the moment a second address is added, and that is written into the phase-2 gate rather than shipped speculatively.
- **The real backstop is at the vendors, not here.** A provider-side spend limit or billing alert must be configured on whichever provider is chosen, and a Cloudflare usage notification on the account, before phase 1b. This ledger holds jobs; it cannot stop a bill at the provider, and Cloudflare offers no hard cap.

**Provider data handling.**

- Retention of audio and transcripts at the provider after a job completes is **UNKNOWN** and must be read from each chosen provider's current terms before phase 1b. ADR 0005's seven-day Speechmatics Batch figure is an in-repo observation from 2026-09-01 to be re-verified, and nothing is recorded for Deepgram. The privacy notice names the actual figure, not "its own retention".
- **Whether the service deletes the finished provider job** is a decision the owner must take (open decision 7). Recommended default: delete it where the provider's API supports it, immediately after the result is fetched and stored, so the service's own retention is the only one that matters. Whether each API supports it, and the exact call, is UNKNOWN and must be read from current provider documentation; if it does, the deletion is added to the phase 1a test.
- **Training opt-out is symmetric.** Deepgram is sent `mip_opt_out` (`:500`) and Speechmatics has an opt-out flag checked at readiness (`:339-347`). Production requires an explicit, asserted opt-out for **every** allowed provider; a provider with no verifiable opt-out is not added to `ACCOUNT_ALLOWED_PROVIDERS`.

**Monitoring and alerts.** Workers observability on, with the existing rule that the application's own logs carry no personal data (errors are reduced to a class; the deletion audit line is a six-byte hash). That rule covers only the Worker's log lines: what the **platform** records for a request — URLs included, and the OAuth callback URL carries single-use query parameters while recording ids appear in paths — is UNKNOWN and is inspected for one real callback request during phase 1a, with log sampling set from what is found. Cloudflare notifications on Worker error rate and on cron failure go to a **named** address, which is tested once by triggering a notification before phase 1b, so a cron that stops for days is not discovered by its silence. Weekly: recordings stuck in `queued`, `submitting`, `processing` or `review`, rows held for the budget, and the ledger against the provider's dashboard.

**Backups.** D1 Time Travel covers the rows (retention UNKNOWN; read it at provisioning). R2 has no equivalent, so objects are not point-in-time recoverable. Under ADR 0009 the durable copy of a transcript is the Mac library **once delivered**, and the `delivered` flag is what makes that checkable; the gap is a transcript that exists only in the cloud because the Mac has not imported it yet, which is exactly what ADR 0009's delete warnings cover. Whether the Mac library itself is backed up is UNKNOWN (ADR 0009) and is treated as "not backed up" by owner decision of 2026-12-02. The 7-day retention removes cloud **audio** only and leaves the transcript in D1/R2, so ADR 0009 section 7 proposes not to gate it on the backup answer; the owner is asked to confirm that, and until then the pass ships disabled.

**Privacy and store disclosures.** The privacy notice must state: **how upload consent is given** — the previous wording, "audio is uploaded only after explicit consent per recording", no longer fits now that every phone recording is uploaded, and the replacement follows ADR 0009 open decision 8 (recommended: a one-time, revocable setting that names the processor); **the processor by name, with its processing region and its actual retention period** — not "the chosen provider" and not "its own retention"; that training opt-out is requested; transcripts are stored by the service and copied permanently into the Mac library; **the cloud-audio retention the owner chose in ADR 0009 section 7, in its own words: cloud audio is deleted 7 days after the Mac confirms it has the transcript, while the transcript stays until the user deletes the recording or the account** (decided 2026-12-02; a narrower disclosure than both the indefinite retention of the first draft and the 30 days previously recommended); that the user can delete any recording or meeting from either device and that this removes the service's audio and transcript (ADR 0009 section 10); and that account deletion removes service-side rows and objects but not the Mac library copies. Play data safety has to match: audio and text collected, transferred to a named processor, deletion available in the app. The Spanish copy already in the clients is the source of wording.

### Cost estimate (every figure an estimate, unverified unless marked)

| Item | Estimate | Basis |
| --- | --- | --- |
| Transcription (Speechmatics) | about 2 USD per month | Owner's ledger at 0.129 USD/audio hour (ADR 0005, observed 2026-09-01); derived volume about 15.5 h/month |
| Transcription (Deepgram) | about 7.3 USD per month | 0.0078 USD/minute = 0.468 USD/hour (ADR 0001, observed 2026-08-09) at the same derived volume. The provider choice is a 3.6× budget decision |
| R2 storage | about 0 USD | Owner's ledger (about 10 GB of audio per year). Under the owner's chosen retention (ADR 0009, decided 2026-12-02: delete 7 days after delivery) the stored volume stops growing and settles near one week of delivered audio — derived, about 0.2 GB at 15.5 h/month and 58 MB/h — plus anything still undelivered, and transcripts, which are small. The free allowance is UNKNOWN but this is far below any plausible one |
| Workers paid plan | 5 USD per month, or 0 if already held | Owner's ledger; UNKNOWN whether already held |
| D1 | expected within the included allowance at single-user volume | Not measured |
| Email sender | about 0 USD at phase-1 volume | Vendor pages read 2026-12-01; re-check at provisioning |
| Domain | UNKNOWN | Only if a custom domain is chosen |

Order of magnitude for phase 1: a few US dollars per month, dominated by the Workers plan and transcription. This does not authorise any of it.

### Phased rollout

1. **Phase 0 — parity on staging.** ADR 0009, the fail-closed preconditions and the spend ledger pass the existing suites and the workerd smoke; the limit measurement is repeated. Negative tests are part of this phase, not an afterthought: roster undefined → `503`; roster defined and not containing the address → refused; budget undefined → every job held; `ACCOUNT_ALLOWED_PROVIDERS` undefined → every upload rejected; a manifest naming a disallowed provider or region → rejected; a claim that would cross the budget → held, with no ledger row written; a poll of an already-submitted job → never held. **Staging cannot prove the provider path:** its wrapper replaces `scheduled` and forces `ACCOUNT_ENABLE_TRANSCRIPTION: "no"`, so no real provider has ever run against this service.
2. **Phase 1a — one synthetic recording through the real provider in production.** Before any real meeting audio: upload synthetic audio with a known duration and speaker count, let the production cron submit it, and confirm **the text, the region, the training opt-out, the ledger entry against the declared duration, provider-job deletion if that is the chosen behaviour, the ADR 0009 speaker-label mapping against real provider output, the `delivered` flag, the library import, and what the platform logged for one OAuth callback request**. Then delete it **through ADR 0009's recording delete** and confirm that the R2 audio and transcript objects are gone, the tombstone exists, a replayed upload of the same id returns `410`, and the Mac asks before removing its imported session. The 7-day retention pass is verified by tests with an injected clock and on staging with a back-dated `delivered_at`, not by waiting a week in production. This is the only place several ADR 0009 assumptions can be checked at all.
3. **Phase 1b — production, owner only.** Deploy with `ACCOUNT_ALLOWED_EMAILS` holding the owner's real address, a budget, a provider list and no `ACCOUNT_RELAXED_LIMITS`. Link the email identity to the Google account while the session is alive, so the fallback exists. Provider retention read and written into the privacy notice; provider-side spend limit and Cloudflare usage notification configured; alert channel tested. Real meeting, real audio, real provider, end to end to the Mac library. `ACCOUNT_DELETION_ENABLED` stays `yes`.
4. **Phase 2 — steady state.** Run for a measured period: cost per month against the ledger, held jobs, failures, sync lag. Widening the allow-list is the gate at which per-user quotas and abuse bounds become required, and at which every UNKNOWN about other users must be answered first.

### Who deploys

The owner, from their own machine, authenticated with Wrangler. Agents prepare configuration files and code and never deploy, never set secrets, never change billing and never raise a budget.

## Rationale

B is the cheapest path and the wrong one: staging is the only place where a change can be exercised with synthetic identities and the tone fixture, and merging real recordings into that D1 and bucket would end both the fixture path and any honest test of deletion. D is a second vendor and a second data processor for a service with one user. A costs nothing and delivers nothing. C keeps the complexity budget honest: the same code, the same schema files and one more set of bindings. What changed in this revision is *when* the safety work happens. A permissive default is cheap to write and expensive to discover: an undefined roster, an undefined budget or a client-chosen provider each turns a deploy-time typo into either open enrolment or an unbounded bill, and all three are one `WHERE` clause away from failing closed. They are preconditions, not follow-ups. Conversely, the per-user quotas and the rename-later plan were both the wrong size: quotas duplicate the ceiling at one user and are deferred, while the rename is free to do now and confusing to leave.

## Migration

1. Create the production D1 and private R2 bucket, and commit `coordinator/wrangler.account.production.jsonc` with `main: src/account-worker.mjs`, `preview_urls: false`, `observability.enabled: true` and no `ACCOUNT_RELAXED_LIMITS`.
2. Apply every `coordinator/account-*.sql` file in alphabetical order to the new D1, including ADR 0009's and the spend ledger. Nothing is copied from staging: production starts empty, so there is no data migration and no synthetic row to clean up.
3. The owner sets each secret with `wrangler secret put --config coordinator/wrangler.account.production.jsonc`, then the non-secret variables: `ACCOUNT_ALLOWED_EMAILS` holding only their own address, `ACCOUNT_MONTHLY_BUDGET_USD`, `ACCOUNT_ALLOWED_PROVIDERS` with its region, and the per-provider rate and observation date.
4. Configure the provider-side spend limit or billing alert and the Cloudflare usage notification, and test the alert channel once.
5. Deploy. Run phase 1a end to end, then sign in from the Mac and the phone against the new origin and link the email identity.
6. Leave staging's data, fixtures, testers and secrets exactly as they are. Its config gains one line, `ACCOUNT_RELAXED_LIMITS: "yes"`, which preserves the behaviour it has today now that the defaults have flipped; it keeps the legacy `ACCOUNT_STAGING_TESTER_EMAILS` name through the alias.

## Rollback

Rollback is a redeploy of the previous Worker version. No step is destructive, no migration drops a column or a table, and production starts from an empty database, so a rollback never has to restore data — with two exceptions to state rather than gloss:

- Reverting to a Worker build that predates the roster alias while production still sets only `ACCOUNT_ALLOWED_EMAILS` would leave the roster undefined and the service **open**. The rollback target must therefore be a build that understands both names, or the old variable must be restored in the same step. This is the reason the alias exists rather than a bare rename.
- Provider-side deletion and any audio already deleted under ADR 0009's retention option are not reversible by redeploying.

If the service has to be withdrawn, the owner disables the Worker and keeps D1 and R2, exactly as `docs/agenda-privada.md` already describes for staging; the clients fall back to the local agenda and library, and transcripts already delivered under ADR 0009 stay in the Mac library.

## Checklist of inputs only the owner can provide

Secrets are never requested in chat. For each item, the owner either sets it with `wrangler secret put` or states a non-secret value that can be committed as a variable.

| # | Input | How it is provided |
| --- | --- | --- |
| 1 | Cloudflare plan confirmation (Workers paid or not) and the account to use | Stated; account id goes in the config file |
| 2 | Origin choice: `workers.dev` or a custom domain, with DNS | Stated; becomes `ACCOUNT_PUBLIC_ORIGIN` |
| 3 | Google Cloud project, OAuth web client, consent-screen status, authorised redirect | Client id and secret via `wrangler secret put` |
| 4 | Email sender choice and account, sending domain with SPF/DKIM/DMARC | `ACCOUNT_MAIL_FROM` as a variable; API key via `wrangler secret put` |
| 5 | Allowed provider(s) and region, with training-opt-out confirmation for each | `ACCOUNT_ALLOWED_PROVIDERS` and region as variables; keys via `wrangler secret put` |
| 6 | Provider retention, read from the provider's current terms | Stated; goes verbatim into the privacy notice |
| 7 | `ACCOUNT_AUTH_SECRET` for production | Generated by the owner, `wrangler secret put` |
| 8 | Allow-listed email addresses for phase 1 | Stated; `ACCOUNT_ALLOWED_EMAILS` |
| 9 | Monthly budget ceiling in USD | Stated; `ACCOUNT_MONTHLY_BUDGET_USD` |
| 10 | Provider-side spend limit or alert, and the alert address | Configured by the owner at the provider and at Cloudflare |
| 11 | Approval of the privacy notice text and the Play data-safety update | Stated |
| 12 | Whether anyone besides the owner may ever sign in | Stated; closes an UNKNOWN and triggers per-user quotas |

## Consequences

- A second deploy target, a second D1 and a second bucket to keep in step with staging; schema files are shared, so drift shows up as a failed apply rather than silently.
- Three configuration variables become load-bearing in the strict sense: omitting any of them stops the service rather than loosening it. That is a deliberate trade — a mis-deploy is now an outage instead of an open door or an unbounded bill — and the rollback section says where it bites.
- The allow-list variable is renamed, so any script or note referring to `ACCOUNT_STAGING_TESTER_EMAILS` must be updated; the alias keeps staging and local configs working in the meantime.
- Real audio and real transcripts exist on infrastructure the owner operates, with a named processor and a stated retention. That is a privacy-notice obligation, not only a technical one.
- The service gains its first spending ceiling. A held job is a visible, recoverable state rather than an unexpected bill — but releasing one is a manual database step, which is acceptable at one user and is the first thing to outgrow.
- Per-user quotas do not exist. The service ceiling is the only bound, which is correct for one user and insufficient the day a second is admitted.
- Observability on in production means logs exist; the no-personal-data rule in the Worker becomes load-bearing, and what the platform logs around it is checked once rather than assumed.

## Security

- Production secrets are distinct from staging's; `ACCOUNT_AUTH_SECRET` is not reused, so a staging leak cannot mint production sessions.
- Admission fails closed in production: an undefined roster is a `503`, not open enrolment. Removing every address cuts off agenda access on the next request, which is the existing behaviour.
- The provider is an operator choice, not a client one, so a compromised or modified client cannot route the owner's audio to a processor the privacy notice does not name.
- The Google client is web-only with `openid email`; no calendar scope is requested, and signing in grants no access to an external calendar.
- Rate limits stay on the auth path; the budget bounds the expensive path. Upload bounds are unchanged.
- The deletion endpoint remains behind `ACCOUNT_DELETION_ENABLED` and a typed confirmation (ADR 0007).

## Operations

Cron every 15 minutes, one job per invocation, as in staging; raise it only against measurement. Weekly: held jobs, the spend ledger against the provider's own dashboard, stuck recordings, and any recording with text and no `delivered` flag. The provider dashboard is the authority on money; the ledger is an estimate, exactly as the Mac's UI says of its own guard, and the provider-side limit is what actually stops spending.

## Reconsideration triggers

- A second real user, which changes support, terms, deletion requests, the allow-list model, and makes per-user quotas required.
- Monthly cost exceeding the ledger estimate by a wide margin, or a held job that the owner considers a failure rather than a safeguard.
- Manual release of held jobs becoming frequent enough to want an endpoint.
- A provider change, a region requirement, a provider whose retention cannot be disclosed, or one with no verifiable training opt-out.
- A sustained volume that makes one cron job per invocation too slow, which would reopen Cloudflare Queues (already evaluated in `docs/agenda-privada.md`).
- Any requirement for point-in-time recovery of R2 objects, which this decision does not provide.

## References

Pricing pages read on 2026-12-01, to be re-checked at provisioning: [Resend pricing](https://resend.com/pricing) · [Amazon SES pricing](https://aws.amazon.com/ses/pricing/) · [Cloudflare Email Routing and Email Sending](https://developers.cloudflare.com/email-routing/). In-repo provider rates: ADR 0001 (Deepgram, 2026-08-09), ADR 0005 (Speechmatics, 2026-09-01).

## Open owner decisions

Each has options and a recommended default.

**Status on 2026-12-02: all eight are still unanswered.** The owner's 2026-12-02 decisions were about ADR 0009; for this ADR they asked that the recommended defaults stand as the working assumption. Still to be answered, with the phase each one blocks:

| # | Unanswered | Working assumption (recommended default) | Blocks |
| --- | --- | --- | --- |
| 1 | Origin: `workers.dev` or a custom domain | `workers.dev` | Production config file values, Google redirect — phase 1a |
| 2 | Email sender | Cloudflare Email Sending to a verified destination, if it needs no authenticated domain (UNKNOWN); otherwise Resend | Phase 1b (the fallback must exist before real use) |
| 3 | Transcription provider and region | Speechmatics `eu1` | `ACCOUNT_ALLOWED_PROVIDERS`, privacy notice — phase 1a |
| 4 | Monthly budget ceiling | 10 USD | `ACCOUNT_MONTHLY_BUDGET_USD` — phase 1a (undefined holds every job) |
| 5 | Workers paid plan held or not | UNKNOWN; owner states | Any production deploy |
| 6 | A second user, ever | No, single user | Nothing in phase 1; per-user quotas before any second address |
| 7 | Delete the finished job at the provider | Yes, where the API supports it (UNKNOWN per provider) | Privacy notice wording — phase 1b |
| 8 | Accept the Google-only lockout, or configure a sender | Configure a sender at phase 1b and link the email identity | Phase 1b |

1. Custom domain or `workers.dev` for production. Options: *`workers.dev`* (recommended for phase 1 — no DNS, no cost, and the origin is configurable in the clients); *custom domain*, which costs a domain and fixes the Google redirect permanently.
2. Email sender. Options: *Cloudflare Email Sending to a verified destination* (recommended if, and only if, it turns out to need no authenticated sending domain — UNKNOWN above, and to be read before this is chosen; 0 USD, Beta); *Resend* (free tier, needs an authenticated domain, already supported in code); *Amazon SES* (most mature, most setup).
3. Transcription provider and region. Options: *Speechmatics `eu1`* (recommended — 0.129 USD/h, EU processing, retention recorded in ADR 0005 and re-checkable); *Deepgram* (about 0.468 USD/h, roughly 3.6× dearer at the owner's volume, no region choice, retention not recorded here); *both allowed*, which costs nothing technically but means the privacy notice must name two processors.
4. Monthly budget ceiling in USD. Options: *10 USD* (recommended — about five times the Speechmatics estimate and still a third of the Mac's default 25 USD guard, so an accident is caught long before it is expensive); *25 USD*, matching the Mac; *a figure the owner sets against the phase-2 measurement*.
5. Is the Workers paid plan already held? Options: *already held* (no new spending; the owner states the account); *not held, and the owner accepts 5 USD/month* (recommended only if phase 1b is actually wanted, since the plan is a precondition for anything but verified-destination mail); *not held, and production waits* until the plan question is settled. Closes an UNKNOWN either way.
6. Whether anyone other than the owner may ever sign in. Options: *no, single user* (recommended for phase 1); *yes, later*, which makes per-user quotas, terms, support and deletion handling required before the second address is added.
7. Should the service delete the finished job at the provider after fetching the result? Options: *yes, where the API supports it* (recommended — it makes the service's own retention the only one that matters); *no, rely on the provider's own retention*, which must then be named in the privacy notice as the actual exposure. Whether each API supports it is UNKNOWN and must be read before this is implemented.
8. Accept the Google-only lockout risk, or configure the email sender at phase 1? Options: *configure the sender at phase 1b and link the email identity once while the Google session is alive* (recommended — it costs one vendor setup and a handful of messages a month, and it is the only option that keeps a second route into the same account); *Google only, accepting that losing the Google identity means hand-editing production D1 or starting a fresh account and losing undelivered text*; *Google only for now, with the owner keeping a written note of the D1 recovery steps*.

## Review record

**Note added 2026-12-02.** The owner's ADR 0009 decisions of 2026-12-02 supersede the recommended default referenced in finding 7's response below: cloud audio is deleted **7** days after delivery, not 30, and the privacy notice and R2 cost line now say so. They also add automatic upload of every phone recording and recording deletion, which change the consent wording of the privacy notice and the phase 1a checks. The rows below are left as written on 2026-12-01; the 2026-12-02 changes have not been reviewed, and the different-provider review still owed must cover them.

Independent architecture review, 2026-12-01, verdict *accept-with-conditions*. **That review was produced by a model of the same family as this ADR's author and therefore does not satisfy the `AGENTS.md` requirement for an independent cross-provider review, which remains owed on this revised text.** Findings against this ADR and their disposition:

| # | Finding | Response |
| --- | --- | --- |
| 1 | Verdict is REVISE, not block; status stays Proposed; same-provider review does not discharge the cross-provider gate | **Accepted.** Header and this section state both. |
| 7 | Indefinite cloud-audio retention, reinforced in this ADR's privacy notice, contradicts "audio does not matter" | **Accepted.** The privacy notice and the R2 cost line now follow ADR 0009 section 7's owner choice, whose recommended default is deletion 30 days after delivery; the "never deleted automatically" sentence is gone from both ADRs. |
| 8 | Admission control fails open: an undefined `ACCOUNT_STAGING_TESTER_EMAILS` means open enrolment, and the rename was deferred as "a follow-up, not a blocker" | **Accepted in full.** Precondition 1: rename to `ACCOUNT_ALLOWED_EMAILS` in the same change with a legacy alias, plus a single polarity for all three preconditions: closed by default, reopened only by an explicit `ACCOUNT_RELAXED_LIMITS` that local, test and staging configs carry and production does not. The draft's `ACCOUNT_REQUIRE_ROSTER` was dropped on a second pass, because gating the fail-closed path on the *presence* of another variable meant a dropped variable still opened the service, and because leaving the budget and provider list unconditionally closed would have broken staging's fixture. Phase 0 asserts all four negative cases plus the absence of the flag in production, and the rollback section states the one way the behaviour could be undone by a downgrade. |
| 9 | Spend cap has seven holes: client-chosen provider; Deepgram unpriced; bitrate-derived duration; claim/ledger not atomic in a D1 batch; `review` accounting undefined; no release path for held jobs; month boundary unstated; no provider-side limit | **Accepted, all seven.** `ACCOUNT_ALLOWED_PROVIDERS` makes the provider an operator choice and fails closed when undefined; both rates are priced from ADR 0001 and ADR 0005 with their observation dates; the manifest declares `durationMs`, validated against `size`, with a conservative ceiling as the fallback; the budget test moves into the claim `UPDATE`'s `WHERE` and the ledger insert becomes a conditional `INSERT … SELECT … WHERE blob_id=? AND claim=?` in the same batch, applied to `submitting` claims only; `review` / `submission_uncertain` counts in `committed_cents` until discarded; a documented operator release step exists and is explicitly not an endpoint; the month is UTC; a provider-side limit and a Cloudflare usage notification are required before phase 1b. An undefined budget now holds everything rather than meaning unlimited. |
| 10 | Provider retention is unstated and must be treated as UNKNOWN; no provider-side job deletion; asymmetric opt-out; the notice says "the chosen provider" | **Accepted.** Retention is UNKNOWN per provider and must be read before phase 1b, with ADR 0005's seven-day Speechmatics figure cited as an in-repo observation to re-verify and nothing asserted for Deepgram; provider-job deletion becomes open decision 7 with "delete where supported" recommended and added to phase 1a; the opt-out requirement is symmetric and a provider without a verifiable one is not allow-listed; the notice names the processor, its region and its actual retention. |
| 11 | Simplification: defer the email sender (Google works alone), defer per-user quotas, and verify Google's publishing requirements | **Two accepted, one rejected on the code.** Per-user quotas and the per-day abuse bounds are **deferred** to the second user and written into the phase-2 gate. Google's publishing requirement is marked **UNKNOWN** and must be read before the client is configured. **Rejected: deferring the email sender.** `establishSession` rejects an email sign-in for an address a Google identity already registered with `409 link_required`, and linking requires a live session, so a mailer added after the Google identity is lost cannot recover that account; the remedies would be hand-editing production D1 or starting a fresh account and losing undelivered text. Rather than a flat rejection this becomes open decision 8, with *configure the sender at phase 1b and link the email identity once while the Google session is alive* as the recommended default, because at one allow-listed address it is a handful of messages a month. |
| 12 | Observability: the "logs carry no personal data" claim covers only the application's own lines; the alert owner is unnamed | **Accepted.** What the platform records for one OAuth callback request is UNKNOWN and is inspected in phase 1a, with sampling set from the result; the alert channel is a named address and is tested once before phase 1b. D1 Time Travel retention and the R2 allowance stay UNKNOWN. |

Findings 2–6 and 13 concern ADR 0009 and are answered there.

**Unsupported assumptions raised by the review, and where each now lives:** "bytes and a fixed 16 kB/s give a usable duration" → replaced by a declared, validated `durationMs` with a conservative fallback. "One sender must exist" → kept, but now justified on `establishSession`'s `409 link_required` rather than asserted. "The allow-list is production-safe" → replaced by the fail-closed precondition. "The provider is an operator choice" → made true by `ACCOUNT_ALLOWED_PROVIDERS` instead of assumed. "Monthly cost is a few dollars" → both providers priced from in-repo observations, the 3.6× difference made explicit, and the R2 line tied to the retention choice. "Unattended delivery has no upper bound" → stated in ADR 0009 section 4 and reflected here in the weekly check for text with no `delivered` flag.
