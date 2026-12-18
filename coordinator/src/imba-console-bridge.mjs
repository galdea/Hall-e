// Corte 1B: bridge Context <-> Console. `project_tasks` is the temporary writer of tickets (fichas).
// Console reports execution facts back; they never close a ticket or mark production by themselves.
import { createHash, randomUUID } from "node:crypto";

import { accountJSON } from "./account-meetings.mjs";
import { resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";

const fail = (error, status, extra = {}) => accountJSON({ error, ...extra }, status);

const BLOCKED_CLAIMS = new Set(["conditional", "held_unverified", "supersedes_candidate"]);
const EXECUTION_STATES = new Set(["running", "tests_passed", "tests_failed", "pr_draft", "pr_merged"]);
const VERIFIED_WITNESSES = new Set(["tests", "tests_integrated", "human"]);
const INSUFFICIENT_WITNESSES = new Set(["finished", "lead"]);
const XP_KEYS = ["xp", "xpScore", "xp_score", "agentXp", "agent_xp", "score"];

const TASK_COLUMNS = [
  ["claim_status", "TEXT NOT NULL DEFAULT 'confirmed'"],
  ["promoted_for_console", "INTEGER NOT NULL DEFAULT 0"],
  ["task_revision", "INTEGER NOT NULL DEFAULT 1"],
  ["execution_state", "TEXT"],
  ["provider_state", "TEXT"],
  ["execution_evidence_json", "TEXT"],
  ["origin_kind", "TEXT NOT NULL DEFAULT 'meeting'"],
];
const DECISION_COLUMNS = [
  ["source_quote", "TEXT NOT NULL DEFAULT ''"],
  ["claim_status", "TEXT NOT NULL DEFAULT 'confirmed'"],
  ["supersedes_decision_id", "TEXT"],
  ["updated_at", "TEXT"],
];

const ensured = new WeakSet();

async function ensureColumns(db, table, columns) {
  const info = await db.prepare(`PRAGMA table_info(${table})`).all();
  const existing = new Set((info?.results ?? []).map((row) => row.name));
  if (existing.size === 0) return;
  for (const [name, ddl] of columns) {
    if (existing.has(name)) continue;
    try {
      await db.prepare(`ALTER TABLE ${table} ADD COLUMN ${name} ${ddl}`).run();
    } catch (error) {
      if (!/duplicate column name/i.test(String(error?.message ?? error))) throw error;
    }
  }
}

export async function ensureConsoleBridgeSchema(db) {
  if (!db || ensured.has(db)) return;
  await db.prepare(`
    CREATE TABLE IF NOT EXISTS imba_console_project_links (
      user_id            TEXT NOT NULL,
      context_project_id TEXT NOT NULL,
      console_project_id TEXT NOT NULL,
      repo_hint          TEXT NOT NULL DEFAULT '',
      created_at         TEXT NOT NULL,
      updated_at         TEXT NOT NULL,
      PRIMARY KEY (user_id, context_project_id)
    )
  `).run();
  await db.prepare(`
    CREATE TABLE IF NOT EXISTS imba_console_work_orders (
      work_order_id TEXT PRIMARY KEY,
      user_id       TEXT NOT NULL,
      project_id    TEXT NOT NULL,
      task_id       TEXT NOT NULL,
      ticket_rev    INTEGER NOT NULL,
      context_rev   TEXT NOT NULL,
      snapshot_id   TEXT NOT NULL,
      status        TEXT NOT NULL DEFAULT 'issued',
      payload_json  TEXT NOT NULL DEFAULT '{}',
      created_at    TEXT NOT NULL,
      updated_at    TEXT NOT NULL
    )
  `).run();
  await db.prepare(`
    CREATE TABLE IF NOT EXISTS imba_console_execution_reports (
      dedupe_key       TEXT PRIMARY KEY,
      work_order_id    TEXT NOT NULL,
      user_id          TEXT NOT NULL,
      project_id       TEXT NOT NULL,
      task_id          TEXT NOT NULL,
      ticket_rev       INTEGER,
      context_rev      TEXT,
      execution_state  TEXT,
      provider_state   TEXT,
      witness          TEXT,
      outcome          TEXT NOT NULL,
      conflict_reason  TEXT,
      evidence_item_id TEXT,
      payload_json     TEXT NOT NULL DEFAULT '{}',
      created_at       TEXT NOT NULL
    )
  `).run();
  await db.prepare(
    "CREATE INDEX IF NOT EXISTS idx_imba_console_work_orders_task ON imba_console_work_orders(user_id, project_id, task_id, created_at)"
  ).run();
  await db.prepare(
    "CREATE INDEX IF NOT EXISTS idx_imba_console_execution_reports_work_order ON imba_console_execution_reports(work_order_id, created_at)"
  ).run();
  await db.prepare(
    "CREATE INDEX IF NOT EXISTS idx_imba_console_execution_reports_task ON imba_console_execution_reports(user_id, project_id, task_id, created_at)"
  ).run();
  await ensureColumns(db, "project_tasks", TASK_COLUMNS);
  await ensureColumns(db, "project_decisions", DECISION_COLUMNS);
  ensured.add(db);
}

function parseJson(raw, fallback) {
  if (raw == null || raw === "") return fallback;
  try { return JSON.parse(raw); } catch { return fallback; }
}

function stableHash(value) {
  return createHash("sha256").update(JSON.stringify(value)).digest("hex");
}

function strList(value) {
  return Array.isArray(value) ? value.map((v) => String(v ?? "").trim()).filter(Boolean) : [];
}

async function loadAuthorizedTask(db, access, projectId, taskId) {
  const task = await db.prepare("SELECT * FROM project_tasks WHERE user_id=? AND project_id=? AND id=?")
    .bind(access.ownerUserId, projectId, taskId).first();
  if (!task) return { ok: false, response: fail("task_not_found", 404) };
  let sourceMeetingStart = null;
  if (task.source_meeting_id && access.historicalScope === "from_join") {
    const meetingRow = await db.prepare(
      "SELECT start_at FROM account_meetings WHERE user_id=? AND lower(id)=lower(?)"
    ).bind(access.ownerUserId, task.source_meeting_id).first().catch(() => null);
    sourceMeetingStart = meetingRow?.start_at ?? null;
  }
  const allowed = access.canAccessItem({
    id: task.id,
    sourceMeetingId: task.source_meeting_id,
    ...(sourceMeetingStart ? { timestamp: sourceMeetingStart } : {}),
    updatedAt: task.updated_at,
  });
  if (!allowed) {
    return { ok: false, response: fail("historical_scope_restricted", 403) };
  }
  return { ok: true, task };
}

function extractExecutionProof(body) {
  const rawSha = String(body.commit_sha ?? body.commitSha ?? "").trim();
  const rawCi = String(body.ci_run_id ?? body.ciRunId ?? "").trim();
  const rawPr = String(body.pr_url ?? body.prUrl ?? "").trim();
  const commitSha = /^[0-9a-f]{7,40}$/i.test(rawSha) ? rawSha.toLowerCase() : null;
  const ciRunId = /^[A-Za-z0-9._:-]{3,128}$/.test(rawCi) ? rawCi : null;
  const prUrl = /^https:\/\/github\.com\/[^/\s]+\/[^/\s]+\/pull\/\d+(?:[/?#].*)?$/i.test(rawPr) ? rawPr : null;
  return {
    commitSha,
    ciRunId,
    prUrl,
    hasVerifiableProof: Boolean(commitSha || ciRunId || prUrl),
  };
}

/** Authorized, in-scope epistemic state of a project: current decisions and non-evidence items. */
async function authorizedKnowledge(db, access, projectId) {
  const ownerUserId = access.ownerUserId;
  const { results: decisionRows } = await db.prepare(
    "SELECT id, decision, rationale, decided_at, source_meeting_id, claim_status, revision FROM project_decisions WHERE user_id=? AND project_id=? ORDER BY decided_at ASC, id ASC"
  ).bind(ownerUserId, projectId).all();
  const decisions = access
    .filterRecords(decisionRows ?? [], { timestampField: "decided_at" })
    .filter((row) => row.claim_status === "confirmed");

  const { results: itemRows } = await db.prepare(`
    SELECT id, artifact_kind, claim_status, title, body_md, excerpt_quote, source_type, source_id, source_ref,
           untrusted_evidence, occurred_at, revision
    FROM imba_context_items
    WHERE owner_user_id=? AND project_id=? AND revoked_at IS NULL AND visibility='project_shared'
      AND artifact_kind IN ('stakeholder_interview', 'technical_decision')
      AND claim_status <> 'superseded'
    ORDER BY occurred_at ASC, id ASC
  `).bind(ownerUserId, projectId).all().catch(() => ({ results: [] }));
  const items = access.filterRecords(itemRows ?? [], { timestampField: "occurred_at" });
  return { decisions, items };
}

function computeContextRev({ decisions, items }, access = null) {
  return stableHash({
    d: decisions.map((r) => [r.id, r.revision, r.decision, r.rationale ?? "", r.decided_at, r.claim_status]),
    i: items.map((r) => [
      r.id, r.revision, r.claim_status, r.title,
      Number(r.untrusted_evidence) === 1 ? "" : (r.excerpt_quote ?? ""),
      r.source_ref ?? "",
    ]),
    scope: access?.historicalScope ?? null,
  }).slice(0, 32);
}

async function readBody(request) {
  try {
    const body = await request.json();
    if (body && typeof body === "object" && !Array.isArray(body)) return { ok: true, body };
  } catch { /* fallthrough */ }
  return { ok: false, response: fail("invalid_json", 400) };
}

function denied(access) {
  const status = access.status ?? (access.reason === "project_not_found" ? 404 : 403);
  return fail(access.reason, status, access.purgeCaches ? { purgeCaches: true, projectId: access.projectId } : {});
}

function ticketPayload(task) {
  const stored = parseJson(task.execution_evidence_json, {});
  const ticket = stored && typeof stored === "object" && !Array.isArray(stored) ? (stored.ticket ?? {}) : {};
  return {
    id: task.id,
    title: task.title,
    details: task.details,
    priority: task.priority,
    constraints: strList(ticket.constraints),
    acceptance_criteria: strList(ticket.acceptance_criteria),
    source_quote: task.source_quote,
  };
}

async function linkRoute(request, db, userId, projectId, env, access) {
  const parsed = await readBody(request);
  if (!parsed.ok) return parsed.response;
  const consoleProjectId = String(parsed.body.consoleProjectId ?? parsed.body.console_project_id ?? "").trim();
  if (!consoleProjectId) return fail("console_project_id_required", 400);
  const repoHint = String(parsed.body.repoHint ?? parsed.body.repo_hint ?? "").trim();
  const now = new Date().toISOString();
  await db.prepare(`
    INSERT INTO imba_console_project_links(user_id, context_project_id, console_project_id, repo_hint, created_at, updated_at)
    VALUES (?, ?, ?, ?, ?, ?)
    ON CONFLICT(user_id, context_project_id) DO UPDATE SET
      console_project_id=excluded.console_project_id, repo_hint=excluded.repo_hint, updated_at=excluded.updated_at
  `).bind(access.ownerUserId, projectId, consoleProjectId, repoHint, now, now).run();
  return accountJSON({ ok: true, contextProjectId: projectId, consoleProjectId, repoHint }, 200);
}

async function promoteRoute(request, db, userId, projectId, taskId, access) {
  const loaded = await loadAuthorizedTask(db, access, projectId, taskId);
  if (!loaded.ok) return loaded.response;
  const task = loaded.task;
  if (Number(task.promoted_for_console) === 1) {
    return accountJSON({ ok: true, promoted: true, alreadyPromoted: true, taskId, ticketRev: Number(task.task_revision) }, 200);
  }
  if (BLOCKED_CLAIMS.has(task.claim_status)) {
    return fail("insufficient_evidence", 409, { claimStatus: task.claim_status });
  }
  const manual = task.origin_kind === "manual";
  if (!manual && task.claim_status !== "confirmed") {
    return fail("insufficient_evidence", 409, { claimStatus: task.claim_status ?? null });
  }
  const parsed = await readBody(request).catch(() => ({ ok: false }));
  const body = parsed.ok ? parsed.body : {};
  const stored = parseJson(task.execution_evidence_json, {});
  const base = stored && typeof stored === "object" && !Array.isArray(stored) ? stored : {};
  const ticket = {
    ...(base.ticket ?? {}),
    ...(body.constraints !== undefined ? { constraints: strList(body.constraints) } : {}),
    ...(body.acceptanceCriteria !== undefined || body.acceptance_criteria !== undefined
      ? { acceptance_criteria: strList(body.acceptanceCriteria ?? body.acceptance_criteria) } : {}),
  };
  const now = new Date().toISOString();
  const nextRev = Number(task.task_revision) + 1;
  await db.prepare(`
    UPDATE project_tasks
    SET promoted_for_console=1, task_revision=?, updated_by=?, updated_at=?, revision=revision+1, execution_evidence_json=?
    WHERE user_id=? AND project_id=? AND id=?
  `).bind(nextRev, `user:${userId}`, now, JSON.stringify({ ...base, ticket }), access.ownerUserId, projectId, taskId).run();
  return accountJSON({ ok: true, promoted: true, taskId, ticketRev: nextRev }, 200);
}

async function workOrderRoute(db, userId, projectId, taskId, access) {
  const loaded = await loadAuthorizedTask(db, access, projectId, taskId);
  if (!loaded.ok) return loaded.response;
  const task = loaded.task;
  if (Number(task.promoted_for_console) !== 1) return fail("task_not_promoted", 409);
  const knowledge = await authorizedKnowledge(db, access, projectId);
  const contextRev = computeContextRev(knowledge, access);
  const snapshotId = `snap_${contextRev.slice(0, 16)}`;
  const ticketRev = Number(task.task_revision);
  const link = await db.prepare(
    "SELECT console_project_id, repo_hint FROM imba_console_project_links WHERE user_id=? AND context_project_id=?"
  ).bind(access.ownerUserId, projectId).first();

  const quotes = [];
  if (task.source_quote) quotes.push({ source: "ticket", quote: task.source_quote });
  for (const item of knowledge.items) {
    if (Number(item.untrusted_evidence) === 1 || !item.excerpt_quote) continue;
    quotes.push({ source: item.id, quote: item.excerpt_quote, sourceRef: item.source_ref || null });
  }
  const snapshot = {
    snapshot_id: snapshotId,
    context_rev: contextRev,
    decisions: knowledge.decisions.map((d) => ({
      id: d.id, decision: d.decision, rationale: d.rationale, decided_at: d.decided_at, claim_status: "confirmed",
    })),
    epistemic_items: knowledge.items.map((i) => ({
      id: i.id, kind: i.artifact_kind, claim_status: i.claim_status, title: i.title,
    })),
    verified_quotes: quotes,
    constraints: ticketPayload(task).constraints,
    acceptance_criteria: ticketPayload(task).acceptance_criteria,
    historical_scope: access.historicalScope,
  };
  const workOrderId = `wo_${randomUUID()}`;
  const now = new Date().toISOString();
  const workOrder = {
    work_order_id: workOrderId,
    project_id: projectId,
    console_project_id: link?.console_project_id ?? null,
    repo_hint: link?.repo_hint ?? null,
    task: ticketPayload(task),
    ticket_rev: ticketRev,
    context_rev: contextRev,
    snapshot_id: snapshotId,
    auto_execute: false,
    issued_at: now,
  };
  await db.prepare(`
    INSERT INTO imba_console_work_orders(work_order_id, user_id, project_id, task_id, ticket_rev, context_rev, snapshot_id, status, payload_json, created_at, updated_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, 'issued', ?, ?, ?)
  `).bind(workOrderId, access.ownerUserId, projectId, taskId, ticketRev, contextRev, snapshotId, JSON.stringify(workOrder), now, now).run();
  return accountJSON({ workOrder, contextSnapshot: snapshot }, 200);
}

async function recordReport(db, row) {
  await db.prepare(`
    INSERT INTO imba_console_execution_reports(dedupe_key, work_order_id, user_id, project_id, task_id, ticket_rev, context_rev,
      execution_state, provider_state, witness, outcome, conflict_reason, evidence_item_id, payload_json, created_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `).bind(
    row.dedupeKey, row.workOrderId, row.userId, row.projectId, row.taskId, row.ticketRev, row.contextRev,
    row.executionState, row.providerState, row.witness, row.outcome, row.conflictReason ?? null,
    row.evidenceItemId ?? null, JSON.stringify(row.payload ?? {}), row.createdAt,
  ).run();
}

async function executionReportRoute(request, db, userId, projectId, taskId, access) {
  const parsed = await readBody(request);
  if (!parsed.ok) return parsed.response;
  const body = parsed.body;
  const dedupeKey = String(body.dedupe_key ?? body.dedupeKey ?? "").trim();
  const workOrderId = String(body.work_order_id ?? body.workOrderId ?? "").trim();
  if (!dedupeKey || !workOrderId) return fail("dedupe_key_and_work_order_id_required", 400);
  const executionState = String(body.execution_state ?? body.executionState ?? "").trim();
  const providerState = body.provider_state ?? body.providerState ?? null;
  const witness = String(body.witness ?? "").trim();
  if (!EXECUTION_STATES.has(executionState)) return fail("invalid_execution_state", 400);
  if (XP_KEYS.some((key) => body[key] !== undefined)) return fail("insufficient_evidence", 422, { reason: "xp_not_evidence" });
  if (INSUFFICIENT_WITNESSES.has(witness) || !(VERIFIED_WITNESSES.has(witness) || witness === "running")) {
    return fail("insufficient_evidence", 422, { reason: "witness_not_verified" });
  }
  if (executionState === "running" ? witness !== "running" && !VERIFIED_WITNESSES.has(witness) : !VERIFIED_WITNESSES.has(witness)) {
    return fail("insufficient_evidence", 422, { reason: "witness_not_verified" });
  }
  const proof = extractExecutionProof(body);
  if (executionState !== "running" && (witness === "tests" || witness === "tests_integrated") && !proof.hasVerifiableProof) {
    return fail("insufficient_evidence", 422, { reason: "verifiable_proof_required" });
  }

  const loaded = await loadAuthorizedTask(db, access, projectId, taskId);
  if (!loaded.ok) return loaded.response;
  const task = loaded.task;
  const wo = await db.prepare(
    "SELECT * FROM imba_console_work_orders WHERE work_order_id=? AND user_id=? AND project_id=? AND task_id=?"
  ).bind(workOrderId, access.ownerUserId, projectId, taskId).first();
  if (!wo) return fail("work_order_not_found", 404);

  const prior = await db.prepare("SELECT * FROM imba_console_execution_reports WHERE dedupe_key=?").bind(dedupeKey).first();
  if (prior) {
    if (
      prior.user_id !== access.ownerUserId ||
      prior.project_id !== projectId ||
      prior.task_id !== taskId ||
      prior.work_order_id !== workOrderId
    ) {
      return fail("dedupe_key_conflict", 409);
    }
    return accountJSON({
      deduplicated: true, outcome: prior.outcome, conflictReason: prior.conflict_reason,
      evidenceItemId: prior.evidence_item_id, executionState: prior.execution_state,
    }, 200);
  }

  const now = new Date().toISOString();
  const base = {
    dedupeKey, workOrderId, userId: access.ownerUserId, projectId, taskId,
    ticketRev: Number(wo.ticket_rev), contextRev: wo.context_rev,
    executionState, providerState: providerState == null ? null : String(providerState), witness,
    createdAt: now,
    payload: {
      executionState,
      providerState,
      witness,
      reported_by_user_id: userId,
      commit_sha: proof.commitSha,
      ci_run_id: proof.ciRunId,
      pr_url: proof.prUrl,
      summary: body.summary ?? null,
    },
  };

  let conflictReason = null;
  if (Number(task.task_revision) !== Number(wo.ticket_rev)) {
    conflictReason = "ticket_rev_conflict";
  } else {
    const currentRev = computeContextRev(await authorizedKnowledge(db, access, projectId), access);
    if (currentRev !== wo.context_rev) conflictReason = "scope_changed";
  }
  if (conflictReason) {
    await recordReport(db, { ...base, outcome: "conflict", conflictReason });
    return fail(conflictReason, 409, {
      conflict: true, conflictReason, ticketRev: Number(task.task_revision), workOrderTicketRev: Number(wo.ticket_rev),
    });
  }

  let evidenceItemId = null;
  const delivery = executionState !== "running" && executionState !== "tests_failed" && VERIFIED_WITNESSES.has(witness);
  if (delivery) {
    evidenceItemId = `ev_${stableHash(dedupeKey).slice(0, 24)}`;
    const claim = executionState === "pr_draft" ? "pr_open" : "implemented_verified";
    const quote = String(body.summary ?? body.excerpt ?? `${executionState} (${witness})`).slice(0, 500) || executionState;
    const proofRef = proof.prUrl || (proof.commitSha ? `commit:${proof.commitSha}` : (proof.ciRunId ? `ci:${proof.ciRunId}` : "origin_kind:console_verified"));
    await db.prepare(`
      INSERT OR IGNORE INTO imba_context_items(owner_user_id, id, project_id, artifact_kind, claim_status, title, body_md,
        source_type, source_id, source_ref, repo_full_name, excerpt_quote, untrusted_evidence, author_user_id,
        occurred_at, visibility, revision, created_at, updated_at)
      VALUES (?, ?, ?, 'technical_evidence', ?, ?, ?, 'console_verified', ?, ?, ?, ?, 0, ?, ?, 'project_shared', 1, ?, ?)
    `).bind(
      access.ownerUserId, evidenceItemId, projectId, claim,
      `Verified outcome: ${task.title}`.slice(0, 200),
      JSON.stringify({
        origin_kind: "console_verified",
        execution_state: executionState,
        witness,
        reported_by_user_id: userId,
        commit_sha: proof.commitSha,
        ci_run_id: proof.ciRunId,
        pr_url: proof.prUrl,
        task_id: taskId,
        work_order_id: workOrderId,
      }),
      workOrderId, proofRef, String(body.repo ?? ""), quote, userId, now, now, now,
    ).run();
  }

  const stored = parseJson(task.execution_evidence_json, {});
  const evBase = stored && typeof stored === "object" && !Array.isArray(stored) ? stored : {};
  const log = Array.isArray(evBase.reports) ? evBase.reports : [];
  log.push({ dedupe_key: dedupeKey, execution_state: executionState, witness, at: now, evidence_item_id: evidenceItemId });
  // Only execution_state / provider_state move. `status` stays the human's call (see /close).
  await db.prepare(`
    UPDATE project_tasks SET execution_state=?, provider_state=?, execution_evidence_json=?, updated_at=?
    WHERE user_id=? AND project_id=? AND id=?
  `).bind(
    executionState, base.providerState, JSON.stringify({ ...evBase, reports: log.slice(-50) }), now,
    access.ownerUserId, projectId, taskId,
  ).run();
  await db.prepare("UPDATE imba_console_work_orders SET status=?, updated_at=? WHERE work_order_id=?")
    .bind(executionState, now, workOrderId).run();
  await recordReport(db, { ...base, outcome: "applied", evidenceItemId });
  return accountJSON({
    deduplicated: false, outcome: "applied", executionState, providerState: base.providerState, evidenceItemId,
  }, 200);
}

async function closeRoute(db, userId, projectId, taskId, access) {
  const loaded = await loadAuthorizedTask(db, access, projectId, taskId);
  if (!loaded.ok) return loaded.response;
  const now = new Date().toISOString();
  await db.prepare(
    "UPDATE project_tasks SET status='done', updated_by=?, updated_at=?, revision=revision+1 WHERE user_id=? AND project_id=? AND id=?"
  ).bind(`user:${userId}`, now, access.ownerUserId, projectId, taskId).run();
  return accountJSON({ ok: true, taskId, status: "done" }, 200);
}

/**
 * Handles /projects/:projectId/(console-link | tasks/:taskId/(promote|work-order|execution-report|close)).
 * Returns null when the path is not a bridge route.
 */
export async function handleConsoleBridgeRoute(request, env, userId, projectId, action, rest) {
  let kind = null;
  let taskId = null;
  if (action === "console-link" && rest.length === 0) kind = "link";
  else if (action === "tasks" && rest.length === 2 && ["promote", "work-order", "execution-report", "close"].includes(rest[1])) {
    kind = rest[1];
    taskId = rest[0];
  }
  if (!kind) return null;
  if (request.method !== "POST") return fail("method_not_allowed", 405);
  const db = env.ACCOUNT_DB;
  await ensureConsoleBridgeSchema(db);
  const url = new URL(request.url);
  const ownerUserId = url.searchParams.get("ownerUserId") || null;
  const access = await resolveAuthorizedProjectCorpus(db, userId, { ownerUserId, projectId, capability: "write" });
  if (!access.allowed) return denied(access);
  if (kind === "link" && access.role !== "owner" && access.role !== "admin") {
    return fail("forbidden_role", 403);
  }

  switch (kind) {
    case "link": return linkRoute(request, db, userId, projectId, env, access);
    case "promote": return promoteRoute(request, db, userId, projectId, taskId, access);
    case "work-order": return workOrderRoute(db, userId, projectId, taskId, access);
    case "execution-report": return executionReportRoute(request, db, userId, projectId, taskId, access);
    default: return closeRoute(db, userId, projectId, taskId, access);
  }
}
