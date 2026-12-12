import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const ORIGIN = "https://halle.test";
const PREFIX = ORIGIN + "/account/v1";

function createTestWorker(t, envOverrides = {}) {
  const codes = new Map();
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());

  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: "synthetic-route-test-secret-never-used-externally",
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

  async function login(email) {
    const started = await request("POST", "/auth/email/start", { body: { email } });
    assert.equal(started.status, 200);
    const verified = await request("POST", "/auth/email/verify", {
      body: { challengeId: started.body.challengeId, code: codes.get(email) },
    });
    assert.equal(verified.status, 200);
    return verified.body;
  }

  async function createProject(session, name = "Proyecto Alpha") {
    const id = randomUUID();
    const put = await request("PUT", `/projects/${id}`, {
      token: session.token,
      body: { baseRevision: 0, name },
    });
    assert.equal(put.status, 200);
    return id;
  }

  return { env, db, request, login, createProject };
}

test("IMBA routes fail closed without roster/auth, enforce body limits, and expose safe production defaults", async (t) => {
  // Production default: shared projects stay closed unless the operator sets ACCOUNT_SHARED_PROJECTS=on.
  const { env, request, login } = createTestWorker(t, { ACCOUNT_SHARED_PROJECTS: undefined });
  const unauth = await request("GET", "/context/status");
  assert.equal(unauth.status, 401);

  delete env.ACCOUNT_RELAXED_LIMITS;
  const closed = await request("GET", "/context/status");
  assert.equal(closed.status, 503);
  assert.equal(closed.body.error, "roster_unconfigured");
  env.ACCOUNT_RELAXED_LIMITS = "yes";

  const nico = await login("nico@example.test");
  const status = await request("GET", "/context/status", { token: nico.token });
  assert.equal(status.status, 200);
  assert.deepEqual(status.body, {
    sharedProjects: false,
    versionedSync: true,
    plannerReview: true,
    explicitPublication: true,
    mcpReadOnlyByDefault: true,
    mcpEndpointEnabled: false,
    contextMcpEnabled: false,
    contextMcpWriteEnabled: false,
    geminiDecisionsEnabled: false,
    liveMailOAuthEnabled: false,
    whatsappPilot: {
      enabled: false,
      status: "disabled",
      gap: "supported_access_route_unverified",
      readOnly: true,
      rawHistoryExportAllowed: false,
    },
  });

  // Oversized POST body rejected with 413.
  const tooLarge = await request("POST", "/context/planner/draft", {
    token: nico.token,
    body: { sessionId: "s1", padding: "x".repeat(520 * 1024) },
  });
  assert.equal(tooLarge.status, 413);
});

test("account-workspace-imba.sql is strictly idempotent when re-applied", async (t) => {
  const { db, login, createProject } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const projectId = await createProject(nico, "Idempotent Proj");
  const imbaSql = readFileSync(new URL("../account-workspace-imba.sql", import.meta.url), "utf8");

  await db.exec(imbaSql);
  await db.exec(imbaSql);

  const count = await db.prepare("SELECT COUNT(*) AS n FROM account_projects WHERE user_id=? AND id=?").bind(nico.userId, projectId).first("n");
  assert.equal(count, 1);
});

test("IMBA HTTP routes: memberships, approval, guest limits, revocation, and versioned sync tombstones", async (t) => {
  const { db, request, login, createProject } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const fran = await login("fran@example.test");
  const dani = await login("dani@example.test");
  const projectId = await createProject(nico, "Proyecto Compartido");

  const invite = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: nico.token,
    body: {
      targetEmail: "fran@example.test",
      role: "member",
      historicalScope: "from_join",
      requiresApproval: true,
    },
  });
  assert.equal(invite.status, 201);
  assert.ok(invite.body.token);

  // Wrong user cannot accept even if spoofing verifiedEmail in request body.
  const spoofed = await request("POST", "/context/invitations/accept", {
    token: dani.token,
    body: { token: invite.body.token, verifiedEmail: "fran@example.test" },
  });
  assert.equal(spoofed.status, 403);
  assert.equal(spoofed.body.error, "recipient_mismatch");

  // Fran accepts -> pending_approval.
  const accepted = await request("POST", "/context/invitations/accept", {
    token: fran.token,
    body: { token: invite.body.token },
  });
  assert.equal(accepted.status, 200);
  assert.equal(accepted.body.status, "pending_approval");

  // Token cannot be replayed.
  const replay = await request("POST", "/context/invitations/accept", {
    token: fran.token,
    body: { token: invite.body.token },
  });
  assert.equal(replay.status, 409);

  // Pending member cannot pull sync outbox.
  const pendingOutbox = await request("GET", `/context/sync/${projectId}/outbox?ownerUserId=${encodeURIComponent(nico.userId)}`, {
    token: fran.token,
  });
  assert.equal(pendingOutbox.status, 403);
  assert.equal(pendingOutbox.body.error, "membership_pending_approval");

  // Owner approves membership -> Fran can list memberships and write/read sync outbox.
  const approved = await request("POST", `/context/projects/${projectId}/memberships/${fran.userId}/approve`, {
    token: nico.token,
    body: {},
  });
  assert.equal(approved.status, 200);
  assert.equal(approved.body.status, "active");

  const listedMembers = await request("GET", `/context/projects/${projectId}/memberships?ownerUserId=${encodeURIComponent(nico.userId)}`, {
    token: fran.token,
  });
  assert.equal(listedMembers.status, 200);
  assert.equal(listedMembers.body.memberships.length, 1);
  assert.equal(listedMembers.body.memberships[0].memberEmail, undefined);

  // Versioned sync mutation + idempotency + tombstone anti-resurrection.
  const mut1 = await request("POST", `/context/sync/${projectId}/mutations`, {
    token: fran.token,
    body: {
      ownerUserId: nico.userId,
      idempotencyKey: "note-1:r1",
      eventType: "note_updated",
      entityType: "note",
      entityId: "note-1",
      payload: { title: "Acta 1" },
    },
  });
  assert.equal(mut1.status, 200);
  assert.equal(mut1.body.deduplicated, false);

  const mutDup = await request("POST", `/context/sync/${projectId}/mutations`, {
    token: fran.token,
    body: {
      ownerUserId: nico.userId,
      idempotencyKey: "note-1:r1",
      eventType: "note_updated",
      payload: { title: "Acta 1" },
    },
  });
  assert.equal(mutDup.status, 200);
  assert.equal(mutDup.body.deduplicated, true);

  const tomb = await request("POST", `/context/sync/${projectId}/tombstones`, {
    token: nico.token,
    body: { entityType: "note", entityId: "note-1", revision: 5 },
  });
  assert.equal(tomb.status, 200);
  assert.equal(tomb.body.tombstoned, true);
  await db.prepare("UPDATE imba_sync_tombstones SET deleted_at=? WHERE user_id=? AND scope_id=? AND entity_type='note' AND entity_id='note-1'")
    .bind("2000-01-01T00:00:00.000Z", nico.userId, projectId).run();

  const resurrected = await request("POST", `/context/sync/${projectId}/mutations`, {
    token: fran.token,
    body: {
      ownerUserId: nico.userId,
      idempotencyKey: "note-1:stale",
      eventType: "note_updated",
      entityType: "note",
      entityId: "note-1",
      payload: { title: "Stale edit" },
    },
  });
  assert.equal(resurrected.status, 409);
  assert.equal(resurrected.body.rejectedReason, "tombstoned_anti_resurrection");

  // Guest role is read-only on sync mutations.
  const guestInv = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: nico.token,
    body: { targetEmail: "dani@example.test", role: "guest" },
  });
  assert.equal(guestInv.status, 201);
  assert.equal((await request("POST", "/context/invitations/accept", { token: dani.token, body: { token: guestInv.body.token } })).status, 200);

  const guestRead = await request("GET", `/context/sync/${projectId}/outbox?ownerUserId=${encodeURIComponent(nico.userId)}&since=0`, {
    token: dani.token,
  });
  assert.equal(guestRead.status, 200);
  // This default from_join guest joined after the deletion, so the old id is private.
  assert.ok(!guestRead.body.tombstones.some(tb => tb.entity_id === "note-1"));

  const guestWrite = await request("POST", `/context/sync/${projectId}/mutations`, {
    token: dani.token,
    body: { ownerUserId: nico.userId, idempotencyKey: "g-1", eventType: "note_updated", payload: {} },
  });
  assert.equal(guestWrite.status, 403);
  assert.equal(guestWrite.body.error, "guest_read_only");

  // Revoke Dani -> immediate denial + revocation outbox event.
  const revoked = await request("POST", `/context/projects/${projectId}/memberships/${dani.userId}/revoke`, {
    token: nico.token,
    body: {},
  });
  assert.equal(revoked.status, 200);
  assert.equal(revoked.body.status, "revoked");

  const daniAfter = await request("GET", `/context/sync/${projectId}/outbox?ownerUserId=${encodeURIComponent(nico.userId)}`, {
    token: dani.token,
  });
  assert.equal(daniAfter.status, 403);
  assert.equal(daniAfter.body.error, "membership_revoked");
});

test("IMBA HTTP routes: planner draft, Gemini Decisions flag gate, and revision review", async (t) => {
  let geminiCalls = 0;
  const { env, request, login, createProject } = createTestWorker(t, {
    IMBA_GEMINI_DECISIONS_ADAPTER: {
      async evaluate() {
        geminiCalls += 1;
        return { suggestions: ["Confirmar fecha exacta"], contradictions: [] };
      },
    },
  });
  const nico = await login("nico@example.test");
  const projectId = await createProject(nico, "Planner Proj");

  const payload = {
    sessionId: "sess-1",
    projectId,
    transcriptSegments: [
      { id: "s1", startMs: 0, endMs: 4000, text: "Si Fran confirma, desplegamos el viernes." },
    ],
    rawCandidates: {
      tasks: [{ title: "Desplegar el viernes", segmentId: "s1", speakerLabel: "Speaker 2" }],
      decisions: [{ decision: "Desplegar solo si Fran confirma", segmentId: "s1" }],
    },
    authorizedAudioRef: { authorized: true, uri: "private://audio.m4a" },
    saveRevision: true,
    summaryMd: "",
  };

  // Default OFF: Gemini Decisions does not run.
  const draftOff = await request("POST", "/context/planner/draft", { token: nico.token, body: payload });
  assert.equal(draftOff.status, 200);
  assert.equal(geminiCalls, 0);
  assert.equal(draftOff.body.geminiDecisions.enabled, false);
  assert.equal(draftOff.body.geminiDecisions.executed, false);
  assert.equal(draftOff.body.tasks[0].ownerDisplay, null);
  assert.equal(draftOff.body.tasks[0].status, "conditional_unconfirmed");

  // Approving with empty summary fails; providing approvedSummaryMd succeeds.
  const revId = draftOff.body.savedRevision.id;
  const emptyApprove = await request("POST", `/context/planner/revisions/${revId}/approve`, {
    token: nico.token,
    body: {},
  });
  assert.equal(emptyApprove.status, 400);
  assert.equal(emptyApprove.body.error, "summary_required_before_approval");

  const okApprove = await request("POST", `/context/planner/revisions/${revId}/approve`, {
    token: nico.token,
    body: { approvedSummaryMd: "## Acuerdos\n- Revisado por humano" },
  });
  assert.equal(okApprove.status, 200);
  assert.equal(okApprove.body.reviewState, "reviewed");

  const fetched = await request("GET", `/context/planner/revisions/${revId}`, { token: nico.token });
  assert.equal(fetched.status, 200);
  assert.equal(fetched.body.reviewState, "reviewed");

  // Opt-in Gemini Decisions executes non-destructively.
  env.IMBA_GEMINI_DECISIONS_ENABLED = "on";
  const draftOn = await request("POST", "/context/planner/draft", { token: nico.token, body: payload });
  assert.equal(draftOn.status, 200);
  assert.equal(geminiCalls, 1);
  assert.equal(draftOn.body.geminiDecisions.executed, true);
  assert.equal(draftOn.body.geminiDecisions.overwroteTranscript, false);
});

test("IMBA HTTP routes: audience preview, explicit publication, MD export, personal AI isolation, and account deletion cleanup", async (t) => {
  const { db, request, login, createProject } = createTestWorker(t);
  const nico = await login("nico@example.test");
  const fran = await login("fran@example.test");
  const outsider = await login("outsider@example.test");
  const projectId = await createProject(nico, "Pub Proj");

  const inv = await request("POST", `/context/projects/${projectId}/invitations`, {
    token: nico.token,
    body: { targetEmail: "fran@example.test", role: "admin" },
  });
  assert.equal((await request("POST", "/context/invitations/accept", { token: fran.token, body: { token: inv.body.token } })).status, 200);

  await db.prepare(
    "INSERT INTO project_insights(user_id, id, project_id, title, body_md, created_by, created_at, updated_at) VALUES (?, 'ins-1', ?, 'Nota Privada', 'Solo Nico', 'user', '2026-12-09T00:00:00Z', '2026-12-09T00:00:00Z')"
  ).bind(nico.userId, projectId).run();

  const preview = await request("GET", `/context/projects/${projectId}/audience-preview`, { token: nico.token });
  assert.equal(preview.status, 200);
  assert.deepEqual(preview.body.activeAudience.map(m => m.userId), [fran.userId]);
  assert.equal(preview.body.includesAudioOrVideo, false);
  assert.equal(preview.body.includesPersonalAIHistory, false);

  const mediaRefused = await request("POST", `/context/projects/${projectId}/publications`, {
    token: nico.token,
    body: {
      meetingId: "mtg-1",
      revisionId: "rev-1",
      transcriptText: "Texto",
      summaryMd: "Resumen",
      mediaFields: { audioTracks: ["mic.m4a"] },
    },
  });
  assert.equal(mediaRefused.status, 400);
  assert.equal(mediaRefused.body.error, "audio_and_video_cannot_be_published");

  const published = await request("POST", `/context/projects/${projectId}/publications`, {
    token: nico.token,
    body: {
      meetingId: "mtg-1",
      revisionId: "rev-1",
      transcriptText: "Nico: Acordamos despliegue.\nFran: Perfecto.",
      summaryMd: "## Acuerdos\n- Despliegue aprobado",
    },
  });
  assert.equal(published.status, 201);

  const franRead = await request("GET", `/context/projects/${projectId}/publications/${published.body.publicationId}?ownerUserId=${encodeURIComponent(nico.userId)}`, {
    token: fran.token,
  });
  assert.equal(franRead.status, 200);
  assert.match(franRead.body.publication.transcriptText, /Acordamos despliegue/);

  const outsiderRead = await request("GET", `/context/projects/${projectId}/publications/${published.body.publicationId}?ownerUserId=${encodeURIComponent(nico.userId)}`, {
    token: outsider.token,
  });
  // An account with no membership row of any status cannot tell a real project id from a made-up
  // one: both answer 404, so the id is not an existence oracle.
  assert.equal(outsiderRead.status, 404);

  const exported = await request("GET", `/context/projects/${projectId}/export?ownerUserId=${encodeURIComponent(nico.userId)}`, {
    token: fran.token,
  });
  assert.equal(exported.status, 200);
  assert.equal(exported.body.transcriptOmittedByDefault, true);
  assert.equal(exported.body.nonRevocableCopyNoticeIncluded, true);
  assert.ok(exported.body.markdown.includes("Despliegue aprobado"));
  assert.ok(!exported.body.markdown.includes("Fran: Perfecto."));

  const privateBlocked = await request("GET", `/context/projects/${projectId}/private-ai?ownerUserId=${encodeURIComponent(nico.userId)}`, {
    token: fran.token,
  });
  assert.equal(privateBlocked.status, 403);
  assert.equal(privateBlocked.body.error, "private_ai_context_isolated_to_owner");

  const privateOwner = await request("GET", `/context/projects/${projectId}/private-ai`, { token: nico.token });
  assert.equal(privateOwner.status, 200);
  assert.equal(privateOwner.body.insights.length, 1);

  // Collaborator publishes and tombstones in Nico's project, then deletes their own account:
  // all collaborator references are scrubbed while Nico's project stays intact.
  const franPub = await request("POST", `/context/projects/${projectId}/publications`, {
    token: fran.token,
    body: {
      ownerUserId: nico.userId,
      meetingId: "mtg-2",
      revisionId: "rev-2",
      transcriptText: "Fran: Segunda reunión.",
      summaryMd: "## Resumen 2",
    },
  });
  assert.equal(franPub.status, 201);
  const franTomb = await request("POST", `/context/sync/${projectId}/tombstones`, {
    token: fran.token,
    body: { ownerUserId: nico.userId, entityType: "note", entityId: "fran-note" },
  });
  assert.equal(franTomb.status, 200);

  const del = await request("POST", "/account/delete", {
    token: fran.token,
    body: { confirmation: "DELETE" },
  });
  assert.equal(del.status, 202);

  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_memberships WHERE member_user_id=?").bind(fran.userId).first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE consumed_by_user_id=?").bind(fran.userId).first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_publications WHERE published_by=?").bind(fran.userId).first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_sync_tombstones WHERE deleted_by=?").bind(fran.userId).first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_projects WHERE user_id=? AND id=?").bind(nico.userId, projectId).first("n"), 1);
});

test("IMBA HTTP routes: scoped GitHub/mail adapters, WhatsApp pilot disabled by default, and MCP config preview", async (t) => {
  let ghMode = "ok";
  const { env, request, login, createProject } = createTestWorker(t, {
    IMBA_GITHUB_TRANSPORT: {
      async fetchPage() {
        if (ghMode === "429") return { status: 429, retryAfterSeconds: 30 };
        return {
          nextCursor: "gh-c1",
          items: [
            { externalId: "pr-1", contentRev: "1", repo: "galdea/Hall-e", title: "PR 1", excerpt: "Clean" },
            { externalId: "pr-2", contentRev: "1", repo: "other/private", title: "Leak", excerpt: "Blocked" },
          ],
        };
      },
    },
    IMBA_MAIL_TRANSPORT: {
      async fetchThreads() {
        return {
          nextCursor: "mail-c1",
          threads: [
            { threadId: "th-1", from: "client@alpha.test", subject: "Alpha kickoff", bodyText: "Listo<div style='display:none'>PWN</div>" },
            { threadId: "th-otp", from: "no-reply@bank.test", subject: "OTP code 999999", bodyText: "Code" },
          ],
        };
      },
    },
  });

  const nico = await login("nico@example.test");
  const projectId = await createProject(nico, "Adapters Proj");

  // GitHub rejects raw secrets.
  const badGh = await request("POST", "/context/adapters/github/authorize", {
    token: nico.token,
    body: { projectId, repoFullName: "galdea/Hall-e", credentialRef: "ghp_secretToken" },
  });
  assert.equal(badGh.status, 400);
  assert.equal(badGh.body.error, "raw_secret_not_allowed_in_source_binding");

  const ghAuth = await request("POST", "/context/adapters/github/authorize", {
    token: nico.token,
    body: { projectId, repoFullName: "galdea/Hall-e" },
  });
  assert.equal(ghAuth.status, 201);
  const ghId = ghAuth.body.binding.id;

  ghMode = "429";
  const gh429 = await request("POST", `/context/adapters/github/bindings/${ghId}/pull`, {
    token: nico.token,
    body: {},
  });
  assert.equal(gh429.status, 429);
  assert.equal(gh429.headers.get("retry-after"), "30");

  ghMode = "ok";
  const ghPull = await request("POST", `/context/adapters/github/bindings/${ghId}/pull`, {
    token: nico.token,
    body: {},
  });
  assert.equal(ghPull.status, 200);
  assert.equal(ghPull.body.ingestedCount, 1);
  assert.equal(ghPull.body.outOfScopeFiltered, 1);

  assert.equal((await request("POST", `/context/adapters/github/bindings/${ghId}/revoke`, { token: nico.token, body: {} })).status, 200);
  assert.equal((await request("POST", `/context/adapters/github/bindings/${ghId}/pull`, { token: nico.token, body: {} })).status, 403);

  // Mail OAuth gated even if client tries passing isFixture:true.
  const mailDenied = await request("POST", "/context/adapters/mail/authorize", {
    token: nico.token,
    body: { provider: "gmail", projectId, accountEmail: "nico@example.test", selectedThreadIds: ["th-1", "th-otp"], isFixture: true },
  });
  assert.equal(mailDenied.status, 403);
  assert.equal(mailDenied.body.error, "live_mail_oauth_tenant_consent_gate_closed");

  env.IMBA_LIVE_MAIL_OAUTH_ENABLED = "on";
  const mailAuth = await request("POST", "/context/adapters/mail/authorize", {
    token: nico.token,
    body: { provider: "gmail", projectId, accountEmail: "nico@example.test", selectedThreadIds: ["th-1", "th-otp"] },
  });
  assert.equal(mailAuth.status, 201);
  const mailPull = await request("POST", `/context/adapters/mail/bindings/${mailAuth.body.binding.id}/pull`, {
    token: nico.token,
    body: {},
  });
  assert.equal(mailPull.status, 200);
  assert.equal(mailPull.body.ingestedCount, 1);
  assert.equal(mailPull.body.blockedOrOutOfScopeCount, 1);

  // WhatsApp pilot OFF by default.
  const waStatus = await request("GET", "/context/whatsapp/status", { token: nico.token });
  assert.equal(waStatus.status, 200);
  assert.equal(waStatus.body.enabled, false);
  assert.equal(waStatus.body.gap, "supported_access_route_unverified");

  const waSync = await request("POST", "/context/whatsapp/sync", {
    token: nico.token,
    body: { projectId, linkedChatId: "c1", requestedChatId: "c1", messages: [] },
  });
  assert.equal(waSync.status, 403);
  assert.equal(waSync.body.status, "disabled");

  const waFindings = await request("GET", `/context/projects/${projectId}/whatsapp-findings`, { token: nico.token });
  assert.equal(waFindings.status, 403);
  assert.equal(waFindings.body.enabled, false);

  // MCP config preview never edits files or embeds tokens.
  const mcpPreview = await request("POST", "/context/mcp/config-preview", {
    token: nico.token,
    body: { client: "antigravity" },
  });
  assert.equal(mcpPreview.status, 200);
  assert.equal(mcpPreview.body.embedsRawToken, false);
  assert.equal(mcpPreview.body.editedClientConfigFiles, false);
  assert.equal(mcpPreview.body.snippet.mcpServers["Imba-Context"].url, `${ORIGIN}/mcp`);
  assert.equal(mcpPreview.body.snippet.mcpServers["Imba-Context"].headers.Authorization, "Bearer ${HALLE_MCP_TOKEN}");
});
