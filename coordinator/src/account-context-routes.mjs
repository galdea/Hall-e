// Authenticated HTTP routes for the AI Project Context Engine & Imba-Context (/account/v1/context/...).
// Used by both macOS and Android apps for pre-meeting recommendations, post-meeting
// 1-tap confirmation/reassignment, correction learning, shared projects, versioned sync,
// planner review, explicit publication, scoped adapters, and MCP config preview.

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
import { parseExplicitItemIds, resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";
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
      audioRef: authorizedAudioRef && typeof authorizedAudioRef === "object"
        ? authorizedAudioRef
        : { authorized: true },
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
  };
}

// Reuse the extracted findings. No model or audio adapter runs in this draft.
async function pendingPlanner(meetingId, transcriptText, findings) {
  const transcriptSegments = [];
  const rawCandidates = { tasks: [], decisions: [] };
  for (const finding of findings) {
    if (!["task", "decision"].includes(finding.kind)) continue;
    const quote = finding.source_quote;
    const payload = JSON.parse(finding.payload_json || "{}");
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

// Compact current state per owned project (confirmed decisions, open tasks) for the strict 2-layer mode.
async function loadActiveProjectStates(db, userId, projects = [], meetingId = null) {
  await ensureContextOntologySchema(db);
  const states = {};
  for (const project of projects) {
    const { results: decisions } = await db.prepare(
      "SELECT id, decision FROM project_decisions WHERE user_id=? AND project_id=? AND claim_status='confirmed' AND (? IS NULL OR source_meeting_id IS NULL OR source_meeting_id<>?) ORDER BY decided_at DESC LIMIT 40"
    ).bind(userId, project.id, meetingId, meetingId).all();
    const { results: tasks } = await db.prepare(
      "SELECT id, title, status FROM project_tasks WHERE user_id=? AND project_id=? AND status IN ('open', 'in_progress', 'blocked') ORDER BY updated_at DESC LIMIT 40"
    ).bind(userId, project.id).all();
    states[project.id] = { decisions: decisions ?? [], tasks: tasks ?? [] };
  }
  return states;
}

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
      const row = await db.prepare(
        "SELECT id, project_id, session_id, transcript_rev, stage, model_version, prompt_version, review_state, summary_md, planner_json, decisions_audit_json, revision, created_at, updated_at FROM imba_context_revisions WHERE user_id=? AND id=?"
      ).bind(userId, action).first();
      if (!row) return fail("revision_not_found", 404);
      return accountJSON({
        id: row.id,
        projectId: row.project_id,
        sessionId: row.session_id,
        transcriptRev: row.transcript_rev,
        stage: row.stage,
        modelVersion: row.model_version,
        promptVersion: row.prompt_version,
        reviewState: row.review_state,
        summaryMd: row.summary_md,
        planner: JSON.parse(row.planner_json || "{}"),
        decisionsAudit: JSON.parse(row.decisions_audit_json || "{}"),
        revision: row.revision,
        createdAt: row.created_at,
        updatedAt: row.updated_at,
      }, 200);
    }

    if (action && rest.length === 1 && rest[0] === "reject") {
      if (request.method !== "POST") return fail("method_not_allowed", 405);
      const parsed = await readJsonObject(request);
      if (!parsed.ok) return parsed.response;
      const expectedRevision = Number.isSafeInteger(parsed.body.expectedRevision) ? parsed.body.expectedRevision : null;
      const outcome = await rejectContextRevision(db, userId, action, { expectedRevision });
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
      const outcome = await approveContextRevision(db, userId, action, {
        approvedSummaryMd: parsed.body.approvedSummaryMd ?? null,
        expectedRevision,
      });
      if (!outcome.ok) return fail(outcome.error, outcome.status ?? (outcome.error === "revision_not_found" ? 404 : 400));

      const revRow = await db.prepare(
        "SELECT project_id, session_id, summary_md FROM imba_context_revisions WHERE user_id=? AND id=?"
      ).bind(userId, action).first();
      let autoPublication = null;
      if (revRow?.project_id) {
        const normalizedSessionId = normalizeMeetingId(revRow.session_id);
        let transcriptText = String(parsed.body.transcriptText ?? "").trim();
        if (!transcriptText && normalizedSessionId) {
          const rec = await db.prepare(
            "SELECT transcript FROM account_recordings WHERE user_id=? AND LOWER(meeting_id)=? AND transcript IS NOT NULL LIMIT 1"
          ).bind(userId, normalizedSessionId).first();
          const imp = rec ? null : await db.prepare(
            "SELECT transcript FROM account_transcript_imports WHERE user_id=? AND LOWER(meeting_id)=? AND transcript IS NOT NULL LIMIT 1"
          ).bind(userId, normalizedSessionId).first();
          transcriptText = String(rec?.transcript ?? imp?.transcript ?? "").trim();
        }
        if (transcriptText && legacyAutoPublish(env)) {
          autoPublication = await autoPublishProjectMeetingIfEnabled(db, userId, {
            ownerUserId: typeof parsed.body.ownerUserId === "string" && parsed.body.ownerUserId ? parsed.body.ownerUserId : null,
            projectId: revRow.project_id,
            meetingId: normalizedSessionId,
            revisionId: action,
            transcriptText,
            summaryMd: revRow.summary_md,
            mediaFields: parsed.body.mediaFields && typeof parsed.body.mediaFields === "object" ? parsed.body.mediaFields : null,
          });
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

export async function contextRoutes(request, env, userId, segments) {
  const [sub, target, action, ...rest] = segments;
  const db = env.ACCOUNT_DB;
  const url = new URL(request.url);

  // GET /account/v1/context/status
  if (sub === "status" && target === undefined) {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    return accountJSON(imbaRuntimeDefaults(env), 200);
  }

  // POST /account/v1/context/recommend-pre-meeting
  if (sub === "recommend-pre-meeting" && target === undefined) {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const body = parsed.body;
    const { projects, people } = await loadUserCatalog(db, userId);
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
      const { results: segmentsRows } = await db.prepare(
        "SELECT * FROM meeting_topic_segments WHERE user_id=? AND meeting_id=? ORDER BY ordinal ASC"
      ).bind(userId, meetingId).all();
      const { results: speakers } = await db.prepare(
        "SELECT speaker_label, person_id, display_name, confidence, source FROM meeting_speaker_bindings WHERE user_id=? AND meeting_id=?"
      ).bind(userId, meetingId).all();
      return accountJSON({
        meetingId,
        segments: segmentsRows,
        speakers,
        needsUserConfirmation: segmentsRows.some(s => s.routing_status === "needs_review"),
      }, 200);
    }

    if (action === "findings" && rest.length === 0) {
      if (request.method !== "GET") return fail("method_not_allowed", 405);
      const includeResolved = url.searchParams.get("includeResolved") === "true";
      const listed = await listMeetingFindings(db, userId, meetingId, { includeResolved });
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
        projectId: typeof body.projectId === "string" && body.projectId.trim() ? body.projectId.trim() : null,
        actorName: userId,
      });
      if (!outcome.ok) return fail(outcome.error, outcome.status ?? 400);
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
        const decisionsPass = pendingState.pendingCount > 0
          ? await runBoundedDecisionsPass(db, env, userId, meetingId, {
            transcriptText,
            authorizedAudioRef: body.authorizedAudioRef && typeof body.authorizedAudioRef === "object" ? body.authorizedAudioRef : null,
            pendingFindings: pendingState.findings,
          })
          : { attempted: false, resolved: 0, remaining: pendingState.pendingCount };
        if (decisionsPass.resolved > 0) {
          pendingState = await listMeetingFindings(db, userId, meetingId);
        }
        const planner = pendingState.pendingCount && imbaRuntimeDefaults(env).plannerReview
          ? await pendingPlanner(meetingId, transcriptText, pendingState.findings) : null;

        const autoPublications = [];
        for (const projId of analysis.assigned_projects ?? []) {
          const segs = (analysis.segments ?? []).filter(s => s.segment_kind === "project_topic" && s.project_id === projId);
          if (!legacyAutoPublish(env)) break;
          if (segs.length === 0 || segs.some(s => s.routing_status === "needs_review")) continue;
          const summaryMd = segs.map(s => `## ${s.title || "Topic"}\n${s.summary || ""}`).join("\n\n").trim();
          if (!summaryMd) continue;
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
        const code = /^(llm_http_\d{3}|empty_llm_choice|invalid_json_model_response|empty_model_response|invalid_analysis_schema|analysis_schema_unavailable)$/.test(err?.message)
          ? err.message : analysis ? "analysis_persistence_failed" : "analysis_failed";
        report("failed", code);
        return fail(code, analysis ? 500 : 502);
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
