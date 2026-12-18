// Authenticated HTTP routes for the AI Project Context Engine & Imba-Context (/account/v1/context/...).
// Used by both macOS and Android apps for pre-meeting recommendations, post-meeting
// 1-tap confirmation/reassignment, correction learning, shared projects, versioned sync,
// planner review, explicit publication, scoped adapters, and MCP config preview.

import { createHash, randomUUID } from "node:crypto";
import {
  analyzeMeetingTranscript,
  authorizeAndApplyContextCorrection,
  DEFAULT_MISTRAL_BASE_URL,
  DEFAULT_MISTRAL_MODEL,
  ensureContextOntologySchema,
  listMeetingFindings,
  persistMeetingAnalysis,
  recommendPreMeetingProject,
  resolveMeetingFinding,
  SchemaMigrationError,
} from "./account-context-engine.mjs";
import {
  buildAuthorizedProjectBundle,
  renderContextMarkdown,
  renderDecisionsMarkdown,
  renderTasksMarkdown,
} from "./account-context-bundle.mjs";
import { publicOrigin, sharedProjectsEnabled } from "./account-features.mjs";
import {
  clearDisplayName,
  displayNameOf,
  invitationUrl,
  listProjectInvitations,
  pendingInvitationsFor,
  membershipsOf,
  previewInvitation,
  resendInvitation,
  revokeInvitation,
  setDisplayName,
} from "./account-invitations.mjs";
import { accountJSON } from "./account-meetings.mjs";
import { normalizedEmail } from "./account-auth.mjs";
import {
  ADAPTER_CAPABILITIES,
  createAdapterRegistry,
  listProjectEvidence,
  listSourceBindings,
  revokeEvidenceItem,
} from "./imba-adapters.mjs";
import {
  isMeetingVisibleToAuthz,
  listAuthorizedProjectsForUser,
  parseExplicitItemIds,
  resolveAuthorizedProjectCorpus,
} from "./imba-authz.mjs";
import {
  createContextItem,
  listContextItems,
  revokeContextItem,
  updateContextItem,
} from "./imba-context-items.mjs";
import { handleConsoleBridgeRoute } from "./imba-console-bridge.mjs";
import { createGeminiDecisionsAdapter } from "./imba-gemini-decisions.mjs";
import { buildMcpClientConfigPreview } from "./imba-mcp-scope.mjs";
import {
  acceptInvitation,
  projectInbox,
  pendingInvitationEmails,
  approveMembership,
  assertProjectAccess,
  changeMemberRole,
  createInvitation,
  leaveProject,
  offboardMember,
  revokeMembership,
  transferProjectOwnership,
} from "./imba-memberships.mjs";
import {
  approveContextRevision,
  buildPlannerDraft,
  getContextRevision,
  listContextRevisions,
  rejectContextRevision,
  revokeContextRevision,
  saveAndReviewContextRevision,
} from "./imba-planner.mjs";
import { accountProofTag, consumeRateLimit } from "./account-auth.mjs";
import {
  listSharedMeetings, mySharingStatus, readSharedMeeting, shareMeeting, withdrawMeeting,
} from "./imba-shared-meetings.mjs";
import {
  autoPublishProjectMeetingIfEnabled,
  exportContextMarkdown,
  getMeetingVisibility,
  getProjectAutoShare,
  listPublishedMeetings,
  normalizeMeetingId,
  previewPublicationAudience,
  publishMeeting,
  queryPrivateAIContext,
  readPublishedMeeting,
  revokePublication,
  setMeetingVisibility,
  setProjectAutoShare,
} from "./imba-publication.mjs";
import { ackOutboxUpTo, applyVersionedMutation, pullOutboxSince, recordTombstone } from "./imba-sync.mjs";
import {
  renderWhatsAppFindingsMarkdown,
  syncLinkedWhatsAppChat,
  whatsappPilotStatus,
} from "./imba-whatsapp-pilot.mjs";

const fail = (error, status) => accountJSON({ error }, status);

export function imbaRuntimeDefaults(env = {}) {
  return {
    sharedProjects: sharedProjectsEnabled(env),
    versionedSync: env?.IMBA_SYNC_ENABLED !== "off",
    plannerReview: env?.IMBA_PLANNER_ENABLED !== "off",
    explicitPublication: env?.IMBA_PUBLICATION_ENABLED !== "off",
    mcpReadOnlyByDefault: env?.ACCOUNT_CONTEXT_MCP_WRITE !== "on",
    mcpEndpointEnabled: env?.ACCOUNT_MCP === "on",
    contextMcpEnabled: env?.ACCOUNT_CONTEXT_MCP === "on",
    contextMcpWriteEnabled: env?.ACCOUNT_CONTEXT_MCP === "on" && env?.ACCOUNT_CONTEXT_MCP_WRITE === "on",
    geminiDecisionsEnabled: env?.IMBA_GEMINI_DECISIONS_ENABLED === "on" || (
      env?.IMBA_GEMINI_DECISIONS_ENABLED !== "off" &&
      Boolean(String(env?.IMBA_GEMINI_API_KEY || env?.GEMINI_API_KEY || "").trim())
    ),
    liveMailOAuthEnabled: env?.IMBA_LIVE_MAIL_OAUTH_ENABLED === "on",
    whatsappPilot: whatsappPilotStatus(env),
  };
}

function safeJsonParse(raw, fallback = null) {
  if (!raw) return fallback;
  try {
    return JSON.parse(raw);
  } catch {
    return fallback;
  }
}

async function readJsonObject(request) {
  let body;
  try {
    body = await request.json();
  } catch {
    return { ok: false, response: fail("invalid_json", 400) };
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return { ok: false, response: fail("invalid_json", 400) };
  }
  return { ok: true, body };
}

function accessErrorStatus(reason) {
  return reason === "project_not_found" ? 404 : 403;
}

// ADR 0012 revision 4: the project switch now means "share this project's meetings" through
// imba-shared-meetings.mjs, where nothing is copied. The older automatic publication copies the
// transcript to every active member, so it no longer follows that switch unless asked for.
const legacyAutoPublish = env => env?.IMBA_LEGACY_AUTO_PUBLISH === "on";

// Per account, per ten minutes. A Mac shares a handful of meetings per sync and a reader opens a
// few; these are far above that and far below what a loop would do.
const SHARED_MEETING_WRITES = 300, SHARED_MEETING_READS = 900;
async function sharedMeetingBudget(env, db, userId, kind, max) {
  return consumeRateLimit(db, await accountProofTag(env, `shared-meetings-${kind}:${userId}`), max);
}

function contextAccessFail(error, status, projectId = null) {
  if (error === "membership_revoked" && projectId) {
    return accountJSON({ error: "membership_revoked", purgeCaches: true, projectId }, 403);
  }
  return fail(error, status);
}

const MAX_DECISIONS_PASS_FINDINGS = 5;

async function runBoundedDecisionsPass(db, env, userId, meetingId, {
  transcriptText = "",
  authorizedAudioRef = null,
  pendingFindings = [],
} = {}) {
  const remaining = pendingFindings.length;
  const hasAdapter = Boolean(env?.IMBA_GEMINI_DECISIONS_ADAPTER);
  const hasApiKey = Boolean(String(env?.IMBA_GEMINI_API_KEY || env?.GEMINI_API_KEY || "").trim());
  if (remaining === 0 || env?.IMBA_GEMINI_DECISIONS_ENABLED === "off" || (!hasAdapter && !hasApiKey)) {
    return { attempted: false, resolved: 0, remaining };
  }

  const candidates = pendingFindings.slice(0, MAX_DECISIONS_PASS_FINDINGS);
  const lines = String(transcriptText ?? "").split(/\r?\n/u).map(l => l.trim()).filter(Boolean);
  // Space synthetic line windows > 15s apart so selectFlaggedDecisionSpans does not
  // falsely mark every adjacent line as a rapid speaker overlap or coalesce unrelated turns.
  const transcriptSegments = lines.map((text, idx) => ({
    id: `line-${idx}`,
    text,
    startMs: idx * 20_000,
    endMs: idx * 20_000 + 1000,
  }));
  const findRef = quote => {
    const q = String(quote ?? "").trim();
    if (!q) return "session:0";
    const hit = transcriptSegments.find(s => s.text.includes(q));
    return hit ? hit.id : "session:0";
  };
  const candidateTasks = candidates
    .filter(f => f.kind === "task")
    .map(f => ({
      id: f.id,
      title: f.title,
      status: f.claim_status,
      ownerDisplay: null,
      ownerConfirmed: false,
      evidence: { sourceRef: findRef(f.source_quote) },
    }));
  const candidateDecisions = candidates
    .filter(f => f.kind === "decision")
    .map(f => ({
      id: f.id,
      decision: f.title,
      status: f.claim_status,
      evidence: { sourceRef: findRef(f.source_quote) },
    }));

  const adapter = env?.IMBA_GEMINI_DECISIONS_ADAPTER ?? createGeminiDecisionsAdapter(env);
  let evalResult;
  try {
    evalResult = await adapter.evaluate({
      sessionId: meetingId,
      audioRef: null,
      textOnly: true,
      transcriptSegments,
      tasks: candidateTasks,
      decisions: candidateDecisions,
      findings: candidates,
    });
  } catch {
    return { attempted: true, resolved: 0, remaining, error: "decisions_pass_failed" };
  }

  // A second model can suggest a review, never act as its human reviewer.
  return {
    attempted: true,
    resolved: 0,
    remaining,
    ...(evalResult?.skippedReason ? { skippedReason: evalResult.skippedReason } : {}),
    ...(Array.isArray(evalResult?.suggestions) && evalResult.suggestions.length > 0 ? { suggestions: evalResult.suggestions } : {}),
    ...(Array.isArray(evalResult?.contradictions) && evalResult.contradictions.length > 0 ? { contradictions: evalResult.contradictions } : {}),
    ...(Array.isArray(evalResult?.flaggedSpans) && evalResult.flaggedSpans.length > 0 ? { flaggedSpans: evalResult.flaggedSpans } : {}),
  };
}

// Reuse the extracted findings. No model or audio adapter runs in this draft.
async function pendingPlanner(meetingId, transcriptText, findings) {
  const transcriptSegments = [];
  const rawCandidates = { tasks: [], decisions: [] };
  for (const finding of findings) {
    if (!["task", "decision"].includes(finding.kind)) continue;
    const quote = finding.source_quote;
    const parsedPayload = safeJsonParse(finding.payload_json || "{}", {});
    const payload = parsedPayload && typeof parsedPayload === "object" && !Array.isArray(parsedPayload)
      ? parsedPayload
      : {};
    const offset = payload.source_offset;
    const linked = Boolean(finding.quote_verified && quote && Number.isInteger(offset)
      && offset >= 0 && transcriptText.startsWith(quote, offset));
    const segmentId = linked ? `text:${offset}:${offset + quote.length}` : null;
    if (linked) transcriptSegments.push({ id: segmentId, text: quote });
    const item = { id: finding.id, segmentId, sourceQuote: quote, conditional: finding.claim_status === "conditional" };
    if (finding.kind === "task") {
      rawCandidates.tasks.push({ ...item, title: finding.title, owner: payload.owner, dueDate: payload.due_date });
    } else {
      rawCandidates.decisions.push({ ...item, decision: finding.title });
    }
  }
  return buildPlannerDraft({ sessionId: meetingId, transcriptSegments, rawCandidates });
}

function summarizePendingFindings(findings = []) {
  return findings.map(f => ({
    id: f.id,
    kind: f.kind,
    title: f.title,
    detail_text: f.detail_text,
    source_quote: f.source_quote,
    claim_status: f.claim_status,
    project_id: f.project_id,
    supersedes_decision_id: f.supersedes_decision_id,
    quote_verified: Boolean(f.quote_verified),
  }));
}

// Compact current state per authorized project (confirmed decisions, open tasks) for the strict 2-layer mode.
async function loadActiveProjectStates(db, userId, projects = [], meetingId = null) {
  await ensureContextOntologySchema(db);
  const states = {};
  for (const project of projects) {
    const authz = await resolveAuthorizedProjectCorpus(db, userId, {
      ownerUserId: project.ownerUserId || userId,
      projectId: project.id,
      capability: "read",
    });
    if (!authz.allowed) {
      states[project.id] = { decisions: [], tasks: [] };
      continue;
    }
    const { results: rawDecisions } = await db.prepare(
      "SELECT id, decision, decided_at FROM project_decisions WHERE user_id=? AND project_id=? AND claim_status='confirmed' AND (? IS NULL OR source_meeting_id IS NULL OR source_meeting_id<>?) ORDER BY decided_at DESC LIMIT 40"
    ).bind(authz.ownerUserId, authz.project.id, meetingId, meetingId).all();
    const { results: rawTasks } = await db.prepare(
      "SELECT id, title, status, updated_at FROM project_tasks WHERE user_id=? AND project_id=? AND status IN ('open', 'in_progress', 'blocked') ORDER BY updated_at DESC LIMIT 40"
    ).bind(authz.ownerUserId, authz.project.id).all();
    const decisions = authz.filterRecords(rawDecisions ?? [], { timestampField: "decided_at" })
      .map(({ id, decision }) => ({ id, decision }));
    const tasks = authz.filterRecords(rawTasks ?? [], { timestampField: "updated_at" })
      .map(({ id, title, status }) => ({ id, title, status }));
    states[project.id] = { decisions, tasks };
  }
  return states;
}

function normalizeStringList(raw, maxItems = 40, maxLen = 160) {
  if (!Array.isArray(raw)) return [];
  const out = [];
  const seen = new Set();
  for (const item of raw) {
    const clean = String(item ?? "").trim().slice(0, maxLen);
    if (!clean) continue;
    const key = clean.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(clean);
    if (out.length >= maxItems) break;
  }
  return out;
}

async function loadUserCatalog(db, userId, { includeShared = false } = {}) {
  await ensureContextOntologySchema(db);
  const { results: projRows } = await db.prepare(`
    SELECT p.id, p.name, c.summary, c.key_entities_json, c.domains_json, c.aliases_json, c.disambiguation_hints, o.name AS org_name
    FROM account_projects p
    LEFT JOIN account_project_state s ON s.user_id = p.user_id AND s.id = p.id
    LEFT JOIN account_project_cards c ON c.user_id = p.user_id AND c.project_id = p.id
    LEFT JOIN account_organizations o ON o.user_id = p.user_id AND o.id = c.organization_id
    WHERE p.user_id = ? AND COALESCE(s.deleted, 0) = 0
  `).bind(userId).all();

  const seenProjectIds = new Set();
  const projects = [];
  for (const r of projRows ?? []) {
    seenProjectIds.add(r.id);
    projects.push({
      id: r.id,
      ownerUserId: userId,
      shared: false,
      name: r.name,
      organizationName: r.org_name || r.name,
      summary: r.summary || "",
      keyEntities: safeJsonParse(r.key_entities_json || "[]", []),
      domains: safeJsonParse(r.domains_json || "[]", []),
      aliases: safeJsonParse(r.aliases_json || "[]", []),
      disambiguationHints: r.disambiguation_hints || "",
    });
  }

  const authorizedShared = includeShared
    ? await listAuthorizedProjectsForUser(db, userId, { includeOwn: false })
    : [];
  for (const entry of authorizedShared) {
    if (seenProjectIds.has(entry.project.id)) continue;
    seenProjectIds.add(entry.project.id);
    const allowCard = entry.historicalScope === "full_project"
      || (entry.historicalScope === "explicit_subset" && entry.explicitItemIds.includes(entry.project.id));
    let card = null;
    if (allowCard || entry.historicalScope === "from_join") {
      card = await db.prepare(`
        SELECT c.summary, c.key_entities_json, c.domains_json, c.aliases_json, c.disambiguation_hints, c.updated_at, o.name AS org_name
        FROM account_project_cards c
        LEFT JOIN account_organizations o ON o.user_id = c.user_id AND o.id = c.organization_id
        WHERE c.user_id = ? AND c.project_id = ?
      `).bind(entry.ownerUserId, entry.project.id).first();
    }
    const cardVisible = Boolean(card) && (
      allowCard ||
      (entry.historicalScope === "from_join" && (!entry.historyCutoffAt || !card.updated_at || card.updated_at >= entry.historyCutoffAt))
    );
    projects.push({
      id: entry.project.id,
      ownerUserId: entry.ownerUserId,
      shared: true,
      name: entry.project.name,
      organizationName: (cardVisible && card?.org_name) || entry.project.name,
      summary: cardVisible ? (card.summary || "") : "",
      keyEntities: cardVisible ? safeJsonParse(card.key_entities_json || "[]", []) : [],
      domains: cardVisible ? safeJsonParse(card.domains_json || "[]", []) : [],
      aliases: cardVisible ? safeJsonParse(card.aliases_json || "[]", []) : [],
      disambiguationHints: cardVisible ? (card.disambiguation_hints || "") : "",
    });
  }

  const { results: peopleRows } = await db.prepare(
    "SELECT id, name, aliases_json, emails_json FROM account_people WHERE user_id=? AND archived=0"
  ).bind(userId).all();
  const { results: roleRows } = await db.prepare(
    "SELECT person_id, project_id, role FROM account_person_project_roles WHERE user_id=?"
  ).bind(userId).all();

  const rolesByPerson = new Map();
  for (const rr of roleRows ?? []) {
    if (!rolesByPerson.has(rr.person_id)) rolesByPerson.set(rr.person_id, []);
    rolesByPerson.get(rr.person_id).push({ projectId: rr.project_id, role: rr.role });
  }
  const people = (peopleRows ?? []).map(p => ({
    id: p.id,
    name: p.name,
    aliases: safeJsonParse(p.aliases_json || "[]", []),
    emails: safeJsonParse(p.emails_json || "[]", []),
    projectRoles: rolesByPerson.get(p.id) || [],
  }));

  const { results: correctionRules } = await db.prepare(
    "SELECT * FROM context_correction_rules WHERE user_id=?"
  ).bind(userId).all();

  return { projects, people, correctionRules: correctionRules ?? [] };
}

async function handleProjectBundle(db, userId, projectId, url) {
  const ownerUserId = url?.searchParams?.get("ownerUserId") || null;
  const bundle = await buildAuthorizedProjectBundle(db, userId, { ownerUserId, projectId });
  if (!bundle.ok) {
    const error = bundle.error === "project_not_found" ? "not_found" : bundle.error;
    return contextAccessFail(error, bundle.status ?? accessErrorStatus(bundle.error), projectId);
  }
  return accountJSON(bundle, 200);
}

// Accepts by the token of a link or, for one of the caller's own pending invitations, by its id
// (ADR 0013 item 3). Either way this is the one press of "Unirme": nothing else joins anyone.
async function handleInvitationAccept(request, db, userId) {
  if (request.method !== "POST") return fail("method_not_allowed", 405);
  const parsed = await readJsonObject(request);
  if (!parsed.ok) return parsed.response;
  const token = typeof parsed.body.token === "string" ? parsed.body.token.trim() : "";
  const invitationId = typeof parsed.body.invitationId === "string" ? parsed.body.invitationId.trim() : "";
  if (!token && !invitationId) return fail("invitation_token_required", 400);
  if (token && invitationId) return fail("invalid_request", 400);

  // Never trust an email claimed in the request body; verify against the signed-in user's account_emails.
  const { results: emailRows } = await db.prepare(
    "SELECT email FROM account_emails WHERE user_id=?"
  ).bind(userId).all();
  const emails = emailRows.map(r => r.email).filter(Boolean);
  const candidates = emails.length > 0 ? emails : [""];
  // By id the address is part of the lookup, so "not addressed to this one" reads as not found.
  const tryNextEmailOn = invitationId ? "invalid_invitation" : "recipient_mismatch";

  let outcome = null;
  for (const verifiedEmail of candidates) {
    outcome = await acceptInvitation(db, {
      ...(invitationId ? { invitationId } : { token }),
      acceptingUserId: userId,
      verifiedEmail,
    });
    if (outcome.ok || outcome.error !== tryNextEmailOn) break;
  }

  if (outcome.ok) return accountJSON(outcome, 200);
  const statusByError = {
    invalid_invitation: 404,
    invitation_revoked: 403,
    recipient_mismatch: 403,
    invitation_already_consumed: 409,
    already_member: 409,
    invitation_expired: 410,
  };
  return accountJSON({ ok: false, error: outcome.error }, statusByError[outcome.error] ?? 400);
}

// The owner of a shared project is named in the query or, for a write, in the body.
async function ownerFromRequest(request, url) {
  const fromQuery = url.searchParams.get("ownerUserId") || null;
  if (request.method === "GET" || request.method === "DELETE") return fromQuery;
  let body = null;
  try { body = await request.json(); } catch { body = null; }
  return typeof body?.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : fromQuery;
}

// GET  …/projects/:id/invitations                 list (admin)
// DELETE …/projects/:id/invitations/:invitationId  revoke (also POST …/:invitationId/revoke)
// POST …/projects/:id/invitations/:invitationId/resend   new link, the old one stops working
async function handleSentInvitations(request, env, userId, projectId, rest, url) {
  const db = env.ACCOUNT_DB;
  const answer = (res, okStatus = 200) => res.ok
    ? accountJSON(res, okStatus)
    : contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId);

  if (rest.length === 0) {
    return answer(await listProjectInvitations(db, userId, {
      ownerUserId: url.searchParams.get("ownerUserId") || null,
      projectId,
      limit: url.searchParams.get("limit"),
      cursor: url.searchParams.get("cursor"),
    }));
  }
  const invitationId = rest[0];
  const isRevoke = (rest.length === 1 && request.method === "DELETE")
    || (rest.length === 2 && rest[1] === "revoke" && request.method === "POST");
  const isResend = rest.length === 2 && rest[1] === "resend" && request.method === "POST";
  if (!isRevoke && !isResend) {
    const known = rest.length === 1 || (rest.length === 2 && ["revoke", "resend"].includes(rest[1]));
    return known ? fail("method_not_allowed", 405) : fail("not_found", 404);
  }
  const ownerUserId = await ownerFromRequest(request, url);
  if (isRevoke) return answer(await revokeInvitation(db, userId, { ownerUserId, projectId, invitationId }));
  const resent = await resendInvitation(db, userId, { ownerUserId, projectId, invitationId, inboxSecret: env.ACCOUNT_AUTH_SECRET, pilotOnlyLive: Boolean(env.ACCOUNT_PILOT_OWNER_USER_ID) });
  if (!resent.ok) return answer(resent);
  const link = invitationUrl(env, resent.token);
  return accountJSON({ ...resent, ...(link ? { url: link } : {}) }, 200);
}

// GET/PUT/DELETE /account/v1/context/profile/display-name — only ever the caller's own name.
async function handleDisplayName(request, db, userId) {
  if (request.method === "GET") return accountJSON({ displayName: await displayNameOf(db, userId) }, 200);
  if (request.method === "DELETE") return accountJSON(await clearDisplayName(db, userId), 200);
  if (request.method !== "PUT") return fail("method_not_allowed", 405);
  const parsed = await readJsonObject(request);
  if (!parsed.ok) return parsed.response;
  const saved = await setDisplayName(db, userId, parsed.body.displayName);
  return saved.ok ? accountJSON(saved, 200) : fail(saved.error, 400);
}

async function handleProjectSubroutes(request, env, userId, projectId, action, rest, url) {
  const db = env.ACCOUNT_DB;
  const defaults = imbaRuntimeDefaults(env);

  if (action === "bundle" && rest.length === 0) {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    return handleProjectBundle(db, userId, projectId, url);
  }

  if (action === "card" && rest.length === 0) {
    await ensureContextOntologySchema(db);
    if (request.method === "GET") {
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const access = await resolveAuthorizedProjectCorpus(db, userId, {
        ownerUserId,
        projectId,
        capability: "read",
      });
      if (!access.allowed) return contextAccessFail(access.reason, access.status ?? accessErrorStatus(access.reason), projectId);
      const row = await db.prepare(
        "SELECT * FROM account_project_cards WHERE user_id=? AND project_id=?"
      ).bind(access.ownerUserId, access.project.id).first();
      const restricted = access.historicalScope !== "full_project";
      const visible = Boolean(row) && (
        !restricted ||
        (access.historicalScope === "explicit_subset" && access.explicitItemIdSet.has(access.project.id)) ||
        (access.historicalScope === "from_join" && access.canAccessItem({ id: access.project.id, updatedAt: row.updated_at }))
      );
      if (!row || !visible) {
        return accountJSON({
          ok: true,
          projectId: access.project.id,
          ownerUserId: access.ownerUserId,
          restricted: Boolean(row && !visible),
          card: null,
        }, 200);
      }
      return accountJSON({
        ok: true,
        projectId: access.project.id,
        ownerUserId: access.ownerUserId,
        card: {
          projectId: row.project_id,
          organizationId: row.organization_id ?? null,
          summary: row.summary ?? "",
          activeGoals: safeJsonParse(row.active_goals_json || "[]", []),
          keyEntities: safeJsonParse(row.key_entities_json || "[]", []),
          domains: safeJsonParse(row.domains_json || "[]", []),
          aliases: safeJsonParse(row.aliases_json || "[]", []),
          disambiguationHints: row.disambiguation_hints ?? "",
          antiSignals: safeJsonParse(row.anti_signals_json || "[]", []),
          revision: Number(row.revision ?? 1),
          updatedAt: row.updated_at,
        },
      }, 200);
    }

    if (request.method === "PUT" || request.method === "PATCH") {
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const ownerUserId = typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null;
      const access = await resolveAuthorizedProjectCorpus(db, userId, {
        ownerUserId,
        projectId,
        capability: "write",
      });
      if (!access.allowed) return contextAccessFail(access.reason, access.status ?? accessErrorStatus(access.reason), projectId);
      if (access.historicalScope !== "full_project") {
        return contextAccessFail("historical_scope_restricted", 403, projectId);
      }

      const resolvedOwner = access.ownerUserId;
      const resolvedProjectId = access.project.id;
      const existing = await db.prepare(
        "SELECT * FROM account_project_cards WHERE user_id=? AND project_id=?"
      ).bind(resolvedOwner, resolvedProjectId).first();

      let nextOrgId = existing?.organization_id ?? null;
      if (body.organizationId !== undefined) {
        if (body.organizationId === null || body.organizationId === "") {
          nextOrgId = null;
        } else {
          const cleanOrgId = String(body.organizationId).trim();
          const orgRow = await db.prepare(
            "SELECT id FROM account_organizations WHERE user_id=? AND id=?"
          ).bind(resolvedOwner, cleanOrgId).first();
          if (!orgRow) return fail("organization_not_found", 404);
          nextOrgId = cleanOrgId;
        }
      }

      const nextSummary = body.summary !== undefined
        ? String(body.summary ?? "").trim().slice(0, 4000)
        : String(existing?.summary ?? "");
      const nextGoals = body.activeGoals !== undefined
        ? normalizeStringList(body.activeGoals, 25, 300)
        : safeJsonParse(existing?.active_goals_json || "[]", []);
      const nextEntities = body.keyEntities !== undefined
        ? normalizeStringList(body.keyEntities, 50, 160)
        : safeJsonParse(existing?.key_entities_json || "[]", []);
      const nextDomains = body.domains !== undefined
        ? normalizeStringList(body.domains, 30, 160).map(d => d.toLowerCase())
        : safeJsonParse(existing?.domains_json || "[]", []);
      const nextAliases = body.aliases !== undefined
        ? normalizeStringList(body.aliases, 40, 120)
        : safeJsonParse(existing?.aliases_json || "[]", []);
      const nextHints = body.disambiguationHints !== undefined
        ? String(body.disambiguationHints ?? "").trim().slice(0, 1500)
        : String(existing?.disambiguation_hints ?? "");
      const nextAntiSignals = body.antiSignals !== undefined
        ? normalizeStringList(body.antiSignals, 30, 200)
        : safeJsonParse(existing?.anti_signals_json || "[]", []);

      const now = new Date().toISOString();
      await db.prepare(`
        INSERT INTO account_project_cards (
          user_id, project_id, organization_id, summary, active_goals_json,
          key_entities_json, domains_json, aliases_json, disambiguation_hints,
          anti_signals_json, revision, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?)
        ON CONFLICT(user_id, project_id) DO UPDATE SET
          organization_id = excluded.organization_id,
          summary = excluded.summary,
          active_goals_json = excluded.active_goals_json,
          key_entities_json = excluded.key_entities_json,
          domains_json = excluded.domains_json,
          aliases_json = excluded.aliases_json,
          disambiguation_hints = excluded.disambiguation_hints,
          anti_signals_json = excluded.anti_signals_json,
          revision = account_project_cards.revision + 1,
          updated_at = excluded.updated_at
      `).bind(
        resolvedOwner,
        resolvedProjectId,
        nextOrgId,
        nextSummary,
        JSON.stringify(nextGoals),
        JSON.stringify(nextEntities),
        JSON.stringify(nextDomains),
        JSON.stringify(nextAliases),
        nextHints,
        JSON.stringify(nextAntiSignals),
        now,
      ).run();

      const saved = await db.prepare(
        "SELECT * FROM account_project_cards WHERE user_id=? AND project_id=?"
      ).bind(resolvedOwner, resolvedProjectId).first();

      return accountJSON({
        ok: true,
        projectId: resolvedProjectId,
        ownerUserId: resolvedOwner,
        card: {
          projectId: saved.project_id,
          organizationId: saved.organization_id ?? null,
          summary: saved.summary ?? "",
          activeGoals: safeJsonParse(saved.active_goals_json || "[]", []),
          keyEntities: safeJsonParse(saved.key_entities_json || "[]", []),
          domains: safeJsonParse(saved.domains_json || "[]", []),
          aliases: safeJsonParse(saved.aliases_json || "[]", []),
          disambiguationHints: saved.disambiguation_hints ?? "",
          antiSignals: safeJsonParse(saved.anti_signals_json || "[]", []),
          revision: Number(saved.revision ?? 1),
          updatedAt: saved.updated_at,
        },
      }, 200);
    }
    return fail("method_not_allowed", 405);
  }

  if (action === "invitations" && (rest.length > 0 || request.method === "GET")) {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    return handleSentInvitations(request, env, userId, projectId, rest, url);
  }

  if (action === "invitations" && rest.length === 0) {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    try {
      if (env.ACCOUNT_PILOT_OWNER_USER_ID) {
        try { if (normalizedEmail(body.targetEmail).endsWith(".invalid")) return fail("invalid_target_email", 400); }
        catch { return fail("invalid_target_email", 400); }
      }
      if (body.ttlMs != null && (!Number.isFinite(Number(body.ttlMs)) || Number(body.ttlMs) <= 0)) return fail("invalid_invitation_ttl", 400);
      const created = await createInvitation(db, userId, {
        ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
        projectId,
        targetEmail: body.targetEmail,
        inboxSecret: env.ACCOUNT_AUTH_SECRET,
        role: body.role ?? "member",
        historicalScope: body.historicalScope ?? "from_join",
        historyCutoffAt: body.historyCutoffAt ?? null,
        explicitItemIds: Array.isArray(body.explicitItemIds) ? body.explicitItemIds : [],
        requiresApproval: Boolean(body.requiresApproval),
        ttlMs: Number.isFinite(Number(body.ttlMs)) ? Number(body.ttlMs) : undefined,
        pilotOwnerUserId: env.ACCOUNT_PILOT_OWNER_USER_ID ?? null,
        pilotOwnerEmail: env.ACCOUNT_PILOT_OWNER_EMAIL ?? null,
        inviterEmail: typeof body.inviterEmail === "string" ? body.inviterEmail : null,
      });
      // The token stays in the response: shipped clients decode it as required, and it is not a
      // bearer. The link is the same token in the form a person can open.
      const link = invitationUrl(env, created.token);
      return accountJSON({ ok: true, ...created, ...(link ? { url: link } : {}) }, 201);
    } catch (error) {
      if (error?.message === "project_not_found") return fail("project_not_found", 404);
      if (["insufficient_role", "insufficient_scope", "not_a_member", "membership_revoked", "membership_pending_approval", "guest_read_only"].includes(error?.message)) {
        return fail(error.message, 403);
      }
      if (["project_id_conflict", "invitation_no_longer_active", "pilot_seat_limit"].includes(error?.message)) return fail(error.message, 409);
      if (["invalid_target_email", "invalid_role", "invalid_historical_scope", "invalid_invitation_ttl", "invalid_inviter_email"].includes(error?.message)) {
        return fail(error.message, 400);
      }
      throw error;
    }
  }

  if (action === "memberships") {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (rest.length === 0) {
      if (request.method !== "GET") return fail("method_not_allowed", 405);
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const access = await resolveAuthorizedProjectCorpus(db, userId, { ownerUserId, projectId, capability: "read" });
      if (!access.allowed) return contextAccessFail(access.reason, access.status ?? accessErrorStatus(access.reason), projectId);

      const isAdmin = access.isAdmin;
      const { results } = await db.prepare(`
        SELECT member_user_id, member_email, role, status, historical_scope, history_cutoff_at, explicit_item_ids_json, revision, updated_at, revoked_at
        FROM imba_project_memberships
        WHERE user_id=? AND project_id=? ${isAdmin ? "" : "AND status='active'"}
        ORDER BY updated_at DESC
      `).bind(access.ownerUserId, projectId).all();

      const memberships = results.map(row => ({
        memberUserId: row.member_user_id,
        ...(isAdmin ? { memberEmail: row.member_email } : {}),
        role: row.role,
        status: row.status,
        historicalScope: row.historical_scope,
        historyCutoffAt: row.history_cutoff_at ?? null,
        explicitItemIds: parseExplicitItemIds(row.explicit_item_ids_json),
        revision: row.revision,
        updatedAt: row.updated_at,
        revokedAt: row.revoked_at,
      }));
      const canInvite = access.role === "owner" || (access.role === "admin" && access.historicalScope === "full_project");
      const pending = canInvite ? await pendingInvitationEmails(db, access.ownerUserId, projectId) : [];
      return accountJSON({ projectId, ownerUserId: access.ownerUserId, role: access.role, historicalScope: access.historicalScope, memberships, pendingInvitationEmails: pending }, 200);
    }

    const memberUserId = rest[0];
    if (!memberUserId) return fail("not_found", 404);

    if (rest.length === 2 && rest[1] === "approve") {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      let body = {};
      try { body = (await request.json()) || {}; } catch { body = {}; }
      const ownerUserId = typeof body?.ownerUserId === "string" && body.ownerUserId
        ? body.ownerUserId
        : (url.searchParams.get("ownerUserId") || null);
      const res = await approveMembership(db, userId, { ownerUserId, projectId, memberUserId });
      if (!res.ok) return fail(res.error, res.status ?? (res.error === "membership_not_found" ? 404 : 409));
      return accountJSON(res, 200);
    }

    if ((rest.length === 2 && rest[1] === "role" && request.method === "POST") ||
        (rest.length === 1 && request.method === "PATCH")) {
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const res = await changeMemberRole(db, userId, {
        ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
        projectId,
        memberUserId,
        role: body.role ?? null,
        historicalScope: body.historicalScope ?? null,
        historyCutoffAt: body.historyCutoffAt,
        explicitItemIds: body.explicitItemIds,
      });
      if (!res.ok) return fail(res.error, res.status ?? 400);
      return accountJSON(res, 200);
    }

    if ((rest.length === 2 && rest[1] === "revoke" && request.method === "POST") ||
        (rest.length === 1 && request.method === "DELETE")) {
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const res = await revokeMembership(db, userId, { ownerUserId, projectId, memberUserId, actorUserId: userId });
      if (!res.ok) return fail(res.error, res.status ?? 404);
      return accountJSON(res, 200);
    }

    return fail("not_found", 404);
  }

  if (action === "transfer-ownership" && rest.length === 0) {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const res = await transferProjectOwnership(db, userId, {
      ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
      projectId,
      newOwnerUserId: body.newOwnerUserId ?? body.targetUserId,
      previousOwnerRole: body.previousOwnerRole ?? "admin",
    });
    if (!res.ok) return fail(res.error, res.status ?? 400);
    return accountJSON(res, 200);
  }

  if (action === "leave" && rest.length === 0) {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    let body = {};
    try { body = (await request.json()) || {}; } catch { body = {}; }
    const ownerUserId = typeof body?.ownerUserId === "string" && body.ownerUserId
      ? body.ownerUserId
      : (url.searchParams.get("ownerUserId") || null);
    const res = await leaveProject(db, userId, { ownerUserId, projectId });
    if (!res.ok) return contextAccessFail(res.error, res.status ?? 400, projectId);
    return accountJSON(res, 200);
  }

  if (action === "offboard" && rest.length === 0) {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    let body = {};
    try { body = (await request.json()) || {}; } catch { body = {}; }
    const ownerUserId = typeof body?.ownerUserId === "string" && body.ownerUserId
      ? body.ownerUserId
      : (url.searchParams.get("ownerUserId") || null);
    const memberUserId = typeof body?.memberUserId === "string" && body.memberUserId
      ? body.memberUserId
      : userId;
    const res = await offboardMember(db, userId, { ownerUserId, projectId, memberUserId });
    if (!res.ok) return contextAccessFail(res.error, res.status ?? 400, projectId);
    return accountJSON(res, 200);
  }

  if (action === "auto-share" && rest.length === 0) {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method === "GET") {
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const res = await getProjectAutoShare(db, userId, { ownerUserId, projectId });
      if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId);
      return accountJSON(res, 200);
    }
    if (request.method === "PUT") {
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const res = await setProjectAutoShare(db, userId, {
        ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
        projectId,
        autoShareProjectMeetings: body.autoShareProjectMeetings,
        internalDomains: body.internalDomains,
      });
      if (!res.ok) return contextAccessFail(res.error, res.status ?? 400, projectId);
      return accountJSON(res, 200);
    }
    return fail("method_not_allowed", 405);
  }

  // ADR 0012 revision 4 — the meetings of a shared project.
  // GET    projects/:id/meetings/shared               what the caller may read there
  // GET    projects/:id/meetings/shared/:meetingId    one of them, with its transcript
  // PUT    projects/:id/meetings/:meetingId/share     the owner shares (or re-shares) a meeting
  // DELETE projects/:id/meetings/:meetingId/share     the owner withdraws it
  if (action === "meetings" && rest[0] === "shared" && rest.length <= 2) {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    if (!await sharedMeetingBudget(env, db, userId, "read", SHARED_MEETING_READS)) return fail("rate_limited", 429);
    const ownerUserId = url.searchParams.get("ownerUserId") || null;
    const res = rest.length === 1
      ? await listSharedMeetings(db, userId, { ownerUserId, projectId })
      : await readSharedMeeting(env, userId, { ownerUserId, projectId, meetingId: rest[1] });
    if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId);
    return accountJSON(res, 200);
  }
  if (action === "meetings" && rest.length === 2 && rest[1] === "share") {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "PUT" && request.method !== "DELETE") return fail("method_not_allowed", 405);
    if (!await sharedMeetingBudget(env, db, userId, "write", SHARED_MEETING_WRITES)) return fail("rate_limited", 429);
    let res;
    if (request.method === "DELETE") {
      res = await withdrawMeeting(db, userId, { projectId, meetingId: rest[0] });
    } else {
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      res = await shareMeeting(env, userId, {
        projectId, meetingId: rest[0], recordingId: parsed.body.recordingId, summaryMd: parsed.body.summaryMd,
      });
    }
    if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId);
    return accountJSON(res, 200);
  }

  if (action === "meetings" && rest.length === 2 && rest[1] === "visibility") {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    const meetingId = normalizeMeetingId(rest[0]);
    if (!meetingId) return fail("meeting_id_required", 400);
    if (request.method === "GET") {
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const res = await getMeetingVisibility(db, userId, { ownerUserId, projectId, meetingId });
      if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId);
      return accountJSON(res, 200);
    }
    if (request.method === "PUT") {
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const res = await setMeetingVisibility(db, userId, {
        ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
        projectId,
        meetingId,
        visibilityMode: body.visibilityMode,
        calendarSignal: body.calendarSignal && typeof body.calendarSignal === "object" ? body.calendarSignal : null,
        confirmedAttendees: body.confirmedAttendees,
      });
      if (!res.ok) return contextAccessFail(res.error, res.status ?? 400, projectId);
      return accountJSON(res, 200);
    }
    return fail("method_not_allowed", 405);
  }

  if (action === "context-items") {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (rest.length === 0) {
      if (request.method === "GET") {
        const ownerUserId = url.searchParams.get("ownerUserId") || null;
        const artifactKind = url.searchParams.get("artifactKind") || null;
        const includeOwnDrafts = url.searchParams.get("includeOwnDrafts") === "true";
        const res = await listContextItems(db, userId, {
          ownerUserId,
          projectId,
          artifactKind,
          includeOwnDrafts,
        });
        if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId);
        return accountJSON(res, 200);
      }
      if (request.method === "POST") {
        const parsed = await readJsonObject(request);
        if (!parsed.ok) return parsed.response;
        const body = parsed.body;
        const res = await createContextItem(db, userId, {
          ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
          projectId,
          id: typeof body.id === "string" && body.id.trim() ? body.id.trim() : undefined,
          artifactKind: body.artifactKind,
          claimStatus: body.claimStatus ?? null,
          title: body.title,
          bodyMd: body.bodyMd ?? "",
          supersedesItemId: body.supersedesItemId ?? null,
          addressesItemId: body.addressesItemId ?? null,
          sourceType: body.sourceType,
          sourceId: body.sourceId,
          sourceRef: body.sourceRef ?? "",
          repoFullName: body.repoFullName ?? "",
          excerptQuote: body.excerptQuote,
          untrustedEvidence: Boolean(body.untrustedEvidence),
          occurredAt: body.occurredAt ?? null,
          visibility: body.visibility ?? "project_shared",
        });
        if (!res.ok) return contextAccessFail(res.error, res.status ?? 400, projectId);
        return accountJSON(res, 201);
      }
      return fail("method_not_allowed", 405);
    }

    if (rest.length === 1) {
      const itemId = rest[0];
      if (request.method === "PATCH" || request.method === "PUT") {
        const parsed = await readJsonObject(request);
        if (!parsed.ok) return parsed.response;
        const body = parsed.body;
        const res = await updateContextItem(db, userId, {
          ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
          projectId,
          itemId,
          claimStatus: body.claimStatus,
          title: body.title,
          bodyMd: body.bodyMd,
          supersedesItemId: body.supersedesItemId,
          addressesItemId: body.addressesItemId,
          sourceType: body.sourceType,
          sourceId: body.sourceId,
          sourceRef: body.sourceRef,
          repoFullName: body.repoFullName,
          excerptQuote: body.excerptQuote,
          untrustedEvidence: body.untrustedEvidence,
          visibility: body.visibility,
          expectedRevision: body.expectedRevision,
        });
        if (!res.ok) return contextAccessFail(res.error, res.status ?? 400, projectId);
        return accountJSON(res, 200);
      }
      if (request.method === "DELETE") {
        const ownerUserId = url.searchParams.get("ownerUserId") || null;
        const res = await revokeContextItem(db, userId, { ownerUserId, projectId, itemId });
        if (!res.ok) return contextAccessFail(res.error, res.status ?? 400, projectId);
        return accountJSON(res, 200);
      }
      return fail("method_not_allowed", 405);
    }
    return fail("not_found", 404);
  }

  if (action === "adapters" && rest.length === 4 && rest[0] === "github" && rest[1] === "bindings" && rest[3] === "share-evidence") {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const registry = createAdapterRegistry({
      githubTransport: env?.IMBA_GITHUB_TRANSPORT ?? null,
      mailTransport: env?.IMBA_MAIL_TRANSPORT ?? null,
    });
    const res = await registry.github.shareEvidenceToProject(db, userId, {
      bindingId: rest[2],
      projectId,
      ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
      evidenceId: body.evidenceId ?? null,
      sourceRef: body.sourceRef ?? null,
      title: body.title ?? null,
      bodyMd: body.bodyMd ?? null,
      excerptQuote: body.excerptQuote ?? null,
      claimStatus: body.claimStatus ?? "implemented_verified",
      addressesItemId: body.addressesItemId ?? null,
      supersedesItemId: body.supersedesItemId ?? null,
      occurredAt: body.occurredAt ?? null,
    });
    if (!res.ok) return contextAccessFail(res.error, res.status ?? 400, projectId);
    return accountJSON(res, 201);
  }

  if (action === "audience-preview" && rest.length === 0) {
    if (!defaults.explicitPublication) return fail("publication_disabled", 403);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const ownerUserId = url.searchParams.get("ownerUserId") || null;
    const preview = await previewPublicationAudience(db, userId, projectId, { ownerUserId });
    if (!preview.ok) return contextAccessFail(preview.error, preview.status ?? 404, projectId);
    return accountJSON(preview, 200);
  }

  if (action === "publications") {
    if (!defaults.explicitPublication) return fail("publication_disabled", 403);
    if (rest.length === 0) {
      if (request.method === "GET") {
        const ownerUserId = url.searchParams.get("ownerUserId") || null;
        const res = await listPublishedMeetings(db, userId, { ownerUserId, projectId });
        if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId);
        return accountJSON(res, 200);
      }
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const ownerUserId = typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null;
      const access = await resolveAuthorizedProjectCorpus(db, userId, { ownerUserId, projectId, capability: "publish" });
      if (!access.allowed) return contextAccessFail(access.reason, access.status ?? accessErrorStatus(access.reason), projectId);

      const meetingId = normalizeMeetingId(body.meetingId);
      const revisionId = String(body.revisionId ?? "").trim();
      if (!meetingId || !revisionId) return fail("meeting_and_revision_required", 400);

      const res = await publishMeeting(db, access.ownerUserId, {
        projectId,
        meetingId,
        revisionId,
        transcriptText: body.transcriptText,
        summaryMd: body.summaryMd,
        audienceMemberIds: Array.isArray(body.audienceMemberIds) ? body.audienceMemberIds : [],
        mediaFields: body.mediaFields && typeof body.mediaFields === "object" ? body.mediaFields : null,
        publishedBy: userId,
        dedupe: body.dedupe === true,
      });
      if (!res.ok) return contextAccessFail(res.error, res.status ?? (res.error === "project_not_found" ? 404 : 400), projectId);
      return accountJSON(res, res.deduplicated ? 200 : 201);
    }

    if (rest.length === 1) {
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      if (request.method === "GET") {
        const res = await readPublishedMeeting(db, userId, { ownerUserId, projectId, publicationId: rest[0] });
        if (!res.ok) {
          const status = res.status ?? (["publication_not_found", "project_not_found"].includes(res.error) ? 404 : 403);
          return contextAccessFail(res.error, status, projectId);
        }
        return accountJSON(res, 200);
      }
      if (request.method === "DELETE") {
        const res = await revokePublication(db, userId, { ownerUserId, projectId, publicationId: rest[0] });
        if (!res.ok) return contextAccessFail(res.error, res.status ?? 404, projectId);
        return accountJSON(res, 200);
      }
      return fail("method_not_allowed", 405);
    }

    if (rest.length === 2 && rest[1] === "revoke") {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const ownerUserId = typeof parsed.body.ownerUserId === "string" && parsed.body.ownerUserId ? parsed.body.ownerUserId : null;
      const res = await revokePublication(db, userId, { ownerUserId, projectId, publicationId: rest[0] });
      if (!res.ok) return contextAccessFail(res.error, res.status ?? 404, projectId);
      return accountJSON(res, 200);
    }
    return fail("not_found", 404);
  }

  if (action === "evidence") {
    if (!defaults.sharedProjects) return fail("shared_projects_disabled", 403);
    if (rest.length === 0) {
      if (request.method !== "GET") return fail("method_not_allowed", 405);
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const bindingId = url.searchParams.get("bindingId") || null;
      const res = await listProjectEvidence(db, userId, { ownerUserId, projectId, bindingId });
      if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId);
      return accountJSON(res, 200);
    }
    if (rest.length === 1 && request.method === "DELETE") {
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const res = await revokeEvidenceItem(db, userId, { ownerUserId, projectId, evidenceId: rest[0] });
      if (!res.ok) return contextAccessFail(res.error, res.status ?? 404, projectId);
      return accountJSON(res, 200);
    }
    if (rest.length === 2 && rest[1] === "revoke" && request.method === "POST") {
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const ownerUserId = typeof parsed.body.ownerUserId === "string" && parsed.body.ownerUserId ? parsed.body.ownerUserId : null;
      const res = await revokeEvidenceItem(db, userId, { ownerUserId, projectId, evidenceId: rest[0] });
      if (!res.ok) return contextAccessFail(res.error, res.status ?? 404, projectId);
      return accountJSON(res, 200);
    }
    return fail("not_found", 404);
  }

  if (action === "revisions" && rest.length === 0) {
    if (!defaults.plannerReview) return fail("planner_disabled", 403);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const ownerUserId = url.searchParams.get("ownerUserId") || null;
    const sessionId = url.searchParams.get("sessionId") || null;
    const res = await listContextRevisions(db, userId, { ownerUserId, projectId, sessionId });
    if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId);
    return accountJSON(res, 200);
  }

  if (action === "export" && rest.length === 0) {
    if (!defaults.explicitPublication) return fail("publication_disabled", 403);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const ownerUserId = url.searchParams.get("ownerUserId") || null;
    const includeTranscripts = url.searchParams.get("includeTranscripts") === "true";
    const res = await exportContextMarkdown(db, userId, { ownerUserId, projectId, includeTranscripts });
    if (!res.ok) return contextAccessFail(res.error, res.status ?? (res.error === "project_not_found" ? 404 : 403), projectId);
    return accountJSON(res, 200);
  }

  if (action === "private-ai" && rest.length === 0) {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const targetOwnerUserId = url.searchParams.get("ownerUserId") || userId;
    const res = await queryPrivateAIContext(db, userId, { targetOwnerUserId, projectId });
    if (!res.ok) return fail(res.error, 403);
    return accountJSON(res, 200);
  }

  if (action === "whatsapp-findings" && rest.length === 0) {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const gate = whatsappPilotStatus(env);
    if (!gate.enabled) return accountJSON({ ok: false, ...gate }, 403);
    const ownerUserId = url.searchParams.get("ownerUserId") || null;
    const access = await resolveAuthorizedProjectCorpus(db, userId, { ownerUserId, projectId, capability: "read" });
    if (!access.allowed) return contextAccessFail(access.reason, access.status ?? accessErrorStatus(access.reason), projectId);
    const markdown = await renderWhatsAppFindingsMarkdown(db, access.ownerUserId, projectId, { authz: access });
    return accountJSON({ ok: true, projectId, markdown }, 200);
  }

  return fail("not_found", 404);
}

async function handleSyncRoutes(request, env, userId, scopeId, action, rest, url) {
  if (env?.IMBA_SYNC_ENABLED === "off") return fail("sync_disabled", 403);
  if (!scopeId || rest.length > 0) return fail("not_found", 404);
  const db = env.ACCOUNT_DB;

  if (action === "outbox") {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const ownerUserId = url.searchParams.get("ownerUserId") || null;
    const rawSince = url.searchParams.get("since") ?? url.searchParams.get("sinceRevision") ?? "0";
    const sinceRevision = Number(rawSince);
    if (!Number.isSafeInteger(sinceRevision) || sinceRevision < 0) return fail("invalid_since_revision", 400);
    const rawLimit = url.searchParams.get("limit");
    const limit = rawLimit !== null ? Number(rawLimit) : null;
    if (limit !== null && (!Number.isSafeInteger(limit) || limit < 1)) return fail("invalid_limit", 400);

    const delta = await pullOutboxSince(db, userId, scopeId, sinceRevision, { ownerUserId, limit });
    if (!delta.ok) {
      if (delta.error === "membership_pending_approval") {
        return accountJSON({ error: delta.error, purgeCaches: true, projectId: scopeId }, 403);
      }
      return contextAccessFail(delta.error, delta.status ?? accessErrorStatus(delta.error), scopeId);
    }
    return accountJSON(delta, 200);
  }

  if (action === "ack") {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const ownerUserId = typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null;
    const upToRevision = Number(body.upToRevision ?? body.revision);
    const res = await ackOutboxUpTo(db, userId, scopeId, { ownerUserId, upToRevision });
    if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), scopeId);
    return accountJSON(res, 200);
  }

  if (action === "mutations") {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const ownerUserId = typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null;
    const access = await resolveAuthorizedProjectCorpus(db, userId, { ownerUserId, projectId: scopeId, capability: "write" });
    if (!access.allowed) return contextAccessFail(access.reason, access.status ?? accessErrorStatus(access.reason), scopeId);

    const idempotencyKey = String(body.idempotencyKey ?? "").trim();
    const eventType = String(body.eventType ?? "").trim();
    if (!idempotencyKey || !eventType) return fail("idempotency_key_and_event_type_required", 400);
    const revision = Number.isSafeInteger(body.revision) && body.revision > 0 ? body.revision : null;

    const outcome = await applyVersionedMutation(db, access.ownerUserId, {
      scopeId,
      idempotencyKey,
      eventType,
      payload: body.payload ?? {},
      revision,
      entityType: body.entityType ? String(body.entityType) : null,
      entityId: body.entityId ? String(body.entityId) : null,
      actorUserId: userId,
    });
    if (!outcome.applied) return accountJSON(outcome, outcome.status ?? 409);
    return accountJSON(outcome, 200);
  }

  if (action === "tombstones") {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const ownerUserId = typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null;
    const access = await resolveAuthorizedProjectCorpus(db, userId, { ownerUserId, projectId: scopeId, capability: "write" });
    if (!access.allowed) return contextAccessFail(access.reason, access.status ?? accessErrorStatus(access.reason), scopeId);

    const entityType = String(body.entityType ?? "").trim();
    const entityId = String(body.entityId ?? "").trim();
    if (!entityType || !entityId) return fail("entity_type_and_id_required", 400);
    // Membership tombstones decide who may read a project. Only the admin-gated membership routes
    // may write them; a generic sync client must never be able to revoke someone (or the owner).
    if (entityType === "membership") return fail("membership_tombstone_forbidden", 403);
    const revision = Number.isSafeInteger(body.revision) && body.revision > 0 ? body.revision : 1;

    const result = await recordTombstone(db, access.ownerUserId, {
      scopeId,
      entityType,
      entityId,
      deletedBy: userId,
      actorUserId: userId,
      revision,
    });
    return accountJSON(result, 200);
  }

  return fail("not_found", 404);
}

async function plannerProjectAccess(db, userId, projectId, body, capability) {
  const ownerUserId = typeof body.ownerUserId === "string" && body.ownerUserId.trim() ? body.ownerUserId.trim() : null;
  const access = await resolveAuthorizedProjectCorpus(db, userId, { ownerUserId, projectId, capability });
  if (access.allowed) return { ok: true, ownerUserId: access.ownerUserId };
  return { ok: false, response: contextAccessFail(access.reason, access.status ?? accessErrorStatus(access.reason), projectId) };
}

async function handlePlannerRoutes(request, env, userId, target, action, rest) {
  if (env?.IMBA_PLANNER_ENABLED === "off") return fail("planner_disabled", 403);
  const db = env.ACCOUNT_DB;

  if (target === "draft" && action === undefined && rest.length === 0) {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const sessionId = String(body.sessionId ?? "").trim();
    if (!sessionId) return fail("session_id_required", 400);
    const projectId = body.projectId == null ? null : String(body.projectId).trim();
    let revisionOwnerUserId = userId;
    if (projectId) {
      const auth = await plannerProjectAccess(db, userId, projectId, body, body.saveRevision === true ? "write" : "read");
      if (!auth.ok) return auth.response;
      revisionOwnerUserId = auth.ownerUserId;
    }

    const draft = await buildPlannerDraft({
      sessionId,
      transcriptSegments: Array.isArray(body.transcriptSegments) ? body.transcriptSegments : [],
      rawCandidates: body.rawCandidates && typeof body.rawCandidates === "object" ? body.rawCandidates : {},
      speakerBindings: Array.isArray(body.speakerBindings) ? body.speakerBindings : [],
      authorizedAudioRef: body.authorizedAudioRef && typeof body.authorizedAudioRef === "object" ? body.authorizedAudioRef : null,
      geminiDecisionsAdapter: env?.IMBA_GEMINI_DECISIONS_ADAPTER ?? createGeminiDecisionsAdapter(env),
      env,
    });

    if (body.saveRevision === true) {
      const savedRevision = await saveAndReviewContextRevision(db, revisionOwnerUserId, {
        projectId: projectId || null,
        sessionId,
        transcriptRev: Number.isSafeInteger(body.transcriptRev) && body.transcriptRev > 0 ? body.transcriptRev : 1,
        summaryMd: String(body.summaryMd ?? ""),
        planner: draft,
        decisionsAudit: draft.geminiDecisions,
      });
      return accountJSON({ ...draft, savedRevision }, 200);
    }
    return accountJSON(draft, 200);
  }

  if (target === "revisions") {
    if (action === undefined && rest.length === 0) {
      if (request.method === "GET") {
        const url = new URL(request.url);
        const projectId = url.searchParams.get("projectId") || null;
        const ownerUserId = url.searchParams.get("ownerUserId") || null;
        const sessionId = url.searchParams.get("sessionId") || null;
        const res = await listContextRevisions(db, userId, { ownerUserId, projectId, sessionId });
        if (!res.ok) return contextAccessFail(res.error, res.status ?? accessErrorStatus(res.error), projectId || "");
        return accountJSON(res, 200);
      }
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const sessionId = String(body.sessionId ?? "").trim();
      if (!sessionId) return fail("session_id_required", 400);
      const projectId = body.projectId == null ? null : String(body.projectId).trim();
      let revisionOwnerUserId = userId;
      if (projectId) {
        const auth = await plannerProjectAccess(db, userId, projectId, body, "write");
        if (!auth.ok) return auth.response;
        revisionOwnerUserId = auth.ownerUserId;
      }

      const saved = await saveAndReviewContextRevision(db, revisionOwnerUserId, {
        projectId: projectId || null,
        sessionId,
        transcriptRev: Number.isSafeInteger(body.transcriptRev) && body.transcriptRev > 0 ? body.transcriptRev : 1,
        stage: typeof body.stage === "string" && ["captured", "transcribed", "synthesizing", "md_pending", "draft"].includes(body.stage)
          ? body.stage : "draft",
        modelVersion: String(body.modelVersion ?? "mistral-small-latest"),
        promptVersion: String(body.promptVersion ?? "v1"),
        summaryMd: String(body.summaryMd ?? ""),
        planner: body.planner ?? {},
        decisionsAudit: body.decisionsAudit ?? {},
        dedupe: body.dedupe === true,
      });
      return accountJSON(saved, saved.deduplicated ? 200 : 201);
    }

    if (action && rest.length === 0) {
      if (request.method === "DELETE") {
        const url = new URL(request.url);
        const ownerUserId = url.searchParams.get("ownerUserId") || null;
        const res = await revokeContextRevision(db, userId, action, { ownerUserId });
        if (!res.ok) return contextAccessFail(res.error, res.status ?? 404, "");
        return accountJSON(res, 200);
      }
      if (request.method !== "GET") return fail("method_not_allowed", 405);
      const url = new URL(request.url);
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const got = await getContextRevision(db, userId, action, { ownerUserId });
      if (!got.ok) return contextAccessFail(got.error, got.status ?? 404, "");
      return accountJSON(got.revision, 200);
    }

    if (action && rest.length === 1 && rest[0] === "reject") {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const expectedRevision = Number.isSafeInteger(parsed.body.expectedRevision) ? parsed.body.expectedRevision : null;
      const ownerUserId = typeof parsed.body.ownerUserId === "string" && parsed.body.ownerUserId ? parsed.body.ownerUserId : null;
      const outcome = await rejectContextRevision(db, userId, action, { ownerUserId, expectedRevision });
      if (!outcome.ok) return fail(outcome.error, outcome.status ?? 404);
      return accountJSON(outcome, 200);
    }

    if (action && rest.length === 1 && rest[0] === "revoke") {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const ownerUserId = typeof parsed.body.ownerUserId === "string" && parsed.body.ownerUserId ? parsed.body.ownerUserId : null;
      const outcome = await revokeContextRevision(db, userId, action, { ownerUserId });
      if (!outcome.ok) return contextAccessFail(outcome.error, outcome.status ?? 404, "");
      return accountJSON(outcome, 200);
    }

    if (action && rest.length === 1 && rest[0] === "approve") {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const expectedRevision = Number.isSafeInteger(parsed.body.expectedRevision) ? parsed.body.expectedRevision : null;
      const ownerUserId = typeof parsed.body.ownerUserId === "string" && parsed.body.ownerUserId ? parsed.body.ownerUserId : null;
      const outcome = await approveContextRevision(db, userId, action, {
        ownerUserId,
        approvedSummaryMd: parsed.body.approvedSummaryMd ?? null,
        expectedRevision,
      });
      if (!outcome.ok) return fail(outcome.error, outcome.status ?? (outcome.error === "revision_not_found" ? 404 : 400));

      const revOwner = outcome.ownerUserId || userId;
      const revRow = await db.prepare(
        "SELECT project_id, session_id, summary_md FROM imba_context_revisions WHERE user_id=? AND id=?"
      ).bind(revOwner, action).first();
      let autoPublication = null;
      if (revRow?.project_id) {
        const normalizedSessionId = normalizeMeetingId(revRow.session_id);
        let transcriptText = String(parsed.body.transcriptText ?? "").trim();
        if (!transcriptText && normalizedSessionId) {
          const rec = await db.prepare(
            "SELECT transcript FROM account_recordings WHERE user_id=? AND LOWER(meeting_id)=? AND transcript IS NOT NULL LIMIT 1"
          ).bind(revOwner, normalizedSessionId).first();
          const imp = rec ? null : await db.prepare(
            "SELECT transcript FROM account_transcript_imports WHERE user_id=? AND LOWER(meeting_id)=? AND transcript IS NOT NULL LIMIT 1"
          ).bind(revOwner, normalizedSessionId).first();
          transcriptText = String(rec?.transcript ?? imp?.transcript ?? "").trim();
        }
        if (transcriptText && legacyAutoPublish(env)) {
          const multiProject = normalizedSessionId
            ? await db.prepare(
              "SELECT COUNT(DISTINCT project_id) AS n FROM meeting_topic_segments WHERE user_id=? AND LOWER(meeting_id)=? AND project_id IS NOT NULL AND segment_kind='project_topic'"
            ).bind(revOwner, normalizedSessionId).first().catch(() => null)
            : null;
          if (!multiProject || Number(multiProject.n) <= 1) {
            autoPublication = await autoPublishProjectMeetingIfEnabled(db, userId, {
              ownerUserId: revOwner,
              projectId: revRow.project_id,
              meetingId: normalizedSessionId,
              revisionId: action,
              transcriptText,
              summaryMd: revRow.summary_md,
              mediaFields: parsed.body.mediaFields && typeof parsed.body.mediaFields === "object" ? parsed.body.mediaFields : null,
            });
          }
        }
      }
      return accountJSON(autoPublication ? { ...outcome, autoPublication } : outcome, 200);
    }
  }

  return fail("not_found", 404);
}

async function handleAdapterRoutes(request, env, userId, target, action, rest) {
  const db = env.ACCOUNT_DB;
  const registry = createAdapterRegistry({
    githubTransport: env?.IMBA_GITHUB_TRANSPORT ?? null,
    mailTransport: env?.IMBA_MAIL_TRANSPORT ?? null,
  });

  if (target === "capabilities" && action === undefined && rest.length === 0) {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    return accountJSON({
      capabilities: ADAPTER_CAPABILITIES,
      liveMailOAuthEnabled: env?.IMBA_LIVE_MAIL_OAUTH_ENABLED === "on",
    }, 200);
  }

  if (target === "bindings" && action === undefined && rest.length === 0) {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const url = new URL(request.url);
    const projectId = url.searchParams.get("projectId") || null;
    const adapter = url.searchParams.get("adapter") || null;
    return accountJSON(await listSourceBindings(db, userId, { projectId, adapter }), 200);
  }

  if (target === "github") {
    if (action === "discover" && rest.length === 0) {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      return accountJSON({
        candidates: registry.github.discover(Array.isArray(parsed.body.candidates) ? parsed.body.candidates : []),
      }, 200);
    }

    if (action === "authorize" && rest.length === 0) {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const projectId = String(body.projectId ?? "").trim();
      if (!projectId) return fail("project_id_required", 400);

      try {
        const binding = await registry.github.authorize(db, userId, {
          ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
          projectId,
          repoFullName: body.repoFullName,
          credentialRef: body.credentialRef ?? null,
        });
        return accountJSON({ ok: true, binding }, 201);
      } catch (error) {
        if (error?.message === "project_not_found") return fail("project_not_found", 404);
        if (["not_a_member", "membership_revoked", "membership_pending_approval", "guest_read_only", "insufficient_role"].includes(error?.message)) {
          return contextAccessFail(error.message, error.status ?? 403, projectId);
        }
        if (["invalid_repo_full_name", "raw_secret_not_allowed_in_source_binding"].includes(error?.message)) {
          return fail(error.message, 400);
        }
        throw error;
      }
    }

    if (action === "bindings" && rest.length >= 1) {
      const bindingId = rest[0];
      if (rest.length === 1 && request.method === "GET") {
        const res = await registry.github.status(db, userId, bindingId);
        return res.ok ? accountJSON(res, 200) : fail(res.error, res.status ?? 404);
      }
      if (rest.length === 2 && rest[1] === "credential-ref" && request.method === "GET") {
        const res = await registry.github.getCredentialRef(db, userId, bindingId);
        return res.ok ? accountJSON(res, 200) : fail(res.error, res.status ?? 404);
      }
      if (rest.length === 2 && rest[1] === "pull" && request.method === "POST") {
        const parsed = await readJsonObject(request);
        if (!parsed.ok) return parsed.response;
        const limit = Number.isSafeInteger(parsed.body.limit) && parsed.body.limit > 0 ? Math.min(parsed.body.limit, 200) : 50;
        const res = await registry.github.pull(db, userId, { bindingId, limit });
        if (res.ok) return accountJSON(res, 200);
        if (res.status === 429) {
          return new Response(JSON.stringify(res), {
            status: 429,
            headers: {
              "content-type": "application/json",
              "retry-after": String(res.retryAfterSeconds ?? 60),
            },
          });
        }
        const statusByError = {
          binding_not_found: 404,
          binding_revoked: 403,
          membership_revoked: 403,
          guest_read_only: 403,
          project_not_found: 404,
          project_scope_required: 400,
          session_expired: 401,
          github_transport_unconfigured: 503,
        };
        return accountJSON(res, res.status ?? statusByError[res.error] ?? 400);
      }
      if (rest.length === 2 && rest[1] === "revoke" && request.method === "POST") {
        const res = await registry.github.revoke(db, userId, bindingId);
        return res.ok ? accountJSON(res, 200) : fail(res.error, res.status ?? 404);
      }
    }
    return fail("not_found", 404);
  }

  if (target === "mail") {
    if (action === "discover" && rest.length === 0) {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const res = registry.mail.discover(Array.isArray(parsed.body.candidates) ? parsed.body.candidates : [], {
        env,
        isFixture: false,
      });
      if (!res.ok) return accountJSON(res, res.status === "consent_required" ? 403 : 400);
      return accountJSON(res, 200);
    }

    if (action === "authorize" && rest.length === 0) {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;

      // Never allow HTTP clients to pass isFixture:true to bypass tenant OAuth consent gating.
      if (env?.IMBA_LIVE_MAIL_OAUTH_ENABLED !== "on") {
        return accountJSON({
          ok: false,
          status: "consent_required",
          error: "live_mail_oauth_tenant_consent_gate_closed",
        }, 403);
      }

      const projectId = String(body.projectId ?? "").trim();
      if (!projectId) return fail("project_id_required", 400);
      const owned = await db.prepare("SELECT id FROM account_projects WHERE user_id=? AND id=?").bind(userId, projectId).first();
      if (!owned) return fail("project_not_found", 404);

      try {
        const res = await registry.mail.authorize(db, userId, {
          provider: body.provider ?? "gmail",
          projectId,
          accountEmail: body.accountEmail,
          selectedThreadIds: body.selectedThreadIds,
          credentialRef: body.credentialRef ?? null,
          env,
          isFixture: false,
        });
        if (!res.ok) return accountJSON(res, res.status === "consent_required" ? 403 : (res.status ?? 400));
        return accountJSON(res, 201);
      } catch (error) {
        if (["unsupported_mail_provider", "raw_secret_not_allowed_in_source_binding"].includes(error?.message)) {
          return fail(error.message, 400);
        }
        throw error;
      }
    }

    if (action === "bindings" && rest.length === 1 && request.method === "GET") {
      const res = await registry.mail.status(db, userId, rest[0]);
      return res.ok ? accountJSON(res, 200) : fail(res.error, res.status ?? 404);
    }

    if (action === "bindings" && rest.length === 2) {
      const [bindingId, op] = rest;
      if (op === "pull" && request.method === "POST") {
        const res = await registry.mail.pull(db, userId, { bindingId, env, isFixture: false });
        if (res.ok) return accountJSON(res, 200);
        if (res.status === 429) {
          return new Response(JSON.stringify(res), {
            status: 429,
            headers: {
              "content-type": "application/json",
              "retry-after": String(res.retryAfterSeconds ?? 60),
            },
          });
        }
        if (res.status === "consent_required" || res.error === "binding_revoked") return accountJSON(res, 403);
        if (res.error === "binding_not_found") return accountJSON(res, 404);
        if (res.error === "mail_transport_unconfigured") return accountJSON(res, 503);
        if (Number.isInteger(res.status)) return accountJSON(res, res.status);
        return accountJSON(res, 400);
      }
      if (op === "revoke" && request.method === "POST") {
        const res = await registry.mail.revoke(db, userId, bindingId);
        return res.ok ? accountJSON(res, 200) : fail(res.error, 404);
      }
    }
    return fail("not_found", 404);
  }

  return fail("not_found", 404);
}

async function handleWhatsAppRoutes(request, env, userId, target, action, rest) {
  if (rest.length > 0 || action !== undefined) return fail("not_found", 404);

  if (target === "status") {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    return accountJSON(whatsappPilotStatus(env), 200);
  }

  if (target === "sync") {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const gate = whatsappPilotStatus(env);
    if (!gate.enabled) {
      return accountJSON({ ok: false, status: gate.status, gap: gate.gap, persistedFindings: 0 }, 403);
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const projectId = String(body.projectId ?? "").trim();
    if (!projectId) return fail("project_id_required", 400);
    const owned = await env.ACCOUNT_DB.prepare("SELECT id FROM account_projects WHERE user_id=? AND id=?").bind(userId, projectId).first();
    if (!owned) return fail("project_not_found", 404);

    const res = await syncLinkedWhatsAppChat(env.ACCOUNT_DB, userId, {
      env,
      bindingId: body.bindingId ?? null,
      projectId,
      linkedChatId: body.linkedChatId,
      requestedChatId: body.requestedChatId,
      observedWindow: body.observedWindow,
      messages: Array.isArray(body.messages) ? body.messages : [],
      sessionState: typeof body.sessionState === "string" ? body.sessionState : "active",
    });
    if (!res.ok) return accountJSON(res, res.status === "disabled" ? 403 : 400);
    return accountJSON(res, 200);
  }

  return fail("not_found", 404);
}

async function handleOrganizationRoutes(request, db, userId, target, action, rest) {
  if (action !== undefined || rest.length > 0) return fail("not_found", 404);
  const normalizeOrgKind = raw => {
    if (raw === "company" || raw === "client" || raw === "personal") return raw;
    if (raw === "internal") return "company";
    return "company";
  };
  const serializeOrg = row => ({
    id: row.id,
    name: row.name,
    kind: row.kind ?? "client",
    notes: row.notes ?? "",
    archived: Boolean(row.archived),
    revision: Number(row.revision ?? 1),
    updatedAt: row.updated_at,
  });

  if (target === undefined) {
    if (request.method === "GET") {
      const { results } = await db.prepare(
        "SELECT * FROM account_organizations WHERE user_id=? AND archived=0 ORDER BY LOWER(name) ASC, id ASC"
      ).bind(userId).all();
      return accountJSON({ ok: true, organizations: (results ?? []).map(serializeOrg) }, 200);
    }
    if (request.method === "POST") {
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const name = String(body.name ?? "").trim().slice(0, 160);
      if (!name) return fail("organization_name_required", 400);
      const id = String(body.id ?? randomUUID()).trim().slice(0, 80);
      const kind = normalizeOrgKind(body.kind);
      const notes = String(body.notes ?? "").trim().slice(0, 2000);
      const archived = body.archived ? 1 : 0;
      const now = new Date().toISOString();
      await db.prepare(`
        INSERT INTO account_organizations (user_id, id, name, kind, notes, archived, revision, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, 1, ?)
        ON CONFLICT(user_id, id) DO UPDATE SET
          name = excluded.name,
          kind = excluded.kind,
          notes = excluded.notes,
          archived = excluded.archived,
          revision = account_organizations.revision + 1,
          updated_at = excluded.updated_at
      `).bind(userId, id, name, kind, notes, archived, now).run();
      const saved = await db.prepare("SELECT * FROM account_organizations WHERE user_id=? AND id=?").bind(userId, id).first();
      return accountJSON({ ok: true, organization: serializeOrg(saved) }, 201);
    }
    return fail("method_not_allowed", 405);
  }

  const orgId = String(target).trim();
  const existing = await db.prepare("SELECT * FROM account_organizations WHERE user_id=? AND id=?").bind(userId, orgId).first();
  if (!existing) return fail("organization_not_found", 404);

  if (request.method === "GET") {
    return accountJSON({ ok: true, organization: serializeOrg(existing) }, 200);
  }
  if (request.method === "PUT" || request.method === "PATCH") {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const name = body.name !== undefined ? String(body.name ?? "").trim().slice(0, 160) : existing.name;
    if (!name) return fail("organization_name_required", 400);
    const kind = body.kind !== undefined ? normalizeOrgKind(body.kind) : existing.kind;
    const notes = body.notes !== undefined ? String(body.notes ?? "").trim().slice(0, 2000) : existing.notes;
    const archived = body.archived !== undefined ? (body.archived ? 1 : 0) : existing.archived;
    const now = new Date().toISOString();
    await db.prepare(
      "UPDATE account_organizations SET name=?, kind=?, notes=?, archived=?, revision=revision+1, updated_at=? WHERE user_id=? AND id=?"
    ).bind(name, kind, notes, archived, now, userId, orgId).run();
    const updated = await db.prepare("SELECT * FROM account_organizations WHERE user_id=? AND id=?").bind(userId, orgId).first();
    return accountJSON({ ok: true, organization: serializeOrg(updated) }, 200);
  }
  if (request.method === "DELETE") {
    await db.batch([
      db.prepare("UPDATE account_project_cards SET organization_id=NULL WHERE user_id=? AND organization_id=?").bind(userId, orgId),
      db.prepare("DELETE FROM account_organizations WHERE user_id=? AND id=?").bind(userId, orgId),
    ]);
    return accountJSON({ ok: true, deleted: true, id: orgId }, 200);
  }
  return fail("method_not_allowed", 405);
}

async function handlePeopleRoutes(request, db, userId, target, action, rest, url) {
  const serializePerson = (row, roles = []) => ({
    id: row.id,
    name: row.name,
    aliases: safeJsonParse(row.aliases_json || "[]", []),
    emails: safeJsonParse(row.emails_json || "[]", []),
    archived: Boolean(row.archived),
    notes: row.notes ?? "",
    revision: Number(row.revision ?? 1),
    projectRoles: roles.map(r => ({ projectId: r.project_id, role: r.role, updatedAt: r.updated_at })),
    updatedAt: row.updated_at,
  });

  const loadRolesMap = async () => {
    const { results: roles } = await db.prepare(
      "SELECT person_id, project_id, role, updated_at FROM account_person_project_roles WHERE user_id=?"
    ).bind(userId).all();
    const map = new Map();
    for (const r of roles ?? []) {
      if (!map.has(r.person_id)) map.set(r.person_id, []);
      map.get(r.person_id).push(r);
    }
    return map;
  };

  if (target === "sync" && action === undefined && rest.length === 0) {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const entries = Array.isArray(parsed.body.people) ? parsed.body.people : null;
    if (!entries) return fail("people_array_required", 400);
    const replaceMissing = parsed.body.replaceMissing === true;
    if (replaceMissing && entries.length === 0) {
      return fail("empty_people_sync_replace_forbidden", 400);
    }
    const now = new Date().toISOString();
    const stmts = [];
    const syncedIds = [];

    for (const item of entries.slice(0, 250)) {
      if (!item || typeof item !== "object") continue;
      const name = String(item.name ?? "").trim().slice(0, 160);
      if (!name) continue;
      const id = String(item.id ?? randomUUID()).trim().slice(0, 80);
      syncedIds.push(id);
      const aliases = normalizeStringList(item.aliases, 40, 120);
      const emails = normalizeStringList(item.emails, 20, 160).map(e => e.toLowerCase());
      const archived = item.archived ? 1 : 0;
      const notes = String(item.notes ?? "").trim().slice(0, 2000);
      stmts.push(
        db.prepare(`
          INSERT INTO account_people (user_id, id, name, aliases_json, emails_json, notes, archived, revision, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?)
          ON CONFLICT(user_id, id) DO UPDATE SET
            name = excluded.name,
            aliases_json = excluded.aliases_json,
            emails_json = excluded.emails_json,
            notes = excluded.notes,
            archived = excluded.archived,
            revision = account_people.revision + 1,
            updated_at = excluded.updated_at
        `).bind(userId, id, name, JSON.stringify(aliases), JSON.stringify(emails), notes, archived, now)
      );
      if (Array.isArray(item.projectRoles)) {
        stmts.push(
          db.prepare("DELETE FROM account_person_project_roles WHERE user_id=? AND person_id=?").bind(userId, id)
        );
        for (const rr of item.projectRoles.slice(0, 50)) {
          const pid = String(rr?.projectId ?? "").trim();
          const role = String(rr?.role ?? "").trim().slice(0, 120);
          if (!pid || !role) continue;
          stmts.push(
            db.prepare(`
              INSERT INTO account_person_project_roles (user_id, person_id, project_id, role, updated_at)
              SELECT ?, ?, p.id, ?, ? FROM account_projects p WHERE p.user_id=? AND p.id=?
              ON CONFLICT(user_id, person_id, project_id) DO UPDATE SET
                role = excluded.role, updated_at = excluded.updated_at
            `).bind(userId, id, role, now, userId, pid)
          );
        }
      }
    }
    if (replaceMissing) {
      const syncedIdSet = new Set(syncedIds);
      const { results: activePeopleRows = [] } = await db.prepare(
        "SELECT id FROM account_people WHERE user_id=? AND archived=0"
      ).bind(userId).all();
      const toArchive = activePeopleRows
        .map(r => r.id)
        .filter(id => !syncedIdSet.has(id));
      for (let i = 0; i < toArchive.length; i += 90) {
        const chunk = toArchive.slice(i, i + 90);
        const placeholders = chunk.map(() => "?").join(", ");
        stmts.push(
          db.prepare(
            `UPDATE account_people SET archived=1, updated_at=? WHERE user_id=? AND id IN (${placeholders})`
          ).bind(now, userId, ...chunk)
        );
      }
    }
    if (stmts.length > 0) await db.batch(stmts);
    const { results: rows } = await db.prepare(
      "SELECT * FROM account_people WHERE user_id=? AND archived=0 ORDER BY LOWER(name) ASC, id ASC"
    ).bind(userId).all();
    const rolesMap = await loadRolesMap();
    return accountJSON({
      ok: true,
      syncedCount: syncedIds.length,
      people: (rows ?? []).map(p => serializePerson(p, rolesMap.get(p.id) || [])),
    }, 200);
  }

  if (target === undefined) {
    if (request.method === "GET") {
      const includeArchived = url.searchParams.get("includeArchived") === "true";
      const { results: rows } = await db.prepare(
        `SELECT * FROM account_people WHERE user_id=? ${includeArchived ? "" : "AND archived=0"} ORDER BY LOWER(name) ASC, id ASC`
      ).bind(userId).all();
      const rolesMap = await loadRolesMap();
      return accountJSON({
        ok: true,
        people: (rows ?? []).map(p => serializePerson(p, rolesMap.get(p.id) || [])),
      }, 200);
    }
    if (request.method === "POST") {
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const name = String(body.name ?? "").trim().slice(0, 160);
      if (!name) return fail("person_name_required", 400);
      const id = String(body.id ?? randomUUID()).trim().slice(0, 80);
      const aliases = normalizeStringList(body.aliases, 40, 120);
      const emails = normalizeStringList(body.emails, 20, 160).map(e => e.toLowerCase());
      const archived = body.archived ? 1 : 0;
      const notes = String(body.notes ?? "").trim().slice(0, 2000);
      const now = new Date().toISOString();
      const stmts = [
        db.prepare(`
          INSERT INTO account_people (user_id, id, name, aliases_json, emails_json, notes, archived, revision, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?)
          ON CONFLICT(user_id, id) DO UPDATE SET
            name = excluded.name,
            aliases_json = excluded.aliases_json,
            emails_json = excluded.emails_json,
            notes = excluded.notes,
            archived = excluded.archived,
            revision = account_people.revision + 1,
            updated_at = excluded.updated_at
        `).bind(userId, id, name, JSON.stringify(aliases), JSON.stringify(emails), notes, archived, now),
      ];
      if (Array.isArray(body.projectRoles)) {
        stmts.push(
          db.prepare("DELETE FROM account_person_project_roles WHERE user_id=? AND person_id=?").bind(userId, id)
        );
        for (const rr of body.projectRoles.slice(0, 50)) {
          const pid = String(rr?.projectId ?? "").trim();
          const role = String(rr?.role ?? "").trim().slice(0, 120);
          if (!pid || !role) continue;
          stmts.push(
            db.prepare(`
              INSERT INTO account_person_project_roles (user_id, person_id, project_id, role, updated_at)
              SELECT ?, ?, p.id, ?, ? FROM account_projects p WHERE p.user_id=? AND p.id=?
              ON CONFLICT(user_id, person_id, project_id) DO UPDATE SET
                role = excluded.role, updated_at = excluded.updated_at
            `).bind(userId, id, role, now, userId, pid)
          );
        }
      }
      await db.batch(stmts);
      const saved = await db.prepare("SELECT * FROM account_people WHERE user_id=? AND id=?").bind(userId, id).first();
      const { results: roles } = await db.prepare(
        "SELECT person_id, project_id, role, updated_at FROM account_person_project_roles WHERE user_id=? AND person_id=?"
      ).bind(userId, id).all();
      return accountJSON({ ok: true, person: serializePerson(saved, roles ?? []) }, 201);
    }
    return fail("method_not_allowed", 405);
  }

  const personId = String(target).trim();
  const existing = await db.prepare("SELECT * FROM account_people WHERE user_id=? AND id=?").bind(userId, personId).first();
  if (!existing) return fail("person_not_found", 404);

  if (action === "roles" && rest.length === 1) {
    const projectId = String(rest[0] ?? "").trim();
    if (!projectId) return fail("project_id_required", 400);
    if (request.method === "PUT" || request.method === "POST") {
      const proj = await db.prepare("SELECT id FROM account_projects WHERE user_id=? AND id=?").bind(userId, projectId).first();
      if (!proj) return fail("project_not_found", 404);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const role = String(parsed.body.role ?? "").trim().slice(0, 120);
      if (!role) return fail("role_required", 400);
      const now = new Date().toISOString();
      await db.prepare(`
        INSERT INTO account_person_project_roles (user_id, person_id, project_id, role, updated_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(user_id, person_id, project_id) DO UPDATE SET
          role = excluded.role, updated_at = excluded.updated_at
      `).bind(userId, personId, projectId, role, now).run();
      return accountJSON({ ok: true, role: { personId, projectId, role, updatedAt: now } }, 200);
    }
    if (request.method === "DELETE") {
      await db.prepare(
        "DELETE FROM account_person_project_roles WHERE user_id=? AND person_id=? AND project_id=?"
      ).bind(userId, personId, projectId).run();
      return accountJSON({ ok: true, deleted: true, personId, projectId }, 200);
    }
    return fail("method_not_allowed", 405);
  }

  if (action !== undefined || rest.length > 0) return fail("not_found", 404);

  if (request.method === "GET") {
    const { results: roles } = await db.prepare(
      "SELECT person_id, project_id, role, updated_at FROM account_person_project_roles WHERE user_id=? AND person_id=?"
    ).bind(userId, personId).all();
    return accountJSON({ ok: true, person: serializePerson(existing, roles ?? []) }, 200);
  }
  if (request.method === "PUT" || request.method === "PATCH") {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const name = body.name !== undefined ? String(body.name ?? "").trim().slice(0, 160) : existing.name;
    if (!name) return fail("person_name_required", 400);
    const aliases = body.aliases !== undefined
      ? normalizeStringList(body.aliases, 40, 120)
      : safeJsonParse(existing.aliases_json || "[]", []);
    const emails = body.emails !== undefined
      ? normalizeStringList(body.emails, 20, 160).map(e => e.toLowerCase())
      : safeJsonParse(existing.emails_json || "[]", []);
    const archived = body.archived !== undefined ? (body.archived ? 1 : 0) : existing.archived;
    const notes = body.notes !== undefined ? String(body.notes ?? "").trim().slice(0, 2000) : existing.notes;
    const now = new Date().toISOString();
    const stmts = [
      db.prepare(
        "UPDATE account_people SET name=?, aliases_json=?, emails_json=?, archived=?, notes=?, revision=revision+1, updated_at=? WHERE user_id=? AND id=?"
      ).bind(name, JSON.stringify(aliases), JSON.stringify(emails), archived, notes, now, userId, personId),
    ];
    if (Array.isArray(body.projectRoles)) {
      stmts.push(
        db.prepare("DELETE FROM account_person_project_roles WHERE user_id=? AND person_id=?").bind(userId, personId)
      );
      for (const rr of body.projectRoles.slice(0, 50)) {
        const pid = String(rr?.projectId ?? "").trim();
        const role = String(rr?.role ?? "").trim().slice(0, 120);
        if (!pid || !role) continue;
        stmts.push(
          db.prepare(`
            INSERT INTO account_person_project_roles (user_id, person_id, project_id, role, updated_at)
            SELECT ?, ?, p.id, ?, ? FROM account_projects p WHERE p.user_id=? AND p.id=?
            ON CONFLICT(user_id, person_id, project_id) DO UPDATE SET
              role = excluded.role, updated_at = excluded.updated_at
          `).bind(userId, personId, role, now, userId, pid)
        );
      }
    }
    await db.batch(stmts);
    const updated = await db.prepare("SELECT * FROM account_people WHERE user_id=? AND id=?").bind(userId, personId).first();
    const { results: roles } = await db.prepare(
      "SELECT person_id, project_id, role, updated_at FROM account_person_project_roles WHERE user_id=? AND person_id=?"
    ).bind(userId, personId).all();
    return accountJSON({ ok: true, person: serializePerson(updated, roles ?? []) }, 200);
  }
  if (request.method === "DELETE") {
    const hard = url.searchParams.get("hard") === "true";
    const now = new Date().toISOString();
    if (hard) {
      await db.batch([
        db.prepare("UPDATE meeting_speaker_bindings SET person_id=NULL WHERE user_id=? AND person_id=?").bind(userId, personId),
        db.prepare("UPDATE project_tasks SET owner_person_id=NULL WHERE user_id=? AND owner_person_id=?").bind(userId, personId),
        db.prepare("DELETE FROM account_person_project_roles WHERE user_id=? AND person_id=?").bind(userId, personId),
        db.prepare("DELETE FROM account_people WHERE user_id=? AND id=?").bind(userId, personId),
      ]);
      return accountJSON({ ok: true, deleted: true, id: personId }, 200);
    }
    await db.prepare("UPDATE account_people SET archived=1, updated_at=? WHERE user_id=? AND id=?").bind(now, userId, personId).run();
    return accountJSON({ ok: true, archived: true, id: personId }, 200);
  }
  return fail("method_not_allowed", 405);
}

export async function contextRoutes(request, env, userId, segments) {
  const [sub, target, action, ...rest] = segments;
  const db = env.ACCOUNT_DB;
  const url = new URL(request.url);

  // GET /account/v1/context/status
  if (sub === "status" && target === undefined) {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    return accountJSON(imbaRuntimeDefaults(env), 200);
  }

  // /account/v1/context/organizations...
  if (sub === "organizations") {
    return handleOrganizationRoutes(request, db, userId, target, action, rest);
  }

  // /account/v1/context/people...
  if (sub === "people") {
    return handlePeopleRoutes(request, db, userId, target, action, rest, url);
  }

  // POST /account/v1/context/recommend-pre-meeting
  if (sub === "recommend-pre-meeting" && target === undefined) {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const { projects, people } = await loadUserCatalog(db, userId, { includeShared: true });
    const recommendation = recommendPreMeetingProject({
      title: body.title ?? "",
      description: body.description ?? "",
      attendees: Array.isArray(body.attendees) ? body.attendees : [],
      projects,
      people,
    });
    return accountJSON(recommendation, 200);
  }

  // POST /account/v1/context/corrections
  if (sub === "corrections" && target === undefined) {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    if (!body.targetProjectId) return fail("target_project_required", 400);
    const outcome = await authorizeAndApplyContextCorrection(db, userId, {
      ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId ? body.ownerUserId : null,
      targetProjectId: String(body.targetProjectId),
      meetingId: body.meetingId ? normalizeMeetingId(body.meetingId) : null,
      segmentIds: Array.isArray(body.segmentIds) ? body.segmentIds : [],
      initiativeTag: body.initiativeTag ? String(body.initiativeTag) : null,
      matchPhrases: Array.isArray(body.matchPhrases) ? body.matchPhrases : [],
      matchKind: body.matchKind || "keyword",
      notes: String(body.notes || ""),
      actorType: "user",
      actorName: "app-user",
    });
    if (!outcome.ok) return fail(outcome.error, outcome.status ?? accessErrorStatus(outcome.error));
    return accountJSON(outcome, 200);
  }

  // GET /account/v1/context/meetings/:meetingId
  // POST /account/v1/context/meetings/:meetingId/analyze
  // GET /account/v1/context/meetings/:meetingId/findings
  // POST /account/v1/context/meetings/:meetingId/findings/:findingId/resolve
  if (sub === "meetings" && target) {
    const meetingId = normalizeMeetingId(target);
    if (!meetingId) return fail("meeting_id_required", 400);
    if (action === undefined && rest.length === 0) {
      if (request.method !== "GET") return fail("method_not_allowed", 405);
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const projectId = url.searchParams.get("projectId") || null;
      let resolvedOwner = userId;
      let authz = null;
      if (projectId || (ownerUserId && ownerUserId !== userId)) {
        if (!projectId) return fail("project_required", 400);
        authz = await resolveAuthorizedProjectCorpus(db, userId, {
          ownerUserId,
          projectId,
          capability: "read",
        });
        if (!authz.allowed) return contextAccessFail(authz.reason, authz.status ?? accessErrorStatus(authz.reason), projectId);
        resolvedOwner = authz.ownerUserId;
      }
      const meetingRow = await db.prepare(
        "SELECT id, deleted FROM account_meetings WHERE user_id=? AND LOWER(id)=LOWER(?)"
      ).bind(resolvedOwner, meetingId).first();
      if (meetingRow && Number(meetingRow.deleted) === 1) {
        return fail("meeting_not_found", 404);
      }
      let isMeetingEntitled = !authz;
      if (authz) {
        const visibility = await isMeetingVisibleToAuthz(db, authz, meetingId);
        if (!visibility.visible) {
          return visibility.deleted
            ? fail("meeting_not_found", 404)
            : contextAccessFail(visibility.reason || "meeting_not_shared", 403, projectId);
        }
        isMeetingEntitled = true;
      }
      const segQuery = authz
        ? "SELECT * FROM meeting_topic_segments WHERE user_id=? AND meeting_id=? AND project_id=? ORDER BY ordinal ASC"
        : "SELECT * FROM meeting_topic_segments WHERE user_id=? AND meeting_id=? ORDER BY ordinal ASC";
      const segParams = authz ? [resolvedOwner, meetingId, authz.project.id] : [resolvedOwner, meetingId];
      const { results: rawSegmentsRows } = await db.prepare(segQuery).bind(...segParams).all();
      const segmentsRows = authz
        ? authz.filterRecords(rawSegmentsRows ?? [], { timestampField: "updated_at" })
        : (rawSegmentsRows ?? []);
      const showSpeakers = !authz || (authz.historicalScope === "full_project" && isMeetingEntitled && segmentsRows.length > 0);
      const { results: speakers } = showSpeakers
        ? await db.prepare(
          "SELECT speaker_label, person_id, display_name, confidence, source FROM meeting_speaker_bindings WHERE user_id=? AND meeting_id=?"
        ).bind(resolvedOwner, meetingId).all()
        : { results: [] };
      return accountJSON({
        meetingId,
        segments: segmentsRows,
        speakers: speakers ?? [],
        needsUserConfirmation: segmentsRows.some(s => s.routing_status === "needs_review"),
      }, 200);
    }

    if (action === "findings" && rest.length === 0) {
      if (request.method !== "GET") return fail("method_not_allowed", 405);
      const includeResolved = url.searchParams.get("includeResolved") === "true";
      const ownerUserId = url.searchParams.get("ownerUserId") || null;
      const projectId = url.searchParams.get("projectId") || null;
      const listed = await listMeetingFindings(db, userId, meetingId, { ownerUserId, projectId, includeResolved });
      if (!listed.ok) return contextAccessFail(listed.error, listed.status ?? 403, projectId || "");
      return accountJSON(listed, 200);
    }

    if (action === "findings" && rest.length === 2 && rest[1] === "resolve") {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const findingId = String(rest[0] ?? "").trim();
      if (!findingId) return fail("finding_id_required", 400);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const outcome = await resolveMeetingFinding(db, userId, meetingId, findingId, {
        action: body.action,
        ownerUserId: typeof body.ownerUserId === "string" && body.ownerUserId.trim() ? body.ownerUserId.trim() : null,
        projectId: typeof body.projectId === "string" && body.projectId.trim() ? body.projectId.trim() : null,
        actorName: userId,
      });
      if (!outcome.ok) return contextAccessFail(outcome.error, outcome.status ?? 400, typeof body.projectId === "string" ? body.projectId : "");
      return accountJSON({
        ok: true,
        finding: outcome.finding,
        promotedEntityId: outcome.promotedEntityId,
      }, 200);
    }

    if (action === "analyze" && rest.length === 0) {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const body = parsed.body;
      const transcriptText = String(body.transcriptText ?? "").trim();
      if (!transcriptText) return fail("transcript_required", 400);
      const apiKey = env.ACCOUNT_CONTEXT_LLM_KEY;
      const started = Date.now();
      const baseUrl = env.ACCOUNT_CONTEXT_LLM_BASE_URL || DEFAULT_MISTRAL_BASE_URL;
      const provider = ({
        "api.mistral.ai": "mistral", "api.openai.com": "openai",
        "generativelanguage.googleapis.com": "google",
      })[URL.canParse(baseUrl) ? new URL(baseUrl).hostname : ""] ?? "custom";
      let analysis;
      const report = (status, errorCode = null) => {
        const metadata = {
          provider, reported_models: analysis?.reported_models ?? [],
          prompt_version: "context-es-2", latency_ms: Date.now() - started,
          usage: analysis?.metered_chunks ? analysis.usage : null,
          metered_chunks: analysis?.metered_chunks ?? 0, chunks: analysis?.chunks_processed ?? null,
          status, error_code: errorCode,
        };
        console.info("context_analysis", JSON.stringify(metadata));
        return metadata;
      };
      if (!apiKey) {
        report("failed", "context_llm_unconfigured");
        return fail("context_llm_unconfigured", 503);
      }
      try {
        const { projects, people, correctionRules } = await loadUserCatalog(db, userId);
        const activeProjectStates = await loadActiveProjectStates(db, userId, projects, meetingId);
        const rawNearby = Array.isArray(body.nearbyMeetings) ? body.nearbyMeetings.slice(0, 5) : [];
        const nearbyMeetings = rawNearby
          .filter(item => item && typeof item === "object" && String(item.dedupKey ?? item.dedup_key ?? "").trim())
          .map(item => ({
            dedupKey: String(item.dedupKey ?? item.dedup_key ?? "").trim().slice(0, 160),
            title: String(item.title ?? "").trim().slice(0, 160),
            startTs: String(item.startTs ?? "").trim().slice(0, 64),
            endTs: String(item.endTs ?? "").trim().slice(0, 64),
            minutesDelta: Number.isFinite(Number(item.minutesDelta)) ? Number(item.minutesDelta) : null,
            attendees: Array.isArray(item.attendees) ? item.attendees.slice(0, 20) : [],
            organizerEmail: String(item.organizerEmail ?? "").trim().slice(0, 160),
            recommendedProjectId: item.recommendedProjectId ? String(item.recommendedProjectId).trim().slice(0, 80) : null,
            recommendedProjectName: item.recommendedProjectName ? String(item.recommendedProjectName).trim().slice(0, 120) : null,
          }));
        const startedAt = typeof body.startedAt === "string" && body.startedAt.trim()
          ? body.startedAt.trim().slice(0, 64)
          : null;
        analysis = await analyzeMeetingTranscript({
          activeProjectStates,
          verifyQuotes: true,
          meeting: {
            title: body.title || "",
            date: body.date || new Date().toISOString().slice(0, 10),
            startedAt,
            currentProject: body.currentProject || "Unclassified",
            attendees: Array.isArray(body.attendees) ? body.attendees : [],
            organizerEmail: body.organizerEmail || "",
            winnerAccountEmail: body.winnerAccountEmail || "",
            calendarId: body.calendarId || "",
            descriptionText: body.descriptionText || "",
            nearbyMeetings,
            correctionRules,
          },
          transcriptText,
          projects,
          people,
          llmConfig: {
            apiKey,
            baseUrl,
            model: env.ACCOUNT_CONTEXT_LLM_MODEL || DEFAULT_MISTRAL_MODEL,
          },
        });
        const persisted = await persistMeetingAnalysis(db, userId, meetingId, analysis, { transcriptText, activeProjectStates });
        let pendingState = await listMeetingFindings(db, userId, meetingId);
        let decisionsPass = { attempted: false, resolved: 0, remaining: pendingState.pendingCount };
        let planner = null;
        try {
          decisionsPass = pendingState.pendingCount > 0
            ? await runBoundedDecisionsPass(db, env, userId, meetingId, {
              transcriptText,
              authorizedAudioRef: null,
              pendingFindings: pendingState.findings,
            })
            : { attempted: false, resolved: 0, remaining: pendingState.pendingCount };
          if (decisionsPass.resolved > 0) {
            pendingState = await listMeetingFindings(db, userId, meetingId);
          }
          if ((decisionsPass.suggestions?.length ?? 0) > 0 || (decisionsPass.contradictions?.length ?? 0) > 0) {
            const auditLines = [];
            for (const s of decisionsPass.suggestions ?? []) auditLines.push(`- Suggestion: ${s}`);
            for (const c of decisionsPass.contradictions ?? []) auditLines.push(`- Contradiction: ${c}`);
            const primaryProjectId = (analysis.assigned_projects ?? []).length === 1
              ? analysis.assigned_projects[0]
              : null;
            const auditText = auditLines.join("\n");
            const auditFingerprint = createHash("sha256")
              .update(JSON.stringify({ suggestions: decisionsPass.suggestions ?? [], contradictions: decisionsPass.contradictions ?? [] }))
              .digest("hex")
              .slice(0, 12);
            const savedAuditRev = await saveAndReviewContextRevision(db, userId, {
              projectId: primaryProjectId,
              sessionId: meetingId,
              stage: "synthesizing",
              modelVersion: String(env?.IMBA_GEMINI_DECISIONS_MODEL || "gemini-2.5-flash"),
              promptVersion: `decisions-pass-1:${auditFingerprint}`,
              summaryMd: auditText,
              decisionsAudit: {
                suggestions: decisionsPass.suggestions ?? [],
                contradictions: decisionsPass.contradictions ?? [],
                flaggedSpans: decisionsPass.flaggedSpans ?? [],
              },
              dedupe: true,
            });
            decisionsPass.revisionId = savedAuditRev.id;
          }
          planner = pendingState.pendingCount && imbaRuntimeDefaults(env).plannerReview
            ? await pendingPlanner(meetingId, transcriptText, pendingState.findings) : null;
        } catch {
          decisionsPass = {
            ...decisionsPass,
            attempted: true,
            resolved: 0,
            remaining: pendingState.pendingCount,
            error: "decisions_pass_failed",
          };
          planner = null;
        }

        const autoPublications = [];
        const assignedProjects = analysis.assigned_projects ?? [];
        if (legacyAutoPublish(env) && assignedProjects.length === 1) {
          const projId = assignedProjects[0];
          const segs = (analysis.segments ?? []).filter(s => s.segment_kind === "project_topic" && s.project_id === projId);
          if (segs.length > 0 && !segs.some(s => s.routing_status === "needs_review")) {
            const summaryMd = segs.map(s => `## ${s.title || "Topic"}\n${s.summary || ""}`).join("\n\n").trim();
            if (summaryMd) {
              const autoRes = await autoPublishProjectMeetingIfEnabled(db, userId, {
                projectId: projId,
                meetingId,
                transcriptText,
                summaryMd,
              });
              if (autoRes?.published || autoRes?.reason === "private_override") {
                autoPublications.push(autoRes);
              }
            }
          }
        }
        return accountJSON({
          meetingId,
          analysis,
          persisted,
          analysis_metadata: report(pendingState.pendingCount || analysis.needs_user_confirmation ? "review" : "ready"),
          pending_review_findings: summarizePendingFindings(pendingState.findings),
          decisions_pass: decisionsPass,
          ...(planner ? { planner } : {}),
          ...(autoPublications.length > 0 ? { autoPublications } : {}),
        }, 200);
      } catch (err) {
        if (err instanceof SchemaMigrationError) {
          report("failed", err.code || "schema_migration_failed");
          return fail(err.code || "schema_migration_failed", 503);
        }
        const code = /^(llm_http_\d{3}|empty_llm_choice|invalid_json_model_response|empty_model_response|invalid_analysis_schema|analysis_schema_unavailable|analysis_deadline_exceeded)$/.test(err?.message)
          ? err.message : analysis ? "analysis_persistence_failed" : "analysis_failed";
        report("failed", code);
        return fail(code, err?.message === "analysis_schema_unavailable" ? 503 : analysis ? 500 : 502);
      }
    }
    return fail("not_found", 404);
  }

  if (sub === "project-inbox" && target === undefined) {
    if (!imbaRuntimeDefaults(env).sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    return accountJSON(await projectInbox(db, userId, env.ACCOUNT_AUTH_SECRET), 200);
  }

  // GET /account/v1/context/invitations/pending — invitations addressed to the caller's own addresses.
  if (sub === "invitations" && target === "pending" && action === undefined && rest.length === 0) {
    if (!imbaRuntimeDefaults(env).sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const pending = await pendingInvitationsFor(db, userId, {
      limit: url.searchParams.get("limit"),
      cursor: url.searchParams.get("cursor"),
    });
    return pending.ok ? accountJSON(pending, 200) : fail(pending.error, pending.status ?? 400);
  }

  // GET /account/v1/context/shared-meetings/mine — for the owner's Mac: the caller's own projects
  // whose meeting sharing is on, what is shared in each and which meetings are marked private.
  if (sub === "shared-meetings" && target === "mine" && action === undefined && rest.length === 0) {
    if (!imbaRuntimeDefaults(env).sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    if (!await sharedMeetingBudget(env, db, userId, "read", SHARED_MEETING_READS)) return fail("rate_limited", 429);
    return accountJSON(await mySharingStatus(db, userId), 200);
  }

  // GET /account/v1/context/memberships/mine — other people's projects the caller belongs to.
  if (sub === "memberships" && target === "mine" && action === undefined && rest.length === 0) {
    if (!imbaRuntimeDefaults(env).sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    return accountJSON(await membershipsOf(db, userId), 200);
  }

  // POST /account/v1/context/invitations/preview — who invites to what, for the token of a link.
  // Reads only; joining is still the accept route below, called after the person confirms.
  if (sub === "invitations" && target === "preview" && action === undefined && rest.length === 0) {
    if (!imbaRuntimeDefaults(env).sharedProjects) return fail("shared_projects_disabled", 403);
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const preview = await previewInvitation(env, userId, parsed.body.token);
    return preview.ok ? accountJSON(preview, 200) : accountJSON({ ok: false, error: preview.error }, preview.status);
  }

  // /account/v1/context/profile/display-name — shown only in invitations (ADR 0013 item 5).
  if (sub === "profile" && target === "display-name" && action === undefined && rest.length === 0) {
    if (!imbaRuntimeDefaults(env).sharedProjects) return fail("shared_projects_disabled", 403);
    return handleDisplayName(request, db, userId);
  }

  // POST /account/v1/context/invitations/accept
  if (sub === "invitations" && target === "accept" && action === undefined && rest.length === 0) {
    if (!imbaRuntimeDefaults(env).sharedProjects) return fail("shared_projects_disabled", 403);
    return handleInvitationAccept(request, db, userId);
  }

  // /account/v1/context/projects/:projectId/...
  if (sub === "projects" && target && action) {
    const bridged = await handleConsoleBridgeRoute(request, env, userId, target, action, rest);
    if (bridged) return bridged;
    return handleProjectSubroutes(request, env, userId, target, action, rest, url);
  }

  // /account/v1/context/sync/:scopeId/...
  if (sub === "sync" && target && action) {
    return handleSyncRoutes(request, env, userId, target, action, rest, url);
  }

  // /account/v1/context/planner/...
  if (sub === "planner" && target) {
    return handlePlannerRoutes(request, env, userId, target, action, rest);
  }

  // /account/v1/context/adapters/...
  if (sub === "adapters" && target) {
    return handleAdapterRoutes(request, env, userId, target, action, rest);
  }

  // /account/v1/context/whatsapp/...
  if (sub === "whatsapp" && target) {
    return handleWhatsAppRoutes(request, env, userId, target, action, rest);
  }

  // POST /account/v1/context/mcp/config-preview
  if (sub === "mcp" && target === "config-preview" && action === undefined && rest.length === 0) {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const origin = publicOrigin(env);
    const endpointUrl = parsed.body.endpointUrl ?? (origin ? `${origin}/mcp` : "");
    try {
      const preview = buildMcpClientConfigPreview({
        client: parsed.body.client,
        endpointUrl,
      });
      return accountJSON(preview, 200);
    } catch (error) {
      if (["invalid_mcp_endpoint_url", "unsupported_mcp_client"].includes(error?.message)) {
        return fail(error.message, 400);
      }
      throw error;
    }
  }

  return fail("not_found", 404);
}
