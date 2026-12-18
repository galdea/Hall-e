import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";

import { ensureContextOntologySchema } from "../src/account-context-engine.mjs";
import accountWorker from "../src/account-worker.mjs";
import { ensureConsoleBridgeSchema } from "../src/imba-console-bridge.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const ORIGIN = "https://halle.test";
const PREFIX = ORIGIN + "/account/v1";

function setup(t) {
  const codes = new Map();
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: "synthetic-bridge-test-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: ORIGIN,
    ACCOUNT_SHARED_PROJECTS: "on",
    ACCOUNT_MAILER: { async fetch(_u, o) { const { email, code } = JSON.parse(o.body); codes.set(email, code); return new Response(null, { status: 204 }); } },
  };
  async function request(method, path, { token, body } = {}) {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) headers.set("content-type", "application/json");
    const res = await accountWorker.fetch(new Request(PREFIX + path, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) }), env, { waitUntil: () => {} });
    const text = await res.text();
    return { status: res.status, body: text && (res.headers.get("content-type") ?? "").includes("json") ? JSON.parse(text) : text };
  }
  async function login(email) {
    const s = await request("POST", "/auth/email/start", { body: { email } });
    const v = await request("POST", "/auth/email/verify", { body: { challengeId: s.body.challengeId, code: codes.get(email) } });
    assert.equal(v.status, 200);
    return v.body;
  }
  async function createProject(session) {
    const id = randomUUID();
    const put = await request("PUT", `/projects/${id}`, { token: session.token, body: { baseRevision: 0, name: "Bridge" } });
    assert.equal(put.status, 200);
    return id;
  }
  return { db, env, request, login, createProject };
}

async function seedTask(db, owner, projectId, { id = randomUUID(), origin = "manual", claim = "confirmed" } = {}) {
  await ensureConsoleBridgeSchema(db);
  await db.prepare(`INSERT INTO project_tasks(user_id, id, project_id, title, source_quote, updated_at, origin_kind, claim_status)
    VALUES (?, ?, ?, 'Do thing', 'quoted', ?, ?, ?)`).bind(owner, id, projectId, new Date().toISOString(), origin, claim).run();
  return id;
}
async function seedDecision(db, owner, projectId, id = randomUUID()) {
  await ensureConsoleBridgeSchema(db);
  await db.prepare(`INSERT INTO project_decisions(user_id, id, project_id, decision, decided_at) VALUES (?, ?, ?, 'Use X', ?)`)
    .bind(owner, id, projectId, new Date().toISOString()).run();
  return id;
}
const base = (p, id) => `/context/projects/${p}/tasks/${id}`;

async function issue(ctx, nico, projectId, taskId) {
  const promo = await ctx.request("POST", `${base(projectId, taskId)}/promote`, { token: nico.token, body: {} });
  assert.equal(promo.status, 200);
  const wo = await ctx.request("POST", `${base(projectId, taskId)}/work-order`, { token: nico.token, body: {} });
  assert.equal(wo.status, 200);
  return wo.body;
}
const report = (ctx, nico, p, tk, wo, extra) => ctx.request("POST", `${base(p, tk)}/execution-report`, {
  token: nico.token, body: { work_order_id: wo, execution_state: "tests_passed", witness: "tests", commit_sha: "abc1234", ...extra },
});
const taskRow = (db, owner, id) => db.prepare("SELECT * FROM project_tasks WHERE user_id=? AND id=?").bind(owner, id).first();

test("1. duplicate dedupe_key keeps one report and one evidence item", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  const task = await seedTask(ctx.db, nico.userId, p);
  const { workOrder } = await issue(ctx, nico, p, task);
  assert.equal(workOrder.auto_execute, false);
  const rs = [];
  for (let i = 0; i < 3; i++) rs.push(await report(ctx, nico, p, task, workOrder.work_order_id, { dedupe_key: "k1", execution_state: "pr_draft" }));
  assert.ok(rs.every((r) => r.status === 200));
  assert.equal(rs[0].body.deduplicated, false);
  assert.equal(rs[1].body.deduplicated, true);
  assert.equal(rs[2].body.deduplicated, true);
  assert.equal((await ctx.db.prepare("SELECT COUNT(*) AS n FROM imba_console_execution_reports").first()).n, 1);
  const ev = await ctx.db.prepare("SELECT * FROM imba_context_items WHERE artifact_kind='technical_evidence'").all();
  assert.equal(ev.results.length, 1);
  assert.equal(ev.results[0].claim_status, "pr_open");
  assert.match(ev.results[0].body_md, /console_verified/);
});

test("2. revoked member gets 403 + purgeCaches on work-order", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const fran = await ctx.login("fran@example.test");
  const p = await ctx.createProject(nico);
  const task = await seedTask(ctx.db, nico.userId, p);
  const inv = await ctx.request("POST", `/context/projects/${p}/invitations`, { token: nico.token, body: { targetEmail: "fran@example.test", role: "member", historicalScope: "full_project" } });
  assert.equal(inv.status, 201);
  assert.equal((await ctx.request("POST", "/context/invitations/accept", { token: fran.token, body: { token: inv.body.token } })).status, 200);
  await issue(ctx, nico, p, task);
  const ok = await ctx.request("POST", `${base(p, task)}/work-order?ownerUserId=${nico.userId}`, { token: fran.token, body: {} });
  assert.equal(ok.status, 200);
  assert.equal((await ctx.request("POST", `/context/projects/${p}/memberships/${fran.userId}/revoke`, { token: nico.token, body: {} })).status, 200);
  const res = await ctx.request("POST", `${base(p, task)}/work-order?ownerUserId=${nico.userId}`, { token: fran.token, body: {} });
  assert.equal(res.status, 403);
  assert.equal(res.body.purgeCaches, true);
});

test("3. manual and meeting-confirmed tickets share the flow after promotion; unpromoted is blocked", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  const manual = await seedTask(ctx.db, nico.userId, p, { origin: "manual" });
  const meeting = await seedTask(ctx.db, nico.userId, p, { origin: "meeting", claim: "confirmed" });
  const early = await ctx.request("POST", `${base(p, manual)}/work-order`, { token: nico.token, body: {} });
  assert.equal(early.status, 409);
  assert.equal(early.body.error, "task_not_promoted");
  for (const id of [manual, meeting]) {
    const { workOrder, contextSnapshot } = await issue(ctx, nico, p, id);
    assert.equal(workOrder.auto_execute, false);
    assert.equal(workOrder.ticket_rev, 2);
    assert.ok(contextSnapshot.snapshot_id);
    assert.equal(JSON.stringify(contextSnapshot).includes("transcript"), false);
    assert.equal((await taskRow(ctx.db, nico.userId, id)).updated_by, `user:${nico.userId}`);
  }
});

test("4. pr_draft / pr_merged never close or ship; only /close does", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  const task = await seedTask(ctx.db, nico.userId, p);
  const { workOrder } = await issue(ctx, nico, p, task);
  const wid = workOrder.work_order_id;
  for (const [i, [state, prov]] of [["tests_passed", "ci_green"], ["pr_draft", "pr_open"], ["pr_merged", "merged"]].entries()) {
    const r = await report(ctx, nico, p, task, wid, { dedupe_key: `d${i}`, execution_state: state, provider_state: prov });
    assert.equal(r.status, 200);
    const row = await taskRow(ctx.db, nico.userId, task);
    assert.equal(row.execution_state, state);
    assert.equal(row.provider_state, prov);
    assert.notEqual(row.status, "done");
  }
  const merged = await ctx.db.prepare("SELECT claim_status FROM imba_context_items WHERE artifact_kind='technical_evidence' ORDER BY created_at").all();
  assert.ok(merged.results.every((r) => r.claim_status !== "production"));
  assert.equal((await ctx.request("POST", `${base(p, task)}/close`, { token: nico.token, body: {} })).status, 200);
  assert.equal((await taskRow(ctx.db, nico.userId, task)).status, "done");
});

test("5. ticket_rev changed in flight -> 409 conflict without overwriting", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  const task = await seedTask(ctx.db, nico.userId, p);
  const { workOrder } = await issue(ctx, nico, p, task);
  await ctx.db.prepare("UPDATE project_tasks SET task_revision=task_revision+1 WHERE user_id=? AND id=?").bind(nico.userId, task).run();
  const r = await report(ctx, nico, p, task, workOrder.work_order_id, { dedupe_key: "c1" });
  assert.equal(r.status, 409);
  assert.equal(r.body.conflictReason, "ticket_rev_conflict");
  assert.equal((await taskRow(ctx.db, nico.userId, task)).execution_state, null);
  const rep = await ctx.db.prepare("SELECT conflict_reason FROM imba_console_execution_reports WHERE dedupe_key='c1'").first();
  assert.equal(rep.conflict_reason, "ticket_rev_conflict");
  assert.equal((await ctx.db.prepare("SELECT COUNT(*) AS n FROM imba_context_items WHERE artifact_kind='technical_evidence'").first()).n, 0);
});

test("6. superseded decision changes context_rev -> 409 scope_changed without overwriting", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  const task = await seedTask(ctx.db, nico.userId, p);
  const dec = await seedDecision(ctx.db, nico.userId, p);
  const { workOrder, contextSnapshot } = await issue(ctx, nico, p, task);
  assert.equal(contextSnapshot.decisions.length, 1);
  await ctx.db.prepare("UPDATE project_decisions SET claim_status='superseded' WHERE user_id=? AND id=?").bind(nico.userId, dec).run();
  const r = await report(ctx, nico, p, task, workOrder.work_order_id, { dedupe_key: "s1" });
  assert.equal(r.status, 409);
  assert.equal(r.body.conflictReason, "scope_changed");
  assert.equal((await taskRow(ctx.db, nico.userId, task)).execution_state, null);
});

test("7. insufficient evidence: blocked claims, weak witnesses and XP are rejected", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  for (const claim of ["conditional", "held_unverified", "supersedes_candidate"]) {
    const id = await seedTask(ctx.db, nico.userId, p, { origin: "meeting", claim });
    const r = await ctx.request("POST", `${base(p, id)}/promote`, { token: nico.token, body: {} });
    assert.equal(r.status, 409);
    assert.equal(r.body.error, "insufficient_evidence");
  }
  const task = await seedTask(ctx.db, nico.userId, p);
  const { workOrder } = await issue(ctx, nico, p, task);
  for (const witness of ["finished", "lead"]) {
    const r = await report(ctx, nico, p, task, workOrder.work_order_id, { dedupe_key: `w${witness}`, witness });
    assert.equal(r.status, 422);
    assert.equal(r.body.error, "insufficient_evidence");
  }
  const xp = await report(ctx, nico, p, task, workOrder.work_order_id, { dedupe_key: "xp", xp: 900 });
  assert.equal(xp.status, 422);
  assert.equal((await ctx.db.prepare("SELECT COUNT(*) AS n FROM imba_console_execution_reports").first()).n, 0);
  const running = await report(ctx, nico, p, task, workOrder.work_order_id, { dedupe_key: "run", execution_state: "running", witness: "running" });
  assert.equal(running.status, 200);
  assert.equal(running.body.evidenceItemId, null);
});

test("planner authz hygiene: outsider projectId is rejected on draft and revisions", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const eve = await ctx.login("eve@example.test");
  const p = await ctx.createProject(nico);
  const draft = await ctx.request("POST", "/context/planner/draft", { token: eve.token, body: { sessionId: "s", projectId: p, ownerUserId: nico.userId, saveRevision: true } });
  assert.ok([403, 404].includes(draft.status));
  const rev = await ctx.request("POST", "/context/planner/revisions", { token: eve.token, body: { sessionId: "s", projectId: p, ownerUserId: nico.userId } });
  assert.ok([403, 404].includes(rev.status));
  const link = await ctx.request("POST", `/context/projects/${p}/console-link?ownerUserId=${nico.userId}`, { token: eve.token, body: { consoleProjectId: "c" } });
  assert.ok([403, 404].includes(link.status));
  const mine = await ctx.request("POST", `/context/projects/${p}/console-link`, { token: nico.token, body: { consoleProjectId: "c", repoHint: "org/repo" } });
  assert.equal(mine.status, 200);
});

test("analyze route runs strict 2-layer mode: conditional held in meeting_findings, verified confirmed promoted", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  const now = new Date().toISOString();
  await ctx.db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'm1', 'Sync', ?, ?, 1, 0, 'x')")
    .bind(nico.userId, now, now).run();
  const transcriptText = [
    "Speaker 1: Hablemos del proyecto.",
    "Speaker 2: Ya, dale, cerramos en 500 lucas el piloto.",
    "Speaker 1: Hecho, yo mando la propuesta hoy.",
    "Speaker 2: Si sale el presupuesto del cliente, contratamos al diseñador.",
  ].join("\n");
  const llm = {
    banter_ratio: 0,
    speakers: [{ speaker_label: "Speaker 1", display_name: "Ana", confidence: 0.9 }],
    segments: [{
      segment_kind: "project_topic", project_id: p, confidence: 0.97, title: "Piloto", summary: "Cierre", clean_excerpt: "- piloto",
      tasks: [
        { title: "Mandar propuesta", owner: "Ana", source_quote: "Hecho, yo mando la propuesta hoy" },
        { title: "Contratar diseñador", owner: "Ana", source_quote: "Si sale el presupuesto del cliente, contratamos al diseñador" },
      ],
      decisions: [{ decision: "Cerrar piloto en 500 lucas", rationale: "", decided_by: "Equipo", source_quote: "Ya, dale, cerramos en 500 lucas el piloto" }],
      ideas: [],
    }],
  };
  const realFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(JSON.stringify({ choices: [{ message: { content: JSON.stringify(llm) } }], usage: {} }), { status: 200, headers: { "content-type": "application/json" } });
  t.after(() => { globalThis.fetch = realFetch; });
  ctx.env.ACCOUNT_CONTEXT_LLM_KEY = "test-key";
  const res = await ctx.request("POST", "/context/meetings/m1/analyze", { token: nico.token, body: { transcriptText, title: "Sync" } });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  const tasks = (await ctx.db.prepare("SELECT title, claim_status FROM project_tasks WHERE user_id=?").bind(nico.userId).all()).results;
  assert.deepEqual(tasks.map((r) => r.title), ["Mandar propuesta"]);
  const decisions = (await ctx.db.prepare("SELECT decision, claim_status FROM project_decisions WHERE user_id=?").bind(nico.userId).all()).results;
  assert.equal(decisions.length, 1);
  assert.equal(decisions[0].claim_status, "confirmed");
  const held = await ctx.db.prepare("SELECT claim_status, promoted_entity_id FROM meeting_findings WHERE user_id=? AND title='Contratar diseñador'").bind(nico.userId).first();
  assert.equal(held.claim_status, "conditional");
  assert.equal(held.promoted_entity_id, null);
});

test("official D1 upgrade migration applies cleanly on a legacy schema and aligns with runtime helpers", async (t) => {
  const db = openAccountDatabase(":memory:", { migrate: false });
  t.after(() => db.close());

  // Legacy pre-HAL-23/HAL-24 schema: no ontology columns, no meeting_findings, no imba_console_* tables.
  await db.exec(`
    CREATE TABLE account_projects (user_id TEXT NOT NULL, id TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY (user_id, id));
    CREATE TABLE account_people (user_id TEXT NOT NULL, id TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY (user_id, id));
    CREATE TABLE account_meetings (user_id TEXT NOT NULL, id TEXT NOT NULL, title TEXT NOT NULL, PRIMARY KEY (user_id, id));
    CREATE TABLE project_tasks (
      user_id TEXT NOT NULL, id TEXT NOT NULL, project_id TEXT NOT NULL, title TEXT NOT NULL,
      details TEXT NOT NULL DEFAULT '', owner_person_id TEXT, owner_name_raw TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'open', priority TEXT NOT NULL DEFAULT 'medium',
      depends_on_json TEXT NOT NULL DEFAULT '[]', github_issue_url TEXT, due_date TEXT,
      source_meeting_id TEXT, source_segment_id TEXT, source_quote TEXT NOT NULL DEFAULT '',
      updated_by TEXT NOT NULL DEFAULT 'halle_ai', updated_at TEXT NOT NULL,
      revision INTEGER NOT NULL DEFAULT 1, PRIMARY KEY (user_id, id)
    );
    CREATE TABLE project_decisions (
      user_id TEXT NOT NULL, id TEXT NOT NULL, project_id TEXT NOT NULL, decision TEXT NOT NULL,
      rationale TEXT NOT NULL DEFAULT '', decided_by TEXT NOT NULL DEFAULT '', decided_at TEXT NOT NULL,
      source_meeting_id TEXT, source_segment_id TEXT, updated_by TEXT NOT NULL DEFAULT 'halle_ai',
      revision INTEGER NOT NULL DEFAULT 1, PRIMARY KEY (user_id, id)
    );
  `);

  const now = "2026-12-15T12:00:00.000Z";
  await db.batch([
    db.prepare("INSERT INTO account_projects(user_id, id, name) VALUES ('u1', 'p1', 'Legacy')"),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, updated_at) VALUES ('u1', 't1', 'p1', 'Old task', ?)").bind(now),
    db.prepare("INSERT INTO project_decisions(user_id, id, project_id, decision, decided_at) VALUES ('u1', 'd1', 'p1', 'Old decision', ?)").bind(now),
  ]);

  const upgradeSql = readFileSync(new URL("../upgrades/context-ontology-console-bridge.sql", import.meta.url), "utf8");
  await db.exec(upgradeSql);

  const task = await db.prepare("SELECT * FROM project_tasks WHERE user_id='u1' AND id='t1'").first();
  assert.equal(task.claim_status, "confirmed");
  assert.equal(task.promoted_for_console, 0);
  assert.equal(task.task_revision, 1);
  assert.equal(task.execution_state, null);
  assert.equal(task.provider_state, null);
  assert.equal(task.execution_evidence_json, null);
  assert.equal(task.origin_kind, "meeting");

  const decision = await db.prepare("SELECT * FROM project_decisions WHERE user_id='u1' AND id='d1'").first();
  assert.equal(decision.source_quote, "");
  assert.equal(decision.claim_status, "confirmed");
  assert.equal(decision.supersedes_decision_id, null);
  assert.equal(decision.updated_by, "halle_ai");
  assert.equal(decision.updated_at, null);

  const indexes = new Set(
    (await db.prepare("SELECT name FROM sqlite_master WHERE type='index'").all()).results.map((r) => r.name),
  );
  for (const idx of [
    "idx_meeting_findings_meeting",
    "idx_meeting_findings_project_claim",
    "idx_imba_console_work_orders_task",
    "idx_imba_console_execution_reports_work_order",
    "idx_imba_console_execution_reports_task",
  ]) {
    assert.ok(indexes.has(idx), `missing index ${idx}`);
  }

  // Defensive runtime helpers must be clean no-ops after the official migration.
  const caps = await ensureContextOntologySchema(db);
  assert.deepEqual(caps, { ok: true, findings: true });
  await ensureConsoleBridgeSchema(db);

  // Verify inserts into all 4 newly migrated tables succeed cleanly.
  await db.batch([
    db.prepare("INSERT INTO meeting_findings(id, user_id, meeting_id, project_id, kind, title, created_at, updated_at) VALUES ('f1', 'u1', 'm1', 'p1', 'task', 'Candidate', ?, ?)").bind(now, now),
    db.prepare("INSERT INTO imba_console_project_links(user_id, context_project_id, console_project_id, repo_hint, created_at, updated_at) VALUES ('u1', 'p1', 'cp1', 'org/repo', ?, ?)").bind(now, now),
    db.prepare("INSERT INTO imba_console_work_orders(work_order_id, user_id, project_id, task_id, ticket_rev, context_rev, snapshot_id, created_at, updated_at) VALUES ('wo1', 'u1', 'p1', 't1', 1, 'rev1', 'snap1', ?, ?)").bind(now, now),
    db.prepare("INSERT INTO imba_console_execution_reports(dedupe_key, work_order_id, user_id, project_id, task_id, outcome, created_at) VALUES ('dk1', 'wo1', 'u1', 'p1', 't1', 'applied', ?)").bind(now),
  ]);
  assert.equal((await db.prepare("SELECT COUNT(*) AS n FROM meeting_findings").first()).n, 1);
  assert.equal((await db.prepare("SELECT COUNT(*) AS n FROM imba_console_execution_reports").first()).n, 1);
});

test("cross-tenant dedupe_key collision returns 409 without leaking prior report; shared console-link resolves via ownerUserId", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const fran = await ctx.login("fran@example.test");
  const eve = await ctx.login("eve@example.test");

  const pNico = await ctx.createProject(nico);
  const tNico = await seedTask(ctx.db, nico.userId, pNico);
  const linkRes = await ctx.request("POST", `/context/projects/${pNico}/console-link`, {
    token: nico.token,
    body: { consoleProjectId: "console-nico", repoHint: "org/nico" },
  });
  assert.equal(linkRes.status, 200);

  // Invite fran as member; fran should see nico's console_project_id when issuing a work-order.
  const inv = await ctx.request("POST", `/context/projects/${pNico}/invitations`, {
    token: nico.token,
    body: { targetEmail: "fran@example.test", role: "member", historicalScope: "full_project" },
  });
  assert.equal(inv.status, 201);
  assert.equal((await ctx.request("POST", "/context/invitations/accept", { token: fran.token, body: { token: inv.body.token } })).status, 200);
  await issue(ctx, nico, pNico, tNico);
  const franWo = await ctx.request("POST", `${base(pNico, tNico)}/work-order?ownerUserId=${nico.userId}`, { token: fran.token, body: {} });
  assert.equal(franWo.status, 200);
  assert.equal(franWo.body.workOrder.console_project_id, "console-nico");
  assert.equal(franWo.body.workOrder.repo_hint, "org/nico");

  const rNico = await report(ctx, nico, pNico, tNico, franWo.body.workOrder.work_order_id, {
    dedupe_key: "shared-key-1",
    execution_state: "pr_draft",
  });
  assert.equal(rNico.status, 200);

  // Eve creates her own project/task and reuses "shared-key-1": must fail with 409 and NOT leak nico's evidenceItemId.
  const pEve = await ctx.createProject(eve);
  const tEve = await seedTask(ctx.db, eve.userId, pEve);
  const eveWo = await issue(ctx, eve, pEve, tEve);
  const rEve = await report(ctx, eve, pEve, tEve, eveWo.workOrder.work_order_id, {
    dedupe_key: "shared-key-1",
    execution_state: "tests_passed",
  });
  assert.equal(rEve.status, 409);
  assert.equal(rEve.body.error, "dedupe_key_conflict");
  assert.equal(rEve.body.evidenceItemId, undefined);
});

test("analyze route persists findings and tasks even when account_meetings row does not exist yet (no FK 500)", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  const unsyncedMeetingId = randomUUID().toLowerCase();
  const transcriptText = "Speaker 1: Hecho, yo mando la propuesta hoy.";
  const llm = {
    banter_ratio: 0,
    speakers: [],
    segments: [{
      segment_kind: "project_topic", project_id: p, confidence: 0.96, title: "Propuesta", summary: "Envío", clean_excerpt: "- envío",
      tasks: [{ title: "Mandar propuesta hoy", owner: "Ana", source_quote: "Hecho, yo mando la propuesta hoy" }],
      decisions: [],
      ideas: [],
    }],
  };
  const realFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(JSON.stringify({ choices: [{ message: { content: JSON.stringify(llm) } }], usage: {} }), { status: 200, headers: { "content-type": "application/json" } });
  t.after(() => { globalThis.fetch = realFetch; });
  ctx.env.ACCOUNT_CONTEXT_LLM_KEY = "test-key";

  const res = await ctx.request("POST", `/context/meetings/${unsyncedMeetingId}/analyze`, {
    token: nico.token,
    body: { transcriptText, title: "Local-only recording" },
  });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.persisted.tasks_created, 1);
  assert.equal(res.body.persisted.findings_saved, 1);
  assert.equal(res.body.persisted.segments_saved, 1);
  const segCount = await ctx.db.prepare("SELECT COUNT(*) AS n FROM meeting_topic_segments WHERE user_id=? AND meeting_id=?").bind(nico.userId, unsyncedMeetingId).first("n");
  assert.equal(segCount, 1);
  const finding = await ctx.db.prepare("SELECT meeting_id, promoted_entity_id FROM meeting_findings WHERE user_id=? AND meeting_id=?").bind(nico.userId, unsyncedMeetingId).first();
  assert.ok(finding?.promoted_entity_id);
  // Must not insert a synthetic account_meetings row that would conflict with MacTranscriptArchive.
  const meetingRow = await ctx.db.prepare("SELECT id FROM account_meetings WHERE user_id=? AND id=?").bind(nico.userId, unsyncedMeetingId).first();
  assert.equal(meetingRow, null);
});

test("HTTP findings review loop: GET /findings and POST /findings/:id/resolve (confirm, supersedes, task, dismiss)", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const eve = await ctx.login("eve@example.test");
  const p = await ctx.createProject(nico);
  const now = new Date().toISOString();
  await ctx.db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'm-rev', 'Review', ?, ?, 1, 0, 'x')")
    .bind(nico.userId, now, now).run();
  await ensureContextOntologySchema(ctx.db);
  await ctx.db.prepare("INSERT INTO project_decisions(user_id, id, project_id, decision, decided_at, claim_status, updated_by) VALUES (?, 'dec-old', ?, 'Lanzamiento del piloto el 15 de enero', ?, 'confirmed', 'user:nico')")
    .bind(nico.userId, p, now).run();

  const transcriptText = [
    "Speaker 1: Cambiamos el lanzamiento del piloto para el 30 de enero.",
    "Speaker 2: Veámoslo la próxima semana para el contrato anual.",
    "Speaker 1: Si sale el presupuesto del cliente, contratamos al diseñador.",
  ].join("\n");
  const llm = {
    banter_ratio: 0,
    speakers: [],
    segments: [{
      segment_kind: "project_topic", project_id: p, confidence: 0.95, title: "Piloto", summary: "Cambios", clean_excerpt: "- cambios",
      tasks: [
        { title: "Contratar diseñador", owner: "Ana", source_quote: "Si sale el presupuesto del cliente, contratamos al diseñador" },
        { title: "Alucinación sin cita", owner: "Ana", source_quote: "Esta frase no existe en el texto" },
      ],
      decisions: [
        { decision: "Cambiamos el lanzamiento del piloto para el 30 de enero", rationale: "Nuevo plazo", decided_by: "Equipo", source_quote: "Cambiamos el lanzamiento del piloto para el 30 de enero" },
        { decision: "Firmar contrato anual", rationale: "Pendiente", decided_by: "Equipo", source_quote: "Veámoslo la próxima semana para el contrato anual" },
      ],
      ideas: [],
    }],
  };
  const realFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(JSON.stringify({ choices: [{ message: { content: JSON.stringify(llm) } }], usage: {} }), { status: 200, headers: { "content-type": "application/json" } });
  t.after(() => { globalThis.fetch = realFetch; });
  ctx.env.ACCOUNT_CONTEXT_LLM_KEY = "test-key";

  const analyzeRes = await ctx.request("POST", "/context/meetings/m-rev/analyze", {
    token: nico.token,
    body: { transcriptText, title: "Review" },
  });
  assert.equal(analyzeRes.status, 200, JSON.stringify(analyzeRes.body));
  assert.equal(analyzeRes.body.pending_review_findings.length, 4);
  assert.equal(analyzeRes.body.analysis_metadata.status, "review");
  assert.equal(analyzeRes.body.analysis_metadata.usage, null);
  assert.deepEqual(analyzeRes.body.analysis_metadata.reported_models, []);
  assert.equal(analyzeRes.body.planner.tasks.find(t => t.title === "Alucinación sin cita").evidence.hasEvidence, false);
  assert.match(analyzeRes.body.planner.tasks.find(t => t.title === "Contratar diseñador").evidence.sourceRef, /^text:/);
  assert.deepEqual(analyzeRes.body.decisions_pass, { attempted: false, resolved: 0, remaining: 4 });

  const getRes = await ctx.request("GET", "/context/meetings/m-rev/findings", { token: nico.token });
  assert.equal(getRes.status, 200);
  assert.equal(getRes.body.meetingId, "m-rev");
  assert.equal(getRes.body.pendingCount, 4);
  assert.equal(getRes.body.findings.length, 4);
  assert.ok(Array.isArray(getRes.body.segmentsNeedingReview));

  const byTitle = new Map(getRes.body.findings.map(f => [f.title, f]));

  // Outsider cannot resolve nico's finding
  const outsiderRes = await ctx.request("POST", `/context/meetings/m-rev/findings/${byTitle.get("Contratar diseñador").id}/resolve`, {
    token: eve.token,
    body: { action: "dismiss" },
  });
  assert.equal(outsiderRes.status, 404);

  // Confirm supersedes_candidate -> marks dec-old as superseded
  const supRes = await ctx.request("POST", `/context/meetings/m-rev/findings/${byTitle.get("Cambiamos el lanzamiento del piloto para el 30 de enero").id}/resolve`, {
    token: nico.token,
    body: { action: "confirm" },
  });
  assert.equal(supRes.status, 200, JSON.stringify(supRes.body));
  assert.equal(supRes.body.ok, true);
  assert.ok(supRes.body.promotedEntityId);
  assert.equal(supRes.body.finding.claim_status, "confirmed");
  const oldDec = await ctx.db.prepare("SELECT claim_status FROM project_decisions WHERE user_id=? AND id='dec-old'").bind(nico.userId).first();
  assert.equal(oldDec.claim_status, "superseded");

  // Confirm normal decision
  const decRes = await ctx.request("POST", `/context/meetings/m-rev/findings/${byTitle.get("Firmar contrato anual").id}/resolve`, {
    token: nico.token,
    body: { action: "confirm" },
  });
  assert.equal(decRes.status, 200);
  assert.ok(decRes.body.promotedEntityId);

  // Confirm task
  const taskRes = await ctx.request("POST", `/context/meetings/m-rev/findings/${byTitle.get("Contratar diseñador").id}/resolve`, {
    token: nico.token,
    body: { action: "confirm" },
  });
  assert.equal(taskRes.status, 200);
  const promotedTask = await ctx.db.prepare("SELECT claim_status, origin_kind, updated_by FROM project_tasks WHERE user_id=? AND id=?").bind(nico.userId, taskRes.body.promotedEntityId).first();
  assert.equal(promotedTask.claim_status, "confirmed");
  assert.equal(promotedTask.origin_kind, "meeting");
  assert.equal(promotedTask.updated_by, `user:${nico.userId}`);

  // Dismiss hallucinated finding
  const disRes = await ctx.request("POST", `/context/meetings/m-rev/findings/${byTitle.get("Alucinación sin cita").id}/resolve`, {
    token: nico.token,
    body: { action: "dismiss" },
  });
  assert.equal(disRes.status, 200);
  assert.equal(disRes.body.promotedEntityId, null);
  assert.equal(disRes.body.finding.claim_status, "dismissed");

  const repeated = await ctx.request("POST", "/context/meetings/m-rev/analyze", {
    token: nico.token, body: { transcriptText },
  });
  assert.equal(repeated.status, 200);
  assert.equal(repeated.body.pending_review_findings.length, 0);
  // Pending findings now 0; includeResolved=true shows all 4
  const afterGet = await ctx.request("GET", "/context/meetings/m-rev/findings", { token: nico.token });
  assert.equal(afterGet.body.pendingCount, 0);
  assert.equal(afterGet.body.findings.length, 0);
  const allGet = await ctx.request("GET", "/context/meetings/m-rev/findings?includeResolved=true", { token: nico.token });
  assert.equal(allGet.body.findings.length, 4);
});

test("analyze route runs bounded fail-safe Gemini Decisions pass (max 5 findings, conservative, resilient to errors)", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  const now = new Date().toISOString();
  await ctx.db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'm-dec', 'Decisions', ?, ?, 1, 0, 'x')")
    .bind(nico.userId, now, now).run();
  await ensureContextOntologySchema(ctx.db);
  await ctx.db.prepare("INSERT INTO project_decisions(user_id, id, project_id, decision, decided_at, claim_status, updated_by) VALUES (?, 'd-base', ?, 'Lanzamiento del piloto el 15 de enero', ?, 'confirmed', 'user:nico')")
    .bind(nico.userId, p, now).run();

  const transcriptText = [
    "Speaker 1: Cambiamos el lanzamiento del piloto para el 30 de enero.",
    "Speaker 2: Si sale el presupuesto contratamos diseño.",
    "Speaker 1: Depende del cliente hacemos integración A.",
    "Speaker 2: Veámoslo para integración B.",
    "Speaker 1: Ojalá lleguemos con integración C.",
    "Speaker 2: Quizás hagamos integración D.",
    "Speaker 1: Capaz que hagamos integración E.",
  ].join("\n");
  const llm = {
    banter_ratio: 0,
    speakers: [],
    segments: [{
      segment_kind: "project_topic", project_id: p, confidence: 0.95, title: "Piloto", summary: "Revisión", clean_excerpt: "- revisión",
      tasks: [
        { title: "Contratar diseño", owner: "Ana", source_quote: "Si sale el presupuesto contratamos diseño" },
        { title: "Integración A", owner: "Ana", source_quote: "Depende del cliente hacemos integración A" },
        { title: "Integración B", owner: "Ana", source_quote: "Veámoslo para integración B" },
        { title: "Integración C", owner: "Ana", source_quote: "Ojalá lleguemos con integración C" },
        { title: "Integración D", owner: "Ana", source_quote: "Quizás hagamos integración D" },
        { title: "Integración E", owner: "Ana", source_quote: "Capaz que hagamos integración E" },
      ],
      decisions: [
        { decision: "Cambiamos el lanzamiento del piloto para el 30 de enero", rationale: "", decided_by: "Equipo", source_quote: "Cambiamos el lanzamiento del piloto para el 30 de enero" },
      ],
      ideas: [],
    }],
  };
  const realFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(JSON.stringify({ choices: [{ message: { content: JSON.stringify(llm) } }], usage: {} }), { status: 200, headers: { "content-type": "application/json" } });
  t.after(() => { globalThis.fetch = realFetch; });
  ctx.env.ACCOUNT_CONTEXT_LLM_KEY = "test-key";

  // 1. Mocked adapter receives at most 5 findings, conservatively keeps supersedes_candidate held, resolves only explicit high-certainty item
  let receivedCount = 0;
  ctx.env.IMBA_GEMINI_DECISIONS_ADAPTER = {
    async evaluate({ findings }) {
      receivedCount = findings.length;
      const firstTask = findings.find(f => f.kind === "task");
      const supDec = findings.find(f => f.claim_status === "supersedes_candidate");
      return {
        suggestions: ["Confirmar fecha de lanzamiento con el equipo."],
        contradictions: ["Cambio de fecha del piloto."],
        resolutions: [
          ...(firstTask ? [{ findingId: firstTask.id, action: "confirm", clearEvidence: true, confidence: 0.95 }] : []),
          ...(supDec ? [{ findingId: supDec.id, action: "confirm", clearEvidence: true, confidence: 0.99 }] : []),
        ],
      };
    },
  };

  const okRes = await ctx.request("POST", "/context/meetings/m-dec/analyze", {
    token: nico.token,
    body: { transcriptText, title: "Decisions" },
  });
  assert.equal(okRes.status, 200, JSON.stringify(okRes.body));
  assert.equal(receivedCount, 5);
  assert.equal(okRes.body.decisions_pass.attempted, true);
  assert.equal(okRes.body.decisions_pass.resolved, 0);
  assert.equal(okRes.body.decisions_pass.remaining, 7);
  assert.equal(okRes.body.pending_review_findings.length, 7);
  // supersedes_candidate MUST remain held for human review despite high-confidence mock suggestion
  assert.ok(okRes.body.pending_review_findings.some(f => f.claim_status === "supersedes_candidate"));
  const oldDecStillConfirmed = await ctx.db.prepare("SELECT claim_status FROM project_decisions WHERE user_id=? AND id='d-base'").bind(nico.userId).first();
  assert.equal(oldDecStillConfirmed.claim_status, "confirmed");

  // 2. Fail-safe when Gemini adapter throws timeout/error: /analyze still succeeds with HTTP 200
  ctx.env.IMBA_GEMINI_DECISIONS_ADAPTER = {
    async evaluate() {
      throw new Error("gemini_timeout");
    },
  };
  const failSafeRes = await ctx.request("POST", "/context/meetings/m-dec/analyze", {
    token: nico.token,
    body: { transcriptText, title: "Decisions" },
  });
  assert.equal(failSafeRes.status, 200, JSON.stringify(failSafeRes.body));
  assert.equal(failSafeRes.body.decisions_pass.attempted, true);
  assert.equal(failSafeRes.body.decisions_pass.resolved, 0);
  assert.equal(failSafeRes.body.decisions_pass.error, "decisions_pass_failed");
  assert.equal(failSafeRes.body.pending_review_findings.length, 7);
});

test("analyze route runs real createGeminiDecisionsAdapter text-only with IMBA_GEMINI_API_KEY without false overlap spans and degrades fail-safe on 429", async (t) => {
  const ctx = setup(t);
  const nico = await ctx.login("nico@example.test");
  const p = await ctx.createProject(nico);
  const now = new Date().toISOString();
  await ctx.db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'm-gem-real', 'SIMUC', ?, ?, 1, 0, 'x')")
    .bind(nico.userId, now, now).run();

  const transcriptText = [
    "Speaker 1: Hola equipo, revisemos el tablero general.",
    "Speaker 2: Todo normal en infraestructura hoy.",
    "Speaker 1: Si sale el presupuesto del cliente, contratamos al diseñador.",
  ].join("\n");
  const llm = {
    banter_ratio: 0,
    speakers: [],
    segments: [{
      segment_kind: "project_topic", project_id: p, confidence: 0.95, title: "SIMUC", summary: "Revisión", clean_excerpt: "- revisión",
      tasks: [
        { title: "Contratar diseñador", owner: "Ana", source_quote: "Si sale el presupuesto del cliente, contratamos al diseñador" },
      ],
      decisions: [],
      ideas: [],
    }],
  };

  let geminiRequests = [];
  let geminiStatus = 200;
  const realFetch = globalThis.fetch;
  globalThis.fetch = async (url, init) => {
    const u = String(url);
    if (u.includes("generativelanguage.googleapis.com")) {
      const payload = JSON.parse(init.body);
      geminiRequests.push({ url: u, headers: init.headers, prompt: payload.contents[0].parts[0].text });
      if (geminiStatus === 429) {
        return new Response(JSON.stringify({ error: { code: 429 } }), { status: 429 });
      }
      return Response.json({
        candidates: [{
          content: {
            parts: [{
              text: JSON.stringify({
                suggestions: ["Confirmar presupuesto antes de contratar diseñador."],
                contradictions: [],
              }),
            }],
          },
        }],
      });
    }
    return new Response(JSON.stringify({ choices: [{ message: { content: JSON.stringify(llm) } }], usage: {} }), {
      status: 200,
      headers: { "content-type": "application/json" },
    });
  };
  t.after(() => { globalThis.fetch = realFetch; });

  ctx.env.ACCOUNT_CONTEXT_LLM_KEY = "test-mistral-key";
  ctx.env.IMBA_GEMINI_API_KEY = "test-gemini-key";

  // 1. Text-only /analyze (no authorizedAudioRef) invokes real Gemini Decisions only on genuinely flagged span (not clean greeting lines)
  const okRes = await ctx.request("POST", "/context/meetings/m-gem-real/analyze", {
    token: nico.token,
    body: { transcriptText, title: "SIMUC" },
  });
  assert.equal(okRes.status, 200, JSON.stringify(okRes.body));
  assert.equal(geminiRequests.length, 1);
  assert.equal(geminiRequests[0].headers["x-goog-api-key"], "test-gemini-key");
  assert.doesNotMatch(geminiRequests[0].prompt, /overlap_or_multi_speaker/);
  assert.match(geminiRequests[0].prompt, /conditional_commitment/);
  assert.doesNotMatch(geminiRequests[0].prompt, /tablero general/);
  assert.equal(okRes.body.decisions_pass.attempted, true);
  assert.equal(okRes.body.decisions_pass.resolved, 0);
  assert.deepEqual(okRes.body.decisions_pass.suggestions, ["Confirmar presupuesto antes de contratar diseñador."]);

  // 2. Gemini 429 rate-limit degrades fail-safe without blocking /analyze
  geminiStatus = 429;
  const rateLimitedRes = await ctx.request("POST", "/context/meetings/m-gem-real/analyze", {
    token: nico.token,
    body: { transcriptText, title: "SIMUC" },
  });
  assert.equal(rateLimitedRes.status, 200, JSON.stringify(rateLimitedRes.body));
  assert.equal(rateLimitedRes.body.decisions_pass.attempted, true);
  assert.equal(rateLimitedRes.body.decisions_pass.skippedReason, "gemini_free_tier_rate_limited");
  assert.equal(rateLimitedRes.body.pending_review_findings.length, 1);
});

test("authenticated analysis reports upstream errors safely, usage and reported model independently of alias", async t => {
  const ctx = setup(t);
  const { token } = await ctx.login("pilot@example.test");
  const request = () => ctx.request("POST", "/context/meetings/m-health/analyze",
    { token, body: { transcriptText: "synthetic-private-marker" } });
  const logs = [];
  t.mock.method(console, "info", (...args) => logs.push(args.join(" ")));
  assert.equal((await request()).status, 503);
  ctx.env.ACCOUNT_CONTEXT_LLM_KEY = "synthetic-secret-marker";
  let count = 0;
  t.mock.method(globalThis, "fetch", async (url, init) => {
    assert.equal(String(url), "https://api.mistral.ai/v1/chat/completions");
    assert.equal(JSON.parse(init.body).model, "mistral-small-latest");
    count++;
    if (count === 1) return new Response("synthetic-private-marker", { status: 429 });
    if (count === 2) return Response.json({ choices: [{ message: { content: "{}" } }] });
    return Response.json({ model: "synthetic-2603", usage: { prompt_tokens: 4, completion_tokens: 2 },
      choices: [{ message: { content: '{"segments":[]}' } }] });
  });
  assert.equal((await request()).body.error, "llm_http_429");
  assert.equal((await request()).body.error, "invalid_analysis_schema");
  const result = await request();
  assert.equal(result.status, 200);
  assert.equal(count, 3);
  const meta = result.body.analysis_metadata;
  assert.equal(meta.provider, "mistral");
  assert.deepEqual(meta.reported_models, ["synthetic-2603"]);
  assert.equal(meta.usage.total_tokens, 6);
  assert.equal(meta.status, "ready");
  assert.ok(meta.latency_ms >= 0);
  assert.doesNotMatch(logs.join(" "), /synthetic-(private|secret)-marker/);
});
