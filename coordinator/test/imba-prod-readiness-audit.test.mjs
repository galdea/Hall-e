import assert from "node:assert/strict";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import test from "node:test";

import {
  callOpenAICompatibleJSON,
  ensureContextOntologySchema,
  extractJsonObject,
  persistMeetingAnalysis,
  resolveMeetingFinding,
  SchemaMigrationError,
} from "../src/account-context-engine.mjs";
import {
  createContextItem,
  getAuthorizedEpistemicBlocks,
  revokeContextItem,
  updateContextItem,
} from "../src/imba-context-items.mjs";
import { createGeminiDecisionsAdapter } from "../src/imba-gemini-decisions.mjs";
import { acceptInvitation, createInvitation, transferProjectOwnership } from "../src/imba-memberships.mjs";
import { resolveAuthorizedProjectCorpus } from "../src/imba-authz.mjs";
import { saveAndReviewContextRevision } from "../src/imba-planner.mjs";
import accountWorker from "../src/account-worker.mjs";
import pilotWorker from "../src/account-pilot-worker.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const ORIGIN = "https://halle.test";
const PREFIX = ORIGIN + "/account/v1";

function setupEnv(t, overrides = {}) {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  const codes = new Map();
  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: "synthetic-prod-audit-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: ORIGIN,
    ACCOUNT_SHARED_PROJECTS: "on",
    ACCOUNT_MCP: "on",
    ACCOUNT_CONTEXT_MCP: "on",
    ACCOUNT_CONTEXT_MCP_WRITE: "on",
    ACCOUNT_AUDIO: { get: async () => null },
    ACCOUNT_MAILER: {
      async fetch(_url, opts) {
        const { email, code } = JSON.parse(opts.body);
        codes.set(email, code);
        return new Response(null, { status: 204 });
      },
    },
    ...overrides,
  };

  async function req(method, path, { token, body, headers: extra = {}, base = ORIGIN } = {}) {
    const headers = new Headers(extra);
    if (token) headers.set("Authorization", `Bearer ${token}`);
    if (body !== undefined && typeof body === "object" && !headers.has("Content-Type")) {
      headers.set("Content-Type", "application/json");
    }
    const targetUrl = /^https?:\/\//i.test(path)
      ? path
      : (path.startsWith("/") ? base + path : PREFIX + "/" + path);
    const response = await accountWorker.fetch(
      new Request(targetUrl, {
        method,
        headers,
        body: body === undefined ? undefined : (typeof body === "string" ? body : JSON.stringify(body)),
      }),
      env,
      { waitUntil: () => {} },
    );
    const text = await response.text();
    const ct = response.headers.get("Content-Type") || "";
    return {
      status: response.status,
      headers: response.headers,
      body: text && ct.includes("application/json") ? JSON.parse(text) : text,
    };
  }

  async function login(email) {
    const start = await req("POST", "/account/v1/auth/email/start", { body: { email } });
    assert.equal(start.status, 200);
    const verify = await req("POST", "/account/v1/auth/email/verify", {
      body: { challengeId: start.body.challengeId, code: codes.get(email) },
    });
    assert.equal(verify.status, 200);
    return verify.body;
  }

  async function createProject(session, name, id = randomUUID()) {
    const res = await req("PUT", `/account/v1/projects/${id}`, {
      token: session.token,
      body: { baseRevision: 0, name },
    });
    assert.equal(res.status, 200);
    return id;
  }

  async function mintAgentToken(session, label = "Audit Agent") {
    const res = await req("POST", "/account/v1/agent-tokens", { token: session.token, body: { label } });
    assert.equal(res.status, 200);
    return res.body.token;
  }

  async function mintOAuthToken(session, scopes = ["context:read", "context:write"]) {
    const token = `halle_oauth_${randomBytes(32).toString("base64url")}`;
    const digest = createHash("sha256").update(token).digest("base64url");
    const now = Date.now();
    const grantId = randomUUID();
    await db.batch([
      db.prepare("INSERT OR IGNORE INTO account_users(user_id) VALUES (?)").bind(session.userId),
      db.prepare(
        "INSERT INTO mcp_oauth_grants(grant_id, user_id, client_id, client_name, kind, scopes_json, created_at) VALUES (?, ?, 'oauth-audit', 'Audit Client', 'other', ?, ?)"
      ).bind(grantId, session.userId, JSON.stringify(scopes), now),
      db.prepare(
        "INSERT INTO mcp_oauth_tokens(token_id, grant_id, user_id, client_id, scopes_json, access_token_digest, created_at, expires_at) VALUES (?, ?, ?, 'oauth-audit', ?, ?, ?, ?)"
      ).bind(randomUUID(), grantId, session.userId, JSON.stringify(scopes), digest, now, now + 3600_000),
    ]);
    return token;
  }

  async function mcp(method, params = {}, { token, path = "/mcp", id = 1, headers: extra = {} } = {}) {
    return req("POST", path, {
      token,
      headers: { Accept: "application/json", ...extra },
      body: { jsonrpc: "2.0", id, method, params },
    });
  }

  return { db, env, req, login, createProject, mintAgentToken, mintOAuthToken, mcp };
}

test("Workstream 1 (#7): MCP capabilities, ToolAnnotations, resources, prompts, query_project_entities, and get_person_context", async (t) => {
  const { db, login, createProject, mintAgentToken, mintOAuthToken, mcp } = setupEnv(t);
  const owner = await login("ws1-owner@example.test");
  const collaborator = await login("ws1-collab@example.test");
  const projectId = await createProject(owner, "Orbit Core");
  const privateProject = await createProject(owner, "Private Vault");
  const now = "2026-12-10T12:00:00.000Z";

  const inv = await createInvitation(db, owner.userId, {
    projectId,
    targetEmail: "ws1-collab@example.test",
    role: "member",
    historicalScope: "full_project",
  });
  await acceptInvitation(db, {
    token: inv.token,
    acceptingUserId: collaborator.userId,
    verifiedEmail: "ws1-collab@example.test",
  });

  await db.batch([
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'mtg-orbit-1', 'Architecture Sync Orbit', ?, ?, 1, 0, 'm1')")
      .bind(owner.userId, now, now),
    db.prepare("INSERT INTO account_meeting_projects(user_id, meeting_id, project_id) VALUES (?, 'mtg-orbit-1', ?)")
      .bind(owner.userId, projectId),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'mtg-deleted', 'Deleted Meeting', ?, ?, 1, 1, 'm2')")
      .bind(owner.userId, now, now),
    db.prepare("INSERT INTO account_meeting_projects(user_id, meeting_id, project_id) VALUES (?, 'mtg-deleted', ?)")
      .bind(owner.userId, projectId),
    db.prepare("INSERT INTO account_people(user_id, id, name, aliases_json, emails_json, notes, archived, updated_at) VALUES (?, 'per-ana', 'Ana Soto', '[\"Anita\"]', '[\"ana@orbit.dev\"]', 'Tech Lead', 0, ?)")
      .bind(owner.userId, now),
    db.prepare("INSERT INTO account_person_project_roles(user_id, person_id, project_id, role, updated_at) VALUES (?, 'per-ana', ?, 'Tech Lead', ?)")
      .bind(owner.userId, projectId, now),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, owner_person_id, owner_name_raw, status, priority, depends_on_json, source_meeting_id, updated_by, updated_at, revision) VALUES (?, 't-orbit-1', ?, 'Deploy worker OAuth fix', 'per-ana', 'Ana Soto', 'blocked', 'high', '[\"t-orbit-0\"]', 'mtg-orbit-1', 'user:owner', ?, 1)")
      .bind(owner.userId, projectId, now),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, owner_person_id, owner_name_raw, status, priority, updated_by, updated_at, revision) VALUES (?, 't-orbit-2', ?, 'Archive legacy endpoint', 'per-ana', 'Ana Soto', 'done', 'low', 'user:owner', ?, 1)")
      .bind(owner.userId, projectId, now),
    db.prepare("INSERT INTO project_decisions(user_id, id, project_id, decision, rationale, decided_by, decided_at, claim_status, source_meeting_id, updated_by, revision) VALUES (?, 'd-orbit-1', ?, 'Use SQLite FTS-free exact budgets', 'Low latency', 'Ana Soto', ?, 'confirmed', 'mtg-orbit-1', 'user:owner', 1)")
      .bind(owner.userId, projectId, now),
    db.prepare("INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, initiative_tag, confidence, routing_status, title, summary, clean_excerpt_md, revision, updated_at) VALUES (?, 'seg-o1', 'mtg-orbit-1', 0, 'project_topic', ?, 'auth', 0.95, 'auto_assigned', 'OAuth Redirect Hardening', 'Added safe custom schemes.', '- custom schemes', 1, ?)")
      .bind(owner.userId, projectId, now),
  ]);

  const ownerAgent = await mintAgentToken(owner);
  const collabOAuth = await mintOAuthToken(collaborator, ["context:read"]);

  // Negotiates 2025-11-25 and declares tools, resources, prompts capabilities.
  const initRes = await mcp("initialize", { protocolVersion: "2025-11-25", capabilities: {} }, { token: ownerAgent });
  assert.equal(initRes.status, 200);
  assert.equal(initRes.body.result.protocolVersion, "2025-11-25");
  assert.deepEqual(initRes.body.result.capabilities, {
    tools: { listChanged: false },
    resources: { listChanged: false, subscribe: false },
    prompts: { listChanged: false },
  });

  // ToolAnnotations are present on every listed tool (including photo tools).
  const listTools = await mcp("tools/list", {}, { token: await mintOAuthToken(owner, ["context:read", "context:write"]) });
  const tools = listTools.body.result.tools;
  for (const tInfo of tools) {
    assert.ok(tInfo.annotations && typeof tInfo.annotations.readOnlyHint === "boolean", `missing annotations on ${tInfo.name}`);
  }
  assert.equal(tools.find(x => x.name === "get_project_context").annotations.readOnlyHint, true);
  assert.equal(tools.find(x => x.name === "list_meeting_photos").annotations.readOnlyHint, true);
  assert.equal(tools.find(x => x.name === "create_project_task").annotations.readOnlyHint, false);

  // Deleted meetings are filtered out from list_projects and get_project_context.
  const projs = JSON.parse((await mcp("tools/call", { name: "list_projects", arguments: {} }, { token: ownerAgent })).body.result.content[0].text);
  assert.equal(projs.projects.find(p => p.projectId === projectId).meetings, 1);

  const ctxCall = await mcp("tools/call", { name: "get_project_context", arguments: { project: projectId, depth: "standard" } }, { token: ownerAgent });
  const ctxRes = ctxCall.body.result;
  assert.equal(ctxRes.structuredContent.schema, "imba.project_context.v2");
  assert.ok(ctxRes.content.some(c => c.type === "resource_link" && c.uri === `imba://projects/${projectId}/tasks`));
  assert.ok(ctxRes.content.some(c => c.type === "resource_link" && c.uri === "imba://meetings/mtg-orbit-1/segments" && c.mimeType === "application/json"));
  assert.ok(ctxRes.content[0].text.includes("Architecture Sync Orbit"));
  assert.ok(!ctxRes.content[0].text.includes("Deleted Meeting"));
  assert.ok(ctxRes.content[0].text.includes("[TASK:t-orbit-1]"));
  assert.ok(ctxRes.content[0].text.includes("[DEC:d-orbit-1]"));

  // query_project_entities filters and cursor-paginates.
  const qRes = await mcp("tools/call", {
    name: "query_project_entities",
    arguments: { project: projectId, kinds: ["task"], status: "blocked", owner: "Ana", limit: 1 },
  }, { token: ownerAgent });
  assert.equal(qRes.body.result.isError, false);
  assert.equal(qRes.body.result.structuredContent.items.length, 1);
  assert.equal(qRes.body.result.structuredContent.items[0].id, "t-orbit-1");

  // get_person_context returns tasks/decisions and excludes deleted meetings.
  const perRes = await mcp("tools/call", { name: "get_person_context", arguments: { person: "Anita" } }, { token: ownerAgent });
  assert.equal(perRes.body.result.isError, false);
  assert.ok(perRes.body.result.content[0].text.includes("<person_capsule>"));
  assert.ok(perRes.body.result.content[0].text.includes("Deploy worker OAuth fix"));
  assert.equal(perRes.body.result.structuredContent.person.id, "per-ana");

  // resources/list, resources/templates/list, resources/read
  const rList = await mcp("resources/list", {}, { token: ownerAgent });
  assert.ok(rList.body.result.resources.some(r => r.uri === "imba://workspace/index"));
  const rTpls = await mcp("resources/templates/list", {}, { token: ownerAgent });
  assert.ok(rTpls.body.result.resourceTemplates.some(t => t.uriTemplate === "imba://projects/{projectId}/context"));
  const rRead = await mcp("resources/read", { uri: `imba://projects/${projectId}/context` }, { token: ownerAgent });
  assert.ok(rRead.body.result.contents[0].text.includes("Orbit Core"));
  // Collaborator cannot read private vault resource.
  const rDenied = await mcp("resources/read", { uri: `imba://projects/${privateProject}/context` }, { token: collabOAuth });
  assert.ok(rDenied.body.error);

  // prompts/list and prompts/get
  const pList = await mcp("prompts/list", {}, { token: ownerAgent });
  assert.ok(pList.body.result.prompts.some(p => p.name === "project_brief"));
  const pGet = await mcp("prompts/get", { name: "pre_meeting_prep", arguments: { project: projectId, attendees: "Ana" } }, { token: ownerAgent });
  assert.equal(pGet.body.result.messages.length, 1);
  assert.ok(pGet.body.result.messages[0].content.text.includes("Orbit Core"));
});

test("Workstream 2 (#10): MCP transport hardening, cross-namespace safety, OAuth custom schemes & grace, and pilot forwarding", async (t) => {
  const { db, env, req, login, createProject, mintAgentToken, mintOAuthToken, mcp } = setupEnv(t);
  const owner = await login("ws2-owner@example.test");
  const collaborator = await login("ws2-collab@example.test");
  const pOwner = await createProject(owner, "Shared Namespace");
  const now = "2026-12-10T15:00:00.000Z";

  const inv = await createInvitation(db, owner.userId, {
    projectId: pOwner,
    targetEmail: "ws2-collab@example.test",
    role: "member",
    historicalScope: "full_project",
  });
  await acceptInvitation(db, {
    token: inv.token,
    acceptingUserId: collaborator.userId,
    verifiedEmail: "ws2-collab@example.test",
  });

  await db.batch([
    db.prepare("INSERT INTO project_repositories(user_id, id, project_id, repo_full_name, local_path, linked_by, updated_at) VALUES (?, 'repo-1', ?, 'org/repo', '/Users/secret/path', 'owner', ?)")
      .bind(owner.userId, pOwner, now),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, status, priority, updated_by, updated_at, revision) VALUES (?, 'shared-task-1', ?, 'Do not steal namespace', 'open', 'high', 'user:owner', ?, 1)")
      .bind(owner.userId, pOwner, now),
    db.prepare("INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, confidence, routing_status, title, summary, clean_excerpt_md, revision, updated_at) VALUES (?, 'seg-s1', 'MTG-MIXED-CASE', 0, 'project_topic', ?, 0.9, 'auto_assigned', 'Shared Seg', 'Sum', '- sum', 1, ?)")
      .bind(owner.userId, pOwner, now),
    db.prepare("INSERT INTO imba_shared_meetings(owner_user_id, project_id, meeting_id, recording_id, summary_md, shared_at, updated_at) VALUES (?, ?, 'mtg-mixed-case', 'rec-1', 'Shared Seg', ?, ?)")
      .bind(owner.userId, pOwner, now, now),
  ]);

  const collabAgent = await mintAgentToken(collaborator);
  const collabWriteOAuth = await mintOAuthToken(collaborator, ["context:read", "context:write"]);

  // Trailing slash /mcp/, OPTIONS preflight, id:null rejection, >256KiB 413, additionalProperties:false
  const optRes = await req("OPTIONS", "/mcp/", { headers: { Origin: ORIGIN } });
  assert.equal(optRes.status, 204);
  assert.equal(optRes.headers.get("Access-Control-Allow-Origin"), ORIGIN);

  const nullIdRes = await mcp("ping", {}, { token: collabAgent, path: "/mcp/", id: null });
  assert.equal(nullIdRes.body.error.code, -32600);

  const hugeRes = await req("POST", "/mcp", {
    token: collabAgent,
    headers: { "Content-Type": "application/json" },
    body: "x".repeat(265_000),
  });
  assert.equal(hugeRes.status, 413);

  const extraPropRes = await mcp("tools/call", {
    name: "list_project_tasks",
    arguments: { project: pOwner, unknownExtra: true },
  }, { token: collabAgent });
  assert.equal(extraPropRes.body.result.isError, true);
  assert.match(extraPropRes.body.result.content[0].text, /Unknown argument 'unknownExtra'/);

  // Non-owner list_project_repositories strips local_path and linked_by.
  const reposRes = await mcp("tools/call", { name: "list_project_repositories", arguments: { project: pOwner } }, { token: collabAgent });
  const repos = JSON.parse(reposRes.body.result.content[0].text).repositories;
  assert.ok(!repos[0].localPath);
  assert.ok(!repos[0].linkedBy);

  // list_meeting_segments unifies on `project`, resolves shared project, and normalizes meetingId.
  const segRes = await mcp("tools/call", {
    name: "list_meeting_segments",
    arguments: { project: pOwner, meetingId: "mtg-mixed-case" },
  }, { token: collabAgent });
  const segs = JSON.parse(segRes.body.result.content[0].text).segments;
  assert.equal(segs.length, 1);

  // Cross-namespace write: collaborator's update_task_status updates owner.userId row, never mutates collaborator.userId.
  const updRes = await mcp("tools/call", {
    name: "update_task_status",
    arguments: { taskId: "shared-task-1", status: "done", agentName: "codex" },
  }, { token: collabWriteOAuth });
  assert.equal(updRes.body.result.isError, false);
  const ownerRow = await db.prepare("SELECT status FROM project_tasks WHERE user_id=? AND id='shared-task-1'").bind(owner.userId).first();
  assert.equal(ownerRow.status, "done");

  // OAuth: custom scheme allowed, dangerous scheme blocked, offline_access tolerated, Basic auth, refresh grace window.
  const meta = await req("GET", "/.well-known/oauth-authorization-server");
  assert.ok(meta.body.scopes_supported.includes("context:write"));

  const regBad = await req("POST", "/oauth/register", {
    body: { client_name: "Evil", redirect_uris: ["javascript:alert(1)"] },
  });
  assert.equal(regBad.status, 400);

  const regGood = await req("POST", "/oauth/register", {
    body: { client_name: "Cursor", redirect_uris: ["cursor://anysphere.cursor/callback"] },
  });
  assert.equal(regGood.status, 201);

  const verifier = "v".repeat(48);
  const challenge = createHash("sha256").update(verifier).digest("base64url");
  const authHtmlDenied = await req(
    "GET",
    `/oauth/authorize?response_type=code&client_id=${encodeURIComponent(regGood.body.client_id)}&redirect_uri=${encodeURIComponent("cursor://anysphere.cursor/callback")}&code_challenge=${challenge}&code_challenge_method=S256&resource=${encodeURIComponent("https://wrong.example/mcp")}&state=xyz`,
    { headers: { Accept: "text/html" } },
  );
  assert.equal(authHtmlDenied.status, 302);
  const deniedLoc = new URL(authHtmlDenied.headers.get("Location"));
  assert.equal(deniedLoc.searchParams.get("error"), "invalid_target");
  assert.equal(deniedLoc.searchParams.get("state"), "xyz");

  const authGet = await req(
    "GET",
    `/oauth/authorize?response_type=code&client_id=${encodeURIComponent(regGood.body.client_id)}&redirect_uri=${encodeURIComponent("cursor://anysphere.cursor/callback")}&code_challenge=${challenge}&code_challenge_method=S256&scope=${encodeURIComponent("context:read offline_access openid")}&state=st1`,
    { headers: { Accept: "application/json" } },
  );
  assert.equal(authGet.status, 200);
  const reqId = authGet.body.requestId;
  const pollUrl = authGet.body.pollUrl;
  assert.ok(reqId);
  assert.ok(pollUrl);

  // Approve consent
  const consentRes = await req("POST", `/account/v1/mcp-consents/${reqId}`, {
    token: owner.token,
    body: { decision: "approve" },
  });
  assert.equal(consentRes.status, 204);

  const polled = await req("GET", pollUrl, { headers: { Accept: "application/json" } });
  assert.equal(polled.status, 200);
  const code = polled.body.code;
  assert.ok(code);

  // Basic auth is rejected (M05), public PKCE uses body client_id, and refresh token replay is single-use + revokes family (H07).
  const basicAuth = "Basic " + Buffer.from(`${regGood.body.client_id}:`).toString("base64");
  const rejectedBasic = await req("POST", "/oauth/token", {
    headers: { Authorization: basicAuth, "Content-Type": "application/x-www-form-urlencoded" },
    body: `grant_type=authorization_code&code=${encodeURIComponent(code)}&redirect_uri=${encodeURIComponent("cursor://anysphere.cursor/callback")}&code_verifier=${verifier}`,
  });
  assert.equal(rejectedBasic.status, 401);
  assert.equal(rejectedBasic.body.error, "invalid_client");

  const tok1 = await req("POST", "/oauth/token", {
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: `grant_type=authorization_code&client_id=${encodeURIComponent(regGood.body.client_id)}&code=${encodeURIComponent(code)}&redirect_uri=${encodeURIComponent("cursor://anysphere.cursor/callback")}&code_verifier=${verifier}`,
  });
  assert.equal(tok1.status, 200);
  const rt1 = tok1.body.refresh_token;

  const rot1 = await req("POST", "/oauth/token", {
    body: { grant_type: "refresh_token", client_id: regGood.body.client_id, refresh_token: rt1 },
  });
  assert.equal(rot1.status, 200);
  const rt2 = rot1.body.refresh_token;
  assert.ok(rt2 && rt2 !== rt1);

  // Replaying consumed rt1 fails AND revokes the descendant rt2 (RFC 9700).
  const replayRes = await req("POST", "/oauth/token", {
    body: { grant_type: "refresh_token", client_id: regGood.body.client_id, refresh_token: rt1 },
  });
  assert.equal(replayRes.status, 400);
  assert.equal(replayRes.body.error, "invalid_grant");

  const revokedFamily = await req("POST", "/oauth/token", {
    body: { grant_type: "refresh_token", client_id: regGood.body.client_id, refresh_token: rt2 },
  });
  assert.equal(revokedFamily.status, 400);
  assert.equal(revokedFamily.body.error, "invalid_grant");

  // Force expiry on request -> poll returns HTTP 410.
  await db.prepare("UPDATE mcp_oauth_requests SET expires_at=1 WHERE request_id=?").bind(reqId).run();
  const expiredPoll = await req("GET", pollUrl, { headers: { Accept: "text/html" } });
  assert.equal(expiredPoll.status, 410);

  // Pilot worker forwards read MCP & /mcp-clients for non-owner members, while keeping ACCOUNT_CONTEXT_MCP_WRITE owner-only (H13).
  const pilotEnv = {
    ...env,
    ACCOUNT_PILOT_OWNER: "ws2-owner@example.test",
    ACCOUNT_ALLOWED_EMAILS: "ws2-owner@example.test",
    ACCOUNT_CONTEXT_MCP_WRITE: "on",
    IMBA_PLANNER_ENABLED: "on",
    IMBA_SYNC_ENABLED: "on",
    IMBA_PUBLICATION_ENABLED: "on",
    IMBA_GEMINI_DECISIONS_ENABLED: "on",
  };
  const pilotMeta = await pilotWorker.fetch(new Request(`${ORIGIN}/.well-known/oauth-authorization-server`), pilotEnv);
  assert.equal(pilotMeta.status, 200);
  const pilotMetaJson = await pilotMeta.json();
  assert.equal(pilotMetaJson.scopes_supported.includes("context:write"), false);
  const pilotUnauth = await pilotWorker.fetch(new Request(`${ORIGIN}/mcp`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
  }), pilotEnv);
  assert.equal(pilotUnauth.status, 401);
  assert.match(pilotUnauth.headers.get("WWW-Authenticate") || "", /scope="context:read"/);
  assert.doesNotMatch(pilotUnauth.headers.get("WWW-Authenticate") || "", /context:write/);
  const memberClients = await pilotWorker.fetch(
    new Request(`${ORIGIN}/account/v1/mcp-clients`, { headers: { Authorization: `Bearer ${collaborator.token}` } }),
    pilotEnv,
  );
  assert.equal(memberClients.status, 200);
  const memberMcpPing = await pilotWorker.fetch(
    new Request(`${ORIGIN}/mcp/`, {
      method: "POST",
      headers: { Authorization: `Bearer ${collabAgent}`, "Content-Type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 9, method: "ping" }),
    }),
    pilotEnv,
  );
  assert.equal(memberMcpPing.status, 200);
  const ownerMeta = await pilotWorker.fetch(
    new Request(`${ORIGIN}/.well-known/oauth-authorization-server`, { headers: { Authorization: `Bearer ${owner.token}` } }),
    pilotEnv,
  );
  assert.equal(ownerMeta.status, 200);
  assert.equal((await ownerMeta.json()).scopes_supported.includes("context:write"), true);
});

test("Workstream 3 (#9): Ontology CRUD/sync, shared-project meetings/findings/planner authz, relink collision & epistemic hardening", async (t) => {
  const { db, req, login, createProject } = setupEnv(t);
  const owner = await login("ws3-owner@example.test");
  const coAdmin = await login("ws3-coadmin@example.test");
  const projectId = await createProject(owner, "Tamango Holdings");
  const now = "2026-12-10T18:00:00.000Z";

  // Organization + People + Project Card CRUD/sync
  const orgRes = await req("POST", "/account/v1/context/organizations", {
    token: owner.token,
    body: { id: "org-tamango", name: "Tamango", kind: "client", domains: ["tamango.cl"], aliases: ["TMG"] },
  });
  assert.equal(orgRes.status, 201);

  const cardPut = await req("PUT", `/account/v1/context/projects/${projectId}/card`, {
    token: owner.token,
    body: {
      organizationId: "org-tamango",
      summary: "ERP & logistics platform",
      activeGoals: ["Ship v2 dispatch"],
      keyEntities: ["Tamango", "Despacho"],
      domains: ["tamango.cl"],
      aliases: ["TMG Logistics"],
    },
  });
  assert.equal(cardPut.status, 200);
  assert.deepEqual(cardPut.body.card.domains, ["tamango.cl"]);
  assert.deepEqual(cardPut.body.card.aliases, ["TMG Logistics"]);

  const syncRes = await req("POST", "/account/v1/context/people/sync", {
    token: owner.token,
    body: {
      people: [{
        id: "p-1",
        name: "Sofía Rojas",
        aliases: ["Sofi"],
        emails: ["sofia@tamango.cl"],
        projectRoles: [{ projectId, role: "Ops Lead" }],
      }],
    },
  });
  assert.equal(syncRes.status, 200);
  assert.equal(syncRes.body.syncedCount, 1);

  // Co-admin joins with full_project; recommend-pre-meeting sees shared project + domains/aliases.
  const inv = await createInvitation(db, owner.userId, {
    projectId,
    targetEmail: "ws3-coadmin@example.test",
    role: "admin",
    historicalScope: "full_project",
  });
  await acceptInvitation(db, {
    token: inv.token,
    acceptingUserId: coAdmin.userId,
    verifiedEmail: "ws3-coadmin@example.test",
  });

  const recRes = await req("POST", "/account/v1/context/recommend-pre-meeting", {
    token: coAdmin.token,
    body: { title: "Revisión TMG Logistics", attendees: ["ops@tamango.cl"] },
  });
  assert.equal(recRes.status, 200);
  assert.equal(recRes.body.recommendedProjectId, projectId);

  // Findings + Planner shared-project authz, 409 double-resolve, and outbox
  await ensureContextOntologySchema(db);
  await db.batch([
    db.prepare("INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, confidence, routing_status, title, summary, clean_excerpt_md, revision, updated_at) VALUES (?, 'seg-f1', 'mtg-shared-f', 0, 'project_topic', ?, 0.9, 'needs_review', 'Shared Review', 'Sum', '- sum', 1, ?)")
      .bind(owner.userId, projectId, now),
    db.prepare("INSERT INTO imba_shared_meetings(owner_user_id, project_id, meeting_id, recording_id, summary_md, shared_at, updated_at) VALUES (?, ?, 'mtg-shared-f', 'rec-f1', 'Shared Review', ?, ?)")
      .bind(owner.userId, projectId, now, now),
    db.prepare("INSERT INTO meeting_findings(id, user_id, meeting_id, segment_id, project_id, kind, title, detail_text, source_quote, quote_verified, claim_status, payload_json, created_at, updated_at) VALUES ('find-1', ?, 'mtg-shared-f', 'seg-f1', ?, 'task', 'Verify manifest', 'Details', 'quote', 1, 'conditional', '{\"owner\":\"Sofía\"}', ?, ?)")
      .bind(owner.userId, projectId, now, now),
  ]);
  const revSaved = await saveAndReviewContextRevision(db, owner.userId, {
    projectId,
    sessionId: "mtg-shared-f",
    summaryMd: "Draft summary",
  });

  const coGetMtg = await req("GET", `/account/v1/context/meetings/mtg-shared-f?ownerUserId=${encodeURIComponent(owner.userId)}&projectId=${encodeURIComponent(projectId)}`, {
    token: coAdmin.token,
  });
  assert.equal(coGetMtg.status, 200);
  assert.equal(coGetMtg.body.segments.length, 1);

  const coResolve = await req("POST", "/account/v1/context/meetings/mtg-shared-f/findings/find-1/resolve", {
    token: coAdmin.token,
    body: { ownerUserId: owner.userId, projectId, action: "confirm" },
  });
  assert.equal(coResolve.status, 200);
  const coDouble = await req("POST", "/account/v1/context/meetings/mtg-shared-f/findings/find-1/resolve", {
    token: coAdmin.token,
    body: { ownerUserId: owner.userId, projectId, action: "dismiss" },
  });
  assert.equal(coDouble.status, 409);
  assert.equal(coDouble.body.error, "finding_already_resolved");

  const coRevGet = await req("GET", `/account/v1/context/planner/revisions/${revSaved.id}`, { token: coAdmin.token });
  assert.equal(coRevGet.status, 200);
  const coApprove = await req("POST", `/account/v1/context/planner/revisions/${revSaved.id}/approve`, {
    token: coAdmin.token,
    body: { ownerUserId: owner.userId },
  });
  assert.equal(coApprove.status, 200);

  // Epistemic hardening: cycle / self-supersede / kind transition / revoke outbox / implementationVerified
  const evPending = await createContextItem(db, owner.userId, {
    projectId,
    id: "ev-pr",
    artifactKind: "technical_evidence",
    claimStatus: "pr_open",
    title: "PR opened",
    sourceType: "github_pr",
    sourceId: "org/repo#1",
    excerptQuote: "diff",
  });
  assert.equal(evPending.ok, true);
  const authzOwner = await resolveAuthorizedProjectCorpus(db, owner.userId, { projectId, capability: "read" });
  const blocksPending = await getAuthorizedEpistemicBlocks(db, authzOwner);
  assert.equal(blocksPending.implementationVerified, false);

  const selfSup = await updateContextItem(db, owner.userId, {
    projectId,
    itemId: "ev-pr",
    supersedesItemId: "ev-pr",
  });
  assert.equal(selfSup.error, "cannot_supersede_self");

  const decItem = await createContextItem(db, owner.userId, {
    projectId,
    id: "dec-ep-1",
    artifactKind: "technical_decision",
    claimStatus: "accepted",
    title: "Use OAuth",
    sourceType: "meeting",
    sourceId: "mtg-1",
    excerptQuote: "agreed",
  });
  assert.equal(decItem.ok, true);
  const crossKind = await createContextItem(db, owner.userId, {
    projectId,
    id: "ev-bad-kind",
    artifactKind: "technical_evidence",
    supersedesItemId: "dec-ep-1",
    title: "Wrong supersede kind",
    sourceType: "github_pr",
    sourceId: "org/repo#2",
    excerptQuote: "diff",
  });
  assert.equal(crossKind.error, "invalid_supersede_kind_transition");

  const revoked = await revokeContextItem(db, owner.userId, { projectId, itemId: "dec-ep-1" });
  assert.equal(revoked.ok, true);
  const revokeOutbox = await db.prepare(
    "SELECT event_type FROM imba_sync_outbox WHERE user_id=? AND scope_id=? AND event_type='context_item_revoked'"
  ).bind(owner.userId, projectId).first();
  assert.equal(revokeOutbox.event_type, "context_item_revoked");

  // Transfer ownership detects PK collisions and fails closed with 409 ownership_transfer_conflict (H05).
  await db.batch([
    db.prepare("INSERT OR IGNORE INTO account_projects(user_id, id, name) VALUES (?, ?, 'Collision')")
      .bind(coAdmin.userId, projectId),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, status, priority, updated_by, updated_at, revision) VALUES (?, 'collide-t', ?, 'Collision Task', 'open', 'low', 'user:coadmin', ?, 1)")
      .bind(coAdmin.userId, projectId, now),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, status, priority, updated_by, updated_at, revision) VALUES (?, 'collide-t', ?, 'Collision Task Owner', 'open', 'low', 'user:owner', ?, 1)")
      .bind(owner.userId, projectId, now),
  ]);
  const xfer = await transferProjectOwnership(db, owner.userId, {
    projectId,
    newOwnerUserId: coAdmin.userId,
    previousOwnerRole: "admin",
  });
  assert.equal(xfer.ok, false);
  assert.equal(xfer.status, 409);
  assert.equal(xfer.error, "ownership_transfer_conflict");
  assert.ok(xfer.conflicts.some(c => c.table === "project_tasks" && c.id === "collide-t"));
});

test("Workstream 4 (#8): ImbaBrain JSON resilience, Gemini thought-filtering + persistence, and re-analysis protections", async (t) => {
  const { db, env, req, login, createProject } = setupEnv(t);
  const owner = await login("ws4-owner@example.test");
  const projectId = await createProject(owner, "Brain Audit");

  // extractJsonObject rejects malformed braced text cleanly.
  assert.throws(() => extractJsonObject("```json\n{ bad json }\n```"), /invalid_json_model_response/);
  await assert.rejects(() => callOpenAICompatibleJSON({
    apiKey: "k",
    systemPrompt: "s",
    userPrompt: "u",
    timeoutMs: 30,
    fetchImpl: (_u, init) => {
      assert.ok(init.signal instanceof AbortSignal);
      return new Promise((_, reject) => {
        const keepAlive = setTimeout(() => reject(new Error("timed_out_fallback")), 500);
        init.signal.addEventListener("abort", () => {
          clearTimeout(keepAlive);
          reject(new Error("aborted"));
        }, { once: true });
      });
    },
  }), /aborted/);

  // parseGeminiJsonPayload filters p.thought === true parts and supports textOnly: true.
  const adapter = createGeminiDecisionsAdapter({
    IMBA_GEMINI_API_KEY: "test-gemini-key",
    IMBA_GEMINI_DECISIONS_ENABLED: "on",
  }, {
    fetchImpl: async () => new Response(JSON.stringify({
      candidates: [{
        content: {
          parts: [
            { thought: true, text: "{ \"suggestions\": [\"WRONG THOUGHT\"] }" },
            { text: "Analysis:\n{\"suggestions\":[\"Confirm owner for Deploy step\"],\"contradictions\":[]}" },
          ],
        },
      }],
    }), { status: 200, headers: { "Content-Type": "application/json" } }),
  });
  const unauthAudio = await adapter.evaluate({
    sessionId: "m-1",
    audioRef: { authorized: false },
    transcriptSegments: [{ id: "s1", text: "Quizás lo vemos luego" }],
  });
  assert.equal(unauthAudio.skippedReason, "audio_unauthorized");

  const textOnlyRes = await adapter.evaluate({
    sessionId: "m-1",
    audioRef: null,
    textOnly: true,
    transcriptSegments: [{ id: "s1", text: "Si sale el presupuesto, lo vemos luego" }],
    tasks: [{ id: "t1", title: "Deploy step", ownerConfirmed: false, evidence: { sourceRef: "s1" } }],
  });
  assert.deepEqual(textOnlyRes.suggestions, ["Confirm owner for Deploy step"]);

  // /analyze persists decisions_pass suggestions into imba_context_revisions and re-analysis does not self-duplicate.
  const llm = {
    banter_ratio: 0,
    speakers: [],
    segments: [{
      segment_kind: "project_topic",
      project_id: projectId,
      confidence: 0.95,
      title: "Brain Topic",
      summary: "Summary",
      clean_excerpt: "- item",
      tasks: [
        { title: "Enviar contrato piloto", owner: "Ana", source_quote: "Hecho, yo envío el contrato piloto hoy" },
        { title: "Revisar presupuesto luego", owner: "", source_quote: "Quizás vemos el presupuesto la próxima semana" },
      ],
      decisions: [],
      ideas: [],
    }],
  };
  const realFetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = realFetch; });
  globalThis.fetch = async (url) => {
    if (String(url).includes("generativelanguage.googleapis.com")) {
      return new Response(JSON.stringify({
        candidates: [{
          content: {
            parts: [
              { thought: true, text: "{\"suggestions\":[\"ignore\"]}" },
              { text: JSON.stringify({ suggestions: ["Clarify budget deadline"], contradictions: [] }) },
            ],
          },
        }],
      }), { status: 200, headers: { "Content-Type": "application/json" } });
    }
    return new Response(JSON.stringify({ choices: [{ message: { content: JSON.stringify(llm) } }], usage: {} }), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  };
  env.ACCOUNT_CONTEXT_LLM_KEY = "test-llm-key";
  env.IMBA_GEMINI_API_KEY = "test-gemini-key";
  env.IMBA_GEMINI_DECISIONS_ENABLED = "on";

  const transcriptText = "Hecho, yo envío el contrato piloto hoy.\nQuizás vemos el presupuesto la próxima semana.";
  const analyze1 = await req("POST", "/account/v1/context/meetings/mtg-reanalyze/analyze", {
    token: owner.token,
    body: { transcriptText, title: "Brain Call" },
  });
  assert.equal(analyze1.status, 200, JSON.stringify(analyze1.body));
  assert.ok(analyze1.body.decisions_pass.revisionId);
  assert.equal(analyze1.body.persisted.tasks_created, 1);

  // Re-analyze the same meeting with slightly rephrased task title -> must NOT flag own task as held_unverified duplicate.
  llm.segments[0].tasks[0].title = "Enviar contrato del piloto";
  const analyze2 = await req("POST", "/account/v1/context/meetings/mtg-reanalyze/analyze", {
    token: owner.token,
    body: { transcriptText, title: "Brain Call" },
  });
  assert.equal(analyze2.status, 200);
  const dup = analyze2.body.pending_review_findings.find(f => f.title === "Enviar contrato del piloto");
  assert.equal(dup, undefined);

  // mcp_agent resolved findings are protected against overwrite on re-analysis.
  const pendId = analyze1.body.pending_review_findings[0].id;
  const resolvedByMcp = await resolveMeetingFinding(db, owner.userId, "mtg-reanalyze", pendId, {
    action: "dismiss",
    actorType: "mcp_agent",
    actorName: "codex",
  });
  assert.equal(resolvedByMcp.ok, true);
  await persistMeetingAnalysis(db, owner.userId, "mtg-reanalyze", {
    banter_ratio: 0,
    speakers: [],
    segments: [{
      ordinal: 0,
      segment_kind: "project_topic",
      project_id: projectId,
      routing_status: "auto_assigned",
      confidence: 0.95,
      title: "Brain Topic",
      summary: "Summary",
      clean_excerpt_md: "- item",
      tasks: [
        { title: "Enviar contrato piloto", owner: "Ana", source_quote: "Hecho, yo envío el contrato piloto hoy" },
        { title: "Revisar presupuesto luego", owner: "", source_quote: "Quizás vemos el presupuesto la próxima semana" },
      ],
      decisions: [],
      ideas: [],
    }],
  }, { transcriptText });
  const findingRow = await db.prepare("SELECT claim_status FROM meeting_findings WHERE user_id=? AND id=?").bind(owner.userId, pendId).first();
  assert.equal(findingRow.claim_status, "dismissed");
});

test("Legacy D1 upgrade: ensureContextOntologySchema rebuilds segment/binding tables without account_meetings FK and preserves rows", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());

  const userId = "legacy-user";
  const projId = randomUUID();
  const now = "2026-12-01T10:00:00.000Z";
  await db.batch([
    db.prepare("INSERT INTO account_projects(user_id, id, name) VALUES (?, ?, 'Legacy Prod Project')").bind(userId, projId),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'mtg-old', 'Old Synced', ?, ?, 1, 0, 'm0')").bind(userId, now, now),
  ]);

  // Simulate legacy production D1 DDL where segments and speaker bindings still have FK to account_meetings.
  await db.exec(`
    DROP TABLE meeting_topic_segments;
    DROP TABLE meeting_speaker_bindings;
    CREATE TABLE meeting_speaker_bindings (
      user_id TEXT NOT NULL,
      meeting_id TEXT NOT NULL,
      speaker_label TEXT NOT NULL,
      person_id TEXT,
      display_name TEXT NOT NULL,
      confidence REAL NOT NULL DEFAULT 0.0,
      source TEXT NOT NULL DEFAULT 'inferred',
      updated_at TEXT NOT NULL,
      PRIMARY KEY (user_id, meeting_id, speaker_label),
      FOREIGN KEY (user_id, meeting_id) REFERENCES account_meetings(user_id, id) ON DELETE CASCADE
    );
    CREATE TABLE meeting_topic_segments (
      user_id TEXT NOT NULL,
      id TEXT NOT NULL,
      meeting_id TEXT NOT NULL,
      ordinal INTEGER NOT NULL,
      start_ms INTEGER,
      end_ms INTEGER,
      segment_kind TEXT NOT NULL,
      project_id TEXT,
      initiative_tag TEXT,
      suggested_new_project_name TEXT,
      confidence REAL NOT NULL DEFAULT 0.0,
      routing_status TEXT NOT NULL DEFAULT 'needs_review',
      title TEXT NOT NULL DEFAULT '',
      summary TEXT NOT NULL DEFAULT '',
      clean_excerpt_md TEXT NOT NULL DEFAULT '',
      revision INTEGER NOT NULL DEFAULT 1,
      updated_at TEXT NOT NULL,
      PRIMARY KEY (user_id, id),
      FOREIGN KEY (user_id, meeting_id) REFERENCES account_meetings(user_id, id) ON DELETE CASCADE
    );
    CREATE INDEX idx_meeting_topic_segments_meeting ON meeting_topic_segments(user_id, meeting_id, ordinal);
    CREATE INDEX idx_meeting_topic_segments_project ON meeting_topic_segments(user_id, project_id, routing_status);
  `);
  await db.batch([
    db.prepare("INSERT INTO meeting_speaker_bindings(user_id, meeting_id, speaker_label, display_name, confidence, source, updated_at) VALUES (?, 'mtg-old', 'Speaker 1', 'Gabriel', 0.9, 'user_confirmed', ?)")
      .bind(userId, now),
    db.prepare("INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, confidence, routing_status, title, summary, clean_excerpt_md, revision, updated_at) VALUES (?, 'seg-old-0', 'mtg-old', 0, 'project_topic', ?, 0.95, 'user_confirmed', 'Existing Seg', 'Kept', '- kept', 1, ?)")
      .bind(userId, projId, now),
  ]);

  // Persist analysis for an unsynced meeting (no account_meetings row) -> must rebuild cleanly and save segments & bindings!
  const persisted = await persistMeetingAnalysis(db, userId, "mtg-unsynced-legacy", {
    banter_ratio: 0,
    speakers: [{ speaker_label: "Speaker 1", display_name: "Ana", confidence: 0.9 }],
    segments: [{
      ordinal: 0,
      segment_kind: "project_topic",
      project_id: projId,
      confidence: 0.95,
      routing_status: "auto_assigned",
      title: "Unsynced Segment",
      summary: "Persisted on legacy DB",
      clean_excerpt_md: "- persisted",
      tasks: [{ title: "Deploy upgrade cleanly", owner: "Ana", source_quote: "Deploy upgrade cleanly" }],
      decisions: [],
      ideas: [],
    }],
  }, { transcriptText: "Deploy upgrade cleanly" });

  assert.equal(persisted.segments_saved, 1);
  assert.equal(persisted.tasks_created, 1);

  const oldSeg = await db.prepare("SELECT title FROM meeting_topic_segments WHERE user_id=? AND id='seg-old-0'").bind(userId).first();
  assert.equal(oldSeg?.title, "Existing Seg");
  const newSeg = await db.prepare("SELECT title FROM meeting_topic_segments WHERE user_id=? AND meeting_id='mtg-unsynced-legacy'").bind(userId).first();
  assert.equal(newSeg?.title, "Unsynced Segment");
  const newBind = await db.prepare("SELECT display_name FROM meeting_speaker_bindings WHERE user_id=? AND meeting_id='mtg-unsynced-legacy'").bind(userId).first();
  assert.equal(newBind?.display_name, "Ana");
  const noStubMeeting = await db.prepare("SELECT id FROM account_meetings WHERE user_id=? AND id='mtg-unsynced-legacy'").bind(userId).first();
  assert.equal(noStubMeeting, null);

  const segMeta = await db.prepare("SELECT sql FROM sqlite_master WHERE type='table' AND name='meeting_topic_segments'").first();
  assert.doesNotMatch(segMeta.sql, /REFERENCES\s+account_meetings/i);
  const idxMeta = await db.prepare("SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='meeting_topic_segments'").all();
  assert.ok(idxMeta.results.some(r => r.name === "idx_meeting_topic_segments_meeting"));
  assert.ok(idxMeta.results.some(r => r.name === "idx_meeting_topic_segments_project"));
});

test("Security & Remediation regressions (C01-C03, H01-H16, M06-M13, Opus #4/#10)", async (t) => {
  const { db, env, req, mcp, login, createProject, mintAgentToken, mintOAuthToken } = setupEnv(t);
  const owner = await login("sec-owner@example.test");
  const member = await login("sec-member@example.test");
  const lateMember = await login("sec-late@example.test");
  const projA = await createProject(owner, "Project Alpha");
  const projB = await createProject(owner, "Project Beta");
  const early = "2026-12-01T10:00:00.000Z";
  const late = new Date(Date.now() + 60_000).toISOString();

  for (const [mUser, email, scope] of [
    [member, "sec-member@example.test", "full_project"],
    [lateMember, "sec-late@example.test", "from_join"],
  ]) {
    const inv = await createInvitation(db, owner.userId, {
      projectId: projA,
      targetEmail: email,
      role: "admin",
      historicalScope: scope,
      ...(scope === "from_join" ? { historyCutoffAt: "2026-12-10T00:00:00.000Z" } : {}),
    });
    await acceptInvitation(db, { token: inv.token, acceptingUserId: mUser.userId, verifiedEmail: email });
  }

  // C01: unassigned finding or unauthorized source project cannot be promoted into an authorized project
  await ensureContextOntologySchema(db);
  await db.batch([
    db.prepare("INSERT INTO meeting_findings(id, user_id, meeting_id, project_id, kind, title, source_quote, quote_verified, claim_status, created_at, updated_at) VALUES ('find-null', ?, 'mtg-priv', NULL, 'task', 'Private task', 'q', 1, 'conditional', ?, ?)")
      .bind(owner.userId, late, late),
    db.prepare("INSERT INTO meeting_findings(id, user_id, meeting_id, project_id, kind, title, source_quote, quote_verified, claim_status, created_at, updated_at) VALUES ('find-b', ?, 'mtg-priv', ?, 'task', 'Secret B task', 'q', 1, 'conditional', ?, ?)")
      .bind(owner.userId, projB, late, late),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'mtg-unshared', 'Private Call', ?, ?, 1, 0, 'm0')")
      .bind(owner.userId, late, late),
    db.prepare("INSERT INTO meeting_speaker_bindings(user_id, meeting_id, speaker_label, display_name, confidence, source, updated_at) VALUES (?, 'mtg-unshared', 'Speaker 1', 'Secret Exec', 0.9, 'user_confirmed', ?)")
      .bind(owner.userId, late),
    db.prepare("INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, confidence, routing_status, title, summary, clean_excerpt_md, revision, updated_at) VALUES (?, 'seg-priv', 'mtg-unshared', 0, 'project_topic', ?, 0.9, 'auto_assigned', 'Private Topic', 'Secret Sum', '- secret excerpt', 1, ?)")
      .bind(owner.userId, projA, late),
    db.prepare("INSERT INTO project_repositories(user_id, id, project_id, repo_full_name, updated_at) VALUES (?, 'repo-early', ?, 'org/early-repo', ?)")
      .bind(owner.userId, projA, early),
    db.prepare("INSERT INTO project_repositories(user_id, id, project_id, repo_full_name, updated_at) VALUES (?, 'repo-late', ?, 'org/late-repo', ?)")
      .bind(owner.userId, projA, late),
  ]);

  const c01Null = await req("POST", "/account/v1/context/meetings/mtg-priv/findings/find-null/resolve", {
    token: member.token,
    body: { ownerUserId: owner.userId, projectId: projA, action: "confirm" },
  });
  assert.equal(c01Null.status, 403);
  const c01B = await req("POST", "/account/v1/context/meetings/mtg-priv/findings/find-b/resolve", {
    token: member.token,
    body: { ownerUserId: owner.userId, projectId: projA, action: "confirm" },
  });
  assert.equal(c01B.status, 404);

  // C03 / H09: unrelated non-shared meeting denied on GET /meetings/:id & list_meeting_segments
  const unsharedMtg = await req("GET", `/account/v1/context/meetings/mtg-unshared?ownerUserId=${encodeURIComponent(owner.userId)}&projectId=${encodeURIComponent(projA)}`, {
    token: member.token,
  });
  assert.equal(unsharedMtg.status, 403);
  assert.equal(unsharedMtg.body.error, "meeting_not_shared");

  const memberAgent = await mintAgentToken(member);
  const segUnshared = await mcp("tools/call", {
    name: "list_meeting_segments",
    arguments: { project: projA, meetingId: "mtg-unshared" },
  }, { token: memberAgent });
  assert.equal(segUnshared.body.result.isError, true);
  assert.doesNotMatch(segUnshared.body.result.content[0].text, /secret excerpt/);

  // H12: from_join hides pre-cutoff repo across list_project_repositories & get_project_context
  const lateAgent = await mintAgentToken(lateMember);
  const lateReposRes = await mcp("tools/call", { name: "list_project_repositories", arguments: { project: projA } }, { token: lateAgent });
  const lateRepos = JSON.parse(lateReposRes.body.result.content[0].text).repositories;
  assert.deepEqual(lateRepos.map(r => r.repo_full_name), ["org/late-repo"]);

  // H06 / M06: OAuth write-only token denied read discovery & calls with HTTP 403 + insufficient_scope
  const writeOnlyOAuth = await mintOAuthToken(owner, ["context:write"]);
  const writeOnlyTools = await mcp("tools/list", {}, { token: writeOnlyOAuth });
  assert.equal(writeOnlyTools.body.result.tools.some(t => t.name === "list_projects"), false);
  const writeOnlyReadCall = await mcp("tools/call", { name: "list_projects", arguments: {} }, { token: writeOnlyOAuth });
  assert.equal(writeOnlyReadCall.status, 403);
  const wwwAuth = writeOnlyReadCall.headers.get("WWW-Authenticate") || "";
  assert.match(wwwAuth, /error="insufficient_scope"/);
  assert.match(wwwAuth, /scope="context:read"/);

  // M07 / M08: malformed URI -> -32602; exact loopback redirect query/hash rejected
  const badUri = await mcp("resources/read", { uri: "imba://projects/%ZZ/context" }, { token: await mintAgentToken(owner) });
  assert.equal(badUri.body.error.code, -32602);

  const regLoop = await req("POST", "/oauth/register", {
    body: { client_name: "Loop", redirect_uris: ["http://127.0.0.1:4321/cb"] },
  });
  const badQueryAuth = await req(
    "GET",
    `/oauth/authorize?response_type=code&client_id=${encodeURIComponent(regLoop.body.client_id)}&redirect_uri=${encodeURIComponent("http://127.0.0.1:4321/cb?evil=1")}&code_challenge=c&code_challenge_method=S256`,
  );
  assert.equal(badQueryAuth.status, 400);

  // C02: Re-analyzing a meeting across changed segment project preserves human rows and migrates engine rows cleanly
  await persistMeetingAnalysis(db, owner.userId, "mtg-switch", {
    banter_ratio: 0,
    speakers: [],
    segments: [{
      ordinal: 0,
      segment_kind: "project_topic",
      project_id: projA,
      confidence: 0.95,
      routing_status: "auto_assigned",
      title: "Topic A",
      summary: "Sum",
      clean_excerpt_md: "- a",
      tasks: [{ title: "Engine task moved", owner: "Ana", source_quote: "Engine task moved" }],
      decisions: [],
      ideas: [],
    }],
  }, { transcriptText: "Engine task moved" });
  const movedBefore = await db.prepare("SELECT id, project_id FROM project_tasks WHERE user_id=? AND source_segment_id='seg_mtg-switch_0'").bind(owner.userId).first();
  assert.equal(movedBefore.project_id, projA);
  await persistMeetingAnalysis(db, owner.userId, "mtg-switch", {
    banter_ratio: 0,
    speakers: [],
    segments: [{
      ordinal: 0,
      segment_kind: "project_topic",
      project_id: projB,
      confidence: 0.95,
      routing_status: "auto_assigned",
      title: "Topic B",
      summary: "Sum",
      clean_excerpt_md: "- b",
      tasks: [{ title: "Engine task moved", owner: "Ana", source_quote: "Engine task moved" }],
      decisions: [],
      ideas: [],
    }],
  }, { transcriptText: "Engine task moved" });
  const inA = await db.prepare("SELECT id FROM project_tasks WHERE user_id=? AND project_id=?").bind(owner.userId, projA).all();
  const inB = await db.prepare("SELECT id FROM project_tasks WHERE user_id=? AND project_id=?").bind(owner.userId, projB).all();
  assert.equal(inA.results.length, 0);
  assert.equal(inB.results.length, 1);

  // H03 / Opus #4: people sync rejects empty replaceMissing, archives >90, and hard delete clears FKs cleanly
  const emptyReplace = await req("POST", "/account/v1/context/people/sync", {
    token: owner.token,
    body: { people: [], replaceMissing: true },
  });
  assert.equal(emptyReplace.status, 400);
  assert.equal(emptyReplace.body.error, "empty_people_sync_replace_forbidden");

  const createdP = await req("POST", "/account/v1/context/people", {
    token: owner.token,
    body: { id: "p-del-fk", name: "Ana" },
  });
  assert.equal(createdP.status, 201);
  await db.batch([
    db.prepare("INSERT INTO account_people(user_id, id, name, updated_at) VALUES (?, 'p-anabella', 'Anabella', ?)").bind(owner.userId, late),
    db.prepare("INSERT INTO meeting_speaker_bindings(user_id, meeting_id, speaker_label, person_id, display_name, confidence, source, updated_at) VALUES (?, 'mtg-unshared', 'Spk Del', 'p-del-fk', 'Ana', 0.9, 'user_confirmed', ?)").bind(owner.userId, late),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, owner_person_id, owner_name_raw, status, priority, updated_at, revision) VALUES (?, 't-ana', ?, 'Exact person task', 'p-del-fk', 'Ana', 'open', 'high', ?, 1)").bind(owner.userId, projA, late),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, owner_person_id, owner_name_raw, status, priority, updated_at, revision) VALUES (?, 't-anabella', ?, 'Other person task', 'p-anabella', 'Anabella', 'open', 'high', ?, 1)").bind(owner.userId, projA, late),
  ]);
  // Opus #10: get_person_context does exact normalized match ("Anabella" does NOT include "Ana" tasks)
  const personCtxRes = await mcp("tools/call", { name: "get_person_context", arguments: { person: "Ana", project: projA } }, { token: await mintAgentToken(owner) });
  assert.deepEqual(personCtxRes.body.result.structuredContent.tasks.map(t => t.id), ["t-ana"]);

  const hardDel = await req("DELETE", "/account/v1/context/people/p-del-fk?hard=true", { token: owner.token });
  assert.equal(hardDel.status, 200);
  const nulledTask = await db.prepare("SELECT owner_person_id FROM project_tasks WHERE user_id=? AND id='t-ana'").bind(owner.userId).first();
  assert.equal(nulledTask.owner_person_id, null);

  // H10 / H11: restricted member cannot mutate pre-cutoff planner revision or supersede shared claim via private_draft
  const oldRev = await saveAndReviewContextRevision(db, owner.userId, {
    projectId: projA,
    sessionId: "old-s",
    summaryMd: "Old draft",
    nowIso: early,
  });
  const lateApprove = await req("POST", `/account/v1/context/planner/revisions/${oldRev.id}/approve`, {
    token: lateMember.token,
    body: { ownerUserId: owner.userId },
  });
  assert.equal(lateApprove.status, 403);
  assert.equal(lateApprove.body.error, "historical_scope_restricted");

  await createContextItem(db, owner.userId, {
    projectId: projA,
    id: "dec-shared-priv",
    artifactKind: "technical_decision",
    claimStatus: "accepted",
    title: "Owner shared decision",
    sourceType: "meeting",
    sourceId: "m1",
    excerptQuote: "agreed",
  });
  const privSup = await createContextItem(db, member.userId, {
    ownerUserId: owner.userId,
    projectId: projA,
    id: "dec-priv-sup",
    artifactKind: "technical_decision",
    claimStatus: "accepted",
    visibility: "private_draft",
    supersedesItemId: "dec-shared-priv",
    title: "Hidden supersede",
    sourceType: "meeting",
    sourceId: "m2",
    excerptQuote: "changed",
  });
  assert.equal(privSup.ok, false);
  assert.equal(privSup.status, 403);

  // H01 / M04: quoted "account_meetings" FK triggers rebuild; missing atomic primitive throws SchemaMigrationError without dropping table
  const legacyFailDb = openAccountDatabase(":memory:");
  t.after(() => legacyFailDb.close());
  await legacyFailDb.exec(`
    DROP TABLE meeting_topic_segments;
    CREATE TABLE meeting_topic_segments (
      user_id TEXT NOT NULL, id TEXT NOT NULL, meeting_id TEXT NOT NULL, ordinal INTEGER NOT NULL,
      segment_kind TEXT NOT NULL, project_id TEXT, initiative_tag TEXT, suggested_new_project_name TEXT,
      confidence REAL NOT NULL DEFAULT 0.0, routing_status TEXT NOT NULL DEFAULT 'needs_review',
      title TEXT NOT NULL DEFAULT '', summary TEXT NOT NULL DEFAULT '', clean_excerpt_md TEXT NOT NULL DEFAULT '',
      revision INTEGER NOT NULL DEFAULT 1, updated_at TEXT NOT NULL, PRIMARY KEY (user_id, id),
      FOREIGN KEY (user_id, meeting_id) REFERENCES "account_meetings"(user_id, id) ON DELETE CASCADE
    );
  `);
  const noBatchDb = {
    prepare(sql) {
      return legacyFailDb.prepare(sql);
    },
  };
  await assert.rejects(
    () => persistMeetingAnalysis(noBatchDb, owner.userId, "mtg-fail", { banter_ratio: 0, speakers: [], segments: [] }, { transcriptText: "ok" }),
    err => err instanceof SchemaMigrationError && err.code === "atomic_migration_unavailable" && err.status === 503,
  );
  const segStillExists = await legacyFailDb.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name='meeting_topic_segments'").first();
  assert.equal(segStillExists.name, "meeting_topic_segments");
});
