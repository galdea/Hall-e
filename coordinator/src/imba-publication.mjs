import { randomUUID } from "node:crypto";
import { ensureImbaSchema, resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";
import { applyVersionedMutation, isTombstoned, recordTombstone } from "./imba-sync.mjs";

const VALID_VISIBILITY_MODES = new Set(["private_draft", "project_shared", "private_override"]);
const VALID_AUDIENCE_NATURES = new Set(["unknown", "internal", "external"]);

/**
 * Canonicalizes meeting IDs (e.g. Swift uppercase UUID().uuidString vs lowercase UUIDs)
 * so visibility overrides, publications, and auto-share checks always match.
 */
export function normalizeMeetingId(meetingId) {
  return String(meetingId ?? "").trim().toLowerCase();
}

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
export async function previewPublicationAudience(db, actorUserId, projectId, { ownerUserId = null } = {}) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "publish",
  });
  if (!authz.allowed) {
    return { ok: false, error: authz.reason, status: authz.status };
  }

  const resolvedOwner = authz.ownerUserId;
  const { results: rows } = await db.prepare(`
    SELECT member_user_id, member_email, role, status, historical_scope
    FROM imba_project_memberships
    WHERE user_id=? AND project_id=?
    ORDER BY member_email ASC
  `).bind(resolvedOwner, projectId).all();

  const activeMembers = rows.filter(r => r.status === "active" && r.member_user_id !== resolvedOwner);
  const excludedMembers = rows.filter(r => r.status !== "active");

  return {
    ok: true,
    projectId: authz.project.id,
    projectName: authz.project.name,
    ownerUserId: resolvedOwner,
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
 * - Enforces role via centralized `resolveAuthorizedProjectCorpus` (`guest` blocked).
 */
export async function publishMeeting(db, ownerUserId, options) {
  return publishMeetingWithMode(db, ownerUserId, options, false);
}

async function publishMeetingWithMode(db, ownerUserId, {
  projectId,
  meetingId,
  revisionId,
  transcriptText,
  summaryMd,
  audienceMemberIds = [],
  mediaFields = null,
  publishedBy = ownerUserId,
  dedupe = false,
  nowIso = new Date().toISOString(),
}, automatic) {
  const authz = await resolveAuthorizedProjectCorpus(db, publishedBy, {
    ownerUserId,
    projectId,
    capability: "publish",
  });
  if (!authz.allowed) {
    return { ok: false, error: authz.reason, status: authz.status };
  }

  const cleanMeetingId = normalizeMeetingId(meetingId);
  if (!cleanMeetingId) {
    return { ok: false, error: "meeting_id_required", status: 400 };
  }

  if (mediaFields && Object.keys(mediaFields).some(k => FORBIDDEN_MEDIA_KEYS.has(k) && mediaFields[k] != null)) {
    return { ok: false, error: "audio_and_video_cannot_be_published", status: 400 };
  }

  const transcript = String(transcriptText ?? "").trim();
  const summary = String(summaryMd ?? "").trim();
  if (!transcript || !summary) {
    return { ok: false, error: "published_meeting_requires_transcript_and_summary", status: 400 };
  }

  const resolvedOwner = authz.ownerUserId;
  const resolvedProjectId = authz.project.id;
  if (revisionId && await isTombstoned(db, resolvedOwner, resolvedProjectId, "context_revision", revisionId)) {
    return { ok: false, status: 409, error: "tombstoned_anti_resurrection" };
  }
  if (dedupe && revisionId) {
    const existingPub = await db.prepare(
      "SELECT id, audience_json FROM imba_publications WHERE user_id=? AND project_id=? AND meeting_id=? AND revision_id=? AND revoked_at IS NULL LIMIT 1"
    ).bind(resolvedOwner, resolvedProjectId, cleanMeetingId, revisionId).first();
    if (existingPub) {
      let existingAudience = [];
      try { existingAudience = JSON.parse(existingPub.audience_json || "[]"); } catch {}
      return {
        ok: true,
        deduplicated: true,
        publicationId: existingPub.id,
        ownerUserId: resolvedOwner,
        projectId: resolvedProjectId,
        meetingId: cleanMeetingId,
        artifactType: "meeting_full",
        audienceUserIds: existingAudience,
        includesAudioOrVideo: false,
      };
    }
  }
  const preview = await previewPublicationAudience(db, publishedBy, resolvedProjectId, { ownerUserId: resolvedOwner });
  if (!preview.ok) return preview;

  const allowedSet = new Set(preview.activeAudience.map(m => m.userId));
  allowedSet.add(resolvedOwner);
  const selectedAudience = audienceMemberIds.length > 0
    ? audienceMemberIds.filter(id => allowedSet.has(id))
    : preview.activeAudience.map(m => m.userId);

  const publicationId = randomUUID();
  // The automatic decision and insert share one SQLite statement: a concurrent
  // override or switch-off that commits first must block publication.
  const insert = db.prepare(`
    INSERT INTO imba_publications (
      user_id, id, project_id, meeting_id, revision_id, audience_json,
      artifact_type, transcript_text, summary_md, published_by, published_at, revoked_at
    ) SELECT ?, ?, ?, ?, ?, ?, 'meeting_full', ?, ?, ?, ?, NULL
    WHERE ? = 0 OR (
      EXISTS (SELECT 1 FROM imba_project_auto_share
        WHERE project_id=? AND user_id=? AND auto_share_project_meetings=1)
      AND NOT EXISTS (SELECT 1 FROM imba_meeting_visibility
        WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=?
          AND visibility_mode='private_override')
    )
  `).bind(
    resolvedOwner, publicationId, resolvedProjectId, cleanMeetingId, revisionId,
    JSON.stringify(selectedAudience), transcript, summary, publishedBy, nowIso,
    automatic ? 1 : 0, resolvedProjectId, publishedBy, publishedBy, resolvedProjectId, cleanMeetingId,
  );
  const result = await insert.run();
  if (Number(result.meta?.changes ?? 0) === 0) {
    return { ok: true, published: false, reason: "auto_share_blocked" };
  }

  return {
    ok: true,
    publicationId,
    ownerUserId: resolvedOwner,
    projectId: resolvedProjectId,
    meetingId: cleanMeetingId,
    artifactType: "meeting_full",
    audienceUserIds: selectedAudience,
    includesAudioOrVideo: false,
  };
}

export async function readPublishedMeeting(db, actorUserId, { ownerUserId = null, projectId, publicationId }) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "read",
  });
  if (!authz.allowed) return { ok: false, error: authz.reason, status: authz.status };

  const resolvedProjectId = authz.project.id;
  const row = await db.prepare(`
    SELECT p.* FROM imba_publications p
    WHERE p.user_id=? AND p.project_id=? AND p.id=? AND p.revoked_at IS NULL
      AND NOT EXISTS (
        SELECT 1 FROM account_meetings m
        WHERE m.user_id=p.user_id AND LOWER(m.id)=LOWER(p.meeting_id) AND m.deleted=1
      )
  `).bind(authz.ownerUserId, resolvedProjectId, publicationId).first();
  if (!row) return { ok: false, error: "publication_not_found", status: 404 };

  if (actorUserId !== authz.ownerUserId && row.published_by !== actorUserId) {
    const audience = JSON.parse(row.audience_json || "[]");
    if (!audience.includes(actorUserId)) {
      return { ok: false, error: "not_in_publication_audience", status: 403 };
    }
  }

  if (!authz.canAccessItem({
    id: row.id,
    publicationId: row.id,
    meetingId: row.meeting_id,
    revisionId: row.revision_id,
    publishedAt: row.published_at,
  })) {
    return { ok: false, error: "historical_scope_restricted", status: 403 };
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
      publishedBy: row.published_by,
      publishedAt: row.published_at,
    },
  };
}

export async function listPublishedMeetings(db, actorUserId, { ownerUserId = null, projectId }) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "read",
  });
  if (!authz.allowed) return { ok: false, error: authz.reason, status: authz.status };

  const { results: pubs } = await db.prepare(`
    SELECT p.id, p.project_id, p.meeting_id, p.revision_id, p.audience_json, p.artifact_type,
      p.summary_md, p.published_by, p.published_at, p.revoked_at
    FROM imba_publications p
    WHERE p.user_id=? AND p.project_id=? AND p.revoked_at IS NULL
      AND NOT EXISTS (
        SELECT 1 FROM account_meetings m
        WHERE m.user_id=p.user_id AND LOWER(m.id)=LOWER(p.meeting_id) AND m.deleted=1
      )
    ORDER BY p.published_at DESC, p.id ASC
  `).bind(authz.ownerUserId, authz.project.id).all();

  const visible = authz.filterPublications(pubs);
  return {
    ok: true,
    projectId: authz.project.id,
    ownerUserId: authz.ownerUserId,
    publications: visible.map(row => ({
      id: row.id,
      projectId: row.project_id,
      meetingId: row.meeting_id,
      revisionId: row.revision_id,
      artifactType: row.artifact_type,
      summaryMd: row.summary_md,
      publishedBy: row.published_by,
      publishedAt: row.published_at,
    })),
  };
}

export async function revokePublication(db, actorUserId, {
  ownerUserId = null,
  projectId,
  publicationId,
  nowIso = new Date().toISOString(),
}) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "publish",
  });
  if (!authz.allowed) return { ok: false, error: authz.reason, status: authz.status };

  const resolvedProjectId = authz.project.id;
  const row = await db.prepare(
    "SELECT id, project_id, meeting_id, published_by, revoked_at FROM imba_publications WHERE user_id=? AND project_id=? AND id=?"
  ).bind(authz.ownerUserId, resolvedProjectId, publicationId).first();
  if (!row) return { ok: false, error: "publication_not_found", status: 404 };

  if (actorUserId !== authz.ownerUserId && !authz.isAdmin && row.published_by !== actorUserId) {
    return { ok: false, error: "insufficient_role", status: 403 };
  }

  await db.prepare(
    "UPDATE imba_publications SET revoked_at=COALESCE(revoked_at, ?) WHERE user_id=? AND project_id=? AND id=?"
  ).bind(nowIso, authz.ownerUserId, resolvedProjectId, publicationId).run();

  const maxRevRow = await db.prepare(
    "SELECT COALESCE(MAX(revision), 0) AS max_rev FROM imba_sync_outbox WHERE user_id=? AND scope_id=?"
  ).bind(authz.ownerUserId, resolvedProjectId).first();
  const nextRevision = Number(maxRevRow?.max_rev ?? 0) + 1;

  await recordTombstone(db, authz.ownerUserId, {
    scopeId: resolvedProjectId,
    entityType: "publication",
    entityId: publicationId,
    deletedBy: actorUserId,
    actorUserId,
    revision: nextRevision,
    nowIso,
  });

  await applyVersionedMutation(db, authz.ownerUserId, {
    scopeId: resolvedProjectId,
    idempotencyKey: `publication_revoked:${resolvedProjectId}:${publicationId}`,
    eventType: "publication_revoked",
    payload: {
      projectId: resolvedProjectId,
      publicationId,
      meetingId: row.meeting_id,
      purgeCaches: true,
    },
    actorUserId,
    nowIso,
  });

  return {
    ok: true,
    publicationId,
    projectId: resolvedProjectId,
    revoked: true,
    revokedAt: row.revoked_at ?? nowIso,
  };
}

/**
 * Context MD export omits raw transcripts by default and carries an explicit
 * non-revocable downloaded copy notice.
 * Enforces `export` capability (`guest` blocked with 403) and `historical_scope`.
 */
export async function exportContextMarkdown(db, actorUserId, {
  ownerUserId = null,
  projectId,
  includeTranscripts = false,
}) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "export",
  });
  if (!authz.allowed) return { ok: false, error: authz.reason, status: authz.status };

  const { results: pubs } = await db.prepare(`
    SELECT p.id, p.meeting_id, p.revision_id, p.audience_json, p.summary_md, p.transcript_text, p.published_by, p.published_at, p.revoked_at
    FROM imba_publications p
    WHERE p.user_id=? AND p.project_id=? AND p.revoked_at IS NULL
      AND NOT EXISTS (
        SELECT 1 FROM account_meetings m
        WHERE m.user_id=p.user_id AND LOWER(m.id)=LOWER(p.meeting_id) AND m.deleted=1
      )
    ORDER BY p.published_at DESC
  `).bind(authz.ownerUserId, authz.project.id).all();

  const visible = authz.filterPublications(pubs);

  const lines = [
    `# ${authz.project.name} — Context Export`,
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
    projectId: authz.project.id,
    historicalScope: authz.historicalScope,
    publicationCount: visible.length,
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

function normalizeEmailList(raw) {
  if (!Array.isArray(raw)) return [];
  const seen = new Set();
  const out = [];
  for (const item of raw) {
    const email = String(item ?? "").trim().toLowerCase();
    if (email && email.includes("@") && !seen.has(email)) {
      seen.add(email);
      out.push(email);
    }
  }
  return out;
}

function normalizeDomainList(raw) {
  if (!Array.isArray(raw)) return [];
  const seen = new Set();
  const out = [];
  for (const item of raw) {
    const domain = String(item ?? "").trim().toLowerCase().replace(/^@+/, "");
    if (domain && domain.includes(".") && !seen.has(domain)) {
      seen.add(domain);
      out.push(domain);
    }
  }
  return out;
}

function parseJsonStringArray(raw) {
  if (Array.isArray(raw)) return raw;
  if (typeof raw !== "string" || !raw.trim()) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

/**
 * Classifies Calendar audience nature (`unknown` | `internal` | `external`)
 * by comparing invited Calendar emails against project `internal_domains_json`
 * and active project member emails.
 * Presence in Calendar NEVER grants project access or triggers publication alone.
 */
export function classifyCalendarAudience({
  calendarInvitedEmails = [],
  internalDomains = [],
  activeMemberEmails = [],
} = {}) {
  const invited = normalizeEmailList(calendarInvitedEmails);
  if (invited.length === 0) {
    return {
      audienceNature: "unknown",
      calendarInvitedEmails: [],
      internalEmails: [],
      externalEmails: [],
    };
  }
  const domainSet = new Set(normalizeDomainList(internalDomains));
  const memberEmailSet = new Set(normalizeEmailList(activeMemberEmails));
  const internalEmails = [];
  const externalEmails = [];

  for (const email of invited) {
    const domain = email.split("@")[1] ?? "";
    if (memberEmailSet.has(email) || (domain && domainSet.has(domain))) {
      internalEmails.push(email);
    } else {
      externalEmails.push(email);
    }
  }

  return {
    audienceNature: externalEmails.length > 0 ? "external" : "internal",
    calendarInvitedEmails: invited,
    internalEmails,
    externalEmails,
  };
}

async function loadActiveMemberEmails(db, ownerUserId, projectId) {
  const { results: memberRows } = await db.prepare(
    "SELECT member_email FROM imba_project_memberships WHERE user_id=? AND project_id=? AND status='active'"
  ).bind(ownerUserId, projectId).all();
  const { results: ownerEmails } = await db.prepare(
    "SELECT email FROM account_emails WHERE user_id=?"
  ).bind(ownerUserId).all();
  return normalizeEmailList([
    ...(memberRows ?? []).map(r => r.member_email),
    ...(ownerEmails ?? []).map(r => r.email),
  ]);
}

export async function getProjectAutoShare(db, actorUserId, { ownerUserId = null, projectId }) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "read",
  });
  if (!authz.allowed) {
    return {
      ok: false,
      error: authz.reason,
      status: authz.status,
      ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId } : {}),
    };
  }

  const row = await db.prepare(
    "SELECT auto_share_project_meetings, sharing_since, internal_domains_json, updated_at FROM imba_project_auto_share WHERE project_id=? AND user_id=?"
  ).bind(authz.project.id, actorUserId).first();

  return {
    ok: true,
    projectId: authz.project.id,
    ownerUserId: authz.ownerUserId,
    userId: actorUserId,
    // On only when somebody turned it on since ADR 0012 revision 4: a row left on by an earlier
    // build has no such moment and reads as off, so nothing starts being shared by itself.
    autoShareProjectMeetings: Boolean(row?.auto_share_project_meetings) && Boolean(row?.sharing_since),
    sharingSince: row?.auto_share_project_meetings ? (row?.sharing_since ?? null) : null,
    internalDomains: normalizeDomainList(parseJsonStringArray(row?.internal_domains_json)),
    updatedAt: row?.updated_at ?? null,
  };
}

export async function setProjectAutoShare(db, actorUserId, {
  ownerUserId = null,
  projectId,
  autoShareProjectMeetings,
  internalDomains = undefined,
  nowIso = new Date().toISOString(),
}) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "publish",
  });
  if (!authz.allowed) {
    return {
      ok: false,
      error: authz.reason,
      status: authz.status,
      ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId } : {}),
    };
  }

  const existing = await db.prepare(
    "SELECT auto_share_project_meetings, sharing_since, internal_domains_json FROM imba_project_auto_share WHERE project_id=? AND user_id=?"
  ).bind(authz.project.id, actorUserId).first();

  const nextAutoShare = autoShareProjectMeetings !== undefined
    ? (autoShareProjectMeetings === true || autoShareProjectMeetings === 1 ? 1 : 0)
    : (existing?.auto_share_project_meetings ?? 0);
  // Only a request that says "on" can start the sharing moment; one that only edits the domains
  // keeps whatever was there, including "never turned on".
  const turnsOn = autoShareProjectMeetings !== undefined && nextAutoShare === 1 ? 1 : 0;
  const nextDomains = internalDomains !== undefined
    ? normalizeDomainList(internalDomains)
    : normalizeDomainList(parseJsonStringArray(existing?.internal_domains_json));

  // `sharing_since` is the moment the switch went from off to on (ADR 0012 revision 4): it stays
  // while the switch stays on, and turning it off and on again starts a new moment. Turning it
  // off deletes the project's shared-meeting records through a trigger, in this same statement.
  await db.prepare(`
    INSERT INTO imba_project_auto_share (
      project_id, user_id, auto_share_project_meetings, internal_domains_json, updated_at, sharing_since
    ) VALUES (?, ?, ?, ?, ?, CASE WHEN ?=1 THEN ? ELSE NULL END)
    ON CONFLICT(project_id, user_id) DO UPDATE SET
      sharing_since = CASE
        WHEN excluded.auto_share_project_meetings<>1 THEN NULL
        WHEN imba_project_auto_share.auto_share_project_meetings=1 AND imba_project_auto_share.sharing_since IS NOT NULL
          THEN imba_project_auto_share.sharing_since
        ELSE excluded.sharing_since END,
      auto_share_project_meetings = excluded.auto_share_project_meetings,
      internal_domains_json = excluded.internal_domains_json,
      updated_at = excluded.updated_at
  `).bind(authz.project.id, actorUserId, nextAutoShare, JSON.stringify(nextDomains), nowIso, turnsOn, nowIso).run();

  return {
    ok: true,
    projectId: authz.project.id,
    ownerUserId: authz.ownerUserId,
    userId: actorUserId,
    autoShareProjectMeetings: nextAutoShare === 1 && (turnsOn === 1 || Boolean(existing?.sharing_since)),
    internalDomains: nextDomains,
    updatedAt: nowIso,
  };
}

export async function getMeetingVisibility(db, actorUserId, {
  ownerUserId = null,
  projectId,
  meetingId,
}) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "read",
  });
  if (!authz.allowed) {
    return {
      ok: false,
      error: authz.reason,
      status: authz.status,
      ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId } : {}),
    };
  }

  const cleanMeetingId = normalizeMeetingId(meetingId);
  if (!cleanMeetingId) {
    return { ok: false, status: 400, error: "meeting_id_required" };
  }

  const row = await db.prepare(
    "SELECT * FROM imba_meeting_visibility WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=? ORDER BY CASE WHEN visibility_mode='private_override' THEN 0 WHEN meeting_id=? THEN 1 ELSE 2 END LIMIT 1"
  ).bind(actorUserId, authz.project.id, cleanMeetingId, cleanMeetingId).first();

  return {
    ok: true,
    ownerUserId: actorUserId,
    projectOwnerUserId: authz.ownerUserId,
    projectId: authz.project.id,
    meetingId: cleanMeetingId,
    visibilityMode: row?.visibility_mode ?? "private_draft",
    audienceNature: row?.audience_nature ?? "unknown",
    calendarInvitedEmails: normalizeEmailList(parseJsonStringArray(row?.calendar_invited_emails_json)),
    confirmedAttendees: normalizeEmailList(parseJsonStringArray(row?.confirmed_attendees_json)),
    updatedAt: row?.updated_at ?? null,
  };
}

export async function setMeetingVisibility(db, actorUserId, {
  ownerUserId = null,
  projectId,
  meetingId,
  visibilityMode = undefined,
  calendarSignal = null,
  confirmedAttendees = undefined,
  nowIso = new Date().toISOString(),
}) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "publish",
  });
  if (!authz.allowed) {
    return {
      ok: false,
      error: authz.reason,
      status: authz.status,
      ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId } : {}),
    };
  }

  const cleanMeetingId = normalizeMeetingId(meetingId);
  if (!cleanMeetingId) {
    return { ok: false, status: 400, error: "meeting_id_required" };
  }

  if (visibilityMode !== undefined && !VALID_VISIBILITY_MODES.has(visibilityMode)) {
    return { ok: false, status: 400, error: "invalid_visibility_mode" };
  }

  const existing = await db.prepare(
    "SELECT * FROM imba_meeting_visibility WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=? ORDER BY CASE WHEN meeting_id=? THEN 0 ELSE 1 END LIMIT 1"
  ).bind(actorUserId, authz.project.id, cleanMeetingId, cleanMeetingId).first();

  const nextVisibility = visibilityMode !== undefined
    ? visibilityMode
    : (existing?.visibility_mode ?? "private_draft");

  const rawConfirmed = confirmedAttendees !== undefined
    ? confirmedAttendees
    : calendarSignal?.confirmedAttendees;
  const nextConfirmed = rawConfirmed !== undefined
    ? normalizeEmailList(rawConfirmed)
    : normalizeEmailList(parseJsonStringArray(existing?.confirmed_attendees_json));

  let nextInvited = normalizeEmailList(parseJsonStringArray(existing?.calendar_invited_emails_json));
  let nextAudienceNature = existing?.audience_nature ?? "unknown";

  const hasCalendarInvited = calendarSignal && (
    Array.isArray(calendarSignal.invitedEmails) ||
    Array.isArray(calendarSignal.calendarInvitedEmails) ||
    Array.isArray(calendarSignal.attendees)
  );
  if (hasCalendarInvited) {
    nextInvited = normalizeEmailList(
      calendarSignal.invitedEmails ?? calendarSignal.calendarInvitedEmails ?? calendarSignal.attendees
    );
    const actorAutoShare = await db.prepare(
      "SELECT internal_domains_json FROM imba_project_auto_share WHERE project_id=? AND user_id=?"
    ).bind(authz.project.id, actorUserId).first();
    let domains = normalizeDomainList(parseJsonStringArray(actorAutoShare?.internal_domains_json));
    if (domains.length === 0 && authz.ownerUserId !== actorUserId) {
      const ownerAutoShare = await db.prepare(
        "SELECT internal_domains_json FROM imba_project_auto_share WHERE project_id=? AND user_id=?"
      ).bind(authz.project.id, authz.ownerUserId).first();
      domains = normalizeDomainList(parseJsonStringArray(ownerAutoShare?.internal_domains_json));
    }
    const activeEmails = await loadActiveMemberEmails(db, authz.ownerUserId, authz.project.id);
    const classified = classifyCalendarAudience({
      calendarInvitedEmails: nextInvited,
      internalDomains: domains,
      activeMemberEmails: activeEmails,
    });
    nextAudienceNature = classified.audienceNature;
  } else if (calendarSignal?.audienceNature && VALID_AUDIENCE_NATURES.has(calendarSignal.audienceNature)) {
    nextAudienceNature = calendarSignal.audienceNature;
  }

  if (visibilityMode === undefined) {
    // Metadata refreshes must not restore a mode read before a concurrent
    // explicit privacy change. Preserve every existing case variant's mode.
    await db.batch([
      db.prepare(`UPDATE imba_meeting_visibility SET audience_nature=?, calendar_invited_emails_json=?, confirmed_attendees_json=?, updated_at=?
        WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=?`)
        .bind(nextAudienceNature, JSON.stringify(nextInvited), JSON.stringify(nextConfirmed), nowIso, actorUserId, authz.project.id, cleanMeetingId),
      db.prepare(`INSERT INTO imba_meeting_visibility (owner_user_id, project_id, meeting_id, visibility_mode, audience_nature, calendar_invited_emails_json, confirmed_attendees_json, updated_at)
        SELECT ?, ?, ?, 'private_draft', ?, ?, ?, ?
        WHERE NOT EXISTS (SELECT 1 FROM imba_meeting_visibility WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=?)`)
        .bind(actorUserId, authz.project.id, cleanMeetingId, nextAudienceNature, JSON.stringify(nextInvited), JSON.stringify(nextConfirmed), nowIso, actorUserId, authz.project.id, cleanMeetingId),
    ]);
  } else await db.batch([
    db.prepare(
      "DELETE FROM imba_meeting_visibility WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=? AND meeting_id<>?"
    ).bind(actorUserId, authz.project.id, cleanMeetingId, cleanMeetingId),
    db.prepare(`
      INSERT INTO imba_meeting_visibility (
        owner_user_id, project_id, meeting_id, visibility_mode, audience_nature,
        calendar_invited_emails_json, confirmed_attendees_json, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(owner_user_id, project_id, meeting_id) DO UPDATE SET
        visibility_mode = excluded.visibility_mode,
        audience_nature = excluded.audience_nature,
        calendar_invited_emails_json = excluded.calendar_invited_emails_json,
        confirmed_attendees_json = excluded.confirmed_attendees_json,
        updated_at = excluded.updated_at
    `).bind(
      actorUserId,
      authz.project.id,
      cleanMeetingId,
      nextVisibility,
      nextAudienceNature,
      JSON.stringify(nextInvited),
      JSON.stringify(nextConfirmed),
      nowIso,
    ),
  ]);

  const current = await db.prepare("SELECT visibility_mode FROM imba_meeting_visibility WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=? ORDER BY CASE WHEN visibility_mode='private_override' THEN 0 WHEN meeting_id=? THEN 1 ELSE 2 END LIMIT 1")
    .bind(actorUserId, authz.project.id, cleanMeetingId, cleanMeetingId).first();
  return {
    ok: true,
    ownerUserId: actorUserId,
    projectOwnerUserId: authz.ownerUserId,
    projectId: authz.project.id,
    meetingId: cleanMeetingId,
    visibilityMode: current?.visibility_mode ?? nextVisibility,
    audienceNature: nextAudienceNature,
    calendarInvitedEmails: nextInvited,
    confirmedAttendees: nextConfirmed,
    updatedAt: nowIso,
  };
}

/**
 * Approved /grill-me auto-share rule:
 * When `auto_share_project_meetings == 1` for `(projectId, actorUserId)` and the meeting
 * belongs to the project, auto-publishes BOTH `internal` and `external` meetings upon
 * review/processing completion UNLESS `visibility_mode === 'private_override'`.
 * Never publishes raw audio, private notes, or private AI history.
 */
export async function autoPublishProjectMeetingIfEnabled(db, actorUserId, {
  ownerUserId = null,
  projectId,
  meetingId,
  revisionId = randomUUID(),
  transcriptText,
  summaryMd,
  privateNotes: _privateNotes = null,
  privateAi: _privateAi = null,
  mediaFields = null,
  audienceMemberIds = [],
  nowIso = new Date().toISOString(),
}) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "publish",
  });
  if (!authz.allowed) {
    return {
      ok: false,
      published: false,
      error: authz.reason,
      status: authz.status,
      ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId } : {}),
    };
  }

  const cleanMeetingId = normalizeMeetingId(meetingId);
  if (!cleanMeetingId) {
    return { ok: false, published: false, status: 400, error: "meeting_id_required" };
  }

  const autoShare = await db.prepare(
    "SELECT auto_share_project_meetings, sharing_since FROM imba_project_auto_share WHERE project_id=? AND user_id=?"
  ).bind(authz.project.id, actorUserId).first();
  if (!autoShare || Number(autoShare.auto_share_project_meetings) !== 1 || !autoShare.sharing_since) {
    return {
      ok: true,
      published: false,
      reason: "auto_share_disabled",
      projectId: authz.project.id,
      meetingId: cleanMeetingId,
    };
  }

  const visRow = await db.prepare(
    "SELECT visibility_mode, audience_nature, calendar_invited_emails_json, confirmed_attendees_json FROM imba_meeting_visibility WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=? ORDER BY CASE WHEN visibility_mode='private_override' THEN 0 WHEN meeting_id=? THEN 1 ELSE 2 END LIMIT 1"
  ).bind(actorUserId, authz.project.id, cleanMeetingId, cleanMeetingId).first();

  if (visRow?.visibility_mode === "private_override") {
    return {
      ok: true,
      published: false,
      reason: "private_override",
      projectId: authz.project.id,
      meetingId: cleanMeetingId,
      audienceNature: visRow.audience_nature,
    };
  }

  const meetingRow = await db.prepare(
    "SELECT start_at FROM account_meetings WHERE user_id=? AND LOWER(id)=?"
  ).bind(authz.ownerUserId, cleanMeetingId).first().catch(() => null);
  if (meetingRow?.start_at) {
    const startMs = Date.parse(String(meetingRow.start_at));
    const sinceMs = Date.parse(String(autoShare.sharing_since));
    if (Number.isFinite(startMs) && Number.isFinite(sinceMs) && startMs < sinceMs) {
      return {
        ok: true,
        published: false,
        reason: "before_sharing_since",
        projectId: authz.project.id,
        meetingId: cleanMeetingId,
      };
    }
  }

  const published = await publishMeetingWithMode(db, authz.ownerUserId, {
    projectId: authz.project.id,
    meetingId: cleanMeetingId,
    revisionId,
    transcriptText,
    summaryMd,
    audienceMemberIds,
    mediaFields,
    publishedBy: actorUserId,
    nowIso,
  }, true);
  if (!published.ok) {
    return { ...published, published: false };
  }
  if (published.published === false) return published;

  // A later override remains in force for future automatic publications; the
  // existing contract does not retract an already committed publication.
  await db.batch([
    db.prepare(
      `DELETE FROM imba_meeting_visibility WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=? AND meeting_id<>?
       AND NOT EXISTS (SELECT 1 FROM imba_meeting_visibility WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=? AND visibility_mode='private_override')`
    ).bind(actorUserId, authz.project.id, cleanMeetingId, cleanMeetingId, actorUserId, authz.project.id, cleanMeetingId),
    db.prepare(`
      INSERT INTO imba_meeting_visibility (
        owner_user_id, project_id, meeting_id, visibility_mode, audience_nature,
        calendar_invited_emails_json, confirmed_attendees_json, updated_at
      ) SELECT ?, ?, ?, 'project_shared', ?, ?, ?, ?
      WHERE NOT EXISTS (SELECT 1 FROM imba_meeting_visibility WHERE owner_user_id=? AND project_id=? AND LOWER(meeting_id)=? AND visibility_mode='private_override')
      ON CONFLICT(owner_user_id, project_id, meeting_id) DO UPDATE SET
        visibility_mode = 'project_shared',
        updated_at = excluded.updated_at
    `).bind(
      actorUserId,
      authz.project.id,
      cleanMeetingId,
      visRow?.audience_nature ?? "unknown",
      visRow?.calendar_invited_emails_json ?? "[]",
      visRow?.confirmed_attendees_json ?? "[]",
      nowIso,
      actorUserId, authz.project.id, cleanMeetingId,
    ),
  ]);

  await applyVersionedMutation(db, authz.ownerUserId, {
    scopeId: authz.project.id,
    idempotencyKey: `auto_publish:${authz.project.id}:${cleanMeetingId}:${published.publicationId}`,
    eventType: "meeting_published",
    payload: {
      projectId: authz.project.id,
      meetingId: cleanMeetingId,
      publicationId: published.publicationId,
      audienceNature: visRow?.audience_nature ?? "unknown",
      autoShared: true,
    },
    actorUserId,
    nowIso,
  });

  return {
    ...published,
    published: true,
    autoShared: true,
    audienceNature: visRow?.audience_nature ?? "unknown",
    includesPrivateNotes: false,
    includesPersonalAIHistory: false,
  };
}
