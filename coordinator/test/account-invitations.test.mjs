// ADR 0013 "First release (consolidated)", server items 1–5.
import assert from "node:assert/strict";
import { createHash, createHmac, randomUUID } from "node:crypto";
import test from "node:test";

import {
  INVITATION_PURGE_AFTER_MS,
  maskEmail,
  purgeInvitations,
  validDisplayName,
} from "../src/account-invitations.mjs";
import accountWorker from "../src/account-worker.mjs";
import { ensureImbaSchema } from "../src/imba-authz.mjs";
import { acceptInvitation, createInvitation, INVITATION_MAX_TTL_MS } from "../src/imba-memberships.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const ORIGIN = "https://halle.test";
const PREFIX = ORIGIN + "/account/v1";
const DAY = 24 * 3600 * 1000;

function createTestWorker(t, envOverrides = {}) {
  const codes = new Map();
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: "synthetic-invitation-test-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: ORIGIN,
    ACCOUNT_DELETION_ENABLED: "yes",
    ACCOUNT_SHARED_PROJECTS: "on",
    ACCOUNT_MAILER: {
      async fetch(_url, options) {
        const { email, code } = JSON.parse(options.body);
        codes.set(email, code);
        return new Response(null, { status: 204 });
      },
    },
    ...envOverrides,
  };

  async function raw(method, url, { token, body, ip } = {}) {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) headers.set("content-type", "application/json");
    if (ip) headers.set("CF-Connecting-IP", ip);
    const response = await accountWorker.fetch(
      new Request(url, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) }),
      env,
      { waitUntil: () => {} },
    );
    const text = await response.text();
    const type = response.headers.get("content-type") ?? "";
    return {
      status: response.status,
      headers: response.headers,
      text,
      body: text && type.includes("application/json") ? JSON.parse(text) : text || null,
    };
  }
  const request = (method, path, options) => raw(method, PREFIX + path, options);
  const page = (token, options = {}) => raw(options.method ?? "GET", `${ORIGIN}/i/${token}`, options);

  async function login(email) {
    const started = await request("POST", "/auth/email/start", { body: { email } });
    assert.equal(started.status, 200);
    const verified = await request("POST", "/auth/email/verify", {
      body: { challengeId: started.body.challengeId, code: codes.get(email) },
    });
    assert.equal(verified.status, 200);
    return verified.body;
  }

  async function createProject(session, name = "Proyecto Atlas") {
    const id = randomUUID();
    const put = await request("PUT", `/projects/${id}`, { token: session.token, body: { baseRevision: 0, name } });
    assert.equal(put.status, 200);
    return id;
  }

  async function invite(session, projectId, targetEmail, extra = {}) {
    const created = await request("POST", `/context/projects/${projectId}/invitations`, {
      token: session.token,
      body: { targetEmail, ...extra },
    });
    assert.equal(created.status, 201, JSON.stringify(created.body));
    return created.body;
  }

  const accept = (session, body) => request("POST", "/context/invitations/accept", { token: session.token, body });

  // A project of Nico's with Fran as a plain member, and Dani as the owner of an unrelated project
  // that has an invitation of its own: the other tenant in every negative case below.
  async function scenario() {
    const nico = await login("nico@example.test");
    const fran = await login("fran@example.test");
    const dani = await login("dani@example.test");
    const ana = await login("ana@estudio.test");
    const projectId = await createProject(nico, "Proyecto Atlas");
    const franInvite = await invite(nico, projectId, "fran@example.test");
    assert.equal((await accept(fran, { token: franInvite.token })).status, 200);
    const otherProjectId = await createProject(dani, "Proyecto de Dani");
    const otherInvite = await invite(dani, otherProjectId, "otra@example.test");
    return { nico, fran, dani, ana, projectId, otherProjectId, otherInvite };
  }

  return { env, db, raw, request, page, login, createProject, invite, accept, scenario };
}

const liveCount = (db, projectId) => db.prepare(
  "SELECT COUNT(*) AS n FROM imba_project_invitations WHERE project_id=? AND consumed_at IS NULL AND revoked_at IS NULL"
).bind(projectId).first("n");

const activeMember = (db, projectId, userId) => db.prepare(
  "SELECT COUNT(*) AS n FROM imba_project_memberships WHERE project_id=? AND member_user_id=? AND status='active'"
).bind(projectId, userId).first("n");

// ---------------------------------------------------------------------------------------------
// Item 1
// ---------------------------------------------------------------------------------------------

test("ADR 0013 item 1: no caller can make an invitation outlive 7 days", async (t) => {
  const { db, login, createProject, request } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const projectId = await createProject(nico);

  const before = Date.now();
  const viaRoute = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: nico.token,
    body: { targetEmail: "a@example.test", ttlMs: 365 * DAY },
  });
  assert.equal(viaRoute.status, 201);
  assert.ok(viaRoute.body.expiresAt <= Date.now() + INVITATION_MAX_TTL_MS);
  assert.ok(viaRoute.body.expiresAt >= before + INVITATION_MAX_TTL_MS);
  // Shipped clients decode the token as required; the link is the same token in openable form.
  assert.match(viaRoute.body.token, /^[0-9a-f-]{73}$/);
  assert.equal(viaRoute.body.url, `${ORIGIN}/i/${viaRoute.body.token}`);

  const now = 1_800_000_000_000;
  for (const [ttlMs, expected] of [
    [365 * DAY, INVITATION_MAX_TTL_MS],
    [undefined, INVITATION_MAX_TTL_MS],
    [3 * DAY, 3 * DAY],
  ]) {
    const created = await createInvitation(db, nico.userId, { projectId, targetEmail: `ttl-${String(ttlMs)}@example.test`, ttlMs, nowMs: now });
    assert.equal(created.expiresAt - now, expected, `ttlMs=${String(ttlMs)}`);
    const stored = await db.prepare("SELECT expires_at FROM imba_project_invitations WHERE id=?").bind(created.invitationId).first("expires_at");
    assert.equal(stored, created.expiresAt);
  }
});

test("ADR 0013 item 1: a new invitation to the same address in the same project replaces the previous live one", async (t) => {
  const { db, login, createProject, invite, accept, request } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const ana = await login("ana@estudio.test");
  const projectId = await createProject(nico);
  const otherProjectId = await createProject(nico, "Proyecto Beta");

  const first = await invite(nico, projectId, "ana@estudio.test");
  const elsewhere = await invite(nico, otherProjectId, "ana@estudio.test");
  const someoneElse = await invite(nico, projectId, "otra@example.test");
  // Addresses are compared as stored: trimmed and lower-cased.
  const retry = await invite(nico, projectId, "  ANA@Estudio.test ");
  assert.equal(retry.invitationId, first.invitationId);
  assert.equal(retry.token, first.token);
  const second = await invite(nico, projectId, "ana@estudio.test", { role: "guest" });
  assert.notEqual(second.invitationId, first.invitationId);

  const list = await request("GET", `/context/projects/${projectId}/invitations`, { token: nico.token });
  const byId = new Map(list.body.invitations.map(item => [item.invitationId, item.status]));
  assert.equal(byId.get(first.invitationId), "revoked");
  assert.equal(byId.get(second.invitationId), "live");
  assert.equal(byId.get(someoneElse.invitationId), "live");
  assert.equal(await liveCount(db, otherProjectId), 1);
  assert.equal(await db.prepare(
    "SELECT COUNT(*) AS n FROM imba_project_invitations WHERE project_id=? AND target_email='ana@estudio.test' AND revoked_at IS NULL AND consumed_at IS NULL"
  ).bind(projectId).first("n"), 1);

  const old = await accept(ana, { token: first.token });
  assert.equal(old.status, 403);
  assert.equal(old.body.error, "invitation_revoked");
  assert.equal(await activeMember(db, projectId, ana.userId), 0);
  assert.equal((await accept(ana, { token: second.token })).status, 200);
  // The other project's invitation was never touched by the replacement.
  assert.equal((await accept(ana, { token: elsewhere.token })).status, 200);
});

test("ADR 0013 item 1: the schema-ensure step adds the target_email index, the inviter column and the display-name table to an existing database", async (t) => {
  const indexOf = db => db.prepare(
    "SELECT sql FROM sqlite_schema WHERE type='index' AND name='idx_imba_invitations_target_email'"
  ).first("sql");

  // A deployed database from before this change: no index, no column, no table.
  const old = openAccountDatabase(":memory:");
  t.after(() => old.close());
  await old.exec("DROP INDEX idx_imba_invitations_target_email");
  await old.exec("ALTER TABLE imba_project_invitations DROP COLUMN invited_by_user_id");
  await old.exec("DROP TABLE account_display_names");
  // Two open rows for one address already exist there; the step must not trip over them.
  for (const id of ["one", "two"]) {
    await old.prepare(`INSERT INTO imba_project_invitations
      (user_id,id,project_id,target_email,role,token_hash,expires_at,created_at) VALUES ('u',?,'p','dup@example.test','member',?,?,?)`)
      .bind(id, "hash-" + id, Date.now() + DAY, Date.now()).run();
  }
  assert.equal(await indexOf(old), null);
  await ensureImbaSchema(old);
  assert.match(await indexOf(old), /imba_project_invitations\s*\(\s*target_email\s*\)/);
  assert.doesNotMatch(await indexOf(old), /UNIQUE/i);
  const columns = (await old.prepare("PRAGMA table_info(imba_project_invitations)").all()).results.map(row => row.name);
  assert.ok(columns.includes("invited_by_user_id"));
  assert.equal(await old.prepare("SELECT COUNT(*) AS n FROM account_display_names").first("n"), 0);
  const plan = (await old.prepare(
    "EXPLAIN QUERY PLAN SELECT id FROM imba_project_invitations WHERE target_email=?"
  ).bind("dup@example.test").all()).results.map(row => row.detail).join(" ");
  assert.match(plan, /idx_imba_invitations_target_email/);

  // A database that never had the shared-projects tables: the step does not fail on the index.
  const empty = openAccountDatabase(":memory:", { migrate: false });
  t.after(() => empty.close());
  await ensureImbaSchema(empty);
  assert.equal(await indexOf(empty), null);

  // And the schema file a new database is created from carries the same index.
  const fresh = openAccountDatabase(":memory:");
  t.after(() => fresh.close());
  assert.match(await indexOf(fresh), /target_email/);
});

// ---------------------------------------------------------------------------------------------
// Item 2
// ---------------------------------------------------------------------------------------------

test("ADR 0013 item 2: invitations are purged 30 days after they were used, revoked or expired, and not a day earlier", async (t) => {
  const { db, env } = createTestWorker(t);
  const now = 1_800_000_000_000;
  const old = now - INVITATION_PURGE_AFTER_MS - 1;
  const recent = now - INVITATION_PURGE_AFTER_MS + 60_000;
  const rows = [
    // id, expires_at, consumed_at, revoked_at
    ["live", now + DAY, null, null],
    ["expired-recent", recent, null, null],
    ["expired-old", old, null, null],
    ["consumed-recent", now + DAY, recent, null],
    ["consumed-old", now + DAY, old, null],
    ["revoked-recent", now + DAY, null, recent],
    ["revoked-old", now + DAY, null, old],
    // Used long ago although its own expiry is recent: the use is what ended it.
    ["consumed-old-expired-recent", recent, old, null],
  ];
  for (const [id, expiresAt, consumedAt, revokedAt] of rows) {
    await db.prepare(`INSERT INTO imba_project_invitations
      (user_id,id,project_id,target_email,role,token_hash,expires_at,consumed_at,revoked_at,created_at)
      VALUES ('owner',?,'p',?,'member',?,?,?,?,?)`)
      .bind(id, `${id}@example.test`, "hash-" + id, expiresAt, consumedAt, revokedAt, old - DAY).run();
  }
  await purgeInvitations(db, now);
  const left = (await db.prepare("SELECT id FROM imba_project_invitations ORDER BY id").all()).results.map(row => row.id);
  assert.deepEqual(left, ["consumed-recent", "expired-recent", "live", "revoked-recent"]);

  // The scheduled job runs it with the real clock: everything left is recent or live against
  // `now`, which is in the future, so it only proves the job calls the purge without failing.
  await db.prepare(`INSERT INTO imba_project_invitations
    (user_id,id,project_id,target_email,role,token_hash,expires_at,created_at)
    VALUES ('owner','ancient','p','ancient@example.test','member','hash-ancient',1000,1)`).run();
  await accountWorker.scheduled({}, env);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE id='ancient'").first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE id='live'").first("n"), 1);

  // A database without the table cannot stop the rest of the scheduled job.
  const errors = t.mock.method(console, "error", () => {});
  await db.exec("DROP TABLE imba_project_invitations");
  await accountWorker.scheduled({}, env);
  assert.deepEqual(errors.mock.calls.map(call => call.arguments[0]), ["account_invitation_purge_failed"]);
});

test("ADR 0013 item 2 and 5: deleting an account removes invitations addressed to its emails and its display name, and keeps everyone else's", async (t) => {
  const { db, request, login, createProject, invite, accept } = createTestWorker(t);
  t.mock.method(console, "log", () => {});
  const nico = await login("nico@example.test");
  const ana = await login("ana@estudio.test");
  const coadmin = await login("co@example.test");
  const projectId = await createProject(nico);

  const adminInvite = await invite(nico, projectId, "co@example.test", { role: "admin", historicalScope: "full_project" });
  assert.equal((await accept(coadmin, { token: adminInvite.token })).status, 200);
  const toAna = await invite(nico, projectId, "ana@estudio.test");
  const byCoadmin = await invite(coadmin, projectId, "tercera@example.test", { ownerUserId: nico.userId });
  assert.equal(await db.prepare("SELECT invited_by_user_id FROM imba_project_invitations WHERE id=?")
    .bind(byCoadmin.invitationId).first("invited_by_user_id"), coadmin.userId);

  for (const session of [ana, coadmin, nico]) {
    assert.equal((await request("PUT", "/context/profile/display-name", { token: session.token, body: { displayName: "Nombre " + session.userId.slice(0, 4) } })).status, 200);
  }

  // The invited person deletes their account: the row that held their address is gone.
  assert.equal((await request("POST", "/account/delete", { token: ana.token, body: { confirmation: "DELETE" } })).status, 202);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE id=?").bind(toAna.invitationId).first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE target_email='ana@estudio.test'").first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_display_names WHERE user_id=?").bind(ana.userId).first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE id=?").bind(byCoadmin.invitationId).first("n"), 1);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_display_names").first("n"), 2);

  // The co-admin who sent an invitation deletes theirs: the invitation survives and no longer
  // names them; it reads as sent by the project's owner.
  assert.equal((await request("POST", "/account/delete", { token: coadmin.token, body: { confirmation: "DELETE" } })).status, 202);
  const survivor = await db.prepare("SELECT user_id, invited_by_user_id FROM imba_project_invitations WHERE id=?").bind(byCoadmin.invitationId).first();
  assert.deepEqual({ ...survivor }, { user_id: nico.userId, invited_by_user_id: null });
  const everything = JSON.stringify((await db.prepare("SELECT * FROM imba_project_invitations").all()).results)
    + JSON.stringify((await db.prepare("SELECT * FROM account_display_names").all()).results);
  assert.ok(!everything.includes(coadmin.userId) && !everything.includes(ana.userId));
  const tercera = await login("tercera@example.test");
  const pending = await request("GET", "/context/invitations/pending", { token: tercera.token });
  assert.equal(pending.body.invitations.length, 0);
});

// ---------------------------------------------------------------------------------------------
// Item 3
// ---------------------------------------------------------------------------------------------

test("ADR 0013 item 3: listing a project's invitations is for its admins only", async (t) => {
  const { env, request, invite, scenario } = createTestWorker(t);
  const { nico, fran, dani, projectId, otherProjectId, otherInvite } = await scenario();
  const toAna = await invite(nico, projectId, "ana@estudio.test");
  const path = `/context/projects/${projectId}/invitations`;

  assert.equal((await request("GET", path)).status, 401);

  const own = await request("GET", path, { token: nico.token });
  assert.equal(own.status, 200);
  assert.equal(own.body.ownerUserId, nico.userId);
  assert.deepEqual(own.body.invitations.map(item => [item.targetEmail, item.status]).sort(), [
    ["ana@estudio.test", "live"], ["fran@example.test", "consumed"],
  ]);
  const listed = own.body.invitations.find(item => item.invitationId === toAna.invitationId);
  assert.deepEqual(Object.keys(listed).sort(), [
    "consumedAt", "createdAt", "expiresAt", "historicalScope", "invitationId", "requiresApproval", "revokedAt", "role", "status", "targetEmail",
  ]);
  // Neither the token nor its hash ever comes back from a list.
  assert.ok(!own.text.includes(toAna.token) && !/token/i.test(own.text));

  // A plain member of the project.
  const asMember = await request("GET", `${path}?ownerUserId=${nico.userId}`, { token: fran.token });
  assert.equal(asMember.status, 403);
  assert.equal(asMember.body.error, "insufficient_role");
  // Another tenant: not a member, with or without naming the owner.
  for (const suffix of ["", `?ownerUserId=${nico.userId}`]) {
    const foreign = await request("GET", path + suffix, { token: dani.token });
    assert.deepEqual([foreign.status, foreign.body], [404, { error: "project_not_found" }], suffix);
    assert.equal(foreign.body.invitations, undefined);
    assert.ok(!foreign.text.includes("ana@estudio.test"));
  }
  // That tenant's own list holds only their own project's invitations.
  const theirs = await request("GET", `/context/projects/${otherProjectId}/invitations`, { token: dani.token });
  assert.deepEqual(theirs.body.invitations.map(item => item.invitationId), [otherInvite.invitationId]);

  env.ACCOUNT_SHARED_PROJECTS = "off";
  const off = await request("GET", path, { token: nico.token });
  assert.equal(off.status, 403);
  assert.equal(off.body.error, "shared_projects_disabled");
});

test("ADR 0013 item 3: revoking an invitation is for the project's admins, kills the link, and cannot reach another project's invitation", async (t) => {
  const { env, db, request, invite, accept, scenario } = createTestWorker(t);
  const { nico, fran, dani, ana, projectId, otherProjectId } = await scenario();
  const toAna = await invite(nico, projectId, "ana@estudio.test");
  const path = `/context/projects/${projectId}/invitations/${toAna.invitationId}`;
  const revokedAt = () => db.prepare("SELECT revoked_at FROM imba_project_invitations WHERE id=?").bind(toAna.invitationId).first("revoked_at");

  assert.equal((await request("DELETE", path)).status, 401);
  assert.equal((await request("POST", path + "/revoke", { body: {} })).status, 401);
  const asMember = await request("DELETE", `${path}?ownerUserId=${nico.userId}`, { token: fran.token });
  assert.deepEqual([asMember.status, asMember.body], [403, { error: "insufficient_role" }]);
  for (const suffix of ["", `?ownerUserId=${nico.userId}`]) {
    const foreign = await request("DELETE", path + suffix, { token: dani.token });
    assert.deepEqual([foreign.status, foreign.body], [404, { error: "project_not_found" }]);
  }
  // Another tenant, admin of their own project, names this invitation under their own project.
  const crossed = await request("DELETE", `/context/projects/${otherProjectId}/invitations/${toAna.invitationId}`, { token: dani.token });
  assert.equal(crossed.status, 404);
  assert.equal(crossed.body.error, "invitation_not_found");
  const crossedPost = await request("POST", `/context/projects/${otherProjectId}/invitations/${toAna.invitationId}/revoke`, {
    token: dani.token, body: { ownerUserId: nico.userId },
  });
  // Naming the real owner there does not help: the project in the path decides whose rows are read.
  assert.deepEqual([crossedPost.status, crossedPost.body], [404, { error: "invitation_not_found" }]);
  assert.equal(await revokedAt(), null);

  env.ACCOUNT_SHARED_PROJECTS = "off";
  assert.equal((await request("DELETE", path, { token: nico.token })).body.error, "shared_projects_disabled");
  env.ACCOUNT_SHARED_PROJECTS = "on";
  assert.equal(await revokedAt(), null);
  assert.equal((await request("PUT", path, { token: nico.token, body: {} })).status, 405);

  const revoked = await request("DELETE", path, { token: nico.token });
  assert.equal(revoked.status, 200);
  assert.equal(revoked.body.status, "revoked");
  const first = await revokedAt();
  assert.ok(first > 0);
  // Twice is the same answer as once, and the first moment stands.
  assert.equal((await request("POST", path + "/revoke", { token: nico.token, body: {} })).status, 200);
  assert.equal(await revokedAt(), first);

  const afterwards = await accept(ana, { token: toAna.token });
  assert.equal(afterwards.status, 403);
  assert.equal(afterwards.body.error, "invitation_revoked");
  assert.equal((await accept(ana, { invitationId: toAna.invitationId })).body.error, "invitation_revoked");
  assert.deepEqual((await request("GET", "/context/invitations/pending", { token: ana.token })).body.invitations, []);

  // An invitation already used is a membership; revoking it is refused rather than pretended.
  const used = (await request("GET", `/context/projects/${projectId}/invitations`, { token: nico.token }))
    .body.invitations.find(item => item.status === "consumed");
  const refused = await request("DELETE", `/context/projects/${projectId}/invitations/${used.invitationId}`, { token: nico.token });
  assert.equal(refused.status, 409);
  assert.equal(refused.body.error, "invitation_already_consumed");
  assert.equal((await request("DELETE", `/context/projects/${projectId}/invitations/${randomUUID()}`, { token: nico.token })).status, 404);
});

test("ADR 0013 item 3: resending rotates the token so the earlier link stops working, for admins of that project only", async (t) => {
  const { env, db, request, page, invite, accept, login, scenario } = createTestWorker(t);
  const { nico, fran, dani, ana, projectId, otherProjectId } = await scenario();
  const toAna = await invite(nico, projectId, "ana@estudio.test", { ttlMs: 60_000 });
  const path = `/context/projects/${projectId}/invitations/${toAna.invitationId}/resend`;
  const hashNow = () => db.prepare("SELECT token_hash FROM imba_project_invitations WHERE id=?").bind(toAna.invitationId).first("token_hash");
  const original = await hashNow();

  assert.equal((await request("POST", path, { body: {} })).status, 401);
  const asMember = await request("POST", path, { token: fran.token, body: { ownerUserId: nico.userId } });
  assert.deepEqual([asMember.status, asMember.body], [403, { error: "insufficient_role" }]);
  for (const body of [{}, { ownerUserId: nico.userId }]) {
    const foreign = await request("POST", path, { token: dani.token, body });
    assert.deepEqual([foreign.status, foreign.body], [404, { error: "project_not_found" }]);
    assert.equal(foreign.body.token, undefined);
  }
  const crossed = await request("POST", `/context/projects/${otherProjectId}/invitations/${toAna.invitationId}/resend`, { token: dani.token, body: {} });
  assert.equal(crossed.status, 404);
  assert.equal(crossed.body.error, "invitation_not_found");
  env.ACCOUNT_SHARED_PROJECTS = "off";
  assert.equal((await request("POST", path, { token: nico.token, body: {} })).body.error, "shared_projects_disabled");
  env.ACCOUNT_SHARED_PROJECTS = "on";
  assert.equal((await request("GET", path, { token: nico.token })).status, 405);
  assert.equal(await hashNow(), original);
  assert.equal((await page(toAna.token)).status, 200);

  const resent = await request("POST", path, { token: nico.token, body: {} });
  assert.equal(resent.status, 200);
  assert.equal(resent.body.invitationId, toAna.invitationId);
  assert.equal(resent.body.targetEmail, "ana@estudio.test");
  assert.notEqual(resent.body.token, toAna.token);
  assert.equal(resent.body.url, `${ORIGIN}/i/${resent.body.token}`);
  // A resent invitation gets a full lifetime again, never more than the cap.
  assert.ok(resent.body.expiresAt > toAna.expiresAt && resent.body.expiresAt <= Date.now() + INVITATION_MAX_TTL_MS);
  assert.notEqual(await hashNow(), original);
  const inbox = await request("GET", "/context/project-inbox", { token: ana.token });
  assert.equal(inbox.body.invitations.find(i => i.id === toAna.invitationId)?.token, resent.body.token);

  const oldLink = await accept(ana, { token: toAna.token });
  assert.equal(oldLink.status, 404);
  assert.equal(oldLink.body.error, "invalid_invitation");
  assert.equal((await page(toAna.token)).status, 404);
  assert.equal((await page(resent.body.token)).status, 200);
  assert.equal(await liveCount(db, projectId), 1);
  assert.equal((await accept(ana, { token: resent.body.token })).status, 200);

  // An accept that read the row just before a resend cannot consume it with the old token: the
  // write re-checks the hash it read. Simulated by rotating between two reads of the same token.
  const racy = await invite(nico, projectId, "carrera@example.test");
  const racer = await login("carrera@example.test");
  const realPrepare = db.prepare;
  let rotated = false;
  db.prepare = (sql, ...rest) => {
    if (!rotated && /SET consumed_at=\?, consumed_by_user_id=\?/.test(sql)) {
      rotated = true;
      realPrepare("UPDATE imba_project_invitations SET token_hash='rotated-in-between' WHERE id=?").bind(racy.invitationId).execute();
    }
    return realPrepare(sql, ...rest);
  };
  const lost = await accept(racer, { token: racy.token });
  db.prepare = realPrepare;
  assert.equal(rotated, true);
  // Audit fix 6: the loser is told what any later use of that token is told, not "already used".
  assert.deepEqual([lost.status, lost.body], [404, { ok: false, error: "invalid_invitation" }]);
  assert.equal(await activeMember(db, projectId, racer.userId), 0);
  assert.equal(await db.prepare("SELECT consumed_at FROM imba_project_invitations WHERE id=?").bind(racy.invitationId).first("consumed_at"), null);

  // Used or revoked invitations cannot be brought back by a resend.
  const used = await request("POST", path, { token: nico.token, body: {} });
  assert.equal(used.status, 409);
  assert.equal(used.body.error, "invitation_already_consumed");
  const toOther = await invite(nico, projectId, "quinta@example.test");
  await request("DELETE", `/context/projects/${projectId}/invitations/${toOther.invitationId}`, { token: nico.token });
  const dead = await request("POST", `/context/projects/${projectId}/invitations/${toOther.invitationId}/resend`, { token: nico.token, body: {} });
  assert.equal(dead.status, 409);
  assert.equal(dead.body.error, "invitation_revoked");

  // A co-admin who cannot read the whole project cannot re-issue a grant, as with creating one.
  const limited = await login("limitada@example.test");
  const limitedInvite = await invite(nico, projectId, "limitada@example.test", { role: "admin", historicalScope: "from_join" });
  assert.equal((await accept(limited, { token: limitedInvite.token })).status, 200);
  const open = await invite(nico, projectId, "sexta@example.test");
  const refused = await request("POST", `/context/projects/${projectId}/invitations/${open.invitationId}/resend`, {
    token: limited.token, body: { ownerUserId: nico.userId },
  });
  assert.equal(refused.status, 403);
  assert.equal(refused.body.error, "insufficient_scope");

  // Audit fix 7: a co-admin resending the owner's invitation does not become its inviter.
  const full = await login("completa@example.test");
  const fullInvite = await invite(nico, projectId, "completa@example.test", { role: "admin", historicalScope: "full_project" });
  assert.equal((await accept(full, { token: fullInvite.token })).status, 200);
  const sentBy = () => db.prepare("SELECT invited_by_user_id, invited_by_email FROM imba_project_invitations WHERE id=?").bind(open.invitationId).first();
  assert.deepEqual({ ...await sentBy() }, { invited_by_user_id: nico.userId, invited_by_email: "nico@example.test" });
  const byCoadmin = await request("POST", `/context/projects/${projectId}/invitations/${open.invitationId}/resend`, {
    token: full.token, body: { ownerUserId: nico.userId },
  });
  assert.equal(byCoadmin.status, 200);
  assert.deepEqual({ ...await sentBy() }, { invited_by_user_id: nico.userId, invited_by_email: "nico@example.test" });
  assert.ok((await page(byCoadmin.body.token)).text.includes("<strong>nico@example.test</strong> te invitó a"));
  // That same co-admin may still list and revoke: neither hands anything out.
  assert.equal((await request("GET", `/context/projects/${projectId}/invitations?ownerUserId=${nico.userId}`, { token: limited.token })).status, 200);
});

test("ADR 0013 item 3: pending invitations show only those addressed to the session's own verified emails, and reading them joins nobody", async (t) => {
  const { env, db, request, invite, accept, scenario } = createTestWorker(t);
  const { nico, fran, dani, ana, projectId, otherProjectId } = await scenario();
  await request("PUT", "/context/profile/display-name", { token: nico.token, body: { displayName: "Nico Rojas" } });
  const toAna = await invite(nico, projectId, "ana@estudio.test");
  await invite(dani, otherProjectId, "ana@estudio.test", { ttlMs: 1_000 });
  await invite(nico, projectId, "nadie@example.test");

  assert.equal((await request("GET", "/context/invitations/pending")).status, 401);
  assert.equal((await request("POST", "/context/invitations/pending", { token: ana.token, body: {} })).status, 405);

  const mine = await request("GET", "/context/invitations/pending", { token: ana.token });
  assert.equal(mine.status, 200);
  assert.equal(mine.body.invitations.length, 2);
  const atlas = mine.body.invitations.find(item => item.projectId === projectId);
  assert.deepEqual({ ...atlas, createdAt: 0, expiresAt: 0 }, {
    invitationId: toAna.invitationId,
    projectId,
    projectName: "Proyecto Atlas",
    ownerUserId: nico.userId,
    inviterEmail: "nico@example.test",
    inviterName: "Nico Rojas",
    targetEmail: "ana@estudio.test",
    role: "member",
    requiresApproval: false,
    sharesMeetings: false,
    createdAt: 0,
    expiresAt: 0,
  });
  assert.ok(!mine.text.includes(toAna.token) && !/token/i.test(mine.text));
  const dani2 = mine.body.invitations.find(item => item.projectId === otherProjectId);
  assert.equal(dani2.inviterEmail, "dani@example.test");
  assert.equal(dani2.inviterName, null);

  // Seeing the list is not joining: nobody is a member until they accept.
  assert.equal(await activeMember(db, projectId, ana.userId), 0);
  assert.equal(await activeMember(db, otherProjectId, ana.userId), 0);

  // Everyone else's list: the owner, a member and another tenant see nothing of Ana's.
  for (const session of [nico, fran, dani]) {
    const theirs = await request("GET", "/context/invitations/pending", { token: session.token });
    assert.deepEqual(theirs.body.invitations, [], session.userId);
  }

  // Expired ones drop out without anyone doing anything.
  await db.prepare("UPDATE imba_project_invitations SET expires_at=? WHERE project_id=?").bind(Date.now() - 1, otherProjectId).run();
  assert.deepEqual((await request("GET", "/context/invitations/pending", { token: ana.token })).body.invitations.map(item => item.projectId), [projectId]);

  env.ACCOUNT_SHARED_PROJECTS = "off";
  const off = await request("GET", "/context/invitations/pending", { token: ana.token });
  assert.equal(off.status, 403);
  assert.equal(off.body.error, "shared_projects_disabled");
  env.ACCOUNT_SHARED_PROJECTS = "on";

  // Once accepted it is no longer pending.
  assert.equal((await accept(ana, { invitationId: toAna.invitationId })).status, 200);
  assert.deepEqual((await request("GET", "/context/invitations/pending", { token: ana.token })).body.invitations, []);
});

test("ADR 0013 item 3: accepting by id works only for an invitation addressed to the caller, and someone else's id reads as not found", async (t) => {
  const { env, db, request, invite, accept, scenario } = createTestWorker(t);
  const { nico, fran, dani, ana, projectId } = await scenario();
  const toAna = await invite(nico, projectId, "ana@estudio.test");

  assert.equal((await request("POST", "/context/invitations/accept", { body: { invitationId: toAna.invitationId } })).status, 401);
  for (const session of [dani, fran, nico]) {
    const stolen = await accept(session, { invitationId: toAna.invitationId });
    assert.equal(stolen.status, 404, session.userId);
    assert.equal(stolen.body.error, "invalid_invitation");
  }
  // Exactly what an id that does not exist answers.
  const missing = await accept(dani, { invitationId: randomUUID() });
  assert.deepEqual([missing.status, missing.body], [404, { ok: false, error: "invalid_invitation" }]);
  // A claimed address in the body changes nothing: the address comes from the session.
  const spoofed = await accept(dani, { invitationId: toAna.invitationId, verifiedEmail: "ana@estudio.test", email: "ana@estudio.test" });
  assert.equal(spoofed.status, 404);
  assert.equal(await activeMember(db, projectId, dani.userId), 0);
  assert.equal(await db.prepare("SELECT consumed_at FROM imba_project_invitations WHERE id=?").bind(toAna.invitationId).first("consumed_at"), null);

  assert.equal((await accept(ana, {})).status, 400);
  assert.equal((await accept(ana, { invitationId: toAna.invitationId, token: toAna.token })).status, 400);
  env.ACCOUNT_SHARED_PROJECTS = "off";
  assert.equal((await accept(ana, { invitationId: toAna.invitationId })).body.error, "shared_projects_disabled");
  env.ACCOUNT_SHARED_PROJECTS = "on";
  assert.equal(await activeMember(db, projectId, ana.userId), 0);

  const joined = await accept(ana, { invitationId: toAna.invitationId });
  assert.equal(joined.status, 200);
  assert.deepEqual([joined.body.projectId, joined.body.ownerUserId, joined.body.memberUserId, joined.body.role, joined.body.status],
    [projectId, nico.userId, ana.userId, "member", "active"]);
  assert.equal(await activeMember(db, projectId, ana.userId), 1);
  const replay = await accept(ana, { invitationId: toAna.invitationId });
  assert.equal(replay.status, 409);

  // An expired invitation cannot be accepted by id either.
  const late = await invite(nico, projectId, "dani@example.test");
  await db.prepare("UPDATE imba_project_invitations SET expires_at=? WHERE id=?").bind(Date.now() - 1, late.invitationId).run();
  const expired = await accept(dani, { invitationId: late.invitationId });
  assert.equal(expired.status, 410);
  // And the unit entry point agrees: an id plus the wrong address is not found, not a mismatch.
  const direct = await acceptInvitation(db, { invitationId: late.invitationId, acceptingUserId: fran.userId, verifiedEmail: "fran@example.test" });
  assert.deepEqual(direct, { ok: false, error: "invalid_invitation" });
});

// ---------------------------------------------------------------------------------------------
// Item 4
// ---------------------------------------------------------------------------------------------

test("ADR 0013 item 4: the invitation page shows who invites to what, masks the address, runs no script and escapes everything", async (t) => {
  const { env, db, request, page, raw, login, createProject, invite } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const hostile = `<script>alert(1)</script> & "Atlas" 'x'`;
  const projectId = await createProject(nico, hostile);
  const toAna = await invite(nico, projectId, "ana.perez@estudio.test");

  // Without a chosen name the inviter is their address.
  const plain = await page(toAna.token);
  assert.equal(plain.status, 200);
  assert.ok(plain.text.includes("<strong>nico@example.test</strong> te invitó a"));
  // It promises only what a member is handed today, and never names meetings.
  assert.ok(plain.text.includes("Vas a ver el resumen, las tareas y los acuerdos del proyecto. Nunca el audio ni el video."));
  assert.ok(!/reuni/i.test(plain.text));
  // A guest is handed no documents, so the page does not promise them.
  const toGuest = await invite(nico, projectId, "invitada@estudio.test", { role: "guest" });
  const guestPage = await page(toGuest.token);
  assert.equal(guestPage.status, 200);
  assert.ok(!guestPage.text.includes("Vas a ver") && !/reuni/i.test(guestPage.text));

  // Meetings are named only once the owner has turned the project's meeting sharing on.
  const pendingOf = async session => (await request("GET", "/context/invitations/pending", { token: session.token })).body.invitations;
  const ana = await login("ana.perez@estudio.test");
  assert.equal((await pendingOf(ana))[0].sharesMeetings, false);
  assert.equal((await request("PUT", `/context/projects/${projectId}/auto-share`, { token: nico.token, body: { autoShareProjectMeetings: true } })).status, 200);
  assert.equal((await pendingOf(ana))[0].sharesMeetings, true);
  const previewed = await request("POST", "/context/invitations/preview", { token: ana.token, body: { token: toAna.token } });
  assert.equal(previewed.body.invitation.sharesMeetings, true);
  assert.ok((await page(toAna.token)).text.includes("las reuniones compartidas del proyecto, como texto. Nunca el audio ni el video."));
  assert.ok(!/reuni/i.test((await page(toGuest.token)).text));
  assert.equal((await request("PUT", `/context/projects/${projectId}/auto-share`, { token: nico.token, body: { autoShareProjectMeetings: false } })).status, 200);
  assert.ok(!/reuni/i.test((await page(toAna.token)).text));

  const named = await request("PUT", "/context/profile/display-name", { token: nico.token, body: { displayName: `Nico <b>"R"</b> & 'Cía'` } });
  assert.equal(named.status, 200);
  const shown = await page(toAna.token);
  assert.equal(shown.status, 200);
  const html = shown.text;
  // The name, and always the address next to it.
  assert.ok(html.includes("<strong>Nico &lt;b&gt;&quot;R&quot;&lt;/b&gt; &amp; &#39;Cía&#39;</strong> <small>(nico@example.test)</small> te invitó a"));
  assert.ok(html.includes("<h1>&lt;script&gt;alert(1)&lt;/script&gt; &amp; &quot;Atlas&quot; &#39;x&#39;</h1>"));
  assert.ok(html.includes("a••@estudio.test"));
  // An address is only checked for an "@" when the invitation is created, so the page strips
  // invisible and direction-changing characters from it like from any other user-authored text.
  const odd = await invite(nico, projectId, "eva@estu\u202Edio.test");
  const oddPage = (await page(odd.token)).text;
  assert.ok(!/[\u202A-\u202E\u2066-\u2069\u200B-\u200F]/u.test(oddPage));
  assert.ok(oddPage.includes("e••@estu dio.test"));
  assert.ok(!html.includes("ana.perez"));
  assert.ok(html.includes(`<a class="boton principal" href="halle://invite?t=${toAna.token}">Abrir la app</a>`));
  // Audit fix 8: with no download address configured the page offers no download and names no site.
  assert.ok(!/descargar/i.test(html) && !html.includes("github") && !html.includes("https://"));
  assert.ok(html.includes("Unirme"));
  // No script, no form, and nothing fetched from anywhere: the only URLs are the two links.
  assert.ok(!/<script|<img|<link|<iframe|<form|<object|<embed|javascript:|\son\w+=|@import|url\(/i.test(html));
  assert.deepEqual([...html.matchAll(/(?:href|src)="([^"]*)"/g)].map(match => match[1]),
    [`halle://invite?t=${toAna.token}`]);
  assert.ok(!html.includes(nico.userId) && !html.includes(projectId) && !html.includes(toAna.invitationId));

  assert.match(shown.headers.get("content-type"), /^text\/html/);
  assert.equal(shown.headers.get("cache-control"), "private, no-store");
  assert.equal(shown.headers.get("referrer-policy"), "no-referrer");
  assert.equal(shown.headers.get("x-robots-tag"), "noindex, nofollow");
  assert.equal(shown.headers.get("x-content-type-options"), "nosniff");
  const csp = shown.headers.get("content-security-policy");
  assert.match(csp, /default-src 'none'/);
  assert.match(csp, /frame-ancestors 'none'/);
  assert.doesNotMatch(csp, /script-src/);
  assert.ok(html.includes(`<meta name="robots" content="noindex, nofollow">`));

  // It needs no session and joins nobody: opening it changes nothing in the database.
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_memberships").first("n"), 0);
  assert.equal(await db.prepare("SELECT consumed_at FROM imba_project_invitations WHERE id=?").bind(toAna.invitationId).first("consumed_at"), null);

  const head = await page(toAna.token, { method: "HEAD" });
  assert.deepEqual([head.status, head.text], [200, ""]);
  assert.equal((await page(toAna.token, { method: "POST", body: {} })).status, 405);

  // A configured download address is shown only when it is https; anything else shows no button.
  env.ACCOUNT_INVITE_DOWNLOAD_URL = "https://descargas.example.test/hall-e";
  const withDownload = (await page(toAna.token)).text;
  assert.ok(withDownload.includes(`<a class="boton" href="https://descargas.example.test/hall-e" rel="noopener noreferrer">Descargar Imba-Context</a>`));
  assert.deepEqual([...withDownload.matchAll(/(?:href|src)="([^"]*)"/g)].map(match => match[1]),
    [`halle://invite?t=${toAna.token}`, "https://descargas.example.test/hall-e"]);
  for (const bad of ["javascript:alert(1)", "http://descargas.example.test/", "no es una url", ""]) {
    env.ACCOUNT_INVITE_DOWNLOAD_URL = bad;
    const without = (await page(toAna.token)).text;
    assert.ok(!/descargar/i.test(without) && !without.includes("javascript:") && !without.includes("descargas"), bad);
  }
  delete env.ACCOUNT_INVITE_DOWNLOAD_URL;

  // The link origin is its own setting and falls back to the service's address.
  env.ACCOUNT_INVITE_ORIGIN = "https://invita.example.test";
  assert.equal((await invite(nico, projectId, "otra@example.test")).url.startsWith("https://invita.example.test/i/"), true);
  env.ACCOUNT_INVITE_ORIGIN = "http://inseguro.example.test";
  assert.equal((await invite(nico, projectId, "otra2@example.test")).url.startsWith(ORIGIN + "/i/"), true);

  // Hidden behind the same switch as the rest of the feature.
  env.ACCOUNT_SHARED_PROJECTS = "off";
  const off = await page(toAna.token);
  assert.equal(off.status, 404);
  assert.ok(!off.text.includes("Atlas") && !off.text.includes("nico@"));
  assert.equal((await raw("GET", `${ORIGIN}/i/`)).status, 404);
});

test("ADR 0013 item 4: invalid, expired, revoked, replaced and used tokens all get one identical page", async (t) => {
  const { db, request, page, login, createProject, invite, accept } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const ana = await login("ana@estudio.test");
  const projectId = await createProject(nico, "Proyecto Secreto");

  const expired = await createInvitation(db, nico.userId, { projectId, targetEmail: "vencida@example.test", ttlMs: 1_000, nowMs: Date.now() - 60_000 });
  const revoked = await invite(nico, projectId, "revocada@example.test");
  await request("DELETE", `/context/projects/${projectId}/invitations/${revoked.invitationId}`, { token: nico.token });
  const replaced = await invite(nico, projectId, "reemplazada@example.test");
  await invite(nico, projectId, "reemplazada@example.test", { role: "guest" });
  const rotated = await invite(nico, projectId, "rotada@example.test");
  await request("POST", `/context/projects/${projectId}/invitations/${rotated.invitationId}/resend`, { token: nico.token, body: {} });
  const used = await invite(nico, projectId, "ana@estudio.test");
  assert.equal((await accept(ana, { token: used.token })).status, 200);
  const gone = await invite(nico, projectId, "sinproyecto@example.test");
  const live = await invite(nico, projectId, "viva@example.test");

  const dead = {
    unknown: `${randomUUID()}-${randomUUID()}`,
    malformed: "no-es-un-token",
    empty: "",
    hostile: encodeURIComponent("<script>alert(1)</script>"),
    expired: expired.token,
    revoked: revoked.token,
    replaced: replaced.token,
    rotated: rotated.token,
    used: used.token,
    withSuffix: live.token + ".md",
    upperCase: live.token.toUpperCase(),
  };
  const fingerprint = response => JSON.stringify([response.status, response.text, [...response.headers.entries()].sort()]);
  const reference = await page(dead.unknown);
  assert.equal(reference.status, 404);
  assert.ok(reference.text.includes("Esta invitación ya no sirve"));
  for (const [kind, token] of Object.entries(dead)) {
    const response = await page(token);
    assert.equal(fingerprint(response), fingerprint(reference), kind);
    // Nothing about the project, the people or the reason leaks through it.
    for (const secret of ["Secreto", "nico@", "example.test", "estudio", "halle://"]) {
      assert.ok(!response.text.toLowerCase().includes(secret.toLowerCase()), `${kind} leaks ${secret}`);
    }
  }
  // One shared sentence lists every reason, so the page never says which one applies.
  assert.ok(reference.text.includes("Puede haber vencido, haberse usado ya o haber sido reemplazada"));
  assert.match(reference.headers.get("content-type"), /^text\/html/);
  assert.equal(reference.headers.get("cache-control"), "private, no-store");
  assert.equal(reference.headers.get("referrer-policy"), "no-referrer");
  assert.equal(reference.headers.get("x-robots-tag"), "noindex, nofollow");
  assert.doesNotMatch(reference.headers.get("content-security-policy"), /script-src/);
  assert.ok(!/<script|<img|<link|<a /i.test(reference.text));
  const head = await page(dead.revoked, { method: "HEAD" });
  assert.deepEqual([head.status, head.text], [404, ""]);

  // The live one is a different page, and it stops being one when its project is deleted.
  assert.equal((await page(live.token)).status, 200);
  assert.equal((await page(gone.token)).status, 200);
  await db.prepare("UPDATE account_projects SET name='' WHERE id=?").bind(projectId).run();
  await db.prepare("UPDATE imba_shared_projects SET name='' WHERE project_id=?").bind(projectId).run();
  assert.equal(fingerprint(await page(gone.token)), fingerprint(reference));
});

test("ADR 0013 item 4: the invitation page is rate limited per address like a share link", async (t) => {
  const { page, login, createProject, invite } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const projectId = await createProject(nico);
  const toAna = await invite(nico, projectId, "ana@estudio.test");
  for (let index = 0; index < 30; index += 1) {
    assert.equal((await page(toAna.token, { ip: "203.0.113.7" })).status, 200, `request ${index + 1}`);
  }
  const limited = await page(toAna.token, { ip: "203.0.113.7" });
  assert.equal(limited.status, 429);
  assert.equal(limited.headers.get("retry-after"), "60");
  assert.equal(limited.headers.get("cache-control"), "private, no-store");
  assert.ok(!limited.text.includes("Proyecto"));
  // A dead token from the same address is limited too, and another address is not affected.
  assert.equal((await page(`${randomUUID()}-${randomUUID()}`, { ip: "203.0.113.7" })).status, 429);
  assert.equal((await page(toAna.token, { ip: "203.0.113.8" })).status, 200);
});

// ---------------------------------------------------------------------------------------------
// Item 5
// ---------------------------------------------------------------------------------------------

test("ADR 0013 item 5: a display name is 1–60 visible characters with no address, link, or invisible or direction-changing character", () => {
  const accepted = [
    ["Gabriel Aldea", "Gabriel Aldea"],
    ["  María José  ", "María José"],
    ["Ñandú O'Higgins-Pérez", "Ñandú O'Higgins-Pérez"],
    ["李小龙", "李小龙"],
    ["a", "a"],
    ["x".repeat(60), "x".repeat(60)],
    // Length is counted in characters, not in UTF-16 units.
    ["𝒳".repeat(60), "𝒳".repeat(60)],
    // Audit fix 2: joiners where writing needs them. Persian with a zero-width non-joiner between
    // letters, Devanagari and Malayalam with a joiner after a virama, and emoji built with joiners.
    ["می\u200Cخواهم", "می\u200Cخواهم"],
    ["क्\u200Dष राज", "क्\u200Dष राज"],
    ["ന്\u200Dറ", "ന്\u200Dറ"],
    ["Ana 👨\u200D👩\u200D👧", "Ana 👨\u200D👩\u200D👧"],
    ["👩🏽\u200D🚀 Ana", "👩🏽\u200D🚀 Ana"],
    ["Ana 🏳\uFE0F\u200D🌈", "Ana 🏳\uFE0F\u200D🌈"],
    ["Ana 😀", "Ana 😀"],
    ["R2D2", "R2D2"],
    ["7", "7"],
    // Decomposed input is stored composed.
    ["José", "José"],
  ];
  for (const [input, stored] of accepted) assert.equal(validDisplayName(input), stored, JSON.stringify(input));

  const refused = {
    empty: "",
    blank: "   ",
    tooLong: "x".repeat(61),
    tooLongInCodePoints: "𝒳".repeat(61),
    // Audit fix 2: a joiner anywhere else is still refused …
    joinerAfterEmojiBeforeLetter: "😀\u200DAna",
    joinerBetweenSpaces: "Ana \u200D Pérez",
    joinerAtStart: "\u200DAna",
    nonJoinerInEmoji: "👨\u200C👩",
    doubleJoiner: "می\u200C\u200Cخواهم",
    // … a name needs something readable …
    emojiOnly: "😀😀",
    joinedEmojiOnly: "👨\u200D👩\u200D👧",
    punctuationOnly: "---",
    combiningMarksOnly: "\u0301\u0302\u0303",
    spaceAndMark: " \u0301",
    // … and characters that draw nothing are refused wherever they are.
    hangulFiller: "\u3164",
    hangulFillerPadded: "Ana\u3164\u3164",
    choseongFiller: "\u115F",
    jungseongFiller: "A\u1160",
    halfwidthFiller: "\uFFA0",
    brailleBlank: "\u2800",
    brailleBlankInside: "Ana\u2800Pérez",
    graphemeJoiner: "Ana\u034F",
    khmerInherentVowel: "A\u17B4",

    notText: 42,
    missing: undefined,
    object: { name: "Ana" },
    newline: "Ana\nPérez",
    leadingNewline: "\nAna",
    trailingTab: "Ana\t",
    tab: "Ana\tPérez",
    nul: "Ana\u0000",
    del: "Ana\u007f",
    c1: "Ana\u0085",
    rightToLeftOverride: "Ana‮gro.example",
    leftToRightEmbedding: "‪Ana",
    isolate: "Ana⁦x⁩",
    rightToLeftMark: "Ana‏",
    arabicLetterMark: "Ana؜",
    zeroWidthSpace: "Ana​Pérez",
    zeroWidthJoiner: "Ana‍",
    zeroWidthNonJoiner: "Ana‌",
    wordJoiner: "Ana⁠",
    byteOrderMark: "﻿Ana",
    softHyphen: "Ana­",
    lineSeparator: "Ana ",
    paragraphSeparator: "Ana ",
    loneSurrogate: "Ana\uD800",
    http: "Ana http://x",
    https: "https://example.test",
    httpUpper: "HTTP Ana",
    www: "www.example.test",
    wwwUpper: "Ana WWW.x",
    at: "ana@example.test",
    fullwidthAt: "ana＠example",
    smallAt: "ana﹫example",
    fullwidthHttp: "ｈｔｔｐ Ana",
    fullwidthWww: "ｗｗｗ．example",
  };
  for (const [kind, input] of Object.entries(refused)) assert.equal(validDisplayName(input), null, kind);

  assert.equal(maskEmail("ana.perez@estudio.cl"), "a••@estudio.cl");
  assert.equal(maskEmail("a@estudio.cl"), "••@estudio.cl");
  assert.equal(maskEmail("sin-arroba"), "••");
});

test("ADR 0013 item 5: a person sets, reads and clears only their own display name", async (t) => {
  const { env, db, request, login } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const dani = await login("dani@example.test");
  const path = "/context/profile/display-name";

  for (const [method, body] of [["GET"], ["PUT", { displayName: "X" }], ["DELETE"]]) {
    assert.equal((await request(method, path, { body })).status, 401, method);
    assert.equal((await request(method, path, { token: "x".repeat(43), body })).status, 401, method);
  }
  assert.deepEqual((await request("GET", path, { token: nico.token })).body, { displayName: null });

  const saved = await request("PUT", path, { token: nico.token, body: { displayName: "  Nico Rojas " } });
  assert.deepEqual([saved.status, saved.body], [200, { ok: true, displayName: "Nico Rojas" }]);
  assert.deepEqual((await request("GET", path, { token: nico.token })).body, { displayName: "Nico Rojas" });

  // There is no way to name another account: an id in the body or the query is ignored, and the
  // other person's own name is untouched.
  const aimed = await request("PUT", `${path}?userId=${nico.userId}`, {
    token: dani.token, body: { displayName: "Impostor", userId: nico.userId, user_id: nico.userId },
  });
  assert.equal(aimed.status, 200);
  assert.deepEqual((await request("GET", path, { token: nico.token })).body, { displayName: "Nico Rojas" });
  assert.deepEqual((await request("GET", `${path}?userId=${nico.userId}`, { token: dani.token })).body, { displayName: "Impostor" });
  assert.equal((await request("DELETE", `${path}?userId=${nico.userId}`, { token: dani.token })).status, 200);
  assert.deepEqual((await request("GET", path, { token: nico.token })).body, { displayName: "Nico Rojas" });
  assert.deepEqual((await request("GET", path, { token: dani.token })).body, { displayName: null });

  for (const displayName of ["", "x".repeat(61), "nico@example.test", "ver http://x", "www.x.test", "Nico‮", "Nico​", 7, null, ["Nico"]]) {
    const refused = await request("PUT", path, { token: nico.token, body: { displayName } });
    assert.deepEqual([refused.status, refused.body], [400, { error: "invalid_display_name" }], JSON.stringify(displayName));
  }
  assert.equal((await request("PUT", path, { token: nico.token, body: {} })).status, 400);
  assert.equal((await request("POST", path, { token: nico.token, body: { displayName: "X" } })).status, 405);
  assert.deepEqual((await request("GET", path, { token: nico.token })).body, { displayName: "Nico Rojas" });
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_display_names").first("n"), 1);

  env.ACCOUNT_SHARED_PROJECTS = "off";
  for (const [method, body] of [["GET"], ["PUT", { displayName: "X" }], ["DELETE"]]) {
    const off = await request(method, path, { token: nico.token, body });
    assert.deepEqual([off.status, off.body.error], [403, "shared_projects_disabled"], method);
  }
});

// ---------------------------------------------------------------------------------------------
// Fixes from the independent security audit of 2026-12-11
// ---------------------------------------------------------------------------------------------

test("audit fix 1: a project name carrying an address or a link is shown as «un proyecto», and the invitation still works", async (t) => {
  const { db, page, login, createProject, invite, accept } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const ana = await login("ana@estudio.test");
  const names = ["Entra en www.malo.example", "Ver HTTP://malo.example ya", "soporte@malo.example", "soporte＠malo.example", "ｗｗｗ．malo.example", "ｈｔｔｐｓ malo",
    // An invisible character inside the telltale part must not get it past the check.
    "h\u200Bttps://malo.example", "ww\u200Dw.malo.example", "soporte\u2060@malo.example", "ht\u202Etp malo"];
  for (const [index, hostile] of names.entries()) {
    // Written straight to the table: the page must hold whatever a project route would let through.
    const projectId = await createProject(nico, `Proyecto ${index}`);
    const invitation = await invite(nico, projectId, "ana@estudio.test");
    await db.prepare("UPDATE account_projects SET name=? WHERE id=?").bind(hostile, projectId).run();
    await db.prepare("UPDATE imba_shared_projects SET name=? WHERE project_id=?").bind(hostile, projectId).run();
    const shown = await page(invitation.token);
    assert.equal(shown.status, 200, hostile);
    assert.ok(shown.text.includes("<h1>un proyecto</h1>"), hostile);
    assert.ok(shown.text.includes("<title>Invitación · Imba-Context</title>"), hostile);
    assert.ok(!/malo|www|http|＠|ｗ|ｈ/i.test(shown.text.replace(/<style>.*?<\/style>/s, "")), hostile);
    assert.ok(shown.text.includes("<strong>nico@example.test</strong> te invitó a"));
    if (index === 0) assert.equal((await accept(ana, { token: invitation.token })).status, 200);
  }
  // An ordinary name with a dot or the letters "ww" is untouched.
  const fine = await createProject(nico, "Atlas v2.0 — web www");
  const shown = await page((await invite(nico, fine, "ana@estudio.test")).token);
  assert.ok(shown.text.includes("<h1>Atlas v2.0 — web www</h1>"));
});

test("audit fix 3: the invitation list puts live ones first and pages with a cursor instead of cutting rows off", async (t) => {
  const { db, request, login, createProject, invite } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const projectId = await createProject(nico);
  const now = Date.now();
  // Old dead rows are the newest by creation date, so ordering by date alone would bury the live ones.
  for (let index = 0; index < 4; index += 1) {
    await db.prepare(`INSERT INTO imba_project_invitations
      (user_id,id,project_id,target_email,role,token_hash,expires_at,revoked_at,created_at)
      VALUES (?,?,?,?,'member',?,?,?,?)`)
      .bind(nico.userId, `dead-${index}`, projectId, `dead-${index}@example.test`, `hash-dead-${index}`, now + DAY, now, now + 60_000 + index).run();
  }
  const live = [];
  for (let index = 0; index < 5; index += 1) live.push((await invite(nico, projectId, `live-${index}@example.test`)).invitationId);
  // Two live rows created in the same millisecond: the cursor must not skip or repeat either.
  await db.prepare("UPDATE imba_project_invitations SET created_at=? WHERE id IN (?, ?)").bind(now - 5, live[1], live[2]).run();

  const path = `/context/projects/${projectId}/invitations`;
  const whole = await request("GET", path, { token: nico.token });
  assert.equal(whole.body.invitations.length, 9);
  assert.equal(whole.body.nextCursor, null);
  assert.deepEqual(whole.body.invitations.map(item => item.status),
    ["live", "live", "live", "live", "live", "revoked", "revoked", "revoked", "revoked"]);

  const seen = [];
  let cursor = null, pages = 0;
  do {
    const part = await request("GET", `${path}?limit=2${cursor ? `&cursor=${cursor}` : ""}`, { token: nico.token });
    assert.equal(part.status, 200);
    assert.ok(part.body.invitations.length <= 2);
    seen.push(...part.body.invitations.map(item => item.invitationId));
    cursor = part.body.nextCursor;
    pages += 1;
  } while (cursor && pages < 20);
  assert.equal(pages, 5);
  assert.deepEqual(seen, whole.body.invitations.map(item => item.invitationId));
  assert.equal(new Set(seen).size, 9);
  // The first page alone says there is more: nothing is hidden without a sign.
  const first = await request("GET", `${path}?limit=2`, { token: nico.token });
  assert.equal(typeof first.body.nextCursor, "string");
  assert.deepEqual(first.body.invitations.map(item => item.status), ["live", "live"]);

  for (const bad of ["no-es-un-cursor", "W10", "eyJhIjoxfQ"]) {
    const refused = await request("GET", `${path}?cursor=${bad}`, { token: nico.token });
    assert.deepEqual([refused.status, refused.body], [400, { error: "invalid_cursor" }], bad);
  }
  // A cursor is a position, not a permission: another account gets nothing with it.
  const dani = await login("dani@example.test");
  assert.equal((await request("GET", `${path}?cursor=${first.body.nextCursor}`, { token: dani.token })).status, 404);

  // A size the server will not honour is clamped, never an excuse to drop rows silently.
  await db.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<250)
    INSERT INTO imba_project_invitations (user_id,id,project_id,target_email,role,token_hash,expires_at,created_at)
    SELECT '${nico.userId}', 'bulk-'||i, '${projectId}', 'bulk-'||i||'@example.test', 'member', 'hash-bulk-'||i, ${now + DAY}, ${now - 100_000} - i FROM n`);
  const big = await request("GET", `${path}?limit=100000`, { token: nico.token });
  assert.equal(big.body.invitations.length, 200);
  assert.equal(typeof big.body.nextCursor, "string");
  const rest = await request("GET", `${path}?limit=100000&cursor=${big.body.nextCursor}`, { token: nico.token });
  assert.equal(rest.body.invitations.length, 59);
  assert.equal(rest.body.nextCursor, null);
  const byDefault = await request("GET", path, { token: nico.token });
  assert.equal(byDefault.body.invitations.length, 100);
  assert.equal(typeof byDefault.body.nextCursor, "string");
});

test("audit fix 3: pending invitations page with a cursor too", async (t) => {
  const { request, login, createProject, invite } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const ana = await login("ana@estudio.test");
  const expected = [];
  for (let index = 0; index < 5; index += 1) {
    const projectId = await createProject(nico, `Proyecto ${index}`);
    expected.push((await invite(nico, projectId, "ana@estudio.test")).invitationId);
  }
  const whole = await request("GET", "/context/invitations/pending", { token: ana.token });
  assert.equal(whole.body.invitations.length, 5);
  assert.equal(whole.body.nextCursor, null);
  const seen = [];
  let cursor = null, pages = 0;
  do {
    const part = await request("GET", `/context/invitations/pending?limit=2${cursor ? `&cursor=${cursor}` : ""}`, { token: ana.token });
    seen.push(...part.body.invitations.map(item => item.invitationId));
    cursor = part.body.nextCursor;
    pages += 1;
  } while (cursor && pages < 20);
  assert.equal(pages, 3);
  assert.deepEqual(seen.slice().sort(), expected.slice().sort());
  assert.deepEqual(seen, whole.body.invitations.map(item => item.invitationId));
  const refused = await request("GET", "/context/invitations/pending?cursor=nada", { token: ana.token });
  assert.deepEqual([refused.status, refused.body], [400, { error: "invalid_cursor" }]);
  // Someone else's cursor selects nothing of Ana's for another account.
  const first = await request("GET", "/context/invitations/pending?limit=2", { token: ana.token });
  assert.deepEqual((await request("GET", `/context/invitations/pending?cursor=${first.body.nextCursor}`, { token: nico.token })).body.invitations, []);
});

test("audit fix 4: the purge repeats until a pass finds less than its limit, up to a cap of passes", async (t) => {
  const { db } = createTestWorker(t);
  const now = 1_800_000_000_000;
  const seed = async () => {
    await db.exec("DELETE FROM imba_project_invitations");
    await db.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<10)
      INSERT INTO imba_project_invitations (user_id,id,project_id,target_email,role,token_hash,expires_at,created_at)
      SELECT 'u', 'old-'||i, 'p', 'old-'||i||'@example.test', 'member', 'hash-old-'||i, 1000, 1 FROM n`);
    await db.prepare(`INSERT INTO imba_project_invitations (user_id,id,project_id,target_email,role,token_hash,expires_at,created_at)
      VALUES ('u','live','p','live@example.test','member','hash-live',?,?)`).bind(now + DAY, now).run();
  };
  const left = () => db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations").first("n");

  await seed();
  assert.equal(await purgeInvitations(db, now, { batch: 3 }), 10);
  assert.equal(await left(), 1);
  // Exactly a multiple of the limit: one more pass finds nothing and stops.
  await seed();
  assert.equal(await purgeInvitations(db, now, { batch: 5 }), 10);
  // The cap bounds one run; the next run takes the rest.
  await seed();
  assert.equal(await purgeInvitations(db, now, { batch: 3, maxPasses: 2 }), 6);
  assert.equal(await left(), 5);
  assert.equal(await purgeInvitations(db, now, { batch: 3, maxPasses: 2 }), 4);
  assert.equal(await left(), 1);
  // The defaults clear more than one statement's worth in a single run.
  await db.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<450)
    INSERT INTO imba_project_invitations (user_id,id,project_id,target_email,role,token_hash,expires_at,created_at)
    SELECT 'u', 'many-'||i, 'p', 'many-'||i||'@example.test', 'member', 'hash-many-'||i, 1000, 1 FROM n`);
  assert.equal(await purgeInvitations(db, now), 450);
  assert.equal(await left(), 1);
});

test("audit fix 5: an invitation is shown as coming from the address recorded when it was sent, not the alphabetically first one", async (t) => {
  const { db, request, page, login, createProject, invite } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const ana = await login("ana@estudio.test");
  const projects = [];
  for (let index = 0; index < 4; index += 1) projects.push(await createProject(nico, `Proyecto ${index}`));
  const inviterShown = async token => /<strong>([^<]*)<\/strong> te invitó a/.exec((await page(token)).text)?.[1];
  const recorded = id => db.prepare("SELECT invited_by_email FROM imba_project_invitations WHERE id=?").bind(id).first("invited_by_email");

  // Sent while Nico has one address: that address is recorded.
  const early = await invite(nico, projects[0], "ana@estudio.test");
  assert.equal(await recorded(early.invitationId), "nico@example.test");

  // Nico then links a second address that sorts first.
  await db.prepare("INSERT INTO account_emails (email, user_id) VALUES ('aaa@example.test', ?)").bind(nico.userId).run();
  assert.equal(await inviterShown(early.token), "nico@example.test");

  // With several addresses the client can say which one; it must be one of the inviter's own.
  const chosen = await invite(nico, projects[1], "ana@estudio.test", { inviterEmail: " NICO@example.test " });
  assert.equal(await recorded(chosen.invitationId), "nico@example.test");
  assert.equal(await inviterShown(chosen.token), "nico@example.test");
  for (const inviterEmail of ["ana@estudio.test", "nadie@example.test", "no-es-correo"]) {
    const refused = await request("POST", `/context/projects/${projects[2]}/invitations`, {
      token: nico.token, body: { targetEmail: "ana@estudio.test", inviterEmail },
    });
    assert.deepEqual([refused.status, refused.body], [400, { error: "invalid_inviter_email" }], inviterEmail);
  }
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE project_id=?").bind(projects[2]).first("n"), 0);
  // A refused request writes nothing at all, not even the shared-project record.
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_shared_projects WHERE project_id=?").bind(projects[2]).first("n"), 0);

  // None named and several to choose from, or a row from before this was recorded: the old rule.
  const unnamed = await invite(nico, projects[2], "ana@estudio.test");
  assert.equal(await recorded(unnamed.invitationId), null);
  assert.equal(await inviterShown(unnamed.token), "aaa@example.test");
  const legacy = await invite(nico, projects[3], "ana@estudio.test", { inviterEmail: "nico@example.test" });
  await db.prepare("UPDATE imba_project_invitations SET invited_by_email=NULL WHERE id=?").bind(legacy.invitationId).run();
  assert.equal(await inviterShown(legacy.token), "aaa@example.test");

  const pending = await request("GET", "/context/invitations/pending", { token: ana.token });
  assert.deepEqual(Object.fromEntries(pending.body.invitations.map(item => [item.invitationId, item.inviterEmail])), {
    [early.invitationId]: "nico@example.test",
    [chosen.invitationId]: "nico@example.test",
    [unnamed.invitationId]: "aaa@example.test",
    [legacy.invitationId]: "aaa@example.test",
  });

  // A recorded address that no longer belongs to the inviter is never shown.
  await db.prepare("UPDATE account_emails SET user_id=? WHERE email='nico@example.test'").bind(ana.userId).run();
  assert.equal(await inviterShown(early.token), "aaa@example.test");
});

test("audit fix 5: deleting the inviter's account clears the address recorded on invitations they sent", async (t) => {
  const { db, request, login, createProject, invite, accept } = createTestWorker(t);
  t.mock.method(console, "log", () => {});
  const nico = await login("nico@example.test");
  const coadmin = await login("co@example.test");
  const projectId = await createProject(nico);
  const adminInvite = await invite(nico, projectId, "co@example.test", { role: "admin", historicalScope: "full_project" });
  assert.equal((await accept(coadmin, { token: adminInvite.token })).status, 200);
  const sent = await invite(coadmin, projectId, "tercera@example.test", { ownerUserId: nico.userId });
  assert.equal(await db.prepare("SELECT invited_by_email FROM imba_project_invitations WHERE id=?").bind(sent.invitationId).first("invited_by_email"), "co@example.test");
  assert.equal((await request("POST", "/account/delete", { token: coadmin.token, body: { confirmation: "DELETE" } })).status, 202);
  const everything = JSON.stringify((await db.prepare("SELECT * FROM imba_project_invitations").all()).results);
  assert.ok(!everything.includes("co@example.test") && !everything.includes(coadmin.userId));
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE id=?").bind(sent.invitationId).first("n"), 1);
});

test("audit fix 6: an accept by id is not undone by a resend, and a lost race by token reads as an invalid link", async (t) => {
  const { db, request, login, createProject, invite, accept } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const ana = await login("ana@estudio.test");
  const projectId = await createProject(nico);

  // Same race as by token, but the person pressed "Unirme" on the pending card: the invitation
  // itself is what they accepted, so a new link issued in between does not cancel it.
  const first = await invite(nico, projectId, "ana@estudio.test");
  const realPrepare = db.prepare;
  let rotated = false;
  db.prepare = (sql, ...rest) => {
    if (!rotated && /SET consumed_at=\?, consumed_by_user_id=\?/.test(sql)) {
      rotated = true;
      realPrepare("UPDATE imba_project_invitations SET token_hash='rotated-in-between' WHERE id=?").bind(first.invitationId).execute();
    }
    return realPrepare(sql, ...rest);
  };
  const joined = await accept(ana, { invitationId: first.invitationId });
  db.prepare = realPrepare;
  assert.equal(rotated, true);
  assert.equal(joined.status, 200);

  // Two accepts of one unrotated token: the loser really is "already used".
  const dani = await login("dani@example.test");
  const second = await invite(nico, projectId, "dani@example.test");
  let taken = false;
  db.prepare = (sql, ...rest) => {
    if (!taken && /SET consumed_at=\?, consumed_by_user_id=\?/.test(sql)) {
      taken = true;
      realPrepare("UPDATE imba_project_invitations SET consumed_at=1, consumed_by_user_id='otro' WHERE id=?").bind(second.invitationId).execute();
    }
    return realPrepare(sql, ...rest);
  };
  const lost = await accept(dani, { token: second.token });
  db.prepare = realPrepare;
  assert.deepEqual([lost.status, lost.body], [409, { ok: false, error: "invitation_already_consumed" }]);

  // And the unit entry point, with the row removed in between.
  const third = await createInvitation(db, nico.userId, { projectId, targetEmail: "eva@example.test" });
  let removed = false;
  db.prepare = (sql, ...rest) => {
    if (!removed && /SET consumed_at=\?, consumed_by_user_id=\?/.test(sql)) {
      removed = true;
      realPrepare("DELETE FROM imba_project_invitations WHERE id=?").bind(third.invitationId).execute();
    }
    return realPrepare(sql, ...rest);
  };
  const gone = await acceptInvitation(db, { token: third.token, acceptingUserId: "eva-user", verifiedEmail: "eva@example.test" });
  db.prepare = realPrepare;
  assert.deepEqual(gone, { ok: false, error: "invalid_invitation" });
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_memberships WHERE member_user_id='eva-user'").first("n"), 0);
});

// ---------------------------------------------------------------------------------------------
// Added after the security audit (to be audited): the preview the app's confirm card reads
// ---------------------------------------------------------------------------------------------

test("post-audit: previewing a link's token shows who invites to what only to the invited person, and changes nothing", async (t) => {
  const { env, db, request, login, createProject, invite, accept, scenario } = createTestWorker(t);
  const { nico, fran, dani, ana, projectId } = await scenario();
  await request("PUT", "/context/profile/display-name", { token: nico.token, body: { displayName: "Nico Rojas" } });
  const toAna = await invite(nico, projectId, "ana@estudio.test");
  const preview = (session, body) => request("POST", "/context/invitations/preview", { token: session?.token, body });
  const snapshot = async () => JSON.stringify([
    (await db.prepare("SELECT * FROM imba_project_invitations ORDER BY id").all()).results,
    (await db.prepare("SELECT * FROM imba_project_memberships ORDER BY member_user_id").all()).results,
  ]);
  const before = await snapshot();

  // No session.
  assert.equal((await preview(null, { token: toAna.token })).status, 401);
  assert.equal((await request("POST", "/context/invitations/preview", { token: "x".repeat(43), body: { token: toAna.token } })).status, 401);

  // The invited person sees exactly what a pending card shows.
  const shown = await preview(ana, { token: toAna.token });
  assert.equal(shown.status, 200);
  assert.deepEqual({ ...shown.body.invitation, createdAt: 0, expiresAt: 0 }, {
    invitationId: toAna.invitationId,
    projectId,
    projectName: "Proyecto Atlas",
    ownerUserId: nico.userId,
    inviterEmail: "nico@example.test",
    inviterName: "Nico Rojas",
    targetEmail: "ana@estudio.test",
    role: "member",
    requiresApproval: false,
    sharesMeetings: false,
    createdAt: 0,
    expiresAt: 0,
  });
  assert.ok(!shown.text.includes(toAna.token) && !/token/i.test(shown.text));

  // Another address: the code accepting would give, and not one fact about the invitation.
  for (const session of [dani, fran]) {
    const other = await preview(session, { token: toAna.token });
    assert.deepEqual([other.status, other.body], [403, { ok: false, error: "recipient_mismatch" }]);
    assert.ok(!/Atlas|nico|ana@|estudio|Rojas/i.test(other.text));
  }
  // A claimed address in the body changes nothing.
  const spoofed = await preview(dani, { token: toAna.token, email: "ana@estudio.test", verifiedEmail: "ana@estudio.test" });
  assert.equal(spoofed.status, 403);

  // Not a token, or not one that exists.
  for (const token of [undefined, "", 7, "no-es-un-token", `${randomUUID()}-${randomUUID()}`, toAna.token.toUpperCase(), toAna.invitationId]) {
    const missing = await preview(ana, { token });
    assert.deepEqual([missing.status, missing.body], [404, { ok: false, error: "invalid_invitation" }], String(token));
  }
  assert.equal((await request("GET", "/context/invitations/preview", { token: ana.token })).status, 405);
  env.ACCOUNT_SHARED_PROJECTS = "off";
  assert.deepEqual((await preview(ana, { token: toAna.token })).body, { error: "shared_projects_disabled" });
  env.ACCOUNT_SHARED_PROJECTS = "on";

  // Looking is not joining, and looking many times changes no row.
  assert.equal(await snapshot(), before);
  assert.equal(await activeMember(db, projectId, ana.userId), 0);

  // Every state gives the same answer as accepting with that token would, checked side by side on
  // tokens that are then left unaccepted (expired, revoked, rotated) or already used.
  const expired = await createInvitation(db, nico.userId, { projectId, targetEmail: "ana@estudio.test", ttlMs: 1_000, nowMs: Date.now() - 60_000 });
  const viaPreview = await preview(ana, { token: expired.token });
  assert.deepEqual([viaPreview.status, viaPreview.body], [410, { ok: false, error: "invitation_expired" }]);
  assert.equal((await accept(ana, { token: expired.token })).status, 410);
  // (creating `expired` replaced toAna, which is therefore revoked now)
  const replaced = await preview(ana, { token: toAna.token });
  assert.deepEqual([replaced.status, replaced.body], [403, { ok: false, error: "invitation_revoked" }]);
  assert.equal((await accept(ana, { token: toAna.token })).body.error, "invitation_revoked");

  const live = await invite(nico, projectId, "ana@estudio.test");
  const rotated = await request("POST", `/context/projects/${projectId}/invitations/${live.invitationId}/resend`, { token: nico.token, body: {} });
  const oldLink = await preview(ana, { token: live.token });
  assert.deepEqual([oldLink.status, oldLink.body], [404, { ok: false, error: "invalid_invitation" }]);
  assert.equal((await preview(ana, { token: rotated.body.token })).status, 200);
  // For someone else every dead state is still told apart only as accept tells it apart.
  assert.equal((await preview(dani, { token: live.token })).body.error, "invalid_invitation");

  await request("DELETE", `/context/projects/${projectId}/invitations/${live.invitationId}`, { token: nico.token });
  const removed = await preview(ana, { token: rotated.body.token });
  assert.deepEqual([removed.status, removed.body], [403, { ok: false, error: "invitation_revoked" }]);

  const again = await invite(nico, projectId, "ana@estudio.test");
  assert.equal((await accept(ana, { token: again.token })).status, 200);
  const used = await preview(ana, { token: again.token });
  assert.deepEqual([used.status, used.body], [409, { ok: false, error: "invitation_already_consumed" }]);

  // Already inside the project by another route: said before any card is offered.
  const second = await invite(nico, projectId, "ana@estudio.test");
  const inside = await preview(ana, { token: second.token });
  assert.deepEqual([inside.status, inside.body], [409, { ok: false, error: "already_member" }]);
  assert.equal((await accept(ana, { token: second.token })).body.error, "already_member");

  // A project name with an address or a link is withheld, as on the public page.
  const eva = await login("eva@example.test");
  const hostile = await createProject(nico, "Proyecto Normal");
  const toEva = await invite(nico, hostile, "eva@example.test");
  for (const name of ["Entra en www.malo.example", "h​ttps://malo.example", "soporte＠malo.example"]) {
    await db.prepare("UPDATE account_projects SET name=? WHERE id=?").bind(name, hostile).run();
    await db.prepare("UPDATE imba_shared_projects SET name=? WHERE project_id=?").bind(name, hostile).run();
    const filtered = await preview(eva, { token: toEva.token });
    assert.equal(filtered.status, 200, name);
    assert.equal(filtered.body.invitation.projectName, null, name);
    assert.ok(!/malo/i.test(filtered.text), name);
  }
  await db.prepare("UPDATE account_projects SET name=? WHERE id=?").bind("Atlas‮ ​dos\nlíneas", hostile).run();
  assert.equal((await preview(eva, { token: toEva.token })).body.invitation.projectName, "Atlas dos líneas");
});

test("post-audit: the preview is rate limited per signed-in person, not per address", async (t) => {
  const { request, login, createProject, invite } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const ana = await login("ana@estudio.test");
  const dani = await login("dani@example.test");
  const projectId = await createProject(nico);
  const toAna = await invite(nico, projectId, "ana@estudio.test");
  const preview = (session, token, ip) => request("POST", "/context/invitations/preview", { token: session.token, body: { token }, ip });
  // Guessing tokens counts against the same allowance as real ones, from any address.
  for (let index = 0; index < 30; index += 1) {
    const guess = await preview(dani, `${randomUUID()}-${randomUUID()}`, `203.0.113.${index}`);
    assert.equal(guess.status, 404, `request ${index + 1}`);
  }
  const limited = await preview(dani, toAna.token, "203.0.113.200");
  assert.deepEqual([limited.status, limited.body], [429, { ok: false, error: "rate_limited" }]);
  // Someone else, even from the same address, is not affected.
  assert.equal((await preview(ana, toAna.token, "203.0.113.200")).status, 200);
});

// ---------------------------------------------------------------------------------------------
// Post-audit: "my memberships" — the projects of other people the caller belongs to
// ---------------------------------------------------------------------------------------------

test("post-audit: my memberships lists only other people's projects the caller is in, with who shares them, and nothing else", async (t) => {
  const { db, request, login, createProject, invite, accept, scenario } = createTestWorker(t);
  const { nico, fran, dani, ana, projectId, otherProjectId } = await scenario();
  const mine = session => request("GET", "/context/memberships/mine", { token: session.token });

  // No session.
  assert.equal((await request("GET", "/context/memberships/mine")).status, 401);
  // Only GET.
  assert.equal((await request("POST", "/context/memberships/mine", { token: fran.token, body: {} })).status, 405);

  // The member sees the one project, shared by its owner; the owner's display name when set.
  assert.equal((await request("PUT", "/context/profile/display-name", { token: nico.token, body: { displayName: "Nico Rojas" } })).status, 200);
  const before = await db.prepare("SELECT COUNT(*) AS n FROM imba_project_memberships").first("n");
  const frans = await mine(fran);
  assert.equal(frans.status, 200);
  const version = frans.body.memberships[0].cacheGrantVersion;
  assert.match(version, /^[0-9a-f]{64}$/);
  const outbox = await request("GET", `/context/sync/${projectId}/outbox?since=0&ownerUserId=${nico.userId}`, { token: fran.token });
  assert.equal(outbox.body.cacheGrantVersion, version);
  assert.deepEqual(frans.body.memberships.map(m => ({ ...m, updatedAt: null })), [{
    cacheGrantVersion: version,
    projectId, projectName: "Proyecto Atlas", ownerUserId: nico.userId,
    sharedByEmail: "nico@example.test", sharedByName: "Nico Rojas",
    role: "member", status: "active", historicalScope: "from_join", updatedAt: null,
  }]);
  // Nothing about other members, tokens or invitations rides along.
  assert.doesNotMatch(frans.text, /ana@estudio|dani@example|otra@example|token|memberEmail/);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_memberships").first("n"), before);

  // The owner's own project is not "shared with me"; a stranger and another owner see nothing.
  assert.deepEqual((await mine(nico)).body.memberships, []);
  assert.deepEqual((await mine(ana)).body.memberships, []);
  assert.deepEqual((await mine(dani)).body.memberships, []);

  // An invitation that was not accepted is not a membership.
  await invite(dani, otherProjectId, "fran@example.test");
  assert.deepEqual((await mine(fran)).body.memberships.map(m => m.projectId), [projectId]);

  // Waiting for approval is listed as such, and gives no access to the content.
  const gated = await createProject(dani, "Proyecto con aprobación");
  const gatedInvite = await invite(dani, gated, "fran@example.test", { requiresApproval: true });
  assert.equal((await accept(fran, { token: gatedInvite.token })).status, 200);
  const waiting = (await mine(fran)).body.memberships.find(m => m.projectId === gated);
  assert.equal(waiting.status, "pending_approval");
  assert.equal(waiting.projectName, "Proyecto con aprobación");
  assert.equal(waiting.sharedByEmail, "dani@example.test");
  assert.equal(waiting.sharedByName, null);
  assert.equal((await request("GET", `/context/projects/${gated}/bundle?ownerUserId=${dani.userId}`, { token: fran.token })).status, 403);

  // Removed from the project: it leaves the list.
  const revoked = await request("DELETE", `/context/projects/${projectId}/memberships/${fran.userId}`, { token: nico.token });
  assert.equal(revoked.status, 200, JSON.stringify(revoked.body));
  assert.deepEqual((await mine(fran)).body.memberships.map(m => m.projectId), [gated]);
});

test("post-audit: my memberships obeys the shared-projects switch and keeps a same-id project of the caller out", async (t) => {
  const { db, env, request, scenario } = createTestWorker(t);
  const { nico, fran, projectId } = await scenario();
  const mine = () => request("GET", "/context/memberships/mine", { token: fran.token });

  // Fran owns a project whose id is the same as the shared one: the answer still names Nico's.
  await db.prepare("INSERT INTO account_projects (user_id, id, name) VALUES (?, ?, 'El mío')").bind(fran.userId, projectId).run();
  const listed = (await mine()).body.memberships;
  assert.equal(listed.length, 1);
  assert.equal(listed[0].ownerUserId, nico.userId);
  assert.equal(listed[0].projectName, "Proyecto Atlas");

  env.ACCOUNT_SHARED_PROJECTS = "off";
  const off = await mine();
  assert.equal(off.status, 403);
  assert.equal(off.body.error, "shared_projects_disabled");
});

test("legacy recoverable invitation tokens remain readable in inbox and preview", async t => {
  const { env, db, request, login, createProject, invite, page } = createTestWorker(t);
  const owner = await login("legacy-owner@example.test");
  const recipient = await login("legacy-recipient@example.test");
  const projectId = await createProject(owner);
  const invitation = await invite(owner, projectId, "legacy-recipient@example.test");
  const legacy = createHmac("sha256", env.ACCOUNT_AUTH_SECRET)
    .update(JSON.stringify(["imba-project-invite-v1", owner.userId, invitation.invitationId, "legacy-recipient@example.test"]))
    .digest("base64url");
  await db.prepare("UPDATE imba_project_invitations SET token_hash=? WHERE user_id=? AND id=?")
    .bind(createHash("sha256").update(legacy).digest("hex"), owner.userId, invitation.invitationId).run();
  const inbox = await request("GET", "/context/project-inbox", { token: recipient.token });
  assert.equal(inbox.body.invitations.find(i => i.id === invitation.invitationId)?.token, legacy);
  assert.equal((await page(legacy)).status, 200);
  assert.equal((await request("POST", "/context/invitations/preview", { token: recipient.token, body: { token: legacy } })).status, 200);
});
