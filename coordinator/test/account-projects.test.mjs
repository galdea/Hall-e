import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {openAccountDatabase} from "../test-support/account.mjs";
import {listMeetings, putMeeting} from "../src/account-meetings.mjs";
import {handleProjects, listProjects, nameKey, putProject} from "../src/account-projects.mjs";

const sqlFile = name => readFileSync(new URL(`../${name}`, import.meta.url), "utf8");
const secondSlot = {startAt:"2026-11-20T10:30:00Z",endAt:"2026-11-20T11:30:00Z"};
const thirdSlot = {startAt:"2026-11-20T11:30:00Z",endAt:"2026-11-20T12:30:00Z"};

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
  // Read straight from both tables: `list` runs the re-key pass first, which would hide a key the
  // write left disagreeing with the name row.
  const registry = async user => (await env.ACCOUNT_DB.prepare(
    `SELECT s.id, s.revision, s.deleted, s.archived, s.name_key, p.name FROM account_project_state s
     LEFT JOIN account_projects p ON p.user_id=s.user_id AND p.id=s.id WHERE s.user_id=? ORDER BY s.id`)
    .bind(user).all()).results;
  // ADR 0009 section 1: the key the uniqueness index compares must be the key of the name the
  // client sees, for every live row, and a tombstone must hold no name in either table.
  const consistent = async (user, where) => {
    for (const row of await registry(user)) {
      if (row.deleted) {
        assert.deepEqual([row.name_key, row.name ?? null], [null, null], `${where}: tombstone ${row.id}`);
        continue;
      }
      assert.equal(typeof row.name, "string", `${where}: live project ${row.id} has no name row`);
      assert.equal(row.name_key, nameKey(row.name), `${where}: ${row.id} named ${JSON.stringify(row.name)}`);
    }
  };
  const label = (user, id, name) =>
    env.ACCOUNT_DB.prepare("INSERT INTO account_projects VALUES (?,?,?)").bind(user, id, name).run();
  return {env, owner, put, list, create, meeting, labels, registry, consistent, label};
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
    meeting({...secondSlot,project: {id: fresh, name: "Cantera"}}), env, owner, secondMeeting)).json();
  assert.equal(created.meeting.project.id, fresh);
  assert.deepEqual((await list(owner)).find(p => p.id === fresh),
    {id: fresh, name: "Cantera", revision: 1, deleted: false, archived: false});

  // A tombstoned id is consulted first: the edit is accepted and carries no project.
  await putMeeting(meeting({...secondSlot,baseRevision: 1, mutationId: crypto.randomUUID(), project: null}), env, owner, secondMeeting);
  assert.equal((await put(owner, fresh, {baseRevision: 1, deleted: true})).status, 200);
  const thirdMeeting = crypto.randomUUID();
  const refused = await (await putMeeting(
    meeting({...thirdSlot,project: {id: fresh, name: "Cantera"}}), env, owner, thirdMeeting)).json();
  assert.equal(refused.meeting.project, null);
  assert.equal((await list(owner)).find(p => p.id === fresh).deleted, true);
  assert.deepEqual((await labels(owner)).map(row => row.id), [registered.id]);

  // An assignment to a tombstoned id clears an association the same meeting already had.
  await putMeeting(meeting({...thirdSlot,baseRevision: 1, mutationId: crypto.randomUUID(),
    project: {id: registered.id, name: "Obra del Puerto"}}), env, owner, thirdMeeting);
  const cleared = await (await putMeeting(meeting({...thirdSlot,baseRevision: 2, mutationId: crypto.randomUUID(),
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

test("a meeting write naming a project whose name row was lost keeps the edit and carries no project", async t => {
  const {env, owner, list, create, meeting} = fixture(t);
  const {id} = await create(owner, "Obra");
  const other = await create(owner, "Cantera");
  const meetingId = crypto.randomUUID();
  assert.equal((await putMeeting(meeting({project: {id: other.id, name: "Cantera"}}), env, owner, meetingId)).status, 200);
  // A rollback past this change resumes deleting unused labels, leaving a live state row alone.
  await env.ACCOUNT_DB.prepare("DELETE FROM account_projects WHERE user_id=? AND id=?").bind(owner, id).run();

  // A desynced id must degrade like a tombstone, not fail the whole meeting edit with a blanket 503.
  const edited = await putMeeting(meeting({baseRevision: 1, mutationId: crypto.randomUUID(),
    title: "Taller renombrado", project: {id, name: "Obra"}}), env, owner, meetingId);
  assert.equal(edited.status, 200);
  const saved = (await body(edited)).meeting;
  assert.deepEqual([saved.title, saved.revision, saved.project], ["Taller renombrado", 2, null]);

  // The adoption branch is answered the same way: an unknown id whose key the desynced project holds.
  const adopting = await putMeeting(meeting({baseRevision: 2, mutationId: crypto.randomUUID(),
    title: "Taller otra vez", project: {id: crypto.randomUUID(), name: "obra"}}), env, owner, meetingId);
  assert.equal(adopting.status, 200);
  const again = (await body(adopting)).meeting;
  assert.deepEqual([again.title, again.revision, again.project], ["Taller otra vez", 3, null]);
  // Nothing was resurrected, and the registry still reports the desynced row.
  assert.deepEqual((await list(owner)).map(p => [p.id, p.name]).sort(), [[id, null], [other.id, "Cantera"]].sort());
});

test("a create repairs a name row left behind by a Worker that had no registry", async t => {
  const {owner, put, list, registry, consistent, label} = fixture(t);
  const legacy = crypto.randomUUID();
  // The rollout and rollback window: the label exists, the state row does not.
  await label(owner, legacy, "Obra vieja");

  const repaired = await put(owner, legacy, {baseRevision: 0, name: "Obra nueva"});
  assert.equal(repaired.status, 200);
  assert.deepEqual(await body(repaired),
    {project: {id: legacy, name: "Obra nueva", revision: 1, deleted: false, archived: false}});
  // The answer is the truth in both tables, not a key written beside a stale name.
  assert.deepEqual((await registry(owner)).map(row => ({...row})),
    [{id: legacy, revision: 1, deleted: 0, archived: 0, name_key: "obra nueva", name: "Obra nueva"}]);
  await consistent(owner, "legacy create");

  // The replay is the ordinary adoption answer, and the old name is gone for good.
  const replay = await put(owner, legacy, {baseRevision: 0, name: "Obra nueva"});
  assert.equal(replay.status, 409);
  assert.equal((await body(replay)).error, "name_taken");
  assert.equal((await put(owner, legacy, {baseRevision: 0, name: "Obra vieja"})).status, 409);
  assert.deepEqual(await list(owner),
    [{id: legacy, name: "Obra nueva", revision: 1, deleted: false, archived: false}]);
});

test("a create against a legacy name row whose new name is taken changes nothing", async t => {
  const {owner, put, create, registry, consistent, labels, label} = fixture(t);
  const holder = await create(owner, "Cantera");
  const legacy = crypto.randomUUID();
  await label(owner, legacy, "Obra vieja");

  const refused = await put(owner, legacy, {baseRevision: 0, name: "  CANTERA "});
  assert.equal(refused.status, 409);
  const taken = await body(refused);
  assert.equal(taken.error, "name_taken");
  assert.equal(taken.project.id, holder.id);
  // The repair never takes a name another project holds, and it registers nothing on the way.
  assert.deepEqual((await labels(owner)).map(row => row.name).sort(), ["Cantera", "Obra vieja"]);
  assert.deepEqual((await registry(owner)).map(row => row.id), [holder.id]);
  await consistent(owner, "legacy collision");
});

test("GET projects answers the account version and an unchanged account cheaply", async t => {
  const {env, owner, put, create} = fixture(t);
  const get = (user, since) => handleProjects(
    new Request(`https://account.example/account/v1/projects${since === undefined ? "" : `?since=${since}`}`),
    env, user, undefined);
  const stranger = crypto.randomUUID();

  const empty = await body(await get(owner));
  assert.deepEqual(empty.projects, []);
  assert.equal(typeof empty.version, "string");
  assert.deepEqual(await body(await get(owner, empty.version)), {unchanged: true, version: empty.version});

  const {id} = await create(owner, "Obra");
  const afterCreate = await body(await get(owner, empty.version));
  assert.notEqual(afterCreate.version, empty.version);
  // The full answer keeps the shape older clients read, with the version added beside it.
  assert.deepEqual(afterCreate.projects, [{id, name: "Obra", revision: 1, deleted: false, archived: false}]);
  assert.deepEqual(await body(await get(owner, afterCreate.version)), {unchanged: true, version: afterCreate.version});

  // Another account's write is not this account's change.
  await create(stranger, "Cantera");
  assert.deepEqual(await body(await get(owner, afterCreate.version)), {unchanged: true, version: afterCreate.version});
  // A rename, an archive and a delete each move it on.
  for (const change of [{baseRevision: 1, name: "Obra nueva"}, {baseRevision: 2, archived: true},
    {baseRevision: 3, deleted: true}]) {
    const before = (await body(await get(owner))).version;
    assert.equal((await put(owner, id, change)).status, 200, JSON.stringify(change));
    const now = await body(await get(owner, before));
    assert.notEqual(now.version, before, JSON.stringify(change));
    assert.equal(now.unchanged, undefined);
  }
});

test("a rename to an already-taken name is refused with name_taken, archived holders included", async t => {
  const {owner, put, list, create, consistent} = fixture(t);
  const held = await create(owner, "Obra del Puerto");
  const other = await create(owner, "Cantera");

  const refused = await put(owner, other.id, {baseRevision: 1, name: "  obra  del   PUERTO "});
  assert.equal(refused.status, 409);
  assert.deepEqual(await body(refused), {error: "name_taken",
    project: {id: held.id, name: "Obra del Puerto", revision: 1, deleted: false, archived: false}});
  // The refused rename left its own row exactly as it was.
  assert.deepEqual((await list(owner)).find(p => p.id === other.id),
    {id: other.id, name: "Cantera", revision: 1, deleted: false, archived: false});

  // An archived project is still a live row and still owns its name.
  assert.equal((await put(owner, held.id, {baseRevision: 1, archived: true})).status, 200);
  const againstArchived = await put(owner, other.id, {baseRevision: 1, name: "obra del puerto"});
  assert.equal(againstArchived.status, 409);
  const parked = await body(againstArchived);
  assert.deepEqual([parked.error, parked.project.id, parked.project.archived, parked.project.revision],
    ["name_taken", held.id, true, 2]);

  // A rename that only changes case is not a collision with the project itself.
  assert.deepEqual((await body(await put(owner, held.id, {baseRevision: 2, name: "OBRA DEL PUERTO"}))).project,
    {id: held.id, name: "OBRA DEL PUERTO", revision: 3, deleted: false, archived: true});
  await consistent(owner, "case-only self rename");
});

test("every kind of write leaves the registry key agreeing with the name the client sees", async t => {
  const {env, owner, put, create, meeting, registry, consistent, label} = fixture(t);
  const check = consistent.bind(null, owner);
  const {id} = await create(owner, "Obra");
  await check("create");
  assert.equal((await create(owner, "  OBRA ")).response.status, 409);
  await check("create refused as name_taken");
  await put(owner, id, {baseRevision: 1, name: "Obra nueva"});
  await check("rename");
  await put(owner, id, {baseRevision: 2, name: "OBRA NUEVA"});
  await check("case-only rename");
  await put(owner, id, {baseRevision: 3, archived: true});
  await check("archive");
  await put(owner, id, {baseRevision: 4, archived: false});
  await check("un-archive");

  // The meeting path writes the same two tables: a free name creates, a taken one adopts.
  const meetingId = crypto.randomUUID();
  await putMeeting(meeting({project: {id: crypto.randomUUID(), name: "Cantera"}}), env, owner, meetingId);
  await check("meeting write creating a project");
  await putMeeting(meeting({baseRevision: 1, mutationId: crypto.randomUUID(),
    project: {id: crypto.randomUUID(), name: "obra  nueva"}}), env, owner, meetingId);
  await check("meeting write adopting a project");

  // A legacy name row repaired from either path.
  const legacy = crypto.randomUUID();
  await label(owner, legacy, "Etiqueta vieja");
  await put(owner, legacy, {baseRevision: 0, name: "Etiqueta nueva"});
  await check("create repairing a legacy name row");
  const secondLegacy = crypto.randomUUID(), secondMeeting = crypto.randomUUID();
  await label(owner, secondLegacy, "Otra etiqueta vieja");
  await putMeeting(meeting({...secondSlot,project: {id: secondLegacy, name: "Otra etiqueta nueva"}}), env, owner, secondMeeting);
  await check("meeting write over a legacy name row");

  // Two devices creating different names at the same id: one wins, and the loser renames nothing.
  const contested = crypto.randomUUID();
  const raced = await Promise.all([{baseRevision: 0, name: "Alfa"}, {baseRevision: 0, name: "Beta"}]
    .map(change => put(owner, contested, change)));
  await check("two creates racing at one id");
  assert.deepEqual(raced.map(r => r.status).sort(), [200, 409]);
  // Two spellings of one name at one id: the loser is told to adopt, never parked as a conflict.
  const alias = crypto.randomUUID();
  const spellings = await Promise.all([{baseRevision: 0, name: "Gamma"}, {baseRevision: 0, name: "GAMMA"}]
    .map(change => put(owner, alias, change)));
  await check("two spellings racing at one id");
  assert.deepEqual(spellings.map(r => r.status).sort(), [200, 409]);
  const lost = await body(spellings.find(r => r.status === 409));
  assert.deepEqual([lost.error, lost.project.id, lost.project.revision], ["name_taken", alias, 1]);

  // A tombstone holds no name anywhere, and the freed name is consistent again when it is reused.
  const empty = await create(owner, "Sin reuniones");
  assert.equal((await put(owner, empty.id, {baseRevision: 1, deleted: true})).status, 200);
  await check("delete");
  assert.equal((await create(owner, "sin reuniones")).response.status, 200);
  await check("create reusing a released name");
  // Every write above is accounted for: the renamed project, the meeting's own, the two repaired
  // legacy rows, the two contested ids, the tombstone and the project that reused its name.
  assert.equal((await registry(owner)).length, 8);
});
