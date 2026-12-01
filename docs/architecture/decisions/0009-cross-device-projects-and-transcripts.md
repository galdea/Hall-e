# 0009 — Cross-device projects and transcripts through the account service

Date: 2026-12-01. Status: **Proposed.** Revised 2026-12-01 after an independent architecture review (verdict *accept-with-conditions*). That review came from the same model family as the author, so it **does not discharge** the `AGENTS.md` independent cross-provider review gate, which is still owed on this revised text. The owner decisions quoted below are inputs, not an acceptance of this design.

**Dependencies.** This ADR cannot be implemented before ADR 0008 and PR #8 (`origin/feat/orbita-on-main`, `8d8ca3c`) land on `main`: it changes the Órbita bridge surface, the Android account outbox and `AccountProject.kt`, none of which exist on `main`. If PR #8 changes the bridge action set or the account-scoped store layout, sections 1, 3 and 4 must be re-checked before coding.

Base: `main` at `eb517fb`. Android paths are cited at `origin/feat/orbita-on-main` and abbreviated `android/.../X.kt` for `android/app/src/main/java/app/halle/companion/X.kt`; ADR 0008 lives on that branch and is absent here. `coordinator/account-sync-projects.sql`, `coordinator/src/account-projects.mjs` and `coordinator/wrangler.account.production.jsonc` are proposed files that do not exist yet.

## Context

The owner wants one thing from the second device: **the transcription**. Audio may stay on the phone. The route is the cloud account service (phone uploads audio → the service transcribes with Deepgram or Speechmatics → the text reaches the Mac), not the encrypted phone-to-Mac relay that ADR 0008 deliberately left undecided. On top of that, **projects on the phone and projects on the computer must always match**: a project created on either device appears on the other, and renames and deletions propagate.

Neither property exists today. Projects are three unrelated stores, and account transcripts never enter the Mac library.

### Owner decisions taken as input (2026-12-01)

1. Only transcriptions must be preserved; audio files do not matter, and the Mac needs no audio.
2. The delivery route is the cloud account service.
3. App projects and computer projects must always match, including renames and deletes.
4. One consolidated phone app, Spanish UI for now (ADR 0008). The Mac stays the primary product.

### Gating question the owner must answer first: which phone recordings travel

**This ADR delivers the owner's goal only under the wide reading below.** The narrow reading leaves the owner's daily recording flow outside the route entirely, so the question is stated here rather than buried in a list of open items.

Verified: on `origin/feat/orbita-on-main` the Órbita bridge's capture, trash, play, note and project actions all run against the personal `LocalStore` / `MobileMeetingStore` (`MainActivity.kt:218`, `:241`, `:549`, and the surrounding action table). The upload queue and the recording submission live in `AccountCalendar.kt`, which the bridge reaches **only** through the single native `accountCalendar` action (`MainActivity.kt:270`). A capture made the ordinary way is therefore never uploaded.

- **Narrow:** only recordings made inside an *account meeting* are uploaded and transcribed. What the owner loses: the normal Órbita capture — the way they actually record — never produces a transcript on the Mac. Projects would match while recordings did not, which is half of what decision 3 asks for. The phone would also keep two project worlds in one list.
- **Wide (recommended default):** every phone capture is an account meeting, so every recording is uploaded. This requires unifying `MobileMeetingStore` with the account-scoped store (`account-meetings-<scope>`), which is a larger change than this ADR and needs its own sizing and, if it changes the phone's storage model, its own ADR. It is a **prerequisite slice** the owner must schedule, not something this ADR performs.
- **Deferred:** ship the project registry and the Mac importer now (this ADR), decide the capture scope afterwards.

This ADR is written so that it is correct under either reading: it synchronises the project registry for the whole account and imports every completed account recording. Under the narrow reading the set of account recordings is simply smaller. Nothing in sections 1–6 has to change when the wide reading is adopted.

**Out of scope.** The 20 recordings already sitting unsent on the owner's phone (5 real meetings, 4.27 h, debug build, backed up once) are handled by a separate Mac import slice, not by this ADR.

## Verified facts

**The Mac does not keep projects in SQLite.** A `Project` is a slug `id`, a display `name`, aliases and `isArchived`, persisted as JSON in `aliases.json` by `AliasStore` (`Sources/HallE/Intelligence/Project.swift:37`, `Sources/HallE/Intelligence/AliasStore.swift`, `Sources/HallE/Support/AppPaths.swift:46`). `halle.sqlite` holds only *references* to that slug: `event_project_assignment(dedupKey, projectId)` and `recurring_project_assignment(seriesId, effectiveFrom, projectId)` (`Sources/HallE/Persistence/AppDatabase.swift`, migrations `v4` and `v6`), plus the `project_*` knowledge tables (`v3`). A stored `projectId` may legitimately be a historical display name: resolution goes through `AliasStore.project(resolving:)` and `Project.matchesReference` (`Project.swift:51`).

**The Mac has no project deletion.** `AliasStore` exposes `update`, `updateThrowing` and `createProject`, and no removal; "deleting" a project means `isArchived = true`, which hides it from pickers and suggestions (`WorkspaceModels.swift:200`, `MeetingProjectChooser.swift:23`, `ProjectAssignmentStore.swift:69`). A rename keeps the old display name as a `.projectName` alias, and a duplicate name is rejected (`AliasStore.updateThrowing`).

**The Mac recording library is files, not a table.** Each recording is a folder with `session.json` under `AppPaths.recordingsDir`, read by `RecordingStore.sessions(in:)`; the transcript is `transcript.json` beside it (`Sources/HallE/Recording/RecordingStore.swift`, `Sources/HallE/Transcription/TranscriptStore.swift`). `RecordingStore` documents that recordings are kept indefinitely and that the only removal path is an explicit user action. A session that fails to decode is silently skipped; `micFileName` is non-optional and `sourceKind` is a closed enum (`RecordingSession.swift:28`).

**The phone keeps projects as bare names.** `LocalStore` stores a `Set<String>` of project names under `projects` and a per-device-event name under `project:$eventKey`; `addProject` trims to 80 characters and there is no rename and no delete (`android/.../LocalStore.kt`). `MobileMeeting.projectName` is a nullable string (`MobileMeetingStore.kt`). In the account scope the phone already models a project properly: `AccountProject(id: UUID, name: String)` validates a non-blank name of at most 120 characters with no control characters, and `AccountProject.read` requires a canonical UUID string (`android/.../AccountProject.kt`).

**Neither client's outbox can carry a project mutation as it stands.** The Mac's `AgendaMutation` is meeting-shaped — it holds an `AccountMeeting` plus a `projectChanged` flag (`Sources/HallE/Agenda/AccountAgenda.swift:112-123`) — and Android stages meeting-shaped JSON (`stageProject`, `meetingRequest`, `AccountProject.kt:28-39`). A project queue is new work on both clients whichever protocol is chosen; "it reuses the meeting outbox" is **not** available as a justification.

**Device event keys do not travel.** Android's `eventKey` is `"$calendarId:$eventId"` from `CalendarContract` (`MeetingOccurrence.kt`); the Mac's `dedupKey` is `ical:<iCalUID>@<instant>` or a hash of title/times/URL (`Sources/HallE/Sync/EventDeduplicator.swift:18`). They cannot be compared, and the Mac already hashes `dedupKey` with the account partition before anything leaves the machine (`AccountCalendarCache.importID`, `AccountAgenda.swift:271`).

**The account service has labels, not projects.** `account_projects(user_id, id, name)` and `account_meeting_projects(user_id, meeting_id, project_id)` (`coordinator/account-projects.sql`). A label is written only as a side effect of an accepted meeting mutation, `ON CONFLICT(user_id,id) DO NOTHING` — so **a rename never propagates** — and the same code path deletes every label no meeting references (`projectWrites` in `coordinator/src/account-meetings.mjs`). `coordinator/account-retention.sql` repeats that deletion as a re-runnable backfill. There is no project revision, no tombstone, and no project endpoint.

**A project identity mapping already exists in one direction.** `AccountProject.confirmedCopy` derives the account project id from the Mac slug: `importID("local-project:" + project.id, origin, userId)`, a UUIDv4-shaped SHA-256 of the account partition and that string (`AccountAgenda.swift:8-22`, `:271`). Android treats the id as an opaque `UUID` and never derives one from a name.

**A mismatched project id is already a visible, non-destructive outcome.** `AccountCalendarCache.acknowledge` sets `conflict = true` on the pending mutation when the accepted `project?.id` differs from the one sent (`AccountAgenda.swift:240-246`), and Android has `projectSelectionAccepted` for the same purpose (`AccountProject.kt:51-53`). Neither client silently accepts a substituted project, and neither loses the edit.

**Meetings already have the machinery projects lack:** `revision`, a `deleted` tombstone, `last_mutation`, and durable idempotency receipts in `account_meeting_mutations` (whose `meeting_id` is `NOT NULL`), applied inside one D1 batch (`coordinator/account-meetings.sql`, `putMeeting`). `GET meetings` is gated by an opaque random `version` per user, regenerated by triggers (`coordinator/account-versions.sql`); `since=` means "unchanged or the whole list", not a cursor.

**A sibling table keyed by `blob_id` is the established way to add a per-recording fact.** `account_recording_transcripts(blob_id, bytes)` does exactly that, and is written in the same conditional batch as the recording update using `INSERT … SELECT … WHERE blob_id=? AND claim=?` (`account-recording.mjs:671-680`). `ALTER TABLE … ADD COLUMN` is not re-runnable and is not used.

**The service deletes transcripts it is told to delete.** `disposeOne` sets `transcript=NULL` and removes the R2 objects for any recording whose meeting is not live (`liveMeeting`, `account-recording.mjs:11-12`, `:568-585`), and `discard` does the same for a `review` or `failed` recording at the owner's request (`:290-300`). Nothing today records whether the text ever reached the Mac.

**Account transcripts stop at the agenda.** `AccountAgendaModel` fetches `GET meetings?transcripts=lazy`, caches text per recording in `AccountTranscriptCache`, and shows it inside the private-agenda view only. Nothing writes it into `AppPaths.recordingsDir`. Lazy transcripts and `GET meetings/:id/recordings/:rid/transcript` come from ADR 0007.

**Sync cadence today:** `AppDelegate.swift:105` starts `AccountAgendaModel.periodicSync()` at launch, and it loops every 20 s while the private-agenda opt-in is set (`AccountAgendaModel.swift:445`) — it is not bound to the agenda window being open. Android runs `AccountSync` on opening the account calendar and from a persisted periodic job every 15 minutes on any network (`AccountSyncJob.kt:86`, `:96`).

**Transcript text and statuses.** A finished job is `status: "completed"` with inline text under 512 KiB and stored text above it (`account-recording.mjs:359`, `:6`); an uncertain or oversize outcome is `status: "review"` with a detail. The published text is one line per turn, `[<h:mm:ss.mmm>–<h:mm:ss.mmm> · <speaker>] text`, with either part omitted when the provider did not supply it (`segmentLine`, `:371`). That is not the Mac's own export shape, `[hh:mm:ss] Speaker N: text` (`Transcript.speakerLabeledText`). An idle incomplete upload is cleaned up after seven days (`STALE_UPLOAD`, `:9`).

**A recording without a calendar event already has a pattern.** `RecordingSession.eventDedupKey` is non-optional and `RecordingStore.EventIndex` keys on it, so a session invents one: a local capture writes a `local_capture_event` row and uses `dedupKey = "local:<id>"` with a matching `eventSnapshot` (`Sources/HallE/Recording/CallCaptureModels.swift:171-205`).

**Schema convention:** `coordinator/account-*.sql` files are applied in alphabetical order and are written to be re-runnable (`CREATE TABLE IF NOT EXISTS`, idempotent backfills).

## Classification (constitution fields not already covered above)

`docs/architecture/PROJECT_PROFILE.md` is a historical snapshot, superseded on 2026-10-20, so the fields the constitution requires are recorded here for this decision.

- **Purpose and users:** one owner, two devices; a personal meeting record. Application-first, not content-first.
- **Workflows touched:** choose a project, record on the phone, read the transcript on the Mac, file it under its project.
- **Read/write pattern and concurrency:** overwhelmingly read; writes are a handful of project mutations and meeting edits a day, from at most two devices, which can both be offline. Contention is rare but must be correct when it happens.
- **Transactions:** a project write and the version bump must be atomic; D1 gives that with one batch, as meetings already use. Nothing needs a transaction spanning devices.
- **Offline:** required on both clients; a project queue is new on both (see verified facts).
- **Data ownership:** every row is keyed by one authenticated user; there is no sharing and no tenancy.
- **Integrations:** Deepgram or Speechmatics through the service; no calendar provider is involved in this decision.
- **Deployment, budget, scale:** Cloudflare Workers, D1 and R2, already in use; no new component; single-user scale (see ADR 0010 for cost).
- **Maintenance capacity:** one owner with agent assistance, which argues for the smallest protocol that is correct.
- **Lifespan:** the Mac product is the long-lived part; the service is a transport.
- **Likely changes in twelve months:** a Google or Outlook calendar mirror; more than one real user; the phone-to-Mac relay of ADR 0008; UNKNOWN whether any of them happens.

## Assumptions

- Project counts stay small (tens, not thousands), so the full project list is always an acceptable payload and tombstones can be kept forever. This assumption is what removes the need for a cursor.
- The owner is the only account for the foreseeable rollout (ADR 0010), so cross-user project sharing is out of scope.
- The phone will gain rename, archive and delete for projects as part of this work; today it has none of them.
- A transcript that reached the Mac library is the durable copy — **conditional on the Mac library actually being backed up**, which is UNKNOWN (below).

## Unknowns (do not invent)

- UNKNOWN: which calendars the owner's meetings actually live in (Google vs Outlook/Teams). Event-level propagation depends on it.
- UNKNOWN: expected number of projects per account.
- UNKNOWN: whether anyone other than the owner will ever sign in.
- UNKNOWN: preferred transcription provider and region for the service (ADR 0010).
- UNKNOWN: **whether `AppPaths.recordingsDir` is covered by Time Machine or any other backup.** This ADR makes the Mac library the sole durable copy of a transcript; if it is not backed up, a disk failure loses the text that the cloud has already been told it may delete. The owner must confirm this before the cloud-audio retention option in section 7 is enabled.
- UNKNOWN: whether the owner wants `archived` to be a shared account property or a per-device view (open decision 2; this ADR takes shared as a provisional default and says why).

## Options

### Project synchronisation

| Option | Summary | Cost | Risk |
| --- | --- | --- | --- |
| A. Do nothing | Keep labels derived from meetings | None | Fails owner decision 3: renames never propagate and empty labels are deleted |
| B. Per-project records with per-row revision, name uniqueness and compare-and-set | One state table, a unique name key, two endpoints | Small: one table, one index, two endpoints, three client surfaces | A new sync surface; first-run reconciliation is the hard part |
| B′. Per-project records **plus** a seq cursor and per-mutation receipt table | B with `since=` paging and durable idempotency receipts | Medium: three tables, a cursor, receipts | Rejected below: the receipts are redundant once creates adopt by name, and the cursor contradicts the "full list is cheap" assumption |
| C. One registry document per user with a single revision and compare-and-set on `PUT` | One row holding the whole list; client merges by id on 409 | Smallest protocol | Rejected below: the server needs per-project rows anyway, and a document CAS turns every ordinary two-device edit into a merge |
| D. Mac-authoritative directory | The Mac pushes `aliases.json`; the phone may only choose | Small | The phone cannot create a project offline, which it does today; a Mac that is off blocks the phone |
| E. Phone-to-Mac encrypted relay for projects | Reuse the pairing relay | Medium | Excluded by owner decision 2 and by ADR 0008, which requires its own ADR for that relay |

**Why not C.** The service must keep a row per project regardless: `account_meeting_projects` has a foreign key to `account_projects(user_id, id)`, the name-uniqueness rule in section 1 needs an index, and "is this project still in use?" and "is this id a tombstone?" are row questions asked on the meeting write path. A registry document would therefore sit *on top of* the rows it was meant to replace, not instead of them. It also widens every conflict: with one revision for the whole list, a phone that renames project X offline while the Mac creates project Y collides, and the client must merge; with per-row revisions the two writes simply both succeed. Per-row `revision` is one `INTEGER` column and buys precise conflicts, which at two devices is the difference between "never see a conflict" and "see one on every concurrent day".

**Why not B′.** The reviewer was right that three tables, a `seq` cursor and a receipt table are heavier than tens of projects deserve. Both extras are removable:

- The **cursor** is unnecessary because this ADR already assumes the full list is cheap, and `account_calendar_versions` already gives a free "nothing changed" gate for the whole account. `GET projects` returns everything, tombstones included.
- The **receipts** are unnecessary because, with the name rule in section 1, *every project mutation is naturally idempotent on retry*. A replayed create whose name is taken returns `409 name_taken` with the existing record, which is exactly what the client wanted; a replayed rename, archive or delete fails `baseRevision` and returns `409 revision_conflict` carrying the server row, in which the client sees its own change already applied and clears the queue entry. Meetings need `account_meeting_mutations` because a meeting create has no natural key; a project create does.

### Transcript delivery to the Mac

| Option | Summary | Cost | Risk |
| --- | --- | --- | --- |
| F. Import completed account recordings into the Mac library, with a server-side delivery flag | A new importer writes a normal recording folder with `transcript.json` and no audio, then marks the recording delivered | Medium: library invariants must hold with no audio file | Library code that assumes audio exists |
| G. Import with no delivery record | As F without the flag | Smaller | Rejected: a phone-side delete before the Mac polls destroys the only copy, and deleting an imported session on the Mac re-imports it forever |
| H. Keep the agenda-only view | Status quo | None | The owner's real product, the library, never receives the transcription |
| I. Import and also pull the audio | F plus audio download | Larger transfer, R2 egress, more storage | Contradicts owner decision 1; no benefit stated |

## Decision

**B and F.**

### 1. Project identity and the name rule

An account project is a UUIDv4-shaped id scoped to `user_id`, as `account_projects` already is. Ids are opaque; **names are never keys**, but a *normalised name key* is unique among live projects, which is what makes first synchronisation converge.

- **Uniqueness rule.** The Worker computes `nameKey` from the display name — trim, Unicode NFKD, combining marks removed, casefold, internal whitespace collapsed — and stores it on the state row. A partial unique index enforces one live project per key per user. A create whose key is taken returns **`409 {"error":"name_taken", "project": <existing record>}`**, and the client **adopts** that record instead of minting a second one. Normalisation lives in the Worker because SQLite's `lower()` is ASCII-only and cannot casefold or decompose; SQL only guarantees the uniqueness of whatever key the Worker wrote.
- **Rename to a taken name** returns the same `409 name_taken`. The client offers two concrete actions: choose another name, or merge (reassign the meetings, then delete the now-empty project — section 6). Nothing merges automatically, because a merge moves meetings between projects.
- **A create that matches an archived project** returns `409 name_taken` with the archived record. Archived rows stay live rows, so they keep their key; the client adopts the record and un-archives it. This is the behaviour the owner expects from typing a name they used last year.
- **A tombstone releases the key and keeps no name** (section 6).
- **One device can already hold two projects that normalise to one key.** The Mac rejects duplicate *display* names but not "Café" against "Cafe"; the phone's `LocalStore` is a plain `Set<String>` and rejects neither "Obra" nor "obra". Pushing the second of such a pair would "adopt" the first, making the local→account map many-to-one and quietly merging two projects. The reconciliation preview therefore **detects colliding local keys before anything is pushed** and requires the user to merge or rename them first; the push does not start while a collision is outstanding. This is the one case the name rule cannot resolve on its own, because both sides are local.
- **Normalisation is one algorithm in three languages** — JavaScript in the Worker, Swift on the Mac, Kotlin on the phone — and a disagreement between them is a silent duplicate or a silent merge. A shared table of test vectors (accents, casefolding beyond ASCII, NFKD-separable characters, full-width forms, internal and trailing whitespace, the empty result) is committed once and asserted by all three test suites. The Worker's output remains the only key ever stored.
- **The stored map is the only source of truth for the local↔account pair.** The Mac keeps `{accountId, localSlug}` in a new `projects` array inside the per-account cache file that `AccountCalendarCache` already partitions by origin and user. `AccountProject.confirmedCopy` must change: today it derives the id from the slug every time (`AccountAgenda.swift:15`), so after a project has been adopted from the service it would send a *different* id. The new rule is **look up the map first; derive only when the slug has no pair yet**, and write the derived id into the map.
- **Mac-originated creation** derives its first id as `importID("local-project:" + slug, origin, userId)`, so every project already pinned in staging keeps the id it has. **Phone-originated and service-originated:** a fresh `UUID.randomUUID()`. The phone stores `{id, name}` keyed by id, and `MobileMeeting.projectName` gains a sibling `projectId` (the name stays for display and for meetings written by older builds).
- A local slug is never sent to the service, and an account id is never used as a Mac slug: the Mac creates a slug with `AliasStore.stableSlug` on first adoption and records the pair.

### 2. Sync protocol

New SQL file `coordinator/account-sync-projects.sql` (alphabetically after `account-stored-transcripts.sql`, before `account-versions.sql`), re-runnable:

```sql
-- Names stay in account_projects, so the foreign key from account_meeting_projects is untouched.
-- name_key is NULL exactly for tombstones, which therefore hold no name anywhere.
CREATE TABLE IF NOT EXISTS account_project_state (
    user_id  TEXT NOT NULL,
    id       TEXT NOT NULL,
    revision INTEGER NOT NULL CHECK (revision > 0),
    deleted  INTEGER NOT NULL CHECK (deleted IN (0, 1)),
    archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
    name_key TEXT,
    PRIMARY KEY (user_id, id),
    CHECK ((deleted = 1) = (name_key IS NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_project_name_key
    ON account_project_state(user_id, name_key) WHERE deleted = 0;

-- Idempotent backfill. SQLite cannot casefold or decompose, so it writes a provisional ASCII key
-- and, for an already-colliding pair, a key no valid name can produce: U+001F is rejected in names
-- (AccountProject.kt rejects control characters; the Worker applies the same bound).
INSERT INTO account_project_state(user_id, id, revision, deleted, archived, name_key)
SELECT p.user_id, p.id, 1, 0, 0,
       CASE WHEN p.id = (SELECT MIN(q.id) FROM account_projects q
                         WHERE q.user_id = p.user_id AND lower(trim(q.name)) = lower(trim(p.name)))
            THEN lower(trim(p.name))
            ELSE lower(trim(p.name)) || char(31) || p.id END
FROM account_projects p
ON CONFLICT(user_id, id) DO NOTHING;
```

**The backfill's key is ASCII-only and the Worker's is not**, so a label named "Café" is backfilled as `café` where the Worker would compute `cafe`. Two consequences, both stated rather than hoped away:

- Production starts from an empty database (ADR 0010), so **the backfill only ever runs against staging's two synthetic accounts**. It exists to keep the file re-runnable and to keep staging working, not to migrate real data.
- Waiting for "the first rename" to repair a key would never fire for a project nobody renames. The Worker therefore performs a **one-pass re-key on startup of the projects module**: for each state row whose `name_key` does not equal the Worker's normalisation of the current `account_projects.name`, recompute it; on a unique-index collision, leave the row with its provisional key and report the pair, which reconciliation then surfaces as a merge offer. The pass is idempotent and is a no-op on an account that has none.

A backfilled or provisional row is in every other respect a normal, visible project. Nothing is deleted and nothing is silently renamed.

Appended to `coordinator/account-versions.sql`, which already uses `CREATE TRIGGER IF NOT EXISTS`:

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

- **`GET projects`** returns `{projects: [{id, name, revision, deleted, archived}]}` — the whole list, tombstones included, no cursor. Tombstones carry `name: null` and are retained indefinitely; at the assumed scale the bytes are irrelevant, which removes any "tombstone expired while a device was offline" failure mode. The request is gated by the existing account `version`, so an unchanged account costs one cheap round trip.
- **`PUT projects/:id`** takes `{baseRevision, name?, deleted?, archived?}`. `baseRevision: 0` creates. A mismatch returns `409 {"error":"revision_conflict", "project": <server row>}`; a taken key returns `409 {"error":"name_taken", "project": <existing>}`; a delete with meetings attached returns `409 {"error":"project_in_use", "meetings": <count>}`. The write and the version bump are one D1 batch. **There is no mutation-receipt table and no `mutationId`:** every outcome above is idempotent on replay, because a create adopts by name and an edit's `baseRevision` no longer matches once it has been applied. **The client rule that makes this safe:** on a `409`, compare the returned row to the change that was intended. If it already carries that change, the earlier attempt landed and the queue entry is cleared. If it carries something else, another device wrote in between, and the entry becomes a parked conflict for the user — never a silent clear. Without that comparison, "idempotent on replay" would swallow an interleaved write, which is exactly what the receipt table would have prevented; with it, the receipts buy nothing.
- **Meeting assignment** keeps the existing `project` field on `PUT meetings/:id`, with changed semantics: a known live id links; the supplied `name` is ignored, since the project record owns the name; an **unknown id whose name key is taken adopts the existing project** and returns it, rather than creating a second record; an unknown id with a free name creates the project at revision 1; a **tombstoned id is never resurrected** — the write consults `account_project_state` first, the edit is accepted and the response carries `project: null`. Both clients already surface a substituted id as a conflict rather than accepting it silently (`acknowledge`, `projectSelectionAccepted`).
- **The orphan deletion is removed** from `projectWrites` in `coordinator/src/account-meetings.mjs` and from `coordinator/account-retention.sql` (the statement becomes a no-op comment; the file stays re-runnable). Without this, an empty project disappears on the next meeting write or schema apply, and "always match" breaks.
- **Calendar-event and recurring-series assignments are not synchronised.** `event_project_assignment` is keyed by a Mac `dedupKey` and `recurring_project_assignment` by an iCalUID; the phone reads `CalendarContract` with numeric ids and sees different calendars (UNKNOWN which). What crosses the wire is the project record and the account meeting's link. When the Mac copies a local occurrence, `importOccurrence` already carries the confirmed project into the account meeting, and that is the whole propagation path. See open decision 6.

### 3. First synchronisation and the "always match" guarantee

Reconciliation runs once per account per device, behind an explicit "Sincronizar proyectos" step with a preview of what will be created and adopted.

**Both devices follow the same three steps: pull, adopt by name, push only what is left.** The name rule in section 1 makes this converge *by construction*: two devices reconciling at the same time, or offline and later, cannot mint two records for one name, because the second create is answered with `409 name_taken` carrying the first record, which the client adopts.

- **Mac:** `GET projects`. An account project whose `nameKey` matches an unmapped local `Project` adopts it — the pair is written to the map, nothing is pushed. An account project with no match creates a local `Project` via `AliasStore.stableSlug` with the account's name. Only then are unmatched local projects pushed at their derived id; a `409 name_taken` is an adoption, not an error. Archived projects are pushed only when an account meeting already references them.
- **Phone:** the same order, pushing a fresh `UUID.randomUUID()` for each unmatched name, adopting on `409 name_taken`.
- **The stored map is authoritative afterwards**, not re-derived. Once a pair is written, a local rename never changes the account id and an account rename never changes the slug.
- **A reconciliation receipt** is written outside the account cache partition (so sign-out does not erase it): one line per project recording *adopted existing id* / *created on service* / *created locally*, with both identifiers and the timestamp. A wrong adoption is reverted by replaying the receipt: unbind the pair, archive the local copy, create a new project. Without the receipt a first sync is not undoable, which is the one irreversible step in this ADR.
- **The rare genuine collision.** Two different projects can legitimately share a normalised name — "Obra" on the Mac and "obra" on the phone meaning different things. The name rule merges them, which is the *correct* default at this scale but is not always what the owner wants. The preview is where that is caught: it shows every adoption before anything is written, and the receipt is how it is undone afterwards. The Mac additionally cannot hold two local projects with one name (`AliasStore.updateThrowing`), so an incoming account name that duplicates an already-mapped local project is created with a disambiguated *display* name and flagged; the suffix is local and is never pushed.
- **An incoming tombstone** cannot delete a Mac project: `AliasStore` has no removal, and the slug is still referenced by `event_project_assignment`, `recurring_project_assignment`, the `project_*` knowledge tables and existing recording folder names. The Mac sets `isArchived = true` and unbinds the pair, so the project disappears from pickers and suggestions exactly as a local archive does, while every historical reference keeps resolving. "Match" after a delete means both devices stop offering the project, not that the Mac erases its history. The phone removes the project from its list and leaves `projectName` on past meetings for display.
- **Empty projects** are synchronised and kept. **Archived** travels as a shared boolean (open decision 2): the phone and the Mac both hide archived projects from the picker and both still show them on meetings that use them.
- **What on the phone is in scope.** This ADR synchronises the account project list and account meetings. Under the narrow reading of the gating question, an Órbita capture that is not an account meeting keeps its local `projectName`, is not uploaded, and its name appears in the one UI list marked as not synchronised until the user adopts it. Under the wide reading that second world disappears. On sign-out or account deletion the account-scoped ids are dropped with the rest of that scope, the recordings move to the personal store as `AccountRecordingMoves` already does, and their projects fall back to names; signing in again re-adopts by name through the same reconciliation.
- **The guarantee, stated precisely.** Eventual consistency, not atomic agreement. With both devices online and signed into the same account, a create, rename, archive or delete is visible on the Mac within about 20 s, from its existing poll, which runs from launch while the private-agenda opt-in is set. On the phone it is visible when the account calendar is opened, and otherwise on the periodic job, which Android schedules *no sooner than* every 15 minutes and may defer further under Doze or battery restrictions. **The phone is the slower side and this ADR claims no upper bound on it while the app is in the background.** Offline, the change is queued on the device that made it, in a new project queue, and the UI shows the same pending state the agenda already uses. **Conflicting rename:** last accepted revision wins; the loser receives `409 revision_conflict` with the server row and is parked for the user, never silently discarded. **Rename against delete:** the delete wins, because `baseRevision` no longer matches; the renaming device shows the project as deleted and offers to recreate it as a new project with a new id.

### 4. Transcript delivery into the Mac library

A completed account recording becomes a normal Mac library session, and the service is told when that has happened.

**The delivery record.** One new sibling table, modelled on `account_recording_transcripts`:

```sql
CREATE TABLE IF NOT EXISTS account_recording_delivery (
    blob_id          TEXT PRIMARY KEY NOT NULL,
    delivered_at     INTEGER,
    audio_removed_at INTEGER,
    CHECK (delivered_at IS NOT NULL OR audio_removed_at IS NOT NULL)
);
```

Both columns are nullable because the two facts are independent: retention option (c) in section 7 removes audio *before* any delivery, so it writes a row with `delivered_at` still NULL. The CHECK keeps a row from existing for no reason.

`POST meetings/:id/recordings/:rid/delivered` is idempotent — it sets `delivered_at` once and returns the row thereafter — and the Mac calls it **after** `session.json` is written. `view` reports `delivered` per recording so both clients can see it. The table joins the account-deletion batch (`meetingTables` in `coordinator/src/account-deletion.mjs`, children before parents) and is removed with the recording it describes.

That one server-side flag covers all three failure modes the reviewer raised, so **no second Mac-side ledger is introduced**:

- **Loss.** Both clients refuse to delete a meeting, and the owner's phone refuses to discard a `review` or `failed` recording, while any of its recordings has text and no `delivered_at`; the warning names the recording and offers to wait. The residual window — text exists, the Mac has not polled yet, the owner overrides the warning — is accepted and stated, not claimed away.
- **Resurrection.** The importer skips any recording that already has `delivered_at`, so a session the owner deleted from the library is never re-imported. This replaces the previous draft's "a session with this id exists" test, which deleting that session defeated.
- **Cache clearing.** The flag lives on the service, so signing out or clearing the account partition cannot lose it. The local library scan by `accountRecordingID`, not the account cache, is the **authoritative local** check, used as a second guard for an import that completed before its `delivered` call did.

One window survives and is closed deliberately: a session imported, then deleted by the owner, *before* the `delivered` call was acknowledged — offline, say — would otherwise be re-imported. The call is therefore **queued durably** at the moment `session.json` is written, in the same place the project queue lives, and is retried until acknowledged; deleting the library session does not cancel it, because the point of the flag is that the Mac once had the text. Only an acknowledged `delivered` or an acknowledged failure removes the queue entry.

**Row state after the audio is gone.** When cloud audio is removed under the retention option in section 7, `audio_removed_at` is set, the R2 audio objects are deleted, and the `account_recordings` row stays at `status = 'completed'` with its transcript intact — it is not a `disposing` row and the cron must not treat it as one. Only a meeting delete, a discard or an account delete removes the row and the text.

**The importer.**

- **Trigger:** after each successful agenda sync — which runs from launch, not only while the agenda window is open — for every recording with `status == "completed"`, text available and no `delivered_at`, excluding `source == "local-import"` copies, which are the Mac's own exported transcripts and would otherwise loop back (`AccountRecording.source`, `coordinator/src/account-import.mjs`).
- **`review` text is never discarded and never imported silently.** A `review` recording holds real text whose outcome the service called uncertain or oversize. It is shown in the agenda with its detail and an explicit "importar de todos modos" action; taking it imports the session and sets `delivered_at` exactly as a completed one does. The importer never auto-imports it, and the delete warning above covers it, so the text cannot be discarded by accident.
- **Idempotency:** `delivered_at` on the service, plus a new optional `accountRecordingID` field on `RecordingSession` scanned from the library. An interrupted import leaves either nothing or a complete folder, because `session.json` is written last.
- **Shape:** the folder is created under the mapped local project, `transcript.json` is written by `TranscriptStore`, and `transcriptStatus = .completed`. **No new `RecordingSourceKind` case and no new non-optional field:** `sourceKind` is a closed enum and `RecordingStore` silently drops a session it cannot decode, so an older Mac build must still read these folders. Imported sessions use `.calendarMeeting` when the account meeting was created from a local occurrence and `.manual` otherwise; every new field is optional.
- **No audio.** `micFileName` stays non-optional for compatibility and names a file that does not exist; a new optional `audioAvailable: Bool` marks the session text-only. Playback, mixdown, export, re-transcription, deletion **and `RecordingRecovery.reconcileInterruptedCaptures`** must handle the missing file without failing; that last one reads `session.micURL` for every session in the library on every pass (`RecordingRecovery.swift:26-34`) and is the path most likely to be missed.
- **Text mapping.** The importer parses each `[<start>–<end> · <speaker>] text` line into a `TranscriptSegment` with `start`, `duration = end − start`, `text` and `track = "mic"`. **The speaker label is provider-specific and must not be mapped blindly:** Deepgram labels are `S${id}` from its raw, zero-based integer (`account-recording.mjs:409`), while a Speechmatics label is the provider's own string, typically `S1` upwards (`:439-441`); the Mac's `TranscriptSegment.speaker` is zero-based, since it renders `Speaker \(speaker + 1)`. So `speaker = n` for Deepgram, `n − 1` for Speechmatics, and `nil` for any other label, with the bracketed prefix left in the segment text so nothing is lost. The provider is already in the agenda payload (`view` sends `provider` and `region`, `:27-37`) and only needs an optional `provider` field on the Mac's `AccountRecording`, `nil` meaning "do not map". **This mapping has never been exercised against live provider output, because staging has never run a real provider; ADR 0010 phase 1a verifies it against one real job before it is relied on.** A line without a bracketed prefix becomes a segment at offset 0; an unparsable body becomes a single segment holding the whole text, so no transcript is ever dropped for a format surprise. The `Transcript` is written with `sessionID` = the new session's id, `status = .completed`, `source = "account-service"` plus the provider when known, `words = nil`, `providerMetadata = nil` and `localeUsed = "und"`, because the service records no locale.
- **Event linking.** `eventDedupKey` is non-optional, so the importer always supplies one. When the Mac can recompute the account meeting id from one of its own occurrences (`importID(dedupKey, …)`) it uses that real `dedupKey` and the session joins the meeting's history. Otherwise it uses `"account:<accountMeetingId>"` with an `eventSnapshot` built from the account meeting's title and times, the device the local-capture path already uses with `"local:<id>"`. A phone-created meeting is never matched to a calendar event by title and time.
- **How the project shows up.** The workspace resolves a recording's project from the manual decision for its key or from `eventSnapshot.projectId`, not from the folder name (`WorkspaceProjectMeetings.init`). The importer writes an `EventProjectAssignment` row for the session's key with the mapped local slug and sets `projectId` on the stored `eventSnapshot`; the folder is placed to match. If the meeting's project later changes on either device, the assignment row is updated on the next pass and the display follows, while the folder is **not** renamed — the reason `folderPath` exists. An unmapped project means no assignment row and an unassigned recording, never a guess.
- **Permanence, stated precisely.** A transcript is durable **once delivered**: after the Mac has written it and set `delivered_at`, nothing in the cloud can remove it — not a meeting delete, not a discard, not account deletion under ADR 0007 — and only an explicit user deletion in the library removes it, under the existing `RecordingStore` guarantee. **Before delivery there is a risk window**, bounded in practice by the Mac's 20 s poll while it is running and opted in, and unbounded while it is not. The delete warnings above are what make that window visible; the durability of the library copy itself depends on the Mac backup question marked UNKNOWN.

### 5. API additions, migrations, client changes, tests

| Change | Where |
| --- | --- |
| `GET projects`, `PUT projects/:id`, name-key normalisation | `coordinator/src/account-projects.mjs` (new), routed in `account-worker.mjs` |
| `POST meetings/:id/recordings/:rid/delivered`; `delivered` in `view` | `coordinator/src/account-recording.mjs` |
| `features.projectSync: true` on `GET auth/session` | `coordinator/src/account-auth.mjs:211` |
| Meeting assignment adopts by name key; never resurrects a tombstone; orphan deletion removed | `coordinator/src/account-meetings.mjs` |
| `account_project_state` + unique name index; `account_recording_delivery`; version triggers | `coordinator/account-sync-projects.sql` (new), `coordinator/account-versions.sql` |
| Retention backfill no longer deletes unused labels | `coordinator/account-retention.sql` |
| Both new tables joined to the deletion batch | `coordinator/src/account-deletion.mjs` (`meetingTables`, children before parents) |
| Project map, project queue, reconciliation + receipt, library importer, text-only session handling | `Sources/HallE/Agenda/`, `Sources/HallE/Recording/` |
| `{id, name}` projects, rename/archive/delete, project queue, bridge actions | `android/.../AccountProject.kt`, `LocalStore.kt`, `MobileMeetingStore.kt`, `AccountCalendar.kt`, Órbita bridge |

**Tests.** Cross-account isolation (another user's ids never resolve). Name key: create with a taken key adopts; rename to a taken key is refused; a create matching an archived project adopts and un-archives; a non-ASCII and an accent-differing pair normalise together; a backfilled colliding pair is visible and is repaired by the first rename. Compare-and-set: replayed create, replayed rename, replayed delete, concurrent rename from two devices, rename against delete — each asserted idempotent without a receipt table. Delete: `project_in_use` with a count, delete of an empty project, assignment to a tombstoned id returns `project: null` and does not resurrect it. Retention: an empty project survives a meeting write and a re-applied `account-retention.sql`. Offline: the project queue survives a restart on both clients. Reconciliation: first run with duplicate and accent-differing names on both sides, preview contents, and a receipt replay that reverts an adoption. Delivery: import sets `delivered_at`; a delivered recording is not re-imported after the library session is deleted; a cleared account cache does not cause a re-import; the delete warning fires for undelivered text; a `review` recording is not auto-imported and is not discardable without the warning; `audio_removed_at` does not make the cron dispose a completed row. Library: `local-import` exclusion, and a text-only completed session exercised through **playback, mixdown, export, re-transcription and `RecordingRecovery.reconcileInterruptedCaptures`** — one test per audio-reading caller, not one test for the model. Existing neighbours: `coordinator/test/account-meetings.test.mjs`, `account-flow.test.mjs`, the workerd smoke script, `Tests/HallETests/AccountAgendaTests.swift`, `android/.../AccountProjectTest.kt`, `AccountCalendarOutboxTest.kt`.

### 6. Deleting a project

**A project can only be deleted when no meeting references it, from either device.** `PUT projects/:id` with `deleted: true` returns `409 {"error":"project_in_use","meetings":<count>}` while any link remains. The client's offer is to reassign those meetings or to archive instead. There is no `unassign` flag and no server-side mass unlink: one tap can no longer clear a project's meeting associations, which the Mac could not rebuild.

Deleting an empty project tombstones it in one batch: the `account_projects` row is removed, releasing the foreign key and leaving no name anywhere, and the `account_project_state` row keeps `{id, revision, deleted: 1, archived, name_key: NULL}`, which releases the unique key so the name can be used again. **Archive** (`archived: true`) is the ordinary, reversible action on both devices and is the default the UI offers; the Mac's existing "archive" maps to it directly, and a real delete is a separate, confirmed action. This satisfies owner decision 3 — a delete made on either device propagates to the other — without giving either device a destructive one-tap action.

### 7. Cloud audio retention

Owner decision 1 says audio does not matter and the Mac needs no audio; the phone keeps the original. The previous draft nonetheless promised that cloud audio is *never* deleted automatically, which added an unrequested requirement: third parties' meeting audio accumulating in R2 at roughly 10 GB a year (ADR 0010), widening the privacy notice and the Play data-safety disclosure for a benefit nobody named. That promise is withdrawn. The owner chooses:

- **(a) Delete cloud audio *N* days after `delivered_at` — recommended default, N = 30.** Requires the delivery record above, which exists. The retention pass deletes the R2 audio objects, sets `audio_removed_at`, and leaves the row and transcript untouched. Thirty days leaves a month in which a bad transcript can be re-run from the cloud copy, after which the phone's copy is the only audio. **Not enabled until the Mac backup question (UNKNOWN) is answered**, because it is the step that makes the Mac library genuinely sole.
- **(b) Keep cloud audio indefinitely**, justified as a re-transcription safety net, accepting about 10 GB a year of cumulative growth, an indefinite-retention clause in the privacy notice and the Play disclosure, and the eventual R2 bill.
- **(c) Delete cloud audio as soon as the transcript is published**, before delivery. Cheapest and most private; no re-transcription is possible, and a failed import has nothing to fall back on. This option writes an `account_recording_delivery` row with `audio_removed_at` set and `delivered_at` still NULL, which is why that column is nullable.

Whichever is chosen, ADR 0010's privacy notice and cost table must say the same thing. The one pre-existing exception is unchanged: an idle *incomplete* upload, which has no finished recording behind it, is cleaned up after seven days (`STALE_UPLOAD`).

### 8. Relationship to ADR 0007 and the private agenda

- Account deletion stays a single D1 batch: `account_project_state` and `account_recording_delivery` join it, children before parents, and the endpoint remains idempotent on retry.
- Lazy transcripts are unchanged. The importer reads text through the same `GET meetings/:id/recordings/:rid/transcript` endpoint and the same `AccountTranscriptCache`, so a large transcript stored in R2 is handled by ADR 0007's path with no new code.
- `AccountProject.confirmedCopy` and `importOccurrence` now link to a synchronised project instead of minting a per-account label, and a transcript imported from the Mac (`local-import`) is excluded from library import.
- **Older clients, stated precisely.** A client that predates `features.projectSync` sends `project: {id, name}` on meeting edits. Under the new rules the service adopts an existing project when the name key matches rather than minting a duplicate, and returns the adopted id. The old client does **not** silently accept it: `AccountCalendarCache.acknowledge` marks the mutation as a conflict (`AccountAgenda.swift:240-246`) and Android's `projectSelectionAccepted` does the same, so the edit is parked for the user with both projects visible. That is a visible, non-destructive degradation, not "unaffected", and it is the behaviour the tests must assert for the old-build path.

## Rationale

The owner's requirement is symmetric ("always match"), so neither device can be the sole authority: D fails the moment the Mac is off and the phone wants a new project, which is what the phone does today. Among the symmetric options, the deciding insight is that **a project has a natural key and a meeting does not**. Making the normalised name unique on the service turns first synchronisation from a hand-merged mess into a converging protocol, and it simultaneously removes the need for mutation receipts, because every project write becomes idempotent on replay. That is why B is smaller than the draft's B′ — one new table for projects instead of three, no cursor, no receipts — while being *more* correct about duplicates. C was rejected not for size but because the server needs rows anyway for the foreign key, the uniqueness index and the in-use check, so a registry document would sit on top of them. F is the only delivery option that satisfies "only transcriptions must be saved", and the delivery flag is what turns "never lost" from a wish into a checkable condition in both directions: nothing is destroyed before the Mac has it, and nothing the owner deleted comes back.

## Consequences

- Two new tables (`account_project_state`, `account_recording_delivery`), one unique index, three endpoints, and a reconciliation step the user sees once per device. No new service, binding, queue or dependency.
- A new project queue on **both** clients; the meeting outbox cannot carry these mutations.
- Normalised names become unique per account. Two genuinely different projects whose names differ only by case or accent can no longer coexist; the reconciliation preview and the receipt are the safeguard.
- Project names and empty projects stop being garbage-collected, so an account accumulates labels it would previously have dropped; deletion becomes deliberate and only applies to empty projects.
- The Mac library gains sessions with no audio. Every code path that reads `micURL` must tolerate its absence — `RecordingRecovery` included. This is the main implementation risk.
- The Mac library becomes the sole durable copy of a transcript after delivery, and under retention option (a) the sole copy of nothing else. Whether that library is backed up is UNKNOWN and must be answered.
- The phone gains rename, archive and delete for projects, which changes the Órbita bridge surface (ADR 0008 counts bridge actions as a reconsideration trigger).
- Calendar-event and series assignments remain Mac-local. The phone will not inherit a project from a Mac calendar rule.

## Security and privacy

- Every row stays keyed by the authenticated `user_id`; project ids are validated as UUIDs exactly as meeting ids are, and all new queries are scoped to the owner.
- Project names are user content: bounded at 120 characters, control characters rejected (which is also what makes the backfill's `char(31)` key unforgeable), never logged. Tombstones keep no name in either table.
- The name key is derived from user content and is stored; it is as sensitive as the name and is treated the same way.
- No calendar identifier leaves the Mac: `dedupKey` and iCalUID are hashed with the account partition before use as an account id, as today.
- Imported library files keep the existing `0700`/`0600` permissions used by `AccountTranscriptCache` and `TranscriptStore`.
- Importing into the library copies cloud text onto disk permanently; the privacy settings screen must say so, and the account-deletion copy must state that library copies are not removed.

## Cost and operations

No new paid component. D1 rows and R2 objects are unchanged in kind; project rows are negligible. Retention option (a) in section 7 *reduces* R2 growth. The extra traffic per sync is one `GET projects`, gated by the existing account version. Operationally, reconciliation is the only moment needing attention — user-initiated, with a preview and a receipt. Validation for this work is local and diff-scoped under `docs/ci-policy.md`; nothing here authorises hosted spending or deployment.

## Migration

1. Land ADR 0008 / PR #8 on `main`. This ADR cannot start before that.
2. Apply `coordinator/account-sync-projects.sql` and the extended `account-versions.sql` to staging D1 (re-runnable), and confirm the backfill produced one state row per existing label with no duplicate live key.
3. Deploy the service with `features.projectSync` on; verify the old-build path (`PUT meetings` with a derived id whose name is taken) adopts and is surfaced as a conflict, not a duplicate.
4. Ship the Mac project map, queue, reconciliation and importer behind the existing private-agenda opt-in, with the text-only session tests green.
5. Ship the phone project store change; existing bare names are migrated to `{id, name}` on first launch by adopting matched account ids and minting UUIDs for the rest.
6. Re-apply `account-retention.sql` to confirm it no longer deletes unused labels.
7. Only after the owner answers the Mac-backup unknown, enable the chosen cloud-audio retention option.

## Rollback

Each step reverses independently, and each is reversible except where stated.

- **Service:** reverting the Worker leaves the new tables unused. The unique index is the one change that constrains existing data; dropping it restores the old permissiveness without data loss. **One revert is not inert:** a reverted Worker resumes deleting labels no meeting references (`projectWrites`), which would leave live `account_project_state` rows with no `account_projects` name row behind them. A rollback that goes back past this change must therefore either drop the state table or re-run the backfill afterwards; `GET projects` must in any case tolerate a state row whose name is missing by reporting it rather than failing the request.
- **Mac:** shipping the previous build. Imported folders stay readable, because they use no new enum case and no new required field. The reconciliation receipt is what makes a wrong first sync reversible — unbind the pair, archive the local copy, create a new project; without replaying it, adoption is **not** automatically undoable, and that is the single irreversible step in this ADR.
- **Phone:** the store migration keeps the names it started from, so a downgrade keeps the local list intact; the account ids are lost and are re-adopted by name on the next reconciliation.
- **Retention:** option (a) deletes audio irreversibly. Reverting the code stops further deletion; it does not restore deleted objects. This is why it is last in the migration order and gated on the backup answer.

No step deletes a transcript.

## Reconsideration triggers

- A second real user, or any project shared between accounts: the ownership model and the per-user name uniqueness both change.
- Project counts large enough that a full list or forever-tombstones stop being negligible — at which point the cursor rejected here becomes worth adding.
- The owner finds that normalised-name uniqueness merges projects they wanted separate.
- The owner decides the phone should receive audio after all, or changes the retention option.
- A Google or Outlook calendar mirror lands, which would make event-level and series-level assignment synchronisation meaningful.
- Measured sync lag that misses the stated 20 s / 15-minute envelope, or conflict resolution that users find surprising in practice.
- The Mac-backup answer turns out to be "no backup", which reopens whether the service may ever delete audio or whether a second copy is needed.

## Open owner decisions

Each has options and a recommended default. **Decisions 1, 2 and 4 gate the schema** and must be answered before `account-sync-projects.sql` is written to any database.

1. Which phone recordings travel — the gating question above. Options: *wide*, every phone capture becomes an account meeting and is uploaded (recommended; requires a prerequisite slice unifying `MobileMeetingStore` with the account scope); *narrow*, only account meetings; *deferred*, ship this ADR and decide after. The schema is unaffected, but the answer decides whether this ADR delivers the owner's goal or half of it.
2. **(schema)** Is `archived` a shared account property or a per-device view? Options: *shared* (recommended — it is what makes "archive instead of delete" propagate, which is how owner decision 3 is satisfied without a destructive action); *per-device*, in which case the column is dropped and each device hides what it likes. Taken as shared provisionally; see the Review record.
3. **(schema)** Cloud audio retention — section 7. Options: *(a) delete N days after delivery, N = 30* (recommended); *(b) keep indefinitely*; *(c) delete as soon as the transcript is published*. Schema-gating because (b) means `audio_removed_at` is never written and the column is unnecessary, while (c) means a delivery row can exist with no delivery.
4. **(schema)** Is a real delete allowed at all, given that it is only possible for an empty project? Options: *yes, from either device, empty only* (recommended — section 6); *archive only, no delete anywhere*, which drops the `deleted` column and the tombstone; *Mac only*.
5. Should imported library sessions be filed under the project folder immediately, or into an inbox folder until the owner confirms the project? Options: *immediately* (recommended — the workspace resolves the project from the assignment row, not the folder, so a later change costs nothing); *inbox until confirmed*.
6. Is "projects always match" satisfied by project records and meeting links alone? This ADR keeps per-event and per-series assignments Mac-local, because the two devices cannot name the same calendar event (UNKNOWN which calendars are in use). Options: *yes, records and links only* (recommended); *no — a project chosen for a calendar event on the Mac must appear on the phone's view of that event*, which is a different and larger decision needing the calendar unknown resolved first.
7. Is `AppPaths.recordingsDir` backed up? Options: *treat it as not backed up until the owner says otherwise, and keep cloud-audio retention switched off* (recommended default, because it is the only answer that is safe while the question is open); *yes, Time Machine or equivalent — state which*, which unblocks retention option (a); *no, and a backup is set up first*. Marked UNKNOWN until answered.

## Review record

Independent architecture review, 2026-12-01, verdict *accept-with-conditions*. **That review was produced by a model of the same family as this ADR's author and therefore does not satisfy the `AGENTS.md` requirement for an independent cross-provider review, which remains owed on this revised text.** Findings against this ADR and their disposition:

| # | Finding | Response |
| --- | --- | --- |
| 1 | Verdict is REVISE, not block; status must stay Proposed; the review is same-provider and does not discharge the cross-provider gate | **Accepted.** Status remains Proposed; the header and this section state the provenance and that the gate is still owed. |
| 2 | Órbita captures that are not account meetings may never reach the service, which removes the owner's daily flow from the chosen route; it was hidden as open item 6 | **Accepted.** Promoted to a *gating question* before Context's end, with what the owner loses under the narrow reading, the wide reading recommended and sized as a prerequisite slice, and the ADR 0008 / PR #8 dependency moved into the header. |
| 3 | "Transcripts never lost" holds only after import; the import can resurrect deletions; cache-based index; `review` text uncovered; import needs a running, opted-in Mac | **Accepted.** Section 4 adds `account_recording_delivery` with an idempotent `delivered` call, delete warnings on both clients, the library scan as the authoritative local check, an explicit non-silent path for `review` text, a precisely stated guarantee with its risk window, and the Mac-backup UNKNOWN. A **server flag only** — the Mac-side ledger the review offered as the alternative is not added, because the server flag covers loss, resurrection and cache-clearing, and the retention option and the phone warning need it anyway. |
| 4 | Duplicate projects are "solved" by a manual merge that does not exist; concurrent first sync produces them; the old Mac build can mint duplicates; adoption is not undoable | **Accepted.** Section 1 makes the normalised name key unique per user with `409 name_taken` + adopt, which makes concurrent and offline first sync converge by construction; section 3 adds the reconciliation receipt so an adoption is reversible; section 8 states what the old Mac build actually does, verified against `acknowledge` — it parks a conflict rather than duplicating — and section 5 requires a test for it. The `Name (2)` + manual-merge path is removed from the common case and kept only for the genuine local display collision that `AliasStore` forces. |
| 5 | The per-row registry is heavier than the problem; compare against a single registry document; `seq 0` backfill, tombstone/name/foreign-key handling and `archived` are unspecified or premature | **Accepted in substance, one sub-point rejected.** The option table now includes the single-document design (C) and the draft's own shape (B′) and says why each loses: the server needs rows for the foreign key, the uniqueness index and the in-use check, and a document CAS widens every ordinary two-device edit into a merge. `seq`, `since=`, `account_project_seq` and `account_project_mutations` are all **removed** — three tables become one, because the name rule makes every project write idempotent on replay. Tombstone handling is specified: the `account_projects` row is deleted, `name_key` becomes NULL under a CHECK, the partial unique index releases the name, and the meeting path consults the state table so a tombstone is never resurrected. Backfill collisions are handled explicitly with a provisional key. **Rejected:** removing `archived` from the schema pending decision 2. Shared `archived` is what lets finding 6's "archive instead of delete" propagate, which is how owner decision 3 is met without a destructive action; the column stays with *shared* as a provisional recommended default, and decision 2 is marked schema-gating so the owner can still overturn it before any database is touched. |
| 6 | Delete semantics give the phone a blast radius the Mac cannot repair; `unassign: true` is encoded while decision 3 is open | **Accepted, by a different route than proposed.** Rather than restricting the phone (which would remove phone-originated delete and so weaken owner decision 3), section 6 removes `unassign` entirely: **a delete is only possible for a project with no meetings**, from either device, and archive is the ordinary reversible action both UIs offer. The destructive mass-unlink no longer exists for anyone. |
| 7 | Indefinite cloud-audio retention contradicts "audio does not matter" and adds cost and privacy exposure for no named benefit | **Accepted.** The "never deleted automatically" promise is withdrawn. Section 7 presents three options with *delete 30 days after delivery* recommended, gated on the backup unknown, and ADR 0010's privacy notice and cost table are aligned. |
| 13 | The text-only rollback claim is plausible but not all audio-reading callers were shown to tolerate a missing file; the speaker mapping is unverified against live provider output | **Accepted.** Section 4 names `RecordingRecovery.reconcileInterruptedCaptures`, export and re-transcription explicitly, section 5 requires one test per audio-reading caller rather than one for the model, and the speaker mapping is marked unverified with its verification assigned to ADR 0010 phase 1a. |

Findings 8–12 concern ADR 0010 and are answered there.

**Unsupported assumptions raised by the review, and where each now lives:** "always match without per-event sync" → open decision 6, with the calendar UNKNOWN stated. "Órbita captures need no upload" → the gating question, no longer an assumption. "Old clients unaffected" → replaced with the verified conflict behaviour in section 8. "A library transcript is permanently durable" → restated as durable *once delivered*, with the risk window and the backup UNKNOWN. "Sync freshness ~20 s" → section 3 already bounded the Mac side and now says plainly that the phone side has no upper bound in the background.
