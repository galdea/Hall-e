# Hall E shared session coordinator

This is the optional, cross-network pairing and lease service for Hall E shared sessions. It contains no microphone integration. The worker coordinates metadata and opaque client-encrypted project payloads only; all audio and transcript content stay on each device.

Read [PROTOCOL.md](./PROTOCOL.md) before implementing a client. A protocol change must be coordinated with both clients.

The private **Hall-e account** service has a separate entry point at `src/account-worker.mjs`, its own database and a private audio bucket. The [private agenda guide](../docs/agenda-privada.md) describes its API and local configuration. The pairing worker above uses `src/worker.mjs` and `wrangler.jsonc`. See the [staging guide](staging/README.md) for synthetic sign-in.

## Hall-e account bookings

Apply the repeatable `account*.sql` migrations in filename order before upgrading the account Worker. In particular, `account-scheduling.sql` creates the hold and provider reference tables, and `account-versions.sql` installs their refresh triggers. An authenticated session advertises `features.scheduleProtection` when it serves this protocol.

Each device authorizes its own Google accounts and checks provider availability on deliberate submission. The private Worker serializes reservations and private meeting writes for one authenticated Hall-e user. It compares UTC intervals with an exclusive end. Past recordings saved with `kind: "capture"` and Google events explicitly marked free do not occupy the user's time.

1. Persist the Hall-e owner, chosen Google account, calendar, immutable request body, Google event ID and request UUID before a provider write. Send an authenticated `PUT /account/v1/meetings/{uuid}/google-booking` with action `reserve`, title, startAt, endAt, googleAccount, googleCalendarId, googleEventId and googleMarker. A `409 schedule_conflict` means the provider insert must stop.
2. With a confirmed reservation, the client submits the same Google event ID to the selected calendar. Google sends the invitations. When the provider confirms the matching event, `commit` publishes the validated HTTPS meetingUrl to the owner's agenda. A definite failure before creation can `cancel` the hold. An ambiguous response keeps the hold and request ID until the owner can check the provider.
3. The owner's `GET /account/v1/meetings` includes confirmed meetings and a separate `pendingGoogleBookings` array. A second authorized device can repair an interrupted creation by reading the exact Google account, calendar, event and private marker. It sends `observe` with those identifiers, the provider's update time, status, busy state and current meeting details. A fresh positive observation updates the meeting or releases a cancelled slot while preserving attached recordings. Replayed or older observations do not overwrite a newer one. A missing page entry, failed request or lost permission supplies no evidence of cancellation.

Hall-e serializes creates from participating clients for that Hall-e owner. Independent Google Calendar writers can change availability between a client's provider check and insert. A hold whose outcome remains unknown keeps blocking its original interval. Reconnect the same Google account and calendar to resolve it through a confirmed matching event. If the provider supplies neither the event nor a positively identified cancellation and the original journal is gone, manual investigation is required. Legacy holds without provider identifiers require the original journal.

## Local checks

From this directory, run `npm test` (Node's built-in test runner; no dependencies are needed). The Worker targets Cloudflare Workers and one SQLite-backed Durable Object per workspace. `wrangler.jsonc` defines the local/deployment shape but does not deploy or create any remote resources.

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
