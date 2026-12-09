import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";

import { openAccountDatabase } from "../test-support/account.mjs";
import {
  acceptInvitation,
  approveMembership,
  assertProjectAccess,
  createInvitation,
  revokeMembership,
  revokeSourceBinding,
  upsertSourceBinding,
} from "../src/imba-memberships.mjs";
import { applyVersionedMutation, pullOutboxSince, recordTombstone } from "../src/imba-sync.mjs";
import { approveContextRevision, buildPlannerDraft, saveAndReviewContextRevision } from "../src/imba-planner.mjs";
import {
  exportContextMarkdown,
  previewPublicationAudience,
  publishMeeting,
  queryPrivateAIContext,
  readPublishedMeeting,
} from "../src/imba-publication.mjs";

function seedUsersAndProjects(t) {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());

  const nico = "user-nico";
  const fran = "user-fran";
  const dani = "user-dani";
  const projectA = "proj-alpha";
  const projectB = "proj-beta";

  for (const userId of [nico, fran, dani]) {
    db.prepare("INSERT INTO account_users(user_id) VALUES (?)").bind(userId).execute();
  }
  db.prepare("INSERT INTO account_projects(user_id, id, name) VALUES (?, ?, ?)").bind(nico, projectA, "Proyecto Alpha").execute();
  db.prepare("INSERT INTO account_projects(user_id, id, name) VALUES (?, ?, ?)").bind(nico, projectB, "Proyecto Beta").execute();
  return { db, nico, fran, dani, projectA, projectB };
}

test("HAL-2: invitations enforce recipient match, expiry, single-use, approval, and guest role limits", async (t) => {
  const { db, nico, fran, dani, projectA } = seedUsersAndProjects(t);
  const now = 1_765_000_000_000;

  // Expired invitation is rejected.
  const expired = await createInvitation(db, nico, {
    projectId: projectA,
    targetEmail: "fran@example.test",
    role: "member",
    ttlMs: 1_000,
    nowMs: now - 10_000,
  });
  const expiredRes = await acceptInvitation(db, {
    token: expired.token,
    acceptingUserId: fran,
    verifiedEmail: "fran@example.test",
    nowMs: now,
  });
  assert.equal(expiredRes.ok, false);
  assert.equal(expiredRes.error, "invitation_expired");

  // Valid invitation with approval gate and from_join historical scope.
  const valid = await createInvitation(db, nico, {
    projectId: projectA,
    targetEmail: "fran@example.test",
    role: "member",
    historicalScope: "from_join",
    requiresApproval: true,
    nowMs: now,
  });

  // Wrong recipient email cannot accept.
  const wrongRecipient = await acceptInvitation(db, {
    token: valid.token,
    acceptingUserId: dani,
    verifiedEmail: "dani@example.test",
    nowMs: now + 100,
  });
  assert.equal(wrongRecipient.ok, false);
  assert.equal(wrongRecipient.error, "recipient_mismatch");

  // Correct recipient accepts -> pending_approval until owner approves.
  const accepted = await acceptInvitation(db, {
    token: valid.token,
    acceptingUserId: fran,
    verifiedEmail: "FRAN@example.test",
    nowMs: now + 200,
  });
  assert.equal(accepted.ok, true);
  assert.equal(accepted.status, "pending_approval");
  assert.equal(accepted.historicalScope, "from_join");

  // Reusing the invitation token fails.
  const replay = await acceptInvitation(db, {
    token: valid.token,
    acceptingUserId: fran,
    verifiedEmail: "fran@example.test",
    nowMs: now + 300,
  });
  assert.equal(replay.ok, false);
  assert.equal(replay.error, "invitation_already_consumed");

  // Pending membership cannot read until approved.
  assert.equal((await assertProjectAccess(db, fran, { ownerUserId: nico, projectId: projectA })).allowed, false);

  await approveMembership(db, nico, { projectId: projectA, memberUserId: fran });
  const franAccess = await assertProjectAccess(db, fran, { ownerUserId: nico, projectId: projectA, capability: "write" });
  assert.equal(franAccess.allowed, true);
  assert.equal(franAccess.historicalScope, "from_join");

  // Guest role is read-only (no write or publish).
  const guestInvite = await createInvitation(db, nico, {
    projectId: projectA,
    targetEmail: "dani@example.test",
    role: "guest",
    historicalScope: "explicit_subset",
    nowMs: now,
  });
  await acceptInvitation(db, { token: guestInvite.token, acceptingUserId: dani, verifiedEmail: "dani@example.test", nowMs: now + 50 });
  assert.equal((await assertProjectAccess(db, dani, { ownerUserId: nico, projectId: projectA, capability: "read" })).allowed, true);
  assert.equal((await assertProjectAccess(db, dani, { ownerUserId: nico, projectId: projectA, capability: "write" })).allowed, false);
  assert.equal((await assertProjectAccess(db, dani, { ownerUserId: nico, projectId: projectA, capability: "publish" })).allowed, false);
});

test("HAL-2/HAL-4: typed source bindings reject raw secrets, tombstones prevent offline resurrection, and revocation blocks reads", async (t) => {
  const { db, nico, dani, projectA } = seedUsersAndProjects(t);

  await assert.rejects(
    () => upsertSourceBinding(db, nico, {
      projectId: projectA,
      adapter: "github",
      externalResourceId: "galdea/Hall-e",
      scope: "repo_read",
      credentialRef: "ghp_rawSecretTokenMustNeverBeStored",
    }),
    /raw_secret_not_allowed_in_source_binding/
  );

  const binding = await upsertSourceBinding(db, nico, {
    projectId: projectA,
    adapter: "github",
    externalResourceId: "galdea/Hall-e",
    scope: "repo_read",
    credentialRef: "coord-ref:gh-install-42",
  });
  assert.equal(binding.state, "ready");
  const revoked = await revokeSourceBinding(db, nico, binding.id);
  assert.equal(revoked.state, "revoked");

  // Outbox idempotency and tombstone anti-resurrection.
  const first = await applyVersionedMutation(db, nico, {
    scopeId: projectA,
    idempotencyKey: "note-1:r1",
    eventType: "note_updated",
    payload: { title: "Reunión 1" },
  });
  const dup = await applyVersionedMutation(db, nico, {
    scopeId: projectA,
    idempotencyKey: "note-1:r1",
    eventType: "note_updated",
    payload: { title: "Reunión 1" },
  });
  assert.equal(first.deduplicated, false);
  assert.equal(dup.deduplicated, true);

  await recordTombstone(db, nico, { scopeId: projectA, entityType: "note", entityId: "note-1", revision: 2 });
  const resurrected = await applyVersionedMutation(db, nico, {
    scopeId: projectA,
    idempotencyKey: "note-1:offline-stale",
    eventType: "note_updated",
    entityType: "note",
    entityId: "note-1",
    payload: { title: "Stale offline edit" },
  });
  assert.equal(resurrected.applied, false);
  assert.equal(resurrected.rejectedReason, "tombstoned_anti_resurrection");

  // Invite Dani then revoke membership -> Dani loses access and outbox carries invalidation event.
  const inv = await createInvitation(db, nico, { projectId: projectA, targetEmail: "dani@example.test", role: "guest" });
  await acceptInvitation(db, { token: inv.token, acceptingUserId: dani, verifiedEmail: "dani@example.test" });
  assert.equal((await assertProjectAccess(db, dani, { ownerUserId: nico, projectId: projectA })).allowed, true);

  await revokeMembership(db, nico, { projectId: projectA, memberUserId: dani });
  assert.equal((await assertProjectAccess(db, dani, { ownerUserId: nico, projectId: projectA })).allowed, false);

  const delta = await pullOutboxSince(db, nico, projectA, 0);
  assert.ok(delta.events.some(e => e.event_type === "membership_revoked" && e.payload.purgeCaches === true));
  assert.ok(delta.tombstones.some(tb => tb.entity_type === "membership" && tb.entity_id === dani));
});

test("HAL-14: planner preserves evidence, blocks unconfirmed diarization identity, keeps conditionals unconfirmed, and gates Gemini Decisions", async (t) => {
  const { db, nico, projectA } = seedUsersAndProjects(t);
  const sessionId = randomUUID();
  const segments = [
    { id: "seg-1", startMs: 1000, endMs: 5000, text: "Si la Fran confirma el sandbox, lo subimos el viernes." },
    { id: "seg-2", startMs: 5500, endMs: 9000, text: "Speaker 2 revisa los permisos de EventKit." },
  ];
  const rawCandidates = {
    tasks: [
      { title: "Subir el sandbox el viernes", segmentId: "seg-1", speakerLabel: "Speaker 1", owner: "Speaker 1", dueDate: null },
      { title: "Revisar permisos de EventKit", segmentId: "seg-2", speakerLabel: "Speaker 2", dueDate: "2026-12-12" },
      { title: "Mandar el link ElevenLabs", segmentId: "seg-2", speakerLabel: "speaker_2", owner: "speaker_2", dueDate: "2026-12-12" },
      { title: "Mandar el link Speechmatics", segmentId: "seg-2", speakerLabel: "S1", owner: "S1", dueDate: "2026-12-12" },
    ],
    decisions: [
      { decision: "Subir el viernes solo si la Fran confirma", segmentId: "seg-1" },
    ],
  };

  // Flag off: Gemini Decisions never runs.
  let geminiCalls = 0;
  const draftOff = await buildPlannerDraft({
    sessionId,
    transcriptSegments: segments,
    rawCandidates,
    speakerBindings: [{ speakerLabel: "Speaker 1", personId: "p-fran", displayName: "Fran", source: "user_confirmed" }],
    authorizedAudioRef: { authorized: true, uri: "private://audio.m4a" },
    geminiDecisionsAdapter: {
      async evaluate() {
        geminiCalls += 1;
        return { suggestions: ["Confirm exact time"] };
      },
    },
    env: { IMBA_GEMINI_DECISIONS_ENABLED: "off" },
  });
  assert.equal(geminiCalls, 0);
  assert.equal(draftOff.geminiDecisions.executed, false);
  // Speaker 1 was confirmed -> Fran; unconfirmed/raw diarization labels (Speaker 2, speaker_2, S1) -> must NOT invent/assign a name.
  assert.equal(draftOff.tasks[0].ownerDisplay, "Fran");
  assert.equal(draftOff.tasks[0].ownerConfirmed, true);
  assert.equal(draftOff.tasks[0].status, "conditional_unconfirmed");
  assert.equal(draftOff.tasks[1].ownerDisplay, null);
  assert.equal(draftOff.tasks[1].ownerConfirmed, false);
  assert.equal(draftOff.tasks[2].ownerDisplay, null);
  assert.equal(draftOff.tasks[2].ownerConfirmed, false);
  assert.equal(draftOff.tasks[3].ownerDisplay, null);
  assert.equal(draftOff.tasks[3].ownerConfirmed, false);
  assert.equal(draftOff.tasks[0].evidence.quote, segments[0].text);
  assert.equal(draftOff.decisions[0].status, "conditional_unconfirmed");

  // Flag on with authorized audio: executes non-destructively.
  const draftOn = await buildPlannerDraft({
    sessionId,
    transcriptSegments: segments,
    rawCandidates,
    speakerBindings: [],
    authorizedAudioRef: { authorized: true, uri: "private://audio.m4a" },
    geminiDecisionsAdapter: {
      async evaluate() {
        geminiCalls += 1;
        return { suggestions: ["Confirm Friday vs Monday"], contradictions: ["Uncertain owner on seg-2"] };
      },
    },
    env: { IMBA_GEMINI_DECISIONS_ENABLED: "on" },
  });
  assert.equal(geminiCalls, 1);
  assert.equal(draftOn.geminiDecisions.executed, true);
  assert.equal(draftOn.geminiDecisions.overwroteTranscript, false);
  assert.equal(draftOn.transcriptPreservedUntouched, true);

  const saved = await saveAndReviewContextRevision(db, nico, {
    projectId: projectA,
    sessionId,
    summaryMd: "# Resumen\n- Revisión pendiente",
    planner: draftOn,
    decisionsAudit: draftOn.geminiDecisions,
  });
  assert.equal(saved.reviewState, "draft");
  const reviewed = await approveContextRevision(db, nico, saved.id);
  assert.equal(reviewed.ok, true);
  assert.equal(reviewed.reviewState, "reviewed");
});

test("HAL-3: project association never publishes; explicit publication preserves transcript+summary, excludes audio/video, isolates personal AI, and exports without raw transcript by default", async (t) => {
  const { db, nico, fran, dani, projectA, projectB } = seedUsersAndProjects(t);

  // Invite Fran (active) and Dani (guest, later revoked).
  const invFran = await createInvitation(db, nico, { projectId: projectA, targetEmail: "fran@example.test", role: "member" });
  await acceptInvitation(db, { token: invFran.token, acceptingUserId: fran, verifiedEmail: "fran@example.test" });

  // Project insight (personal AI note) belongs strictly to Nico.
  await db.prepare(
    "INSERT INTO project_insights(user_id, id, project_id, title, body_md, created_by, created_at, updated_at) VALUES (?, 'ins-1', ?, 'Private AI Thought', 'Private coaching', 'user', '2026-12-09T00:00:00Z', '2026-12-09T00:00:00Z')"
  ).bind(nico, projectA).run();

  // Audience preview before publication.
  const preview = await previewPublicationAudience(db, nico, projectA);
  assert.equal(preview.ok, true);
  assert.deepEqual(preview.activeAudience.map(m => m.userId), [fran]);
  assert.equal(preview.includesAudioOrVideo, false);
  assert.equal(preview.includesPersonalAIHistory, false);

  // Refuses publishing audio/video tracks or missing transcript/summary.
  const mediaRejected = await publishMeeting(db, nico, {
    projectId: projectA,
    meetingId: "mtg-1",
    revisionId: "rev-1",
    transcriptText: "Full transcript",
    summaryMd: "# Summary",
    mediaFields: { audioTracks: ["mic.m4a"] },
  });
  assert.equal(mediaRejected.ok, false);
  assert.equal(mediaRejected.error, "audio_and_video_cannot_be_published");

  const missingSummary = await publishMeeting(db, nico, {
    projectId: projectA,
    meetingId: "mtg-1",
    revisionId: "rev-1",
    transcriptText: "Full transcript",
    summaryMd: "",
  });
  assert.equal(missingSummary.ok, false);
  assert.equal(missingSummary.error, "published_meeting_requires_transcript_and_summary");

  // Valid explicit publication.
  const published = await publishMeeting(db, nico, {
    projectId: projectA,
    meetingId: "mtg-1",
    revisionId: "rev-1",
    transcriptText: "Nico: Acordamos el esquema.\nFran: Listo.",
    summaryMd: "## Acuerdos\n- Esquema aprobado",
  });
  assert.equal(published.ok, true);

  // Fran reads published meeting (transcript + summary), cannot read Nico's private AI, cannot read Project B.
  const readByFran = await readPublishedMeeting(db, fran, {
    ownerUserId: nico,
    projectId: projectA,
    publicationId: published.publicationId,
  });
  assert.equal(readByFran.ok, true);
  assert.match(readByFran.publication.transcriptText, /Acordamos el esquema/);
  assert.match(readByFran.publication.summaryMd, /Esquema aprobado/);

  const daniDenied = await readPublishedMeeting(db, dani, {
    ownerUserId: nico,
    projectId: projectA,
    publicationId: published.publicationId,
  });
  assert.equal(daniDenied.ok, false);

  const franCrossProject = await exportContextMarkdown(db, fran, { ownerUserId: nico, projectId: projectB });
  assert.equal(franCrossProject.ok, false);

  const privateBlocked = await queryPrivateAIContext(db, fran, { targetOwnerUserId: nico, projectId: projectA });
  assert.equal(privateBlocked.ok, false);
  assert.equal(privateBlocked.error, "private_ai_context_isolated_to_owner");

  // Context export omits raw transcript by default and warns copy is non-revocable.
  const exported = await exportContextMarkdown(db, fran, { ownerUserId: nico, projectId: projectA });
  assert.equal(exported.ok, true);
  assert.equal(exported.transcriptOmittedByDefault, true);
  assert.equal(exported.nonRevocableCopyNoticeIncluded, true);
  assert.ok(exported.markdown.includes("Esquema aprobado"));
  assert.ok(!exported.markdown.includes("Fran: Listo."));
});
