import { accountJSON, isAccountId } from "./account-meetings.mjs";
import { documentID, shaText } from "./account-import-upload.mjs";
import { bytesFromHex } from "./account-archive.mjs";
import { libraryCapacity } from "./account-transcript-quota.mjs";

const maxTranscriptBytes = 512 * 1024;
const fail = (error, status) => accountJSON({error}, status);

function view(row) {
  return {
    id: row.id, meetingId: row.meeting_id, status: "completed",
    transcript: row.transcript, source: "local-import",
  };
}

function lazyView(row) {
  return {...view({...row, transcript: null}), transcriptAvailable: true, transcriptBytes: row.transcript_bytes};
}

const liveImports = `FROM account_transcript_imports imported JOIN account_meetings meeting
      ON meeting.user_id=imported.user_id AND meeting.id=imported.meeting_id
    LEFT JOIN account_import_documents doc ON doc.user_id=imported.user_id AND doc.id=imported.id
    WHERE imported.user_id=? AND imported.transcript IS NOT NULL AND meeting.deleted=0`;

export async function importedRecordingsFor(env, userId, {lazy = false} = {}) {
  const text = lazy ? "length(CAST(imported.transcript AS BLOB)) AS transcript_bytes" :
    "imported.transcript, CASE WHEN instr(imported.transcript,char(0))>0 THEN hex(imported.transcript) END AS escaped";
  const {results} = await env.ACCOUNT_DB.prepare(`
    SELECT imported.id, imported.meeting_id, doc.bytes, doc.sha256, ${text}
    ${liveImports}
    ORDER BY imported.id`).bind(userId).all();
  return results.map(row => {
    if (row.sha256) return {...lazyView({...row,transcript_bytes:row.bytes}),sha256:row.sha256,transcriptStoredSeparately:true};
    if (row.escaped != null) row.transcript = new TextDecoder("utf-8",{ignoreBOM:true}).decode(bytesFromHex(row.escaped));
    return lazy ? lazyView(row) : view(row);
  });
}

export async function importedTranscript(env, [userId, meetingId, importId]) {
  const row = await env.ACCOUNT_DB.prepare(`SELECT imported.transcript,
    CASE WHEN instr(imported.transcript,char(0))>0 THEN hex(imported.transcript) END AS escaped
    ${liveImports} AND doc.id IS NULL AND imported.meeting_id=? AND imported.id=?`).bind(userId,meetingId,importId).first();
  return row?.escaped != null ? bytesFromHex(row.escaped) : row?.transcript ?? null;
}

export async function handleTranscriptImport(request, env, userId, meetingId, importId) {
  if (!isAccountId(meetingId) || !isAccountId(importId)) return fail("not_found", 404);
  meetingId = meetingId.toLowerCase();
  importId = importId.toLowerCase();
  const db = env.ACCOUNT_DB;
  if (request.method === "DELETE") {
    const [,existing] = await db.batch([
      db.prepare(`INSERT INTO account_transcript_imports(user_id,id,meeting_id,transcript)
        SELECT ?,?,?,NULL WHERE EXISTS (SELECT 1 FROM account_archive_uploads WHERE user_id=? AND id=?
        AND json_extract(manifest,'$.meetingId')=?) ON CONFLICT DO NOTHING`)
        .bind(userId,importId,meetingId,userId,documentID(importId),meetingId),
      db.prepare(`UPDATE account_transcript_imports SET transcript=NULL
      WHERE user_id=? AND id=? AND meeting_id=? RETURNING id`).bind(userId, importId, meetingId)]);
    if (!existing.results.length) return fail("not_found", 404);
    return new Response(null, { status: 204, headers: {"Cache-Control":"no-store"} });
  }
  if (request.method !== "PUT") return fail("method_not_allowed", 405);
  let body;
  try { body = await request.json(); } catch { return fail("invalid_json", 400); }
  if (body?.consent !== true || typeof body.transcript !== "string" || !body.transcript.trim()) {
    return fail("invalid_transcript_import", 400);
  }
  const importBytes = new TextEncoder().encode(body.transcript).byteLength;
  if (importBytes > maxTranscriptBytes) {
    return fail("transcript_too_large", 413);
  }
  const select = db.prepare(`SELECT imported.id,imported.meeting_id,imported.transcript IS NULL AS removed,
      CAST(imported.transcript AS BLOB)=CAST(? AS BLOB) AS same,doc.sha256,doc.bytes
    FROM account_transcript_imports imported LEFT JOIN account_import_documents doc USING(user_id,id)
    JOIN account_meetings meeting ON meeting.user_id=imported.user_id AND meeting.id=?
    WHERE imported.user_id=? AND imported.id=? AND meeting.deleted=0`).bind(body.transcript, meetingId, userId, importId);
  const capacity = env.ACCOUNT_LIBRARY_ONLY ? libraryCapacity(env,userId,{importBytes}) : {sql:"1",args:[]};
  const [, result, reservations, rejected] = await db.batch([
    db.prepare(`INSERT INTO account_transcript_imports (user_id,id,meeting_id,transcript)
      SELECT ?,?,?,? WHERE EXISTS (SELECT 1 FROM account_meetings WHERE user_id=? AND id=? AND deleted=0)
      AND NOT EXISTS (SELECT 1 FROM account_transcript_archives WHERE user_id=? AND id=?)
      AND NOT EXISTS (SELECT 1 FROM account_removed_import_ids WHERE user_id=? AND id=?)
      AND NOT EXISTS (SELECT 1 FROM account_archive_uploads WHERE user_id=? AND id=? AND expires_at>?)
      AND ${capacity.sql}
      ON CONFLICT (user_id,id) DO NOTHING`).bind(userId, importId, meetingId, body.transcript, userId, meetingId, userId, importId, userId,importId, userId, documentID(importId),Date.now(), ...capacity.args),
    select,
    db.prepare(`SELECT EXISTS(SELECT 1 FROM account_archive_uploads WHERE user_id=? AND id=? AND expires_at>?) AS draft,
      EXISTS(SELECT 1 FROM account_removed_import_ids WHERE user_id=? AND id=?)
      AND EXISTS(SELECT 1 FROM account_meetings WHERE user_id=? AND id=? AND deleted=0) AS retired`)
      .bind(userId,documentID(importId),Date.now(),userId,importId,userId,meetingId),
    ...(env.ACCOUNT_LIBRARY_ONLY ? [db.prepare(`SELECT 1 AS over_capacity
      WHERE NOT EXISTS (SELECT 1 FROM account_transcript_imports WHERE user_id=? AND id=?)
      AND EXISTS (SELECT 1 FROM account_meetings WHERE user_id=? AND id=? AND deleted=0)
      AND NOT EXISTS (SELECT 1 FROM account_transcript_archives WHERE user_id=? AND id=?)`).bind(userId,importId,userId,meetingId,userId,importId)] : []),
  ]);
  const row = result.results[0];
  if (!row && reservations.results[0].retired) return fail("import_removed",410);
  if (!row && reservations.results[0].draft) return fail("import_conflict",409);
  if (!row) return rejected?.results.length ? fail("archive_quota",507) : fail("not_found",404);
  if (row.meeting_id !== meetingId) return fail("import_conflict", 409);
  if (row.removed) return fail("import_removed", 410);
  if (!(row.sha256 ? row.bytes === importBytes && await shaText(body.transcript) === row.sha256 : row.same)) return fail("import_conflict", 409);
  return accountJSON({recording:view({...row,transcript:body.transcript})});
}
