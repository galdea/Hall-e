# 0009 — Cross-device projects and transcripts through the account service

Date: 2026-12-01. Status: **Proposed.** The owner decisions of 2026-12-01 quoted below are inputs, not an acceptance of this design. An independent cross-provider architecture review is due before implementation, as `AGENTS.md` requires.

Base: `main` at `eb517fb`. Android paths are cited at `origin/feat/orbita-on-main` (`8d8ca3c`, PR #8, not merged) and abbreviated `android/.../X.kt` for `android/app/src/main/java/app/halle/companion/X.kt`, or `android/app/src/test/java/app/halle/companion/` for a test; ADR 0008 lives on that branch and is absent here. `coordinator/account-sync-projects.sql`, `coordinator/src/account-projects.mjs` and `coordinator/wrangler.account.production.jsonc` are proposed files that do not exist yet.

## Context

The owner wants one thing from the second device: **the transcription**. Audio may stay on the phone. The route is the cloud account service (phone uploads audio → the service transcribes with Deepgram or Speechmatics → the text reaches the Mac), not the encrypted phone-to-Mac relay that ADR 0008 deliberately left undecided. On top of that, **projects on the phone and projects on the computer must always match**: a project created on either device appears on the other, and renames and deletions propagate.

Neither property exists today. Projects are three unrelated stores, and account transcripts never enter the Mac library.

### Owner decisions taken as input (2026-12-01)

1. Only transcriptions must be preserved; audio files do not matter, and the Mac needs no audio.
2. The delivery route is the cloud account service.
3. App projects and computer projects must always match, including renames and deletes.
4. One consolidated phone app, Spanish UI for now (ADR 0008). The Mac stays the primary product.

**Out of scope.** The 20 recordings already sitting unsent on the owner's phone (5 real meetings, 4.27 h, debug build, backed up once) are handled by a separate Mac import slice, not by this ADR. Nothing here depends on them, and nothing here should be delayed for them.

## Verified facts

**The Mac does not keep projects in SQLite.** A `Project` is a slug `id`, a display `name`, aliases and `isArchived`, persisted as JSON in `aliases.json` by `AliasStore` (`Sources/HallE/Intelligence/Project.swift:37`, `Sources/HallE/Intelligence/AliasStore.swift`, `Sources/HallE/Support/AppPaths.swift:46`). `halle.sqlite` holds only *references* to that slug: `event_project_assignment(dedupKey, projectId)` and `recurring_project_assignment(seriesId, effectiveFrom, projectId)` (`Sources/HallE/Persistence/AppDatabase.swift`, migrations `v4` and `v6`), plus the `project_*` knowledge tables (`v3`). A stored `projectId` may legitimately be a historical display name: resolution goes through `AliasStore.project(resolving:)` and `Project.matchesReference` (`Project.swift:51`).

**The Mac has no project deletion.** `AliasStore` exposes `update`, `updateThrowing` and `createProject`, and no removal; "deleting" a project means `isArchived = true`, which hides it from pickers and suggestions (`WorkspaceModels.swift:200`, `MeetingProjectChooser.swift:23`, `ProjectAssignmentStore.swift:69`). A rename keeps the old display name as a `.projectName` alias, and a duplicate name is rejected (`AliasStore.updateThrowing`).

**The Mac recording library is files, not a table.** Each recording is a folder with `session.json` under `AppPaths.recordingsDir`, read by `RecordingStore.sessions(in:)`; the transcript is `transcript.json` beside it (`Sources/HallE/Recording/RecordingStore.swift`, `Sources/HallE/Transcription/TranscriptStore.swift`). `RecordingStore` documents that recordings are kept indefinitely and that the only removal path is an explicit user action. A session that fails to decode is silently skipped; `micFileName` is non-optional and `sourceKind` is a closed enum (`RecordingSession.swift:28`).

**The phone keeps projects as bare names.** `LocalStore` stores a `Set<String>` of project names under `projects` and a per-device-event name under `project:$eventKey`; `addProject` trims to 80 characters and there is no rename and no delete (`android/.../LocalStore.kt`). `MobileMeeting.projectName` is a nullable string (`MobileMeetingStore.kt`), and the Órbita bridge offers only `createProject` and `assignProject` (`MainActivity.kt:218`, `:241`). The project list the UI sees is `store.projects() + meetings.mapNotNull { projectName }` (`MainActivity.kt:549`).

**Device event keys do not travel.** Android's `eventKey` is `"$calendarId:$eventId"` from `CalendarContract` (`MeetingOccurrence.kt`); the Mac's `dedupKey` is `ical:<iCalUID>@<instant>` or a hash of title/times/URL (`Sources/HallE/Sync/EventDeduplicator.swift:18`). They cannot be compared, and the Mac already hashes `dedupKey` with the account partition before anything leaves the machine (`AccountCalendarCache.importID`, `Sources/HallE/Agenda/AccountAgenda.swift:271`).

**The account service has labels, not projects.** `account_projects(user_id, id, name)` and `account_meeting_projects(user_id, meeting_id, project_id)` (`coordinator/account-projects.sql`). A label is written only as a side effect of an accepted meeting mutation, `ON CONFLICT(user_id,id) DO NOTHING` — so **a rename never propagates** — and the same code path deletes every label no meeting references (`projectWrites` in `coordinator/src/account-meetings.mjs`). `coordinator/account-retention.sql` repeats that deletion as a re-runnable backfill. There is no project revision, no tombstone, and no project endpoint.

**A project identity mapping already exists in one direction.** `AccountProject.confirmedCopy` derives the account project id from the Mac slug: `importID("local-project:" + project.id, origin, userId)`, a UUIDv4-shaped SHA-256 of the account partition and that string (`Sources/HallE/Agenda/AccountAgenda.swift:9-22`, `:271`). Android treats the id as an opaque `UUID` and never derives one from a name (`android/.../AccountProject.kt`).

**Meetings already have the machinery projects lack:** `revision`, a `deleted` tombstone, `last_mutation`, and durable idempotency receipts in `account_meeting_mutations` (whose `meeting_id` is `NOT NULL`), applied inside one D1 batch (`coordinator/account-meetings.sql`, `putMeeting`). `GET meetings` is gated by an opaque random `version` per user, regenerated by triggers (`coordinator/account-versions.sql`); `since=` means "unchanged or the whole list", not a cursor.

**Account transcripts stop at the agenda.** `AccountAgendaModel` fetches `GET meetings?transcripts=lazy`, caches text per recording in `AccountTranscriptCache`, and shows it inside the private-agenda view only. Nothing writes it into `AppPaths.recordingsDir`. Lazy transcripts and `GET meetings/:id/recordings/:rid/transcript` come from ADR 0007.

**Sync cadence today:** `AppDelegate.swift:105` starts `AccountAgendaModel.periodicSync()` at launch, and it loops every 20 s while the private-agenda opt-in is set (`AccountAgendaModel.swift:445`) — it is not bound to the agenda window being open. Android runs `AccountSync` on opening the account calendar and from a persisted periodic job every 15 minutes on any network (`AccountSyncJob.kt:86`, `:96`).

**Transcript text and statuses.** A finished job is `status: "completed"` with inline text under 512 KiB and stored text above it (`coordinator/src/account-recording.mjs:359`, `:6`); an uncertain or oversize outcome is `status: "review"` with a detail. The published text is one line per turn, `[<h:mm:ss.mmm>–<h:mm:ss.mmm> · <speaker>] text`, with either part omitted when the provider did not supply it (`segmentLine`, `account-recording.mjs:371`). That is not the Mac's own export shape, which is `[hh:mm:ss] Speaker N: text` (`Transcript.speakerLabeledText`). An idle incomplete upload is cleaned up after seven days (`STALE_UPLOAD`, `account-recording.mjs:9`).

**A recording without a calendar event already has a pattern.** `RecordingSession.eventDedupKey` is non-optional and `RecordingStore.EventIndex` keys on it, so a session invents one: a local capture writes a `local_capture_event` row and uses `dedupKey = "local:<id>"` with a matching `eventSnapshot` (`Sources/HallE/Recording/CallCaptureModels.swift:171-205`).

**Schema convention:** `coordinator/account-*.sql` files are applied in alphabetical order and are written to be re-runnable (`CREATE TABLE IF NOT EXISTS`, idempotent backfills). `ALTER TABLE … ADD COLUMN` is not re-runnable.

## Classification (constitution fields not already covered above)

`docs/architecture/PROJECT_PROFILE.md` is a historical snapshot, superseded on 2026-10-20, so the fields the constitution requires are recorded here for this decision.

- **Purpose and users:** one owner, two devices; a personal meeting record. Application-first, not content-first.
- **Workflows touched:** choose a project, record on the phone, read the transcript on the Mac, file it under its project.
- **Read/write pattern and concurrency:** overwhelmingly read; writes are a handful of project mutations and meeting edits a day, from at most two devices, which can both be offline. Contention is rare but must be correct when it happens.
- **Transactions:** a project write, its receipt and the sequence bump must be atomic; D1 gives that with one batch, as meetings already use. Nothing needs a transaction spanning devices.
- **Offline:** required on both clients; queues already exist for meetings and are reused.
- **Data ownership:** every row is keyed by one authenticated user; there is no sharing and no tenancy.
- **Integrations:** Deepgram or Speechmatics through the service; no calendar provider is involved in this decision.
- **Deployment, budget, scale:** Cloudflare Workers, D1 and R2, already in use; no new component; single-user scale (see ADR 0010 for cost).
- **Maintenance capacity:** one owner with agent assistance. That argues for reusing the meeting conventions rather than inventing a second sync model.
- **Lifespan:** the Mac product is the long-lived part; the service is expected to outlive this decision but is replaceable, since the durable copy ends up in the Mac library.
- **Likely changes in twelve months:** a Google or Outlook calendar mirror; more than one real user; the phone-to-Mac relay of ADR 0008; UNKNOWN whether any of them happens.

## Assumptions

- Project counts stay small (tens, not thousands), so a full project list is an acceptable payload and tombstones can be kept forever.
- The owner is the only account for the foreseeable rollout (see ADR 0010), so cross-user project sharing is out of scope.
- The phone will gain rename and delete for projects as part of this work; today it has neither.
- A transcript that reached the Mac library is the durable copy; the service is a transport, not an archive.

## Unknowns (do not invent)

- UNKNOWN: which calendars the owner's meetings actually live in (Google vs Outlook/Teams). Event-level propagation depends on it.
- UNKNOWN: expected number of projects per account.
- UNKNOWN: whether anyone other than the owner will ever sign in.
- UNKNOWN: preferred transcription provider and region for the service (ADR 0010).
- UNKNOWN: whether the owner wants archived state to be a shared property or a per-device view.

## Options

### Project synchronisation

| Option | Summary | Cost | Risk |
| --- | --- | --- | --- |
| A. Do nothing | Keep labels derived from meetings | None | Fails owner decision 3: renames never propagate and empty labels are deleted |
| B. Promote projects to first-class account records | Revision, tombstone, mutation receipts, own endpoints; clients map to their local stores | Medium: one table pair, two endpoints, three client surfaces | New sync surface; first-run reconciliation is the hard part |
| C. Mac-authoritative directory | The Mac pushes `aliases.json`; the phone may only choose | Small | The phone cannot create a project offline, which it does today; a Mac that is off blocks the phone |
| D. Phone-to-Mac encrypted relay for projects | Reuse the pairing relay | Medium | Excluded by owner decision 2 and by ADR 0008, which requires its own ADR for that relay |

### Transcript delivery to the Mac

| Option | Summary | Cost | Risk |
| --- | --- | --- | --- |
| E. Keep the agenda-only view | Status quo | None | The owner's real product, the library, never receives the transcription |
| F. Import completed account recordings into the Mac library | A new importer writes a normal recording folder with `transcript.json` and no audio | Medium: library invariants must hold with no audio file | Library code that assumes audio exists; re-import loops if imports are not filtered |
| G. Import and also pull the audio | As F plus audio download | Larger transfer, R2 egress, more storage | Contradicts owner decision 1; no benefit stated |

## Decision

**B and F.**

### 1. Project identity

An account project is a UUIDv4-shaped id scoped to `user_id`, as `account_projects` already is. Nothing is keyed by name.

- **The stored map is the only source of truth for the pair.** The Mac keeps `{accountId, localSlug}` in a new `projects` array inside the per-account cache file that `AccountCalendarCache` already partitions by origin and user. `AccountProject.confirmedCopy` must change accordingly: today it derives the id from the slug every time, so after a project has been adopted from the service it would send a *different*, unknown id and the service would mint a duplicate. The new rule is **look up the map first; derive only when the slug has no pair yet**, and the derived id is then written into the map.
- **Mac-originated creation** still derives the first id as `AccountCalendarCache.importID("local-project:" + slug, origin, userId)`, so every project already pinned in staging keeps the id it has.
- **Phone-originated and service-originated:** a fresh `UUID.randomUUID()`; the phone stores `{id, name}` instead of a bare name, keyed by id, and `MobileMeeting.projectName` is joined to a new `projectId` field (the name stays for display and for meetings written by older builds).
- A local slug is never sent to the service, and an account id is never used as a Mac slug: the Mac creates a slug with `AliasStore.stableSlug` on first adoption and records the pair.

### 2. Sync protocol

New SQL file `coordinator/account-sync-projects.sql` (alphabetically after `account-retention.sql` and `account-stored-transcripts.sql`, before `account-versions.sql`), all statements `IF NOT EXISTS`:

```sql
-- Names stay in account_projects, so the foreign key from account_meeting_projects is untouched.
CREATE TABLE IF NOT EXISTS account_project_state (
    user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    revision INTEGER NOT NULL CHECK (revision > 0),
    deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)),
    archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
    seq INTEGER NOT NULL,
    last_mutation TEXT NOT NULL,
    PRIMARY KEY (user_id, id)
);
CREATE INDEX IF NOT EXISTS idx_project_state_seq ON account_project_state(user_id, seq);

CREATE TABLE IF NOT EXISTS account_project_mutations (
    user_id TEXT NOT NULL,
    mutation_id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    fingerprint TEXT NOT NULL,
    PRIMARY KEY (user_id, mutation_id)
);

CREATE TABLE IF NOT EXISTS account_project_seq (
    user_id TEXT PRIMARY KEY NOT NULL,
    seq INTEGER NOT NULL
);

-- Idempotent backfill: every label written before this ADR becomes a live revision-1 record.
INSERT INTO account_project_seq(user_id, seq)
SELECT user_id, 0 FROM account_projects GROUP BY user_id
ON CONFLICT(user_id) DO NOTHING;

INSERT INTO account_project_state(user_id, id, revision, deleted, archived, seq, last_mutation)
SELECT p.user_id, p.id, 1, 0, 0, 0, '00000000-0000-4000-8000-000000000000'
FROM account_projects p
ON CONFLICT(user_id, id) DO NOTHING;
```

`account_projects` keeps the name and the foreign key `account_meeting_projects` already references; the state table is a sibling rather than a rebuild, because the existing file is re-runnable and `ALTER TABLE` is not.

Appended to `coordinator/account-versions.sql`, which already uses `CREATE TRIGGER IF NOT EXISTS` and is applied after the file above:

```sql
CREATE TRIGGER IF NOT EXISTS account_version_project_insert AFTER INSERT ON account_project_state
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_project_edit AFTER UPDATE OF revision ON account_project_state
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_project_name AFTER UPDATE OF name ON account_projects
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
```

- `GET projects` returns `{seq, projects: [{id, name, revision, deleted, archived, seq}]}`, tombstones included. Tombstones carry no name (see 6) and are retained indefinitely; at the assumed scale the bytes are irrelevant, which removes any "tombstone expired while a device was offline" failure mode.
- `GET projects?since=<seq>` returns only rows with `seq > since`, plus the current `seq`. An unparsable or future `since` returns the full list; there is no horizon to outlive.
- `PUT projects/:id` takes `{mutationId, baseRevision, name?, deleted?, archived?}`. `baseRevision: 0` creates; a mismatch returns `409 {"error":"revision_conflict", "project": …}`. The write, the receipt and the `seq` bump are one D1 batch, exactly as `putMeeting` does it. A replayed `mutationId` with the same fingerprint returns the current row; a reused id with a different fingerprint returns `409 mutation_key_reused`. Project mutations use their own receipt table because `account_meeting_mutations.meeting_id` is `NOT NULL` and means a meeting.
- **Meeting assignment** keeps the existing `project` field on `PUT meetings/:id`, with changed semantics: a known id links; the supplied `name` is ignored, since the project record owns the name; an unknown id creates the project at revision 1 with that name — which is why the client must look the id up in its map before sending, or it would mint a second record for a project it already adopted — so a client that never calls `PUT projects/:id` still works; a tombstoned id is accepted as the edit but the link is cleared and the response carries `project: null`. Clients already detect that: `AccountCalendarCache.acknowledge` marks the mutation as a conflict when the accepted project id differs from the one sent, and Android has `projectSelectionAccepted` for the same purpose.
- **The orphan deletion is removed** from `projectWrites` in `coordinator/src/account-meetings.mjs` and from `coordinator/account-retention.sql` (the statement becomes a no-op comment, the file stays re-runnable). Without this, an empty project disappears on the next meeting write or schema apply, and "always match" breaks.
- **Calendar-event and recurring-series assignments are not synchronised.** `event_project_assignment` is keyed by a Mac `dedupKey` and `recurring_project_assignment` by an iCalUID; the phone reads `CalendarContract` with numeric ids and sees different calendars (UNKNOWN which). What crosses the wire is the project record and the account meeting's link. When the Mac copies a local occurrence, `importOccurrence` already carries the confirmed project into the account meeting, and that is the whole propagation path. A Google or Outlook mirror would be a separate ADR, as `docs/agenda-privada.md` states.

### 3. First synchronisation and the "always match" guarantee

Reconciliation runs once per account per device, behind an explicit "Sincronizar proyectos" step with a preview of what will be created:

**Both devices follow the same three steps, in this order: pull, adopt by name, push only what is left.** Pushing first would duplicate every project: whichever device reconciled first would mint ids, and the other would then push its own ids for the same names.

- **Normalisation** for adoption only: trim, Unicode casefold, NFKD with combining marks removed, internal whitespace collapsed. Names are never keys on the service.
- **Mac:** `GET projects` first. An account project whose normalised name matches an unmapped local `Project` adopts it: the pair (account id → local slug) is written to the map and nothing is pushed for it. An account project with no match creates a local `Project` with `AliasStore.stableSlug` and the account's name. Only then are unmatched local projects pushed, at their derived id (`importID("local-project:" + slug, …)`), which keeps every project already pinned in staging on its existing id. Archived projects are pushed only when an account meeting already references them.
- **Phone:** the same order. `GET projects`, adopt by normalised name, then push the names that nothing matched, each with a fresh `UUID.randomUUID()`.
- **The stored map is authoritative afterwards**, not re-derived: the derived id is only the id a Mac-originated project is *created* with. Once a pair is written, a local rename never changes the account id and an account rename never changes the slug.
- **Collisions.** The service does not treat names as unique: two ids may share a name. If an incoming account project's name matches a local project that is already mapped to a different account id, the Mac creates it with a disambiguated display name (`Name (2)`) and flags it for a manual merge, because `AliasStore.updateThrowing` rejects a duplicate name. A disambiguating suffix is a local display choice and is never pushed: the account name stays what its owner device set. Nothing is merged automatically, because a merge would silently move meetings between projects. **"Manual merge" is not a new API:** the user reassigns the affected meetings to the project they want to keep and then deletes the other with `{"unassign": true}` (see 6). The Mac then unbinds the duplicate pair and archives the local copy.
- **An incoming tombstone** cannot delete a Mac project: `AliasStore` has no removal, and the slug is still referenced by `event_project_assignment`, `recurring_project_assignment`, the `project_*` knowledge tables and existing recording folder names. The Mac therefore sets `isArchived = true` and unbinds the pair in the map, so the project disappears from pickers and suggestions exactly as a local archive does, while every historical reference keeps resolving. "Match" after a delete means both devices stop offering the project, not that the Mac erases its history. The phone, which keeps no derived data, removes the project from its list and leaves `projectName` on past meetings for display.
- **Empty projects** are synchronised and kept. **Archived** travels as a boolean, default false; the phone hides archived projects from the picker but still shows them on meetings that use them.
- **What on the phone is in scope.** The phone keeps two worlds: its personal Órbita store (`LocalStore` project names, `MobileMeetingStore` with no account scope) and the per-account scoped stores (`account-meetings-<scope>`, `AccountCalendar`). This ADR synchronises **account** meetings and the project list; an Órbita capture that is not an account meeting keeps its local `projectName` and is not uploaded. Because the list is one list in the UI, the phone shows account projects and purely local names together, with local-only names marked as not synchronised until the user adopts them. On sign-out or account deletion the account-scoped ids are dropped with the rest of that scope, the recordings move to the personal store as `AccountRecordingMoves` already does, and their projects fall back to names; signing in again re-adopts by name through the same reconciliation.
- **The guarantee, stated precisely.** Eventual consistency, not atomic agreement. With both devices online and signed into the same account, a create, rename, archive or delete is visible on the Mac within about 20 s, from its existing poll, which runs from launch while the private-agenda opt-in is set. On the phone it is visible when the account calendar is opened, which syncs immediately, and otherwise on the periodic job, which Android schedules *no sooner than* every 15 minutes and may defer further under Doze or battery restrictions. The phone is therefore the slower side, and the ADR claims no upper bound on it while the app is in the background. Offline, the change is queued on the device that made it, exactly like meeting mutations, and the UI shows the same pending state the agenda already uses. **Conflicting rename:** last accepted revision wins; the loser receives `409 revision_conflict` with the server row and is parked for the user, never silently discarded. **Rename against delete:** the delete wins, because the rename's `baseRevision` no longer matches; the renaming device shows the project as deleted and offers to recreate it as a new project with a new id.

### 4. Transcript delivery into the Mac library

A completed account recording becomes a normal Mac library session.

- **Trigger:** after each successful agenda sync — which runs from launch, not only while the agenda window is open — for every recording with `status == "completed"` (`account-recording.mjs:359`) and text available, excluding `source == "local-import"` copies, which are the Mac's own exported transcripts and would otherwise loop back into the library (`AccountRecording.source`, `coordinator/src/account-import.mjs`).
- **Idempotency:** keyed by the account recording id. A new optional `accountRecordingID` field on `RecordingSession` is the key, with an index file in the account partition for lookup without scanning the library. A second pass finds the session and does nothing; an interrupted import leaves either nothing or a complete folder, because `session.json` is written last.
- **Shape:** the folder is created under the mapped local project, `transcript.json` is written by `TranscriptStore`, and `transcriptStatus = .completed`. **No new `RecordingSourceKind` case and no new non-optional field:** `sourceKind` is a closed enum and `RecordingStore` silently drops a session it cannot decode, so an older Mac build must still read these folders. Imported sessions use `.calendarMeeting` when the account meeting was created from a local occurrence and `.manual` otherwise; every new field is optional.
- **No audio.** `micFileName` stays non-optional for compatibility and names the file that does not exist; a new optional `audioAvailable: Bool` marks the session as text-only, and playback, mixdown and deletion paths must handle a missing file without failing. The phone keeps its audio until its owner deletes it.
- **Text mapping.** The service publishes one line per turn as `[<h:mm:ss.mmm>–<h:mm:ss.mmm> · <speaker>] text` (`segmentLine`, `account-recording.mjs:371`), which is not the Mac's `speakerLabeledText` shape. The importer parses each line into a `TranscriptSegment` with `start`, `duration = end − start`, `text` and `track = "mic"` (the phone microphone). **The speaker label is provider-specific and must not be mapped blindly:** Deepgram labels are `S${id}` built from its raw, zero-based integer (`account-recording.mjs:409`), while a Speechmatics label is the provider's own string, typically `S1` upwards (`:439-441`). The Mac's `TranscriptSegment.speaker` is zero-based, since it renders `Speaker \(speaker + 1)`. So `speaker = n` for a Deepgram recording, `n − 1` for a Speechmatics one, and `nil` for any other label, with the bracketed prefix left in the segment text so nothing is lost. The provider is already in the agenda payload — `view` sends `provider` and `region` per recording (`account-recording.mjs:27-37`) — and only needs an optional `provider` field on the Mac's `AccountRecording`, with `nil` meaning "do not map the label". A line without a bracketed prefix becomes a segment at offset 0; an unparsable body becomes a single segment holding the whole text, so no transcript is ever dropped for a format surprise. The `Transcript` is written with `sessionID` = the new session's id, `status = .completed`, `source = "account-service"` plus the provider when it is known, `words = nil`, `providerMetadata = nil` (the service publishes no model, request id or audio hash), and `localeUsed = "und"`, because the service records no locale.
- **Event linking and the key for unlinked sessions.** `eventDedupKey` is non-optional, so the importer always supplies one. When the Mac can recompute the account meeting id from one of its own occurrences (`importID(dedupKey, …)`) — which is possible precisely for meetings the Mac itself copied — it uses that real `dedupKey` and the session joins the meeting's history. Otherwise it uses `"account:<accountMeetingId>"` with an `eventSnapshot` built from the account meeting's title and times, the same device the local-capture path already uses with `"local:<id>"`. A phone-created meeting is never matched to a calendar event by title and time.
- **How the project actually shows up.** The workspace resolves a recording's project from the manual decision for its key or from `eventSnapshot.projectId`, not from the folder name (`WorkspaceProjectMeetings.init`, `Sources/HallE/Workspace/WorkspaceModels.swift`). The importer therefore writes an `EventProjectAssignment` row for the session's key with the mapped local slug, and sets `projectId` on the `eventSnapshot` it stores; the folder is placed to match. If the meeting's project later changes on either device, the assignment row is updated on the next import pass and the display follows, while the folder is **not** renamed — the same reason `folderPath` exists: a recording's location cannot be derived from its current title or project. An unmapped project means no assignment row and an unassigned recording, never a guess.
- **Permanence.** Once imported, the transcript lives in the library under the `RecordingStore` guarantee: nothing expires it, and only an explicit user deletion removes it. Deleting the meeting in the cloud, or deleting the whole account under ADR 0007, does not touch it. **No completed recording's audio is ever deleted automatically** — not on the phone, not in R2, not on the Mac. Cloud audio is removed only by the existing explicit paths (meeting delete, recording discard, account delete) and by the one pre-existing exception this ADR does not change: an idle *incomplete* upload, which has no finished recording behind it, is cleaned up after seven days (`STALE_UPLOAD`, `account-recording.mjs:9`).

### 5. API additions, migrations, client changes, tests

| Change | Where |
| --- | --- |
| `GET projects`, `GET projects?since=`, `PUT projects/:id` | `coordinator/src/account-projects.mjs` (new), routed in `account-worker.mjs` |
| `features.projectSync: true` on `GET auth/session` | `coordinator/src/account-auth.mjs:211` |
| Meeting assignment semantics; orphan deletion removed | `coordinator/src/account-meetings.mjs` |
| `account_project_state`, `account_project_mutations`, `account_project_seq`; version triggers | `coordinator/account-sync-projects.sql` (new), `coordinator/account-versions.sql` |
| Retention backfill no longer deletes unused labels | `coordinator/account-retention.sql` |
| New tables joined to the deletion batch | `coordinator/src/account-deletion.mjs` (`meetingTables`, children before parents) |
| Project store, mapping, reconciliation, library importer | `Sources/HallE/Agenda/` and `Sources/HallE/Recording/` |
| `{id, name}` projects, rename, delete, outbox entries | `android/.../AccountProject.kt`, `LocalStore.kt`, `MobileMeetingStore.kt`, Órbita bridge actions |

Tests: cross-account isolation (another user's ids never resolve); replay of a project mutation after a lost response, and a reused `mutationId` with a different body; offline queue across a restart on both clients; concurrent rename from two devices; rename against delete; assignment to a tombstoned project; an empty project surviving a meeting write and a re-applied `account-retention.sql`; first-run reconciliation with duplicate and accent-differing names; library import idempotency, `local-import` exclusion, and a text-only session read by code paths that expect audio. The suites that already cover the neighbouring behaviour are `coordinator/test/account-meetings.test.mjs`, `account-flow.test.mjs`, the workerd smoke script, `Tests/HallETests/AccountAgendaTests.swift` and `android/.../AccountProjectTest.kt`.

### 6. Deleting a project that has meetings

Deletion is explicit and never silently unlabels. `PUT projects/:id` with `deleted: true` returns `409 {"error":"project_in_use","meetings":<count>}` while meetings still reference it. The client then either reassigns those meetings or repeats the call with `{"unassign": true}`, which clears the links and tombstones the project in one batch. Because nothing references a tombstone, it carries only `{id, revision, deleted, seq}` and no name, so a deleted project's name does not linger on the service. On the Mac, the existing "archive" action maps to `archived: true` and stays the default; a real delete is a separate, confirmed action.

### 7. Relationship to ADR 0007 and the private agenda

- Account deletion stays a single D1 batch: the three new tables are added to it, children before parents, and the endpoint remains idempotent on retry.
- Lazy transcripts are unchanged. The library importer reads text through the same `GET meetings/:id/recordings/:rid/transcript` endpoint and the same `AccountTranscriptCache`, so a large transcript stored in R2 is handled by ADR 0007's path with no new code.
- The private-agenda flows keep working: `AccountProject.confirmedCopy` and `importOccurrence` now link to a synchronised project instead of minting a per-account label, and a transcript imported from the Mac (`local-import`) is excluded from library import.
- Clients that predate `features.projectSync` keep working: they send `project: {id, name}` on meeting edits, the service links or creates, and they simply never see renames.

## Rationale

The owner's requirement is symmetric ("always match"), so neither device can be the sole authority: C fails the moment the Mac is off and the phone wants a new project, which is exactly the phone's current behaviour. B reuses the mutation machinery the agenda already has — revision, tombstone, durable receipt, one D1 batch — instead of inventing a second convention, which is the cheapest correct option in the complexity budget. Keeping the existing derived id avoids re-keying rows that staging already holds. F is the only option that satisfies "only transcriptions must be saved": the Mac library is where the owner's product keeps work, and once the text is there, cloud retention stops being a correctness question.

## Consequences

- Three new tables, three endpoints, and a reconciliation step the user sees once per device. No new service, binding, queue or dependency.
- Project names and empty projects stop being garbage-collected, so an account accumulates labels it would previously have dropped; deletion becomes a deliberate act.
- The Mac library gains sessions with no audio. Every code path that assumes `micURL` exists must tolerate its absence; this is the main implementation risk.
- The phone gains rename and delete for projects, which changes the Órbita bridge surface (ADR 0008 counts bridge actions as a reconsideration trigger).
- Calendar-event and series assignments remain Mac-local. The phone will not inherit a project from a Mac calendar rule.

## Security and privacy

- Every row stays keyed by the authenticated `user_id`; project ids are validated as UUIDs exactly as meeting ids are, and all new queries are scoped to the owner.
- Project names are user content: bounded at 120 characters, control characters rejected, never logged. Tombstones keep no name.
- No calendar identifier leaves the Mac: `dedupKey` and iCalUID are hashed with the account partition before use as an account id, as today.
- Imported library files keep the existing `0700`/`0600` permissions used by `AccountTranscriptCache` and `TranscriptStore`.
- Importing into the library copies cloud text onto disk permanently; the privacy settings screen must say so, and the account-deletion copy must state that library copies are not removed.

## Cost and operations

No new paid component. D1 rows and R2 objects are unchanged in kind; project rows are negligible. The extra request per sync is `GET projects?since=`, usually an empty result. Operationally, the reconciliation step is the only moment that needs attention, and it is user-initiated with a preview, so a bad match is visible before it is written. Validation for this work is local and diff-scoped under `docs/ci-policy.md`; nothing here authorises hosted spending or deployment.

## Migration

1. Apply `coordinator/account-sync-projects.sql` and the extended `account-versions.sql` to staging D1 (files remain re-runnable).
2. Deploy the service with `features.projectSync` on; old clients are unaffected.
3. Ship the Mac reconciliation and the library importer behind the existing private-agenda opt-in.
4. Ship the phone project store change; existing bare names are migrated to `{id, name}` on first launch by adopting matched account ids and minting UUIDs for the rest.
5. Re-apply `account-retention.sql` to confirm it no longer deletes unused labels.

## Rollback

Each step reverses independently. The service change is additive: reverting the Worker leaves the new tables unused and old clients unaffected. The Mac importer is reverted by shipping the previous build; the imported folders stay readable, because they use no new enum case and no new required field. The phone store migration keeps the names it started from, so a downgrade keeps the local list intact. Nothing here deletes user data, so no rollback step has to restore anything.

## Reconsideration triggers

- A second real user, or any project shared between accounts: the ownership model changes.
- Project counts large enough that a full list or forever-tombstones stop being negligible.
- The owner decides the phone should receive audio after all, or that audio must be deleted automatically somewhere.
- A Google or Outlook calendar mirror lands, which would make event-level and series-level assignment synchronisation meaningful.
- Measured sync lag that misses the stated 20 s / 15-minute envelope, or conflict resolution that users find surprising in practice.

## Open owner decisions found while writing this

1. Does "delete a project" on the Mac mean archive (today's behaviour) or a real tombstone? This ADR offers both and defaults to archive.
2. Should `archived` be a shared account property or a per-device view?
3. May the phone delete a project that the Mac created, including its meeting links?
4. Should imported library sessions be filed under the project folder immediately, or into an inbox folder until the owner confirms the project?
5. Confirmation that cloud audio is never deleted automatically — including after transcription succeeds and after a transcript has reached the Mac library.
6. Should an Órbita capture that is not an account meeting be uploaded for transcription too, or does "the phone's recordings" mean only account meetings? This ADR assumes the latter.
7. Whether "projects always match" is satisfied by project records and meeting links alone. This ADR keeps per-event and per-series assignments Mac-local, because the two devices cannot name the same calendar event (UNKNOWN which calendars are in use); if the owner expects a project chosen for a calendar event on the Mac to appear on the phone's view of that event, that is a different, larger decision.
