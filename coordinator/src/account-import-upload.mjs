import {accountJSON} from "./account-meetings.mjs";
import {archiveJSON, bytesFromHex, transcriptStream, validDigest} from "./account-archive.mjs";
import {active, formLimit, initial, lifetime, partLimit, writeUploadPart} from "./account-archive-upload.mjs";
import {archiveStorageLimit, libraryCapacity} from "./account-transcript-quota.mjs";

const fail = (error,status) => accountJSON({error},status);
const conflict = () => fail("import_conflict",409);
const removed = () => fail("import_removed",410);
const expired = () => fail("archive_upload_expired",404);
const maxParts = 256;

export const documentID = id => "import:" + id;
const shaBytes = async bytes => Array.from(new Uint8Array(await crypto.subtle.digest(
  "SHA-256", bytes)), n => n.toString(16).padStart(2,"0")).join("");
export const shaText = text => shaBytes(new TextEncoder().encode(text));

const targetSQL = `WITH target(owner,meeting,recording) AS (VALUES(?,?,?)) SELECT m.deleted,
    EXISTS(SELECT 1 FROM account_removed_import_ids WHERE user_id=t.owner AND id=t.recording) AS retired,
    EXISTS(SELECT 1 FROM account_transcript_archives WHERE user_id=t.owner AND id=t.recording)
    OR EXISTS(SELECT 1 FROM account_recordings WHERE user_id=t.owner AND meeting_id=t.meeting AND id=t.recording)
    OR EXISTS(SELECT 1 FROM account_recording_tombstones WHERE user_id=t.owner AND meeting_id=t.meeting AND id=t.recording) AS collision
  FROM target t JOIN account_meetings m ON m.user_id=t.owner AND m.id=t.meeting`;
const importSQL = `SELECT i.meeting_id,i.transcript IS NULL AS removed,d.sha256,
    coalesce(d.bytes,length(CAST(i.transcript AS BLOB))) AS bytes
  FROM account_transcript_imports i LEFT JOIN account_import_documents d USING(user_id,id)
  WHERE i.user_id=? AND i.id=?`;

// The old small import API has no stored hash. Only a replay across protocols needs to read and hash
// one of those bounded documents. Reading bytes via hex avoids SQLite TEXT truncation at U+0000.
async function receipt(db,ids,row,key,bytes) {
  const [owner,meeting,id] = ids;
  if (row.meeting_id !== meeting) return conflict();
  if (row.removed) return removed();
  if (bytes != null && bytes !== row.bytes) return conflict();
  let digest = row.sha256;
  if (!digest) {
    const raw = await db.prepare(`SELECT CASE WHEN instr(transcript,char(0))=0 THEN transcript END AS text,
      CASE WHEN instr(transcript,char(0))>0 THEN hex(transcript) END AS escaped
      FROM account_transcript_imports WHERE user_id=? AND meeting_id=? AND id=? AND transcript IS NOT NULL`).bind(...ids).first();
    if (!raw) return removed();
    if (raw.text != null) digest = await shaText(raw.text);
    else digest = await shaBytes(bytesFromHex(raw.escaped));
  }
  return digest === key ? accountJSON({meetingId:meeting,recordingId:id,sha256:digest,bytes:row.bytes}) : conflict();
}

async function begin(request,env,ids,stage,key) {
  const m = await archiveJSON(request,4096);
  if (m instanceof Response) return m;
  if (m?.consent !== true || m.sha256 !== key || !Number.isInteger(m.bytes) || m.bytes < 1 ||
      !Number.isInteger(m.parts) || m.parts < 1 || m.parts > maxParts || m.parts > m.bytes) return fail("invalid_transcript_import",400);
  if (m.bytes > formLimit) return fail("transcript_too_large",413);
  if (m.bytes > m.parts * partLimit) return fail("invalid_transcript_import",400);
  const [owner,meeting,id] = ids, db = env.ACCOUNT_DB;
  const now = Date.now(), capacity = libraryCapacity(env,owner,{entry:stage,reserved:m.bytes});
  const manifest = JSON.stringify({meetingId:meeting,bytes:m.bytes,sha256:key,parts:m.parts});
  const sql = (q,...args) => db.prepare(q).bind(...args);
  // The owner has up to four live drafts including Mac archive uploads. A stable import ID
  // reserves one immutable content hash and meeting until it is cancelled, expires or commits.
  const [,,target,saved,drafts] = await db.batch([
    sql("DELETE FROM account_archive_uploads WHERE user_id=? AND id=? AND expires_at<=?",owner,stage,now),
    sql(`INSERT INTO account_archive_uploads(user_id,id,upload_id,generation,manifest,reserved_bytes,expires_at,progress)
      SELECT ?,?,?,?,?,?,?,? WHERE EXISTS (SELECT 1 FROM (${targetSQL}) WHERE deleted=0 AND retired=0 AND collision=0)
      AND NOT EXISTS(SELECT 1 FROM account_transcript_imports WHERE user_id=? AND id=?)
      AND NOT EXISTS(SELECT 1 FROM account_archive_uploads WHERE user_id=? AND id=?)
      AND (SELECT COUNT(*) FROM account_archive_uploads WHERE user_id=? AND expires_at>?)<4
      AND (SELECT coalesce(SUM(reserved_bytes),0) FROM account_archive_uploads WHERE user_id=? AND expires_at>?)<=?
      AND ${capacity.sql} ON CONFLICT DO NOTHING`,owner,stage,key,crypto.randomUUID(),manifest,m.bytes,now+lifetime,
      JSON.stringify(initial),...ids,owner,id,owner,stage,owner,now,owner,now,
      Math.min(archiveStorageLimit(env),32*1024*1024)-m.bytes,...capacity.args),
    sql(targetSQL,...ids),sql(importSQL,owner,id),
    sql("SELECT upload_id,manifest,next_part FROM account_archive_uploads WHERE user_id=? AND id=? AND expires_at>?",owner,stage,now),
  ]);
  if (!target.results.length) return fail("not_found",404);
  if (target.results[0].deleted || target.results[0].retired) return removed();
  if (saved.results.length) return receipt(db,ids,saved.results[0],key,m.bytes);
  if (target.results[0].collision) return conflict();
  const draft = drafts.results[0];
  if (!draft) return fail("archive_quota",507);
  return draft.upload_id === key && draft.manifest === manifest ? accountJSON({nextPart:draft.next_part}) : conflict();
}

async function commit(env,ids,stage,key,row) {
  const [owner,meeting,id] = ids, db = env.ACCOUNT_DB;
  const sql = (q,...args) => db.prepare(q).bind(...args);
  const now = Date.now(), bytes = row.reserved_bytes;
  const capacity = libraryCapacity(env,owner,{entry:stage,importBytes:bytes,committing:row.generation});
  const ready = "EXISTS (SELECT 1 FROM account_archive_uploads WHERE user_id=? AND id=? AND generation=? AND expires_at>? AND ready=1)";
  const readyArgs = [owner,stage,row.generation,now];
  const published = `EXISTS (SELECT 1 FROM account_import_documents WHERE user_id=? AND id=? AND sha256=?)`;
  // The empty string is reserved for a multipart-backed live import. Both import APIs reject
  // empty documents. NULL continues to be a permanent deletion marker for either representation.
  const results = await db.batch([
    sql(`INSERT INTO account_transcript_imports(user_id,id,meeting_id,transcript)
      SELECT ?,?,?,''
      WHERE EXISTS (SELECT 1 FROM (${targetSQL}) WHERE deleted=0 AND retired=0 AND collision=0) AND ${ready} AND ${capacity.sql}
      ON CONFLICT(user_id,id) DO NOTHING`,owner,id,meeting,...ids,...readyArgs,...capacity.args),
    sql(`INSERT INTO account_import_documents(user_id,id,sha256,bytes)
      SELECT ?,?,?,? WHERE EXISTS (SELECT 1 FROM account_transcript_imports WHERE user_id=? AND meeting_id=? AND id=? AND transcript='')
      AND ${ready} ON CONFLICT(user_id,id) DO NOTHING`,owner,id,key,bytes,...ids,...readyArgs),
    sql(`INSERT INTO account_import_document_chunks(user_id,id,part,content)
      SELECT user_id,?,part,content FROM account_archive_upload_chunks WHERE user_id=? AND id=? AND generation=?
      AND ${published} ORDER BY part`,id,owner,stage,row.generation,owner,id,key),
    sql(`DELETE FROM account_archive_uploads WHERE user_id=? AND id=? AND generation=? AND ${published}`,
      owner,stage,row.generation,owner,id,key),
    sql(targetSQL,...ids),sql(importSQL,owner,id),sql(`SELECT ${capacity.sql} AS fits`,...capacity.args),
  ]);
  const [target,saved,capacityAfter] = results.slice(-3).map(result => result.results[0]);
  if (!target) return fail("not_found",404);
  if (target.deleted || target.retired) return removed();
  if (saved) return receipt(db,ids,saved,key,bytes);
  if (target.collision) return conflict();
  return capacityAfter.fits ? expired() : fail("archive_quota",507);
}

export async function importUploadRoute(request,env,ids,key,tail) {
  if (!validDigest(key)) return fail("not_found",404);
  const [owner,meeting,id] = ids, stage = documentID(id), db = env.ACCOUNT_DB;
  if (!tail.length && request.method === "PUT") return begin(request,env,ids,stage,key);
  const isCommit = tail.length === 1 && tail[0] === "commit" && request.method === "POST";
  const isCancel = !tail.length && request.method === "DELETE";
  const isPart = tail.length === 2 && tail[0] === "parts" && /^(0|[1-9][0-9]{0,2})$/.test(tail[1]) && request.method === "PUT";
  if (!isCommit && !isCancel && !isPart) return fail("not_found",404);
  const row = await db.prepare(active).bind(owner,stage,key,Date.now()).first();
  if (!row) {
    const saved = await db.prepare(importSQL).bind(owner,id).first();
    if (saved && (isCommit || saved.removed)) return receipt(db,ids,saved,key);
    const target = await db.prepare(targetSQL).bind(...ids).first();
    return target?.deleted || target?.retired ? removed() : expired();
  }
  if (JSON.parse(row.manifest).meetingId !== meeting) return conflict();
  if (isPart) return writeUploadPart(request,db,[owner,stage,key],row,Number(tail[1]));
  if (isCancel) {
    await db.prepare("DELETE FROM account_archive_uploads WHERE user_id=? AND id=? AND generation=?")
      .bind(owner,stage,row.generation).run();
    return new Response(null,{status:204});
  }
  return row.ready ? commit(env,ids,stage,key,row) : fail("archive_incomplete",409);
}

export async function documentTranscript(env,ids) {
  const [owner,meeting,id] = ids, db = env.ACCOUNT_DB;
  const meta = await db.prepare(`SELECT d.bytes,d.sha256 FROM account_import_documents d JOIN account_transcript_imports i USING(user_id,id)
    WHERE d.user_id=? AND i.meeting_id=? AND d.id=?`).bind(...ids).first();
  if (!meta) return null;
  const query = db.prepare(`SELECT CASE WHEN has_nul=0 THEN c.content END AS text, CASE WHEN has_nul=1 THEN hex(c.content) END AS escaped
    FROM account_import_document_chunks c JOIN account_import_documents d USING(user_id,id)
    WHERE c.user_id=? AND c.id=? AND c.part>=? AND d.sha256=? ORDER BY c.part LIMIT ?`);
  return transcriptStream(query,[owner,id],meta.sha256,meta.bytes,16);
}
