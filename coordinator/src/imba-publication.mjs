import { randomUUID } from "node:crypto";
import { assertProjectAccess } from "./imba-memberships.mjs";

const FORBIDDEN_MEDIA_KEYS = new Set([
  "audioTracks",
  "screenClips",
  "audioUrl",
  "videoUrl",
  "mediaUrl",
  "rawAudioBytes",
]);

/**
 * Returns exact audience preview before explicit publication.
 * Project association alone never publishes anything.
 */
export async function previewPublicationAudience(db, ownerUserId, projectId) {
  const project = await db.prepare("SELECT id, name FROM account_projects WHERE user_id=? AND id=?").bind(ownerUserId, projectId).first();
  if (!project) return { ok: false, error: "project_not_found" };

  const { results: rows } = await db.prepare(`
    SELECT member_user_id, member_email, role, status, historical_scope
    FROM imba_project_memberships
    WHERE user_id=? AND project_id=?
    ORDER BY member_email ASC
  `).bind(ownerUserId, projectId).all();

  const activeMembers = rows.filter(r => r.status === "active");
  const excludedMembers = rows.filter(r => r.status !== "active");

  return {
    ok: true,
    projectId: project.id,
    projectName: project.name,
    ownerUserId,
    activeAudience: activeMembers.map(m => ({
      userId: m.member_user_id,
      email: m.member_email,
      role: m.role,
      historicalScope: m.historical_scope,
    })),
    excludedMembers: excludedMembers.map(m => ({
      userId: m.member_user_id,
      email: m.member_email,
      status: m.status,
    })),
    includesAudioOrVideo: false,
    includesPersonalAIHistory: false,
  };
}

/**
 * Explicit meeting publication (HAL-3):
 * - Preserves full transcript + summary together for `meeting_full`.
 * - Hard-refuses or strips audio/video media fields.
 * - Never includes private AI chat history.
 */
export async function publishMeeting(db, ownerUserId, {
  projectId,
  meetingId,
  revisionId,
  transcriptText,
  summaryMd,
  audienceMemberIds = [],
  mediaFields = null,
  publishedBy = ownerUserId,
  nowIso = new Date().toISOString(),
}) {
  if (mediaFields && Object.keys(mediaFields).some(k => FORBIDDEN_MEDIA_KEYS.has(k) && mediaFields[k] != null)) {
    return { ok: false, error: "audio_and_video_cannot_be_published" };
  }

  const transcript = String(transcriptText ?? "").trim();
  const summary = String(summaryMd ?? "").trim();
  if (!transcript || !summary) {
    return { ok: false, error: "published_meeting_requires_transcript_and_summary" };
  }

  const preview = await previewPublicationAudience(db, ownerUserId, projectId);
  if (!preview.ok) return preview;

  const allowedSet = new Set(preview.activeAudience.map(m => m.userId));
  const selectedAudience = audienceMemberIds.length > 0
    ? audienceMemberIds.filter(id => allowedSet.has(id))
    : preview.activeAudience.map(m => m.userId);

  const publicationId = randomUUID();
  await db.prepare(`
    INSERT INTO imba_publications (
      user_id, id, project_id, meeting_id, revision_id, audience_json,
      artifact_type, transcript_text, summary_md, published_by, published_at, revoked_at
    ) VALUES (?, ?, ?, ?, ?, ?, 'meeting_full', ?, ?, ?, ?, NULL)
  `).bind(
    ownerUserId, publicationId, projectId, meetingId, revisionId,
    JSON.stringify(selectedAudience), transcript, summary, publishedBy, nowIso
  ).run();

  return {
    ok: true,
    publicationId,
    projectId,
    meetingId,
    artifactType: "meeting_full",
    audienceUserIds: selectedAudience,
    includesAudioOrVideo: false,
  };
}

export async function readPublishedMeeting(db, actorUserId, { ownerUserId, projectId, publicationId }) {
  const access = await assertProjectAccess(db, actorUserId, { ownerUserId, projectId, capability: "read" });
  if (!access.allowed) return { ok: false, error: access.reason };

  const row = await db.prepare(
    "SELECT * FROM imba_publications WHERE user_id=? AND project_id=? AND id=? AND revoked_at IS NULL"
  ).bind(ownerUserId, projectId, publicationId).first();
  if (!row) return { ok: false, error: "publication_not_found" };

  if (actorUserId !== ownerUserId) {
    const audience = JSON.parse(row.audience_json || "[]");
    if (!audience.includes(actorUserId)) {
      return { ok: false, error: "not_in_publication_audience" };
    }
  }

  return {
    ok: true,
    publication: {
      id: row.id,
      projectId: row.project_id,
      meetingId: row.meeting_id,
      artifactType: row.artifact_type,
      transcriptText: row.transcript_text,
      summaryMd: row.summary_md,
      publishedAt: row.published_at,
    },
  };
}

/**
 * Context MD export omits raw transcripts by default and carries an explicit
 * non-revocable downloaded copy notice.
 */
export async function exportContextMarkdown(db, actorUserId, {
  ownerUserId,
  projectId,
  includeTranscripts = false,
}) {
  const access = await assertProjectAccess(db, actorUserId, { ownerUserId, projectId, capability: "read" });
  if (!access.allowed) return { ok: false, error: access.reason };

  const project = await db.prepare("SELECT id, name FROM account_projects WHERE user_id=? AND id=?").bind(ownerUserId, projectId).first();
  if (!project) return { ok: false, error: "project_not_found" };

  const { results: pubs } = await db.prepare(
    "SELECT id, meeting_id, audience_json, summary_md, transcript_text, published_at FROM imba_publications WHERE user_id=? AND project_id=? AND revoked_at IS NULL ORDER BY published_at DESC"
  ).bind(ownerUserId, projectId).all();

  const visible = pubs.filter(p => {
    if (actorUserId === ownerUserId) return true;
    return JSON.parse(p.audience_json || "[]").includes(actorUserId);
  });

  const lines = [
    `# ${project.name} — Context Export`,
    "",
    "> Notice: Exported local Markdown copies are point-in-time snapshots and are not revocable once downloaded.",
    "",
  ];
  for (const pub of visible) {
    lines.push(`## Meeting ${pub.meeting_id} (${pub.published_at})`);
    lines.push(pub.summary_md);
    if (includeTranscripts && pub.transcript_text) {
      lines.push("", "### Transcript", pub.transcript_text);
    }
    lines.push("");
  }

  return {
    ok: true,
    projectId: project.id,
    transcriptOmittedByDefault: !includeTranscripts,
    nonRevocableCopyNoticeIncluded: true,
    markdown: lines.join("\n"),
  };
}

/**
 * Personal AI context stays strictly private to its owner (`userId`) and never leaks
 * across project collaborators.
 */
export async function queryPrivateAIContext(db, actorUserId, { targetOwnerUserId, projectId }) {
  if (actorUserId !== targetOwnerUserId) {
    return { ok: false, error: "private_ai_context_isolated_to_owner" };
  }
  const { results: insights } = await db.prepare(
    "SELECT id, title, body_md, created_at FROM project_insights WHERE user_id=? AND project_id=? ORDER BY updated_at DESC"
  ).bind(actorUserId, projectId).all();
  return { ok: true, ownerUserId: actorUserId, insights };
}
