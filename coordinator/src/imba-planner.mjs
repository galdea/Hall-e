import { randomUUID } from "node:crypto";
import { resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";
import { applyVersionedMutation, isTombstoned, recordTombstone } from "./imba-sync.mjs";

/**
 * Builds a human-reviewable planner draft (HAL-14):
 * - Every decision/task/conditional item keeps its source quote/segment reference.
 * - Diarization labels ("Speaker 1", "Speaker 2") NEVER auto-promote to named people
 *   without an explicit consented speaker binding.
 * - Conditional commitments ("if ...", "si ...") stay `conditional_unconfirmed`
 *   with `requiresHumanConfirmation: true`.
 * - Optional Gemini Decisions evaluation runs when `IMBA_GEMINI_DECISIONS_ENABLED === "on"`
 *   (or when unset/`!== "off"` with an API key configured) and audio is explicitly authorized
 *   (or `textOnly: true`); it adds non-destructive audit suggestions and never overwrites the raw transcript.
 */
export async function buildPlannerDraft({
  sessionId,
  transcriptSegments = [],
  rawCandidates = {},
  speakerBindings = [],
  authorizedAudioRef = null,
  geminiDecisionsAdapter = null,
  env = {},
}) {
  const confirmedSpeakers = new Map();
  for (const b of speakerBindings) {
    if (b?.source === "user_confirmed" && b?.speakerLabel && b?.displayName) {
      confirmedSpeakers.set(String(b.speakerLabel), {
        personId: b.personId ?? null,
        displayName: String(b.displayName),
      });
    }
  }

  const resolveOwner = (rawSpeakerLabel, rawNamedOwner) => {
    if (rawSpeakerLabel && confirmedSpeakers.has(rawSpeakerLabel)) {
      const bound = confirmedSpeakers.get(rawSpeakerLabel);
      return { ownerDisplay: bound.displayName, ownerPersonId: bound.personId, ownerConfirmed: true };
    }
    if (
      rawNamedOwner &&
      !/^(?:(?:speaker[\s_-]*)+(?:\d+|[a-z]\d*)|s\d+|uu|spk[\s_-]*[a-z0-9]+)$/i.test(String(rawNamedOwner).trim())
    ) {
      return { ownerDisplay: String(rawNamedOwner).trim(), ownerPersonId: null, ownerConfirmed: false };
    }
    return { ownerDisplay: null, ownerPersonId: null, ownerConfirmed: false };
  };

  const segmentById = new Map(transcriptSegments.map(s => [s.id, s]));

  const normalizeEvidence = (item) => {
    const seg = item.segmentId ? segmentById.get(item.segmentId) : null;
    const quote = String(item.sourceQuote || seg?.text || "").trim();
    return {
      sourceRef: item.segmentId || seg?.id || `session:${sessionId}`,
      quote,
      startMs: item.startMs ?? seg?.startMs ?? null,
      endMs: item.endMs ?? seg?.endMs ?? null,
      hasEvidence: Boolean(seg && quote && String(seg.text ?? "").includes(quote)),
    };
  };

  const isConditionalText = (text) => {
    const lower = String(text ?? "").toLowerCase();
    return /\b(si\s+|if\s+|solo si|only if|pendiente|por confirmar|depende|conditional)\b/i.test(lower);
  };

  const rawTasks = Array.isArray(rawCandidates.tasks) ? rawCandidates.tasks : [];
  const tasks = rawTasks.map(item => {
    const evidence = normalizeEvidence(item);
    const owner = resolveOwner(item.speakerLabel, item.owner);
    const conditional = Boolean(item.conditional) || isConditionalText(item.title) || isConditionalText(evidence.quote);
    const ambiguousDate = Boolean(item.ambiguousDate) || !item.dueDate;
    const needsHumanConfirmation = conditional || !evidence.hasEvidence || !owner.ownerConfirmed || ambiguousDate;

    return {
      id: item.id || randomUUID(),
      title: String(item.title ?? "").trim(),
      status: conditional ? "conditional_unconfirmed" : (needsHumanConfirmation ? "needs_confirmation" : "ready_for_confirmation"),
      ownerDisplay: owner.ownerDisplay,
      ownerPersonId: owner.ownerPersonId,
      ownerConfirmed: owner.ownerConfirmed,
      dueDate: item.dueDate ?? null,
      ambiguousDate,
      conditional,
      requiresHumanConfirmation: true,
      evidence,
    };
  });

  const rawDecisions = Array.isArray(rawCandidates.decisions) ? rawCandidates.decisions : [];
  const decisions = rawDecisions.map(item => {
    const evidence = normalizeEvidence(item);
    const conditional = Boolean(item.conditional) || isConditionalText(item.decision) || isConditionalText(evidence.quote);
    return {
      id: item.id || randomUUID(),
      decision: String(item.decision ?? "").trim(),
      status: conditional ? "conditional_unconfirmed" : "pending_human_review",
      requiresHumanConfirmation: true,
      evidence,
    };
  });

  const geminiEnabled = env?.IMBA_GEMINI_DECISIONS_ENABLED === "on" || (
    env?.IMBA_GEMINI_DECISIONS_ENABLED !== "off" &&
    Boolean(String(env?.IMBA_GEMINI_API_KEY || env?.GEMINI_API_KEY || "").trim())
  );

  let geminiDecisions = {
    enabled: geminiEnabled,
    executed: false,
    suggestions: [],
    contradictions: [],
    overwroteTranscript: false,
  };

  if (
    geminiEnabled &&
    authorizedAudioRef?.authorized === true &&
    typeof geminiDecisionsAdapter?.evaluate === "function"
  ) {
    const evalResult = await geminiDecisionsAdapter.evaluate({
      sessionId,
      audioRef: authorizedAudioRef,
      transcriptSegments,
      tasks,
      decisions,
    });
    const executed = evalResult?.executed !== undefined
      ? Boolean(evalResult.executed)
      : !evalResult?.skippedReason;
    geminiDecisions = {
      enabled: true,
      executed,
      suggestions: Array.isArray(evalResult?.suggestions) ? evalResult.suggestions : [],
      contradictions: Array.isArray(evalResult?.contradictions) ? evalResult.contradictions : [],
      ...(Array.isArray(evalResult?.flaggedSpans) ? { flaggedSpans: evalResult.flaggedSpans } : {}),
      ...(evalResult?.skippedReason ? { skippedReason: evalResult.skippedReason } : {}),
      overwroteTranscript: false,
    };
  }

  return {
    sessionId,
    reviewState: "draft",
    tasks,
    decisions,
    geminiDecisions,
    transcriptPreservedUntouched: true,
  };
}

export async function saveAndReviewContextRevision(db, ownerUserId, {
  id = randomUUID(),
  projectId = null,
  sessionId,
  transcriptRev = 1,
  stage = "draft",
  modelVersion = "mistral-small-latest",
  promptVersion = "v1",
  summaryMd = "",
  planner = {},
  decisionsAudit = {},
  dedupe = false,
  nowIso = new Date().toISOString(),
}) {
  if (dedupe) {
    const existing = await db.prepare(`
      SELECT id, review_state, stage, revision
      FROM imba_context_revisions
      WHERE user_id=? AND project_id IS ? AND session_id=? AND transcript_rev=? AND stage=?
        AND model_version=? AND prompt_version=? AND summary_md=?
        AND NOT EXISTS (
          SELECT 1 FROM imba_sync_tombstones t
          WHERE t.user_id = imba_context_revisions.user_id
            AND t.scope_id = COALESCE(imba_context_revisions.project_id, imba_context_revisions.session_id)
            AND t.entity_type = 'context_revision'
            AND t.entity_id = imba_context_revisions.id
        )
      ORDER BY revision DESC LIMIT 1
    `).bind(ownerUserId, projectId, sessionId, transcriptRev, stage, modelVersion, promptVersion, summaryMd).first();
    if (existing) {
      return {
        id: existing.id,
        reviewState: existing.review_state,
        stage: existing.stage,
        revision: Number(existing.revision),
        deduplicated: true,
      };
    }
  }
  await db.prepare(`
    INSERT INTO imba_context_revisions (
      user_id, id, project_id, session_id, transcript_rev, stage,
      model_version, prompt_version, review_state, summary_md, planner_json,
      decisions_audit_json, revision, created_at, updated_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'draft', ?, ?, ?, 1, ?, ?)
  `).bind(
    ownerUserId, id, projectId, sessionId, transcriptRev, stage,
    modelVersion, promptVersion, summaryMd, JSON.stringify(planner),
    JSON.stringify(decisionsAudit), nowIso, nowIso
  ).run();
  return { id, reviewState: "draft", stage, revision: 1 };
}

function safeJsonParse(raw, fallback = {}) {
  if (!raw) return fallback;
  try {
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === "object" ? parsed : fallback;
  } catch {
    return fallback;
  }
}

function serializeRevisionRow(row) {
  return {
    id: row.id,
    projectId: row.project_id,
    ownerUserId: row.user_id,
    sessionId: row.session_id,
    transcriptRev: row.transcript_rev,
    stage: row.stage,
    modelVersion: row.model_version,
    promptVersion: row.prompt_version,
    reviewState: row.review_state,
    summaryMd: row.summary_md,
    planner: safeJsonParse(row.planner_json, {}),
    decisionsAudit: safeJsonParse(row.decisions_audit_json, {}),
    revision: Number(row.revision),
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

async function resolveContextRevisionRow(db, actorUserId, revisionId, ownerUserId = null) {
  const targetOwner = ownerUserId || actorUserId;
  const direct = await db.prepare("SELECT * FROM imba_context_revisions WHERE user_id=? AND id=?")
    .bind(targetOwner, revisionId).first();
  if (direct || ownerUserId) return direct;
  return db.prepare(`
    SELECT r.*
    FROM imba_context_revisions r
    JOIN imba_project_memberships m
      ON m.user_id = r.user_id
     AND m.project_id = r.project_id
     AND m.member_user_id = ?
     AND m.status = 'active'
    WHERE r.id = ?
    LIMIT 1
  `).bind(actorUserId, revisionId).first();
}

export async function getAuthorizedRevision(db, actorUserId, revisionId, {
  ownerUserId = null,
  capability = "read",
  tombstoneStatus = capability === "read" ? 404 : 409,
  tombstoneError = capability === "read" ? "revision_not_found" : "tombstoned_anti_resurrection",
} = {}) {
  const existing = await resolveContextRevisionRow(db, actorUserId, revisionId, ownerUserId);
  if (!existing) return { ok: false, status: 404, error: "revision_not_found" };

  let authz = null;
  if (existing.project_id) {
    authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
      ownerUserId: existing.user_id,
      projectId: existing.project_id,
      capability,
    });
    if (!authz.allowed) return { ok: false, status: authz.status, error: authz.reason };
    if (!authz.canAccessItem({ id: existing.id, created_at: existing.created_at, timestamp: existing.created_at })) {
      return { ok: false, status: 403, error: "historical_scope_restricted" };
    }
  } else if (existing.user_id !== actorUserId) {
    return { ok: false, status: 404, error: "revision_not_found" };
  }

  const scopeId = existing.project_id || existing.session_id;
  if (await isTombstoned(db, existing.user_id, scopeId, "context_revision", revisionId)) {
    return { ok: false, status: tombstoneStatus, error: tombstoneError };
  }
  return { ok: true, row: existing, authz };
}

export async function getContextRevision(db, actorUserId, revisionId, {
  ownerUserId = null,
} = {}) {
  const auth = await getAuthorizedRevision(db, actorUserId, revisionId, {
    ownerUserId,
    capability: "read",
  });
  if (!auth.ok) return auth;
  return { ok: true, revision: serializeRevisionRow(auth.row) };
}

export async function listContextRevisions(db, actorUserId, {
  ownerUserId = null,
  projectId = null,
  sessionId = null,
} = {}) {
  if (projectId) {
    const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
      ownerUserId,
      projectId,
      capability: "read",
    });
    if (!authz.allowed) return { ok: false, status: authz.status, error: authz.reason };
    const resolvedProjectId = authz.project.id;
    const { results } = await db.prepare(`
      SELECT r.*
      FROM imba_context_revisions r
      WHERE r.user_id=? AND r.project_id=? AND (? IS NULL OR r.session_id=?)
        AND NOT EXISTS (
          SELECT 1 FROM imba_sync_tombstones t
          WHERE t.user_id=r.user_id AND t.scope_id=r.project_id AND t.entity_type='context_revision' AND t.entity_id=r.id
        )
      ORDER BY r.updated_at DESC, r.id ASC
    `).bind(authz.ownerUserId, resolvedProjectId, sessionId, sessionId).all();
    const visible = authz.filterRecords(results, { timestampField: "created_at" });
    return {
      ok: true,
      projectId: resolvedProjectId,
      ownerUserId: authz.ownerUserId,
      revisions: visible.map(serializeRevisionRow),
    };
  }

  const { results } = await db.prepare(`
    SELECT r.*
    FROM imba_context_revisions r
    WHERE r.user_id=? AND (? IS NULL OR r.session_id=?)
      AND NOT EXISTS (
        SELECT 1 FROM imba_sync_tombstones t
        WHERE t.user_id=r.user_id AND t.scope_id=COALESCE(r.project_id, r.session_id) AND t.entity_type='context_revision' AND t.entity_id=r.id
      )
    ORDER BY r.updated_at DESC, r.id ASC
  `).bind(actorUserId, sessionId, sessionId).all();
  return { ok: true, projectId: null, ownerUserId: actorUserId, revisions: results.map(serializeRevisionRow) };
}

export async function approveContextRevision(db, actorUserId, revisionId, {
  ownerUserId = null,
  approvedSummaryMd = null,
  expectedRevision = null,
  nowIso = new Date().toISOString(),
} = {}) {
  const auth = await getAuthorizedRevision(db, actorUserId, revisionId, {
    ownerUserId,
    capability: "write",
  });
  if (!auth.ok) return auth;
  const existing = auth.row;
  if (expectedRevision !== null && Number(existing.revision) !== Number(expectedRevision)) {
    return { ok: false, status: 409, error: "revision_conflict" };
  }
  const summary = approvedSummaryMd != null ? String(approvedSummaryMd) : existing.summary_md;
  if (!summary.trim()) return { ok: false, error: "summary_required_before_approval" };

  const updated = await db.prepare(`
    UPDATE imba_context_revisions
    SET review_state='reviewed', stage='reviewed', summary_md=?, revision=revision+1, updated_at=?
    WHERE user_id=? AND id=? AND revision=?
      AND NOT EXISTS (
        SELECT 1 FROM imba_sync_tombstones t
        WHERE t.user_id=imba_context_revisions.user_id
          AND t.scope_id=COALESCE(imba_context_revisions.project_id, imba_context_revisions.session_id)
          AND t.entity_type='context_revision' AND t.entity_id=imba_context_revisions.id
      )
    RETURNING revision
  `).bind(summary, nowIso, existing.user_id, revisionId, existing.revision).first();
  if (!updated) return { ok: false, status: 409, error: "revision_conflict" };

  if (existing.project_id) {
    await applyVersionedMutation(db, existing.user_id, {
      scopeId: existing.project_id,
      idempotencyKey: `revision_approved:${revisionId}:r${updated.revision}`,
      eventType: "context_revision_reviewed",
      entityType: "context_revision",
      entityId: revisionId,
      payload: { projectId: existing.project_id, revisionId, sessionId: existing.session_id, reviewState: "reviewed" },
      actorUserId,
      nowIso,
    });
  }

  return { ok: true, id: revisionId, ownerUserId: existing.user_id, reviewState: "reviewed", revision: Number(updated.revision) };
}

export async function rejectContextRevision(db, actorUserId, revisionId, {
  ownerUserId = null,
  expectedRevision = null,
  nowIso = new Date().toISOString(),
} = {}) {
  const auth = await getAuthorizedRevision(db, actorUserId, revisionId, {
    ownerUserId,
    capability: "write",
  });
  if (!auth.ok) return auth;
  const existing = auth.row;
  if (expectedRevision !== null && Number(existing.revision) !== Number(expectedRevision)) {
    return { ok: false, status: 409, error: "revision_conflict" };
  }
  const updated = await db.prepare(`
    UPDATE imba_context_revisions
    SET review_state='rejected', revision=revision+1, updated_at=?
    WHERE user_id=? AND id=? AND revision=?
      AND NOT EXISTS (
        SELECT 1 FROM imba_sync_tombstones t
        WHERE t.user_id=imba_context_revisions.user_id
          AND t.scope_id=COALESCE(imba_context_revisions.project_id, imba_context_revisions.session_id)
          AND t.entity_type='context_revision' AND t.entity_id=imba_context_revisions.id
      )
    RETURNING revision
  `).bind(nowIso, existing.user_id, revisionId, existing.revision).first();
  if (!updated) return { ok: false, status: 409, error: "revision_conflict" };
  return { ok: true, id: revisionId, ownerUserId: existing.user_id, reviewState: "rejected", revision: Number(updated.revision) };
}

export async function revokeContextRevision(db, actorUserId, revisionId, {
  ownerUserId = null,
  nowIso = new Date().toISOString(),
} = {}) {
  const auth = await getAuthorizedRevision(db, actorUserId, revisionId, {
    ownerUserId,
    capability: "publish",
    tombstoneStatus: 404,
    tombstoneError: "revision_not_found",
  });
  if (!auth.ok) return auth;
  const existing = auth.row;
  const targetOwner = existing.user_id;
  if (existing.project_id) {
    await db.prepare(
      "UPDATE imba_context_revisions SET review_state='rejected', revision=revision+1, updated_at=? WHERE user_id=? AND id=?"
    ).bind(nowIso, targetOwner, revisionId).run();
    const tomb = await recordTombstone(db, targetOwner, {
      scopeId: existing.project_id,
      entityType: "context_revision",
      entityId: revisionId,
      deletedBy: actorUserId,
      actorUserId,
      revision: Number(existing.revision) + 1,
      nowIso,
    });
    return { ok: true, id: revisionId, revoked: true, tombstoned: tomb.tombstoned, revision: Number(existing.revision) + 1 };
  }
  await db.batch([
    db.prepare(
      "UPDATE imba_context_revisions SET review_state='rejected', revision=revision+1, updated_at=? WHERE user_id=? AND id=?"
    ).bind(nowIso, targetOwner, revisionId),
    db.prepare(`
      INSERT INTO imba_sync_tombstones (user_id, scope_id, entity_type, entity_id, deleted_at, deleted_by, revision)
      VALUES (?, ?, 'context_revision', ?, ?, ?, ?)
      ON CONFLICT(user_id, scope_id, entity_type, entity_id) DO UPDATE SET
        deleted_at = excluded.deleted_at, deleted_by = excluded.deleted_by,
        revision = MAX(imba_sync_tombstones.revision, excluded.revision)
    `).bind(targetOwner, existing.session_id, revisionId, nowIso, actorUserId, Number(existing.revision) + 1),
  ]);
  return { ok: true, id: revisionId, revoked: true, tombstoned: true, revision: Number(existing.revision) + 1 };
}
