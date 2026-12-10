import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { ensureImbaSchema } from "../src/imba-authz.mjs";
import { autoPublishProjectMeetingIfEnabled, classifyCalendarAudience } from "../src/imba-publication.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const ORIGIN = "https://halle.test";
const PREFIX = ORIGIN + "/account/v1";

function createTestEnv(t, envOverrides = {}) {
  const codes = new Map();
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());

  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: "synthetic-phase2-epistemic-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: ORIGIN,
    ACCOUNT_DELETION_ENABLED: "yes",
    ACCOUNT_MCP: "on",
    ACCOUNT_CONTEXT_MCP: "on",
    ACCOUNT_CONTEXT_MCP_WRITE: "on",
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

  async function inviteAndJoin(ownerSession, projectId, targetSession, targetEmail, opts = {}) {
    const inv = await request("POST", `/context/projects/${projectId}/invitations`, {
      token: ownerSession.token,
      body: {
        targetEmail,
        role: opts.role ?? "member",
        historicalScope: opts.historicalScope ?? "full_project",
        historyCutoffAt: opts.historyCutoffAt ?? null,
        explicitItemIds: opts.explicitItemIds ?? [],
      },
    });
    assert.equal(inv.status, 201);
    const acc = await request("POST", "/context/invitations/accept", {
      token: targetSession.token,
      body: { token: inv.body.token },
    });
    assert.equal(acc.status, 200);
    return acc.body;
  }

  return { env, db, request, rpc, login, mintAgentToken, createProject, inviteAndJoin };
}

test("Phase 2: ensureImbaSchema idempotently adds epistemic, auto-share, and meeting visibility tables", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());

  await db.exec(`
    DROP TABLE IF EXISTS imba_context_items;
    DROP TABLE IF EXISTS imba_project_auto_share;
    DROP TABLE IF EXISTS imba_meeting_visibility;
  `);

  await ensureImbaSchema(db);
  await ensureImbaSchema(db);

  const tables = (await db.prepare(
    "SELECT name FROM sqlite_schema WHERE type='table' AND name IN ('imba_context_items', 'imba_project_auto_share', 'imba_meeting_visibility')"
  ).all()).results.map(r => r.name).sort();
  assert.deepEqual(tables, ["imba_context_items", "imba_meeting_visibility", "imba_project_auto_share"]);
});

test("Phase 2: epistemic hierarchy enforces citations, interview hard rule, versioning, scope/visibility filtering, and 3-block delivery", async (t) => {
  const { db, request, rpc, login, mintAgentToken, createProject, inviteAndJoin } = createTestEnv(t);
  const owner = await login("owner@org-one.test");
  const memberJoin = await login("join@org-one.test");
  const guestSubset = await login("guest@org-one.test");
  const projectId = await createProject(owner, "Epistemic Project");

  // 1. Missing citation fields rejected with 400.
  const noCitation = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: owner.token,
    body: {
      artifactKind: "stakeholder_interview",
      claimStatus: "observed_need",
      title: "Need offline sync",
      sourceType: "meeting",
      sourceId: "mtg-1",
      excerptQuote: "",
    },
  });
  assert.equal(noCitation.status, 400);
  assert.equal(noCitation.body.error, "citation_fields_required");

  // 2. Stakeholder interview can NEVER be marked implemented_verified, pr_open, or accepted.
  for (const forbiddenStatus of ["implemented_verified", "pr_open", "accepted"]) {
    const badInterview = await request("POST", `/context/projects/${projectId}/context-items`, {
      token: owner.token,
      body: {
        artifactKind: "stakeholder_interview",
        claimStatus: forbiddenStatus,
        title: "Stakeholder wants feature X",
        sourceType: "meeting",
        sourceId: "mtg-pre",
        excerptQuote: "Queremos exportar facturas automáticamente",
        occurredAt: "2026-01-10T10:00:00Z",
      },
    });
    assert.equal(badInterview.status, 400);
    assert.equal(badInterview.body.error, "stakeholder_interview_cannot_be_implemented_or_closed_decision");
  }

  // 3. Create pre-join stakeholder interview (observed_need) and private_draft item.
  const interviewPre = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: owner.token,
    body: {
      id: "int-pre",
      artifactKind: "stakeholder_interview",
      claimStatus: "observed_need",
      title: "Stakeholder needs invoice export",
      sourceType: "meeting",
      sourceId: "mtg-pre",
      excerptQuote: "Necesitamos exportar facturas mensuales en PDF",
      occurredAt: "2026-01-10T10:00:00Z",
    },
  });
  assert.equal(interviewPre.status, 201);
  assert.equal(interviewPre.body.item.isImplementationVerified, false);
  assert.equal(interviewPre.body.item.isClosedDecision, false);

  const privateDraft = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: owner.token,
    body: {
      id: "draft-hidden",
      artifactKind: "technical_decision",
      claimStatus: "hypothesis",
      title: "Private architecture draft",
      sourceType: "meeting",
      sourceId: "mtg-post",
      excerptQuote: "Borrador interno sin validar",
      occurredAt: "2026-02-10T10:00:00Z",
      visibility: "private_draft",
    },
  });
  assert.equal(privateDraft.status, 201);

  // 4. Create post-join interview + decision addressing interview + superseding decision.
  const interviewPost = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: owner.token,
    body: {
      id: "int-post",
      artifactKind: "stakeholder_interview",
      claimStatus: "observed_need",
      title: "Stakeholder needs CSV export",
      sourceType: "meeting",
      sourceId: "mtg-post",
      excerptQuote: "También necesitamos CSV para contabilidad",
      occurredAt: "2026-02-05T10:00:00Z",
    },
  });
  assert.equal(interviewPost.status, 201);

  const decV1 = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: owner.token,
    body: {
      id: "dec-v1",
      artifactKind: "technical_decision",
      claimStatus: "proposed",
      title: "Generate CSV synchronously in worker",
      addressesItemId: "int-post",
      sourceType: "meeting",
      sourceId: "mtg-post",
      excerptQuote: "Propuesta inicial: generar CSV inline",
      occurredAt: "2026-02-06T10:00:00Z",
    },
  });
  assert.equal(decV1.status, 201);

  const decV2 = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: owner.token,
    body: {
      id: "dec-v2",
      artifactKind: "technical_decision",
      claimStatus: "accepted",
      title: "Stream CSV export from R2 signed job",
      addressesItemId: "int-post",
      supersedesItemId: "dec-v1",
      sourceType: "meeting",
      sourceId: "mtg-post",
      excerptQuote: "Decidido: streaming desde R2 para archivos grandes",
      occurredAt: "2026-02-07T10:00:00Z",
    },
  });
  assert.equal(decV2.status, 201);
  assert.equal(decV2.body.item.supersedesItemId, "dec-v1");
  assert.equal(decV2.body.item.addressesItemId, "int-post");

  // dec-v1 automatically transitioned to superseded with revision 2.
  const decV1Row = await db.prepare("SELECT claim_status, revision FROM imba_context_items WHERE id='dec-v1'").first();
  assert.equal(decV1Row.claim_status, "superseded");
  assert.equal(decV1Row.revision, 2);

  // 5. Before any technical_evidence exists: implementationVerified MUST be false across HTTP, bundle, and MCP!
  const itemsRes = await request("GET", `/context/projects/${projectId}/context-items`, { token: owner.token });
  assert.equal(itemsRes.status, 200);
  assert.equal(itemsRes.body.implementationVerified, false);
  assert.equal(itemsRes.body.technical_evidence.length, 0);
  assert.equal(itemsRes.body.technical_decisions.length, 2);
  assert.equal(itemsRes.body.stakeholder_interviews.length, 2);
  assert.ok(!itemsRes.body.items.some(i => i.id === "draft-hidden"));

  const bundleRes = await request("GET", `/context/projects/${projectId}/bundle`, { token: owner.token });
  assert.equal(bundleRes.status, 200);
  assert.equal(bundleRes.body.implementationVerified, false);
  assert.equal(bundleRes.body.technical_evidence.length, 0);
  assert.equal(bundleRes.body.technical_decisions.length, 2);
  assert.equal(bundleRes.body.stakeholder_interviews.length, 2);
  assert.ok(bundleRes.body.projectMarkdown.includes("implementationVerified: `false`"));

  const ownerMcp = await mintAgentToken(owner, "Owner Agent");
  const mcpBlocks = JSON.parse((await rpc("list_project_context_items", { project: projectId }, { token: ownerMcp })).result.content[0].text);
  assert.equal(mcpBlocks.implementationVerified, false);
  assert.equal(mcpBlocks.technical_evidence.length, 0);
  assert.equal(mcpBlocks.stakeholder_interviews.length, 2);

  // 6. Invite from_join member (cutoff 2026-02-01) and explicit_subset guest (only int-post).
  await inviteAndJoin(owner, projectId, memberJoin, "join@org-one.test", {
    role: "member",
    historicalScope: "from_join",
    historyCutoffAt: "2026-02-01T00:00:00Z",
  });
  await inviteAndJoin(owner, projectId, guestSubset, "guest@org-one.test", {
    role: "guest",
    historicalScope: "explicit_subset",
    explicitItemIds: ["int-post"],
  });

  // from_join member sees post-join items only (excludes int-pre and private_draft).
  const joinItems = await request("GET", `/context/projects/${projectId}/context-items`, { token: memberJoin.token });
  assert.equal(joinItems.status, 200);
  const joinIds = joinItems.body.items.map(i => i.id);
  assert.ok(joinIds.includes("int-post"));
  assert.ok(joinIds.includes("dec-v2"));
  assert.ok(!joinIds.includes("int-pre"));
  assert.ok(!joinIds.includes("draft-hidden"));

  // Guest sees only explicit_subset item and is blocked from creating, editing, or exporting .md.
  const guestItems = await request("GET", `/context/projects/${projectId}/context-items`, { token: guestSubset.token });
  assert.equal(guestItems.status, 200);
  assert.deepEqual(guestItems.body.items.map(i => i.id), ["int-post"]);

  const guestCreate = await request("POST", `/context/projects/${projectId}/context-items`, {
    token: guestSubset.token,
    body: {
      artifactKind: "stakeholder_interview",
      title: "Guest attempt",
      sourceType: "meeting",
      sourceId: "mtg-post",
      excerptQuote: "No permitido",
    },
  });
  assert.equal(guestCreate.status, 403);
  assert.equal(guestCreate.body.error, "guest_read_only");

  const guestPatch = await request("PATCH", `/context/projects/${projectId}/context-items/int-post`, {
    token: guestSubset.token,
    body: { title: "Tampered" },
  });
  assert.equal(guestPatch.status, 403);

  const guestExport = await request("GET", `/context/projects/${projectId}/export`, { token: guestSubset.token });
  assert.equal(guestExport.status, 403);
  assert.equal(guestExport.body.error, "guest_export_forbidden");
});

test("Phase 2: GitHub bindings are strictly per-user (no inherited OAuth) and shareEvidenceToProject unlocks implementationVerified", async (t) => {
  let activeFetchUser = "owner";
  const { request, rpc, login, mintAgentToken, createProject, inviteAndJoin } = createTestEnv(t, {
    IMBA_GITHUB_TRANSPORT: {
      async fetchPage({ repo, credentialRef }) {
        return {
          nextCursor: "c-1",
          items: [
            {
              externalId: credentialRef.includes("member") ? "pr-88" : "commit-abc123",
              contentRev: "1",
              repo,
              title: `${activeFetchUser} verified CSV streaming`,
              excerpt: "Implemented R2 CSV export streaming endpoint",
              observedAt: "2026-02-08T12:00:00Z",
            },
          ],
        };
      },
    },
  });

  const owner = await login("gh-owner@org-one.test");
  const memberB = await login("gh-member@org-one.test");
  const projectId = await createProject(owner, "GitHub Per-User Project");
  await inviteAndJoin(owner, projectId, memberB, "gh-member@org-one.test", {
    role: "member",
    historicalScope: "full_project",
  });

  // Owner authorizes their own binding.
  const ownerAuth = await request("POST", "/context/adapters/github/authorize", {
    token: owner.token,
    body: { projectId, repoFullName: "org-one/core-api", credentialRef: "gh-ref-owner-1" },
  });
  assert.equal(ownerAuth.status, 201);
  const ownerBindingId = ownerAuth.body.binding.id;

  // Member B CANNOT read status, credential-ref, pull, share-evidence, or revoke Owner's binding (403).
  assert.equal((await request("GET", `/context/adapters/github/bindings/${ownerBindingId}`, { token: memberB.token })).status, 403);
  assert.equal((await request("GET", `/context/adapters/github/bindings/${ownerBindingId}/credential-ref`, { token: memberB.token })).status, 403);
  assert.equal((await request("POST", `/context/adapters/github/bindings/${ownerBindingId}/pull`, { token: memberB.token, body: {} })).status, 403);
  assert.equal((await request("POST", `/context/adapters/github/bindings/${ownerBindingId}/revoke`, { token: memberB.token, body: {} })).status, 403);
  const crossShare = await request("POST", `/context/projects/${projectId}/adapters/github/bindings/${ownerBindingId}/share-evidence`, {
    token: memberB.token,
    body: {
      sourceRef: "commit:spoof",
      title: "Unauthorized share",
      excerptQuote: "Should fail",
    },
  });
  assert.equal(crossShare.status, 403);
  assert.equal(crossShare.body.error, "binding_owner_mismatch");

  // Owner can access their own credential-ref and pull.
  const ownerCred = await request("GET", `/context/adapters/github/bindings/${ownerBindingId}/credential-ref`, { token: owner.token });
  assert.equal(ownerCred.status, 200);
  assert.equal(ownerCred.body.credentialRef, "gh-ref-owner-1");

  // Member B authorizes their OWN independent GitHub binding on the shared project, pulls, and shares evidence.
  activeFetchUser = "member";
  const memberAuth = await request("POST", "/context/adapters/github/authorize", {
    token: memberB.token,
    body: { projectId, repoFullName: "org-one/core-api", credentialRef: "gh-ref-member-2" },
  });
  assert.equal(memberAuth.status, 201);
  const memberBindingId = memberAuth.body.binding.id;
  assert.notEqual(memberBindingId, ownerBindingId);

  const memberPull = await request("POST", `/context/adapters/github/bindings/${memberBindingId}/pull`, {
    token: memberB.token,
    body: { limit: 10 },
  });
  assert.equal(memberPull.status, 200);
  assert.equal(memberPull.body.ingestedCount, 1);

  const sharedEvidence = await request("POST", `/context/projects/${projectId}/adapters/github/bindings/${memberBindingId}/share-evidence`, {
    token: memberB.token,
    body: {
      evidenceId: "pr-88",
      sourceRef: "pr#88@sha9f12c",
      title: "PR #88 implements R2 streaming export",
      excerptQuote: "Merged PR #88 streaming R2 export with unit tests",
      claimStatus: "implemented_verified",
    },
  });
  assert.equal(sharedEvidence.status, 201);
  assert.equal(sharedEvidence.body.item.artifactKind, "technical_evidence");
  assert.equal(sharedEvidence.body.item.repoFullName, "org-one/core-api");
  assert.equal(sharedEvidence.body.item.sourceRef, "pr#88@sha9f12c");
  assert.equal(sharedEvidence.body.item.untrustedEvidence, true);

  // Now Owner and Member B see implementationVerified === true in bundle, context-items, and MCP.
  const bundle = await request("GET", `/context/projects/${projectId}/bundle`, { token: owner.token });
  assert.equal(bundle.status, 200);
  assert.equal(bundle.body.implementationVerified, true);
  assert.equal(bundle.body.technical_evidence.length, 1);
  assert.ok(bundle.body.projectMarkdown.includes("pr#88@sha9f12c"));

  const ownerMcp = await mintAgentToken(owner, "Owner MCP");
  const mcpBlocks = JSON.parse((await rpc("list_project_context_items", { project: projectId }, { token: ownerMcp })).result.content[0].text);
  assert.equal(mcpBlocks.implementationVerified, true);
  assert.equal(mcpBlocks.technical_evidence[0].repoFullName, "org-one/core-api");
});

test("Phase 2: auto-share publishes both internal and external meetings unless private_override, and Calendar signal never grants access", async (t) => {
  const { db, request, login, createProject, inviteAndJoin } = createTestEnv(t);
  const owner = await login("auto-owner@acme.test");
  const member = await login("auto-member@acme.test");
  const outsider = await login("calendar-guest@external-client.test");
  const projectId = await createProject(owner, "AutoShare Project");
  await inviteAndJoin(owner, projectId, member, "auto-member@acme.test", {
    role: "member",
    historicalScope: "full_project",
  });

  // Pure unit test of classifyCalendarAudience.
  assert.deepEqual(
    classifyCalendarAudience({
      calendarInvitedEmails: ["auto-owner@acme.test", "peer@acme.test"],
      internalDomains: ["acme.test"],
      activeMemberEmails: ["auto-owner@acme.test"],
    }).audienceNature,
    "internal",
  );
  assert.deepEqual(
    classifyCalendarAudience({
      calendarInvitedEmails: ["auto-owner@acme.test", "calendar-guest@external-client.test"],
      internalDomains: ["acme.test"],
      activeMemberEmails: ["auto-owner@acme.test"],
    }).audienceNature,
    "external",
  );

  // Default auto-share is OFF (0).
  const initialAuto = await request("GET", `/context/projects/${projectId}/auto-share`, { token: owner.token });
  assert.equal(initialAuto.status, 200);
  assert.equal(initialAuto.body.autoShareProjectMeetings, false);

  // Calendar signal on meeting 1 while auto-share is 0: classifies external, stores invited separately from confirmed,
  // does NOT grant access to outsider, and does NOT auto-publish.
  const mtgOff = "mtg-calendar-only";
  const visOff = await request("PUT", `/context/projects/${projectId}/meetings/${mtgOff}/visibility`, {
    token: owner.token,
    body: {
      calendarSignal: {
        invitedEmails: ["auto-owner@acme.test", "calendar-guest@external-client.test"],
        confirmedAttendees: ["auto-owner@acme.test"],
      },
    },
  });
  assert.equal(visOff.status, 200);
  assert.equal(visOff.body.audienceNature, "external");
  assert.deepEqual(visOff.body.calendarInvitedEmails, ["auto-owner@acme.test", "calendar-guest@external-client.test"]);
  assert.deepEqual(visOff.body.confirmedAttendees, ["auto-owner@acme.test"]);

  // Calendar presence does NOT grant outsider access to project!
  const outsiderBundle = await request("GET", `/context/projects/${projectId}/bundle?ownerUserId=${owner.userId}`, {
    token: outsider.token,
  });
  assert.equal(outsiderBundle.status, 403);
  assert.equal(outsiderBundle.body.error, "not_a_member");

  const offAttempt = await autoPublishProjectMeetingIfEnabled(db, owner.userId, {
    projectId,
    meetingId: mtgOff,
    transcriptText: "Transcript should stay private while auto-share is 0.",
    summaryMd: "## Summary\nPrivate while off.",
  });
  assert.equal(offAttempt.published, false);
  assert.equal(offAttempt.reason, "auto_share_disabled");

  // Enable auto-share (auto_share_project_meetings = 1) with internalDomains = ["acme.test"].
  const setAuto = await request("PUT", `/context/projects/${projectId}/auto-share`, {
    token: owner.token,
    body: { autoShareProjectMeetings: true, internalDomains: ["acme.test"] },
  });
  assert.equal(setAuto.status, 200);
  assert.equal(setAuto.body.autoShareProjectMeetings, true);
  assert.deepEqual(setAuto.body.internalDomains, ["acme.test"]);

  // Insert private_ai insight that MUST NEVER be published on auto-share.
  await db.prepare(
    "INSERT INTO project_insights (user_id, id, project_id, title, body_md, created_at, updated_at) VALUES (?, 'ins-secret', ?, 'Personal AI Note', 'Private AI Secret', '2026-02-10T00:00:00Z', '2026-02-10T00:00:00Z')"
  ).bind(owner.userId, projectId).run();

  // Internal meeting -> auto-published via planner revision approval!
  const mtgInternal = "mtg-internal-1";
  await request("PUT", `/context/projects/${projectId}/meetings/${mtgInternal}/visibility`, {
    token: owner.token,
    body: {
      calendarSignal: {
        invitedEmails: ["auto-owner@acme.test", "auto-member@acme.test"],
        confirmedAttendees: ["auto-owner@acme.test", "auto-member@acme.test"],
      },
    },
  });
  const savedRev = await request("POST", "/context/planner/revisions", {
    token: owner.token,
    body: {
      projectId,
      sessionId: mtgInternal,
      summaryMd: "## Internal Sync\n- Agreed on milestone dates.",
    },
  });
  assert.equal(savedRev.status, 201);
  const approvedRev = await request("POST", `/context/planner/revisions/${savedRev.body.id}/approve`, {
    token: owner.token,
    body: {
      approvedSummaryMd: "## Internal Sync\n- Approved milestone dates.",
      transcriptText: "Owner: Let us lock milestone dates for Friday.",
    },
  });
  assert.equal(approvedRev.status, 200);
  assert.equal(approvedRev.body.autoPublication.published, true);
  assert.equal(approvedRev.body.autoPublication.audienceNature, "internal");

  // External meeting -> ALSO auto-published under /grill-me decision!
  const mtgExternal = "mtg-external-1";
  const visExt = await request("PUT", `/context/projects/${projectId}/meetings/${mtgExternal}/visibility`, {
    token: owner.token,
    body: {
      calendarSignal: {
        invitedEmails: ["auto-owner@acme.test", "calendar-guest@external-client.test"],
        confirmedAttendees: ["auto-owner@acme.test"],
      },
    },
  });
  assert.equal(visExt.body.audienceNature, "external");

  const extPublished = await autoPublishProjectMeetingIfEnabled(db, owner.userId, {
    projectId,
    meetingId: mtgExternal,
    transcriptText: "Client asked for webhook retries.",
    summaryMd: "## External Client Call\n- Discussed webhook retries.",
    privateNotes: "SECRET PRIVATE NOTE DO NOT PUBLISH",
    privateAi: "Private AI Secret",
  });
  assert.equal(extPublished.published, true);
  assert.equal(extPublished.audienceNature, "external");
  assert.equal(extPublished.includesAudioOrVideo, false);
  assert.equal(extPublished.includesPrivateNotes, false);
  assert.equal(extPublished.includesPersonalAIHistory, false);

  // Verify raw audio is still blocked even in auto-share.
  const audioBlocked = await autoPublishProjectMeetingIfEnabled(db, owner.userId, {
    projectId,
    meetingId: "mtg-audio-blocked",
    transcriptText: "Hello",
    summaryMd: "Summary",
    mediaFields: { audioUrl: "r2://private/audio.wav" },
  });
  assert.equal(audioBlocked.published, false);
  assert.equal(audioBlocked.error, "audio_and_video_cannot_be_published");

  // Member sees both auto-published meetings in bundle, and private notes/AI never appear.
  const memberBundle = await request("GET", `/context/projects/${projectId}/bundle?ownerUserId=${owner.userId}`, {
    token: member.token,
  });
  assert.equal(memberBundle.status, 200);
  assert.equal(memberBundle.body.publicationsCount, 2);
  assert.ok(!memberBundle.body.projectMarkdown.includes("SECRET PRIVATE NOTE"));
  assert.ok(!memberBundle.body.projectMarkdown.includes("Private AI Secret"));

  // 1-tap private_override blocks auto-publication even when auto_share_project_meetings == 1!
  const mtgOverride = "mtg-private-override";
  const setOverride = await request("PUT", `/context/projects/${projectId}/meetings/${mtgOverride}/visibility`, {
    token: owner.token,
    body: {
      visibilityMode: "private_override",
      calendarSignal: {
        invitedEmails: ["auto-owner@acme.test", "auto-member@acme.test"],
      },
    },
  });
  assert.equal(setOverride.status, 200);
  assert.equal(setOverride.body.visibilityMode, "private_override");

  const overrideAttempt = await autoPublishProjectMeetingIfEnabled(db, owner.userId, {
    projectId,
    meetingId: mtgOverride,
    transcriptText: "Sensitive 1:1 discussion.",
    summaryMd: "## 1:1\nSensitive",
  });
  assert.equal(overrideAttempt.published, false);
  assert.equal(overrideAttempt.reason, "private_override");
});
