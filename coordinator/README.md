# Hall E shared session coordinator

This is the optional, cross-network pairing and lease service for Hall E shared sessions. It contains no microphone integration. The worker coordinates metadata and opaque client-encrypted project payloads only; all audio and transcript content stay on each device.

Read [PROTOCOL.md](./PROTOCOL.md) before implementing a client. A protocol change must be coordinated with both clients.

The private **Imba-Context account** service has a separate entry point at `src/account-worker.mjs`, its own database and a private audio bucket. The [private agenda guide](../docs/agenda-privada.md) describes its API and local configuration. The pairing worker above uses `src/worker.mjs` and `wrangler.jsonc`. See the [staging guide](staging/README.md) for synthetic sign-in.

## Upgrade existing shared-project memberships

Before serving the invitation and approval routes, inspect the target D1 database with `PRAGMA table_info(imba_project_memberships)`. A fresh database gets the complete table from `account-workspace-imba.sql`. If the table already exists and lacks `grant_id`, record the database recovery bookmark and apply [the one-time column upgrade](upgrades/shared-membership-grant-id.sql). Recheck that `grant_id` exists as nullable `TEXT`. Skip this upgrade when the column already exists. Existing membership rows retain their role, history scope and status. Legacy grants keep a null identifier and use the server's legacy approval checks.

The first-create invitation flow also uses a nullable `retry_key` on `imba_project_invitations`. Existing databases acquire it and its index on first use. To apply the change during deployment preflight, record the recovery bookmark, inspect `PRAGMA table_info(imba_project_invitations)`, and apply [the invitation retry upgrade](upgrades/invitation-retry-key.sql) when the column is missing. Legacy invitations keep their original token and expiry.

## Upgrade existing context ontology and console bridge

Fresh databases get the complete HAL-23 (`meeting_findings` plus the ontology columns on `project_tasks` and `project_decisions`) and HAL-24 (`imba_console_project_links`, `imba_console_work_orders`, `imba_console_execution_reports`, and their indexes) schema directly from `account-workspace-context.sql`. Before deploying to an existing D1 database, record a recovery bookmark, inspect `PRAGMA table_info(project_tasks)` and `PRAGMA table_info(project_decisions)`, and apply [the context ontology and console bridge upgrade](upgrades/context-ontology-console-bridge.sql) (applying only the `ALTER TABLE` statements for columns not yet present; table and index statements are repeatable). Runtime helpers (`ensureContextOntologySchema` and `ensureConsoleBridgeSchema`) remain aligned as a defensive fallback.

## Imba-Context account bookings

Apply the repeatable `account*.sql` migrations in filename order before upgrading the account Worker. In particular, `account-scheduling.sql` creates the hold and provider reference tables, and `account-versions.sql` installs their refresh triggers. An authenticated session advertises `features.scheduleProtection` when it serves this protocol.

Each device authorizes its own Google accounts and checks provider availability on deliberate submission. The private Worker serializes reservations and private meeting writes for one authenticated Imba-Context user. It compares UTC intervals with an exclusive end. Past recordings saved with `kind: "capture"` and Google events explicitly marked free do not occupy the user's time.

1. Persist the Imba-Context owner, chosen Google account, calendar, immutable request body, Google event ID and request UUID before a provider write. Send an authenticated `PUT /account/v1/meetings/{uuid}/google-booking` with action `reserve`, title, startAt, endAt, googleAccount, googleCalendarId, googleEventId and googleMarker. A `409 schedule_conflict` means the provider insert must stop.
2. With a confirmed reservation, the client submits the same Google event ID to the selected calendar. Google sends the invitations. When the provider confirms the matching event, `commit` publishes the validated HTTPS meetingUrl to the owner's agenda. A definite failure before creation can `cancel` the hold. An ambiguous response keeps the hold and request ID until the owner can check the provider.
3. The owner's `GET /account/v1/meetings` includes confirmed meetings and a separate `pendingGoogleBookings` array. A second authorized device can repair an interrupted creation by reading the exact Google account, calendar, event and private marker. It sends `observe` with those identifiers, the provider's update time, status, busy state and current meeting details. A fresh positive observation updates the meeting or releases a cancelled slot while preserving attached recordings. Replayed or older observations do not overwrite a newer one. A missing page entry, failed request or lost permission supplies no evidence of cancellation.

Imba-Context serializes creates from participating clients for that Imba-Context owner. Independent Google Calendar writers can change availability between a client's provider check and insert. A hold whose outcome remains unknown keeps blocking its original interval. Reconnect the same Google account and calendar to resolve it through a confirmed matching event. If the provider supplies neither the event nor a positively identified cancellation and the original journal is gone, manual investigation is required. Legacy holds without provider identifiers require the original journal.

## Private account transcript migration

Apply the repeatable account migrations, including `account-transcript-archive.sql`, before serving this Worker. A signed-in device reads `auth/session` to negotiate `transcriptArchive` and `transcriptArchiveChunks`. The service stores readable UTF-8 and optional version-1 portable timing, speaker and word metadata in private D1 rows. Migration makes a historical capture. The archive has independent storage from cloud audio and its retention job.

The small-copy API is `PUT /account/v1/transcript-archive/{local-session-uuid}`. Send explicit consent, capture title, UTC start/end, optional project, readable `transcript` and optional `structuredTranscript` JSON string. Each representation has an 8 MiB limit. For retranscription, send `previous` with both last-confirmed digests. A successful response contains the canonical meeting and recording IDs and the SHA-256 of each representation. A lost response can be retried. A competing publication returns `409 archive_conflict`. Explicit removal returns `410 archive_removed` on retry. Account deletion purges all chunks and drafts.

Large native imports use the staged API when supported. Begin a manifest at `PUT .../{uuid}/uploads/{key}`, then resume at `nextPart`. The key is the lowercase SHA-256 of the colon-separated desired and previous plaintext and structured digests, with an empty string for each absent digest. The manifest declares byte sizes, digests, metadata and total part count. Each `PUT .../parts/{index}` supplies typed UTF-8 data up to 64 KiB. Text, the portable header, complete segment and word records, and structural separators preserve the serialization byte for byte. The server validates fields per part and checkpoints both content hashes. A deliberate `POST .../commit` atomically makes verified bytes visible. A partial upload stays private, can be resumed or cancelled, and expires after 24 hours without progress. Account starts and the maintenance cron sweep expired drafts. Each account can stage four concurrent uploads and reserve at most 32 MiB of temporary space.

Open the recording's `.../recordings/{id}/transcript` or `.../transcript-structure` endpoint to read a representation. Agenda responses carry sizes and digests only. They refresh on edits, including changes confined to timing data. Both readers verify the representation against its published digest. A user's explicit `DELETE .../meetings/{id}/imports/{id}` tombstones the archive; the original local library stays on the device.

The default per-owner limit for published text and structured data combined is 128 MiB. Set `ACCOUNT_ARCHIVE_BYTES_PER_OWNER` in bytes to change it. `507 archive_quota` leaves the current library intact. Before a Free rollout, exercise the largest representative **synthetic** portable document against the intended plan and inspect Worker CPU and error 1102, D1 use, account storage and recovery after disconnect. Local functional tests and CPU samples cannot certify hosted limits. Workers Free documents 10 ms CPU time per invocation. D1 Free documents 50 queries per invocation, 500 MB per database and 2,000,000 bytes per row. [Workers limits](https://developers.cloudflare.com/workers/platform/limits/) and [D1 limits](https://developers.cloudflare.com/d1/platform/limits/).

## Phone transcripts attached to a meeting

Apply the repeatable account migrations, including `account-utf8-documents.sql`, before serving this version. The phone checks the signed-in session for `transcriptImportChunks`. It sends finalized text up to 512 KiB using the existing single import and larger documents up to 8 MiB using the multipart endpoint below. The Free library counts published text and active reservations against the owner's configured byte limit. The configured default is 128 MiB per owner.

1. `PUT meetings/{meeting}/imports/{recording}/uploads/{sha256}` with `{consent:true,sha256,bytes,parts}` returns the next zero-based part or the existing publication receipt.
2. `PUT .../parts/{index}` with `{type:"text",data:"…"}` accepts at most 64 KiB of UTF-8 per part. Parts end on Unicode scalar boundaries. The service checkpoints its own SHA-256 state after each part. A draft supports up to 256 parts and expires after 24 hours without a successful new part. `DELETE` on its upload URL releases the draft.
3. `POST .../commit` publishes the verified text atomically under the original meeting and returns `{meetingId,recordingId,sha256,bytes}`. The same stable ID and digest recover a lost receipt. Removing the import preserves a deletion marker. Clients read bytes through the existing `meetings/{meeting}/recordings/{recording}/transcript` endpoint.

The local Free-profile workerd smoke uses a synthetic 8 MiB multibyte document and verifies the exact SHA-256 from another signed-in session. A hosted rollout still requires representative CPU and D1 usage measurements for an upload part, commit and full-document read on the intended plan. [Workers limits](https://developers.cloudflare.com/workers/platform/limits/) and [D1 limits](https://developers.cloudflare.com/d1/platform/limits/).

## Local checks

From this directory, run `npm test` (Node's built-in test runner; no dependencies are needed). The Worker targets Cloudflare Workers and one SQLite-backed Durable Object per workspace. `wrangler.jsonc` defines the local/deployment shape but does not deploy or create any remote resources.

For invitation and membership transaction coverage in local workerd/D1, run `ACCOUNT_WORKER_TOOLS=/absolute/path/to/node_modules node scripts/account-invitation-workerd-smoke.mjs` with Miniflare and esbuild installed at that path. It uses disposable local D1, synthetic accounts and an intercepted mail service; it does not verify a deployed Worker or replace release gates.

## Safety behavior

- No endpoint accepts audio, transcript text, calendar metadata, or client encryption keys.
- Each request is bounded to 16 KiB; ciphertext per session is capped at 8 KiB decoded.
- Credentials are generated with Web Crypto; invite/device bearer credentials are hashed before persistence.
- Lease mutations are serialized per workspace and durable before success is returned. Every claim checks expiry; alarms only clean up.
- A handoff request comes from the target device itself. It cannot grant a lease or start recording. The current holder must stop locally and release; the new holder must separately claim and start with local user consent.
- Expired or stale lease generations cannot be renewed or released. Client watchdogs must stop by their local monotonic deadline if renewal does not succeed.
- No wildcard CORS is enabled and auth secrets are never written to logs.
- Public workspace creation and pairing are capped by the configured Workers Rate Limiting binding (20 calls/minute per Cloudflare location, shared by those two routes). Cloudflare documents these counters as permissive/eventually consistent, so this is abuse friction rather than precise accounting.

Before deployment, verify that the rate-limit `namespace_id` in `wrangler.jsonc` is unique within the owner's Cloudflare account; Cloudflare shares counters when IDs collide. Do not deploy without a reviewed privacy notice, production account/billing check, and an explicit owner release decision. The config is not a deployment request.
