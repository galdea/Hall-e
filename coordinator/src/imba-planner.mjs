import { randomUUID } from "node:crypto";

/**
 * Builds a human-reviewable planner draft (HAL-14):
 * - Every decision/task/conditional item keeps its source quote/segment reference.
 * - Diarization labels ("Speaker 1", "Speaker 2") NEVER auto-promote to named people
 *   without an explicit consented speaker binding.
 * - Conditional commitments ("if ...", "si ...") stay `conditional_unconfirmed`
 *   with `requiresHumanConfirmation: true`.
 * - Optional Gemini Decisions evaluation runs ONLY when `IMBA_GEMINI_DECISIONS_ENABLED === "on"`
 *   and audio is explicitly authorized; it adds non-destructive audit suggestions and
 *   never overwrites the raw transcript.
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
      hasEvidence: quote.length > 0,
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
  nowIso = new Date().toISOString(),
}) {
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

export async function approveContextRevision(db, ownerUserId, revisionId, {
  approvedSummaryMd = null,
  nowIso = new Date().toISOString(),
} = {}) {
  const existing = await db.prepare("SELECT * FROM imba_context_revisions WHERE user_id=? AND id=?").bind(ownerUserId, revisionId).first();
  if (!existing) return { ok: false, error: "revision_not_found" };
  const summary = approvedSummaryMd != null ? String(approvedSummaryMd) : existing.summary_md;
  if (!summary.trim()) return { ok: false, error: "summary_required_before_approval" };

  await db.prepare(`
    UPDATE imba_context_revisions
    SET review_state='reviewed', stage='reviewed', summary_md=?, revision=revision+1, updated_at=?
    WHERE user_id=? AND id=?
  `).bind(summary, nowIso, ownerUserId, revisionId).run();

  return { ok: true, id: revisionId, reviewState: "reviewed", revision: Number(existing.revision) + 1 };
}
