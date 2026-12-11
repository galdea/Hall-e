// ADR 0012 revision 4: the meetings of a shared project that its members can read.
//
// The owner's Mac shares a meeting; nothing is copied but the summary. The title, the start and
// the transcript are read from the owner's own meeting each time, and only while the meeting is
// still shared: the owner's switch for the project is on, the meeting exists, is assigned to this
// project and is not marked private. Triggers delete a record the moment one of those stops being
// true (imba-shared-meetings-schema.mjs); the join below is the second line of defence.
import { isAccountId } from "./account-meetings.mjs";
import { transcriptOf, transcriptTextOf } from "./account-transcript.mjs";
import { ensureImbaSchema, resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";

export const SHARED_SUMMARY_MAX_BYTES = 64 * 1024;
const LIST_MAX = 200;
const bytes = text => new TextEncoder().encode(text).length;
const refuse = (error, status) => ({ ok: false, error, status });
const denied = (authz, projectId) => ({
  ok: false, error: authz.reason, status: authz.status,
  ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId } : {}),
});

// A meeting of `owner` that may be shared with `project` right now.
const SHAREABLE = `
  FROM account_meetings m
  JOIN account_meeting_projects mp ON mp.user_id=m.user_id AND mp.meeting_id=m.id
  JOIN imba_project_auto_share s ON s.user_id=m.user_id AND lower(s.project_id)=lower(mp.project_id)
    AND s.auto_share_project_meetings=1 AND s.sharing_since IS NOT NULL
  WHERE m.user_id=? AND m.deleted=0 AND lower(mp.project_id)=lower(?)
    AND NOT EXISTS (SELECT 1 FROM imba_meeting_visibility v
      WHERE v.owner_user_id=m.user_id AND lower(v.meeting_id)=lower(m.id) AND v.visibility_mode='private_override')`;

// The records of one owner's project that are still valid, with the live title and start.
const LIVE = `
  SELECT r.meeting_id, r.recording_id, r.summary_md, r.shared_at, r.updated_at,
         m.id AS source_meeting_id, m.title, m.start_at
  FROM imba_shared_meetings r
  JOIN account_meetings m ON m.user_id=r.owner_user_id AND lower(m.id)=r.meeting_id AND m.deleted=0
  JOIN account_meeting_projects mp ON mp.user_id=m.user_id AND mp.meeting_id=m.id
    AND lower(mp.project_id)=lower(r.project_id)
  JOIN imba_project_auto_share s ON s.user_id=r.owner_user_id AND lower(s.project_id)=lower(r.project_id)
    AND s.auto_share_project_meetings=1 AND s.sharing_since IS NOT NULL
  WHERE r.owner_user_id=? AND lower(r.project_id)=lower(?)
    AND NOT EXISTS (SELECT 1 FROM imba_meeting_visibility v
      WHERE v.owner_user_id=r.owner_user_id AND lower(v.meeting_id)=r.meeting_id AND v.visibility_mode='private_override')`;

// Only the project's owner shares in this slice; a co-admin's own switch row never counts.
async function owned(db, actorUserId, projectId) {
  if (!isAccountId(projectId)) return refuse("project_not_found", 404);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, { projectId, capability: "read" });
  if (!authz.allowed) return denied(authz, projectId);
  if (authz.ownerUserId !== actorUserId) return refuse("insufficient_role", 403);
  return { ok: true, authz };
}

export async function shareMeeting(env, actorUserId, {
  projectId, meetingId, recordingId, summaryMd = "", nowIso = new Date().toISOString(),
}) {
  const db = env.ACCOUNT_DB;
  await ensureImbaSchema(db);
  if (!isAccountId(meetingId)) return refuse("meeting_not_in_project", 404);
  if (!isAccountId(recordingId)) return refuse("recording_required", 400);
  const summary = typeof summaryMd === "string" ? summaryMd.trim() : "";
  if (bytes(summary) > SHARED_SUMMARY_MAX_BYTES) return refuse("summary_too_large", 413);
  const access = await owned(db, actorUserId, projectId);
  if (!access.ok) return access;
  const project = access.authz.project.id;

  const meeting = await db.prepare(
    "SELECT m.id, m.deleted FROM account_meetings m WHERE m.user_id=? AND lower(m.id)=?"
  ).bind(actorUserId, meetingId.toLowerCase()).first();
  if (!meeting || Number(meeting.deleted) !== 0) return refuse("meeting_not_in_project", 404);
  const assigned = await db.prepare(
    "SELECT 1 AS yes FROM account_meeting_projects WHERE user_id=? AND meeting_id=? AND lower(project_id)=lower(?)"
  ).bind(actorUserId, meeting.id, project).first();
  if (!assigned) return refuse("meeting_not_in_project", 404);
  const on = await db.prepare(
    "SELECT 1 AS yes FROM imba_project_auto_share WHERE user_id=? AND lower(project_id)=lower(?) AND auto_share_project_meetings=1 AND sharing_since IS NOT NULL"
  ).bind(actorUserId, project).first();
  if (!on) return refuse("project_meeting_sharing_off", 409);
  const isPrivate = await db.prepare(
    "SELECT 1 AS yes FROM imba_meeting_visibility WHERE owner_user_id=? AND lower(meeting_id)=? AND visibility_mode='private_override'"
  ).bind(actorUserId, meetingId.toLowerCase()).first();
  if (isPrivate) return refuse("meeting_marked_private", 409);

  // The recording must be a readable transcript of this very meeting, in the owner's account.
  const found = await transcriptOf(env, [actorUserId, meeting.id, recordingId.toLowerCase()]).catch(() => null);
  await found?.body?.cancel().catch(() => {});
  if (!found?.ok) return refuse("transcript_not_found", 404);

  // One record per meeting: sharing again updates it. Written only while every condition above
  // still holds, so a switch turned off in between cannot leave a record behind.
  const written = await db.prepare(`
    INSERT INTO imba_shared_meetings (owner_user_id, project_id, meeting_id, recording_id, summary_md, shared_at, updated_at)
    SELECT ?, ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 ${SHAREABLE} AND lower(m.id)=?)
    ON CONFLICT(owner_user_id, project_id, meeting_id) DO UPDATE SET
      recording_id=excluded.recording_id, summary_md=excluded.summary_md, updated_at=excluded.updated_at
    RETURNING shared_at
  `).bind(actorUserId, project, meetingId.toLowerCase(), recordingId.toLowerCase(), summary, nowIso, nowIso,
    actorUserId, project, meetingId.toLowerCase()).first();
  if (!written) return refuse("meeting_not_in_project", 404);
  return {
    ok: true, projectId: project, meetingId: meetingId.toLowerCase(), recordingId: recordingId.toLowerCase(),
    hasSummary: summary.length > 0, sharedAt: written.shared_at, updatedAt: nowIso,
  };
}

export async function withdrawMeeting(db, actorUserId, { projectId, meetingId }) {
  await ensureImbaSchema(db);
  const access = await owned(db, actorUserId, projectId);
  if (!access.ok) return access;
  if (!isAccountId(meetingId)) return refuse("meeting_not_in_project", 404);
  await db.prepare(
    "DELETE FROM imba_shared_meetings WHERE owner_user_id=? AND lower(project_id)=lower(?) AND meeting_id=?"
  ).bind(actorUserId, access.authz.project.id, meetingId.toLowerCase()).run();
  return { ok: true, projectId: access.authz.project.id, meetingId: meetingId.toLowerCase() };
}

// Owner: everything. Guest: nothing. Otherwise the member's own historical scope, measured against
// when the meeting started (never when it was shared).
function readable(authz, actorUserId, row) {
  if (authz.ownerUserId === actorUserId) return true;
  if (authz.role === "guest") return false;
  if (!row.start_at) return false;
  return authz.canAccessItem({ id: row.meeting_id, meetingId: row.meeting_id, timestamp: row.start_at });
}

async function reader(db, actorUserId, { ownerUserId, projectId }) {
  await ensureImbaSchema(db);
  if (!isAccountId(projectId)) return refuse("project_not_found", 404);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, { ownerUserId, projectId, capability: "read" });
  return authz.allowed ? { ok: true, authz } : denied(authz, projectId);
}

export async function listSharedMeetings(db, actorUserId, { ownerUserId = null, projectId }) {
  const access = await reader(db, actorUserId, { ownerUserId, projectId });
  if (!access.ok) return access;
  const { authz } = access;
  const { results } = await db.prepare(`${LIVE} ORDER BY m.start_at DESC, r.meeting_id LIMIT 1000`)
    .bind(authz.ownerUserId, authz.project.id).all();
  const meetings = results.filter(row => readable(authz, actorUserId, row)).slice(0, LIST_MAX).map(row => ({
    meetingId: row.meeting_id, title: row.title, startAt: row.start_at, sharedAt: row.shared_at,
    updatedAt: row.updated_at, hasSummary: row.summary_md.length > 0,
  }));
  return { ok: true, projectId: authz.project.id, ownerUserId: authz.ownerUserId, role: authz.role, meetings };
}

export async function readSharedMeeting(env, actorUserId, { ownerUserId = null, projectId, meetingId }) {
  const db = env.ACCOUNT_DB;
  const access = await reader(db, actorUserId, { ownerUserId, projectId });
  if (!access.ok) return access;
  const { authz } = access;
  if (!isAccountId(meetingId)) return refuse("meeting_not_found", 404);
  const row = await db.prepare(`${LIVE} AND r.meeting_id=?`)
    .bind(authz.ownerUserId, authz.project.id, meetingId.toLowerCase()).first();
  // One answer for "not shared", "outside your history" and "never existed".
  if (!row || !readable(authz, actorUserId, row)) return refuse("meeting_not_found", 404);
  // Located from the record alone: owner, meeting and recording never come from the request.
  const transcript = await transcriptTextOf(env, [authz.ownerUserId, row.source_meeting_id, row.recording_id]);
  // The owner removed that transcript and the meeting is still there: nothing of the meeting is
  // served, the summary included, until the owner's Mac shares it again with a transcript.
  if (transcript === null) return refuse("transcript_removed", 404);
  return {
    ok: true, projectId: authz.project.id, ownerUserId: authz.ownerUserId,
    meeting: {
      meetingId: row.meeting_id, title: row.title, startAt: row.start_at, sharedAt: row.shared_at,
      updatedAt: row.updated_at, summaryMd: row.summary_md, transcriptText: transcript,
    },
  };
}

// For the owner's Mac: every project of theirs whose switch is on, what is shared there and which
// of their meetings are marked private. One call tells it what is left to share.
export async function mySharingStatus(db, actorUserId) {
  await ensureImbaSchema(db);
  const { results: switches } = await db.prepare(`
    SELECT s.project_id, s.sharing_since, s.updated_at FROM imba_project_auto_share s
    JOIN imba_shared_projects p ON lower(p.project_id)=lower(s.project_id) AND p.owner_user_id=s.user_id
    WHERE s.user_id=? AND s.auto_share_project_meetings=1 AND s.sharing_since IS NOT NULL ORDER BY s.project_id LIMIT 200
  `).bind(actorUserId).all();
  const { results: privateRows } = await db.prepare(
    "SELECT DISTINCT lower(meeting_id) AS id FROM imba_meeting_visibility WHERE owner_user_id=? AND visibility_mode='private_override' LIMIT 2000"
  ).bind(actorUserId).all();
  const projects = [];
  for (const row of switches) {
    const { results } = await db.prepare(`${LIVE} ORDER BY r.meeting_id LIMIT 2000`).bind(actorUserId, row.project_id).all();
    projects.push({
      projectId: row.project_id,
      sharingSince: row.sharing_since,
      shared: results.map(r => ({ meetingId: r.meeting_id, recordingId: r.recording_id, hasSummary: r.summary_md.length > 0, updatedAt: r.updated_at })),
    });
  }
  return { ok: true, projects, privateMeetingIds: privateRows.map(r => r.id) };
}

// Whether an invited person can expect to see meetings in this project: its owner's switch is on.
export async function projectSharesMeetings(db, ownerUserId, projectId) {
  const row = await db.prepare(
    "SELECT 1 AS yes FROM imba_project_auto_share WHERE user_id=? AND lower(project_id)=lower(?) AND auto_share_project_meetings=1 AND sharing_since IS NOT NULL"
  ).bind(ownerUserId, projectId).first();
  return Boolean(row);
}
