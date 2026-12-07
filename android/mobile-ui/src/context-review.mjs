// Android mobile-ui post-meeting 1-tap context recommendation & correction state.
// Used right after stopping an ad-hoc phone recording (no calendar invite) or when
// multi-project / ambiguous segments need quick 1-tap confirmation without polluting
// existing projects.

export function buildPostMeetingRecommendationState({ meetingId, segments = [], projects = [] } = {}) {
  const projectMap = new Map(projects.map(p => [p.id, p.name]));
  const substantive = segments.filter(s => s.segment_kind !== "banter" && s.segment_kind !== "logistics");
  const pending = substantive.filter(s => s.routing_status === "needs_review");
  const autoAssigned = substantive.filter(s => s.routing_status === "auto_assigned" || s.routing_status === "user_confirmed");

  const items = pending.map(seg => ({
    segmentId: seg.id,
    title: seg.title || "Tema detectado",
    summary: seg.summary || "",
    initiativeTag: seg.initiative_tag || null,
    suggestedProjectId: seg.project_id || null,
    suggestedProjectName: seg.project_id ? (projectMap.get(seg.project_id) || seg.project_id) : null,
    suggestedNewProjectName: seg.suggested_new_project_name || null,
    confidencePercent: Math.round((Number(seg.confidence) || 0) * 100),
  }));

  return {
    meetingId,
    needsConfirmation: items.length > 0,
    autoAssignedProjects: [...new Set(autoAssigned.map(s => projectMap.get(s.project_id) || s.project_id).filter(Boolean))],
    pendingItems: items,
  };
}

/**
 * Build the POST /account/v1/context/corrections payload when the user taps
 * "Confirmar y aprender" or picks another project on their phone.
 */
export function buildCorrectionPayload({
  meetingId,
  segmentId,
  targetProjectId,
  initiativeTag = null,
  matchPhrases = [],
  notes = "",
}) {
  if (!targetProjectId) throw new Error("target_project_required");
  return {
    meetingId,
    segmentIds: segmentId ? [segmentId] : [],
    targetProjectId,
    initiativeTag,
    matchPhrases: matchPhrases.map(p => String(p).trim()).filter(Boolean),
    notes,
  };
}
