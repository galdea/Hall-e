// ADR 0012 revision 4: the meetings of a shared project that its members can read.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const ORIGIN = "https://halle.test";
const PREFIX = ORIGIN + "/account/v1";
const OLD = "2020-03-01T10:00:00.000Z", FUTURE = "2099-03-01T10:00:00.000Z";

function createTestWorker(t, envOverrides = {}) {
  const codes = new Map();
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());
  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: "synthetic-shared-meetings-test-secret-never-used-externally",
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
  const calls = [];
  async function request(method, path, { token, body } = {}) {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) headers.set("content-type", "application/json");
    calls.push(`${method} ${path}`);
    const response = await accountWorker.fetch(
      new Request(PREFIX + path, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) }),
      env, { waitUntil: () => {} },
    );
    const text = await response.text();
    const type = response.headers.get("content-type") ?? "";
    return { status: response.status, text, body: text && type.includes("application/json") ? JSON.parse(text) : text || null };
  }
  async function login(email) {
    const started = await request("POST", "/auth/email/start", { body: { email } });
    const verified = await request("POST", "/auth/email/verify", {
      body: { challengeId: started.body.challengeId, code: codes.get(email) },
    });
    assert.equal(verified.status, 200);
    return verified.body;
  }
  async function createProject(session, name) {
    const id = randomUUID();
    const put = await request("PUT", `/projects/${id}`, { token: session.token, body: { baseRevision: 0, name } });
    assert.equal(put.status, 200, put.text);
    return id;
  }
  async function join(owner, projectId, session, email, extra = {}) {
    const created = await request("POST", `/context/projects/${projectId}/invitations`, { token: owner.token, body: { targetEmail: email, ...extra } });
    assert.equal(created.status, 201, created.text);
    const accepted = await request("POST", "/context/invitations/accept", { token: session.token, body: { token: created.body.token } });
    assert.equal(accepted.status, 200, accepted.text);
  }
  // A meeting of `session`, optionally in a project, with one stored transcript (a phone import).
  const revisions = new Map();
  async function putMeeting(session, meetingId, { title = "Reunión", startAt = FUTURE, project, deleted } = {}) {
    const endAt = new Date(Date.parse(startAt) + 3600_000).toISOString();
    const body = { title, startAt, endAt, baseRevision: revisions.get(meetingId) ?? 0, mutationId: randomUUID() };
    if (project !== undefined) body.project = project;
    if (deleted) body.deleted = true;
    const put = await request("PUT", `/meetings/${meetingId}`, { token: session.token, body });
    assert.equal(put.status, 200, put.text);
    revisions.set(meetingId, put.body.revision ?? put.body.meeting?.revision ?? (revisions.get(meetingId) ?? 0) + 1);
    return put.body;
  }
  let extra = 0;
  async function meeting(session, { title, startAt, project, transcript = "Hablamos del presupuesto." } = {}) {
    const meetingId = randomUUID(), recordingId = randomUUID();
    // One person cannot hold two meetings at the same hour, so an unspecified start is its own day.
    startAt ??= new Date(Date.parse(FUTURE) + (++extra) * 86400_000).toISOString();
    await putMeeting(session, meetingId, { title, startAt, project });
    const stored = await request("PUT", `/meetings/${meetingId}/imports/${recordingId}`, { token: session.token, body: { transcript, consent: true } });
    assert.ok(stored.status === 200 || stored.status === 201, stored.text);
    return { meetingId, recordingId };
  }
  const base = projectId => `/context/projects/${projectId}`;
  const share = (session, projectId, m, body = {}) =>
    request("PUT", `${base(projectId)}/meetings/${m.meetingId}/share`, { token: session.token, body: { recordingId: m.recordingId, ...body } });
  const withdraw = (session, projectId, m) => request("DELETE", `${base(projectId)}/meetings/${m.meetingId}/share`, { token: session.token });
  const list = (session, projectId, owner) =>
    request("GET", `${base(projectId)}/meetings/shared${owner ? `?ownerUserId=${owner.userId}` : ""}`, { token: session.token });
  const read = (session, projectId, m, owner) =>
    request("GET", `${base(projectId)}/meetings/shared/${m.meetingId}${owner ? `?ownerUserId=${owner.userId}` : ""}`, { token: session.token });
  const turn = (session, projectId, on) =>
    request("PUT", `${base(projectId)}/auto-share`, { token: session.token, body: { autoShareProjectMeetings: on } });
  const visibility = (session, projectId, m, visibilityMode) =>
    request("PUT", `${base(projectId)}/meetings/${m.meetingId}/visibility`, { token: session.token, body: { visibilityMode } });
  const records = () => db.prepare("SELECT COUNT(*) AS n FROM imba_shared_meetings").first("n");
  const count = sql => db.prepare(sql).first("n");
  const ids = response => (assert.equal(response.status, 200, response.text), response.body.meetings.map(m => m.meetingId).sort());

  // Nico owns Atlas. Fran joined "since joining", Ana with the full history, Gus as a guest who
  // was (wrongly) also given the full history, Cora is a co-admin, Pau waits for approval, Dani is
  // a stranger who owns another project. One meeting from 2020 and one from 2099, both in Atlas.
  async function scenario() {
    const [nico, fran, ana, gus, cora, pau, dani] = await Promise.all(
      ["nico", "fran", "ana", "gus", "cora", "pau", "dani"].map(name => login(`${name}@example.test`)));
    const projectId = await createProject(nico, "Atlas");
    const project = { id: projectId, name: "Atlas" };
    await join(nico, projectId, fran, "fran@example.test");
    await join(nico, projectId, ana, "ana@example.test", { historicalScope: "full_project" });
    await join(nico, projectId, gus, "gus@example.test", { role: "guest", historicalScope: "full_project" });
    await join(nico, projectId, cora, "cora@example.test", { role: "admin", historicalScope: "full_project" });
    await join(nico, projectId, pau, "pau@example.test", { requiresApproval: true });
    const older = await meeting(nico, { title: "Kickoff 2020", startAt: OLD, project, transcript: "Texto antiguo del kickoff." });
    const newer = await meeting(nico, { title: "Revisión 2099", startAt: FUTURE, project, transcript: "Texto nuevo de la revisión." });
    const otherProjectId = await createProject(dani, "De Dani");
    return { nico, fran, ana, gus, cora, pau, dani, projectId, project, older, newer, otherProjectId };
  }

  return { env, db, calls, count, request, login, createProject, join, putMeeting, meeting, share, withdraw, list, read, turn, visibility, records, ids, scenario };
}

test("nothing is shared until the owner turns the project's switch on, and only the owner shares", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();

  assert.equal((await w.share(s.nico, s.projectId, s.newer)).body.error, "project_meeting_sharing_off");
  assert.deepEqual(w.ids(await w.list(s.fran, s.projectId, s.nico)), []);

  // A co-admin's own switch is not the project's switch.
  assert.equal((await w.turn(s.cora, s.projectId, true)).status, 200);
  assert.equal((await w.share(s.nico, s.projectId, s.newer)).status, 409);
  for (const who of [s.cora, s.fran, s.ana, s.gus]) {
    const refused = await w.share(who, s.projectId, s.newer);
    assert.equal(refused.status, 403, refused.text);
    assert.equal(refused.body.error, "insufficient_role");
  }
  assert.equal((await w.share(s.pau, s.projectId, s.newer)).status, 403);
  assert.equal((await w.share(s.dani, s.projectId, s.newer)).status, 404);
  assert.equal(await w.records(), 0);

  const status = await w.request("GET", "/context/shared-meetings/mine", { token: s.nico.token });
  assert.deepEqual(status.body.projects, []);

  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  const on = (await w.request("GET", "/context/shared-meetings/mine", { token: s.nico.token })).body;
  assert.equal(on.projects.length, 1);
  assert.equal(on.projects[0].projectId, s.projectId);
  assert.ok(Date.parse(on.projects[0].sharingSince) > Date.parse(OLD));
  assert.deepEqual(on.projects[0].shared, []);
  // Turning the switch on shared nothing by itself.
  assert.equal(await w.records(), 0);
  // Cora's status never lists a project she does not own, switch or not.
  assert.deepEqual((await w.request("GET", "/context/shared-meetings/mine", { token: s.cora.token })).body.projects, []);

  const shared = await w.share(s.nico, s.projectId, s.newer);
  assert.equal(shared.status, 200, shared.text);
  assert.equal(shared.body.hasSummary, false);
  // Still owner-only once the switch is on.
  assert.equal((await w.share(s.cora, s.projectId, s.older)).status, 403);
  assert.equal((await w.withdraw(s.cora, s.projectId, s.newer)).status, 403);
  assert.equal((await w.withdraw(s.fran, s.projectId, s.newer)).status, 403);
  assert.equal(await w.records(), 1);
});

test("the share route only accepts the owner's own meeting of that project with a transcript of that meeting", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);

  const elsewhere = await w.meeting(s.nico, { title: "Sin proyecto" });
  const danis = await w.meeting(s.dani, { title: "De Dani", project: { id: s.otherProjectId, name: "De Dani" } });
  const cases = [
    [elsewhere, {}, 404, "meeting_not_in_project"],
    [danis, {}, 404, "meeting_not_in_project"],
    [{ meetingId: randomUUID(), recordingId: randomUUID() }, {}, 404, "meeting_not_in_project"],
    [{ meetingId: s.newer.meetingId, recordingId: s.older.recordingId }, {}, 404, "transcript_not_found"],
    [{ meetingId: s.newer.meetingId, recordingId: danis.recordingId }, {}, 404, "transcript_not_found"],
    [{ meetingId: s.newer.meetingId, recordingId: "../x" }, {}, 400, "recording_required"],
    [s.newer, { summaryMd: "x".repeat(64 * 1024 + 1) }, 413, "summary_too_large"],
  ];
  for (const [m, body, status, error] of cases) {
    const refused = await w.share(s.nico, s.projectId, m, body);
    assert.equal(refused.status, status, refused.text);
    assert.equal(refused.body.error, error);
  }
  assert.equal(await w.records(), 0);
  // Dani cannot share Nico's meeting into Dani's own project either.
  assert.equal((await w.turn(s.dani, s.otherProjectId, true)).status, 200);
  assert.equal((await w.share(s.dani, s.otherProjectId, s.newer)).status, 404);
  for (const method of ["POST", "GET"]) {
    assert.equal((await w.request(method, `/context/projects/${s.projectId}/meetings/${s.newer.meetingId}/share`, { token: s.nico.token, body: method === "POST" ? {} : undefined })).status, 405);
  }
  assert.equal((await w.request("POST", `/context/projects/${s.projectId}/meetings/shared`, { token: s.nico.token, body: {} })).status, 405);
  assert.equal(await w.records(), 0);
});

test("who reads what: owner, since joining, full history, explicit subset, guest, pending, stranger", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  const sub = await w.login("sub@example.test");
  await w.join(s.nico, s.projectId, sub, "sub@example.test", { historicalScope: "explicit_subset", explicitItemIds: [s.older.meetingId] });
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  assert.equal((await w.share(s.nico, s.projectId, s.older)).status, 200);
  const first = await w.share(s.nico, s.projectId, s.newer);
  assert.equal(first.status, 200);

  // Sharing again updates the one record: same moment of sharing, now with a summary.
  const again = await w.share(s.nico, s.projectId, s.newer, { summaryMd: "  ## Resumen\n- Subir el presupuesto  " });
  assert.equal(again.status, 200);
  assert.equal(again.body.sharedAt, first.body.sharedAt);
  assert.equal(again.body.hasSummary, true);
  assert.equal(await w.records(), 2);

  const both = [s.older.meetingId, s.newer.meetingId].sort();
  assert.deepEqual(w.ids(await w.list(s.nico, s.projectId)), both);
  assert.deepEqual(w.ids(await w.list(s.ana, s.projectId, s.nico)), both);          // full history, joined later
  assert.deepEqual(w.ids(await w.list(s.cora, s.projectId, s.nico)), both);
  assert.deepEqual(w.ids(await w.list(s.fran, s.projectId, s.nico)), [s.newer.meetingId]); // since joining: by meeting start
  assert.deepEqual(w.ids(await w.list(sub, s.projectId, s.nico)), [s.older.meetingId]);
  assert.deepEqual(w.ids(await w.list(s.gus, s.projectId, s.nico)), []);            // a guest, even with "full history"
  const pending = await w.list(s.pau, s.projectId, s.nico);
  assert.equal(pending.status, 403);
  assert.equal(pending.body.error, "membership_pending_approval");
  assert.equal((await w.list(s.dani, s.projectId, s.nico)).status, 404);
  assert.equal((await w.list(s.dani, s.projectId)).status, 404);
  // Another project lists nothing of this one, whoever asks.
  assert.deepEqual(w.ids(await w.list(s.dani, s.otherProjectId)), []);
  assert.equal((await w.list(s.fran, s.otherProjectId, s.dani)).status, 404);

  const listed = (await w.list(s.fran, s.projectId, s.nico)).body.meetings[0];
  assert.deepEqual({ title: listed.title, startAt: listed.startAt, hasSummary: listed.hasSummary },
    { title: "Revisión 2099", startAt: FUTURE, hasSummary: true });
  assert.ok(!("summaryMd" in listed) && !("transcriptText" in listed) && !("recordingId" in listed));

  const opened = await w.read(s.fran, s.projectId, s.newer, s.nico);
  assert.equal(opened.status, 200, opened.text);
  assert.equal(opened.body.meeting.transcriptText, "Texto nuevo de la revisión.");
  assert.equal(opened.body.meeting.summaryMd, "## Resumen\n- Subir el presupuesto");
  assert.equal(opened.body.meeting.title, "Revisión 2099");
  assert.equal((await w.read(s.ana, s.projectId, s.older, s.nico)).body.meeting.transcriptText, "Texto antiguo del kickoff.");
  // Outside one's history, as a guest, pending, a stranger: the same "not found" or the policy's refusal.
  assert.equal((await w.read(s.fran, s.projectId, s.older, s.nico)).status, 404);
  assert.equal((await w.read(sub, s.projectId, s.newer, s.nico)).status, 404);
  assert.equal((await w.read(s.gus, s.projectId, s.newer, s.nico)).status, 404);
  assert.equal((await w.read(s.pau, s.projectId, s.newer, s.nico)).status, 403);
  assert.equal((await w.read(s.dani, s.projectId, s.newer, s.nico)).status, 404);
  assert.equal((await w.read(s.fran, s.otherProjectId, s.newer, s.dani)).status, 404);
  for (const text of [(await w.read(s.fran, s.projectId, s.older, s.nico)).text, (await w.list(s.gus, s.projectId, s.nico)).text]) {
    assert.ok(!text.includes("kickoff") && !text.includes("Kickoff"));
  }

  // A title or a transcript the owner changes is what a member reads next: nothing was copied.
  await w.putMeeting(s.nico, s.newer.meetingId, { title: "Revisión corregida", startAt: FUTURE, project: s.project });
  assert.equal((await w.read(s.fran, s.projectId, s.newer, s.nico)).body.meeting.title, "Revisión corregida");

  // Removed from the project: refused at once.
  assert.equal((await w.request("DELETE", `/context/projects/${s.projectId}/memberships/${s.fran.userId}`, { token: s.nico.token })).status, 200);
  const gone = await w.list(s.fran, s.projectId, s.nico);
  assert.equal(gone.status, 403);
  assert.equal(gone.body.error, "membership_revoked");
  assert.equal((await w.read(s.fran, s.projectId, s.newer, s.nico)).status, 403);

  // Nothing of this reached the older publication table or the project bundle.
  assert.equal(await w.count("SELECT COUNT(*) AS n FROM imba_publications"), 0);
  const bundle = await w.request("GET", `/context/projects/${s.projectId}/bundle?ownerUserId=${s.nico.userId}`, { token: s.ana.token });
  assert.equal(bundle.status, 200);
  assert.ok(!bundle.text.includes("Texto nuevo") && !bundle.text.includes("Subir el presupuesto"));
  assert.equal(bundle.body.publicationsCount ?? 0, 0);
});

test("a meeting stops being shared, and its record and summary are gone, the moment the owner undoes it", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  const shareBoth = async () => {
    for (const m of [s.older, s.newer]) assert.equal((await w.share(s.nico, s.projectId, m, { summaryMd: "Resumen" })).status, 200);
  };
  const seenByAna = async () => w.ids(await w.list(s.ana, s.projectId, s.nico));
  const both = [s.older.meetingId, s.newer.meetingId].sort();
  await shareBoth();
  assert.deepEqual(await seenByAna(), both);

  // Withdrawn by hand.
  assert.equal((await w.withdraw(s.nico, s.projectId, s.newer)).status, 200);
  assert.deepEqual(await seenByAna(), [s.older.meetingId]);
  assert.equal((await w.read(s.ana, s.projectId, s.newer, s.nico)).status, 404);
  assert.equal(await w.records(), 1);

  // Marked private — under another project of the owner's, which is where the Mac may store it.
  await shareBoth();
  const second = await w.createProject(s.nico, "Otro de Nico");
  assert.equal((await w.visibility(s.nico, second, s.newer, "private_override")).status, 200);
  assert.deepEqual(await seenByAna(), [s.older.meetingId]);
  assert.equal(await w.records(), 1);
  const refused = await w.share(s.nico, s.projectId, s.newer);
  assert.equal(refused.status, 409);
  assert.equal(refused.body.error, "meeting_marked_private");
  const status = (await w.request("GET", "/context/shared-meetings/mine", { token: s.nico.token })).body;
  assert.deepEqual(status.privateMeetingIds, [s.newer.meetingId]);
  assert.deepEqual(status.projects[0].shared.map(m => m.meetingId), [s.older.meetingId]);
  // No longer private: it does not come back by itself.
  assert.equal((await w.visibility(s.nico, second, s.newer, "private_draft")).status, 200);
  assert.deepEqual(await seenByAna(), [s.older.meetingId]);
  await shareBoth();

  // Taken out of the project, then put back: gone, and it stays gone until shared again.
  await w.putMeeting(s.nico, s.newer.meetingId, { title: "Revisión 2099", startAt: FUTURE, project: null });
  assert.deepEqual(await seenByAna(), [s.older.meetingId]);
  assert.equal(await w.records(), 1);
  await w.putMeeting(s.nico, s.newer.meetingId, { title: "Revisión 2099", startAt: FUTURE, project: s.project });
  assert.deepEqual(await seenByAna(), [s.older.meetingId]);
  await shareBoth();
  // Moved to another project of the owner's.
  await w.putMeeting(s.nico, s.newer.meetingId, { title: "Revisión 2099", startAt: FUTURE, project: { id: second, name: "Otro de Nico" } });
  assert.deepEqual(await seenByAna(), [s.older.meetingId]);
  assert.equal(await w.records(), 1);
  await w.putMeeting(s.nico, s.newer.meetingId, { title: "Revisión 2099", startAt: FUTURE, project: s.project });
  await shareBoth();

  // The meeting is deleted.
  await w.putMeeting(s.nico, s.newer.meetingId, { deleted: true });
  assert.deepEqual(await seenByAna(), [s.older.meetingId]);
  assert.equal(await w.records(), 1);
  assert.equal((await w.share(s.nico, s.projectId, s.newer)).status, 404);

  // The switch is turned off: everything of the project goes. On again: nothing comes back.
  assert.equal((await w.turn(s.nico, s.projectId, false)).status, 200);
  assert.equal(await w.records(), 0);
  assert.deepEqual(await seenByAna(), []);
  assert.equal((await w.read(s.ana, s.projectId, s.older, s.nico)).status, 404);
  const before = Date.now();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  assert.equal(await w.records(), 0);
  assert.deepEqual(await seenByAna(), []);
  const since = (await w.request("GET", "/context/shared-meetings/mine", { token: s.nico.token })).body.projects[0].sharingSince;
  assert.ok(Date.parse(since) >= before - 1000);
  // Saving the switch again while it is on keeps the moment it was turned on.
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  assert.equal((await w.request("GET", "/context/shared-meetings/mine", { token: s.nico.token })).body.projects[0].sharingSince, since);
});

test("a record that survived its reason is still never served", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  assert.equal((await w.share(s.nico, s.projectId, s.newer)).status, 200);
  const seen = async () => w.ids(await w.list(s.ana, s.projectId, s.nico));
  assert.deepEqual(await seen(), [s.newer.meetingId]);
  // Each condition is broken behind the triggers' back; the read itself must refuse.
  const breakages = [
    ["DROP TRIGGER imba_shared_meetings_switch_off", "UPDATE imba_project_auto_share SET auto_share_project_meetings=0 WHERE user_id=?",
      "UPDATE imba_project_auto_share SET auto_share_project_meetings=1 WHERE user_id=?"],
    ["DROP TRIGGER imba_shared_meetings_meeting_deleted", "UPDATE account_meetings SET deleted=1 WHERE user_id=?",
      "UPDATE account_meetings SET deleted=0 WHERE user_id=?"],
  ];
  for (const [drop, breakIt, repair] of breakages) {
    await w.db.exec(drop);
    await w.db.prepare(breakIt).bind(s.nico.userId).run();
    assert.equal(await w.records(), 1);
    assert.deepEqual(await seen(), []);
    assert.equal((await w.read(s.ana, s.projectId, s.newer, s.nico)).status, 404);
    await w.db.prepare(repair).bind(s.nico.userId).run();
    assert.deepEqual(await seen(), [s.newer.meetingId]);
  }
  await w.db.exec("DROP TRIGGER imba_shared_meetings_private_new; DROP TRIGGER imba_shared_meetings_private_set");
  assert.equal((await w.visibility(s.nico, s.projectId, s.newer, "private_override")).status, 200);
  assert.equal(await w.records(), 1);
  assert.deepEqual(await seen(), []);
  await w.db.prepare("DELETE FROM imba_meeting_visibility").run();
  await w.db.exec("DROP TRIGGER imba_shared_meetings_unassigned");
  await w.db.prepare("DELETE FROM account_meeting_projects WHERE user_id=? AND meeting_id=?").bind(s.nico.userId, s.newer.meetingId).run();
  assert.equal(await w.records(), 1);
  assert.deepEqual(await seen(), []);
  assert.equal((await w.read(s.ana, s.projectId, s.newer, s.nico)).status, 404);
});

test("records never move to another owner and go with the project or the account", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  assert.equal((await w.share(s.nico, s.projectId, s.newer, { summaryMd: "Resumen de Nico" })).status, 200);
  assert.equal(await w.records(), 1);

  const moved = await w.request("POST", `/context/projects/${s.projectId}/transfer-ownership`, { token: s.nico.token, body: { newOwnerUserId: s.cora.userId } });
  assert.equal(moved.status, 200, moved.text);
  assert.equal(await w.records(), 0);
  assert.deepEqual(w.ids(await w.list(s.ana, s.projectId, s.cora)), []);
  // The former owner is a co-admin now and can no longer share there.
  assert.equal((await w.share(s.nico, s.projectId, s.newer)).status, 403);

  // An owner who deletes their account takes their shared meetings with them.
  const w2 = createTestWorker(t);
  const s2 = await w2.scenario();
  assert.equal((await w2.turn(s2.nico, s2.projectId, true)).status, 200);
  assert.equal((await w2.share(s2.nico, s2.projectId, s2.newer, { summaryMd: "Resumen de Nico" })).status, 200);
  assert.equal((await w2.request("POST", "/account/delete", { token: s2.nico.token, body: { confirmation: "DELETE" } })).status, 202);
  assert.equal(await w2.records(), 0);
  assert.equal(await w2.count("SELECT COUNT(*) AS n FROM imba_shared_meetings WHERE summary_md<>''"), 0);
});

test("with shared projects off nothing is listed, read or shared", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  assert.equal((await w.share(s.nico, s.projectId, s.newer)).status, 200);
  w.env.ACCOUNT_SHARED_PROJECTS = "off";
  for (const response of [
    await w.list(s.ana, s.projectId, s.nico), await w.read(s.ana, s.projectId, s.newer, s.nico),
    await w.list(s.nico, s.projectId), await w.share(s.nico, s.projectId, s.older), await w.withdraw(s.nico, s.projectId, s.newer),
    await w.request("GET", "/context/shared-meetings/mine", { token: s.nico.token }),
  ]) {
    assert.equal(response.status, 403, response.text);
    assert.equal(response.body.error, "shared_projects_disabled");
  }
  assert.equal((await w.request("GET", `/context/projects/${s.projectId}/meetings/shared`)).status, 401);
});

test("the older automatic publication no longer follows the project switch", async t => {
  for (const [flag, copies] of [[undefined, 0], ["on", 1]]) {
    const w = createTestWorker(t, flag ? { IMBA_LEGACY_AUTO_PUBLISH: flag } : {});
    const s = await w.scenario();
    assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
    const saved = await w.request("POST", "/context/planner/revisions", { token: s.nico.token, body: {
      projectId: s.projectId, sessionId: s.newer.meetingId, summaryMd: "## Resumen\n- Fechas acordadas.",
    } });
    assert.equal(saved.status, 201, saved.text);
    const approved = await w.request("POST", `/context/planner/revisions/${saved.body.id}/approve`, { token: s.nico.token, body: {
      approvedSummaryMd: "## Resumen\n- Fechas aprobadas.", transcriptText: "Texto que la ruta antigua copiaría a todos.",
    } });
    assert.equal(approved.status, 200, approved.text);
    assert.equal(Boolean(approved.body.autoPublication?.published), copies === 1);
    assert.equal(await w.count("SELECT COUNT(*) AS n FROM imba_publications"), copies);
  }
});

test("the switch is the owner's own decision: never inherited, never armed by an old row or a side edit", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  const mine = async who => (await w.request("GET", "/context/shared-meetings/mine", { token: who.token })).body.projects;
  const shown = async who => (await w.request("GET", `/context/projects/${s.projectId}/auto-share`, { token: who.token })).body.autoShareProjectMeetings;

  // A row an earlier build left on has no moment it was turned on: it reads as off and shares nothing.
  await w.db.prepare("INSERT INTO imba_project_auto_share (project_id, user_id, auto_share_project_meetings, internal_domains_json, updated_at) VALUES (?, ?, 1, '[]', ?)")
    .bind(s.projectId, s.nico.userId, "2026-01-01T00:00:00.000Z").run();
  assert.equal(await shown(s.nico), false);
  assert.deepEqual(await mine(s.nico), []);
  assert.equal((await w.share(s.nico, s.projectId, s.newer)).body.error, "project_meeting_sharing_off");
  // Editing only the internal domains does not turn it on.
  const domains = await w.request("PUT", `/context/projects/${s.projectId}/auto-share`, { token: s.nico.token, body: { internalDomains: ["example.test"] } });
  assert.equal(domains.status, 200);
  assert.equal(domains.body.autoShareProjectMeetings, false);
  assert.deepEqual(await mine(s.nico), []);
  assert.equal((await w.share(s.nico, s.projectId, s.newer)).status, 409);

  // Turned on for real; a later domains-only edit keeps it on and keeps its moment.
  assert.equal((await w.turn(s.nico, s.projectId, true)).body.autoShareProjectMeetings, true);
  const since = (await mine(s.nico))[0].sharingSince;
  assert.ok(since);
  assert.equal((await w.request("PUT", `/context/projects/${s.projectId}/auto-share`, { token: s.nico.token, body: { internalDomains: [] } })).body.autoShareProjectMeetings, true);
  assert.equal((await mine(s.nico))[0].sharingSince, since);
  assert.equal((await w.share(s.nico, s.projectId, s.newer)).status, 200);

  // Cora had turned on a row of her own as a co-admin. Becoming owner, she starts with it off.
  assert.equal((await w.turn(s.cora, s.projectId, true)).status, 200);
  const moved = await w.request("POST", `/context/projects/${s.projectId}/transfer-ownership`, { token: s.nico.token, body: { newOwnerUserId: s.cora.userId } });
  assert.equal(moved.status, 200, moved.text);
  assert.equal(await w.records(), 0);
  assert.equal(await shown(s.cora), false);
  assert.deepEqual(await mine(s.cora), []);
  assert.equal(await w.count("SELECT COUNT(*) AS n FROM imba_project_auto_share WHERE auto_share_project_meetings=1"), 0);
});

test("a private mark written in any letter case counts, and a removed transcript takes the meeting with it", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  assert.equal((await w.share(s.nico, s.projectId, s.newer, { summaryMd: "Resumen" })).status, 200);
  assert.equal((await w.share(s.nico, s.projectId, s.older, { summaryMd: "Resumen viejo" })).status, 200);

  // An older row, stored with the Mac's upper-case id, under another project.
  await w.db.prepare("INSERT INTO imba_meeting_visibility (owner_user_id, project_id, meeting_id, visibility_mode, updated_at) VALUES (?, ?, ?, 'private_override', ?)")
    .bind(s.nico.userId, randomUUID(), s.newer.meetingId.toUpperCase(), "2026-01-01T00:00:00.000Z").run();
  assert.deepEqual(w.ids(await w.list(s.ana, s.projectId, s.nico)), [s.older.meetingId]);
  assert.equal((await w.share(s.nico, s.projectId, s.newer)).body.error, "meeting_marked_private");
  assert.deepEqual((await w.request("GET", "/context/shared-meetings/mine", { token: s.nico.token })).body.privateMeetingIds, [s.newer.meetingId]);

  // The owner removes the transcript and keeps the meeting: the summary is not served either.
  const removed = await w.request("DELETE", `/meetings/${s.older.meetingId}/imports/${s.older.recordingId}`, { token: s.nico.token });
  assert.ok(removed.status === 200 || removed.status === 204, removed.text);
  const opened = await w.read(s.ana, s.projectId, s.older, s.nico);
  assert.equal(opened.status, 404);
  assert.equal(opened.body.error, "transcript_removed");
  assert.ok(!opened.text.includes("Resumen viejo"));
  assert.equal((await w.share(s.nico, s.projectId, s.older)).body.error, "transcript_not_found");
});

test("a Mac recording — archived under one id for meeting and recording — is shared, read and retired the same way", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  const id = randomUUID();
  const archived = await w.request("PUT", `/transcript-archive/${id}`, { token: s.nico.token, body: {
    consent: true, title: "Grabada en el Mac", startAt: "2026-06-01T10:00:00.000Z", endAt: "2026-06-01T11:00:00.000Z",
    transcript: "Nico: texto grabado en el Mac.", project: s.project,
  } });
  assert.ok(archived.status === 200 || archived.status === 201, archived.text);
  const mac = { meetingId: id, recordingId: id };
  assert.equal((await w.share(s.nico, s.projectId, mac, { summaryMd: "Resumen del Mac" })).status, 200);
  // It happened before Fran joined, so only someone with the full history reads it.
  assert.deepEqual(w.ids(await w.list(s.fran, s.projectId, s.nico)), []);
  assert.deepEqual(w.ids(await w.list(s.ana, s.projectId, s.nico)), [id]);
  const opened = await w.read(s.ana, s.projectId, mac, s.nico);
  assert.equal(opened.status, 200, opened.text);
  assert.equal(opened.body.meeting.title, "Grabada en el Mac");
  assert.equal(opened.body.meeting.transcriptText, "Nico: texto grabado en el Mac.");
  assert.equal(opened.body.meeting.summaryMd, "Resumen del Mac");
  // The Mac marks it private under the recording's own id: the service retires it by itself.
  assert.equal((await w.visibility(s.nico, s.projectId, mac, "private_override")).status, 200);
  assert.equal(await w.records(), 0);
  assert.equal((await w.read(s.ana, s.projectId, mac, s.nico)).status, 404);
  assert.equal((await w.share(s.nico, s.projectId, mac)).body.error, "meeting_marked_private");
});

test("the older readers — export and the tools for AI — hand a member nothing of a shared meeting", async t => {
  const w = createTestWorker(t, { ACCOUNT_MCP: "on", ACCOUNT_CONTEXT_MCP: "on" });
  const s = await w.scenario();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  assert.equal((await w.share(s.nico, s.projectId, s.newer, { summaryMd: "Resumen que solo sale por la lectura nueva" })).status, 200);
  assert.equal((await w.read(s.ana, s.projectId, s.newer, s.nico)).body.meeting.transcriptText, "Texto nuevo de la revisión.");
  const leaks = text => /Texto nuevo de la revisi|solo sale por la lectura nueva/.test(text);

  for (const path of ["export", "bundle"]) {
    const response = await w.request("GET", `/context/projects/${s.projectId}/${path}?ownerUserId=${s.nico.userId}`, { token: s.ana.token });
    assert.equal(response.status, 200, response.text);
    assert.ok(!leaks(response.text), path);
  }

  const minted = await w.request("POST", "/agent-tokens", { token: s.ana.token, body: { label: "Agente de Ana" } });
  assert.equal(minted.status, 200, minted.text);
  let asked = 0, answered = 0;
  for (const [name, args] of [
    ["list_projects", {}], ["list_meetings", {}], ["search_transcripts", { query: "revisión" }],
    ["get_transcript", { meetingId: s.newer.meetingId }],
    ["get_workspace_index", {}], ["get_project_context", { project: s.projectId }],
    ["list_project_tasks", { project: s.projectId }], ["list_project_decisions", { project: s.projectId }],
    ["list_project_context_items", { project: s.projectId }],
    ["list_meeting_segments", { project: s.projectId, meeting_id: s.newer.meetingId }],
  ]) {
    const response = await accountWorker.fetch(new Request(ORIGIN + "/mcp", {
      method: "POST",
      headers: { authorization: `Bearer ${minted.body.token}`, "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } }),
    }), w.env, { waitUntil: () => {} });
    const text = await response.text();
    assert.ok(response.status < 500, `${name}: ${text}`);
    assert.ok(!leaks(text), name);
    asked += 1;
    if (response.status === 200 && JSON.parse(text).result && !JSON.parse(text).result.isError) answered += 1;
    if (process.env.SHOW_MCP) console.log(name, response.status, text.slice(0, 160));
  }
  assert.equal(asked, 10);
  // The sweep means something only if the tools really answered this member.
  assert.ok(answered >= 6, `only ${answered} tools answered`);
});

test("the new routes have a budget of their own", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  assert.equal((await w.turn(s.nico, s.projectId, true)).status, 200);
  // 300 writes in ten minutes for one person, then a refusal; another person is not affected.
  let last;
  for (let i = 0; i < 300; i += 1) last = await w.withdraw(s.nico, s.projectId, s.newer);
  assert.equal(last.status, 200, last.text);
  const over = await w.share(s.nico, s.projectId, s.newer);
  assert.equal(over.status, 429);
  assert.equal(over.body.error, "rate_limited");
  assert.equal(await w.records(), 0);
  assert.equal((await w.withdraw(s.cora, s.projectId, s.newer)).status, 403);
  // Reads: 900.
  for (let i = 0; i < 900; i += 1) last = await w.list(s.ana, s.projectId, s.nico);
  assert.equal(last.status, 200, last.text);
  assert.equal((await w.list(s.ana, s.projectId, s.nico)).status, 429);
  assert.equal((await w.read(s.ana, s.projectId, s.newer, s.nico)).status, 429);
  assert.equal((await w.list(s.fran, s.projectId, s.nico)).status, 200);
});

test("from_join cannot be backdated through an invitation, even for a later publication", async t => {
  const w = createTestWorker(t);
  const s = await w.scenario();
  const reader = await w.login("new@example.test");
  await w.join(s.nico, s.projectId, reader, "new@example.test", { historicalScope: "from_join", historyCutoffAt: OLD });
  await w.turn(s.nico, s.projectId, true);
  assert.equal((await w.share(s.nico, s.projectId, s.older)).status, 200);
  assert.equal((await w.read(reader, s.projectId, s.older, s.nico)).status, 404);
  assert.equal((await w.read(s.ana, s.projectId, s.older, s.nico)).status, 200);
});

test('historical imported transcripts require both explicit sharing and current member history permission', async t => {
  const w = createTestWorker(t);
  const owner = await w.login('history-owner@example.test');
  const reader = await w.login('history-reader@example.test');
  const projectId = await w.createProject(owner, 'History');
  const project = {id: projectId, name: 'History'};
  // A recording created before the invitation, rather than merely uploaded after joining.
  const old = await w.meeting(owner, {startAt: OLD, project, transcript: 'Earlier imported notes.'});
  await w.join(owner, projectId, reader, 'history-reader@example.test');
  assert.equal((await w.turn(owner, projectId, true)).status, 200);
  assert.equal((await w.read(reader, projectId, old, owner)).status, 404);
  assert.equal((await w.share(owner, projectId, old)).status, 200);
  assert.equal((await w.read(reader, projectId, old, owner)).status, 404);
  const change = scope => w.request('PATCH', `/context/projects/${projectId}/memberships/${reader.userId}`,
    {token: owner.token, body: {historicalScope: scope}});
  assert.equal((await change('full_project')).status, 200);
  assert.equal((await w.read(reader, projectId, old, owner)).body.meeting.transcriptText, 'Earlier imported notes.');
  assert.equal((await change('from_join')).status, 200);
  assert.equal((await w.read(reader, projectId, old, owner)).status, 404);
  assert.deepEqual(w.ids(await w.list(reader, projectId, owner)), []);
});
