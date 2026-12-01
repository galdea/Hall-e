import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {openAccountDatabase} from "../test-support/account.mjs";
import {listMeetings, putMeeting} from "../src/account-meetings.mjs";
import {listProjects, nameKey, putProject} from "../src/account-projects.mjs";

const sqlFile = name => readFileSync(new URL(`../${name}`, import.meta.url), "utf8");

function fixture(t) {
  const env = {ACCOUNT_DB: openAccountDatabase()};
  t.after(() => env.ACCOUNT_DB.close());
  const owner = crypto.randomUUID();
  const put = (user, id, body) => putProject(body, env, user, id);
  const list = async user => (await (await listProjects(env, user)).json()).projects;
  const create = async (user, name, extra = {}) => {
    const id = crypto.randomUUID();
    return {id, response: await put(user, id, {baseRevision: 0, name, ...extra})};
  };
  const meeting = (patch = {}) => ({mutationId: crypto.randomUUID(), baseRevision: 0,
    title: "Taller sintético", startAt: "2026-11-20T09:30:00Z", endAt: "2026-11-20T10:30:00Z", ...patch});
  const labels = async user => (await env.ACCOUNT_DB
    .prepare("SELECT id, name FROM account_projects WHERE user_id=? ORDER BY name").bind(user).all()).results;
  return {env, owner, put, list, create, meeting, labels};
}

const body = response => response.json();

test("the normalised name key matches the vectors every client asserts", async () => {
  const {vectors} = JSON.parse(sqlFile("../docs/project-name-vectors.json"));
  assert.ok(vectors.length >= 20);
  for (const {name, key, why} of vectors) assert.equal(nameKey(name), key, `${why}: ${JSON.stringify(name)}`);
  // The key is what the uniqueness rule compares, so equal keys must mean one project.
  assert.equal(nameKey("Café"), nameKey("  cafe "));
});

test("a create whose normalised name is taken answers with the existing record, archived ones included", async t => {
  const {owner, put, list, create} = fixture(t);
  const first = await create(owner, "Obra del Puerto");
  assert.equal(first.response.status, 200);
  assert.deepEqual((await body(first.response)).project,
    {id: first.id, name: "Obra del Puerto", revision: 1, deleted: false, archived: false});

  const second = await create(owner, "  obra  del   puerto ");
  assert.equal(second.response.status, 409);
  const taken = await body(second.response);
  assert.equal(taken.error, "name_taken");
  assert.equal(taken.project.id, first.id);
  assert.equal(taken.project.name, "Obra del Puerto");
  assert.deepEqual((await list(owner)).map(p => p.id), [first.id]);

  // Archiving is the ordinary reversible action, and an archived project still owns its name.
  assert.equal((await put(owner, first.id, {baseRevision: 1, name: "Obra del Puerto", archived: true})).status, 200);
  const archived = await create(owner, "OBRA DEL PUERTO");
  assert.equal(archived.response.status, 409);
  const adopted = (await body(archived.response)).project;
  assert.deepEqual([adopted.id, adopted.archived, adopted.revision], [first.id, true, 2]);
  // The client adopts and un-archives through an ordinary edit; nothing resets on the service.
  assert.equal((await put(owner, first.id, {baseRevision: 2, name: "Obra del Puerto", archived: false})).status, 200);
  assert.deepEqual((await list(owner)).map(p => [p.archived, p.revision]), [[false, 3]]);

  const accented = await create(owner, "Café");
  assert.equal(accented.response.status, 200);
  assert.equal((await create(owner, "cafe")).response.status, 409);
  assert.equal((await create(owner, "CAFÉ")).response.status, 409);
});

test("replayed creates, renames and deletes are idempotent without a receipt table", async t => {
  const {owner, put, list, create} = fixture(t);
  const {id, response} = await create(owner, "Obra");
  assert.equal(response.status, 200);
  // A replayed create is answered with the record the client already has, which it adopts.
  const replayed = await put(owner, id, {baseRevision: 0, name: "Obra"});
  assert.equal(replayed.status, 409);
  assert.deepEqual(await body(replayed), {error: "name_taken",
    project: {id, name: "Obra", revision: 1, deleted: false, archived: false}});

  const rename = {baseRevision: 1, name: "Obra nueva"};
  assert.equal((await (await put(owner, id, rename)).json()).project.revision, 2);
  const replayedRename = await put(owner, id, rename);
  assert.equal(replayedRename.status, 409);
  const parked = await body(replayedRename);
  // The returned row already carries the intended change, so the client clears its queue entry.
  assert.deepEqual([parked.error, parked.project.name, parked.project.revision],
    ["revision_conflict", "Obra nueva", 2]);

  const remove = {baseRevision: 2, deleted: true};
  const deleted = (await body(await put(owner, id, remove))).project;
  assert.deepEqual(deleted, {id, name: null, revision: 3, deleted: true, archived: false});
  const replayedDelete = await put(owner, id, remove);
  assert.equal(replayedDelete.status, 409);
  assert.deepEqual((await body(replayedDelete)).project, deleted);
  assert.deepEqual(await list(owner), [deleted]);
});

test("two devices creating the same name at once settle on one project", async t => {
  const {owner, put, list} = fixture(t);
  const ids = [crypto.randomUUID(), crypto.randomUUID()];
  const responses = await Promise.all(ids.map((id, index) =>
    put(owner, id, {baseRevision: 0, name: index === 0 ? "Obra" : "obra"})));
  assert.deepEqual(responses.map(r => r.status).sort(), [200, 409]);
  const live = await list(owner);
  assert.equal(live.length, 1);
  const loser = await body(responses[responses.findIndex(r => r.status === 409)]);
  assert.equal(loser.error, "name_taken");
  assert.equal(loser.project.id, live[0].id);
});

test("two devices renaming at once: one wins and the loser is parked with the server row", async t => {
  const {owner, put, list, create} = fixture(t);
  const {id} = await create(owner, "Obra");
  const responses = await Promise.all(["Obra del norte", "Obra del sur"].map(name =>
    put(owner, id, {baseRevision: 1, name})));
  assert.deepEqual(responses.map(r => r.status).sort(), [200, 409]);
  const [current] = await list(owner);
  assert.equal(current.revision, 2);
  const loser = await body(responses[responses.findIndex(r => r.status === 409)]);
  assert.equal(loser.error, "revision_conflict");
  assert.deepEqual(loser.project, current);
});

test("a rename racing a delete loses to the delete, which keeps no name", async t => {
  const {owner, put, list, create} = fixture(t);
  const {id} = await create(owner, "Obra");
  const responses = await Promise.all([
    put(owner, id, {baseRevision: 1, deleted: true}),
    put(owner, id, {baseRevision: 1, name: "Obra renombrada"}),
  ]);
  assert.deepEqual(responses.map(r => r.status), [200, 409]);
  const [tombstone] = await list(owner);
  assert.deepEqual([tombstone.deleted, tombstone.name], [true, null]);
  assert.equal((await body(responses[1])).error, "revision_conflict");

  // A rename arriving later against the stale revision is answered the same way.
  const late = await put(owner, id, {baseRevision: 1, name: "Obra renombrada"});
  assert.equal(late.status, 409);
  assert.deepEqual((await body(late)).project, tombstone);
  // A tombstone is terminal: no edit revives it, not even at its own revision.
  assert.equal((await put(owner, id, {baseRevision: 2, name: "Obra"})).status, 409);
  assert.equal((await put(owner, id, {baseRevision: 2, deleted: true})).status, 409);
});

test("archiving and un-archiving need no name, and a replay is answered with the server row", async t => {
  const {owner, put, list, create} = fixture(t);
  const {id} = await create(owner, "Obra");
  const archive = {baseRevision: 1, archived: true};
  assert.deepEqual((await body(await put(owner, id, archive))).project,
    {id, name: "Obra", revision: 2, deleted: false, archived: true});
  const replay = await put(owner, id, archive);
  assert.equal(replay.status, 409);
  assert.deepEqual(await body(replay), {error: "revision_conflict",
    project: {id, name: "Obra", revision: 2, deleted: false, archived: true}});
  assert.deepEqual((await body(await put(owner, id, {baseRevision: 2, archived: false}))).project,
    {id, name: "Obra", revision: 3, deleted: false, archived: false});
  // A rename alone keeps the archived flag it found.
  await put(owner, id, {baseRevision: 3, archived: true});
  assert.deepEqual((await body(await put(owner, id, {baseRevision: 4, name: "Obra vieja"}))).project,
    {id, name: "Obra vieja", revision: 5, deleted: false, archived: true});
  assert.deepEqual(await list(owner), [{id, name: "Obra vieja", revision: 5, deleted: false, archived: true}]);
});

test("a delete that loses a race is a conflict, never a false project_in_use", async t => {
  const {owner, put, list, create} = fixture(t);
  for (const other of [{baseRevision: 1, name: "Obra renombrada"}, {baseRevision: 1, archived: true}]) {
    const {id} = await create(owner, `Obra ${JSON.stringify(other)}`);
    // The rename or archive is sent first, so the delete is the one that finds a stale revision.
    const [winner, loser] = await Promise.all([put(owner, id, other), put(owner, id, {baseRevision: 1, deleted: true})]);
    assert.equal(winner.status, 200, JSON.stringify(other));
    assert.equal(loser.status, 409);
    const parked = await body(loser);
    // The project has no meetings, so "reassign its meetings" would be impossible advice.
    assert.equal(parked.error, "revision_conflict", JSON.stringify(parked));
    assert.deepEqual(parked.project, (await body(winner)).project);
    assert.equal((await list(owner)).find(p => p.id === id).deleted, false);
  }
});

test("only an empty project can be deleted and its name is released afterwards", async t => {
  const {env, owner, put, list, create, meeting, labels} = fixture(t);
  const {id} = await create(owner, "Obra");
  const meetingId = crypto.randomUUID();
  assert.equal((await putMeeting(meeting({project: {id, name: "Obra"}}), env, owner, meetingId)).status, 200);

  const refused = await put(owner, id, {baseRevision: 1, deleted: true});
  assert.equal(refused.status, 409);
  assert.deepEqual(await body(refused), {error: "project_in_use", meetings: 1});
  assert.deepEqual((await list(owner)).map(p => [p.deleted, p.revision]), [[false, 1]]);

  // Archive is offered instead and stays reversible.
  assert.equal((await put(owner, id, {baseRevision: 1, name: "Obra", archived: true})).status, 200);
  assert.equal((await list(owner))[0].archived, true);

  // Reassigning the meeting empties the project, and only then does the delete go through.
  await putMeeting(meeting({baseRevision: 1, mutationId: crypto.randomUUID(), project: null}), env, owner, meetingId);
  const removed = await put(owner, id, {baseRevision: 2, deleted: true});
  assert.equal(removed.status, 200);
  assert.deepEqual((await body(removed)).project, {id, name: null, revision: 3, deleted: true, archived: true});
  // The tombstone holds no name in either table, so the name is free again.
  assert.deepEqual(await labels(owner), []);
  const reused = await create(owner, "obra");
  assert.equal(reused.response.status, 200);
  assert.deepEqual((await list(owner)).map(p => [p.id, p.deleted]).sort(), [[id, true], [reused.id, false]].sort());
});

test("a meeting write adopts a taken name, creates a free one and never resurrects a tombstone", async t => {
  const {env, owner, put, list, create, meeting, labels} = fixture(t);
  const registered = await create(owner, "Obra del Puerto");

  // The old-client path: a derived id the service has never seen, whose name key is already taken.
  const derived = crypto.randomUUID(), firstMeeting = crypto.randomUUID();
  const adopted = await (await putMeeting(
    meeting({project: {id: derived, name: "obra del puerto"}}), env, owner, firstMeeting)).json();
  assert.equal(adopted.meeting.project.id, registered.id);
  assert.equal(adopted.meeting.project.name, "Obra del Puerto");
  assert.deepEqual((await labels(owner)).map(row => row.id), [registered.id]);

  // A free name creates a registry record at revision 1, visible to both devices.
  const fresh = crypto.randomUUID(), secondMeeting = crypto.randomUUID();
  const created = await (await putMeeting(
    meeting({project: {id: fresh, name: "Cantera"}}), env, owner, secondMeeting)).json();
  assert.equal(created.meeting.project.id, fresh);
  assert.deepEqual((await list(owner)).find(p => p.id === fresh),
    {id: fresh, name: "Cantera", revision: 1, deleted: false, archived: false});

  // A tombstoned id is consulted first: the edit is accepted and carries no project.
  await putMeeting(meeting({baseRevision: 1, mutationId: crypto.randomUUID(), project: null}), env, owner, secondMeeting);
  assert.equal((await put(owner, fresh, {baseRevision: 1, deleted: true})).status, 200);
  const thirdMeeting = crypto.randomUUID();
  const refused = await (await putMeeting(
    meeting({project: {id: fresh, name: "Cantera"}}), env, owner, thirdMeeting)).json();
  assert.equal(refused.meeting.project, null);
  assert.equal((await list(owner)).find(p => p.id === fresh).deleted, true);
  assert.deepEqual((await labels(owner)).map(row => row.id), [registered.id]);

  // An assignment to a tombstoned id clears an association the same meeting already had.
  await putMeeting(meeting({baseRevision: 1, mutationId: crypto.randomUUID(),
    project: {id: registered.id, name: "Obra del Puerto"}}), env, owner, thirdMeeting);
  const cleared = await (await putMeeting(meeting({baseRevision: 2, mutationId: crypto.randomUUID(),
    project: {id: fresh, name: "Cantera"}}), env, owner, thirdMeeting)).json();
  assert.equal(cleared.meeting.project, null);
});

test("one account's projects, names and ids never reach another", async t => {
  const {env, owner, put, list, create, meeting} = fixture(t);
  const stranger = crypto.randomUUID();
  const mine = await create(owner, "Obra");
  // The same normalised name is free in another account.
  const theirs = await create(stranger, "obra");
  assert.equal(theirs.response.status, 200);
  assert.deepEqual((await list(owner)).map(p => p.id), [mine.id]);
  assert.deepEqual((await list(stranger)).map(p => p.id), [theirs.id]);

  // Another account's id resolves to nothing, and a meeting write mints the stranger's own record.
  assert.equal((await put(stranger, mine.id, {baseRevision: 1, name: "Obra"})).status, 404);
  const meetingId = crypto.randomUUID();
  const linked = await (await putMeeting(
    meeting({project: {id: mine.id, name: "Otra cosa"}}), env, stranger, meetingId)).json();
  assert.equal(linked.meeting.project.id, mine.id);
  assert.equal(linked.meeting.project.name, "Otra cosa");
  assert.deepEqual((await list(owner)).map(p => [p.id, p.name]), [[mine.id, "Obra"]]);
  assert.equal((await list(stranger)).length, 2);

  // Deleting the stranger's project leaves this account untouched.
  assert.equal((await put(stranger, theirs.id, {baseRevision: 1, deleted: true})).status, 200);
  assert.deepEqual((await list(owner)).map(p => p.deleted), [false]);
});

test("a project write bumps the account version and leaves other accounts idle", async t => {
  const {env, owner, put, create} = fixture(t);
  const version = async user => (await (await listMeetings(env, user, async () => [])).json()).version;
  const stranger = crypto.randomUUID();
  const before = await version(owner), strangerBefore = await version(stranger);
  const {id} = await create(owner, "Obra");
  const afterCreate = await version(owner);
  assert.notEqual(afterCreate, before);
  assert.equal(await version(stranger), strangerBefore);
  await put(owner, id, {baseRevision: 1, name: "Obra", archived: true});
  const afterArchive = await version(owner);
  assert.notEqual(afterArchive, afterCreate);
  await put(owner, id, {baseRevision: 2, deleted: true});
  assert.notEqual(await version(owner), afterArchive);
});

test("names are bounded, control characters are refused and a name that normalises away is refused", async t => {
  const {owner, put, create} = fixture(t);
  for (const name of ["", "   ", "́", "Obra\u0007", "x".repeat(121), 42, null, undefined]) {
    assert.equal((await create(owner, name)).response.status, 400, JSON.stringify(name));
  }
  assert.equal((await create(owner, "x".repeat(120))).response.status, 200);
  const id = crypto.randomUUID();
  for (const change of [{}, {baseRevision: -1}, {baseRevision: 1.5, name: "Obra"},
    {baseRevision: 0, deleted: true}, {baseRevision: 1, name: "Obra", archived: "yes"},
    // A create must name the project, and an edit must change something.
    {baseRevision: 0, archived: true}, {baseRevision: 1}]) {
    assert.equal((await put(owner, id, change)).status, 400, JSON.stringify(change));
  }
  assert.equal((await put(owner, id, {baseRevision: 1, name: "Obra"})).status, 404);
});

test("a live project whose name row an older build removed is reported, not dropped", async t => {
  const {env, owner, list, create} = fixture(t);
  const {id} = await create(owner, "Obra");
  // A rollback past this change resumes deleting labels no meeting references.
  await env.ACCOUNT_DB.prepare("DELETE FROM account_projects WHERE user_id=? AND id=?").bind(owner, id).run();
  assert.deepEqual(await list(owner), [{id, name: null, revision: 1, deleted: false, archived: false}]);
});

test("the backfill adopts existing labels once, keys a collision provisionally and the re-key pass repairs it", async t => {
  const {env, owner, put, list} = fixture(t);
  const db = env.ACCOUNT_DB;
  const [accented, plain, upper] = [crypto.randomUUID(), crypto.randomUUID(), crypto.randomUUID()].sort();
  for (const [id, name] of [[accented, "Café"], [plain, " Obra "], [upper, "OBRA"]]) {
    await db.prepare("INSERT INTO account_projects VALUES (?,?,?)").bind(owner, id, name).run();
  }
  const backfill = sqlFile("account-sync-projects.sql");
  for (let run = 0; run < 2; run++) await db.exec(backfill);
  const keys = async () => Object.fromEntries((await db.prepare(
    "SELECT id, name_key, revision, deleted FROM account_project_state WHERE user_id=?").bind(owner).all())
    .results.map(row => [row.id, row.name_key]));
  const backfilled = await keys();
  assert.equal(Object.keys(backfilled).length, 3);
  // SQLite cannot casefold or decompose, so "Café" keeps its accent until the Worker repairs it.
  assert.equal(backfilled[accented], "café");
  // The colliding pair: the lowest id keeps the plain key, the other takes an unforgeable one.
  const [kept, provisional] = [plain, upper].sort();
  assert.equal(backfilled[kept], "obra");
  assert.equal(backfilled[provisional], `obra\u001f${provisional}`);

  // The re-key pass runs on the next request, repairs what it can and leaves the collision visible.
  const repaired = await list(owner);
  assert.equal(repaired.length, 3);
  const afterRekey = await keys();
  assert.equal(afterRekey[accented], "cafe");
  assert.equal(afterRekey[kept], "obra");
  assert.equal(afterRekey[provisional], `obra\u001f${provisional}`);
  // Nothing was renamed, nothing was deleted and no revision moved.
  assert.deepEqual(repaired.map(p => [p.revision, p.deleted]), [[1, false], [1, false], [1, false]]);
  assert.deepEqual((await db.prepare("SELECT name FROM account_projects WHERE user_id=? ORDER BY name")
    .bind(owner).all()).results.map(row => row.name), ["Café", " Obra ", "OBRA"].sort());

  // Repairing the collision is the user's merge-or-rename decision; a free name takes effect at once.
  assert.equal((await put(owner, provisional, {baseRevision: 1, name: "Obra vieja"})).status, 200);
  assert.equal((await keys())[provisional], "obra vieja");
  // The repaired key now participates in the uniqueness rule.
  assert.equal((await put(owner, accented, {baseRevision: 1, name: "obra  vieja"})).status, 409);
  // Re-running the backfill over a populated table changes nothing.
  for (let run = 0; run < 2; run++) await db.exec(backfill);
  assert.deepEqual(await keys(), {...afterRekey, [provisional]: "obra vieja"});
});

test("the registry schema and the retention backfill both re-apply without touching a project", async t => {
  const {env, owner, list, create} = fixture(t);
  const db = env.ACCOUNT_DB;
  const {id} = await create(owner, "Obra sin reuniones");
  const before = await list(owner);
  for (let run = 0; run < 2; run++) {
    await db.exec(sqlFile("account-sync-projects.sql"));
    await db.exec(sqlFile("account-versions.sql"));
    await db.exec(sqlFile("account-retention.sql"));
  }
  // An empty project survives a re-applied schema; the orphan delete is gone from retention.
  assert.deepEqual(await list(owner), before);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_projects WHERE user_id=? AND id=?")
    .bind(owner, id).first("n"), 1);
});

test("an empty project survives later meeting writes and a meeting delete", async t => {
  const {env, owner, list, create, meeting} = fixture(t);
  const {id} = await create(owner, "Obra sin reuniones");
  const other = crypto.randomUUID(), meetingId = crypto.randomUUID();
  await putMeeting(meeting({project: {id: other, name: "Cantera"}}), env, owner, meetingId);
  await putMeeting(meeting({baseRevision: 1, mutationId: crypto.randomUUID(), deleted: true}), env, owner, meetingId);
  assert.deepEqual((await list(owner)).map(p => [p.id, p.deleted]).sort(), [[id, false], [other, false]].sort());
});
