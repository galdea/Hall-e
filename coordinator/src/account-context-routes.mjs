// Authenticated HTTP routes for the AI Project Context Engine (/account/v1/context/...).
// Used by both macOS and Android apps for pre-meeting recommendations, post-meeting
// 1-tap confirmation/reassignment, correction learning, and living bundle sync.

import {
  analyzeMeetingTranscript,
  applyUserCorrection,
  DEFAULT_MISTRAL_BASE_URL,
  DEFAULT_MISTRAL_MODEL,
  persistMeetingAnalysis,
  recommendPreMeetingProject,
} from "./account-context-engine.mjs";
import {
  renderContextMarkdown,
  renderDecisionsMarkdown,
  renderTasksMarkdown,
} from "./account-context-bundle.mjs";
import { accountJSON } from "./account-meetings.mjs";

const fail = (error, status) => accountJSON({ error }, status);

async function loadUserCatalog(db, userId) {
  const { results: projRows } = await db.prepare(`
    SELECT p.id, p.name, c.summary, c.key_entities_json, c.disambiguation_hints, o.name AS org_name
    FROM account_projects p
    LEFT JOIN account_project_cards c ON c.user_id = p.user_id AND c.project_id = p.id
    LEFT JOIN account_organizations o ON o.user_id = p.user_id AND o.id = c.organization_id
    WHERE p.user_id = ?
  `).bind(userId).all();

  const projects = projRows.map(r => ({
    id: r.id,
    name: r.name,
    organizationName: r.org_name || r.name,
    summary: r.summary || "",
    keyEntities: JSON.parse(r.key_entities_json || "[]"),
    disambiguationHints: r.disambiguation_hints || "",
  }));

  const { results: peopleRows } = await db.prepare(
    "SELECT id, name, aliases_json, emails_json FROM account_people WHERE user_id=? AND archived=0"
  ).bind(userId).all();
  const { results: roleRows } = await db.prepare(
    "SELECT person_id, project_id, role FROM account_person_project_roles WHERE user_id=?"
  ).bind(userId).all();

  const rolesByPerson = new Map();
  for (const rr of roleRows) {
    if (!rolesByPerson.has(rr.person_id)) rolesByPerson.set(rr.person_id, []);
    rolesByPerson.get(rr.person_id).push({ projectId: rr.project_id, role: rr.role });
  }
  const people = peopleRows.map(p => ({
    id: p.id,
    name: p.name,
    aliases: JSON.parse(p.aliases_json || "[]"),
    emails: JSON.parse(p.emails_json || "[]"),
    projectRoles: rolesByPerson.get(p.id) || [],
  }));

  const { results: correctionRules } = await db.prepare(
    "SELECT * FROM context_correction_rules WHERE user_id=?"
  ).bind(userId).all();

  return { projects, people, correctionRules };
}

export async function contextRoutes(request, env, userId, [sub, target, action]) {
  const db = env.ACCOUNT_DB;

  // POST /account/v1/context/recommend-pre-meeting
  if (sub === "recommend-pre-meeting" && target === undefined) {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    let body;
    try { body = await request.json(); } catch { return fail("invalid_json", 400); }
    const { projects, people } = await loadUserCatalog(db, userId);
    const recommendation = recommendPreMeetingProject({
      title: body?.title ?? "",
      description: body?.description ?? "",
      attendees: Array.isArray(body?.attendees) ? body.attendees : [],
      projects,
      people,
    });
    return accountJSON(recommendation, 200);
  }

  // POST /account/v1/context/corrections
  if (sub === "corrections" && target === undefined) {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    let body;
    try { body = await request.json(); } catch { return fail("invalid_json", 400); }
    if (!body?.targetProjectId) return fail("target_project_required", 400);
    const outcome = await applyUserCorrection(db, userId, {
      meetingId: body.meetingId ?? null,
      segmentIds: Array.isArray(body.segmentIds) ? body.segmentIds : [],
      targetProjectId: String(body.targetProjectId),
      initiativeTag: body.initiativeTag ? String(body.initiativeTag) : null,
      matchPhrases: Array.isArray(body.matchPhrases) ? body.matchPhrases : [],
      matchKind: body.matchKind || "keyword",
      notes: String(body.notes || ""),
      actorType: "user",
      actorName: "app-user",
    });
    return accountJSON(outcome, 200);
  }

  // GET /account/v1/context/meetings/:meetingId
  // POST /account/v1/context/meetings/:meetingId/analyze
  if (sub === "meetings" && target) {
    const meetingId = target.toLowerCase();
    if (action === undefined && request.method === "GET") {
      const { results: segments } = await db.prepare(
        "SELECT * FROM meeting_topic_segments WHERE user_id=? AND meeting_id=? ORDER BY ordinal ASC"
      ).bind(userId, meetingId).all();
      const { results: speakers } = await db.prepare(
        "SELECT speaker_label, person_id, display_name, confidence, source FROM meeting_speaker_bindings WHERE user_id=? AND meeting_id=?"
      ).bind(userId, meetingId).all();
      return accountJSON({
        meetingId,
        segments,
        speakers,
        needsUserConfirmation: segments.some(s => s.routing_status === "needs_review"),
      }, 200);
    }

    if (action === "analyze" && request.method === "POST") {
      let body;
      try { body = await request.json(); } catch { return fail("invalid_json", 400); }
      const transcriptText = String(body?.transcriptText ?? "").trim();
      if (!transcriptText) return fail("transcript_required", 400);
      const apiKey = env.ACCOUNT_CONTEXT_LLM_KEY;
      if (!apiKey) return fail("context_llm_unconfigured", 503);

      const { projects, people, correctionRules } = await loadUserCatalog(db, userId);
      const analysis = await analyzeMeetingTranscript({
        meeting: {
          title: body.title || "",
          date: body.date || new Date().toISOString().slice(0, 10),
          currentProject: body.currentProject || "Unclassified",
          attendees: Array.isArray(body.attendees) ? body.attendees : [],
          organizerEmail: body.organizerEmail || "",
          winnerAccountEmail: body.winnerAccountEmail || "",
          calendarId: body.calendarId || "",
          descriptionText: body.descriptionText || "",
          correctionRules,
        },
        transcriptText,
        projects,
        people,
        llmConfig: {
          apiKey,
          baseUrl: env.ACCOUNT_CONTEXT_LLM_BASE_URL || DEFAULT_MISTRAL_BASE_URL,
          model: env.ACCOUNT_CONTEXT_LLM_MODEL || DEFAULT_MISTRAL_MODEL,
        },
      });
      const persisted = await persistMeetingAnalysis(db, userId, meetingId, analysis);
      return accountJSON({ meetingId, analysis, persisted }, 200);
    }
    return fail("method_not_allowed", 405);
  }

  // GET /account/v1/context/projects/:projectId/bundle
  if (sub === "projects" && target && action === "bundle" && request.method === "GET") {
    const project = await db.prepare(
      "SELECT id, name FROM account_projects WHERE user_id=? AND id=?"
    ).bind(userId, target).first();
    if (!project) return fail("not_found", 404);

    const cardRow = await db.prepare(
      "SELECT summary, active_goals_json, key_entities_json, disambiguation_hints FROM account_project_cards WHERE user_id=? AND project_id=?"
    ).bind(userId, project.id).first();
    const { results: tasks } = await db.prepare(
      "SELECT id, title, details, owner_name_raw AS owner, status, priority, due_date, source_quote FROM project_tasks WHERE user_id=? AND project_id=?"
    ).bind(userId, project.id).all();
    const { results: decisions } = await db.prepare(
      "SELECT decision, rationale, decided_by, decided_at FROM project_decisions WHERE user_id=? AND project_id=? ORDER BY decided_at DESC"
    ).bind(userId, project.id).all();
    const { results: segs } = await db.prepare(
      "SELECT DISTINCT initiative_tag FROM meeting_topic_segments WHERE user_id=? AND project_id=? AND initiative_tag IS NOT NULL"
    ).bind(userId, project.id).all();
    const { results: emails } = await db.prepare(
      "SELECT subject, summary, last_message_at FROM project_email_digests WHERE user_id=? AND project_id=? ORDER BY last_message_at DESC LIMIT 8"
    ).bind(userId, project.id).all();

    return accountJSON({
      projectId: project.id,
      projectName: project.name,
      contextMarkdown: renderContextMarkdown({
        project,
        card: cardRow ? {
          summary: cardRow.summary,
          activeGoals: JSON.parse(cardRow.active_goals_json || "[]"),
          keyEntities: JSON.parse(cardRow.key_entities_json || "[]"),
          disambiguationHints: cardRow.disambiguation_hints,
        } : {},
        initiatives: segs.map(s => s.initiative_tag).filter(Boolean),
        openTasksCount: tasks.filter(t => t.status === "open" || t.status === "in_progress" || t.status === "blocked").length,
        recentDecisions: decisions.map(d => ({ ...d, date: String(d.decided_at || "").slice(0, 10) })),
        emailDigests: emails,
      }),
      tasksMarkdown: renderTasksMarkdown({ project, tasks }),
      decisionsMarkdown: renderDecisionsMarkdown({
        project,
        decisions: decisions.map(d => ({ ...d, date: String(d.decided_at || "").slice(0, 10) })),
      }),
    }, 200);
  }

  return fail("not_found", 404);
}
