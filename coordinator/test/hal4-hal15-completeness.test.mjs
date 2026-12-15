import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";
import { acceptInvitation, createInvitation, upsertSourceBinding } from "../src/imba-memberships.mjs";

const origin = "https://halle.test";
const apiPrefix = origin + "/account/v1";

function setupContextWorker(t, extraEnv = {}) {
  const codes = new Map();
  const env = {
    ACCOUNT_DB: openAccountDatabase(),
    ACCOUNT_AUTH_SECRET: "synthetic-fixture-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: origin,
    ACCOUNT_SHARED_PROJECTS: "on",
    ACCOUNT_MCP: "on",
    ACCOUNT_MAILER: {
      async fetch(_url, options) {
        const { email, code } = JSON.parse(options.body);
        codes.set(email, code);
        return new Response(null, { status: 204 });
      },
    },
    ...extraEnv,
  };
  t.after(() => env.ACCOUNT_DB.close());

  async function request(method, route, { token, body } = {}) {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) {
      headers.set("content-type", "application/json");
      body = JSON.stringify(body);
    }
    const res = await accountWorker.fetch(new Request(apiPrefix + route, { method, headers, body }), env);
    const text = await res.text();
    const ct = res.headers.get("content-type") || "";
    return { status: res.status, body: text && ct.includes("application/json") ? JSON.parse(text) : text || null };
  }

  async function login(email) {
    const start = await request("POST", "/auth/email/start", { body: { email } });
    const verify = await request("POST", "/auth/email/verify", {
      body: { challengeId: start.body.challengeId, code: codes.get(email) },
    });
    assert.equal(verify.status, 200);
    return verify.body;
  }

  async function createProject(user, name) {
    const projectId = randomUUID();
    const res = await request("PUT", `/projects/${projectId}`, {
      token: user.token,
      body: { name, baseRevision: 0, mutationId: randomUUID() },
    });
    assert.equal(res.status, 200);
    return projectId;
  }

  return { env, db: env.ACCOUNT_DB, request, login, createProject };
}

test("HAL-4: Publication audience-scoped listing, dedupe, revocation, and tombstone outbox invalidation", async t => {
  const { db, request, login, createProject } = setupContextWorker(t);
  const nico = await login("nico@example.test");
  const fran = await login("fran@example.test");
  const dani = await login("dani@example.test");
  const projectId = await createProject(nico, "Atlas");

  const invFran = await createInvitation(db, nico.userId, { projectId, targetEmail: "fran@example.test", role: "member", historicalScope: "full_project" });
  await acceptInvitation(db, { token: invFran.token, acceptingUserId: fran.userId, verifiedEmail: "fran@example.test" });
  const invDani = await createInvitation(db, nico.userId, { projectId, targetEmail: "dani@example.test", role: "member", historicalScope: "full_project" });
  await acceptInvitation(db, { token: invDani.token, acceptingUserId: dani.userId, verifiedEmail: "dani@example.test" });

  // Publish with audience restricted to Fran only + dedupe on retry.
  const pub1 = await request("POST", `/context/projects/${projectId}/publications`, {
    token: nico.token,
    body: {
      meetingId: "mtg-pub-1",
      revisionId: "rev-pub-1",
      transcriptText: "Nico: Solo para Fran.",
      summaryMd: "## Acuerdo\n- Compartido con Fran",
      audienceMemberIds: [fran.userId],
      dedupe: true,
    },
  });
  assert.equal(pub1.status, 201);

  const pubRetry = await request("POST", `/context/projects/${projectId}/publications`, {
    token: nico.token,
    body: {
      meetingId: "mtg-pub-1",
      revisionId: "rev-pub-1",
      transcriptText: "Nico: Solo para Fran.",
      summaryMd: "## Acuerdo\n- Compartido con Fran",
      audienceMemberIds: [fran.userId],
      dedupe: true,
    },
  });
  assert.equal(pubRetry.status, 200);
  assert.equal(pubRetry.body.deduplicated, true);
  assert.equal(pubRetry.body.publicationId, pub1.body.publicationId);

  // Audience-scoped listing: Fran sees it, Dani does NOT.
  const franList = await request("GET", `/context/projects/${projectId}/publications`, { token: fran.token });
  assert.equal(franList.status, 200);
  assert.equal(franList.body.publications.length, 1);

  const daniList = await request("GET", `/context/projects/${projectId}/publications`, { token: dani.token });
  assert.equal(daniList.status, 200);
  assert.equal(daniList.body.publications.length, 0);

  // Revoke publication -> disappears from list & read, emits tombstone + outbox invalidation.
  const revoked = await request("POST", `/context/projects/${projectId}/publications/${pub1.body.publicationId}/revoke`, {
    token: nico.token,
    body: {},
  });
  assert.equal(revoked.status, 200);
  assert.equal(revoked.body.revoked, true);

  assert.equal((await request("GET", `/context/projects/${projectId}/publications`, { token: fran.token })).body.publications.length, 0);
  assert.equal((await request("GET", `/context/projects/${projectId}/publications/${pub1.body.publicationId}`, { token: fran.token })).status, 404);

  const outbox = await request("GET", `/context/sync/${projectId}/outbox?since=0`, { token: fran.token });
  assert.equal(outbox.status, 200);
  assert.ok(outbox.body.tombstones.some(tb => tb.entity_type === "publication" && tb.entity_id === pub1.body.publicationId));
  assert.ok(outbox.body.events.some(ev => ev.event_type === "publication_revoked" && ev.payload.publicationId === pub1.body.publicationId));
});

test("HAL-4: Evidence queries/revocation, ContextRevision dedupe/concurrency/tombstones, and outbox bounded resume + ack", async t => {
  const { db, request, login, createProject } = setupContextWorker(t, {
    IMBA_GITHUB_TRANSPORT: {
      async fetchPage() {
        return {
          nextCursor: "c1",
          items: [
            { externalId: "pr-9", contentRev: "1", repo: "galdea/Hall-e", title: "PR 9", excerpt: "Evidence body", observedAt: "2026-12-10T10:00:00Z" },
          ],
        };
      },
    },
  });
  const nico = await login("nico@example.test");
  const fran = await login("fran@example.test");
  const projectId = await createProject(nico, "SyncProj");

  const inv = await createInvitation(db, nico.userId, { projectId, targetEmail: "fran@example.test", role: "member", historicalScope: "full_project" });
  await acceptInvitation(db, { token: inv.token, acceptingUserId: fran.userId, verifiedEmail: "fran@example.test" });

  // Pull GitHub evidence (private by default) -> owner sees it, collaborator does not until shared.
  const gh = await request("POST", "/context/adapters/github/authorize", {
    token: nico.token,
    body: { projectId, repoFullName: "galdea/Hall-e" },
  });
  await request("POST", `/context/adapters/github/bindings/${gh.body.binding.id}/pull`, { token: nico.token, body: {} });

  const ownerEv = await request("GET", `/context/projects/${projectId}/evidence`, { token: nico.token });
  assert.equal(ownerEv.status, 200);
  assert.equal(ownerEv.body.evidence.length, 1);
  assert.equal((await request("GET", `/context/projects/${projectId}/evidence`, { token: fran.token })).body.evidence.length, 0);

  // Revoke evidence item -> hidden from owner & tombstoned.
  const evId = ownerEv.body.evidence[0].id;
  const revEv = await request("POST", `/context/projects/${projectId}/evidence/${evId}/revoke`, { token: nico.token, body: {} });
  assert.equal(revEv.status, 200);
  assert.equal((await request("GET", `/context/projects/${projectId}/evidence`, { token: nico.token })).body.evidence.length, 0);

  // ContextRevision dedupe, optimistic expectedRevision, listing, and tombstone anti-resurrection.
  const rev1 = await request("POST", "/context/planner/revisions", {
    token: nico.token,
    body: { projectId, sessionId: "sess-1", transcriptRev: 1, stage: "draft", summaryMd: "Borrador", dedupe: true },
  });
  assert.equal(rev1.status, 201);
  const rev1Dup = await request("POST", "/context/planner/revisions", {
    token: nico.token,
    body: { projectId, sessionId: "sess-1", transcriptRev: 1, stage: "draft", summaryMd: "Borrador", dedupe: true },
  });
  assert.equal(rev1Dup.status, 200);
  assert.equal(rev1Dup.body.deduplicated, true);
  assert.equal(rev1Dup.body.id, rev1.body.id);

  // Wrong expectedRevision fails with 409.
  const conflict = await request("POST", `/context/planner/revisions/${rev1.body.id}/approve`, {
    token: nico.token,
    body: { expectedRevision: 99 },
  });
  assert.equal(conflict.status, 409);
  assert.equal(conflict.body.error, "revision_conflict");

  assert.equal((await request("GET", `/context/projects/${projectId}/revisions`, { token: fran.token })).body.revisions.length, 1);

  // Revoke revision -> tombstoned -> approve cannot resurrect it.
  const revRevoke = await request("POST", `/context/planner/revisions/${rev1.body.id}/revoke`, { token: nico.token, body: {} });
  assert.equal(revRevoke.status, 200);
  assert.equal((await request("GET", `/context/projects/${projectId}/revisions`, { token: fran.token })).body.revisions.length, 0);
  const resurrect = await request("POST", `/context/planner/revisions/${rev1.body.id}/approve`, {
    token: nico.token,
    body: { approvedSummaryMd: "Resurrected" },
  });
  assert.equal(resurrect.status, 409);
  assert.equal(resurrect.body.error, "tombstoned_anti_resurrection");

  // Offline/resume bounded outbox paging + ack.
  for (let i = 1; i <= 3; i++) {
    await request("POST", `/context/sync/${projectId}/mutations`, {
      token: nico.token,
      body: { idempotencyKey: `m-${i}`, eventType: "note_updated", payload: { i } },
    });
  }
  const page1 = await request("GET", `/context/sync/${projectId}/outbox?since=0&limit=2`, { token: fran.token });
  assert.equal(page1.status, 200);
  assert.equal(page1.body.events.length, 2);
  assert.equal(page1.body.hasMore, true);

  const page2 = await request("GET", `/context/sync/${projectId}/outbox?since=${page1.body.nextSinceRevision}&limit=10`, { token: fran.token });
  assert.equal(page2.status, 200);
  assert.equal(page2.body.hasMore, false);
  assert.ok(page2.body.events.length >= 1);

  const ack = await request("POST", `/context/sync/${projectId}/ack`, {
    token: nico.token,
    body: { upToRevision: page2.body.latestRevision },
  });
  assert.equal(ack.status, 200);
  assert.ok(ack.body.ackedCount >= 3);
});

test("HAL-15: mail discover gate/filtering, binding list/status without token leakage, and expanded secret rejection", async t => {
  const { db, request, login, createProject } = setupContextWorker(t);
  const nico = await login("nico@example.test");
  const projectId = await createProject(nico, "MailProj");

  // Reject expanded secret prefixes in source bindings.
  for (const badSecret of ["github_pat_123456", "ghu_abcdef", "AIzaSySecretKey", "Basic dXNlcjpwYXNz"]) {
    await assert.rejects(
      () => upsertSourceBinding(db, nico.userId, {
        projectId,
        adapter: "github",
        externalResourceId: "galdea/Hall-e",
        scope: "repo_read",
        credentialRef: badSecret,
      }),
      /raw_secret_not_allowed_in_source_binding/
    );
  }

  // Mail discover fails closed when IMBA_LIVE_MAIL_OAUTH_ENABLED is off.
  const deniedDiscover = await request("POST", "/context/adapters/mail/discover", {
    token: nico.token,
    body: { candidates: [{ threadId: "t1", subject: "Alpha" }] },
  });
  assert.equal(deniedDiscover.status, 403);
  assert.equal(deniedDiscover.body.error, "live_mail_oauth_tenant_consent_gate_closed");

  // With gate open, mail discover classifies candidates and never leaks tokens.
  const envWithMail = { IMBA_LIVE_MAIL_OAUTH_ENABLED: "on" };
  const openRes = await (async () => {
    const headers = new Headers({ authorization: `Bearer ${nico.token}`, "content-type": "application/json" });
    const res = await accountWorker.fetch(new Request(`${apiPrefix}/context/adapters/mail/discover`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        candidates: [
          { provider: "gmail", accountEmail: "nico@example.test", threadId: "t-work", from: "client@alpha.test", subject: "Alpha milestone", accessToken: "ya29.leak" },
          { provider: "gmail", accountEmail: "nico@example.test", threadId: "t-otp", from: "no-reply@bank.test", subject: "Your OTP code 123456" },
        ],
      }),
    }), { ...{ ACCOUNT_DB: db, ACCOUNT_AUTH_SECRET: "synthetic-fixture-secret-never-used-externally", ACCOUNT_RELAXED_LIMITS: "yes", ACCOUNT_PUBLIC_ORIGIN: origin, ACCOUNT_SHARED_PROJECTS: "on" }, ...envWithMail });
    return { status: res.status, body: await res.json() };
  })();
  assert.equal(openRes.status, 200);
  assert.equal(openRes.body.candidates.length, 2);
  assert.equal(openRes.body.candidates[0].eligible, true);
  assert.equal(openRes.body.candidates[1].eligible, false);
  assert.equal(JSON.stringify(openRes.body).includes("ya29.leak"), false);

  // Authorize GitHub binding and list bindings -> hasCredentialRef true, credential_ref never leaked.
  const ghAuth = await request("POST", "/context/adapters/github/authorize", {
    token: nico.token,
    body: { projectId, repoFullName: "galdea/Hall-e", credentialRef: "opaque-install-ref-1" },
  });
  assert.equal(ghAuth.status, 201);
  const bindingsList = await request("GET", `/context/adapters/bindings?projectId=${encodeURIComponent(projectId)}`, { token: nico.token });
  assert.equal(bindingsList.status, 200);
  assert.equal(bindingsList.body.bindings.length, 1);
  assert.equal(bindingsList.body.bindings[0].hasCredentialRef, true);
  assert.equal(JSON.stringify(bindingsList.body).includes("opaque-install-ref-1"), false);
});
