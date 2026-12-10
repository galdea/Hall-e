import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { sharedProjectsEnabled } from "../src/account-features.mjs";
import { leaveProject, revokeMembership } from "../src/imba-memberships.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const ORIGIN = "https://halle.test";
const PREFIX = ORIGIN + "/account/v1";

function createTestEnv(t, envOverrides = {}) {
  const codes = new Map();
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());

  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: "synthetic-phase3-offboarding-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: ORIGIN,
    ACCOUNT_DELETION_ENABLED: "yes",
    ACCOUNT_SHARE_LINKS: "on",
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

  async function request(method, path, { token, body, absolutePath = null } = {}) {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) headers.set("content-type", "application/json");
    const targetUrl = absolutePath ? ORIGIN + absolutePath : PREFIX + path;
    const response = await accountWorker.fetch(
      new Request(targetUrl, {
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

  async function createProject(session, name) {
    const id = randomUUID();
    const put = await request("PUT", `/projects/${id}`, {
      token: session.token,
      body: { baseRevision: 0, name },
    });
    assert.equal(put.status, 200);
    return id;
  }

  let meetingSeq = 0;
  async function createMeetingWithShare(session, title, transcript) {
    meetingSeq += 1;
    const meetingId = randomUUID();
    const recordingId = randomUUID();
    const day = String(meetingSeq).padStart(2, "0");
    const putMeeting = await request("PUT", `/meetings/${meetingId}`, {
      token: session.token,
      body: {
        mutationId: randomUUID(),
        baseRevision: 0,
        title,
        startAt: `2026-03-${day}T10:00:00.000Z`,
        endAt: `2026-03-${day}T10:30:00.000Z`,
      },
    });
    assert.equal(putMeeting.status, 200);

    const imp = await request("PUT", `/meetings/${meetingId}/imports/${recordingId}`, {
      token: session.token,
      body: { transcript, consent: true },
    });
    assert.equal(imp.status, 200);

    const share = await request("POST", `/meetings/${meetingId}/recordings/${recordingId}/shares`, {
      token: session.token,
      body: { expiresInDays: 7 },
    });
    assert.equal(share.status, 200);
    const sharePath = new URL(share.body.url).pathname;
    return { meetingId, recordingId, shareId: share.body.shareId, sharePath };
  }

  return { env, db, request, rpc, login, mintAgentToken, createProject, createMeetingWithShare };
}

test("Phase 3: sharedProjectsEnabled feature flag is OFF by default and exposed in session.features.sharedProjects", async (t) => {
  const { env, request, login } = createTestEnv(t);
  assert.equal(sharedProjectsEnabled(env), false);

  const user = await login("flag-user@org.test");
  const sessionOff = await request("GET", "/auth/session", { token: user.token });
  assert.equal(sessionOff.status, 200);
  assert.equal(sessionOff.body.features.sharedProjects, false);

  env.ACCOUNT_SHARED_PROJECTS = "on";
  assert.equal(sharedProjectsEnabled(env), true);
  const sessionOn = await request("GET", "/auth/session", { token: user.token });
  assert.equal(sessionOn.status, 200);
  assert.equal(sessionOn.body.features.sharedProjects, true);
});

test("Phase 3: offboardMember revokes project /s/* links, emits purgeCaches outbox, blocks reads/sync/MCP, and preserves team + own meetings", async (t) => {
  const { env, db, request, rpc, login, mintAgentToken, createProject, createMeetingWithShare } = createTestEnv(t, {
    ACCOUNT_SHARED_PROJECTS: "on",
  });

  const owner = await login("owner@org-alpha.test");
  const coAdmin = await login("coadmin@org-alpha.test");
  const departing = await login("departing@org-alpha.test");
  const projectId = await createProject(owner, "Team Workspace");

  // Invite co-admin and departing member.
  for (const [sess, email, role] of [
    [coAdmin, "coadmin@org-alpha.test", "admin"],
    [departing, "departing@org-alpha.test", "member"],
  ]) {
    const inv = await request("POST", `/context/projects/${projectId}/invitations`, {
      token: owner.token,
      body: { targetEmail: email, role, historicalScope: "full_project" },
    });
    assert.equal(inv.status, 201);
    const acc = await request("POST", "/context/invitations/accept", {
      token: sess.token,
      body: { token: inv.body.token },
    });
    assert.equal(acc.status, 200);
  }

  // Departing member has:
  // (a) a personal meeting published to the shared project with a /s/<token> share link
  // (b) a private personal meeting NOT associated with the project with its own /s/<token> share link
  const sharedMtg = await createMeetingWithShare(
    departing,
    "Shared Architecture Review",
    "Departing member transcript for shared project",
  );
  const personalMtg = await createMeetingWithShare(
    departing,
    "Private Doctor Appointment",
    "Personal private transcript not shared with any team",
  );

  // Publish sharedMtg to the shared project and create epistemic items authored by departing member.
  const pub = await request("POST", `/context/projects/${projectId}/publications`, {
    token: departing.token,
    body: {
      ownerUserId: owner.userId,
      meetingId: sharedMtg.meetingId,
      revisionId: "rev-shared-1",
      transcriptText: "Departing member transcript for shared project",
      summaryMd: "## Shared Review\n- Agreed on deployment pipeline.",
    },
  });
  assert.equal(pub.status, 201);

  const decision = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: departing.token,
    body: {
      ownerUserId: owner.userId,
      artifactKind: "technical_decision",
      claimStatus: "accepted",
      title: "Use immutable container tags",
      sourceType: "meeting",
      sourceId: sharedMtg.meetingId,
      excerptQuote: "Publicamos tags inmutables en CI",
    },
  });
  assert.equal(decision.status, 201);

  // Verify both /s/<token> links work BEFORE offboarding.
  assert.equal((await request("GET", "", { absolutePath: sharedMtg.sharePath })).status, 200);
  assert.equal((await request("GET", "", { absolutePath: personalMtg.sharePath })).status, 200);

  // Mint MCP agent token for departing member and verify pre-offboard access works.
  const depMcpToken = await mintAgentToken(departing, "Departing Agent");
  const preMcp = await rpc("get_project_context", { project: projectId }, { token: depMcpToken });
  assert.equal(preMcp.result.isError, false);

  // Offboard departing member via HTTP route.
  const offboarded = await request("POST", `/context/projects/${projectId}/offboard`, {
    token: owner.token,
    body: { memberUserId: departing.userId },
  });
  assert.equal(offboarded.status, 200);
  assert.equal(offboarded.body.status, "revoked");
  assert.equal(offboarded.body.purgeCaches, true);
  assert.equal(offboarded.body.revokedProjectId, projectId);
  assert.deepEqual(offboarded.body.revokedShareTokens, [sharedMtg.shareId]);

  // 1. Old /s/<token> for project-associated meeting now answers 404; personal /s/<token> stays 200!
  assert.equal((await request("GET", "", { absolutePath: sharedMtg.sharePath })).status, 404);
  assert.equal((await request("GET", "", { absolutePath: personalMtg.sharePath })).status, 200);

  // 2. Outbox for owner/team has membership_revoked event with purgeCaches: true, revokedProjectId, revokedShareTokens.
  const ownerOutbox = await request("GET", `/context/sync/${projectId}/outbox?since=0`, { token: owner.token });
  assert.equal(ownerOutbox.status, 200);
  const revokeEv = ownerOutbox.body.events.find(e => e.event_type === "membership_revoked" && e.payload?.memberUserId === departing.userId);
  assert.ok(revokeEv);
  assert.equal(revokeEv.payload.purgeCaches, true);
  assert.equal(revokeEv.payload.revokedProjectId, projectId);
  assert.deepEqual(revokeEv.payload.revokedShareTokens, [sharedMtg.shareId]);

  // 3. Subsequent reads/sync/outbox for departing user return 403 { error: "membership_revoked", purgeCaches: true, projectId }.
  for (const path of [
    `/context/projects/${projectId}/bundle?ownerUserId=${owner.userId}`,
    `/context/projects/${projectId}/context-items?ownerUserId=${owner.userId}`,
    `/context/projects/${projectId}/export?ownerUserId=${owner.userId}`,
    `/context/sync/${projectId}/outbox?ownerUserId=${owner.userId}&since=0`,
  ]) {
    const res = await request("GET", path, { token: departing.token });
    assert.equal(res.status, 403, `Expected 403 for ${path}`);
    assert.equal(res.body.error, "membership_revoked");
    assert.equal(res.body.purgeCaches, true);
    assert.equal(res.body.projectId, projectId);
  }

  // 4. MCP denies project access for departing user (membership_revoked) while preserving own personal meetings.
  const depProjects = JSON.parse((await rpc("list_projects", {}, { token: depMcpToken })).result.content[0].text);
  assert.equal(depProjects.projects.some(p => p.projectId === projectId), false);

  for (const [tool, args] of [
    ["get_project_context", { project: projectId }],
    ["list_project_context_items", { project: projectId }],
    ["list_meetings", { project: projectId }],
    ["search_transcripts", { query: "pipeline", project: projectId }],
    ["get_transcript", { meetingId: randomUUID() }],
  ]) {
    const r = await rpc(tool, args, { token: depMcpToken });
    assert.equal(r.result.isError, true, `Expected error on ${tool}`);
  }
  const mcpRevokedCtx = await rpc("get_project_context", { project: projectId }, { token: depMcpToken });
  assert.match(mcpRevokedCtx.result.content[0].text, /membership_revoked/);

  const mcpRevokedMeetings = await rpc("list_meetings", { project: projectId }, { token: depMcpToken });
  assert.match(mcpRevokedMeetings.result.content[0].text, /membership_revoked/);

  // 5. Departing user retains all their own `account_meetings` via HTTP and MCP (zero access to third-party data).
  const ownMeetingsHttp = await request("GET", "/meetings?transcripts=lazy", { token: departing.token });
  assert.equal(ownMeetingsHttp.status, 200);
  const ownIds = ownMeetingsHttp.body.meetings.map(m => m.id);
  assert.ok(ownIds.includes(sharedMtg.meetingId));
  assert.ok(ownIds.includes(personalMtg.meetingId));

  const ownMcpMeetings = JSON.parse((await rpc("list_meetings", {}, { token: depMcpToken })).result.content[0].text);
  assert.ok(ownMcpMeetings.meetings.some(m => m.meetingId === personalMtg.meetingId));

  const ownTranscript = await rpc("get_transcript", { meetingId: personalMtg.meetingId }, { token: depMcpToken });
  assert.equal(ownTranscript.result.isError, false);
  assert.ok(ownTranscript.result.content[0].text.includes("Personal private transcript"));

  // 6. Team (owner & coAdmin) retains all prior publications & epistemic decisions of departing user intact!
  const teamBundle = await request("GET", `/context/projects/${projectId}/bundle`, { token: coAdmin.token });
  assert.equal(teamBundle.status, 200);
  assert.equal(teamBundle.body.publicationsCount, 1);
  assert.equal(teamBundle.body.technical_decisions.length, 1);
  assert.equal(teamBundle.body.technical_decisions[0].title, "Use immutable container tags");

  const teamPub = await request("GET", `/context/projects/${projectId}/publications/${pub.body.publicationId}`, {
    token: owner.token,
  });
  assert.equal(teamPub.status, 200);

  // 7. Last-admin invariant blocks offboarding coAdmin if owner tries to leave as sole remaining admin.
  // First revoke coAdmin using revokeMembership -> succeeds because owner remains.
  const revCo = await revokeMembership(db, owner.userId, { projectId, memberUserId: coAdmin.userId });
  assert.equal(revCo.ok, true);
  assert.equal(revCo.purgeCaches, true);

  // Add a non-admin member; now owner is the last admin -> offboard / leaveProject MUST return 409 last_admin_required.
  const regular = await login("regular@org-alpha.test");
  const regInv = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: owner.token,
    body: { targetEmail: "regular@org-alpha.test", role: "member", historicalScope: "full_project" },
  });
  await request("POST", "/context/invitations/accept", { token: regular.token, body: { token: regInv.body.token } });

  const lastAdminOffboard = await request("POST", `/context/projects/${projectId}/offboard`, {
    token: owner.token,
    body: { memberUserId: owner.userId },
  });
  assert.equal(lastAdminOffboard.status, 409);
  assert.equal(lastAdminOffboard.body.error, "last_admin_required");

  const lastAdminLeave = await leaveProject(db, owner.userId, { projectId });
  assert.equal(lastAdminLeave.ok, false);
  assert.equal(lastAdminLeave.status, 409);
  assert.equal(lastAdminLeave.error, "last_admin_required");
});

test("Phase 3: owner offboard with surviving co-admin re-links ownership, revokes owner /s/* project shares, and preserves team corpus", async (t) => {
  const { request, rpc, login, mintAgentToken, createProject, createMeetingWithShare } = createTestEnv(t, {
    ACCOUNT_SHARED_PROJECTS: "on",
  });

  const owner = await login("a-owner@org-beta.test");
  const coAdmin = await login("b-admin@org-beta.test");
  const projectId = await createProject(owner, "Surviving Beta");

  const inv = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: owner.token,
    body: { targetEmail: "b-admin@org-beta.test", role: "admin", historicalScope: "full_project" },
  });
  await request("POST", "/context/invitations/accept", { token: coAdmin.token, body: { token: inv.body.token } });

  const ownerMtg = await createMeetingWithShare(owner, "Kickoff", "Kickoff transcript");
  await request("POST", `/context/projects/${projectId}/publications`, {
    token: owner.token,
    body: {
      meetingId: ownerMtg.meetingId,
      revisionId: "rev-kickoff",
      transcriptText: "Kickoff transcript",
      summaryMd: "## Kickoff\n- Started.",
    },
  });
  await request("POST", `/context/projects/${projectId}/context-items`, {
    token: owner.token,
    body: {
      artifactKind: "technical_evidence",
      claimStatus: "implemented_verified",
      title: "Initial repo setup",
      sourceType: "github",
      sourceId: "commit-1",
      sourceRef: "commit:111aaa",
      repoFullName: "org-beta/app",
      excerptQuote: "Initialized project skeleton",
    },
  });

  const ownerMcp = await mintAgentToken(owner, "Owner Agent");

  // Owner offboards themselves while coAdmin survives.
  const ownerOffboard = await request("POST", `/context/projects/${projectId}/offboard`, {
    token: owner.token,
    body: {},
  });
  assert.equal(ownerOffboard.status, 200);
  assert.equal(ownerOffboard.body.ownerUserId, coAdmin.userId);
  assert.deepEqual(ownerOffboard.body.revokedShareTokens, [ownerMtg.shareId]);

  // Owner's project /s/<token> share is now 404.
  assert.equal((await request("GET", "", { absolutePath: ownerMtg.sharePath })).status, 404);

  // Owner is blocked across HTTP and MCP with membership_revoked + purgeCaches: true.
  const ownerOutbox = await request("GET", `/context/sync/${projectId}/outbox?since=0`, { token: owner.token });
  assert.equal(ownerOutbox.status, 403);
  assert.equal(ownerOutbox.body.error, "membership_revoked");
  assert.equal(ownerOutbox.body.purgeCaches, true);

  const ownerMcpCall = await rpc("list_project_context_items", { project: projectId }, { token: ownerMcp });
  assert.equal(ownerMcpCall.result.isError, true);
  assert.match(ownerMcpCall.result.content[0].text, /membership_revoked/);

  // Co-admin now owns the project and retains all publications & technical_evidence.
  const coAdminBundle = await request("GET", `/context/projects/${projectId}/bundle`, { token: coAdmin.token });
  assert.equal(coAdminBundle.status, 200);
  assert.equal(coAdminBundle.body.ownerUserId, coAdmin.userId);
  assert.equal(coAdminBundle.body.publicationsCount, 1);
  assert.equal(coAdminBundle.body.implementationVerified, true);
  assert.equal(coAdminBundle.body.technical_evidence.length, 1);
});
