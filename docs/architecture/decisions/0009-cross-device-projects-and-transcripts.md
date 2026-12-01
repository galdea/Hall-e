# 0009 — Cross-device projects and transcripts through the account service

Date: 2026-12-01. Status: **Proposed - owner decisions recorded 2026-12-02; different-provider review still owed.** Revised 2026-12-01 after an independent architecture review (verdict *accept-with-conditions*). That review came from the same model family as the author, so it **does not discharge** the `AGENTS.md` independent cross-provider review gate, which is still owed on this revised text. Revised again on 2026-12-02 to record the owner's answers to the open decisions (below) and the requirements they imply: sections 9–12 are new, and sections 3, 4, 6 and 7 are amended. The owner decisions quoted below are inputs, not an acceptance of this design.

**Dependencies.** The Android part of this ADR cannot be implemented before ADR 0008 and PR #8 (`origin/feat/orbita-on-main`, `8d8ca3c`) land on `main`: it changes the Órbita bridge surface, the Android account outbox and `AccountProject.kt`, none of which exist on `main`. If PR #8 changes the bridge action set or the account-scoped store layout, sections 1, 3, 4, 9 and 10 must be re-checked before coding. The server and Mac slices in section 12 touch none of those files and may start earlier. Slice M1 waits for the local branch `feat/mac-import-audio` (section 11).

Base: `main` at `eb517fb`. Android paths are cited at `origin/feat/orbita-on-main` and abbreviated `android/.../X.kt` for `android/app/src/main/java/app/halle/companion/X.kt`; ADR 0008 lives on that branch and is absent here. `coordinator/account-sync-projects.sql`, `coordinator/src/account-projects.mjs` and `coordinator/wrangler.account.production.jsonc` are proposed files that do not exist yet.

## Context

The owner wants one thing from the second device: **the transcription**. Audio may stay on the phone. The route is the cloud account service (phone uploads audio → the service transcribes with Deepgram or Speechmatics → the text reaches the Mac), not the encrypted phone-to-Mac relay that ADR 0008 deliberately left undecided. On top of that, **projects on the phone and projects on the computer must always match**: a project created on either device appears on the other, and renames and deletions propagate.

Neither property exists today. Projects are three unrelated stores, and account transcripts never enter the Mac library.

### Owner decisions taken as input (2026-12-01)

1. Only transcriptions must be preserved; audio files do not matter, and the Mac needs no audio.
2. The delivery route is the cloud account service.
3. App projects and computer projects must always match, including renames and deletes.
4. One consolidated phone app, Spanish UI for now (ADR 0008). The Mac stays the primary product.

### Owner decisions of 2026-12-02 (binding; they supersede the recommended defaults of 2026-12-01)

1. **Every phone recording travels** (open decision 1, answered *wide*), with three added requirements: (a) a recording started on the phone without a calendar event becomes a meeting **at the moment the user starts recording** — an *ad hoc meeting* with a generated placeholder title and the start time — and the app then asks for a name without blocking: recording starts first, the name prompt follows, the user may skip it, and the placeholder stays editable later; (b) the Mac offers the same: starting a recording there with no calendar event creates the ad hoc meeting at once and asks for a name; (c) the phone's personal store and account store are unified, so every capture is an account meeting that uploads and is transcribed. Section 9.
2. **Cloud audio is deleted 7 days after the Mac confirms delivery** (`delivered_at`) (open decision 3, option (a) with N = 7, replacing the recommended 30). Section 7.
3. **Only empty projects can be deleted, from either device; everything else is archived** (open decision 4, as recommended). The owner clarified that what matters most is **deleting recordings** — for example after tapping Record by mistake — so deleting a recording or meeting becomes a first-class requirement that propagates everywhere. Section 10.
4. **An imported transcript lands straight in its project**, with no inbox (open decision 5, as recommended).
5. The remaining decisions stay at their recommended defaults: `archived` is a shared account property (decision 2); "always match" means project records and meeting links (decision 6); `AppPaths.recordingsDir` is treated as **not backed up** until the owner says otherwise (decision 7).

New in this revision, also known as a fact: a Mac *Import Audio Files…* feature exists on the local branch `feat/mac-import-audio` (tip `6bf8583`, not on `origin`). It copies external audio into the library as imported sessions and transcribes them. Section 11 states how those sessions and transcripts imported from the account service end up as the same kind of library session without duplicate imports.

### Which phone recordings travel — answered 2026-12-02: every recording

Verified: on `origin/feat/orbita-on-main` the Órbita bridge's capture, trash, play, note and project actions all run against the personal `LocalStore` / `MobileMeetingStore` (`MainActivity.kt:218`, `:241`, `:549`, and the surrounding action table). The upload queue and the recording submission live in `AccountCalendar.kt`, which the bridge reaches **only** through the single native `accountCalendar` action (`MainActivity.kt:270`). A capture made the ordinary way is therefore never uploaded today.

The options were *narrow* (only recordings made inside an account meeting travel, leaving the ordinary Órbita capture outside the route), *wide* (every capture is an account meeting and uploads) and *deferred*. The owner chose **wide**. The unification of `MobileMeetingStore` with the account-scoped store (`account-meetings-<scope>`) is therefore no longer optional: it is slice A1 in section 12, and because it changes the phone's storage model it needs a short design note recorded against ADR 0008 before coding starts. Sections 1–8 did not have to change for this; sections 9–12 add what the wide reading requires.

**Out of scope.** The 20 recordings already sitting unsent on the owner's phone (5 real meetings, 4.27 h, debug build, backed up once) are handled by a separate Mac import slice — the *Import Audio Files…* feature on `feat/mac-import-audio` — not by this ADR. The store unification in section 9 must **not** upload them automatically, so they are neither transcribed twice nor paid for twice (section 11).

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

**Facts added on 2026-12-02 for the delete, ad hoc and import requirements:**

- **A disposed recording leaves no row.** `discard` moves a recording to `disposing` and `disposeOne` then deletes its R2 objects and `DELETE`s the `account_recordings` row outright (`account-recording.mjs:568-585`). `account_recording_delivery`, keyed by `blob_id`, would go with it. Nothing about a deleted recording survives except, for a meeting delete, the meeting tombstone (`account_meetings.deleted = 1`).
- **A disposed recording id can be re-created.** `initialize` is `INSERT … ON CONFLICT(user_id,meeting_id,id) DO NOTHING` guarded only by the meeting being live (`account-recording.mjs:149-153`). Once the row is gone, a replayed `PUT meetings/:id/recordings/:rid` from a phone outbox inserts it again in a live meeting. While the row is still `disposing` the same request gets `503 upload_disposing`; afterwards a repeated `DELETE` on that id returns `404`, not `204` (`:303-308`).
- **`discard` only accepts `review` and `failed`.** Any other status returns `409 recording_active` (`:290-300`), and the Android dialog says the recording "aún se está procesando y no se puede descartar" (`AccountCalendarActivity.kt:534-546` on `origin/feat/orbita-on-main`). A mistaken recording is normally `uploading`, `queued`, `processing` or `completed`, none of which can be deleted on its own today.
- **A meeting delete already removes its recordings.** `PUT meetings/:id` with `deleted: true` tombstones the meeting (`account-meetings.mjs:110-116`), after which `disposeOne` disposes every recording whose meeting is not live. The meeting tombstone is retained.
- **Recording status changes already bump the account version** (`account_version_audio_change`, `account_version_audio_delete` in `coordinator/account-versions.sql`).
- **The upload manifest carries the whole file's SHA-256** (`spec.sha256`, stored as `account_recordings.sha256`), but `view` does not return it (`account-recording.mjs:27-37`). Audio is capped at 256 MiB per recording (`MAX_AUDIO`, `:5`), about 4.4 h at the owner's 58 MB/h.
- **A meeting must have `end > start`.** `PUT meetings` rejects a meeting whose end is not after its start (`account-meetings.mjs:56`).
- **The Mac asks for a title before it starts recording.** `NewRecordingWindowController.start()` builds an ephemeral `UnifiedEvent` with `dedupKey "manual:<uuid>"`, `startTs == endTs`, and the typed title or `"Grabación — <time>"`; nothing is persisted as a meeting (`Sources/HallE/Recording/NewRecordingWindowController.swift:113-125`). The persisted pattern for a capture without a calendar event is `LocalCaptureEvent` (`local_capture_event`, `dedupKey "local:<id>"`, end = start + 60 min) (`CallCaptureModels.swift:171-205`).
- **Mac library deletion is permanent.** `RecordingDeletionService.delete` refuses an active recording or one still processing, then `RecordingStore.deleteSessionFolder` calls `FileManager.removeItem` on exactly one session folder (`RecordingDeletionService.swift:17-31`, `RecordingStore.swift:85-113`). There is no Mac trash.
- **The phone has a restorable trash.** `MobileMeetingStore.trash` sets `trashedAtMs`, hides the meeting from lists and reminders and keeps its files (`MobileMeetingStore.kt:30-62` on `origin/feat/orbita-on-main`); `deleteMeeting` removes a meeting saved without a recording (`eb517fb`).
- **Imported audio on the Mac (`feat/mac-import-audio`, `6bf8583`, local branch only).** An imported file becomes a normal library session with `sourceKind = .manual`, `eventDedupKey = "import:<sha256>"` and a new optional `importedAudio: ImportedAudioSource?` holding the original file's `sha256`, name and import time; a second import of byte-identical audio is reported as a duplicate (`AudioImport.swift:23-33`, `:221-227`, `RecordingSession.swift`). The field is optional precisely so older builds still decode the session.

## Classification (constitution fields not already covered above)

`docs/architecture/PROJECT_PROFILE.md` is a historical snapshot, superseded on 2026-10-20, so the fields the constitution requires are recorded here for this decision.

- **Purpose and users:** one owner, two devices; a personal meeting record. Application-first, not content-first.
- **Workflows touched:** choose a project, record on the phone, read the transcript on the Mac, file it under its project; since 2026-12-02 also start a recording without a calendar event on either device and name it afterwards, and delete a recording or meeting everywhere.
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
- UNKNOWN: **whether `AppPaths.recordingsDir` is covered by Time Machine or any other backup.** Owner decision of 2026-12-02: treat it as **not backed up** until the owner says otherwise. Section 7 states why the 7-day audio retention does not depend on this answer (the transcript stays on the service after the audio goes), and what still does.
- ~~UNKNOWN: whether `archived` is shared or per-device.~~ Answered 2026-12-02: shared (decision 2 at its default).
- UNKNOWN: how long the owner's longest phone recordings are. A recording above 256 MiB (about 4.4 h) cannot be uploaded as one object (section 9).
- UNKNOWN: whether other meeting participants' consent requirements change now that every phone recording is uploaded. The apps already tell the user to inform everyone before recording; nothing here is legal advice.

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

**B and F.** Since 2026-12-02 the decision also covers the owner's answers: every phone recording travels through ad hoc meetings and one phone store (section 9), recordings and meetings can be deleted everywhere with a surviving tombstone (section 10), account imports and imported audio files converge on one library session shape (section 11), and the work is cut into the slices of section 12.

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
- **What on the phone is in scope.** This ADR synchronises the account project list and account meetings. The owner chose the wide reading on 2026-12-02, so once the stores are unified (section 9) every capture is an account meeting and there is no second, unsynchronised project world on the phone. Until slice A1 ships, a personal-store capture keeps its local `projectName`, is not uploaded, and its name appears in the one UI list marked as not synchronised. On sign-out or account deletion the account-scoped ids are dropped with the rest of that scope, the recordings move to the personal store as `AccountRecordingMoves` already does, and their projects fall back to names; signing in again re-adopts by name through the same reconciliation.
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

Both columns are nullable because the two facts are independent: retention option (c) in section 7 removes audio *before* any delivery, so it writes a row with `delivered_at` still NULL. The CHECK keeps a row from existing for no reason. The owner chose option (a) on 2026-12-02, so in practice `audio_removed_at` is only ever set after `delivered_at`; the nullable column is kept because it costs nothing and keeps (c) available. The table lives in its own re-runnable file, `coordinator/account-recording-delivery.sql`, rather than in `account-sync-projects.sql`, so that the project slice and the delivery slice (section 12) do not edit the same schema file; it has no foreign key, so its alphabetical position before `account-recording.sql` is harmless.

`POST meetings/:id/recordings/:rid/delivered` is idempotent — it sets `delivered_at` once and returns the row thereafter — and the Mac calls it **after** `session.json` is written. On a recording deleted on purpose it returns `410 recording_deleted` (section 10). `view` reports `delivered` per recording so both clients can see it. The table joins the account-deletion batch (`meetingTables` in `coordinator/src/account-deletion.mjs`, children before parents) and is removed with the recording it describes — which is why `delivered_at` **cannot** serve as the record that a recording was deleted on purpose; section 10 adds a separate recording tombstone for that.

That one server-side flag covers all three failure modes the reviewer raised, so **no second Mac-side ledger is introduced**:

- **Loss by accident.** *Amended 2026-12-02: the earlier "refuse" became "confirm", because the owner now wants deliberate deletion of any recording.* Deleting a meeting or a recording whose text exists and has no `delivered_at` is never silent: both clients show a confirmation that names the recording and says plainly that its transcript has not reached the Mac and will be lost, and offers to wait. A deliberate confirm deletes it (section 10). The residual window — text exists, the Mac has not polled yet, the owner confirms anyway — is accepted and stated, not claimed away.
- **Resurrection.** The importer skips any recording that already has `delivered_at`, so a session the owner removed from the Mac library only (section 10, *Quitar solo de esta Mac*) is never re-imported. A recording deleted on purpose is not listed at all and is blocked from re-upload by its tombstone (section 10). This replaces the previous draft's "a session with this id exists" test, which deleting that session defeated.
- **Cache clearing.** The flag lives on the service, so signing out or clearing the account partition cannot lose it. The local library scan by `accountImport` (section 11), not the account cache, is the **authoritative local** check, used as a second guard for an import that completed before its `delivered` call did.

One window survives and is closed deliberately: a session imported, then deleted by the owner, *before* the `delivered` call was acknowledged — offline, say — would otherwise be re-imported. The call is therefore **queued durably** at the moment `session.json` is written, in the same place the project queue lives, and is retried until acknowledged; deleting the library session does not cancel it, because the point of the flag is that the Mac once had the text. Only an acknowledged `delivered` or an acknowledged failure removes the queue entry.

**Row state after the audio is gone.** When cloud audio is removed under the retention option in section 7, `audio_removed_at` is set, the R2 audio objects are deleted, and the `account_recordings` row stays at `status = 'completed'` with its transcript intact — it is not a `disposing` row and the cron must not treat it as one. A stored transcript (`account_recording_transcripts`, ADR 0007) is a separate R2 object under the same prefix and **must not** be removed by the retention pass: it deletes the audio part keys only, not `transcriptKey`. Only a meeting delete, a recording delete (section 10) or an account delete removes the row and the text.

**The importer.**

- **Trigger:** after each successful agenda sync — which runs from launch, not only while the agenda window is open — for every recording with `status == "completed"`, text available, no `delivered_at`, not tombstoned (section 10) and not already present in the library as imported audio (section 11), excluding `source == "local-import"` copies, which are the Mac's own exported transcripts and would otherwise loop back (`AccountRecording.source`, `coordinator/src/account-import.mjs`).
- **`review` text is never discarded and never imported silently.** A `review` recording holds real text whose outcome the service called uncertain or oversize. It is shown in the agenda with its detail and an explicit "importar de todos modos" action; taking it imports the session and sets `delivered_at` exactly as a completed one does. The importer never auto-imports it, and the delete warning above covers it, so the text cannot be discarded by accident.
- **Idempotency:** `delivered_at` on the service, plus a new optional provenance field on `RecordingSession` scanned from the library — `accountImport` (section 11), which carries the account meeting id and recording id and supersedes the bare `accountRecordingID` of the previous draft. An interrupted import leaves either nothing or a complete folder, because `session.json` is written last.
- **Shape:** the folder is created under the mapped local project — straight into the project, with no inbox (owner decision of 2026-12-02) — `transcript.json` is written by `TranscriptStore`, and `transcriptStatus = .completed`. **No new `RecordingSourceKind` case and no new non-optional field:** `sourceKind` is a closed enum and `RecordingStore` silently drops a session it cannot decode, so an older Mac build must still read these folders. Imported sessions use `.calendarMeeting` when the account meeting was created from a local occurrence and `.manual` otherwise; every new field is optional.
- **No audio.** `micFileName` stays non-optional for compatibility and names a file that does not exist; a new optional `audioAvailable: Bool` marks the session text-only. Playback, mixdown, export, re-transcription, deletion **and `RecordingRecovery.reconcileInterruptedCaptures`** must handle the missing file without failing; that last one reads `session.micURL` for every session in the library on every pass (`RecordingRecovery.swift:26-34`) and is the path most likely to be missed.
- **Text mapping.** The importer parses each `[<start>–<end> · <speaker>] text` line into a `TranscriptSegment` with `start`, `duration = end − start`, `text` and `track = "mic"`. **The speaker label is provider-specific and must not be mapped blindly:** Deepgram labels are `S${id}` from its raw, zero-based integer (`account-recording.mjs:409`), while a Speechmatics label is the provider's own string, typically `S1` upwards (`:439-441`); the Mac's `TranscriptSegment.speaker` is zero-based, since it renders `Speaker \(speaker + 1)`. So `speaker = n` for Deepgram, `n − 1` for Speechmatics, and `nil` for any other label, with the bracketed prefix left in the segment text so nothing is lost. The provider is already in the agenda payload (`view` sends `provider` and `region`, `:27-37`) and only needs an optional `provider` field on the Mac's `AccountRecording`, `nil` meaning "do not map". **This mapping has never been exercised against live provider output, because staging has never run a real provider; ADR 0010 phase 1a verifies it against one real job before it is relied on.** A line without a bracketed prefix becomes a segment at offset 0; an unparsable body becomes a single segment holding the whole text, so no transcript is ever dropped for a format surprise. The `Transcript` is written with `sessionID` = the new session's id, `status = .completed`, `source = "account-service"` plus the provider when known, `words = nil`, `providerMetadata = nil` and `localeUsed = "und"`, because the service records no locale.
- **Event linking.** `eventDedupKey` is non-optional, so the importer always supplies one. When the Mac can recompute the account meeting id from one of its own occurrences (`importID(dedupKey, …)`) it uses that real `dedupKey` and the session joins the meeting's history. Otherwise it uses `"account:<accountMeetingId>"` with an `eventSnapshot` built from the account meeting's title and times, the device the local-capture path already uses with `"local:<id>"`. A phone-created meeting is never matched to a calendar event by title and time.
- **How the project shows up.** The workspace resolves a recording's project from the manual decision for its key or from `eventSnapshot.projectId`, not from the folder name (`WorkspaceProjectMeetings.init`). The importer writes an `EventProjectAssignment` row for the session's key with the mapped local slug and sets `projectId` on the stored `eventSnapshot`; the folder is placed to match. If the meeting's project later changes on either device, the assignment row is updated on the next pass and the display follows, while the folder is **not** renamed — the reason `folderPath` exists. An unmapped project means no assignment row and an unassigned recording, never a guess.
- **Permanence, stated precisely.** *Amended 2026-12-02.* A transcript is durable **once delivered**: after the Mac has written it and set `delivered_at`, nothing in the cloud removes it *by itself* — not the retention pass, not account deletion under ADR 0007 — and only an explicit user action removes it, under the existing `RecordingStore` guarantee. A deliberate recording or meeting delete made on another device is such a user action only once it is **confirmed on the Mac**: the Mac asks before removing an imported session and removes only that session (section 10); declining keeps it as a local-only copy. **Before delivery there is a risk window**, bounded in practice by the Mac's 20 s poll while it is running and opted in, and unbounded while it is not. The delete warnings above are what make that window visible; the durability of the library copy itself depends on the Mac backup question marked UNKNOWN.

### 5. API additions, migrations, client changes, tests

| Change | Where |
| --- | --- |
| `GET projects`, `PUT projects/:id`, name-key normalisation | `coordinator/src/account-projects.mjs` (new), routed in `account-worker.mjs` |
| `POST meetings/:id/recordings/:rid/delivered`; `delivered` in `view` | `coordinator/src/account-recording.mjs` |
| `features.projectSync: true` on `GET auth/session` | `coordinator/src/account-auth.mjs:211` |
| Meeting assignment adopts by name key; never resurrects a tombstone; orphan deletion removed | `coordinator/src/account-meetings.mjs` |
| `account_project_state` + unique name index; version triggers | `coordinator/account-sync-projects.sql` (new), `coordinator/account-versions.sql` |
| `account_recording_delivery`; 7-day audio retention pass in the cron (section 7); `audioSha256` in `view` (section 11) | `coordinator/account-recording-delivery.sql` (new), `coordinator/src/account-recording.mjs` |
| Recording tombstones, widened recording delete, `410 recording_deleted`, `deletedRecordings` in `GET meetings`, `features.recordingDelete` (section 10) | `coordinator/account-recording-deletes.sql` (new), `coordinator/src/account-recording.mjs`, `coordinator/src/account-meetings.mjs`, `coordinator/src/account-auth.mjs` |
| Ad hoc meetings, name prompt, short-recording *Descartar*, delete handling, `accountImport` provenance (sections 9–11) | `Sources/HallE/Recording/`, `Sources/HallE/Agenda/`; Android capture path, `MobileMeetingStore.kt`, `AccountCalendar.kt`, Órbita bridge |
| Retention backfill no longer deletes unused labels | `coordinator/account-retention.sql` |
| Both new tables joined to the deletion batch | `coordinator/src/account-deletion.mjs` (`meetingTables`, children before parents) |
| Project map, project queue, reconciliation + receipt, library importer, text-only session handling | `Sources/HallE/Agenda/`, `Sources/HallE/Recording/` |
| `{id, name}` projects, rename/archive/delete, project queue, bridge actions | `android/.../AccountProject.kt`, `LocalStore.kt`, `MobileMeetingStore.kt`, `AccountCalendar.kt`, Órbita bridge |

**Tests.** Cross-account isolation (another user's ids never resolve). Name key: create with a taken key adopts; rename to a taken key is refused; a create matching an archived project adopts and un-archives; a non-ASCII and an accent-differing pair normalise together; a backfilled colliding pair is visible and is repaired by the first rename. Compare-and-set: replayed create, replayed rename, replayed delete, concurrent rename from two devices, rename against delete — each asserted idempotent without a receipt table. Delete: `project_in_use` with a count, delete of an empty project, assignment to a tombstoned id returns `project: null` and does not resurrect it. Retention: an empty project survives a meeting write and a re-applied `account-retention.sql`. Offline: the project queue survives a restart on both clients. Reconciliation: first run with duplicate and accent-differing names on both sides, preview contents, and a receipt replay that reverts an adoption. Delivery: import sets `delivered_at`; a delivered recording is not re-imported after the library session is deleted; a cleared account cache does not cause a re-import; the delete warning fires for undelivered text; a `review` recording is not auto-imported and is not discardable without the warning; `audio_removed_at` does not make the cron dispose a completed row. Library: `local-import` exclusion, and a text-only completed session exercised through **playback, mixdown, export, re-transcription and `RecordingRecovery.reconcileInterruptedCaptures`** — one test per audio-reading caller, not one test for the model. Existing neighbours: `coordinator/test/account-meetings.test.mjs`, `account-flow.test.mjs`, the workerd smoke script, `Tests/HallETests/AccountAgendaTests.swift`, `android/.../AccountProjectTest.kt`, `AccountCalendarOutboxTest.kt`.

**Tests added on 2026-12-02** (sections 9–11; each slice in section 12 names the subset it owns). Retention: audio parts removed exactly 7 days after `delivered_at` and not before; the stored-transcript object survives; an undelivered recording's audio is never removed by retention; re-running the pass is a no-op. Recording delete: delete in every status (`uploading`, `queued`, `submitting`, `processing`, `completed`, `review`, `failed`); repeated delete returns `204` before and after disposal; **delete-then-reupload** (a replayed `PUT` of the same recording id, and replayed parts and `complete`, return `410` and recreate nothing); **delete-then-reimport** (a tombstoned recording is not listed, `delivered` returns `410`, and the Mac importer never writes it); a processing job whose result arrives after the delete publishes nothing; tombstones survive disposal and are removed by account deletion; another user's tombstone neither hides nor blocks this user's recording (**cross-account isolation**). Ad hoc: a meeting created at record start offline is acknowledged before its upload starts; a name typed before the create was ever sent is folded into it, and one typed after is a separate edit with a new `mutationId`; a **rename race** between the name prompt and an edit on the other device parks a conflict and loses neither. Convergence: an account recording whose `audioSha256` matches an `importedAudio.sha256` session is linked, not imported twice, and the reverse; a different encoding of the same audio is (correctly) not matched.

### 6. Deleting a project

*Owner decision 2026-12-02: confirmed as written — only empty projects can be deleted, from either device; everything else is archived. Deleting recordings and meetings, which is what the owner actually cares about, is section 10.*

**A project can only be deleted when no meeting references it, from either device.** `PUT projects/:id` with `deleted: true` returns `409 {"error":"project_in_use","meetings":<count>}` while any link remains. The client's offer is to reassign those meetings or to archive instead. There is no `unassign` flag and no server-side mass unlink: one tap can no longer clear a project's meeting associations, which the Mac could not rebuild.

Deleting an empty project tombstones it in one batch: the `account_projects` row is removed, releasing the foreign key and leaving no name anywhere, and the `account_project_state` row keeps `{id, revision, deleted: 1, archived, name_key: NULL}`, which releases the unique key so the name can be used again. **Archive** (`archived: true`) is the ordinary, reversible action on both devices and is the default the UI offers; the Mac's existing "archive" maps to it directly, and a real delete is a separate, confirmed action. This satisfies owner decision 3 — a delete made on either device propagates to the other — without giving either device a destructive one-tap action.

### 7. Cloud audio retention

Owner decision 1 says audio does not matter and the Mac needs no audio; the phone keeps the original. The previous draft nonetheless promised that cloud audio is *never* deleted automatically, which added an unrequested requirement: third parties' meeting audio accumulating in R2 at roughly 10 GB a year (ADR 0010), widening the privacy notice and the Play data-safety disclosure for a benefit nobody named. That promise is withdrawn.

**Owner decision 2026-12-02: option (a) with N = 7 — cloud audio is deleted 7 days after `delivered_at`.** This replaces the 30 days previously recommended, everywhere it appeared (here, open decision 3 and ADR 0010's cost line and privacy notice).

- **The pass.** Part of the existing 15-minute cron, after disposal and before job processing, bounded per invocation like `disposeRemoved`: select recordings with `delivered_at <= now − 7 days` and `audio_removed_at IS NULL`, delete their R2 **audio part** keys (never `transcriptKey`), then set `audio_removed_at` with a conditional `UPDATE … WHERE blob_id=? AND audio_removed_at IS NULL`. A crash between the two steps repeats a harmless R2 delete. The row, its status and its transcript are untouched (section 4, *Row state after the audio is gone*).
- **What 7 days buys.** A week in which a bad transcript can be re-run from the cloud copy after the Mac has it; after that the phone's copy is the only audio. A recording that is never delivered keeps its audio until it is delivered or deleted, and the weekly check in ADR 0010 already lists text with no `delivered` flag.
- **The backup gate, reconsidered.** The previous draft said this option was "not enabled until the Mac backup question is answered, because it is the step that makes the Mac library genuinely sole". That conflated audio with text: the pass removes **audio only**, the transcript stays on the service until a deliberate delete or an account delete, and the phone keeps the original audio. Enabling the 7-day pass therefore does not make the Mac library the sole copy of any transcript, and it is **not** gated on the backup answer. What the backup answer still governs: whether a transcript survives a Mac disk failure **after** its cloud copy has been deliberately deleted, and whether any future change that deletes cloud *text* may be proposed. The owner is asked to confirm this reading (open decision 3); until they do, the retention pass ships disabled behind a Worker variable and is switched on by the owner at deploy.
- **The previous option text, for the record.** (a) was "delete cloud audio *N* days after `delivered_at`, recommended N = 30, not enabled until the Mac backup question is answered".
- *Not chosen:* **(b) Keep cloud audio indefinitely**, justified as a re-transcription safety net, accepting about 10 GB a year of cumulative growth, an indefinite-retention clause in the privacy notice and the Play disclosure, and the eventual R2 bill.
- *Not chosen:* **(c) Delete cloud audio as soon as the transcript is published**, before delivery. Cheapest and most private; no re-transcription is possible, and a failed import has nothing to fall back on. This option writes an `account_recording_delivery` row with `audio_removed_at` set and `delivered_at` still NULL, which is why that column is nullable.

Options (b) and (c) were not chosen and are kept above for the record. ADR 0010's privacy notice and cost table say the same thing as this section. The one pre-existing exception is unchanged and is **a different seven days**: an idle *incomplete* upload, which has no finished recording behind it, is cleaned up seven days after its last activity (`STALE_UPLOAD`). The two clocks must not be merged: one runs from `delivered_at` and removes audio only, the other runs from `updated_at` and removes the whole unfinished recording.

### 8. Relationship to ADR 0007 and the private agenda

- Account deletion stays a single D1 batch: `account_project_state` and `account_recording_delivery` join it, children before parents, and the endpoint remains idempotent on retry.
- Lazy transcripts are unchanged. The importer reads text through the same `GET meetings/:id/recordings/:rid/transcript` endpoint and the same `AccountTranscriptCache`, so a large transcript stored in R2 is handled by ADR 0007's path with no new code.
- `AccountProject.confirmedCopy` and `importOccurrence` now link to a synchronised project instead of minting a per-account label, and a transcript imported from the Mac (`local-import`) is excluded from library import.
- **Older clients, stated precisely.** A client that predates `features.projectSync` sends `project: {id, name}` on meeting edits. Under the new rules the service adopts an existing project when the name key matches rather than minting a duplicate, and returns the adopted id. The old client does **not** silently accept it: `AccountCalendarCache.acknowledge` marks the mutation as a conflict (`AccountAgenda.swift:240-246`) and Android's `projectSelectionAccepted` does the same, so the edit is parked for the user with both projects visible. That is a visible, non-destructive degradation, not "unaffected", and it is the behaviour the tests must assert for the old-build path.

### 9. Every recording travels: one phone store and ad hoc meetings (added 2026-12-02)

Owner decision 1 of 2026-12-02. Three parts: the phone's stores become one, a recording with no calendar event becomes a meeting the moment it starts (on both devices), and every phone recording is uploaded.

**One phone store.**

- Every phone capture is an account meeting in the account-scoped store. The personal `MobileMeetingStore` records migrate into it, and the Órbita bridge's capture, play, note, project and delete actions are retargeted to it. This changes the phone's storage model, so slice A1 starts with a short design note recorded against ADR 0008, sized there.
- **Existing personal captures are migrated, not uploaded.** The migration moves them into the account scope and lists them as *no subida*, with an explicit *Subir para transcribir* per item and for all. Uploading them automatically would transcribe — and pay for — the 20 legacy recordings that the Mac's *Import Audio Files…* is meant to handle (section 11).
- **Signed out.** With no account there is nothing to own a meeting. A capture made while signed out is kept in a device-pending scope with the same shape; at the next sign-in the phone lists those captures once and, on confirmation, creates their meetings in the account and uploads them. Sign-out keeps today's behaviour (`AccountRecordingMoves`), with the pending scope as the destination.

**Ad hoc meeting at the moment recording starts (phone and Mac).**

- **Recording starts first.** Pressing Record with no calendar event starts the microphone immediately; nothing about the meeting or the name delays it, and a failure to create the meeting never stops a capture.
- **The meeting exists at once.** A new id, start = capture start, and a generated placeholder title in the existing Mac pattern extended with the date, `Grabación — <d MMM>, <HH:mm>` in local time. Because `PUT meetings` requires `end > start`, the placeholder end is start + 60 minutes (the `LocalCaptureEvent` convention) and is replaced at Stop by the actual end, never less than one minute after the start.
- **The name prompt is non-blocking.** Once the capture is running, a sheet (phone) or a small panel attached to the recording window (Mac) offers the name, prefilled with the placeholder selected, and an optional project. *Omitir*, dismissing it, or ignoring it keeps the placeholder. It never pauses or stops the recording, and the title stays editable later on either device as an ordinary meeting edit. The Mac's current *title before Record* field in `NewRecordingWindowController` goes away or becomes optional; it must no longer be the only way to name the recording.
- **Offline ordering on the phone.** The meeting create (`PUT meetings/:id`, `baseRevision: 0`, a fresh `mutationId`) is queued at Record. The recording's upload is not attempted until that create is acknowledged, because `initialize` answers `404` for a meeting the service does not yet have.
- **Folding the name in without breaking idempotency.** If the create has never been sent, the name, project and final end are folded into the queued create. Once it has been sent — even unacknowledged — the name is a **separate edit with a new `mutationId`**, sent after the create's acknowledgement with the revision it returned. Changing the body under the original `mutationId` would be rejected as `409 mutation_key_reused`.
- **Rename race.** If the other device renames the meeting between the create and the prompt's answer, the later edit gets `409 revision_conflict` and is parked for the user with both names visible, exactly as meeting edits are today. Neither name is lost.
- **Mac persistence.** The Mac persists the ad hoc meeting with the `LocalCaptureEvent` pattern (`dedupKey "local:<id>"`), replacing the ephemeral `manual:<uuid>` key, so the recording joins a real meeting in the workspace. Whether that is the same `local_capture_event` table with a manual identity or a sibling table is left to slice M3.
- **Does a Mac ad hoc meeting appear on the phone?** Recommended default, **open decision 9**: yes, when the private-agenda opt-in is on, through the existing `importOccurrence` path (`importID(dedupKey, …)`), so the meeting and its project match on both devices. The Mac's audio is **not** uploaded: the Mac transcribes its own captures as it does today, and owner decision 1 concerns phone recordings.
- **Mistaken Record.** At Stop, a recording shorter than a threshold (recommended 15 s, **open decision 10**) asks *Guardar* / *Descartar*. *Descartar* deletes the capture on that device and, when it was the only content of an ad hoc meeting, the meeting too (section 10). On the phone the upload does not start until this is answered; dismissing the question keeps the recording, so the default never loses data.

**Every phone recording is uploaded.**

- After Stop (and after the short-recording question, when shown), every capture is queued for upload into its meeting with the existing recording protocol.
- **Consent.** The manifest requires `consent: true`, and ADR 0010's privacy notice said audio is uploaded "only after explicit consent per recording". Automatic upload does not fit that sentence. Recommended default, **open decision 8, which blocks slice A3 and the privacy text**: a one-time, revocable setting, *Transcribir automáticamente mis grabaciones en la nube*, shown at sign-in or at the first capture and naming the processor; while it is on, each upload sends `consent: true` and `consent_at` records the upload; while it is off, captures stay on the phone listed as *no subida* with a per-recording upload action. The apps' existing reminder to tell everyone before recording is unchanged.
- **Above 256 MiB** (about 4.4 h): the recording stays on the phone in a visible *demasiado larga para subir* state and is never silently dropped. Splitting into segments is deferred until the UNKNOWN about recording length says it is needed.
- **Budget hold** (ADR 0010): a held job is `queued` with `quota_hold`, which both clients already display; nothing is lost and the Mac imports it once it completes.

### 10. Deleting a recording or a meeting (added 2026-12-02)

Owner decision 3 of 2026-12-02: deleting an unwanted recording — for example after tapping Record by mistake — on either device must propagate to the phone, the account service (R2 audio and transcript included) and, if it was already imported, the Mac library session; it must be guarded against accidents; and a recording deleted on purpose must never come back.

**Scope rule.**

- *Eliminar grabación* deletes one recording. If it is the only recording of an **ad hoc** meeting, the meeting is deleted with it, because that meeting exists only for its recording. In a calendar-derived or user-created meeting only the recording goes; the meeting stays.
- *Eliminar reunión* deletes the meeting and every recording in it (the existing meeting tombstone).
- No delete ever removes a project (section 6) or another recording of the same meeting.

**Server API — existing routes extended, one new table.**

```sql
-- coordinator/account-recording-deletes.sql (new, re-runnable). Ids and a time only: no title, text, size or digest.
CREATE TABLE IF NOT EXISTS account_recording_tombstones (
    user_id    TEXT NOT NULL,
    meeting_id TEXT NOT NULL,
    id         TEXT NOT NULL,
    deleted_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, meeting_id, id),
    FOREIGN KEY (user_id, meeting_id) REFERENCES account_meetings(user_id, id)
);
```

Meeting rows are kept as tombstones and removed only by account deletion, so the foreign key always resolves; the file sorts before `account-recording.sql`, which is harmless because it references only `account_meetings`.

- **`DELETE meetings/:id/recordings/:rid` is widened from `review`/`failed` to every status not already `disposing`.** One D1 batch: `UPDATE account_recordings SET status='disposing', transcript=NULL, claim=NULL, updated_at=? WHERE user_id=? AND meeting_id=? AND id=? AND status!='disposing' AND <live meeting>`, then `INSERT INTO account_recording_tombstones SELECT user_id, meeting_id, id, ? FROM account_recordings WHERE user_id=? AND meeting_id=? AND id=? AND status='disposing' ON CONFLICT DO NOTHING`. The second statement carries its own condition, because a D1 batch does not make one statement conditional on another. `disposeRemoved` then runs as it does after a meeting delete, and the cron remains the fallback.
- **Idempotent, including after disposal.** The response is `204` whenever the row is `disposing` or a tombstone exists, so a repeated delete stays `204` after the row is gone (today it becomes `404`). A delete for an id the service has **never seen**, in a live meeting of this user, writes the tombstone and returns `204`: that closes the race in which a delete overtakes an upload still in flight.
- **Paid work in flight.** A `submitting` or `processing` job can be deleted. The processor's writes are already guarded by `status!='disposing'`, so a result that arrives afterwards publishes nothing. Whatever the provider may have charged stays in ADR 0010's `committed_cents`; deleting the provider-side job follows ADR 0010 open decision 7. The comment on `discard` ("nothing else disposes of a paid result") is replaced: the owner may dispose of any result.
- **`410 {"error":"recording_deleted"}`** for a tombstoned id on `PUT …/recordings/:rid` (initialize), `PUT …/parts/:n`, `POST …/complete`, `POST …/delivered` and `GET …/transcript`. Initialize's `INSERT … SELECT` gains `AND NOT EXISTS (SELECT 1 FROM account_recording_tombstones …)` so the check and the insert are one statement, which is what stops a replayed phone outbox entry from resurrecting a deleted recording.
- **`GET meetings`**: every live meeting carries `deletedRecordings: [{id, deletedAt}]`, empty when none. A deleted meeting keeps today's shape (`deleted: true`, `recordings: []`) and stands for every recording it had. The status change in the same batch already bumps the account version, so no new trigger is needed.
- **`features.recordingDelete: true`** on `GET auth/session`. A client that does not see it keeps today's rule (only `review`/`failed`), so a new client against an old Worker degrades to the existing `409 recording_active`.
- **Older clients are unaffected.** Android before this change only offers *Descartar* for `review`/`failed`, which behaves exactly as before.
- **Meeting delete is unchanged** (`PUT meetings/:id` with `deleted: true`); initialize already refuses a recording in a deleted meeting.
- **Lifetime.** Tombstones are kept for the life of the account and join the account-deletion batch before `account_meetings`. Because they hold no audio digest, a later deliberate *Import Audio Files…* of the same file on the Mac is a new user action and is allowed.

**How a deletion interacts with `delivered_at`.**

- **Deleted before the Mac imported it.** The recording disappears from listings; the importer never sees it; nothing reaches the Mac.
- **Imported, then deleted on the phone.** The delivery row is disposed with the recording; the tombstone survives. On its next sync the Mac sees the id in `deletedRecordings` (or the meeting tombstone) for a session whose `accountImport` matches, and asks (below).
- **Import racing a delete.** The Mac writes `session.json`, then its queued `delivered` call gets `410`: the Mac clears the queue entry and treats it as an incoming deletion, with the same question.
- **Removed on the Mac only.** `delivered_at` stays set on the service, so the importer does not bring it back (section 4).

**Phone behaviour.**

- Entry points: *Eliminar grabación*, *Eliminar reunión*, and *Descartar* at Stop for a short recording (section 9).
- **One confirmation**, whose wording says so when the recording's transcript exists and has not reached the Mac.
- **Undo — recommended rule, open decision 11 (the window is the owner's call):** the delete is held on the phone for **10 seconds** behind a *Deshacer* action. During the hold nothing is sent and nothing is removed. After it the delete is **final**: the local audio is deleted, the pending upload is cancelled (`discardUpload`), and the `DELETE` (or the meeting delete, under the scope rule) is queued durably and retried until `204`, `404` or `410`. No server-side trash exists, because R2 deletion cannot be undone and a trash would keep third parties' audio longer for a case — the mistaken Record — in which the owner wants it gone. The phone's existing *Papelera* (`trashedAtMs`) stays a per-device hide for calendar occurrences and is not a deletion; option (b) of decision 11 is to build the undo window on it instead.
- **A deletion made on the Mac** (a tombstone or meeting tombstone arriving by sync) removes the recording and its local audio without a second question — the user already confirmed on the Mac — and shows a one-line notice, *Eliminada desde la Mac*. A `410` on an upload is handled the same way.

**Mac behaviour.**

- **Deleting an imported session** (one with `accountImport`) opens a dialog whose default is *Cancelar* and which offers two explicit actions: *Eliminar en todos los dispositivos* queues the account delete (recording or meeting, by the scope rule) and then removes **only this session folder** through `RecordingDeletionService`; *Quitar solo de esta Mac* removes the folder and leaves the phone and the service untouched, with `delivered_at` preventing a re-import.
- **A deletion arriving from the phone** for a session already in the library is **never applied silently**. The Mac lists it in the workspace — *Eliminada en el teléfono: <título>. ¿Eliminarla también de la biblioteca?* — without a blocking alert. *Eliminar* removes only that session folder: not other sessions of the same meeting, not the project, and the Obsidian note keeps its text while `clearRecordingPath` clears the link exactly as a local delete does today. *Conservar* keeps the session as a local-only copy, sets `accountImport.deletedOnAccountAt`, and the session is never re-linked, re-uploaded or asked about again.
- **Mac captures** (no `accountImport`) are deleted locally as today. If the session is the only recording of an ad hoc meeting mirrored into the account (open decision 9), the same dialog also deletes the mirrored meeting.
- **Undo** follows the same rule as the phone: a 10-second *Deshacer* hold before the folder is removed and the delete is sent.

### 11. Imported transcripts and imported audio files are one kind of library session (added 2026-12-02)

Two features now put sessions into the Mac library that the Mac did not record: this ADR's account importer (text only) and *Import Audio Files…* on `feat/mac-import-audio` (audio, then a local transcription). They must look like one kind of session and must not import the same recording twice.

- **One shape.** Both are ordinary `RecordingSession` folders with `sourceKind = .manual` — or `.calendarMeeting` when the account meeting was created from one of the Mac's own occurrences — and **no new enum case and no new required field**. Each carries one optional provenance struct: `importedAudio: ImportedAudioSource?` (already on the branch) or a new sibling `accountImport: AccountImportSource?` holding `{accountPartition, meetingID, recordingID, provider?, audioSHA256?, importedAt, deletedOnAccountAt?}`. `accountPartition` is the same origin-and-user partition `AccountCalendarCache` uses, so a tombstone from one account can never touch a session imported from another. A text-only account import also sets `audioAvailable = false` (section 4).
- **Per-source keys.** An account import is identified by `(accountPartition, meetingID, recordingID)` from the library scan, backed by `delivered_at` on the service. A file import is identified by `importedAudio.sha256`, with `eventDedupKey = "import:<sha256>"`.
- **Across sources.** The service already stores the uploaded file's whole SHA-256 from the manifest; `view` starts returning it as `audioSha256`, which collects nothing new. Before importing an account transcript, the importer looks for a session whose `importedAudio.sha256` equals `audioSha256`. If one exists it **links** instead of importing: it sets `accountImport` on that session, keeps that session's own audio and transcript untouched, calls `delivered`, and creates nothing. In the other direction, *Import Audio Files…* reports a duplicate when `accountImport.audioSHA256` equals the file's digest.
- **The limit, stated.** This matches byte-identical files only. A file copied off the phone unmodified matches; a re-encoded or trimmed copy does not, and then the owner sees two sessions, either of which can be deleted. Nothing is merged on a guess.
- **Deletes.** A linked session is an imported session for section 10's purposes: an account deletion arriving for it asks before anything is removed, and declining keeps the audio and transcript the Mac already had.
- **The legacy phone recordings.** Imported with *Import Audio Files…*, and not uploaded by the store migration (section 9). If the owner later uploads one from the phone anyway, the link above prevents a second library session, but the provider will still be paid for a second transcription.
- **Order.** `feat/mac-import-audio` and slice M1 both edit `RecordingSession.swift`, so that branch lands first and M1 builds on its `ImportedAudioSource`.

### 12. Implementation slices (added 2026-12-02)

Each slice is one PR. **No slice deploys anything.** Every staging and production deploy, every secret, and every change to production configuration (switching the retention pass on included) is done by the owner, and nothing reaches production without the owner's explicit approval under ADR 0010's phases. Validation is local and diff-scoped (`docs/ci-policy.md`): `npm test` (`node --test`) in `coordinator/` and the workerd smoke for the server, `make test` for the Mac, Gradle unit tests for Android; no hosted run is implied.

*Parallel* below means safe to develop at the same time in separate worktrees; slices that edit the same file are sequenced even when they are logically independent. All Android slices are blocked until ADR 0008 / PR #8 is on `main`; server and Mac slices are not, because they touch neither the Órbita bridge nor the Android outbox.

| # | Slice | Depends on | Parallel with | Verification it owns | Needs a production deploy to take effect |
| --- | --- | --- | --- | --- | --- |
| S0 | Name-normalisation test vectors (section 1), committed once; JavaScript assertions first | — | everything | Vectors pass in the Worker; Swift and Kotlin assertions are added by M2 and A4 | No |
| S1 | Server project registry: `account-sync-projects.sql`, version triggers, `GET`/`PUT projects`, adoption by name key on meeting writes, orphan deletion removed, re-key pass, deletion batch, `features.projectSync` | S0 | S4a (both touch `account-auth.mjs`; expect a small rebase), M1, M3, A1 | **Cross-account isolation**; **replay** of create, rename and delete without receipts; concurrent rename; **rename race** against delete; `name_taken` adoption incl. archived; `project_in_use`; tombstone never resurrected; `account-retention.sql` re-applied twice; old-client conflict path; schema applied twice | **Yes** |
| S2 | Server delivery and retention: `account-recording-delivery.sql`, `POST …/delivered`, `delivered` and `audioSha256` in `view`, 7-day audio pass (disabled by default), deletion batch | S1 (shares `account-versions.sql`, `account-deletion.mjs`) | M2, A2, A4 | `delivered` idempotent and owner-scoped; audio removed at 7 days and not before; stored transcript survives; undelivered audio never removed; pass re-run is a no-op; disabled switch respected | **Yes**, and the owner switches the pass on |
| S3 | Server recording delete: `account-recording-deletes.sql`, widened `DELETE`, pre-emptive tombstone, `410 recording_deleted`, `deletedRecordings`, `features.recordingDelete` | S2 (shares `account-recording.mjs`) | M4, A3 | Delete in every status; repeated delete `204` before and after disposal; **delete-then-reupload** and **delete-then-reimport** at the API; late processor result publishes nothing; tombstones survive disposal and go with the account; **cross-account isolation** of tombstones; old-client *Descartar* unchanged | **Yes** |
| S4a | ADR 0010 admission and provider hardening: `ACCOUNT_ALLOWED_EMAILS` with legacy alias, `ACCOUNT_RELAXED_LIMITS`, `ACCOUNT_ALLOWED_PROVIDERS`, `503 roster_unconfigured`, `400 provider_not_allowed`; `wrangler.account.production.jsonc` committed but not deployed | — | S1, M1, M3, A1 | ADR 0010 phase-0 negative cases for roster and provider; staging and local configs keep today's behaviour with the flag; production config has no flag | **Yes** (it is part of the first production deploy) |
| S4b | ADR 0010 spend ledger: `account_spend`, both provider rates, `durationMs` with plausibility band, budget test inside the claim `UPDATE`, `quota_hold`, `review` counted | S3 (shares `account-recording.mjs`) | M5, A5 | Claim that would cross the budget is held with no ledger row; poll of a submitted job never held; undefined budget holds every job; `review` counted; UTC month boundary | **Yes** |
| M1 | Mac text-only sessions and provenance: `audioAvailable`, `accountImport`, every audio-reading caller tolerates a missing file | `feat/mac-import-audio` merged | S1, S4a, M3 | One test per caller — playback, mixdown, export, re-transcription, `RecordingRecovery.reconcileInterruptedCaptures`; an older-build decode fixture with the new optional fields | No |
| M2 | Mac project sync: project map, project queue, reconciliation preview and receipt, `confirmedCopy` looks up the map first | S0, S1 | S2, A2, A4 | Normalisation vectors in Swift; local key collisions block the push; receipt replay reverts an adoption; queue survives restart **offline**; **rename race** parks a conflict; incoming tombstone archives, never deletes | No (exercised against a local Worker; real use needs S1 in production) |
| M3 | Mac ad hoc meeting and name prompt: start first, persisted local event, placeholder end replaced at Stop, non-blocking prompt, short-recording *Descartar*, account mirror if open decision 9 is accepted | — | S1, S4a, M1 | Recording continues while the prompt is open; skip keeps the placeholder; end updated at Stop; *Descartar* removes the session and the ad hoc event; mirror appears in the account with its project | No |
| M4 | Mac transcript import: importer, durable `delivered` queue, speaker mapping, event linking, project assignment row (straight into the project), cross-source linking | S2, M1, M2 | S3, A3 | Import shape and per-provider speaker fixtures; queue survives restart **offline**; no re-import after *Quitar solo de esta Mac*; cleared account cache causes no re-import; `local-import` excluded; `review` never auto-imported; `audioSha256` link and its reverse; **cross-account**: sessions of one account never linked by another | No (real use needs S2 in production; ADR 0010 phase 1a checks it against a real provider) |
| M5 | Mac delete handling: incoming deletions listed and confirmed, *Eliminar en todos los dispositivos* / *Quitar solo de esta Mac*, 10-second hold, `410` on `delivered` | S3, M4 | S4b, A5 | Confirm removes only that session; *Conservar* is never asked again and never re-imported; delete everywhere queued **offline** and sent later; **delete-then-reimport** end to end against a local Worker; tombstones of another account ignored | No (real use needs S3 in production) |
| A1 | Android store unification: account-scoped store for every capture, migration without upload, signed-out pending scope and adoption at sign-in, bridge actions retargeted; design note against ADR 0008 first | PR #8 on `main` | S1, S4a, M1, M3 | Migration keeps every capture and uploads none; signed-out capture adopted after sign-in; sign-out moves; a downgrade keeps the data readable | No |
| A2 | Android ad hoc meeting and name prompt, short-recording *Descartar* | A1 | S2, M2, A4 (coordinate the bridge action table) | Meeting created at Record; **offline** create acknowledged before upload; name folded into an unsent create, separate edit with new `mutationId` after; **rename race** with the Mac parks a conflict; *Descartar* uploads nothing | No |
| A3 | Android upload of every recording: queue on Stop, consent setting (open decision 8), above-256-MiB state, held states | A2, open decision 8 answered | S3, M4 | Every capture enqueued once; **replay** of parts and `complete`; **offline** queue survives restart; setting off keeps captures local; oversize state visible | No (real use needs production, ADR 0010 phase 1b) |
| A4 | Android project sync: `{id, name}` projects, `projectId` on meetings, project queue, reconciliation, rename/archive/delete | S0, S1, A1 | S2, M2, A2 | Normalisation vectors in Kotlin; bare-name migration; `Obra`/`obra` collision blocks the push; queue survives restart **offline**; **rename race**; **cross-account** ids never resolve | No |
| A5 | Android delete propagation: *Eliminar grabación* / *reunión*, scope rule, 10-second hold, incoming deletions, `410` handling | S3, A3 | S4b, M5 | Hold sends nothing; after it, local audio gone and upload cancelled; **delete-then-reupload** from a stale outbox entry recreates nothing; incoming deletion from the Mac removes local audio; **cross-account** tombstones ignored | No |
| D1 | Docs and privacy: privacy notice, Play data-safety form, `docs/agenda-privada.md` runbook (7-day retention, every recording uploaded, consent setting, delete semantics, processor name, region and retention) | Open decisions 8 and ADR 0010 provider retention answered | everything | Text matches sections 7, 9 and 10 and ADR 0010; owner approval of the wording | No, but it must be published before ADR 0010 phase 1b |
| X1 | Cross-device end-to-end on staging: ad hoc capture on the phone, upload, import on the Mac into its project, rename on both, delete on each side, re-import and re-upload attempts | all of the above | — | The scenarios above, end to end, with two devices and the two synthetic staging accounts | Staging deploy by the owner; production is ADR 0010 phase 1a/1b |

**Waves.** 0: S0. 1: S1, S4a, M1 (after `feat/mac-import-audio`), M3, A1 (after PR #8). 2: S2, M2, A2, A4. 3: S3, M4, A3. 4: S4b, M5, A5. 5: D1 finalised, X1. The server chain S1 → S2 → S3 → S4b is sequential because those slices share `account-recording.mjs`, `account-versions.sql` and `account-deletion.mjs`.

## Rationale

The owner's requirement is symmetric ("always match"), so neither device can be the sole authority: D fails the moment the Mac is off and the phone wants a new project, which is what the phone does today. Among the symmetric options, the deciding insight is that **a project has a natural key and a meeting does not**. Making the normalised name unique on the service turns first synchronisation from a hand-merged mess into a converging protocol, and it simultaneously removes the need for mutation receipts, because every project write becomes idempotent on replay. That is why B is smaller than the draft's B′ — one new table for projects instead of three, no cursor, no receipts — while being *more* correct about duplicates. C was rejected not for size but because the server needs rows anyway for the foreign key, the uniqueness index and the in-use check, so a registry document would sit on top of them. F is the only delivery option that satisfies "only transcriptions must be saved", and the delivery flag is what turns "never lost" from a wish into a checkable condition in both directions: nothing is destroyed before the Mac has it, and nothing the owner deleted comes back.

For the 2026-12-02 additions the same rule — smallest correct change on existing machinery — picks each mechanism. The ad hoc meeting reuses the meeting create and the Mac's `LocalCaptureEvent` pattern rather than adding a "recording without meeting" concept to three codebases. Recording deletion extends the existing `DELETE` route and meeting tombstone rather than adding a trash, and adds exactly one table, because the code shows that nothing else survives disposal and that `initialize` would otherwise resurrect a deleted id. Undo is a client-side hold, not a server state, because R2 deletion cannot be reversed and the main use case — a mistaken Record — wants the audio gone. Cross-source deduplication reuses a digest the service already stores rather than fingerprinting text.

## Consequences

- Three new tables (`account_project_state`, `account_recording_delivery`, `account_recording_tombstones`), one unique index, three new endpoints (`GET projects`, `PUT projects/:id`, `POST …/delivered`), a widened `DELETE …/recordings/:rid`, a cron retention pass, and a reconciliation step the user sees once per device. No new service, binding, queue or dependency.
- Every phone recording is uploaded and transcribed, so the transcription bill follows the owner's whole recording volume, not a subset. ADR 0010's volume figure is derived and must be re-measured in phase 2.
- The phone's storage model changes (one store, a signed-out pending scope); that is slice A1 and its design note.
- Deletion becomes a first-class, propagating, irreversible action after a 10-second hold (recommended). A mistaken confirm loses the recording everywhere except a Mac session the owner chose to keep.
- Ad hoc meetings appear in the account for every capture without a calendar event, so the agenda gains entries titled with placeholders until named.
- A new project queue on **both** clients; the meeting outbox cannot carry these mutations.
- Normalised names become unique per account. Two genuinely different projects whose names differ only by case or accent can no longer coexist; the reconciliation preview and the receipt are the safeguard.
- Project names and empty projects stop being garbage-collected, so an account accumulates labels it would previously have dropped; deletion becomes deliberate and only applies to empty projects.
- The Mac library gains sessions with no audio. Every code path that reads `micURL` must tolerate its absence — `RecordingRecovery` included. This is the main implementation risk.
- After delivery the Mac library holds a durable copy of each transcript; the service keeps its own copy until a deliberate delete or an account delete, and the 7-day retention removes cloud audio only. The library is the *sole* copy only after a deliberate cloud delete the owner declined to apply on the Mac. Whether that library is backed up is UNKNOWN and is treated as "not backed up" (owner decision of 2026-12-02).
- The phone gains rename, archive and delete for projects, which changes the Órbita bridge surface (ADR 0008 counts bridge actions as a reconsideration trigger).
- Calendar-event and series assignments remain Mac-local. The phone will not inherit a project from a Mac calendar rule.

## Security and privacy

- Every row stays keyed by the authenticated `user_id`; project ids are validated as UUIDs exactly as meeting ids are, and all new queries are scoped to the owner.
- Project names are user content: bounded at 120 characters, control characters rejected (which is also what makes the backfill's `char(31)` key unforgeable), never logged. Tombstones keep no name in either table.
- The name key is derived from user content and is stored; it is as sensitive as the name and is treated the same way.
- No calendar identifier leaves the Mac: `dedupKey` and iCalUID are hashed with the account partition before use as an account id, as today.
- Imported library files keep the existing `0700`/`0600` permissions used by `AccountTranscriptCache` and `TranscriptStore`.
- Importing into the library copies cloud text onto disk permanently; the privacy settings screen must say so, and the account-deletion copy must state that library copies are not removed.
- Recording tombstones hold ids and a time only — no title, text, size or audio digest — and are scoped to the owner like every other row; a tombstone of one account never affects another account's data on the service or on the Mac (`accountPartition`, section 11).
- `audioSha256` in `view` returns to its owner a digest the service already holds from the manifest; nothing new is collected.
- Uploading every recording turns the per-recording consent of ADR 0010's notice into a standing, revocable setting (open decision 8); the privacy notice and Play disclosure must describe that and the 7-day audio retention (slice D1).
- A deliberate delete removes the R2 audio and transcript and the D1 row; what the provider kept is governed by ADR 0010 open decision 7.

## Cost and operations

No new paid component. D1 rows and R2 objects are unchanged in kind; project and tombstone rows are negligible. The 7-day retention in section 7 caps stored cloud audio at about a week of delivered recordings plus whatever is still undelivered. Uploading every recording raises transcription spend to the owner's full volume, which ADR 0010's budget ceiling bounds. The extra traffic per sync is one `GET projects`, gated by the existing account version. Operationally, reconciliation is the only moment needing attention — user-initiated, with a preview and a receipt. Validation for this work is local and diff-scoped under `docs/ci-policy.md`; nothing here authorises hosted spending or deployment.

## Migration

The slice order is section 12; the steps below are the data and deployment order the owner follows, and every apply and deploy in them is the owner's.

1. Land ADR 0008 / PR #8 on `main` before any Android slice; land `feat/mac-import-audio` before slice M1.
2. Apply `coordinator/account-sync-projects.sql` and the extended `account-versions.sql` to staging D1 (re-runnable), and confirm the backfill produced one state row per existing label with no duplicate live key.
3. Deploy the service with `features.projectSync` on; verify the old-build path (`PUT meetings` with a derived id whose name is taken) adopts and is surfaced as a conflict, not a duplicate.
4. Ship the Mac project map, queue, reconciliation and importer behind the existing private-agenda opt-in, with the text-only session tests green.
5. Ship the phone project store change; existing bare names are migrated to `{id, name}` on first launch by adopting matched account ids and minting UUIDs for the rest.
6. Re-apply `account-retention.sql` to confirm it no longer deletes unused labels.
7. Apply `account-recording-delivery.sql` and `account-recording-deletes.sql`; deploy S2 and S3 with `features.recordingDelete` on; verify on staging that a deleted recording id cannot be re-uploaded or re-imported.
8. Ship the Android store unification (no automatic upload of existing captures), then ad hoc meetings, then upload of every recording once the consent setting (open decision 8) is decided, then delete propagation.
9. Switch on the 7-day audio retention pass (section 7) with the owner's confirmation of open decision 3's reading. It is irreversible for the audio it removes; it never removes text.

## Rollback

Each step reverses independently, and each is reversible except where stated.

- **Service:** reverting the Worker leaves the new tables unused. The unique index is the one change that constrains existing data; dropping it restores the old permissiveness without data loss. **One revert is not inert:** a reverted Worker resumes deleting labels no meeting references (`projectWrites`), which would leave live `account_project_state` rows with no `account_projects` name row behind them. A rollback that goes back past this change must therefore either drop the state table or re-run the backfill afterwards; `GET projects` must in any case tolerate a state row whose name is missing by reporting it rather than failing the request.
- **Mac:** shipping the previous build. Imported folders stay readable, because they use no new enum case and no new required field. The reconciliation receipt is what makes a wrong first sync reversible — unbind the pair, archive the local copy, create a new project; without replaying it, adoption is **not** automatically undoable, and that is the single irreversible step in this ADR.
- **Phone:** the store migration keeps the names it started from, so a downgrade keeps the local list intact; the account ids are lost and are re-adopted by name on the next reconciliation.
- **Retention:** the 7-day pass deletes audio irreversibly. Switching it off or reverting the code stops further deletion; it does not restore deleted objects. This is why it is last in the migration order and ships disabled.
- **Recording delete:** a confirmed delete is irreversible once the hold has passed; reverting the Worker does not bring anything back. Reverting to a Worker without tombstones (or dropping `account_recording_tombstones`) **reopens re-upload resurrection** — a stale phone outbox entry could recreate a deleted recording — so a rollback past S3 must keep the table and the `initialize` check, or first confirm that no phone has a pending upload for a tombstoned id.
- **Phone store unification:** the design note for A1 must state its own downgrade path; this ADR requires only that a downgrade keep every capture readable.

No migration step deletes a transcript. Transcripts are deleted only by a deliberate user delete (section 10) or an account delete (ADR 0007).

## Reconsideration triggers

- A second real user, or any project shared between accounts: the ownership model and the per-user name uniqueness both change.
- Project counts large enough that a full list or forever-tombstones stop being negligible — at which point the cursor rejected here becomes worth adding.
- The owner finds that normalised-name uniqueness merges projects they wanted separate.
- The owner decides the phone should receive audio after all, or changes the retention option.
- A Google or Outlook calendar mirror lands, which would make event-level and series-level assignment synchronisation meaningful.
- Measured sync lag that misses the stated 20 s / 15-minute envelope, or conflict resolution that users find surprising in practice.
- The Mac-backup answer turns out to be "no backup", which reopens whether the service may ever delete text, or whether a second copy is needed.
- Deletes made by mistake despite the confirmation and hold, which would argue for a longer undo window (open decision 11).
- Duplicate library sessions from re-encoded copies of the same audio becoming common, which would justify matching on more than the byte digest.
- Phone recordings above 256 MiB occurring in practice, which would make segmenting uploads necessary.

## Open owner decisions

**Status on 2026-12-02.** Decisions 1–7 are answered or held at their recommended default by the owner; the schema-gating decisions (2, 3, 4) are settled, so `account-sync-projects.sql` may be written to a database once the cross-provider review is done. Decisions 8–11 are new, arise from the 2026-12-02 requirements, and each has a recommended default.

1. ~~Which phone recordings travel.~~ **Answered 2026-12-02: every recording** (*wide*), plus ad hoc meetings with a non-blocking name prompt on both devices and one phone store. Sections 9–10. Was: *wide* (recommended), *narrow*, *deferred*.
2. ~~**(schema)** Is `archived` shared or per-device?~~ **Held at the default 2026-12-02: shared.**
3. ~~**(schema)** Cloud audio retention.~~ **Answered 2026-12-02: (a) with N = 7 days after `delivered_at`** (was recommended N = 30). Section 7. **One confirmation is asked of the owner:** that the pass may be switched on without waiting for decision 7, because it removes audio only and the transcript stays on the service (section 7, *The backup gate, reconsidered*). Until confirmed, it ships disabled.
4. ~~**(schema)** Is a real project delete allowed?~~ **Answered 2026-12-02: yes, from either device, empty projects only; everything else is archived.** Section 6. Recording and meeting deletion is section 10.
5. ~~Imported sessions: project folder or inbox?~~ **Answered 2026-12-02: straight into the project.**
6. ~~Do records and links satisfy "always match"?~~ **Held at the default 2026-12-02: yes, records and links only.**
7. Is `AppPaths.recordingsDir` backed up? **Held at the default 2026-12-02: treated as not backed up until the owner says otherwise.** Still UNKNOWN; it no longer gates the audio retention pass (decision 3) but would gate any future proposal to delete cloud *text* automatically.
8. **New — consent for automatic upload** (section 9). Options: *a one-time, revocable setting naming the processor; while on, every recording uploads with `consent: true`; while off, captures stay local with a per-recording upload action* (recommended); *ask per recording at Stop*, which keeps ADR 0010's current wording but adds a question to every capture; *upload with no setting*, not recommended. **Blocks slice A3 and the privacy text (D1).**
9. **New — does a Mac ad hoc meeting appear on the phone?** Options: *yes, mirrored into the account when the private-agenda opt-in is on; the Mac's audio is not uploaded* (recommended); *no, Mac ad hoc meetings stay Mac-local*. Affects slice M3 only.
10. **New — the short-recording threshold for *Descartar* at Stop.** Options: *15 seconds* (recommended); another figure; *always ask*. Affects slices M3 and A2; easy to change later.
11. **New — the undo window for deleting a recording or meeting** (section 10). Options: *10 seconds, held on the device before anything is sent; final afterwards* (recommended); *(b) a Papelera of N days on the device that made the delete, with the delete sent when it is emptied or expires; until then the recording stays in the cloud and may reach the Mac*; *(c) no undo, confirmation only*. There is no server-side trash in any option. Affects slices M5 and A5.

## Review record

**Note added 2026-12-02.** The owner's decisions of 2026-12-02 (Context) supersede the recommended defaults that the responses below proposed or kept: every phone recording travels (finding 2's *wide* reading, now decided rather than recommended); cloud audio is deleted **7** days after delivery, not 30 (finding 7); only empty projects may be deleted (finding 6, confirmed) and recording deletion is added as section 10; imports go straight into their project. The rows below are left as written on 2026-12-01. Sections 9–12 were added after that review and **have not been reviewed by anyone**; the different-provider review still owed must cover them.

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
