import {meetingPhotosEnabled} from "./account-features.mjs";
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const isAccountId = value => typeof value === "string" && uuid.test(value);

// ADR 0009 section 1. One algorithm in three languages; docs/project-name-vectors.json is the shared
// table the Worker, the Mac and the phone all assert. Marks are dropped before lowercasing so that a
// dotted capital I decomposes to a plain "i" everywhere. Lowercasing is the simple per-character
// mapping the three languages agree on, not full case folding, so "ß" stays "ß". It lives here, next
// to the name validation the meeting path already applies, so the registry imports in one direction.
export function nameKey(name) {
  return String(name).normalize("NFKD").replace(/\p{M}/gu, "").toLowerCase().replace(/\s+/gu, " ").trim();
}

// Names are user content: bounded, free of control characters and never logged.
export function projectName(value) {
  const name = typeof value === "string" ? value.trim() : "";
  if (!name || name.length > 120 || /[\u0000-\u001f\u007f]/u.test(name)) return null;
  return name;
}

export function accountJSON(body, status = 200) {
  return Response.json(body, {status, headers: {"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"}});
}
const fail = (error, status) => accountJSON({error}, status);
// A tombstone keeps no schedule. Clients still parse every row's times as ISO 8601 instants.
const TOMBSTONE_INSTANT = "1970-01-01T00:00:00.000Z";

// Require an explicit offset. Device time zones and local DST settings must not change an instant.
export function instant(value) {
  if (typeof value !== "string") return null;
  const match = /^(\d{4})-(\d{2})-(\d{2})T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d{1,9})?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/.exec(value);
  if (!match) return null;
  const date = new Date(match[0].slice(0, 10) + "T00:00:00Z");
  if (!Number.isFinite(date.valueOf()) || date.toISOString().slice(0,10) !== value.slice(0,10)) return null;
  const time = Date.parse(value);
  if (!Number.isFinite(time)) return null;
  const canonical = new Date(time).toISOString();
  // Offset conversion can cross from 0000/9999 to a signed six-digit UTC year.
  return canonical.length === 24 ? canonical : null;
}

// Both predicates bind [owner, meetingId, end, start]. All stored instants have the same UTC format.
// Capturing what happened during a meeting never makes the user busy a second time.
export const scheduleAvailable = `NOT EXISTS (
  SELECT 1 FROM account_meetings m
  LEFT JOIN account_meeting_details d ON d.user_id=m.user_id AND d.meeting_id=m.id
  LEFT JOIN account_google_event_refs ref ON ref.user_id=m.user_id AND ref.meeting_id=m.id
  WHERE m.user_id=? AND m.id<>? AND m.deleted=0 AND m.start_at<? AND m.end_at>?
  AND COALESCE(d.kind,'meeting')='meeting' AND COALESCE(ref.busy,1)=1
) AND NOT EXISTS (
  SELECT 1 FROM account_google_bookings
  WHERE user_id=? AND meeting_id<>? AND state='reserved' AND start_at<? AND end_at>?
)`;

export function validatedMeetingUrl(value) {
  if (typeof value !== "string" || value.length > 2048 || !/^https:\/\//i.test(value) ||
      /[\s\\\u0000-\u001f\u007f]/u.test(value)) return null;
  try {
    const url = new URL(value);
    return url.protocol === "https:" && url.hostname && !url.username && !url.password ? url.href : null;
  } catch {
    return null;
  }
}

function serialize(row, recordings = [], photos = []) {
  const project = row.project_id && !row.deleted ? {id: row.project_id, name: row.project_name} : null;
  const googleBooking = row.google_account && !row.deleted ? serializeRef(row) : null;
  return {id: row.id, title: row.title, startAt: row.start_at, endAt: row.end_at,
    revision: row.revision, deleted: Boolean(row.deleted), project, recordings: row.deleted ? [] : recordings,
    kind: row.kind ?? "meeting", meetingUrl: row.deleted ? null : row.meeting_url ?? null, googleBooking,
    photos: row.deleted ? [] : photos};
}

function serializeRef(row) {
  return {account:row.google_account,calendarId:row.calendar_id,eventId:row.event_id,
    marker:row.marker,updatedAt:row.updated_at,status:row.provider_status,busy:Boolean(row.busy)};
}

const meetingWithProject = `SELECT m.*, p.id AS project_id, p.name AS project_name, details.kind, details.meeting_url,
  ref.google_account, ref.calendar_id, ref.event_id, ref.marker, ref.updated_at, ref.status AS provider_status, ref.busy FROM account_meetings m
  LEFT JOIN account_meeting_details details ON details.user_id=m.user_id AND details.meeting_id=m.id
  LEFT JOIN account_google_event_refs ref ON ref.user_id=m.user_id AND ref.meeting_id=m.id
  LEFT JOIN account_meeting_projects link ON link.user_id=m.user_id AND link.meeting_id=m.id
  LEFT JOIN account_projects p ON p.user_id=link.user_id AND p.id=link.project_id`;

// Read the version first. A concurrent commit remains visible on the next poll.
export async function accountVersion(env, userId) {
  return await env.ACCOUNT_DB.prepare("SELECT version FROM account_calendar_versions WHERE user_id=?")
    .bind(userId).first("version") ?? "00000000000000000000000000000000";
}

export async function listMeetings(env, userId, recordingsFor, since = null) {
  const version = await accountVersion(env, userId);
  if (since === version) return accountJSON({unchanged: true, version});
  const {results} = await env.ACCOUNT_DB.prepare(
    meetingWithProject + " WHERE m.user_id = ? ORDER BY m.start_at, m.id"
  ).bind(userId).all();
  const byMeeting = new Map();
  for (const {meetingId, ...recording} of await recordingsFor(env, userId)) {
    if (!byMeeting.has(meetingId)) byMeeting.set(meetingId, []);
    byMeeting.get(meetingId).push(recording);
  }
  // ADR 0012 revision 3 P1. Photos are listed exactly where they can be served: one answer for
  // `features.meetingPhotos`, the routes and this list, so a switched-off service never shows a
  // row whose bytes it would refuse to hand over.
  const photosByMeeting = new Map();
  if (meetingPhotosEnabled(env)) {
    const stored = await env.ACCOUNT_DB.prepare(`SELECT meeting_id,photo_id,content_type,bytes,width,height,source,created_at
      FROM account_meeting_photos WHERE user_id=? AND stored=1 AND deleted_at IS NULL
      ORDER BY meeting_id, created_at, photo_id`).bind(userId).all();
    for (const row of stored.results) {
      if (!photosByMeeting.has(row.meeting_id)) photosByMeeting.set(row.meeting_id, []);
      photosByMeeting.get(row.meeting_id).push({id: row.photo_id, contentType: row.content_type, bytes: row.bytes,
        width: row.width ?? null, height: row.height ?? null, source: row.source ?? null, createdAt: row.created_at});
    }
  }
  const removed = await env.ACCOUNT_DB.prepare(
    "SELECT meeting_id, id, deleted_at FROM account_recording_tombstones WHERE user_id=? ORDER BY meeting_id,id"
  ).bind(userId).all();
  const deletedByMeeting = new Map();
  for (const row of removed.results) {
    if (!deletedByMeeting.has(row.meeting_id)) deletedByMeeting.set(row.meeting_id, []);
    deletedByMeeting.get(row.meeting_id).push({id: row.id, deletedAt: row.deleted_at});
  }
  // A second device can repair an interrupted Google insert by positively reading the exact
  // provider reference. Pending reservations are never reported as confirmed meetings.
  const pending = await env.ACCOUNT_DB.prepare(`SELECT b.meeting_id,b.title,b.start_at,b.end_at,r.*,r.status AS provider_status
    FROM account_google_bookings b JOIN account_google_event_refs r USING(user_id,meeting_id)
    WHERE b.user_id=? AND b.state='reserved' ORDER BY b.start_at,b.meeting_id`).bind(userId).all();
  const pendingGoogleBookings = pending.results.map(row => ({id:row.meeting_id,title:row.title,
    startAt:row.start_at,endAt:row.end_at,googleBooking:serializeRef(row)}));
  return accountJSON({version, pendingGoogleBookings, meetings: results.map(row => {
    const meeting = serialize(row, byMeeting.get(row.id), photosByMeeting.get(row.id));
    if (!meeting.deleted) meeting.deletedRecordings = deletedByMeeting.get(row.id) ?? [];
    return meeting;
  })});
}

export function meetingMutation(body) {
  if (!body || !isAccountId(body.mutationId) ||
      !Number.isSafeInteger(body.baseRevision) || body.baseRevision < 0 ||
      (body.acceptScheduleConflict !== undefined && typeof body.acceptScheduleConflict !== "boolean") ||
      (body.deleted !== undefined && typeof body.deleted !== "boolean")) return null;
  const deleted = body.deleted === true;
  if (deleted && body.baseRevision === 0) return null;
  const title = typeof body.title === "string" ? body.title.trim() : "";
  const start = instant(body.startAt), end = instant(body.endAt);
  if (!deleted && (!title || title.length > 512 || !start || !end || Date.parse(end) <= Date.parse(start))) return null;
  const kind = body.kind;
  if (kind !== undefined && kind !== "meeting" && kind !== "capture") return null;
  // Captures record elapsed time. File imports and offline recordings may arrive much later.
  if (!deleted && kind === "capture" && Date.parse(end) > Date.now() + 300_000) return null;
  const meetingUrl = body.meetingUrl == null ? body.meetingUrl : validatedMeetingUrl(body.meetingUrl);
  if (body.meetingUrl != null && !meetingUrl) return null;
  let project = body.project, projectKey = null;
  if (project !== undefined && project !== null) {
    const name = projectName(project?.name);
    if (!isAccountId(project?.id) || !name) return null;
    projectKey = nameKey(name);
    // A name that normalises away cannot take part in the registry's uniqueness rule.
    if (!projectKey) return null;
    project = {id: project.id.toLowerCase(), name};
  }
  // `projectKey` stays outside `project` so the mutation fingerprint of an identical body is
  // unchanged and a receipt written by an earlier build still replays.
  return {id: body.mutationId.toLowerCase(), base: body.baseRevision, deleted, title: deleted ? "" : title,
    start: deleted ? null : start, end: deleted ? null : end, project, projectKey, meetingUrl, kind,
    acceptScheduleConflict: body.acceptScheduleConflict === true};
}

export function projectWrites(db, change, owner, meetingId) {
  if (!change.deleted && change.project === undefined) return [];
  // Only a successful new meeting mutation may alter its project. Replays, competing
  // writes and pre-project clients keep the last explicitly saved association.
  const accepted = `EXISTS (SELECT 1 FROM account_meetings WHERE user_id=? AND id=? AND last_mutation=?)
    AND NOT EXISTS (SELECT 1 FROM account_meeting_mutations WHERE user_id=? AND mutation_id=?)`;
  const guard = [owner, meetingId, change.id, owner, change.id];
  // An empty project is a synchronised record now (ADR 0009 section 6), so a label no meeting uses
  // is kept. Only `PUT projects/:id` with `deleted: true` removes one, and only while it is empty.
  if (change.deleted || !change.project) {
    return [db.prepare(`DELETE FROM account_meeting_projects WHERE user_id=? AND meeting_id=? AND ${accepted}`)
      .bind(owner, meetingId, ...guard)];
  }
  const {id, name} = change.project, key = change.projectKey;
  // Resolved inside the batch, in the order of ADR 0009 section 2: a known live id links; an id the
  // registry tombstoned is never resurrected and leaves the meeting with no project; an unknown id
  // whose name key is taken adopts that project; an unknown id with a free key creates one.
  // Both branches join the name row the link's foreign key points at: a live state row whose name
  // row an older build removed degrades to no project, exactly like a tombstone, rather than
  // raising the foreign key and rolling the whole meeting edit back.
  const resolved = `COALESCE(
    (SELECT s.id FROM account_project_state s
       JOIN account_projects p ON p.user_id=s.user_id AND p.id=s.id
       WHERE s.user_id=? AND s.id=? AND s.deleted=0),
    (SELECT s.id FROM account_project_state s
       JOIN account_projects p ON p.user_id=s.user_id AND p.id=s.id
       WHERE s.user_id=? AND s.name_key=? AND s.deleted=0
       AND NOT EXISTS (SELECT 1 FROM account_project_state t WHERE t.user_id=? AND t.id=?)))`;
  const resolve = [owner, id, owner, key, owner, id];
  // The id must be unknown to the registry and the key free, so neither the unique index nor the
  // primary key can raise and roll the meeting write back.
  const fresh = `NOT EXISTS (SELECT 1 FROM account_project_state WHERE user_id=? AND id=?)
    AND NOT EXISTS (SELECT 1 FROM account_project_state WHERE user_id=? AND deleted=0 AND name_key=?)`;
  const freshGuard = [owner, id, owner, key];
  return [
    db.prepare(`INSERT INTO account_projects(user_id,id,name) SELECT ?,?,? WHERE ${accepted} AND ${fresh}
      ON CONFLICT(user_id,id) DO NOTHING`).bind(owner, id, name, ...guard, ...freshGuard),
    // `fresh` holds only when the registry has no row for this id, so a name row that is already
    // there is one an older Worker left behind: it is repaired to the name the state row below is
    // keyed on. A separate UPDATE rather than an upsert, because the version trigger's
    // `INSERT OR REPLACE` would inherit an upsert's conflict handling and raise instead of replace.
    db.prepare(`UPDATE account_projects SET name=? WHERE user_id=? AND id=? AND name<>?
      AND ${accepted} AND ${fresh}`).bind(name, owner, id, name, ...guard, ...freshGuard),
    db.prepare(`INSERT INTO account_project_state(user_id,id,revision,deleted,archived,name_key)
      SELECT ?,?,1,0,0,? WHERE ${accepted} AND ${fresh}
        AND EXISTS (SELECT 1 FROM account_projects WHERE user_id=? AND id=?)
      ON CONFLICT(user_id,id) DO NOTHING`).bind(owner, id, key, ...guard, ...freshGuard, owner, id),
    db.prepare(`INSERT INTO account_meeting_projects(user_id,meeting_id,project_id)
      SELECT ?,?,${resolved} WHERE ${accepted} AND ${resolved} IS NOT NULL
      ON CONFLICT(user_id,meeting_id) DO UPDATE SET project_id=excluded.project_id`)
      .bind(owner, meetingId, ...resolve, ...guard, ...resolve),
    db.prepare(`DELETE FROM account_meeting_projects WHERE user_id=? AND meeting_id=?
      AND ${accepted} AND ${resolved} IS NULL`).bind(owner, meetingId, ...guard, ...resolve),
  ];
}

export async function putMeeting(body, env, userId, meetingId) {
  const change = meetingMutation(body);
  if (!change) return fail("invalid_meeting", 400);
  const fields = [meetingId, change.base, change.deleted, change.title, change.start, change.end];
  if (change.project !== undefined) fields.push(change.project);
  if (change.meetingUrl !== undefined || change.kind !== undefined) {
    fields.push({meetingUrl:change.meetingUrl, kind:change.kind});
  }
  if (change.acceptScheduleConflict) fields.push({acceptScheduleConflict:true});
  const bytes = new TextEncoder().encode(JSON.stringify(fields));
  const fingerprint = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)),
    byte => byte.toString(16).padStart(2, "0")).join("");
  const db = env.ACCOUNT_DB;
  const previous = db.prepare("SELECT fingerprint FROM account_meeting_mutations WHERE user_id=? AND mutation_id=?")
    .bind(userId, change.id);
  const read = db.prepare(meetingWithProject + " WHERE m.user_id=? AND m.id=?").bind(userId, meetingId);
  // D1 executes a batch as a single transaction. A reused key cannot race a second write.
  const unused = "NOT EXISTS (SELECT 1 FROM account_meeting_mutations WHERE user_id=? AND mutation_id=?)";
  const slot = [userId, meetingId, change.end, change.start, userId, meetingId, change.end, change.start];
  const currentKind = `COALESCE((SELECT kind FROM account_meeting_details WHERE user_id=? AND meeting_id=?), 'meeting')`;
  let write;
  if (change.base === 0) {
    write = db.prepare(`INSERT INTO account_meetings (user_id,id,title,start_at,end_at,revision,deleted,last_mutation)
      SELECT ?,?,?,?,?,1,0,? WHERE ${unused}
      AND NOT EXISTS (SELECT 1 FROM account_google_bookings WHERE user_id=? AND meeting_id=?)
      AND (?='capture' OR ?=1 OR (${scheduleAvailable})) ON CONFLICT(user_id,id) DO NOTHING`)
      .bind(userId, meetingId, change.title, change.start, change.end, change.id, userId, change.id,
        userId, meetingId, change.kind ?? "meeting", Number(change.acceptScheduleConflict), ...slot);
  } else {
    // The fingerprint keeps null times for a delete, so receipts written before scrubbing still replay.
    const [start, end] = change.deleted ? [TOMBSTONE_INSTANT, TOMBSTONE_INSTANT] : [change.start, change.end];
    write = db.prepare(`UPDATE account_meetings SET title=?,start_at=COALESCE(?,start_at),end_at=COALESCE(?,end_at),
      revision=revision+1,deleted=?,last_mutation=?
      WHERE user_id=? AND id=? AND revision=? AND deleted=0 AND ${unused}
      AND ((?=0 AND start_at=? AND end_at=?) OR NOT EXISTS (SELECT 1 FROM account_google_event_refs
        WHERE user_id=? AND meeting_id=? AND status<>'cancelled'))
      AND (? IS NULL OR ?=${currentKind})
      AND (?=1 OR (start_at=? AND end_at=?) OR (${currentKind}='capture' AND ?<=?) OR
          (${currentKind}='meeting' AND (?=1 OR (${scheduleAvailable}))))`)
      .bind(change.title, start, end, Number(change.deleted), change.id, userId, meetingId, change.base,
        userId, change.id, Number(change.deleted), start, end, userId,meetingId, change.kind ?? null, change.kind ?? null, userId, meetingId,
        Number(change.deleted), start, end, userId, meetingId, end, new Date(Date.now()+300_000).toISOString(),
        userId, meetingId, Number(change.acceptScheduleConflict), ...slot);
  }
  // Legacy edits omit both details. Preserve the previous link and immutable row kind.
  const accepted = "EXISTS (SELECT 1 FROM account_meetings WHERE user_id=? AND id=? AND last_mutation=?)";
  const guard = [userId, meetingId, change.id, userId, change.id];
  const details = [];
  if (change.deleted) {
    details.push(db.prepare(`DELETE FROM account_meeting_details WHERE user_id=? AND meeting_id=? AND ${accepted} AND ${unused}`)
      .bind(userId, meetingId, ...guard));
    details.push(db.prepare(`DELETE FROM account_google_event_refs WHERE user_id=? AND meeting_id=? AND ${accepted} AND ${unused}`)
      .bind(userId, meetingId, ...guard));
  } else if (change.meetingUrl !== undefined || change.kind === "capture") {
    details.push(db.prepare(`INSERT INTO account_meeting_details(user_id,meeting_id,meeting_url,kind)
      SELECT ?,?,?,? WHERE ${accepted} AND ${unused}
      ON CONFLICT(user_id,meeting_id) DO UPDATE SET meeting_url=CASE WHEN ?=1 THEN excluded.meeting_url ELSE meeting_url END`)
      .bind(userId, meetingId, change.meetingUrl ?? null, change.kind ?? "meeting", ...guard,
        Number(change.meetingUrl !== undefined)));
  }
  const receipt = db.prepare(`INSERT INTO account_meeting_mutations (user_id,mutation_id,meeting_id,fingerprint)
    SELECT user_id,last_mutation,id,? FROM account_meetings WHERE user_id=? AND id=? AND last_mutation=?
    ON CONFLICT(user_id,mutation_id) DO NOTHING`).bind(fingerprint, userId, meetingId, change.id);
  const batch = await db.batch([write, ...details, ...projectWrites(db, change, userId, meetingId), receipt, previous, read]);
  const [key, result] = batch.slice(-2);
  const row = result.results[0];
  if (key.results.length && key.results[0].fingerprint !== fingerprint) return fail("mutation_key_reused", 409);
  if (!row) return change.base === 0 ? fail("schedule_conflict",409) : fail("not_found", 404);
  if (!key.results.length && !row.deleted && row.revision === change.base) {
    if (row.google_account && row.provider_status!=="cancelled" &&
        (change.deleted || row.start_at!==change.start || row.end_at!==change.end)) return fail("google_managed",409);
    if (change.kind !== undefined && change.kind !== (row.kind ?? "meeting")) return fail("invalid_meeting", 400);
    return fail("schedule_conflict",409);
  }
  if (!key.results.length) return accountJSON({error:"revision_conflict", meeting:serialize(row)}, 409);
  return accountJSON({meeting: serialize(row)});
}
