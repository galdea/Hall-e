import {accountJSON, accountVersion, isAccountId, nameKey, projectName} from "./account-meetings.mjs";

export {nameKey, projectName};

const fail = (error, status) => accountJSON({error}, status);

const record = row => ({id: row.id, name: row.deleted ? null : row.name ?? null,
  revision: row.revision, deleted: Boolean(row.deleted), archived: Boolean(row.archived)});

// A live state row whose name row is missing is reported rather than failing the request: a rollback
// past this change resumes deleting unused labels and can leave exactly that pair behind.
const projectRows = `SELECT s.id, s.revision, s.deleted, s.archived, s.name_key, p.name
  FROM account_project_state s
  LEFT JOIN account_projects p ON p.user_id=s.user_id AND p.id=s.id
  WHERE s.user_id=?`;

const readOne = (db, userId, id) => db.prepare(projectRows + " AND s.id=?").bind(userId, id);
const keyHolder = (db, userId, key) =>
  db.prepare(projectRows + " AND s.deleted=0 AND s.name_key=?").bind(userId, key);

// The backfill in account-sync-projects.sql can only write an ASCII key, and waiting for a rename
// would never repair a project nobody renames. This one pass replaces every provisional key the
// Worker can recompute, leaves a row whose recomputed key is already taken on its provisional key,
// and never touches the revision, so a device sees no spurious change. It is idempotent and is a
// no-op on an account whose keys already agree, which is every account after the first pass.
export async function rekeyProjects(env, userId) {
  const db = env.ACCOUNT_DB;
  const {results} = await db.prepare(
    `SELECT s.id, s.name_key, p.name FROM account_project_state s
     JOIN account_projects p ON p.user_id=s.user_id AND p.id=s.id
     WHERE s.user_id=? AND s.deleted=0`).bind(userId).all();
  const stale = results.filter(row => nameKey(row.name) !== row.name_key && nameKey(row.name) !== "");
  if (!stale.length) return;
  await db.batch(stale.map(row => db.prepare(
    `UPDATE account_project_state SET name_key=? WHERE user_id=? AND id=? AND name_key=? AND deleted=0
       AND NOT EXISTS (SELECT 1 FROM account_project_state other
                       WHERE other.user_id=? AND other.deleted=0 AND other.name_key=? AND other.id<>?)`)
    .bind(nameKey(row.name), userId, row.id, row.name_key, userId, nameKey(row.name), row.id)));
}

// Gated by the same account version as `GET meetings`, so an unchanged account costs one cheap
// round trip. `since=` means "unchanged or the whole list", never a cursor. ADR 0009 section 5.
export async function listProjects(env, userId, since = null) {
  const version = await accountVersion(env, userId);
  if (since === version) return accountJSON({unchanged: true, version});
  await rekeyProjects(env, userId);
  const {results} = await env.ACCOUNT_DB.prepare(projectRows + " ORDER BY s.id").bind(userId).all();
  return accountJSON({version, projects: results.map(record)});
}

function change(body) {
  if (!body || !Number.isSafeInteger(body.baseRevision) || body.baseRevision < 0) return null;
  if (body.deleted !== undefined && typeof body.deleted !== "boolean") return null;
  if (body.archived !== undefined && typeof body.archived !== "boolean") return null;
  const deleted = body.deleted === true;
  if (deleted && body.baseRevision === 0) return null;
  if (deleted) return {base: body.baseRevision, deleted, name: null, key: null, archived: null};
  const archived = body.archived === undefined ? null : body.archived;
  // `name` is optional on an edit, so archiving alone is one call; a create must name the project.
  if (body.name === undefined) {
    if (body.baseRevision === 0 || archived === null) return null;
    return {base: body.baseRevision, deleted, name: null, key: null, archived};
  }
  const name = projectName(body.name);
  if (!name) return null;
  const key = nameKey(name);
  // A name that normalises away cannot take part in the uniqueness rule, so it is refused outright.
  if (!key) return null;
  return {base: body.baseRevision, deleted, name, key, archived};
}

// Every write is one D1 batch, and every guard lives in SQL: a losing insert or update must do
// nothing rather than raise the unique index or the foreign key, which would roll the batch back.
// The outcome is read from the row the batch returns, so a replay and a race classify alike.
export async function putProject(body, env, userId, projectId) {
  const edit = change(body);
  if (!edit) return fail("invalid_project", 400);
  const db = env.ACCOUNT_DB;
  await rekeyProjects(env, userId);
  const before = await readOne(db, userId, projectId).first();

  if (edit.base === 0) {
    // A replayed create, a create against an archived project and a create against another device's
    // project are the same answer: the client adopts the record it is handed. Section 1.
    if (before) {
      return before.deleted || before.name_key !== edit.key
        ? accountJSON({error: "revision_conflict", project: record(before)}, 409)
        : accountJSON({error: "name_taken", project: record(before)}, 409);
    }
    const archived = Number(edit.archived === true);
    const free = `NOT EXISTS (SELECT 1 FROM account_project_state WHERE user_id=? AND deleted=0 AND name_key=?)`;
    // An old Worker, or a rollback, can leave a name row with no state row. The create repairs that
    // row to the name it is keyed on; `unregistered` keeps the repair to exactly that case, so a
    // create that loses a race at this id cannot rename the winner's label from under its key. The
    // repair is a separate UPDATE rather than an upsert because the version trigger's
    // `INSERT OR REPLACE` would inherit an upsert's conflict handling and raise instead of replace.
    const unregistered = `NOT EXISTS (SELECT 1 FROM account_project_state WHERE user_id=? AND id=?)`;
    await db.batch([
      db.prepare(`INSERT INTO account_projects(user_id,id,name) SELECT ?,?,? WHERE ${free} AND ${unregistered}
        ON CONFLICT(user_id,id) DO NOTHING`)
        .bind(userId, projectId, edit.name, userId, edit.key, userId, projectId),
      db.prepare(`UPDATE account_projects SET name=? WHERE user_id=? AND id=? AND name<>?
        AND ${free} AND ${unregistered}`)
        .bind(edit.name, userId, projectId, edit.name, userId, edit.key, userId, projectId),
      db.prepare(`INSERT INTO account_project_state(user_id,id,revision,deleted,archived,name_key)
        SELECT ?,?,1,0,?,? WHERE ${free} ON CONFLICT(user_id,id) DO NOTHING`)
        .bind(userId, projectId, archived, edit.key, userId, edit.key),
    ]);
    const created = await readOne(db, userId, projectId).first();
    // The name is compared as well as the key: a 200 must mean the client's name is the stored one.
    // Another spelling of the same key is the adoption answer the sequential path gives above.
    if (created?.name_key === edit.key) {
      return created.name === edit.name ? accountJSON({project: record(created)})
        : accountJSON({error: "name_taken", project: record(created)}, 409);
    }
    // Another device reached this id first with a different name, or took the key in between.
    if (created) return accountJSON({error: "revision_conflict", project: record(created)}, 409);
    const holder = await keyHolder(db, userId, edit.key).first();
    return holder ? accountJSON({error: "name_taken", project: record(holder)}, 409)
      : fail("service_unavailable", 503);
  }

  if (!before) return fail("not_found", 404);
  // Revision first, so a replayed edit and a rename against a delete both answer with the server row.
  if (before.revision !== edit.base || before.deleted) {
    return accountJSON({error: "revision_conflict", project: record(before)}, 409);
  }
  const current =
    `EXISTS (SELECT 1 FROM account_project_state WHERE user_id=? AND id=? AND revision=? AND deleted=0)`;
  const guard = [userId, projectId, edit.base];

  if (edit.deleted) {
    const empty = `NOT EXISTS (SELECT 1 FROM account_meeting_projects WHERE user_id=? AND project_id=?)`;
    const linked = [userId, projectId];
    await db.batch([
      // The name row goes first: it releases the foreign key while the state row still holds the
      // revision the guard reads. A tombstone keeps no name in either table.
      db.prepare(`DELETE FROM account_projects WHERE user_id=? AND id=? AND ${current} AND ${empty}`)
        .bind(userId, projectId, ...guard, ...linked),
      db.prepare(`UPDATE account_project_state SET revision=revision+1,deleted=1,name_key=NULL
        WHERE user_id=? AND id=? AND revision=? AND deleted=0 AND ${empty}`)
        .bind(userId, projectId, edit.base, ...linked),
    ]);
    const after = await readOne(db, userId, projectId).first();
    if (after?.deleted) return accountJSON({project: record(after)});
    // A delete that lost a race to another edit is a revision conflict, not a project in use:
    // the client must not be told to reassign meetings that do not exist.
    if (after && after.revision !== edit.base) {
      return accountJSON({error: "revision_conflict", project: record(after)}, 409);
    }
    const meetings = Number(await db.prepare(
      "SELECT COUNT(*) AS n FROM account_meeting_projects WHERE user_id=? AND project_id=?")
      .bind(userId, projectId).first("n"));
    if (meetings > 0) return accountJSON({error: "project_in_use", meetings}, 409);
    return accountJSON({error: "revision_conflict", project: record(after ?? before)}, 409);
  }

  // An edit without a name keeps the key it has, which no other live row can hold.
  const key = edit.key ?? before.name_key;
  const archived = edit.archived === null ? Number(before.archived) : Number(edit.archived);
  const free = `NOT EXISTS (SELECT 1 FROM account_project_state
    WHERE user_id=? AND deleted=0 AND name_key=? AND id<>?)`;
  const keyGuard = [userId, key, projectId];
  const writes = [];
  if (edit.name !== null) {
    writes.push(db.prepare(`UPDATE account_projects SET name=? WHERE user_id=? AND id=? AND ${current} AND ${free}`)
      .bind(edit.name, userId, projectId, ...guard, ...keyGuard));
  }
  writes.push(db.prepare(`UPDATE account_project_state SET revision=revision+1,name_key=?,archived=?
    WHERE user_id=? AND id=? AND revision=? AND deleted=0 AND ${free}`)
    .bind(key, archived, userId, projectId, edit.base, ...keyGuard));
  await db.batch(writes);
  const after = await readOne(db, userId, projectId).first();
  if (after && !after.deleted && after.revision === edit.base + 1
      && after.name_key === key && Number(after.archived) === archived) {
    return accountJSON({project: record(after)});
  }
  // Revision first again: a lost race is a conflict even when some other project holds the name.
  if (after && after.revision !== edit.base) {
    return accountJSON({error: "revision_conflict", project: record(after)}, 409);
  }
  const holder = await keyHolder(db, userId, key).first();
  if (holder && holder.id !== projectId) {
    return accountJSON({error: "name_taken", project: record(holder)}, 409);
  }
  return accountJSON({error: "revision_conflict", project: record(after ?? before)}, 409);
}

export async function handleProjects(request, env, userId, projectId) {
  if (projectId === undefined) {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    return listProjects(env, userId, new URL(request.url).searchParams.get("since"));
  }
  if (!isAccountId(projectId)) return fail("not_found", 404);
  if (request.method !== "PUT") return fail("method_not_allowed", 405);
  let body;
  try { body = await request.json(); } catch { return fail("invalid_json", 400); }
  return putProject(body, env, userId, projectId.toLowerCase());
}
