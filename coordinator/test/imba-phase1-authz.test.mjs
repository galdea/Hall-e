import assert from "node:assert/strict";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { applyUserCorrection } from "../src/account-context-engine.mjs";
import { ensureImbaSchema, resolveAuthorizedProjectCorpus } from "../src/imba-authz.mjs";
import {
  acceptInvitation,
  changeMemberRole,
  createInvitation,
  leaveProject,
  revokeMembership,
  transferProjectOwnership,
} from "../src/imba-memberships.mjs";
import { exportContextMarkdown, publishMeeting, readPublishedMeeting } from "../src/imba-publication.mjs";
import { applyVersionedMutation, pullOutboxSince } from "../src/imba-sync.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const ORIGIN = "https://halle.test";
const PREFIX = ORIGIN + "/account/v1";

function createTestEnv(t, envOverrides = {}) {
  const codes = new Map();
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());

  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: "synthetic-phase1-authz-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: ORIGIN,
    ACCOUNT_DELETION_ENABLED: "yes",
    ACCOUNT_SHARED_PROJECTS: "on",
    ACCOUNT_MCP: "on",
    ACCOUNT_CONTEXT_MCP: "on",
    ACCOUNT_CONTEXT_MCP_WRITE: "on",
    ACCOUNT_MAILER: {
      async fetch(_url, options) {
        const { email, code } = JSON.parse(options.body);
        codes.set(email, code);
        return new Response(null, { status: 204 });
      },
    },
    ...envOverrides,
  };

  async function request(method, path, { token, body } = {}) {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) headers.set("content-type", "application/json");
    const response = await accountWorker.fetch(
      new Request(PREFIX + path, {
        method,
        headers,
        body: body === undefined ? undefined : JSON.stringify(body),
      }),
      env,
      { waitUntil: () => {} },
    );
    const text = await response.text();
    const ct = response.headers.get("content-type") ?? "";
    return {
      status: response.status,
      headers: response.headers,
      body: text && ct.includes("application/json") ? JSON.parse(text) : text || null,
    };
  }

  async function rpc(methodName, args = {}, { token } = {}) {
    const response = await accountWorker.fetch(
      new Request(ORIGIN + "/mcp", {
        method: "POST",
        headers: {
          "authorization": `Bearer ${token}`,
          "content-type": "application/json",
        },
        body: JSON.stringify({
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: { name: methodName, arguments: args },
        }),
      }),
      env,
      { waitUntil: () => {} },
    );
    assert.equal(response.status, 200);
    return await response.json();
  }

  async function login(email) {
    const started = await request("POST", "/auth/email/start", { body: { email } });
    assert.equal(started.status, 200);
    const verified = await request("POST", "/auth/email/verify", {
      body: { challengeId: started.body.challengeId, code: codes.get(email) },
    });
    assert.equal(verified.status, 200);
    return verified.body;
  }

  async function mintAgentToken(session, label = "Agent Client") {
    const res = await request("POST", "/agent-tokens", { token: session.token, body: { label } });
    assert.equal(res.status, 200);
    return res.body.token;
  }

  async function mintOAuthWriteToken(session, label = "OAuth Client") {
    const token = `halle_oauth_${randomBytes(32).toString("base64url")}`;
    const digest = createHash("sha256").update(token).digest("base64url");
    const now = Date.now();
    const grantId = `grant_${randomUUID()}`;
    await db.batch([
      db.prepare("INSERT OR IGNORE INTO account_users(user_id) VALUES (?)").bind(session.userId),
      db.prepare(
        "INSERT INTO mcp_oauth_grants(grant_id, user_id, client_id, client_name, kind, scopes_json, created_at) VALUES (?, ?, 'oauth-client', ?, 'other', ?, ?)"
      ).bind(grantId, session.userId, label, JSON.stringify(["context:read", "context:write"]), now),
      db.prepare(
        "INSERT INTO mcp_oauth_tokens(token_id, grant_id, user_id, client_id, scopes_json, access_token_digest, created_at, expires_at) VALUES (?, ?, ?, 'oauth-client', ?, ?, ?, ?)"
      ).bind(`tok_${randomUUID()}`, grantId, session.userId, JSON.stringify(["context:read", "context:write"]), digest, now, now + 3600_000),
    ]);
    return token;
  }

  async function createProject(session, name) {
    const id = randomUUID();
    const put = await request("PUT", `/projects/${id}`, {
      token: session.token,
      body: { baseRevision: 0, name },
    });
    assert.equal(put.status, 200);
    return id;
  }

  return { env, db, request, rpc, login, mintAgentToken, mintOAuthWriteToken, createProject };
}

test("additive migration helper upgrades legacy IMBA tables with cutoff, explicit subset, and imba_shared_projects", async (t) => {
  const raw = new DatabaseSync(":memory:");
  t.after(() => raw.close());

  raw.exec(`
    CREATE TABLE imba_project_memberships (
      user_id TEXT NOT NULL,
      project_id TEXT NOT NULL,
      member_user_id TEXT NOT NULL,
      member_email TEXT NOT NULL,
      role TEXT NOT NULL,
      status TEXT NOT NULL,
      historical_scope TEXT NOT NULL DEFAULT 'from_join',
      revision INTEGER NOT NULL DEFAULT 1,
      updated_at TEXT NOT NULL,
      revoked_at TEXT,
      PRIMARY KEY (user_id, project_id, member_user_id)
    );
    CREATE TABLE imba_project_invitations (
      user_id TEXT NOT NULL,
      id TEXT NOT NULL,
      project_id TEXT NOT NULL,
      target_email TEXT NOT NULL,
      role TEXT NOT NULL,
      token_hash TEXT NOT NULL UNIQUE,
      historical_scope TEXT NOT NULL DEFAULT 'from_join',
      requires_approval INTEGER NOT NULL DEFAULT 0,
      expires_at INTEGER NOT NULL,
      consumed_at INTEGER,
      consumed_by_user_id TEXT,
      revoked_at INTEGER,
      created_at INTEGER NOT NULL,
      PRIMARY KEY (user_id, id)
    );
  `);

  const db = {
    prepare(sql, params = []) {
      const stmt = raw.prepare(sql);
      return {
        bind: (...values) => db.prepare(sql, values),
        run: async () => ({ success: true, meta: { changes: Number(stmt.run(...params).changes) } }),
        all: async () => ({ success: true, results: stmt.all(...params) }),
        first: async (col) => {
          const row = stmt.get(...params);
          return row ? (col === undefined ? row : row[col]) : null;
        },
      };
    },
  };

  await ensureImbaSchema(db);
  await ensureImbaSchema(db); // strictly idempotent

  const memCols = (await db.prepare("PRAGMA table_info(imba_project_memberships)").all()).results.map(r => r.name);
  const invCols = (await db.prepare("PRAGMA table_info(imba_project_invitations)").all()).results.map(r => r.name);
  assert.ok(memCols.includes("history_cutoff_at"));
  assert.ok(memCols.includes("explicit_item_ids_json"));
  assert.ok(invCols.includes("history_cutoff_at"));
  assert.ok(invCols.includes("explicit_item_ids_json"));

  const sharedTable = await db.prepare("SELECT name FROM sqlite_schema WHERE type='table' AND name='imba_shared_projects'").first();
  assert.equal(sharedTable.name, "imba_shared_projects");
});

test("resolveAuthorizedProjectCorpus enforces from_join, explicit_subset, guest limits, member publish, cross-project isolation, and MCP", async (t) => {
  const { db, request, rpc, login, mintAgentToken, mintOAuthWriteToken, createProject } = createTestEnv(t);

  const creator = await login("creator@company.test");
  const memberFromJoin = await login("member-join@company.test");
  const guestSubset = await login("guest-subset@company.test");
  const outsider = await login("outsider@other.test");

  const projectA = await createProject(creator, "Workspace Project Alpha");
  const projectB = await createProject(creator, "Workspace Project Beta");

  const tPre = "2026-12-01T10:00:00.000Z";
  const tJoin = "2026-12-05T10:00:00.000Z";
  const tPost = "2026-12-06T10:00:00.000Z";

  // Seed pre-join project context and private AI insight for creator.
  await db.batch([
    db.prepare("INSERT INTO account_project_cards(user_id, project_id, summary, updated_at) VALUES (?, ?, 'Pre-join confidential summary', ?)")
      .bind(creator.userId, projectA, tPre),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, status, priority, updated_at) VALUES (?, 'task-pre', ?, 'Pre-join confidential task', 'open', 'high', ?)")
      .bind(creator.userId, projectA, tPre),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, status, priority, updated_at) VALUES (?, 'task-post', ?, 'Post-join shared task', 'open', 'medium', ?)")
      .bind(creator.userId, projectA, tPost),
    db.prepare("INSERT INTO project_decisions(user_id, id, project_id, decision, rationale, decided_by, decided_at) VALUES (?, 'dec-pre', ?, 'Pre-join budget cap', 'Old', 'Creator', ?)")
      .bind(creator.userId, projectA, tPre),
    db.prepare("INSERT INTO project_decisions(user_id, id, project_id, decision, rationale, decided_by, decided_at) VALUES (?, 'dec-post', ?, 'Post-join release plan', 'Agreed', 'Team', ?)")
      .bind(creator.userId, projectA, tPost),
    db.prepare("INSERT INTO project_ideas(user_id, id, project_id, title, status, updated_at) VALUES (?, 'idea-pre', ?, 'Pre-join secret idea', 'idea', ?)")
      .bind(creator.userId, projectA, tPre),
    db.prepare("INSERT INTO project_ideas(user_id, id, project_id, title, status, updated_at) VALUES (?, 'idea-post', ?, 'Post-join public idea', 'exploring', ?)")
      .bind(creator.userId, projectA, tPost),
    db.prepare("INSERT INTO project_insights(user_id, id, project_id, title, body_md, created_at, updated_at) VALUES (?, 'ins-priv', ?, 'Creator Private AI', 'Never share this note', ?, ?)")
      .bind(creator.userId, projectA, tPost, tPost),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, status, priority, updated_at) VALUES (?, 'task-b', ?, 'Project Beta secret task', 'open', 'high', ?)")
      .bind(creator.userId, projectB, tPost),
  ]);

  // Invite member with from_join cutoff = tJoin and guest with explicit_subset.
  const joinInv = await createInvitation(db, creator.userId, {
    projectId: projectA,
    targetEmail: "member-join@company.test",
    role: "member",
    historicalScope: "from_join",
    historyCutoffAt: tJoin,
    nowMs: Date.parse(tJoin),
  });
  await acceptInvitation(db, {
    token: joinInv.token,
    acceptingUserId: memberFromJoin.userId,
    verifiedEmail: "member-join@company.test",
    nowMs: Date.parse(tJoin),
  });

  // Publish pre-join meeting and post-join meeting + outbox events.
  const prePub = await publishMeeting(db, creator.userId, {
    projectId: projectA,
    meetingId: "mtg-pre",
    revisionId: "rev-pre",
    transcriptText: "Pre-join confidential transcript secret-alpha",
    summaryMd: "## Pre-join summary\n- Confidential alpha item",
    audienceMemberIds: [memberFromJoin.userId],
    nowIso: tPre,
  });
  assert.equal(prePub.ok, true);

  const postPub = await publishMeeting(db, creator.userId, {
    projectId: projectA,
    meetingId: "mtg-post",
    revisionId: "rev-post",
    transcriptText: "Post-join transcript shared-beta",
    summaryMd: "## Post-join summary\n- Shared beta item",
    audienceMemberIds: [memberFromJoin.userId],
    nowIso: tPost,
  });
  assert.equal(postPub.ok, true);

  await applyVersionedMutation(db, creator.userId, {
    scopeId: projectA,
    idempotencyKey: "ev-pre-1",
    eventType: "note_updated",
    entityId: "mtg-pre",
    payload: { title: "Pre-join outbox secret", meetingId: "mtg-pre" },
    nowIso: tPre,
  });
  await applyVersionedMutation(db, creator.userId, {
    scopeId: projectA,
    idempotencyKey: "ev-post-1",
    eventType: "note_updated",
    entityId: "mtg-post",
    payload: { title: "Post-join outbox visible", meetingId: "mtg-post" },
    nowIso: tPost,
  });

  await db.batch([
    db.prepare("INSERT INTO imba_sync_tombstones(user_id, scope_id, entity_type, entity_id, deleted_at, deleted_by, revision) VALUES (?, ?, 'task', 'deleted-pre', ?, ?, 1)")
      .bind(creator.userId, projectA, tPre, creator.userId),
    db.prepare("INSERT INTO imba_sync_tombstones(user_id, scope_id, entity_type, entity_id, deleted_at, deleted_by, revision) VALUES (?, ?, 'task', 'deleted-post', ?, ?, 2)")
      .bind(creator.userId, projectA, tPost, creator.userId),
  ]);

  // Invite guest with explicit_subset granting ONLY postPub + task-post + mtg-post.
  const guestInv = await createInvitation(db, creator.userId, {
    projectId: projectA,
    targetEmail: "guest-subset@company.test",
    role: "guest",
    historicalScope: "explicit_subset",
    explicitItemIds: [postPub.publicationId, "mtg-post", "task-post", "dec-post"],
    nowMs: Date.parse(tPost),
  });
  await acceptInvitation(db, {
    token: guestInv.token,
    acceptingUserId: guestSubset.userId,
    verifiedEmail: "guest-subset@company.test",
    nowMs: Date.parse(tPost),
  });

  // Update postPub audience so guestSubset is also in audience (simulating post-join audience or direct grant).
  await db.prepare("UPDATE imba_publications SET audience_json=? WHERE id=?")
    .bind(JSON.stringify([memberFromJoin.userId, guestSubset.userId]), postPub.publicationId).run();
  await db.prepare("UPDATE imba_publications SET audience_json=? WHERE id=?")
    .bind(JSON.stringify([memberFromJoin.userId, guestSubset.userId]), prePub.publicationId).run();

  // 1. Cross-project denial (Project B).
  const crossAuthz = await resolveAuthorizedProjectCorpus(db, memberFromJoin.userId, {
    ownerUserId: creator.userId,
    projectId: projectB,
    capability: "read",
  });
  assert.equal(crossAuthz.allowed, false);
  assert.equal(crossAuthz.status, 404);
  assert.equal(crossAuthz.reason, "project_not_found");
  assert.equal((await request("GET", `/context/projects/${projectB}/export?ownerUserId=${creator.userId}`, { token: memberFromJoin.token })).status, 404);

  // 2. from_join member: blocked on pre-join publication, allowed on post-join publication.
  const preReadRes = await request("GET", `/context/projects/${projectA}/publications/${prePub.publicationId}?ownerUserId=${creator.userId}`, {
    token: memberFromJoin.token,
  });
  assert.equal(preReadRes.status, 403);
  assert.equal(preReadRes.body.error, "historical_scope_restricted");

  const postReadRes = await request("GET", `/context/projects/${projectA}/publications/${postPub.publicationId}?ownerUserId=${creator.userId}`, {
    token: memberFromJoin.token,
  });
  assert.equal(postReadRes.status, 200);
  assert.match(postReadRes.body.publication.transcriptText, /shared-beta/);

  // from_join export omits pre-join publication.
  const memberExport = await request("GET", `/context/projects/${projectA}/export?ownerUserId=${creator.userId}`, {
    token: memberFromJoin.token,
  });
  assert.equal(memberExport.status, 200);
  assert.ok(memberExport.body.markdown.includes("Shared beta item"));
  assert.ok(!memberExport.body.markdown.includes("Confidential alpha item"));

  // from_join bundle omits pre-join summary/tasks/decisions.
  const memberBundle = await request("GET", `/context/projects/${projectA}/bundle?ownerUserId=${creator.userId}`, {
    token: memberFromJoin.token,
  });
  assert.equal(memberBundle.status, 200);
  assert.ok(memberBundle.body.tasksMarkdown.includes("Post-join shared task"));
  assert.ok(!memberBundle.body.tasksMarkdown.includes("Pre-join confidential task"));
  assert.ok(memberBundle.body.decisionsMarkdown.includes("Post-join release plan"));
  assert.ok(!memberBundle.body.decisionsMarkdown.includes("Pre-join budget cap"));
  assert.ok(!memberBundle.body.contextMarkdown.includes("Pre-join confidential summary"));

  // from_join outbox omits pre-join events.
  const memberOutbox = await request("GET", `/context/sync/${projectA}/outbox?ownerUserId=${creator.userId}&since=0`, {
    token: memberFromJoin.token,
  });
  assert.equal(memberOutbox.status, 200);
  assert.ok(memberOutbox.body.events.some(e => e.payload?.title === "Post-join outbox visible"));
  assert.ok(!memberOutbox.body.events.some(e => e.payload?.title === "Pre-join outbox secret"));
  assert.deepEqual(memberOutbox.body.tombstones.map(t => t.entity_id), ["deleted-post"]);

  // 3. member CAN publish their own meeting (and read it).
  const memberPub = await request("POST", `/context/projects/${projectA}/publications`, {
    token: memberFromJoin.token,
    body: {
      ownerUserId: creator.userId,
      meetingId: "mtg-member-own",
      revisionId: "rev-member-own",
      transcriptText: "Member: Sharing my meeting notes.",
      summaryMd: "## Member Meeting\n- Shared with project",
    },
  });
  assert.equal(memberPub.status, 201);

  // 4. guest with explicit_subset: strictly read-only, blocked on export, blocked on publish, blocked on mutations.
  const guestReadAllowed = await readPublishedMeeting(db, guestSubset.userId, {
    ownerUserId: creator.userId,
    projectId: projectA,
    publicationId: postPub.publicationId,
  });
  assert.equal(guestReadAllowed.ok, true);

  const guestReadDenied = await readPublishedMeeting(db, guestSubset.userId, {
    ownerUserId: creator.userId,
    projectId: projectA,
    publicationId: prePub.publicationId,
  });
  assert.equal(guestReadDenied.ok, false);
  assert.equal(guestReadDenied.error, "historical_scope_restricted");

  const guestExport = await request("GET", `/context/projects/${projectA}/export?ownerUserId=${creator.userId}`, {
    token: guestSubset.token,
  });
  assert.equal(guestExport.status, 403);
  assert.equal(guestExport.body.error, "guest_export_forbidden");

  const guestPublish = await request("POST", `/context/projects/${projectA}/publications`, {
    token: guestSubset.token,
    body: {
      ownerUserId: creator.userId,
      meetingId: "mtg-guest",
      revisionId: "rev-guest",
      transcriptText: "Guest try",
      summaryMd: "Guest summary",
    },
  });
  assert.equal(guestPublish.status, 403);
  assert.equal(guestPublish.body.error, "guest_read_only");

  const guestSyncWrite = await request("POST", `/context/sync/${projectA}/mutations`, {
    token: guestSubset.token,
    body: { ownerUserId: creator.userId, idempotencyKey: "g-mut", eventType: "note_updated", payload: {} },
  });
  assert.equal(guestSyncWrite.status, 403);

  const guestOutbox = await pullOutboxSince(db, guestSubset.userId, projectA, 0, { ownerUserId: creator.userId });
  assert.equal(guestOutbox.ok, true);
  assert.ok(guestOutbox.events.some(e => e.payload?.meetingId === "mtg-post"));
  assert.ok(!guestOutbox.events.some(e => e.payload?.meetingId === "mtg-pre"));

  // 5. Invited members & guests access shared project via MCP strictly inside authorized corpus + zero private_ai leaks.
  const memberMcpToken = await mintAgentToken(memberFromJoin, "Member Agent");
  const guestMcpToken = await mintAgentToken(guestSubset, "Guest Agent");
  const guestOAuthWriteToken = await mintOAuthWriteToken(guestSubset, "Guest OAuth");
  const outsiderMcpToken = await mintAgentToken(outsider, "Outsider Agent");

  const memberIdx = await rpc("get_workspace_index", {}, { token: memberMcpToken });
  assert.ok(memberIdx.result.content[0].text.includes("Workspace Project Alpha"));
  assert.ok(!memberIdx.result.content[0].text.includes("Workspace Project Beta"));
  assert.ok(!memberIdx.result.content[0].text.includes("Creator Private AI"));

  const memberCtx = await rpc("get_project_context", { project: "Workspace Project Alpha" }, { token: memberMcpToken });
  assert.equal(memberCtx.result.isError, false);
  assert.ok(memberCtx.result.content[0].text.includes("Post-join shared task"));
  assert.ok(!memberCtx.result.content[0].text.includes("Pre-join confidential task"));
  assert.ok(!memberCtx.result.content[0].text.includes("Pre-join confidential summary"));

  const memberTasks = JSON.parse((await rpc("list_project_tasks", { project: projectA }, { token: memberMcpToken })).result.content[0].text);
  assert.deepEqual(memberTasks.tasks.map(x => x.id), ["task-post"]);

  // MCP transcript tools respect historical_scope and reject pre-join transcript.
  const memberMeetings = JSON.parse((await rpc("list_meetings", { project: "Workspace Project Alpha" }, { token: memberMcpToken })).result.content[0].text);
  assert.ok(memberMeetings.meetings.some(m => m.meetingId === "mtg-post"));
  assert.ok(!memberMeetings.meetings.some(m => m.meetingId === "mtg-pre"));

  const preTranscriptDenied = await rpc("get_transcript", { meetingId: "mtg-pre" }, { token: memberMcpToken });
  assert.equal(preTranscriptDenied.result.isError, true);

  const postTranscriptOk = await rpc("get_transcript", { meetingId: "mtg-post" }, { token: memberMcpToken });
  assert.equal(postTranscriptOk.result.isError, false);
  assert.match(postTranscriptOk.result.content[0].text, /shared-beta/);

  const preSearchDenied = JSON.parse((await rpc("search_transcripts", { query: "secret-alpha", project: projectA }, { token: memberMcpToken })).result.content[0].text);
  assert.equal(preSearchDenied.meetings.length, 0);

  // Guest can read authorized explicit_subset via MCP, but MCP write is blocked (guest_read_only).
  const guestTasks = JSON.parse((await rpc("list_project_tasks", { project: projectA }, { token: guestMcpToken })).result.content[0].text);
  assert.deepEqual(guestTasks.tasks.map(x => x.id), ["task-post"]);

  const guestAgentWrite = await rpc("create_project_task", { project: projectA, title: "Guest agent token denied" }, { token: guestMcpToken });
  assert.equal(guestAgentWrite.result.isError, true);
  assert.match(guestAgentWrite.result.content[0].text, /insufficient_scope/);

  const guestMcpWrite = await rpc("create_project_task", { project: projectA, title: "Guest unauthorized task" }, { token: guestOAuthWriteToken });
  assert.equal(guestMcpWrite.result.isError, true);
  assert.match(guestMcpWrite.result.content[0].text, /guest_read_only/);

  // Outsider is completely denied on MCP.
  const outsiderCtx = await rpc("get_project_context", { project: projectA }, { token: outsiderMcpToken });
  assert.equal(outsiderCtx.result.isError, true);
  const outsiderTranscript = await rpc("get_transcript", { meetingId: "mtg-post" }, { token: outsiderMcpToken });
  assert.equal(outsiderTranscript.result.isError, true);

  // Pending approval user is rejected (403) across HTTP and MCP.
  const pendingUser = await login("pending@company.test");
  const pendingInv = await createInvitation(db, creator.userId, {
    projectId: projectA,
    targetEmail: "pending@company.test",
    role: "member",
    requiresApproval: true,
    nowMs: Date.parse(tPost),
  });
  await acceptInvitation(db, {
    token: pendingInv.token,
    acceptingUserId: pendingUser.userId,
    verifiedEmail: "pending@company.test",
    nowMs: Date.parse(tPost),
  });
  assert.equal((await request("GET", `/context/projects/${projectA}/export?ownerUserId=${creator.userId}`, { token: pendingUser.token })).status, 403);
  assert.equal((await request("GET", `/context/projects/${projectA}/bundle?ownerUserId=${creator.userId}`, { token: pendingUser.token })).status, 403);
  const pendingMcpToken = await mintAgentToken(pendingUser, "Pending Agent");
  assert.equal((await rpc("get_project_context", { project: projectA }, { token: pendingMcpToken })).result.isError, true);

  // Member with explicit_subset can export ONLY explicitly granted items.
  await changeMemberRole(db, creator.userId, {
    projectId: projectA,
    memberUserId: memberFromJoin.userId,
    role: "member",
    historicalScope: "explicit_subset",
    explicitItemIds: [postPub.publicationId],
  });
  const subsetExport = await exportContextMarkdown(db, memberFromJoin.userId, {
    ownerUserId: creator.userId,
    projectId: projectA,
  });
  assert.equal(subsetExport.ok, true);
  assert.ok(subsetExport.markdown.includes("Shared beta item"));
  assert.ok(!subsetExport.markdown.includes("Confidential alpha item"));
  assert.ok(!subsetExport.markdown.includes("Shared with project"));
});

test("co-admins act as admins, last-admin invariant blocks leave/demote/delete (409), and transfer + leave preserves team project & personal meetings", async (t) => {
  const { db, request, rpc, login, mintAgentToken, createProject } = createTestEnv(t);

  const creator = await login("owner1@org.test");
  const coAdmin = await login("coadmin@org.test");
  const member = await login("member@org.test");

  const projectId = await createProject(creator, "Shared Team Workspace");

  // Creator records a personal meeting before leaving.
  const personalMeetingId = randomUUID();
  const putPersonal = await request("PUT", `/meetings/${personalMeetingId}`, {
    token: creator.token,
    body: {
      title: "Creator Personal Recording",
      startAt: "2026-12-08T09:00:00.000Z",
      endAt: "2026-12-08T10:00:00.000Z",
      baseRevision: 0,
      mutationId: randomUUID(),
      project: { id: projectId, name: "Shared Team Workspace" },
    },
  });
  assert.equal(putPersonal.status, 200);

  // Invite member first (only 1 admin = creator).
  const memInv = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: creator.token,
    body: { targetEmail: "member@org.test", role: "member", historicalScope: "full_project" },
  });
  assert.equal(memInv.status, 201);
  assert.equal((await request("POST", "/context/invitations/accept", { token: member.token, body: { token: memInv.body.token } })).status, 200);

  // Member cannot invite (403 insufficient_role).
  const memberInviteDenied = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: member.token,
    body: { ownerUserId: creator.userId, targetEmail: "coadmin@org.test", role: "member" },
  });
  assert.equal(memberInviteDenied.status, 403);

  // Last-admin guard: creator cannot leave, self-demote, or delete personal account while sole admin with active member.
  const leaveBlocked = await request("POST", `/context/projects/${projectId}/leave`, { token: creator.token, body: {} });
  assert.equal(leaveBlocked.status, 409);
  assert.equal(leaveBlocked.body.error, "last_admin_required");

  const demoteBlocked = await request("POST", `/context/projects/${projectId}/memberships/${creator.userId}/role`, {
    token: creator.token,
    body: { role: "member" },
  });
  assert.equal(demoteBlocked.status, 409);
  assert.equal(demoteBlocked.body.error, "last_admin_required");

  const deleteBlocked = await request("POST", "/account/delete", {
    token: creator.token,
    body: { confirmation: "DELETE" },
  });
  assert.equal(deleteBlocked.status, 409);
  assert.equal(deleteBlocked.body.error, "last_admin_required");

  // Invite co-admin requiring approval, then approve and verify co-admin powers.
  const adminInv = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: creator.token,
    body: { targetEmail: "coadmin@org.test", role: "admin", historicalScope: "full_project", requiresApproval: true },
  });
  assert.equal(adminInv.status, 201);
  assert.equal((await request("POST", "/context/invitations/accept", { token: coAdmin.token, body: { token: adminInv.body.token } })).status, 200);
  assert.equal((await request("POST", `/context/projects/${projectId}/memberships/${coAdmin.userId}/approve`, { token: creator.token, body: {} })).status, 200);

  // Co-admin invites another user requiring approval, approves them, changes their role/scope, and revokes them.
  const tempUser = await login("temp@org.test");
  const coAdminInv = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: coAdmin.token,
    body: { targetEmail: "temp@org.test", role: "guest", requiresApproval: true },
  });
  assert.equal(coAdminInv.status, 201);
  assert.equal((await request("POST", "/context/invitations/accept", { token: tempUser.token, body: { token: coAdminInv.body.token } })).status, 200);

  const coAdminApprove = await request("POST", `/context/projects/${projectId}/memberships/${tempUser.userId}/approve`, {
    token: coAdmin.token,
    body: {},
  });
  assert.equal(coAdminApprove.status, 200);

  const coAdminRoleChange = await request("POST", `/context/projects/${projectId}/memberships/${tempUser.userId}/role`, {
    token: coAdmin.token,
    body: { role: "member", historicalScope: "full_project" },
  });
  assert.equal(coAdminRoleChange.status, 200);
  assert.equal(coAdminRoleChange.body.role, "member");
  assert.equal(coAdminRoleChange.body.historicalScope, "full_project");

  const coAdminRevoke = await request("POST", `/context/projects/${projectId}/memberships/${tempUser.userId}/revoke`, {
    token: coAdmin.token,
    body: {},
  });
  assert.equal(coAdminRevoke.status, 200);

  // Revoked member is blocked everywhere + tombstone recorded + old invite cannot resurrect.
  assert.equal((await request("GET", `/context/projects/${projectId}/export?ownerUserId=${creator.userId}`, { token: tempUser.token })).status, 403);
  const tempMcpToken = await mintAgentToken(tempUser, "Temp Agent");
  assert.equal((await rpc("get_project_context", { project: projectId }, { token: tempMcpToken })).result.isError, true);
  const staleInvAfterRevoke = await createInvitation(db, creator.userId, {
    projectId,
    targetEmail: "temp@org.test",
    role: "member",
    nowMs: Date.now() - 60_000,
  });
  const staleAccept = await acceptInvitation(db, {
    token: staleInvAfterRevoke.token,
    acceptingUserId: tempUser.userId,
    verifiedEmail: "temp@org.test",
  });
  assert.equal(staleAccept.ok, false);
  assert.equal(staleAccept.error, "membership_revoked");

  // Publish shared meeting and save a context revision before transfer + leave.
  const pubRes = await request("POST", `/context/projects/${projectId}/publications`, {
    token: creator.token,
    body: {
      meetingId: "shared-mtg-1",
      revisionId: "shared-rev-1",
      transcriptText: "Team: Launch checklist agreed.",
      summaryMd: "## Launch Checklist\n- Ready",
    },
  });
  assert.equal(pubRes.status, 201);

  const revRes = await request("POST", "/context/planner/revisions", {
    token: creator.token,
    body: { projectId, sessionId: "shared-mtg-1", summaryMd: "## Planned Launch" },
  });
  assert.equal(revRes.status, 201);

  // Transfer ownership to coAdmin, then creator leaves the shared project.
  const transfer = await request("POST", `/context/projects/${projectId}/transfer-ownership`, {
    token: creator.token,
    body: { newOwnerUserId: coAdmin.userId, previousOwnerRole: "admin" },
  });
  assert.equal(transfer.status, 200);
  assert.equal(transfer.body.ownerUserId, coAdmin.userId);

  const left = await request("POST", `/context/projects/${projectId}/leave`, {
    token: creator.token,
    body: {},
  });
  assert.equal(left.status, 200);
  assert.equal(left.body.status, "revoked");

  // Creator loses all future access to the shared project (HTTP & MCP), even though account_projects existed locally.
  assert.equal((await request("GET", `/context/projects/${projectId}/export`, { token: creator.token })).status, 403);
  assert.equal((await request("GET", `/context/projects/${projectId}/publications/${pubRes.body.publicationId}`, { token: creator.token })).status, 403);
  const creatorMcpToken = await mintAgentToken(creator, "Creator Agent");
  assert.equal((await rpc("get_project_context", { project: projectId }, { token: creatorMcpToken })).result.isError, true);

  // Creator keeps their personal meetings intact.
  const creatorMeetings = await request("GET", "/meetings", { token: creator.token });
  assert.equal(creatorMeetings.status, 200);
  assert.ok(creatorMeetings.body.meetings.some(m => m.id === personalMeetingId && m.deleted === false));

  // Team (coAdmin as new owner + member) keeps all memberships, publications, and revisions intact.
  const teamExport = await request("GET", `/context/projects/${projectId}/export`, { token: coAdmin.token });
  assert.equal(teamExport.status, 200);
  assert.ok(teamExport.body.markdown.includes("Launch Checklist"));

  const memberRead = await request("GET", `/context/projects/${projectId}/publications/${pubRes.body.publicationId}`, {
    token: member.token,
  });
  assert.equal(memberRead.status, 200);

  const savedRev = await db.prepare("SELECT user_id, summary_md FROM imba_context_revisions WHERE id=?").bind(revRes.body.id).first();
  assert.equal(savedRev.user_id, coAdmin.userId);
  assert.equal(savedRev.summary_md, "## Planned Launch");
});

test("creator account deletion after promoting co-admin preserves shared project (no destructive ON DELETE CASCADE)", async (t) => {
  const { db, request, rpc, login, mintAgentToken, createProject } = createTestEnv(t);

  const creator = await login("founder@company.test");
  const survivingAdmin = await login("successor@company.test");
  const teammate = await login("teammate@company.test");

  const projectId = await createProject(creator, "Persistent Shared Project");

  // Record a personal meeting for creator (will be deleted with creator's personal account).
  const creatorPersonalMtg = randomUUID();
  assert.equal((await request("PUT", `/meetings/${creatorPersonalMtg}`, {
    token: creator.token,
    body: {
      title: "Founder Personal Note",
      startAt: "2026-12-08T12:00:00.000Z",
      endAt: "2026-12-08T13:00:00.000Z",
      baseRevision: 0,
      mutationId: randomUUID(),
      project: { id: projectId, name: "Persistent Shared Project" },
    },
  })).status, 200);

  // Invite survivingAdmin (admin) and teammate (member).
  const invAdmin = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: creator.token,
    body: { targetEmail: "successor@company.test", role: "admin", historicalScope: "full_project" },
  });
  assert.equal((await request("POST", "/context/invitations/accept", { token: survivingAdmin.token, body: { token: invAdmin.body.token } })).status, 200);

  const invTeammate = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: creator.token,
    body: { targetEmail: "teammate@company.test", role: "member", historicalScope: "full_project" },
  });
  assert.equal((await request("POST", "/context/invitations/accept", { token: teammate.token, body: { token: invTeammate.body.token } })).status, 200);

  // Create shared publication, revision, outbox event, tombstone, and task.
  const pub = await request("POST", `/context/projects/${projectId}/publications`, {
    token: creator.token,
    body: {
      meetingId: "team-kickoff",
      revisionId: "rev-kickoff",
      transcriptText: "Kickoff transcript retained for team.",
      summaryMd: "## Kickoff Summary\n- Team survives creator deletion",
    },
  });
  assert.equal(pub.status, 201);

  const rev = await request("POST", "/context/planner/revisions", {
    token: creator.token,
    body: { projectId, sessionId: "team-kickoff", summaryMd: "## Kickoff Plan" },
  });
  assert.equal(rev.status, 201);

  assert.equal((await request("POST", `/context/sync/${projectId}/mutations`, {
    token: creator.token,
    body: { idempotencyKey: "kickoff-note-1", eventType: "note_updated", payload: { title: "Kickoff Note" } },
  })).status, 200);

  assert.equal((await request("POST", `/context/sync/${projectId}/tombstones`, {
    token: creator.token,
    body: { entityType: "note", entityId: "obsolete-note", revision: 3 },
  })).status, 200);

  // Creator deletes their personal account directly (without leaving first; survivingAdmin is active co-admin).
  const deleted = await request("POST", "/account/delete", {
    token: creator.token,
    body: { confirmation: "DELETE" },
  });
  assert.equal(deleted.status, 202);

  // Creator's personal account and personal meeting are gone.
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_users WHERE user_id=?").bind(creator.userId).first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_meetings WHERE user_id=?").bind(creator.userId).first("n"), 0);

  // Shared project & all team data survived intact and re-linked to survivingAdmin!
  const sharedRow = await db.prepare("SELECT owner_user_id FROM imba_shared_projects WHERE project_id=?").bind(projectId).first();
  assert.equal(sharedRow.owner_user_id, survivingAdmin.userId);

  const pubRow = await db.prepare("SELECT user_id, published_by, summary_md FROM imba_publications WHERE id=?").bind(pub.body.publicationId).first();
  assert.equal(pubRow.user_id, survivingAdmin.userId);
  assert.equal(pubRow.published_by, "deleted-user");
  assert.match(pubRow.summary_md, /Team survives creator deletion/);

  const revRow = await db.prepare("SELECT user_id, summary_md FROM imba_context_revisions WHERE id=?").bind(rev.body.id).first();
  assert.equal(revRow.user_id, survivingAdmin.userId);
  assert.equal(revRow.summary_md, "## Kickoff Plan");

  const memRows = (await db.prepare("SELECT member_user_id, role, status FROM imba_project_memberships WHERE user_id=? AND project_id=? ORDER BY member_user_id").bind(survivingAdmin.userId, projectId).all()).results;
  assert.equal(memRows.length, 2);
  assert.ok(memRows.some(m => m.member_user_id === survivingAdmin.userId && m.role === "owner" && m.status === "active"));
  assert.ok(memRows.some(m => m.member_user_id === teammate.userId && m.role === "member" && m.status === "active"));

  const outboxCount = await db.prepare("SELECT COUNT(*) AS n FROM imba_sync_outbox WHERE user_id=? AND scope_id=?").bind(survivingAdmin.userId, projectId).first("n");
  assert.ok(outboxCount >= 3);

  const tombCount = await db.prepare("SELECT COUNT(*) AS n FROM imba_sync_tombstones WHERE user_id=? AND scope_id=?").bind(survivingAdmin.userId, projectId).first("n");
  assert.equal(tombCount, 1);

  // Surviving admin and teammate continue working via HTTP and MCP seamlessly.
  const teamRead = await request("GET", `/context/projects/${projectId}/publications/${pub.body.publicationId}`, {
    token: teammate.token,
  });
  assert.equal(teamRead.status, 200);
  assert.match(teamRead.body.publication.transcriptText, /Kickoff transcript retained/);

  const teamExport = await request("GET", `/context/projects/${projectId}/export`, {
    token: survivingAdmin.token,
  });
  assert.equal(teamExport.status, 200);
  assert.ok(teamExport.body.markdown.includes("Team survives creator deletion"));

  const teammateMcpToken = await mintAgentToken(teammate, "Teammate Agent");
  const mcpTranscript = await rpc("get_transcript", { meetingId: "team-kickoff" }, { token: teammateMcpToken });
  assert.equal(mcpTranscript.result.isError, false);
  assert.match(mcpTranscript.result.content[0].text, /Kickoff transcript retained/);
});

test("regression: apply_context_correction blocks from_join card unlock, pre-join segments, and cross-project segment hijacking", async (t) => {
  const { db, request, rpc, login, mintOAuthWriteToken, createProject } = createTestEnv(t);

  const creator = await login("corr-owner@company.test");
  const memberFromJoin = await login("corr-member@company.test");
  const restrictedAdmin = await login("corr-radmin@company.test");
  const coAdminA = await login("corr-coadmin@company.test");

  const projectA = await createProject(creator, "Correction Target Alpha");
  const projectB = await createProject(creator, "Correction Secret Beta");

  const tPre = "2026-12-01T10:00:00.000Z";
  const tJoin = "2026-12-05T10:00:00.000Z";
  const tPost = "2026-12-06T10:00:00.000Z";

  await db.batch([
    db.prepare("INSERT INTO account_project_cards(user_id, project_id, summary, active_goals_json, updated_at) VALUES (?, ?, 'Pre-join confidential card summary', '[\"Secret Goal\"]', ?)")
      .bind(creator.userId, projectA, tPre),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'mtg-pre', 'Pre Meeting', ?, ?, 1, 0, 'm-pre')")
      .bind(creator.userId, tPre, tPre),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'mtg-beta', 'Beta Meeting', ?, ?, 1, 0, 'm-beta')")
      .bind(creator.userId, tPost, tPost),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'mtg-priv', 'Private Meeting', ?, ?, 1, 0, 'm-priv')")
      .bind(creator.userId, tPost, tPost),
    db.prepare(`INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, routing_status, title, summary, clean_excerpt_md, revision, updated_at)
      VALUES (?, 'seg-pre-a', 'mtg-pre', 0, 'project_topic', ?, 'needs_review', 'Pre-join Alpha Topic', 'Pre summary', '- pre', 1, ?)`)
      .bind(creator.userId, projectA, tPre),
    db.prepare(`INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, routing_status, title, summary, clean_excerpt_md, revision, updated_at)
      VALUES (?, 'seg-beta', 'mtg-beta', 0, 'project_topic', ?, 'auto_assigned', 'Beta Confidential Topic', 'Beta summary', '- beta', 1, ?)`)
      .bind(creator.userId, projectB, tPost),
    db.prepare(`INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, routing_status, title, summary, clean_excerpt_md, revision, updated_at)
      VALUES (?, 'seg-unassigned', 'mtg-priv', 0, 'unassigned', NULL, 'needs_review', 'Creator Private Topic', 'Private', '- priv', 1, ?)`)
      .bind(creator.userId, tPost),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, status, priority, source_meeting_id, source_segment_id, updated_at) VALUES (?, 'task-pre-seg', ?, 'Pre-join seg task', 'open', 'high', 'mtg-pre', 'seg-pre-a', ?)")
      .bind(creator.userId, projectA, tPre),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, status, priority, source_meeting_id, source_segment_id, updated_at) VALUES (?, 'task-beta-seg', ?, 'Beta secret seg task', 'open', 'high', 'mtg-beta', 'seg-beta', ?)")
      .bind(creator.userId, projectB, tPost),
  ]);

  const invMember = await createInvitation(db, creator.userId, {
    projectId: projectA,
    targetEmail: "corr-member@company.test",
    role: "member",
    historicalScope: "from_join",
    historyCutoffAt: tJoin,
    nowMs: Date.parse(tJoin),
  });
  await acceptInvitation(db, {
    token: invMember.token,
    acceptingUserId: memberFromJoin.userId,
    verifiedEmail: "corr-member@company.test",
    nowMs: Date.parse(tJoin),
  });

  const invRestrictedAdmin = await createInvitation(db, creator.userId, {
    projectId: projectA,
    targetEmail: "corr-radmin@company.test",
    role: "admin",
    historicalScope: "from_join",
    historyCutoffAt: tJoin,
    nowMs: Date.parse(tJoin),
  });
  await acceptInvitation(db, {
    token: invRestrictedAdmin.token,
    acceptingUserId: restrictedAdmin.userId,
    verifiedEmail: "corr-radmin@company.test",
    nowMs: Date.parse(tJoin),
  });

  const invCoAdminA = await createInvitation(db, creator.userId, {
    projectId: projectA,
    targetEmail: "corr-coadmin@company.test",
    role: "admin",
    historicalScope: "full_project",
    nowMs: Date.parse(tJoin),
  });
  await acceptInvitation(db, {
    token: invCoAdminA.token,
    acceptingUserId: coAdminA.userId,
    verifiedEmail: "corr-coadmin@company.test",
    nowMs: Date.parse(tJoin),
  });

  const memberMcpToken = await mintOAuthWriteToken(memberFromJoin, "Member Corr");
  const rAdminMcpToken = await mintOAuthWriteToken(restrictedAdmin, "Restricted Admin Corr");
  const coAdminMcpToken = await mintOAuthWriteToken(coAdminA, "CoAdmin Corr");

  // 1a. from_join member is blocked on MCP apply_context_correction (both card-only & segment move).
  const memberCardAttempt = await rpc("apply_context_correction", {
    targetProject: projectA,
    matchPhrases: ["unlock-card"],
    notes: "Attempt to bump card updated_at",
  }, { token: memberMcpToken });
  assert.equal(memberCardAttempt.result.isError, true);
  assert.match(memberCardAttempt.result.content[0].text, /insufficient_role/);

  const memberSegAttempt = await rpc("apply_context_correction", {
    targetProject: projectA,
    segmentIds: ["seg-pre-a", "seg-beta"],
    matchPhrases: ["hijack"],
  }, { token: memberMcpToken });
  assert.equal(memberSegAttempt.result.isError, true);

  // HTTP POST /context/corrections also rejects from_join member.
  const httpMemberAttempt = await request("POST", "/context/corrections", {
    token: memberFromJoin.token,
    body: { ownerUserId: creator.userId, targetProjectId: projectA, matchPhrases: ["unlock-http"] },
  });
  assert.equal(httpMemberAttempt.status, 403);

  // 1b. Admin with from_join scope is also blocked from apply_context_correction.
  const rAdminAttempt = await rpc("apply_context_correction", {
    targetProject: projectA,
    segmentIds: ["seg-pre-a"],
    matchPhrases: ["admin-from-join"],
  }, { token: rAdminMcpToken });
  assert.equal(rAdminAttempt.result.isError, true);
  assert.match(rAdminAttempt.result.content[0].text, /historical_scope_restricted/);

  // 1c. full_project co-admin of Project A CANNOT pull segments from Project B or creator's unassigned meetings.
  const crossProjectAttempt = await rpc("apply_context_correction", {
    targetProject: projectA,
    segmentIds: ["seg-beta"],
    matchPhrases: ["beta-leak"],
  }, { token: coAdminMcpToken });
  assert.equal(crossProjectAttempt.result.isError, true);
  assert.match(crossProjectAttempt.result.content[0].text, /cross_project_segment_forbidden/);

  const unassignedAttempt = await rpc("apply_context_correction", {
    targetProject: projectA,
    segmentIds: ["seg-unassigned"],
    matchPhrases: ["priv-leak"],
  }, { token: coAdminMcpToken });
  assert.equal(unassignedAttempt.result.isError, true);
  assert.match(unassignedAttempt.result.content[0].text, /cross_project_segment_forbidden/);

  // Verify Project B's segment and task remain untouched in Project B.
  const betaSegRow = await db.prepare("SELECT project_id FROM meeting_topic_segments WHERE user_id=? AND id='seg-beta'").bind(creator.userId).first();
  const betaTaskRow = await db.prepare("SELECT project_id, updated_at FROM project_tasks WHERE user_id=? AND id='task-beta-seg'").bind(creator.userId).first();
  assert.equal(betaSegRow.project_id, projectB);
  assert.equal(betaTaskRow.project_id, projectB);
  assert.equal(betaTaskRow.updated_at, tPost);

  // 1d. Owner applying a legitimate post-join correction rule preserves historical card updated_at
  // so from_join member still cannot see pre-join confidential card summary or active goals.
  await applyUserCorrection(db, creator.userId, {
    targetProjectId: projectA,
    matchPhrases: ["post-join-vocab"],
    notes: "Post-join routing hint",
    now: tPost,
  });

  const cardAfter = await db.prepare("SELECT updated_at, key_entities_json FROM account_project_cards WHERE user_id=? AND project_id=?")
    .bind(creator.userId, projectA).first();
  assert.equal(cardAfter.updated_at, tPre);
  assert.ok(JSON.parse(cardAfter.key_entities_json).includes("post-join-vocab"));

  const memberBundleAfter = await request("GET", `/context/projects/${projectA}/bundle?ownerUserId=${creator.userId}`, {
    token: memberFromJoin.token,
  });
  assert.equal(memberBundleAfter.status, 200);
  assert.ok(!memberBundleAfter.body.contextMarkdown.includes("Pre-join confidential card summary"));
  assert.ok(!memberBundleAfter.body.contextMarkdown.includes("Secret Goal"));

  const memberMcpCtx = await rpc("get_project_context", { project: projectA }, { token: memberMcpToken });
  assert.equal(memberMcpCtx.result.isError, false);
  assert.ok(!memberMcpCtx.result.content[0].text.includes("Pre-join confidential card summary"));
});

test("regression: double ownership transfer A -> B -> C + B departure blocks ownerUserId=B with 403 membership_revoked", async (t) => {
  const { db, request, rpc, login, mintAgentToken, createProject } = createTestEnv(t);

  const userA = await login("chain-a@org.test");
  const userB = await login("chain-b@org.test");
  const userC = await login("chain-c@org.test");

  const projectId = await createProject(userA, "Ownership Chain Project");

  const invB = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: userA.token,
    body: { targetEmail: "chain-b@org.test", role: "admin", historicalScope: "full_project" },
  });
  assert.equal(invB.status, 201);
  assert.equal((await request("POST", "/context/invitations/accept", { token: userB.token, body: { token: invB.body.token } })).status, 200);

  const invC = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: userA.token,
    body: { targetEmail: "chain-c@org.test", role: "admin", historicalScope: "full_project" },
  });
  assert.equal(invC.status, 201);
  assert.equal((await request("POST", "/context/invitations/accept", { token: userC.token, body: { token: invC.body.token } })).status, 200);

  // Transfer A -> B, then B -> C.
  const tAB = await request("POST", `/context/projects/${projectId}/transfer-ownership`, {
    token: userA.token,
    body: { newOwnerUserId: userB.userId, previousOwnerRole: "admin" },
  });
  assert.equal(tAB.status, 200);
  assert.equal(tAB.body.ownerUserId, userB.userId);

  const tBC = await request("POST", `/context/projects/${projectId}/transfer-ownership`, {
    token: userB.token,
    body: { newOwnerUserId: userC.userId, previousOwnerRole: "admin" },
  });
  assert.equal(tBC.status, 200);
  assert.equal(tBC.body.ownerUserId, userC.userId);

  // B still retains a local account_projects row from being intermediate owner.
  const staleBProj = await db.prepare("SELECT id FROM account_projects WHERE user_id=? AND id=?").bind(userB.userId, projectId).first();
  assert.equal(staleBProj.id, projectId);

  // B leaves the shared project.
  const bLeaves = await request("POST", `/context/projects/${projectId}/leave`, {
    token: userB.token,
    body: {},
  });
  assert.equal(bLeaves.status, 200);
  assert.equal(bLeaves.body.status, "revoked");

  // B is strictly rejected with 403 membership_revoked even when explicitly passing ownerUserId=B.
  const directAuthz = await resolveAuthorizedProjectCorpus(db, userB.userId, {
    ownerUserId: userB.userId,
    projectId,
    capability: "read",
  });
  assert.equal(directAuthz.allowed, false);
  assert.equal(directAuthz.status, 403);
  assert.equal(directAuthz.reason, "membership_revoked");

  const bExport = await request("GET", `/context/projects/${projectId}/export?ownerUserId=${encodeURIComponent(userB.userId)}`, {
    token: userB.token,
  });
  assert.equal(bExport.status, 403);
  assert.equal(bExport.body.error, "membership_revoked");

  const bBundle = await request("GET", `/context/projects/${projectId}/bundle?ownerUserId=${encodeURIComponent(userB.userId)}`, {
    token: userB.token,
  });
  assert.equal(bBundle.status, 403);
  assert.equal(bBundle.body.error, "membership_revoked");

  const bOutbox = await request("GET", `/context/sync/${projectId}/outbox?ownerUserId=${encodeURIComponent(userB.userId)}&since=0`, {
    token: userB.token,
  });
  assert.equal(bOutbox.status, 403);
  assert.equal(bOutbox.body.error, "membership_revoked");

  const bMcpToken = await mintAgentToken(userB, "Revoked B Agent");
  const bMcp = await rpc("get_project_context", { project: projectId }, { token: bMcpToken });
  assert.equal(bMcp.result.isError, true);

  // C remains canonical owner with full access.
  const cExport = await request("GET", `/context/projects/${projectId}/export`, { token: userC.token });
  assert.equal(cExport.status, 200);
});

test("regression: lint_project_wiki redacts pre-join counts/summary/gaps and whatsapp-findings filters by actor historical_scope", async (t) => {
  const { db, request, rpc, login, mintAgentToken, createProject } = createTestEnv(t, {
    IMBA_WHATSAPP_PILOT_ENABLED: "on",
  });

  const creator = await login("lint-owner@company.test");
  const memberFromJoin = await login("lint-join@company.test");
  const guestSubset = await login("lint-guest@company.test");

  const projectId = await createProject(creator, "Scoped Lint & WA Project");

  const tPre = "2026-10-01T10:00:00.000Z";
  const tJoin = "2026-12-05T10:00:00.000Z";
  const tPost = "2026-12-08T10:00:00.000Z";

  await db.batch([
    db.prepare("INSERT INTO account_project_cards(user_id, project_id, summary, updated_at) VALUES (?, ?, 'Pre-join confidential executive summary', ?)")
      .bind(creator.userId, projectId, tPre),
    db.prepare("INSERT INTO project_repositories(user_id, id, project_id, repo_full_name, updated_at) VALUES (?, 'repo-1', ?, 'org/scoped-repo', ?)")
      .bind(creator.userId, projectId, tPre),
    db.prepare("INSERT INTO project_tasks(user_id, id, project_id, title, status, priority, depends_on_json, updated_at) VALUES (?, 't-pre-stale', ?, 'Pre-join stale blocked task', 'blocked', 'high', '[\"pre-join-dep\"]', ?)")
      .bind(creator.userId, projectId, tPre),
    db.prepare("INSERT INTO project_decisions(user_id, id, project_id, decision, rationale, decided_by, decided_at) VALUES (?, 'd-pre-1', ?, 'Cobrar licencia mensual por colegio piloto', 'Inicial', 'Team', ?)")
      .bind(creator.userId, projectId, tPre),
    db.prepare("INSERT INTO project_decisions(user_id, id, project_id, decision, rationale, decided_by, decided_at) VALUES (?, 'd-pre-2', ?, 'Cobrar licencia anual gratis por colegio piloto', 'Cambio', 'Team', ?)")
      .bind(creator.userId, projectId, "2026-10-02T10:00:00.000Z"),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'm-pre-lint', 'Pre Lint', ?, ?, 1, 0, 'm1')")
      .bind(creator.userId, tPre, tPre),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'm-post-lint', 'Post Lint', ?, ?, 1, 0, 'm2')")
      .bind(creator.userId, tPost, tPost),
    db.prepare(`INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, routing_status, title, summary, clean_excerpt_md, revision, updated_at)
      VALUES (?, 'seg-pre-rev-1', 'm-pre-lint', 0, 'project_topic', ?, 'needs_review', 'Pre pending 1', '', '', 1, ?)`)
      .bind(creator.userId, projectId, tPre),
    db.prepare(`INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, routing_status, title, summary, clean_excerpt_md, revision, updated_at)
      VALUES (?, 'seg-pre-rev-2', 'm-pre-lint', 1, 'project_topic', ?, 'needs_review', 'Pre pending 2', '', '', 1, ?)`)
      .bind(creator.userId, projectId, tPre),
    db.prepare(`INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, routing_status, title, summary, clean_excerpt_md, revision, updated_at)
      VALUES (?, 'seg-post-rev-1', 'm-post-lint', 0, 'project_topic', ?, 'needs_review', 'Post pending 1', '', '', 1, ?)`)
      .bind(creator.userId, projectId, tPost),
    db.prepare(`INSERT INTO imba_whatsapp_findings(user_id, id, project_id, chat_id, finding, observed_at, opaque_source_ref, dedup_fingerprint, observed_from, observed_to)
      VALUES (?, 'wa-pre', ?, 'chat-1', 'Secret pre-join WhatsApp finding', ?, 'wa:chat-1:pre', 'fp-pre', ?, ?)`)
      .bind(creator.userId, projectId, tPre, tPre, tPost),
    db.prepare(`INSERT INTO imba_whatsapp_findings(user_id, id, project_id, chat_id, finding, observed_at, opaque_source_ref, dedup_fingerprint, observed_from, observed_to)
      VALUES (?, 'wa-post', ?, 'chat-1', 'Visible post-join WhatsApp finding', ?, 'wa:chat-1:post', 'fp-post', ?, ?)`)
      .bind(creator.userId, projectId, tPost, tPre, tPost),
  ]);

  const joinInv = await createInvitation(db, creator.userId, {
    projectId,
    targetEmail: "lint-join@company.test",
    role: "member",
    historicalScope: "from_join",
    historyCutoffAt: tJoin,
    nowMs: Date.parse(tJoin),
  });
  await acceptInvitation(db, {
    token: joinInv.token,
    acceptingUserId: memberFromJoin.userId,
    verifiedEmail: "lint-join@company.test",
    nowMs: Date.parse(tJoin),
  });

  const guestInv = await createInvitation(db, creator.userId, {
    projectId,
    targetEmail: "lint-guest@company.test",
    role: "guest",
    historicalScope: "explicit_subset",
    explicitItemIds: ["wa-post"],
    nowMs: Date.parse(tPost),
  });
  await acceptInvitation(db, {
    token: guestInv.token,
    acceptingUserId: guestSubset.userId,
    verifiedEmail: "lint-guest@company.test",
    nowMs: Date.parse(tPost),
  });

  // Creator sees full unfiltered lint counts (1 blocked, 1 stale, 1 contradiction, 3 pending segments).
  const creatorMcpToken = await mintAgentToken(creator, "Creator Lint");
  const creatorLint = JSON.parse((await rpc("lint_project_wiki", { project: projectId, staleDays: 14 }, { token: creatorMcpToken })).result.content[0].text);
  assert.equal(creatorLint.stale_tasks.length, 1);
  assert.equal(creatorLint.blocked_tasks.length, 1);
  assert.equal(creatorLint.potential_contradictions.length, 1);
  assert.equal(creatorLint.pending_review_segments.length, 3);
  assert.ok(creatorLint.gaps.some(g => g.includes("3 bloque(s)")));

  // from_join member sees ZERO pre-join counts in summary, gaps, and arrays (only the 1 post-join pending segment).
  const memberMcpToken = await mintAgentToken(memberFromJoin, "Member Lint");
  const memberLint = JSON.parse((await rpc("lint_project_wiki", { project: projectId, staleDays: 14 }, { token: memberMcpToken })).result.content[0].text);
  assert.equal(memberLint.stale_tasks.length, 0);
  assert.equal(memberLint.blocked_tasks.length, 0);
  assert.equal(memberLint.potential_contradictions.length, 0);
  assert.deepEqual(memberLint.pending_review_segments.map(s => s.id), ["seg-post-rev-1"]);
  assert.ok(memberLint.gaps.some(g => g.includes("1 bloque(s)")));
  assert.ok(!memberLint.gaps.some(g => g.includes("3 bloque(s)")));
  assert.match(memberLint.summary, /0 bloqueadas, 0 estancadas \(>14d\), 0 posibles contradicciones/);

  // GET /context/projects/:projectId/whatsapp-findings enforces actor's historical_scope.
  const creatorWa = await request("GET", `/context/projects/${projectId}/whatsapp-findings`, { token: creator.token });
  assert.equal(creatorWa.status, 200);
  assert.ok(creatorWa.body.markdown.includes("Secret pre-join WhatsApp finding"));
  assert.ok(creatorWa.body.markdown.includes("Visible post-join WhatsApp finding"));

  const memberWa = await request("GET", `/context/projects/${projectId}/whatsapp-findings?ownerUserId=${creator.userId}`, {
    token: memberFromJoin.token,
  });
  assert.equal(memberWa.status, 200);
  assert.ok(memberWa.body.markdown.includes("Visible post-join WhatsApp finding"));
  assert.ok(!memberWa.body.markdown.includes("Secret pre-join WhatsApp finding"));
  assert.ok(!memberWa.body.markdown.includes(tPre));

  const guestWa = await request("GET", `/context/projects/${projectId}/whatsapp-findings?ownerUserId=${creator.userId}`, {
    token: guestSubset.token,
  });
  assert.equal(guestWa.status, 200);
  assert.ok(guestWa.body.markdown.includes("Visible post-join WhatsApp finding"));
  assert.ok(!guestWa.body.markdown.includes("Secret pre-join WhatsApp finding"));
});

test("regression: current owner self-revoke re-links ownership to co-admin and checks membership.revision against tombstone.revision", async (t) => {
  const { db, request, rpc, login, mintAgentToken, createProject } = createTestEnv(t);

  const creator = await login("selfrev-a@org.test");
  const coAdmin = await login("selfrev-b@org.test");

  const projectId = await createProject(creator, "Owner Self-Revoke Project");

  const inv = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: creator.token,
    body: { targetEmail: "selfrev-b@org.test", role: "admin", historicalScope: "full_project" },
  });
  assert.equal(inv.status, 201);
  assert.equal((await request("POST", "/context/invitations/accept", { token: coAdmin.token, body: { token: inv.body.token } })).status, 200);

  // Transfer ownership to coAdmin so coAdmin is current owner WITH an imba_project_memberships row.
  const xfer = await transferProjectOwnership(db, creator.userId, {
    projectId,
    newOwnerUserId: coAdmin.userId,
    previousOwnerRole: "admin",
  });
  assert.equal(xfer.ok, true);

  // Current owner (coAdmin) self-revokes via revokeMembership (HTTP DELETE/POST revoke).
  const selfRev = await request("POST", `/context/projects/${projectId}/memberships/${coAdmin.userId}/revoke`, {
    token: coAdmin.token,
    body: {},
  });
  assert.equal(selfRev.status, 200);
  assert.equal(selfRev.body.status, "revoked");
  assert.equal(selfRev.body.ownerUserId, creator.userId);

  // imba_shared_projects and creator's membership re-linked cleanly.
  const shared = await db.prepare("SELECT owner_user_id FROM imba_shared_projects WHERE project_id=?").bind(projectId).first();
  assert.equal(shared.owner_user_id, creator.userId);

  const creatorMem = await db.prepare("SELECT role, status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(creator.userId, projectId, creator.userId).first();
  assert.equal(creatorMem.role, "owner");
  assert.equal(creatorMem.status, "active");

  const revokedMem = await db.prepare("SELECT status, revision FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(creator.userId, projectId, coAdmin.userId).first();
  const tombstone = await db.prepare("SELECT revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=?")
    .bind(creator.userId, projectId, coAdmin.userId).first();
  assert.equal(revokedMem.status, "revoked");
  assert.equal(Number(tombstone.revision), Number(revokedMem.revision));

  // Revoked ex-owner coAdmin is blocked on HTTP and MCP; surviving creator works normally.
  assert.equal((await request("GET", `/context/projects/${projectId}/export`, { token: coAdmin.token })).status, 403);
  const coAdminMcp = await mintAgentToken(coAdmin, "Revoked Self Agent");
  assert.equal((await rpc("get_project_context", { project: projectId }, { token: coAdminMcp })).result.isError, true);
  assert.equal((await request("GET", `/context/projects/${projectId}/export`, { token: creator.token })).status, 200);

  // Verify membership.revision vs tombstone.revision comparison on actorUserId === resolvedOwner directly:
  // If canonical owner somehow has an active membership row at rev=3 and a tombstone at rev=3, access is denied;
  // if membership rev is bumped to 4 (> tombstone rev 3), access is restored.
  await db.prepare(`
    INSERT INTO imba_sync_tombstones(user_id, scope_id, entity_type, entity_id, deleted_at, deleted_by, revision)
    VALUES (?, ?, 'membership', ?, ?, ?, 3)
  `).bind(creator.userId, projectId, creator.userId, "2026-12-09T00:00:00.000Z", creator.userId).run();
  await db.prepare("UPDATE imba_project_memberships SET revision=3 WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(creator.userId, projectId, creator.userId).run();

  const revEqualBlocked = await resolveAuthorizedProjectCorpus(db, creator.userId, { projectId, capability: "read" });
  assert.equal(revEqualBlocked.allowed, false);
  assert.equal(revEqualBlocked.reason, "membership_revoked");

  await db.prepare("UPDATE imba_project_memberships SET revision=4 WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(creator.userId, projectId, creator.userId).run();
  const revNewerAllowed = await resolveAuthorizedProjectCorpus(db, creator.userId, { projectId, capability: "read" });
  assert.equal(revNewerAllowed.allowed, true);
});
