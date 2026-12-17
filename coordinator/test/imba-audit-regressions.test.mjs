import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { deleteAccount } from "../src/account-deletion.mjs";
import { putProject } from "../src/account-projects.mjs";
import { createContextItem, updateContextItem } from "../src/imba-context-items.mjs";
import { ensureImbaSchema, resolveAuthorizedProjectCorpus } from "../src/imba-authz.mjs";
import { acceptInvitation, approveMembership, changeMemberRole, createInvitation, offboardMember, projectInbox } from "../src/imba-memberships.mjs";
import { pullOutboxSince } from "../src/imba-sync.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const ORIGIN = "https://halle.test";
const PREFIX = ORIGIN + "/account/v1";

// A database created before the shared-project tables dropped their foreign keys still carries
// `ON DELETE CASCADE`, because `CREATE TABLE IF NOT EXISTS` never rebuilds a table. Every behaviour
// that touches those tables is checked at both ages: the two must not diverge.
const LEGACY_CASCADE_DDL = `
DROP TABLE IF EXISTS imba_project_memberships;
DROP TABLE IF EXISTS imba_project_invitations;
DROP TABLE IF EXISTS imba_publications;

CREATE TABLE imba_project_memberships (
    user_id          TEXT NOT NULL,
    project_id       TEXT NOT NULL,
    member_user_id   TEXT NOT NULL,
    member_email     TEXT NOT NULL,
    role             TEXT NOT NULL CHECK (role IN ('owner', 'admin', 'member', 'guest')),
    status           TEXT NOT NULL CHECK (status IN ('active', 'pending_approval', 'revoked')),
    historical_scope TEXT NOT NULL DEFAULT 'from_join' CHECK (historical_scope IN ('from_join', 'explicit_subset', 'full_project')),
    revision         INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at       TEXT NOT NULL,
    revoked_at       TEXT,
    PRIMARY KEY (user_id, project_id, member_user_id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE
);

CREATE TABLE imba_project_invitations (
    user_id              TEXT NOT NULL,
    id                   TEXT NOT NULL,
    project_id           TEXT NOT NULL,
    target_email         TEXT NOT NULL,
    role                 TEXT NOT NULL CHECK (role IN ('admin', 'member', 'guest')),
    token_hash           TEXT NOT NULL UNIQUE,
    historical_scope     TEXT NOT NULL DEFAULT 'from_join' CHECK (historical_scope IN ('from_join', 'explicit_subset', 'full_project')),
    requires_approval    INTEGER NOT NULL DEFAULT 0 CHECK (requires_approval IN (0, 1)),
    expires_at           INTEGER NOT NULL,
    consumed_at          INTEGER,
    consumed_by_user_id  TEXT,
    revoked_at           INTEGER,
    created_at           INTEGER NOT NULL,
    PRIMARY KEY (user_id, id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE
);

CREATE TABLE imba_publications (
    user_id         TEXT NOT NULL,
    id              TEXT NOT NULL,
    project_id      TEXT NOT NULL,
    meeting_id      TEXT NOT NULL,
    revision_id     TEXT NOT NULL,
    audience_json   TEXT NOT NULL,
    artifact_type   TEXT NOT NULL CHECK (artifact_type IN ('meeting_full', 'context_export')),
    transcript_text TEXT,
    summary_md      TEXT NOT NULL,
    published_by    TEXT NOT NULL,
    published_at    TEXT NOT NULL,
    revoked_at      TEXT,
    PRIMARY KEY (user_id, id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE
);
`;

function createTestEnv(t, envOverrides = {}) {
  const codes = new Map();
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());

  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: "synthetic-audit-regression-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: ORIGIN,
    ACCOUNT_DELETION_ENABLED: "yes",
    ACCOUNT_MCP: "on",
    ACCOUNT_CONTEXT_MCP: "on",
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
      body: text && ct.includes("application/json") ? JSON.parse(text) : text || null,
    };
  }

  async function rpc(toolName, args = {}, { token } = {}) {
    const response = await accountWorker.fetch(
      new Request(ORIGIN + "/mcp", {
        method: "POST",
        headers: { "authorization": `Bearer ${token}`, "content-type": "application/json" },
        body: JSON.stringify({
          jsonrpc: "2.0", id: 1, method: "tools/call",
          params: { name: toolName, arguments: args },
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

  async function createProject(session, name, id = randomUUID()) {
    const put = await request("PUT", `/projects/${id}`, { token: session.token, body: { baseRevision: 0, name } });
    assert.equal(put.status, 200, JSON.stringify(put.body));
    return id;
  }

  async function join(owner, projectId, session, email, role, extra = {}) {
    const invited = await request("POST", `/context/projects/${projectId}/invitations`, {
      token: owner.token,
      body: { targetEmail: email, role, ...extra },
    });
    assert.equal(invited.status, 201, JSON.stringify(invited.body));
    const accepted = await request("POST", "/context/invitations/accept", {
      token: session.token,
      body: { token: invited.body.token },
    });
    assert.equal(accepted.status, 200, JSON.stringify(accepted.body));
    return accepted.body;
  }

  return { env, db, request, rpc, login, mintAgentToken, createProject, join };
}

const sharedEnv = (t, overrides = {}) => createTestEnv(t, { ACCOUNT_SHARED_PROJECTS: "on", ...overrides });

// A project whose owner has stepped back to plain member and whose only two admins are peers:
// the setup every last-admin rule is about. An owner with no membership row of their own is an
// admin by default, so that row has to exist and read `member`.
async function seedTwoAdminProject(db) {
  for (const userId of ["project-owner", "admin-one", "admin-two", "plain-member"]) {
    await db.prepare("INSERT INTO account_users(user_id) VALUES (?)").bind(userId).run();
  }
  await db.prepare("INSERT INTO account_projects(user_id,id,name) VALUES ('project-owner','proj-8','Two Admins')").run();
  await db.prepare(
    "INSERT INTO account_project_state(user_id,id,revision,deleted,archived,name_key) VALUES ('project-owner','proj-8',1,0,0,'two admins')"
  ).run();
  await db.prepare(`
    INSERT INTO imba_shared_projects(project_id,owner_user_id,name,created_by_user_id,created_at,updated_at)
    VALUES ('proj-8','project-owner','Two Admins','project-owner','t0','t0')
  `).run();
  for (const [memberId, role] of [
    ["project-owner", "member"], ["admin-one", "admin"], ["admin-two", "admin"], ["plain-member", "member"],
  ]) {
    await db.prepare(`
      INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
      VALUES ('project-owner','proj-8',?,?,?,'active','full_project',1,'t0')
    `).bind(memberId, `${memberId}@shared.test`, role).run();
  }
}

// The canonical owner of a project is an admin of it unless a membership row of their own says
// otherwise, so a last-admin scenario needs that row to exist and to read `member`.
async function stepOwnerBackToMember(db, ownerUserId, projectId) {
  await db.prepare(`
    INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
    VALUES (?, ?, ?, 'owner@shared.test', 'member', 'active', 'full_project', 1, '2026-12-01T00:00:00.000Z')
    ON CONFLICT(user_id, project_id, member_user_id) DO UPDATE SET role='member'
  `).bind(ownerUserId, projectId, ownerUserId).run();
}

async function seedPublication(db, { userId, projectId, meetingId, transcript, publishedAt = "2026-12-01T00:00:00.000Z" }) {
  await db.prepare(`
    INSERT INTO imba_publications (user_id, id, project_id, meeting_id, revision_id, audience_json,
      artifact_type, transcript_text, summary_md, published_by, published_at, revoked_at)
    VALUES (?, ?, ?, ?, 'rev-1', '[]', 'meeting_full', ?, 'summary', ?, ?, NULL)
  `).bind(userId, randomUUID(), projectId, meetingId, transcript, userId, publishedAt).run();
}

// ---------------------------------------------------------------------------------------------
// A. Single-user parity. These paths ship with ACCOUNT_SHARED_PROJECTS off, so every assertion
// here is about an account that shares nothing with anybody.
// ---------------------------------------------------------------------------------------------

test("legacy parity: a deleted meeting's transcript is not served again through its publication", async (t) => {
  const { db, rpc, login, mintAgentToken, createProject } = createTestEnv(t);
  const user = await login("solo-deleted@parity.test");
  const agent = await mintAgentToken(user);
  const projectId = await createProject(user, "Solo");
  const meetingId = randomUUID().toLowerCase();

  await db.prepare(
    "INSERT INTO account_meetings(user_id,id,title,start_at,end_at,deleted,revision,last_mutation) VALUES (?,?,?,?,?,1,1,1)"
  ).bind(user.userId, meetingId, "Deleted meeting", "2026-12-01T00:00:00.000Z", "2026-12-01T01:00:00.000Z").run();
  await seedPublication(db, {
    userId: user.userId, projectId, meetingId, transcript: "TRANSCRIPT OF A DELETED MEETING",
  });

  const read = await rpc("get_transcript", { meetingId }, { token: agent });
  assert.equal(read.result.isError, true);
  assert.ok(!JSON.stringify(read.result).includes("TRANSCRIPT OF A DELETED MEETING"));
});

test("legacy parity: an account's own publications are not listed as extra meetings", async (t) => {
  const { db, rpc, login, mintAgentToken, createProject } = createTestEnv(t);
  const user = await login("solo-listing@parity.test");
  const agent = await mintAgentToken(user);
  const projectId = await createProject(user, "Solo Listing");
  const meetingId = randomUUID().toLowerCase();

  await seedPublication(db, {
    userId: user.userId, projectId, meetingId, transcript: "needle in a published transcript",
  });

  const listed = await rpc("list_meetings", {}, { token: agent });
  const searched = await rpc("search_transcripts", { query: "needle" }, { token: agent });
  assert.deepEqual(JSON.parse(listed.result.content[0].text).meetings, []);
  assert.deepEqual(JSON.parse(searched.result.content[0].text).meetings, []);
});

test("legacy parity: a publication in another account's namespace is never served as this account's", async (t) => {
  const { db, rpc, login, mintAgentToken, createProject } = createTestEnv(t);
  const victim = await login("victim-namespace@parity.test");
  const reader = await login("reader-namespace@parity.test");
  const agent = await mintAgentToken(reader);
  const projectId = await createProject(victim, "Victim Project");
  const meetingId = randomUUID().toLowerCase();

  await seedPublication(db, {
    userId: victim.userId, projectId, meetingId, transcript: "VICTIM ONLY TRANSCRIPT",
  });
  // The reader registers the very same project id in their own namespace.
  await createProject(reader, "Reader Clone", projectId);

  const read = await rpc("get_transcript", { meetingId }, { token: agent });
  assert.ok(!JSON.stringify(read.result).includes("VICTIM ONLY TRANSCRIPT"));
});

test("legacy parity: concurrent schema migrations never raise duplicate column name", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  // A database that predates the scope columns, as a cold deploy finds it.
  await db.exec(LEGACY_CASCADE_DDL);

  // Two requests inside one isolate share the migration; two isolates still race the same ALTER.
  const isolateA = { ...db };
  const isolateB = { ...db };
  await Promise.all([
    ensureImbaSchema(isolateA),
    ensureImbaSchema(isolateA),
    ensureImbaSchema(isolateB),
    ensureImbaSchema(isolateB),
  ]);

  const columns = (await db.prepare("PRAGMA table_info(imba_project_memberships)").all()).results.map(r => r.name);
  assert.ok(columns.includes("history_cutoff_at"));
  assert.ok(columns.includes("explicit_item_ids_json"));
  assert.ok(columns.includes("grant_id"));
});

test("legacy parity: a project id the caller has no membership row for is not an existence oracle", async (t) => {
  const { request, login, createProject } = createTestEnv(t);
  const owner = await login("oracle-owner@parity.test");
  const stranger = await login("oracle-stranger@parity.test");
  const real = await createProject(owner, "Real Project");
  const invented = randomUUID();

  const onReal = await request("GET", `/context/projects/${real}/bundle?ownerUserId=${owner.userId}`, { token: stranger.token });
  const onInvented = await request("GET", `/context/projects/${invented}/bundle?ownerUserId=${owner.userId}`, { token: stranger.token });
  assert.equal(onReal.status, 404);
  assert.deepEqual(onReal.body, onInvented.body);
});

// ---------------------------------------------------------------------------------------------
// bf96558: the fixes that commit made, kept honest.
// ---------------------------------------------------------------------------------------------

test("a member cannot forge a membership tombstone through the generic sync route", async (t) => {
  const { request, login, createProject, join } = sharedEnv(t);
  const owner = await login("tomb-owner@shared.test");
  const member = await login("tomb-member@shared.test");
  const projectId = await createProject(owner, "Tombstone Target");
  await join(owner, projectId, member, "tomb-member@shared.test", "member");

  const forged = await request("POST", `/context/sync/${projectId}/tombstones`, {
    token: member.token,
    body: { entityType: "membership", entityId: owner.userId, revision: 999999 },
  });
  assert.equal(forged.status, 403);
  assert.equal(forged.body.error, "membership_tombstone_forbidden");

  const ownerStillReads = await request("GET", `/context/projects/${projectId}/bundle`, { token: owner.token });
  assert.equal(ownerStillReads.status, 200);
});

test("a tombstone written in another namespace cannot lock a victim out of their own project", async (t) => {
  const { request, login, createProject } = sharedEnv(t);
  const victim = await login("legacy-victim@shared.test");
  const attacker = await login("legacy-attacker@shared.test");
  const projectId = await createProject(victim, "Victim Legacy");
  // The attacker registers the same id in their own namespace, so the route authorizes them there.
  await createProject(attacker, "Attacker Clone", projectId);

  await request("POST", `/context/sync/${projectId}/tombstones`, {
    token: attacker.token,
    body: { entityType: "membership", entityId: victim.userId, revision: 999999 },
  });

  const victimReads = await request("GET", `/context/projects/${projectId}/bundle`, { token: victim.token });
  assert.equal(victimReads.status, 200);
});

test("a member cannot revoke the project owner", async (t) => {
  const { request, login, createProject, join } = sharedEnv(t);
  const owner = await login("revoke-owner@shared.test");
  const member = await login("revoke-member@shared.test");
  const projectId = await createProject(owner, "Owner Safe");
  await join(owner, projectId, member, "revoke-member@shared.test", "member");

  const attempt = await request("DELETE", `/context/projects/${projectId}/memberships/${owner.userId}`, {
    token: member.token,
  });
  assert.equal(attempt.status, 403);
  assert.equal((await request("GET", `/context/projects/${projectId}/bundle`, { token: owner.token })).status, 200);
});

test("a co-admin cannot widen their own historical scope", async (t) => {
  const { request, login, createProject, join } = sharedEnv(t);
  const owner = await login("scope-owner@shared.test");
  const admin = await login("scope-admin@shared.test");
  const projectId = await createProject(owner, "Scope Guard");
  const joined = await join(owner, projectId, admin, "scope-admin@shared.test", "admin");
  assert.equal(joined.historicalScope, "from_join");

  const escalate = await request("POST", `/context/projects/${projectId}/memberships/${admin.userId}/role`, {
    token: admin.token,
    body: { historicalScope: "full_project" },
  });
  assert.equal(escalate.status, 403);
  assert.equal(escalate.body.error, "cannot_change_own_scope");
});

test("a project id another account already uses cannot be promoted to a shared project", async (t) => {
  const { db, request, login, createProject } = sharedEnv(t);
  const victim = await login("collide-victim@shared.test");
  const attacker = await login("collide-attacker@shared.test");
  const sharedId = randomUUID();
  await createProject(victim, "Victim Work", sharedId);
  await createProject(attacker, "Attacker Work", sharedId);

  await assert.rejects(
    () => createInvitation(db, attacker.userId, {
      projectId: sharedId, targetEmail: "accomplice@shared.test", role: "admin",
    }),
    /project_id_conflict/,
  );
  assert.equal((await request("GET", `/context/projects/${sharedId}/bundle`, { token: victim.token })).status, 200);
});

test("with the flag off the shared routes are closed and the personal bundle still answers", async (t) => {
  const { request, login, createProject } = createTestEnv(t);
  const owner = await login("flagoff-owner@parity.test");
  const projectId = await createProject(owner, "Flag Off");

  for (const [method, path, body] of [
    ["POST", `/context/projects/${projectId}/invitations`, { targetEmail: "x@parity.test", role: "member" }],
    ["GET", `/context/projects/${projectId}/memberships`, undefined],
    ["POST", "/context/invitations/accept", { token: "anything" }],
  ]) {
    const res = await request(method, path, { token: owner.token, body });
    assert.equal(res.status, 403, `${method} ${path}`);
    assert.equal(res.body.error, "shared_projects_disabled");
  }

  assert.equal((await request("GET", `/context/projects/${projectId}/bundle`, { token: owner.token })).status, 200);
  assert.equal((await request("GET", `/context/projects/${projectId}/export`, { token: owner.token })).status, 200);
});

// ---------------------------------------------------------------------------------------------
// B. Shared-project correctness.
// ---------------------------------------------------------------------------------------------

for (const age of ["fresh", "legacy"]) {
  test(`deleting a project clears its shared rows on a ${age} database`, async (t) => {
    const db = openAccountDatabase(":memory:");
    t.after(() => db.close());
    if (age === "legacy") await db.exec(LEGACY_CASCADE_DDL);

    for (const userId of ["owner-1", "member-1"]) {
      await db.prepare("INSERT INTO account_users(user_id) VALUES (?)").bind(userId).run();
    }
    await db.prepare("INSERT INTO account_projects(user_id,id,name) VALUES ('owner-1','proj-1','Team')").run();
    await db.prepare(
      "INSERT INTO account_project_state(user_id,id,revision,deleted,archived,name_key) VALUES ('owner-1','proj-1',1,0,0,'team')"
    ).run();
    await db.prepare(`
      INSERT INTO imba_shared_projects(project_id,owner_user_id,name,created_by_user_id,created_at,updated_at)
      VALUES ('proj-1','owner-1','Team','owner-1','t0','t0')
    `).run();
    for (const [memberId, role] of [["owner-1", "owner"], ["member-1", "member"]]) {
      await db.prepare(`
        INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
        VALUES ('owner-1','proj-1',?,?,?,'active','full_project',1,'t0')
      `).bind(memberId, `${memberId}@shared.test`, role).run();
    }
    await db.prepare(`
      INSERT INTO imba_project_invitations(user_id,id,project_id,target_email,role,token_hash,historical_scope,requires_approval,expires_at,created_at)
      VALUES ('owner-1','inv-1','proj-1','pending@shared.test','member','hash-1','from_join',0,9999999999999,1)
    `).run();
    await seedPublication(db, {
      userId: "owner-1", projectId: "proj-1", meetingId: "mtg-1", transcript: "TEAM TRANSCRIPT",
    });

    const before = await resolveAuthorizedProjectCorpus(db, "member-1", { projectId: "proj-1", capability: "read" });
    assert.equal(before.allowed, true);

    const deleted = await putProject({ baseRevision: 1, deleted: true }, { ACCOUNT_DB: db }, "owner-1", "proj-1");
    assert.equal(deleted.status, 200);

    for (const table of ["imba_project_memberships", "imba_project_invitations", "imba_publications", "imba_shared_projects"]) {
      const { results } = await db.prepare(`SELECT 1 AS hit FROM ${table}`).all();
      assert.deepEqual(results, [], `${table} on a ${age} database`);
    }
    const after = await resolveAuthorizedProjectCorpus(db, "member-1", { projectId: "proj-1", capability: "read" });
    assert.equal(after.allowed, false);
    assert.equal(after.status, 404);

    const retired = await pullOutboxSince(db, "member-1", "proj-1", 0, { ownerUserId: "owner-1" });
    assert.equal(retired.status, 403);
    assert.equal(retired.error, "membership_revoked");
    assert.equal(retired.purgeCaches, true);
    assert.equal(retired.projectId, "proj-1");
    const unrelated = await pullOutboxSince(db, "other-user", "proj-1", 0, { ownerUserId: "owner-1" });
    assert.equal(unrelated.status, 404);
    assert.equal(unrelated.purgeCaches, undefined);
  });
}

test("an ex-owner deleting the label they kept does not reach the project they handed over", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  for (const userId of ["ex-owner", "new-owner"]) {
    await db.prepare("INSERT INTO account_users(user_id) VALUES (?)").bind(userId).run();
  }
  // Both accounts still carry a local label for the project; the shared record names the new owner.
  for (const userId of ["ex-owner", "new-owner"]) {
    await db.prepare("INSERT INTO account_projects(user_id,id,name) VALUES (?,'proj-2','Handed Over')").bind(userId).run();
    await db.prepare(
      "INSERT INTO account_project_state(user_id,id,revision,deleted,archived,name_key) VALUES (?,'proj-2',1,0,0,'handed over')"
    ).bind(userId).run();
  }
  await db.prepare(`
    INSERT INTO imba_shared_projects(project_id,owner_user_id,name,created_by_user_id,created_at,updated_at)
    VALUES ('proj-2','new-owner','Handed Over','ex-owner','t0','t0')
  `).run();
  await db.prepare(`
    INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
    VALUES ('new-owner','proj-2','new-owner','new@shared.test','owner','active','full_project',1,'t0')
  `).run();
  await seedPublication(db, {
    userId: "new-owner", projectId: "proj-2", meetingId: "mtg-2", transcript: "STILL THEIRS",
  });

  const deleted = await putProject({ baseRevision: 1, deleted: true }, { ACCOUNT_DB: db }, "ex-owner", "proj-2");
  assert.equal(deleted.status, 200);

  assert.equal((await db.prepare("SELECT COUNT(*) AS n FROM imba_publications").first("n")), 1);
  assert.equal((await db.prepare("SELECT COUNT(*) AS n FROM imba_project_memberships").first("n")), 1);
  assert.equal((await db.prepare("SELECT owner_user_id FROM imba_shared_projects WHERE project_id='proj-2'").first("owner_user_id")), "new-owner");
  const stillOwned = await resolveAuthorizedProjectCorpus(db, "new-owner", { projectId: "proj-2", capability: "read" });
  assert.equal(stillOwned.allowed, true);
});

test("account deletion survives an admin whose namespace already synced the project", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  for (const userId of ["departing", "surviving"]) {
    await db.prepare("INSERT INTO account_users(user_id) VALUES (?)").bind(userId).run();
    await db.prepare("INSERT INTO account_projects(user_id,id,name) VALUES (?,'proj-3','Synced')").bind(userId).run();
  }
  await db.prepare(`
    INSERT INTO imba_shared_projects(project_id,owner_user_id,name,created_by_user_id,created_at,updated_at)
    VALUES ('proj-3','departing','Synced','departing','t0','t0')
  `).run();
  for (const [namespace, memberId, role] of [
    ["departing", "departing", "owner"],
    ["departing", "surviving", "admin"],
    // The surviving admin's own namespace already holds the rows a relink would move onto it.
    ["surviving", "surviving", "owner"],
  ]) {
    await db.prepare(`
      INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
      VALUES (?,'proj-3',?,?,?,'active','full_project',1,'t0')
    `).bind(namespace, memberId, `${memberId}@shared.test`, role).run();
  }
  for (const namespace of ["departing", "surviving"]) {
    await db.prepare(`
      INSERT INTO imba_sync_tombstones(user_id,scope_id,entity_type,entity_id,deleted_at,deleted_by,revision)
      VALUES (?,'proj-3','membership','gone-user','t0',?,1)
    `).bind(namespace, namespace).run();
    await db.prepare(`
      INSERT INTO imba_project_invitations(user_id,id,project_id,target_email,role,token_hash,historical_scope,requires_approval,expires_at,created_at)
      VALUES (?,'inv-3','proj-3','pending@shared.test','member',?,'from_join',0,9999999999999,1)
    `).bind(namespace, `hash-${namespace}`).run();
  }

  const response = await deleteAccount(
    new Request("https://halle.test/", { method: "POST", body: JSON.stringify({ confirmation: "DELETE" }) }),
    { ACCOUNT_DELETION_ENABLED: "yes", ACCOUNT_DB: db },
    "departing",
  );
  assert.equal(response.status, 202);

  const owners = (await db.prepare("SELECT DISTINCT user_id FROM imba_project_memberships").all()).results.map(r => r.user_id);
  assert.deepEqual(owners, ["surviving"]);
  assert.equal((await db.prepare("SELECT owner_user_id FROM imba_shared_projects WHERE project_id='proj-3'").first("owner_user_id")), "surviving");
  const leftovers = (await db.prepare("SELECT 1 AS hit FROM imba_project_invitations WHERE user_id='departing'").all()).results;
  assert.deepEqual(leftovers, []);
});

test("a relink whose surviving admin has gone leaves nothing pointing at either account", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  for (const userId of ["alpha", "beta"]) {
    await db.prepare("INSERT INTO account_users(user_id) VALUES (?)").bind(userId).run();
  }
  await db.prepare("INSERT INTO account_projects(user_id,id,name) VALUES ('alpha','proj-4','Team')").run();
  await db.prepare(`
    INSERT INTO imba_shared_projects(project_id,owner_user_id,name,created_by_user_id,created_at,updated_at)
    VALUES ('proj-4','alpha','Team','alpha','t0','t0')
  `).run();
  for (const [memberId, role] of [["alpha", "owner"], ["beta", "admin"]]) {
    await db.prepare(`
      INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
      VALUES ('alpha','proj-4',?,?,?,'active','full_project',1,'t0')
    `).bind(memberId, `${memberId}@shared.test`, role).run();
  }
  await seedPublication(db, { userId: "alpha", projectId: "proj-4", meetingId: "mtg-4", transcript: "TEAM" });

  // Beta's own deletion lands between alpha's plan and alpha's batch, so the plan is already stale.
  const realBatch = db.batch.bind(db);
  let raced = false;
  db.batch = async (statements) => {
    if (!raced) {
      raced = true;
      await deleteAccount(
        new Request("https://halle.test/", { method: "POST", body: JSON.stringify({ confirmation: "DELETE" }) }),
        { ACCOUNT_DELETION_ENABLED: "yes", ACCOUNT_DB: { ...db, batch: realBatch } },
        "beta",
      );
    }
    return realBatch(statements);
  };
  const response = await deleteAccount(
    new Request("https://halle.test/", { method: "POST", body: JSON.stringify({ confirmation: "DELETE" }) }),
    { ACCOUNT_DELETION_ENABLED: "yes", ACCOUNT_DB: db },
    "alpha",
  );
  db.batch = realBatch;
  assert.equal(response.status, 202);

  for (const table of ["account_users", "account_projects", "imba_shared_projects", "imba_project_memberships", "imba_publications"]) {
    assert.deepEqual((await db.prepare(`SELECT 1 AS hit FROM ${table}`).all()).results, [], table);
  }
});

test("a handover scrubs the departing account from the rows it leaves behind", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  for (const userId of ["leaver", "keeper"]) {
    await db.prepare("INSERT INTO account_users(user_id) VALUES (?)").bind(userId).run();
  }
  await db.prepare("INSERT INTO account_emails(email,user_id) VALUES ('leaver@shared.test','leaver')").run();
  await db.prepare("INSERT INTO account_projects(user_id,id,name) VALUES ('leaver','proj-5','Team')").run();
  await db.prepare(`
    INSERT INTO imba_shared_projects(project_id,owner_user_id,name,created_by_user_id,created_at,updated_at)
    VALUES ('proj-5','leaver','Team','leaver','t0','t0')
  `).run();
  for (const [memberId, role] of [["leaver", "owner"], ["keeper", "admin"]]) {
    await db.prepare(`
      INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
      VALUES ('leaver','proj-5',?,?,?,'active','full_project',1,'t0')
    `).bind(memberId, `${memberId}@shared.test`, role).run();
  }
  await db.prepare(`
    INSERT INTO imba_context_items(owner_user_id,id,project_id,artifact_kind,claim_status,title,body_md,
      source_type,source_id,source_ref,repo_full_name,excerpt_quote,untrusted_evidence,author_user_id,
      occurred_at,visibility,revoked_at,revision,created_at,updated_at)
    VALUES ('leaver','item-5','proj-5','technical_decision','proposed','Decision','',
      'meeting','mtg-5','','','quote',0,'leaver','t0','project_shared',NULL,1,'t0','t0')
  `).run();
  await db.prepare(`
    INSERT INTO project_email_digests(user_id,id,project_id,provider,thread_id,account_email,subject,summary,last_message_at,updated_at)
    VALUES ('leaver','digest-5','proj-5','gmail','thread-5','leaver@shared.test','Subject','Summary','t0','t0')
  `).run();

  const response = await deleteAccount(
    new Request("https://halle.test/", { method: "POST", body: JSON.stringify({ confirmation: "DELETE" }) }),
    { ACCOUNT_DELETION_ENABLED: "yes", ACCOUNT_DB: db },
    "leaver",
  );
  assert.equal(response.status, 202);

  assert.equal(
    await db.prepare("SELECT created_by_user_id FROM imba_shared_projects WHERE project_id='proj-5'").first("created_by_user_id"),
    "deleted-user",
  );
  assert.equal(
    await db.prepare("SELECT author_user_id FROM imba_context_items WHERE id='item-5'").first("author_user_id"),
    "deleted-user",
  );
  assert.equal(
    await db.prepare("SELECT account_email FROM project_email_digests WHERE id='digest-5'").first("account_email"),
    "",
  );
});

test("last_admin_required names the project, the remedy and who can take it", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  for (const userId of ["sole-admin", "plain-member"]) {
    await db.prepare("INSERT INTO account_users(user_id) VALUES (?)").bind(userId).run();
  }
  await db.prepare("INSERT INTO account_projects(user_id,id,name) VALUES ('sole-admin','proj-6','Team')").run();
  await db.prepare(`
    INSERT INTO imba_shared_projects(project_id,owner_user_id,name,created_by_user_id,created_at,updated_at)
    VALUES ('proj-6','sole-admin','Team','sole-admin','t0','t0')
  `).run();
  for (const [memberId, role] of [["sole-admin", "owner"], ["plain-member", "member"]]) {
    await db.prepare(`
      INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
      VALUES ('sole-admin','proj-6',?,?,?,'active','full_project',1,'t0')
    `).bind(memberId, `${memberId}@shared.test`, role).run();
  }

  const response = await deleteAccount(
    new Request("https://halle.test/", { method: "POST", body: JSON.stringify({ confirmation: "DELETE" }) }),
    { ACCOUNT_DELETION_ENABLED: "yes", ACCOUNT_DB: db },
    "sole-admin",
  );
  assert.equal(response.status, 409);
  const body = await response.json();
  assert.equal(body.error, "last_admin_required");
  assert.equal(body.projectId, "proj-6");
  assert.equal(body.requiredAction, "transfer_or_promote");
  assert.deepEqual(body.candidateMemberUserIds, ["plain-member"]);
});

test("a member of somebody else's project can still delete their account", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  for (const userId of ["project-owner", "guest-member"]) {
    await db.prepare("INSERT INTO account_users(user_id) VALUES (?)").bind(userId).run();
  }
  await db.prepare("INSERT INTO account_projects(user_id,id,name) VALUES ('project-owner','proj-7','Team')").run();
  await db.prepare(`
    INSERT INTO imba_shared_projects(project_id,owner_user_id,name,created_by_user_id,created_at,updated_at)
    VALUES ('proj-7','project-owner','Team','project-owner','t0','t0')
  `).run();
  // The departing user is the only member row with an admin role, and the owner's own row says
  // plain member. The project still has an owner who is here, so nothing is orphaned by letting
  // the admin go: refusing the deletion would strand the account instead of protecting anything.
  for (const [memberId, role] of [["project-owner", "member"], ["guest-member", "admin"]]) {
    await db.prepare(`
      INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
      VALUES ('project-owner','proj-7',?,?,?,'active','full_project',1,'t0')
    `).bind(memberId, `${memberId}@shared.test`, role).run();
  }

  const response = await deleteAccount(
    new Request("https://halle.test/", { method: "POST", body: JSON.stringify({ confirmation: "DELETE" }) }),
    { ACCOUNT_DELETION_ENABLED: "yes", ACCOUNT_DB: db },
    "guest-member",
  );
  assert.equal(response.status, 202);
  assert.equal(
    await db.prepare("SELECT owner_user_id FROM imba_shared_projects WHERE project_id='proj-7'").first("owner_user_id"),
    "project-owner",
  );
  assert.deepEqual(
    (await db.prepare("SELECT member_user_id FROM imba_project_memberships WHERE project_id='proj-7'").all())
      .results.map(row => row.member_user_id),
    ["project-owner"],
  );
});

test("a guest reads the scoped corpus with unified v2 schema and is handed no bulk document", async (t) => {
  const { db, request, rpc, login, mintAgentToken, createProject, join } = sharedEnv(t);
  const owner = await login("guest-owner@shared.test");
  const guest = await login("guest-reader@shared.test");
  const guestPost = await login("guest-late@shared.test");
  const projectId = await createProject(owner, "Guest Limited");
  await db.prepare("INSERT INTO account_project_cards(user_id, project_id, summary, updated_at) VALUES (?,?,?,?)")
    .bind(owner.userId, projectId, "CONFIDENTIAL SUMMARY", "2026-12-09T00:00:00.000Z").run();
  await db.prepare("INSERT INTO project_tasks(user_id,id,project_id,title,status,priority,updated_at) VALUES (?,?,?,?,'open','high',?)")
    .bind(owner.userId, "task-guest", projectId, "CONFIDENTIAL TASK", "2026-12-09T00:00:00.000Z").run();
  await join(owner, projectId, guest, "guest-reader@shared.test", "guest", { historicalScope: "full_project" });
  await join(owner, projectId, guestPost, "guest-late@shared.test", "guest", {
    historicalScope: "from_join",
    historyCutoffAt: "2026-12-10T00:00:00.000Z",
  });

  assert.equal((await request("GET", `/context/projects/${projectId}/export`, { token: guest.token })).status, 403);

  const bundle = await request("GET", `/context/projects/${projectId}/bundle`, { token: guest.token });
  assert.equal(bundle.status, 200);
  assert.equal(bundle.body.schema, "imba.project_context.v2");
  assert.equal(bundle.body.role, "guest");
  assert.equal(bundle.body.capabilities.export, false);
  assert.equal(bundle.body.capabilities.write, false);
  for (const field of ["contextMarkdown", "tasksMarkdown", "decisionsMarkdown", "projectMarkdown"]) {
    assert.equal(bundle.body[field], undefined, field);
  }
  assert.equal(bundle.body.entities.tasks.length, 0);
  assert.ok(!JSON.stringify(bundle.body).includes("CONFIDENTIAL TASK"));
  assert.ok(!JSON.stringify(bundle.body).includes("CONFIDENTIAL SUMMARY"));

  const lateBundle = await request("GET", `/context/projects/${projectId}/bundle`, { token: guestPost.token });
  assert.equal(lateBundle.status, 200);
  assert.equal(lateBundle.body.schema, "imba.project_context.v2");
  assert.ok(!JSON.stringify(lateBundle.body).includes("CONFIDENTIAL TASK"));
  assert.ok(!JSON.stringify(lateBundle.body).includes("CONFIDENTIAL SUMMARY"));

  const context = await rpc("get_project_context", { project: projectId }, { token: await mintAgentToken(guest) });
  const text = context.result.content[0].text;
  assert.ok(text.includes("<project_capsule>"));
  assert.ok(!text.includes("CONFIDENTIAL TASK"));
  assert.ok(!text.includes("CONFIDENTIAL SUMMARY"));
  assert.equal(context.result.structuredContent.schema, "imba.project_context.v2");
  assert.equal(context.result.structuredContent.project.role, "guest");
  assert.equal(context.result.structuredContent.capabilities.export, false);

  const lateCtx = await rpc("get_project_context", { project: projectId }, { token: await mintAgentToken(guestPost) });
  assert.ok(!lateCtx.result.content[0].text.includes("CONFIDENTIAL SUMMARY"));
  assert.ok(!lateCtx.result.content[0].text.includes("CONFIDENTIAL TASK"));
});

test("a context item is its author's to rewrite and only its author's to unshare", async (t) => {
  const { request, login, createProject, join } = sharedEnv(t);
  const owner = await login("item-owner@shared.test");
  const member = await login("item-member@shared.test");
  const admin = await login("item-admin@shared.test");
  const projectId = await createProject(owner, "Item Authorship");
  await join(owner, projectId, member, "item-member@shared.test", "member", { historicalScope: "full_project" });
  await join(owner, projectId, admin, "item-admin@shared.test", "admin", { historicalScope: "full_project" });

  const created = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: owner.token,
    body: { artifactKind: "technical_decision", title: "Owner decision", sourceType: "meeting", sourceId: "m1", excerptQuote: "q" },
  });
  assert.equal(created.status, 201);
  const itemId = created.body.item.id;

  const memberRewrite = await request("PATCH", `/context/projects/${projectId}/context-items/${itemId}`, {
    token: member.token,
    body: { title: "HIJACKED" },
  });
  assert.equal(memberRewrite.status, 403);
  assert.equal(memberRewrite.body.error, "insufficient_role");

  const memberHide = await request("PATCH", `/context/projects/${projectId}/context-items/${itemId}`, {
    token: member.token,
    body: { visibility: "private_override" },
  });
  assert.equal(memberHide.status, 403);

  // An admin may moderate the text, but hiding somebody else's shared claim is the author's call.
  const adminEdit = await request("PATCH", `/context/projects/${projectId}/context-items/${itemId}`, {
    token: admin.token,
    body: { title: "Owner decision (clarified)" },
  });
  assert.equal(adminEdit.status, 200);
  const adminHide = await request("PATCH", `/context/projects/${projectId}/context-items/${itemId}`, {
    token: admin.token,
    body: { visibility: "private_draft" },
  });
  assert.equal(adminHide.status, 403);
  assert.equal(adminHide.body.error, "only_author_can_unshare_context_item");

  const stillListed = await request("GET", `/context/projects/${projectId}/context-items`, { token: owner.token });
  assert.deepEqual(stillListed.body.technical_decisions.map(i => i.title), ["Owner decision (clarified)"]);
});

test("a client-supplied context item id that is already taken answers 409", async (t) => {
  const { request, login, createProject } = sharedEnv(t);
  const owner = await login("dup-owner@parity.test");
  const projectId = await createProject(owner, "Duplicate Ids");
  const body = {
    id: "fixed-item-id", artifactKind: "technical_decision", title: "First",
    sourceType: "meeting", sourceId: "m1", excerptQuote: "q",
  };

  assert.equal((await request("POST", `/context/projects/${projectId}/context-items`, { token: owner.token, body })).status, 201);
  const duplicate = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: owner.token,
    body: { ...body, title: "Second" },
  });
  assert.equal(duplicate.status, 409);
  assert.equal(duplicate.body.error, "context_item_exists");

  const listed = await request("GET", `/context/projects/${projectId}/context-items`, { token: owner.token });
  assert.deepEqual(listed.body.technical_decisions.map(i => i.title), ["First"]);
});

test("two writers holding the same revision cannot both win", async (t) => {
  const { db, login, createProject } = sharedEnv(t);
  const owner = await login("lost-update@parity.test");
  const projectId = await createProject(owner, "Lost Update");
  const made = await createContextItem(db, owner.userId, {
    projectId, artifactKind: "technical_decision", title: "v1",
    sourceType: "meeting", sourceId: "m1", excerptQuote: "q",
  });
  assert.equal(made.ok, true);

  const [first, second] = await Promise.all([
    updateContextItem(db, owner.userId, { projectId, itemId: made.item.id, title: "A", expectedRevision: 1 }),
    updateContextItem(db, owner.userId, { projectId, itemId: made.item.id, title: "B", expectedRevision: 1 }),
  ]);
  const winners = [first, second].filter(r => r.ok);
  const losers = [first, second].filter(r => !r.ok);
  assert.equal(winners.length, 1);
  assert.equal(losers.length, 1);
  assert.equal(losers[0].status, 409);
  assert.equal(losers[0].error, "revision_conflict");
  assert.equal(await db.prepare("SELECT revision FROM imba_context_items WHERE id=?").bind(made.item.id).first("revision"), 2);
});

test("recoverable invitation retries are atomic and preserve distinct grants and legacy tokens", async (t) => {
  const { db, login, createProject } = sharedEnv(t);
  const owner = await login("retry-owner@shared.test");
  const projectId = await createProject(owner, "Invitation retries");
  const nowMs = Date.now();
  const opts = { projectId, targetEmail: " Retry-Target@shared.test ", inboxSecret: "synthetic-secret", nowMs };
  const invite = overrides => createInvitation(db, owner.userId, { ...opts, ...overrides });
  const [first, concurrent] = await Promise.all([invite({}), invite({})]);
  assert.equal(first.invitationId, concurrent.invitationId);
  assert.equal(first.token, concurrent.token);
  assert.equal((await invite({})).token, first.token); // A lost response is recoverable.
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE project_id=?")
    .bind(projectId).first("n"), 1);
  const admin = await login("retry-admin@shared.test");
  await db.prepare(`INSERT INTO imba_project_memberships
    (user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at)
    VALUES (?,?,?,?, 'admin','active','full_project',1,?)`)
    .bind(owner.userId, projectId, admin.userId, "retry-admin@shared.test", new Date(nowMs).toISOString()).run();
  assert.notEqual((await createInvitation(db, admin.userId, { ...opts, ownerUserId: owner.userId })).invitationId, first.invitationId);
  await assert.rejects(createInvitation(db, "not-a-member", opts));
  for (const change of [
    { role: "guest" }, { historicalScope: "full_project" }, { requiresApproval: true },
    { historyCutoffAt: "2026-01-01T00:00:00Z" }, { explicitItemIds: ["different"] },
    { ttlMs: 2000 }, { inboxSecret: "rotated-secret" },
  ]) assert.notEqual((await invite(change)).invitationId, first.invitationId);
  const legacy = await invite({ inboxSecret: undefined });
  assert.notEqual(legacy.invitationId, first.invitationId);
  assert.notEqual((await invite({ inboxSecret: undefined })).invitationId, legacy.invitationId);
  await db.prepare("UPDATE imba_project_invitations SET revoked_at=? WHERE id=?").bind(nowMs, first.invitationId).run();
  const afterRevocation = await invite({});
  assert.notEqual(afterRevocation.invitationId, first.invitationId);
  const afterExpiry = await invite({ nowMs: afterRevocation.expiresAt + 1 });
  assert.notEqual(afterExpiry.invitationId, afterRevocation.invitationId);
  await db.prepare("UPDATE imba_project_invitations SET consumed_at=? WHERE id=?").bind(nowMs, afterExpiry.invitationId).run();
  assert.notEqual((await invite({ nowMs: afterExpiry.expiresAt - 1 })).invitationId, afterExpiry.invitationId);
  const rows = await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE id=?").bind(first.invitationId).first("n");
  assert.equal(rows, 1);
});

test("co-admin invitations require the original live grant at inbox and atomic acceptance", async (t) => {
  const { db, login, createProject } = sharedEnv(t);
  const owner = await login("authority-owner@shared.test");
  const admin = await login("authority-admin@shared.test");
  const target = await login("authority-target@shared.test");
  const projectId = await createProject(owner, "Invitation authority");
  const adminInvite = await createInvitation(db, owner.userId, { projectId, targetEmail: "authority-admin@shared.test", role: "admin", historicalScope: "full_project" });
  assert.equal((await acceptInvitation(db, { token: adminInvite.token, acceptingUserId: admin.userId, verifiedEmail: "authority-admin@shared.test" })).ok, true);
  const opts = { ownerUserId: owner.userId, projectId, targetEmail: "authority-target@shared.test", inboxSecret: "synthetic-secret", ttlMs: 99 * 86400000 };
  const issued = await createInvitation(db, admin.userId, opts);
  const row = await db.prepare("SELECT created_at,expires_at FROM imba_project_invitations WHERE id=?").bind(issued.invitationId).first();
  assert.equal(row.expires_at - row.created_at, 7 * 86400000);
  assert.equal((await createInvitation(db, admin.userId, opts)).token, issued.token);
  assert.equal((await projectInbox(db, target.userId, opts.inboxSecret)).invitations.length, 1);
  await db.prepare("UPDATE imba_project_memberships SET historical_scope='from_join',revision=revision+1 WHERE user_id=? AND project_id=? AND member_user_id=?").bind(owner.userId, projectId, admin.userId).run();
  assert.equal((await projectInbox(db, target.userId, opts.inboxSecret)).invitations.length, 0);
  assert.equal((await acceptInvitation(db, { token: issued.token, acceptingUserId: target.userId, verifiedEmail: opts.targetEmail })).ok, false);
  await db.prepare("UPDATE imba_project_memberships SET historical_scope='full_project',revision=revision+1 WHERE user_id=? AND project_id=? AND member_user_id=?").bind(owner.userId, projectId, admin.userId).run();
  assert.equal((await projectInbox(db, target.userId, opts.inboxSecret)).invitations.length, 0);
  const fresh = await createInvitation(db, admin.userId, opts);
  assert.notEqual(fresh.invitationId, issued.invitationId);
  const originalBatch = db.batch.bind(db);
  db.batch = async statements => {
    await db.prepare("UPDATE imba_project_memberships SET status='revoked',revision=revision+1 WHERE user_id=? AND project_id=? AND member_user_id=?").bind(owner.userId, projectId, admin.userId).run();
    return originalBatch(statements);
  };
  const result = await acceptInvitation(db, { token: fresh.token, acceptingUserId: target.userId, verifiedEmail: opts.targetEmail });
  db.batch = originalBatch;
  assert.equal(result.ok, false);
  assert.equal(await db.prepare("SELECT consumed_at FROM imba_project_invitations WHERE id=?").bind(fresh.invitationId).first("consumed_at"), null);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_memberships WHERE project_id=? AND member_user_id=?").bind(projectId, target.userId).first("n"), 0);
  const legacy = await createInvitation(db, owner.userId, { projectId, targetEmail: opts.targetEmail });
  await db.prepare("UPDATE imba_project_invitations SET issued_by_user_id=NULL WHERE id=?").bind(legacy.invitationId).run();
  assert.equal((await acceptInvitation(db, { token: legacy.token, acceptingUserId: target.userId, verifiedEmail: opts.targetEmail })).ok, false);
});

test("one invitation grants exactly one membership, to one account", async (t) => {
  const { db, login, createProject } = sharedEnv(t);
  const owner = await login("invite-owner@shared.test");
  const joiner = await login("invite-joiner@shared.test");
  const other = await login("invite-other@shared.test");
  const projectId = await createProject(owner, "Single Use");
  const invitation = await createInvitation(db, owner.userId, {
    projectId, targetEmail: "invite-joiner@shared.test", role: "member",
  });

  // Two accounts reach the same token at once. Whichever consumes it is the only one who joins:
  // the loser must not be handed a membership on the strength of an invitation it did not consume.
  const accept = (userId) => acceptInvitation(db, {
    token: invitation.token, acceptingUserId: userId, verifiedEmail: "invite-joiner@shared.test",
  });
  const [first, second] = await Promise.all([accept(joiner.userId), accept(other.userId)]);
  assert.equal([first, second].filter(r => r.ok).length, 1);
  assert.equal([first, second].find(r => !r.ok).error, "invitation_already_consumed");

  const { results: joined } = await db.prepare(
    "SELECT member_user_id FROM imba_project_memberships WHERE project_id=? AND member_user_id IN (?, ?)"
  ).bind(projectId, joiner.userId, other.userId).all();
  assert.equal(joined.length, 1);
  assert.equal(joined[0].member_user_id, [first, second].find(r => r.ok) === first ? joiner.userId : other.userId);
});

test("different invitations cannot replace active or pending membership", async (t) => {
  const { db, login, createProject } = sharedEnv(t);
  const owner = await login("protected-invites-owner@shared.test");
  const joiner = await login("protected-invites-joiner@shared.test");
  const projectId = await createProject(owner, "Protected invitations");
  const opts = { projectId, targetEmail: "protected-invites-joiner@shared.test" };
  const pending = await createInvitation(db, owner.userId, { ...opts, role: "guest", requiresApproval: true });
  const accept = invitation => acceptInvitation(db, { token: invitation.token, acceptingUserId: joiner.userId, verifiedEmail: opts.targetEmail });
  assert.equal((await accept(pending)).status, "pending_approval");
  const second = await createInvitation(db, owner.userId, { ...opts, role: "admin", requiresApproval: false });
  assert.equal((await accept(second)).error, "already_member");
  let row = await db.prepare("SELECT role,status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(owner.userId, projectId, joiner.userId).first();
  assert.equal(row.role, "guest"); assert.equal(row.status, "pending_approval");
  await db.prepare("UPDATE imba_project_memberships SET status='active' WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(owner.userId, projectId, joiner.userId).run();
  assert.equal((await accept(second)).error, "already_member");
  row = await db.prepare("SELECT role,status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(owner.userId, projectId, joiner.userId).first();
  assert.equal(row.role, "guest"); assert.equal(row.status, "active");
});

test("acceptance rechecks membership and revocation in the atomic write", async (t) => {
  const { db, login, createProject } = sharedEnv(t);
  const owner = await login("atomic-invites-owner@shared.test");
  const joiner = await login("atomic-invites-joiner@shared.test");
  const projectId = await createProject(owner, "Atomic invitations");
  const opts = { projectId, targetEmail: "atomic-invites-joiner@shared.test", role: "admin" };
  const invitation = await createInvitation(db, owner.userId, opts);
  const realBatch = db.batch.bind(db); let injected = false;
  db.batch = async statements => {
    if (!injected) {
      injected = true;
      await db.prepare("INSERT INTO imba_project_memberships(user_id,project_id,member_user_id,member_email,role,status,historical_scope,revision,updated_at) VALUES(?,?,?,?, 'guest','pending_approval','from_join',1,?)")
        .bind(owner.userId, projectId, joiner.userId, opts.targetEmail, new Date().toISOString()).run();
    }
    return realBatch(statements);
  };
  const result = await acceptInvitation(db, { token: invitation.token, acceptingUserId: joiner.userId, verifiedEmail: opts.targetEmail });
  db.batch = realBatch;
  assert.equal(result.error, "already_member");
  const row = await db.prepare("SELECT role,status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(owner.userId, projectId, joiner.userId).first();
  assert.equal(row.role, "guest"); assert.equal(row.status, "pending_approval");
  assert.equal(await db.prepare("SELECT consumed_at FROM imba_project_invitations WHERE id=?").bind(invitation.invitationId).first("consumed_at"), null);

  await db.prepare("DELETE FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?").bind(owner.userId, projectId, joiner.userId).run();
  injected = false;
  db.batch = async statements => {
    if (!injected) {
      injected = true;
      await db.prepare("INSERT INTO imba_sync_tombstones(user_id,scope_id,entity_type,entity_id,deleted_at,deleted_by,revision) VALUES(?,?,'membership',?,?,?,5)")
        .bind(owner.userId, projectId, joiner.userId, new Date(Date.now()+1000).toISOString(), owner.userId).run();
    }
    return realBatch(statements);
  };
  const revoked = await acceptInvitation(db, { token: invitation.token, acceptingUserId: joiner.userId, verifiedEmail: opts.targetEmail });
  db.batch = realBatch;
  assert.equal(revoked.error, "membership_revoked");
  assert.equal(await db.prepare("SELECT revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=?")
    .bind(owner.userId, projectId, joiner.userId).first("revision"), 5);
  assert.equal(await db.prepare("SELECT consumed_at FROM imba_project_invitations WHERE id=?").bind(invitation.invitationId).first("consumed_at"), null);
  const newTime = Date.now() + 3000;
  const fresh = await createInvitation(db, owner.userId, { ...opts, nowMs: newTime });
  const accepted = await acceptInvitation(db, { token: fresh.token, acceptingUserId: joiner.userId, verifiedEmail: opts.targetEmail, nowMs: newTime + 1 });
  assert.equal(accepted.ok, true);
  assert.equal(await db.prepare("SELECT revision FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(owner.userId, projectId, joiner.userId).first("revision"), 6);
  assert.equal(await db.prepare("SELECT revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=?")
    .bind(owner.userId, projectId, joiner.userId).first("revision"), null);
  assert.equal((await acceptInvitation(db, { token: fresh.token, acceptingUserId: joiner.userId, verifiedEmail: opts.targetEmail, nowMs: newTime + 2 })).error, "invitation_already_consumed");
});

test("approval cannot reactivate a membership revoked during approval", async (t) => {
  const { db, login, createProject } = sharedEnv(t);
  const owner = await login("approval-owner@shared.test");
  const joiner = await login("approval-joiner@shared.test");
  const projectId = await createProject(owner, "Approval ordering");
  const invitation = await createInvitation(db, owner.userId, { projectId, targetEmail: "approval-joiner@shared.test", requiresApproval: true });
  assert.equal((await acceptInvitation(db, { token: invitation.token, acceptingUserId: joiner.userId, verifiedEmail: "approval-joiner@shared.test" })).status, "pending_approval");
  const realPrepare = db.prepare.bind(db); let injected = false;
  db.prepare = sql => {
    const stmt = realPrepare(sql);
    if (!sql.includes("SET status='active'")) return stmt;
    return { ...stmt, bind(...args) {
      const bound = stmt.bind(...args);
      return { ...bound, async run() {
        if (!injected) { injected = true; await realPrepare("UPDATE imba_project_memberships SET status='revoked' WHERE user_id=? AND project_id=? AND member_user_id=?")
          .bind(owner.userId, projectId, joiner.userId).run(); }
        return bound.run();
      } };
    } };
  };
  const outcome = await approveMembership(db, owner.userId, { projectId, memberUserId: joiner.userId });
  db.prepare = realPrepare;
  assert.equal(outcome.error, "membership_revoked");
  assert.equal(await db.prepare("SELECT status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(owner.userId, projectId, joiner.userId).first("status"), "revoked");
});

test("approval preserves grant identity and requires current full-scope admin authority", async (t) => {
  const { db, login, createProject } = sharedEnv(t);
  const owner = await login("grant-owner@shared.test");
  const limited = await login("grant-limited@shared.test");
  const full = await login("grant-full@shared.test");
  const member = await login("grant-member@shared.test");
  const projectId = await createProject(owner, "Approval grant identity");
  async function join(account, email, role, historicalScope, requiresApproval = false) {
    const invitation = await createInvitation(db, owner.userId, { projectId, targetEmail: email, role, historicalScope, requiresApproval });
    const result = await acceptInvitation(db, { token: invitation.token, acceptingUserId: account.userId, verifiedEmail: email });
    assert.equal(result.ok, true);
    return invitation;
  }
  await join(limited, "grant-limited@shared.test", "admin", "from_join");
  await join(full, "grant-full@shared.test", "admin", "full_project");
  await join(member, "grant-member@shared.test", "guest", "from_join", true);
  assert.equal((await approveMembership(db, limited.userId, { ownerUserId: owner.userId, projectId, memberUserId: member.userId })).error, "insufficient_scope");

  const realPrepare = db.prepare.bind(db); let injected = false;
  db.prepare = sql => {
    const stmt = realPrepare(sql);
    if (!sql.includes("SET status='active'")) return stmt;
    return { ...stmt, bind(...args) {
      const bound = stmt.bind(...args);
      return { ...bound, async run() {
        if (!injected) { injected = true; await realPrepare("UPDATE imba_project_memberships SET grant_id=?,role='admin' WHERE user_id=? AND project_id=? AND member_user_id=?")
          .bind(randomUUID(), owner.userId, projectId, member.userId).run(); }
        return bound.run();
      } };
    } };
  };
  const stale = await approveMembership(db, owner.userId, { projectId, memberUserId: member.userId });
  db.prepare = realPrepare;
  assert.equal(stale.error, "approval_conflict");
  assert.equal(await db.prepare("SELECT status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(owner.userId, projectId, member.userId).first("status"), "pending_approval");

  injected = false;
  db.prepare = sql => {
    const stmt = realPrepare(sql);
    if (!sql.includes("SET status='active'")) return stmt;
    return { ...stmt, bind(...args) {
      const bound = stmt.bind(...args);
      return { ...bound, async run() {
        if (!injected) { injected = true; await realPrepare("UPDATE imba_project_memberships SET historical_scope='from_join',revision=revision+1 WHERE user_id=? AND project_id=? AND member_user_id=?")
          .bind(owner.userId, projectId, full.userId).run(); }
        return bound.run();
      } };
    } };
  };
  const lostAuthority = await approveMembership(db, full.userId, { ownerUserId: owner.userId, projectId, memberUserId: member.userId });
  db.prepare = realPrepare;
  assert.equal(lostAuthority.error, "approval_conflict");
  assert.equal(await db.prepare("SELECT status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(owner.userId, projectId, member.userId).first("status"), "pending_approval");
  assert.equal((await approveMembership(db, owner.userId, { projectId, memberUserId: member.userId })).status, "active");
});

test("an invitation revoked while it is being accepted grants nothing", async (t) => {
  const { db, login, createProject } = sharedEnv(t);
  const owner = await login("revoked-invite-owner@shared.test");
  const joiner = await login("revoked-invite-joiner@shared.test");
  const projectId = await createProject(owner, "Revoked Invite");
  const invitation = await createInvitation(db, owner.userId, {
    projectId, targetEmail: "revoked-invite-joiner@shared.test", role: "member",
  });

  // The revoke lands after the accept has read the invitation and before it writes.
  const realBatch = db.batch.bind(db);
  let raced = false;
  db.batch = async (statements) => {
    if (!raced) {
      raced = true;
      await db.prepare("UPDATE imba_project_invitations SET revoked_at=? WHERE id=?")
        .bind(1, invitation.invitationId).run();
    }
    return realBatch(statements);
  };
  const accepted = await acceptInvitation(db, {
    token: invitation.token, acceptingUserId: joiner.userId, verifiedEmail: "revoked-invite-joiner@shared.test",
  });
  db.batch = realBatch;

  assert.equal(accepted.ok, false);
  assert.deepEqual(
    (await db.prepare("SELECT 1 AS hit FROM imba_project_memberships WHERE project_id=? AND member_user_id=?")
      .bind(projectId, joiner.userId).all()).results,
    [],
  );
});

test("two admins leaving at once cannot both leave the project without one", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  await seedTwoAdminProject(db);

  // Both calls read the membership table before either writes, so only the write itself can keep
  // the last-admin rule: the stale plan must lose.
  const [first, second] = await Promise.all([
    offboardMember(db, "admin-one", { projectId: "proj-8", memberUserId: "admin-one" }),
    offboardMember(db, "admin-two", { projectId: "proj-8", memberUserId: "admin-two" }),
  ]);
  assert.equal([first, second].filter(r => r.ok).length, 1);
  const refused = [first, second].find(r => !r.ok);
  assert.equal(refused.error, "last_admin_required");
  assert.equal(refused.status, 409);

  const { results: admins } = await db.prepare(`
    SELECT member_user_id FROM imba_project_memberships
    WHERE user_id='project-owner' AND project_id='proj-8' AND status='active' AND role IN ('owner','admin')
  `).all();
  assert.equal(admins.length, 1);

  // The refused admin is still a member, not half-revoked by a tombstone the write never earned.
  const stillIn = await resolveAuthorizedProjectCorpus(db, admins[0].member_user_id, {
    projectId: "proj-8", capability: "read",
  });
  assert.equal(stillIn.allowed, true);
});

test("two admins demoting themselves at once cannot both stop being admins", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  await seedTwoAdminProject(db);

  const [first, second] = await Promise.all([
    changeMemberRole(db, "admin-one", { projectId: "proj-8", memberUserId: "admin-one", role: "member" }),
    changeMemberRole(db, "admin-two", { projectId: "proj-8", memberUserId: "admin-two", role: "member" }),
  ]);
  assert.equal([first, second].filter(r => r.ok).length, 1);
  const refused = [first, second].find(r => !r.ok);
  assert.equal(refused.error, "last_admin_required");
  assert.equal(refused.status, 409);

  const { results: admins } = await db.prepare(`
    SELECT member_user_id FROM imba_project_memberships
    WHERE user_id='project-owner' AND project_id='proj-8' AND status='active' AND role IN ('owner','admin')
  `).all();
  assert.equal(admins.length, 1);
});


test("kill switch: with shared projects switched off, only the owner reaches a project's routes", async (t) => {
  const { env, request, login, createProject, join } = sharedEnv(t);
  const owner = await login("ks-owner@kill.test");
  const member = await login("ks-member@kill.test");
  const projectId = await createProject(owner, "Kill switch");
  await join(owner, projectId, member, "ks-member@kill.test", "member", { historicalScope: "full_project" });

  const beforeSession = await request("GET", "/auth/session", { token: member.token });
  assert.equal(beforeSession.body.features.sharedProjects, true);
  const before = await request("GET", `/context/projects/${projectId}/bundle`, { token: member.token });
  assert.equal(before.status, 200, "precondition: the member reads the project while sharing is on");

  for (const off of [{ IMBA_SHARED_PROJECTS_ENABLED: "off" }, { ACCOUNT_SHARED_PROJECTS: undefined }]) {
    const saved = { IMBA_SHARED_PROJECTS_ENABLED: env.IMBA_SHARED_PROJECTS_ENABLED, ACCOUNT_SHARED_PROJECTS: env.ACCOUNT_SHARED_PROJECTS };
    Object.assign(env, off);
    const session = await request("GET", "/auth/session", { token: member.token });
    const { features } = session.body;
    assert.equal(features.sharedProjects, false);
    assert.equal(features.idempotentInvitations, false);
    const inbox = await request("GET", "/context/project-inbox", { token: member.token });
    assert.equal(inbox.status, 403);
    for (const path of ["bundle", "export", "context-items"]) {
      const res = await request("GET", `/context/projects/${projectId}/${path}`, { token: member.token });
      assert.ok(res.status === 404 || res.status === 403, `${path} with ${JSON.stringify(off)} -> ${res.status}`);
    }
    const own = await request("GET", `/context/projects/${projectId}/bundle`, { token: owner.token });
    assert.equal(own.status, 200, "the owner keeps their own project");
    Object.assign(env, saved);
  }
});

test("kill switch: sync and MCP also stop serving someone else's project while sharing is off", async (t) => {
  const { env, db, request, rpc, login, mintAgentToken, createProject, join } = sharedEnv(t);
  const owner = await login("ks2-owner@kill.test");
  const member = await login("ks2-member@kill.test");
  const projectId = await createProject(owner, "Kill switch MCP");
  await join(owner, projectId, member, "ks2-member@kill.test", "member", { historicalScope: "full_project" });
  const meetingId = randomUUID().toLowerCase();
  await db.prepare(`
    INSERT INTO imba_publications (user_id, id, project_id, meeting_id, revision_id, audience_json,
      artifact_type, transcript_text, summary_md, published_by, published_at, revoked_at)
    VALUES (?, ?, ?, ?, 'rev-1', ?, 'meeting_full', 'SHARED TEAM TRANSCRIPT', 'summary', ?, ?, NULL)
  `).bind(owner.userId, randomUUID(), projectId, meetingId, JSON.stringify([member.userId]), owner.userId,
    new Date(Date.now() + 1000).toISOString()).run();
  const agent = await mintAgentToken(member);

  const before = await rpc("get_transcript", { meetingId }, { token: agent });
  assert.ok(JSON.stringify(before.result).includes("SHARED TEAM TRANSCRIPT"), "precondition: member reads it while sharing is on");

  env.IMBA_SHARED_PROJECTS_ENABLED = "off";
  const outbox = await request("GET", `/context/sync/${projectId}/outbox?since=0&ownerUserId=${owner.userId}`, { token: member.token });
  assert.ok(outbox.status === 404 || outbox.status === 403, `outbox -> ${outbox.status}`);
  const read = await rpc("get_transcript", { meetingId }, { token: agent });
  assert.ok(!JSON.stringify(read.result).includes("SHARED TEAM TRANSCRIPT"), "MCP get_transcript closed");
  const listed = await rpc("list_meetings", {}, { token: agent });
  assert.ok(!JSON.stringify(listed.result).includes(meetingId), "MCP list_meetings closed");
});

test("invitations cannot widen scope: a restricted co-admin cannot invite, and accepting never rewrites an active membership", async (t) => {
  const { request, login, createProject, join } = sharedEnv(t);
  const owner = await login("inv-owner@scope.test");
  const admin = await login("inv-admin@scope.test");
  const second = await login("inv-second@scope.test");
  const projectId = await createProject(owner, "Scoped");
  await join(owner, projectId, admin, "inv-admin@scope.test", "admin", { historicalScope: "from_join" });

  // A from_join co-admin cannot hand out full history, to anyone (including a second account of their own).
  const widened = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: admin.token, body: { targetEmail: "inv-second@scope.test", role: "member", historicalScope: "full_project" },
  });
  assert.equal(widened.status, 403, JSON.stringify(widened.body));
  assert.equal(widened.body.error, "insufficient_scope");

  // The owner invites an existing from_join admin again with full history: accepting must not rewrite the row.
  const again = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: owner.token, body: { targetEmail: "inv-admin@scope.test", role: "admin", historicalScope: "full_project" },
  });
  assert.equal(again.status, 201, JSON.stringify(again.body));
  const accepted = await request("POST", "/context/invitations/accept", { token: admin.token, body: { token: again.body.token } });
  assert.equal(accepted.status, 409, JSON.stringify(accepted.body));
  assert.equal(accepted.body.error, "already_member");

  // A fresh account still joins normally.
  await join(owner, projectId, second, "inv-second@scope.test", "member", { historicalScope: "from_join" });
});

test("outbox cache grants change after narrowing and after an offline offboard/reinvite", async t => {
  const { db, request, login, createProject, join } = sharedEnv(t);
  const owner = await login("grant-owner@shared.test");
  const email = "grant-member@shared.test";
  const member = await login(email);
  const projectId = await createProject(owner, "Grant history");
  const path = `/context/sync/${projectId}/outbox?since=0&ownerUserId=${owner.userId}`;
  const pull = async () => {
    const result = await request("GET", path, { token: member.token });
    assert.equal(result.status, 200);
    assert.match(result.body.cacheGrantVersion, /^[a-f0-9]{64}$/);
    const list = await request("GET", "/context/memberships/mine", {token: member.token});
    const listed = list.body.memberships.find(m => m.projectId === projectId && m.ownerUserId === owner.userId);
    assert.equal(listed.cacheGrantVersion, result.body.cacheGrantVersion);
    return result.body;
  };
  await join(owner, projectId, member, email, "member", {historicalScope: "full_project"});
  const full = await pull();
  assert.equal((await pull()).cacheGrantVersion, full.cacheGrantVersion);

  const narrow = {historicalScope: "explicit_subset", explicitItemIds: ["allowed-meeting"]};
  const changed = await changeMemberRole(db, owner.userId, {projectId, memberUserId: member.userId, ...narrow});
  assert.equal(changed.ok, true);
  const restricted = await pull();
  assert.notEqual(restricted.cacheGrantVersion, full.cacheGrantVersion);

  const revoked = await offboardMember(db, owner.userId, {
    projectId, memberUserId: member.userId, nowIso: new Date(Date.now() - 1000).toISOString(),
  });
  assert.equal(revoked.ok, true);
  const denied = await request("GET", path, {token: member.token});
  assert.equal(denied.status, 403);
  assert.equal(denied.body.purgeCaches, true);

  await join(owner, projectId, member, email, "member", {...narrow, requiresApproval: true});
  const pending = await request("GET", path, {token: member.token});
  assert.equal(pending.status, 403);
  assert.equal(pending.body.error, "membership_pending_approval");
  assert.equal(pending.body.purgeCaches, true);
  const approved = await approveMembership(db, owner.userId, {projectId, memberUserId: member.userId});
  assert.equal(approved.ok, true);
  const replacement = await pull();
  assert.notEqual(replacement.cacheGrantVersion, restricted.cacheGrantVersion);
  assert.equal(replacement.events.some(event => event.event_type === "membership_revoked"), false);
  assert.equal((await pull()).cacheGrantVersion, replacement.cacheGrantVersion);
});
