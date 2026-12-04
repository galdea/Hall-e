import {accountJSON} from "./account-meetings.mjs";
import {archiveJSON, archiveMeeting, archiveReceipt, archiveSelect, publishArchive,
  validDigest, validPrevious, validSegment, validWord} from "./account-archive.mjs";
import {advanceArchiveHash} from "./archive-sha256.mjs";
import {archiveStorageLimit, libraryCapacity} from "./account-transcript-quota.mjs";

const fail = (error,status) => accountJSON({error},status);
export const partLimit = 64*1024, formLimit = 8*1024*1024, lifetime = 24*60*60*1000;
const encoder = new TextEncoder();
export const active = "SELECT * FROM account_archive_uploads WHERE user_id=? AND id=? AND upload_id=? AND expires_at>?";
export const initial = {phase:"text",size:0,hash:null,hasText:false,formPart:0};
const formSize = value => Number.isSafeInteger(value) && value > 0 && value <= formLimit;
const plainOf = m => ({size:m.bytes,digest:m.sha256});
const structureOf = m => m.structuredSHA256 ? {size:m.structuredBytes,digest:m.structuredSHA256} : null;

async function uploadKey(m) {
  const input = [m.sha256,m.structuredSHA256 ?? "",m.previous?.sha256 ?? "",m.previous?.structuredSHA256 ?? ""].join(":");
  const bytes = await crypto.subtle.digest("SHA-256",encoder.encode(input));
  return Array.from(new Uint8Array(bytes), n => n.toString(16).padStart(2,"0")).join("");
}

export async function purgeArchiveUploads(db) {
  await db.prepare(`DELETE FROM account_archive_uploads WHERE rowid IN
    (SELECT rowid FROM account_archive_uploads WHERE expires_at<=? ORDER BY expires_at LIMIT 4)`).bind(Date.now()).run();
}

// Canonical metadata freezes the first intent. A resumed client may have renamed its local
// recording while offline. Content identity and previous hashes still govern replay and replacement.
function manifest(body) {
  const change = archiveMeeting(body);
  if (!change || body.consent !== true || !validDigest(body.sha256) || !formSize(body.bytes) ||
      !validPrevious(body.previous) || !Number.isSafeInteger(body.parts) || body.parts < 1 || body.parts > 512) return null;
  if (body.structuredSHA256 != null || (body.structuredBytes ?? 0) !== 0) {
    if (!validDigest(body.structuredSHA256) || !formSize(body.structuredBytes)) return null;
  }
  return {title:change.title,startAt:change.start,endAt:change.end,project:change.project,consent:true,
    previous:body.previous,bytes:body.bytes,sha256:body.sha256,structuredBytes:body.structuredBytes ?? 0,
    structuredSHA256:body.structuredSHA256 ?? null,parts:body.parts};
}

async function begin(request,env,keys) {
  const [owner,id,key] = keys;
  const body = await archiveJSON(request,8192);
  if (body instanceof Response) return body;
  const m = manifest(body);
  if (!m || await uploadKey(m) !== key) return fail("invalid_archive",400);
  const db = env.ACCOUNT_DB;
  await purgeArchiveUploads(db);
  const saved = await db.prepare(archiveSelect).bind(owner,id).first();
  if (saved) {
    const replay = archiveReceipt(saved,id,plainOf(m),structureOf(m));
    if (replay.status !== 409 || !m.previous || saved.sha256 !== m.previous.sha256 ||
        saved.structured_sha256 !== (m.previous.structuredSHA256 ?? null)) return replay;
  } else if (m.previous) return fail("archive_conflict",409);
  const now = Date.now(), reserved = m.bytes+m.structuredBytes;
  const limit = archiveStorageLimit(env);
  const capacity = env.ACCOUNT_LIBRARY_ONLY ? libraryCapacity(env,owner,{entry:id,reserved}) : {
    sql:"COALESCE((SELECT SUM(bytes+structured_bytes) FROM account_transcript_archives WHERE user_id=? AND id<>?),0)<=?",
    args:[owner,id,limit-reserved],
  };
  const sql = (q,...args) => db.prepare(q).bind(...args);
  // The cron sweep is bounded and shared, so a busy neighbour can keep it away from this owner.
  // Clear their own lapsed drafts here: a stale row must never hold a slot, reserve bytes, or
  // shadow a resumed upload through the conflict clause below.
  const [,,found,meeting] = await db.batch([
    sql("DELETE FROM account_archive_uploads WHERE user_id=? AND expires_at<=?",owner,now),
    sql(`INSERT INTO account_archive_uploads(user_id,id,upload_id,generation,manifest,reserved_bytes,expires_at,progress)
      SELECT ?,?,?,?,?,?,?,? WHERE EXISTS (SELECT 1 FROM account_users WHERE user_id=?)
      AND NOT EXISTS (SELECT 1 FROM account_meetings m WHERE m.user_id=? AND m.id=? AND
        (m.deleted=1 OR NOT EXISTS (SELECT 1 FROM account_transcript_archives a WHERE a.user_id=m.user_id AND a.id=m.id AND a.sha256 IS NOT NULL)))
      AND ${capacity.sql}
      AND (SELECT COUNT(*) FROM account_archive_uploads WHERE user_id=? AND expires_at>?)<4
      AND COALESCE((SELECT SUM(reserved_bytes) FROM account_archive_uploads WHERE user_id=? AND expires_at>?),0)<=?
      ON CONFLICT(user_id,id,upload_id) DO NOTHING`,
      ...keys,crypto.randomUUID(),JSON.stringify(m),reserved,now+lifetime,JSON.stringify(initial),owner,owner,id,
      ...capacity.args,owner,now,owner,now,Math.min(limit,32*1024*1024)-reserved),
    sql(active,...keys,now),
    sql("SELECT deleted FROM account_meetings WHERE user_id=? AND id=?",owner,id),
  ]);
  const row = found.results[0];
  if (!row) {
    if (meeting.results[0]?.deleted) return fail("archive_removed",410);
    if (meeting.results.length && !saved) return fail("archive_conflict",409);
    return fail("archive_quota",507);
  }
  const started = JSON.parse(row.manifest);
  if (m.parts !== started.parts || m.bytes !== started.bytes || m.structuredBytes !== started.structuredBytes) {
    return fail("archive_upload_conflict",409);
  }
  return accountJSON({nextPart:row.next_part});
}

function records(data,continuation,check) {
  if (data.startsWith(",") !== continuation) return false;
  try {
    const list = JSON.parse("["+(continuation ? data.slice(1) : data)+"]");
    return list.length>0 && list.every(check);
  } catch { return false; }
}

function advance(progress,type,data,bytes,m,last) {
  const s = {...progress};
  if (type === "head") {
    if (s.phase !== "text" || !m.structuredSHA256 || !s.hasText || s.size !== m.bytes ||
        advanceArchiveHash(s.hash,new Uint8Array(),true).digest !== m.sha256 ||
        !/^\{"localeUsed":"[a-zA-Z0-9 _.:-]{1,80}","segments":\[$/.test(data)) return null;
    s.phase = "segments-first"; s.size = 0; s.hash = null; s.formPart = 0;
  } else if (type === "text" && s.phase === "text") {
    s.hasText ||= Boolean(data.trim());
  } else if (type === "segments" && ["segments-first","segments"].includes(s.phase)) {
    if (!records(data,s.phase === "segments",validSegment)) return null;
    s.phase = "segments";
  } else if (type === "words-start" && s.phase === "segments" && data === '],"version":1,"words":[') {
    s.phase = "words-first";
  } else if (type === "words" && ["words-first","words"].includes(s.phase)) {
    if (!records(data,s.phase === "words",validWord)) return null;
    s.phase = "words";
  } else if (type === "end" && last && ((s.phase === "segments" && data === '],"version":1}') ||
      (["words-first","words"].includes(s.phase) && data === "]}"))) {
    s.phase = "end";
  } else return null;

  const isText = s.phase === "text";
  const expected = isText ? plainOf(m) : structureOf(m);
  s.size += bytes.length;
  if (!expected || s.size > expected.size || (last && (s.size !== expected.size ||
      (isText ? Boolean(m.structuredSHA256) || !s.hasText : s.phase !== "end")))) return null;
  const result = advanceArchiveHash(s.hash,bytes,last);
  if (last && result.digest !== expected.digest) return null;
  s.hash = result.state;
  const formPart = s.formPart++;
  return {progress:s,form:isText ? "text" : "structure",formPart};
}

export async function writeUploadPart(request, db, keys, row, index) {
  const body = await archiveJSON(request,partLimit*6+256);
  if (body instanceof Response) return body;
  if (typeof body?.data !== "string" || !body.data.length || typeof body.type !== "string" || /[\uD800-\uDFFF]/u.test(body.data)) return fail("invalid_archive_part",400);
  const bytes = encoder.encode(body.data);
  if (bytes.length>partLimit) return fail("archive_part_too_large",413);
  const [owner,id] = keys;
  const sql = (q,...args) => db.prepare(q).bind(...args);
  const previous = () => sql(`SELECT type,type=? AND CAST(content AS BLOB)=CAST(? AS BLOB) AS same
    FROM account_archive_upload_chunks WHERE user_id=? AND id=? AND generation=? AND part=?`,
    body.type,body.data,owner,id,row.generation,index);
  if (index < row.next_part) {
    return (await previous().first())?.same ? accountJSON({nextPart:row.next_part}) : fail("archive_upload_conflict",409);
  }
  const m = JSON.parse(row.manifest);
  if (index !== row.next_part || index >= m.parts) return fail("archive_part_out_of_order",409);
  const last = index+1 === m.parts;
  const step = advance(JSON.parse(row.progress),body.type,body.data,bytes,m,last);
  if (!step) return fail("invalid_archive_part",400);
  const stepId = crypto.randomUUID(), now = Date.now();
  const [,,stored,result] = await db.batch([
    sql(`UPDATE account_archive_uploads SET next_part=next_part+1,step_id=?,progress=?,ready=?,expires_at=?
      WHERE user_id=? AND id=? AND generation=? AND next_part=? AND expires_at>?`,
      stepId,JSON.stringify(step.progress),Number(last),now+lifetime,owner,id,row.generation,index,now),
    sql(`INSERT INTO account_archive_upload_chunks(user_id,id,generation,part,type,form,form_part,content)
      SELECT ?,?,?,?,?,?,?,? WHERE EXISTS (SELECT 1 FROM account_archive_uploads WHERE user_id=? AND id=? AND generation=? AND step_id=?)`,
      owner,id,row.generation,index,body.type,step.form,step.formPart,body.data,owner,id,row.generation,stepId),
    previous(),sql("SELECT next_part FROM account_archive_uploads WHERE user_id=? AND id=? AND generation=?",owner,id,row.generation),
  ]);
  if (!result.results.length) return fail("archive_upload_expired",404);
  return stored.results[0]?.same ? accountJSON({nextPart:result.results[0].next_part}) : fail("archive_upload_conflict",409);
}

export async function archiveUploadRoute(request,env,owner,id,key,tail) {
  if (!validDigest(key)) return fail("not_found",404);
  const keys = [owner,id,key], db = env.ACCOUNT_DB;
  if (tail.length === 0 && request.method === "PUT") return begin(request,env,keys);
  if (tail.length === 0 && request.method === "DELETE") {
    await db.prepare("DELETE FROM account_archive_uploads WHERE user_id=? AND id=? AND upload_id=?").bind(...keys).run();
    return new Response(null,{status:204});
  }
  const row = await db.prepare(active).bind(...keys,Date.now()).first();
  if (!row) {
    if (tail.length === 1 && tail[0] === "commit" && request.method === "POST") {
      const saved = await db.prepare(`SELECT sha256,structured_sha256 FROM account_transcript_archives
        WHERE user_id=? AND id=? AND upload_id=?`).bind(...keys).first();
      if (saved) return archiveReceipt(saved,id,{digest:saved.sha256},saved.structured_sha256 ? {digest:saved.structured_sha256} : null);
    }
    return fail("archive_upload_expired",404);
  }
  if (tail.length === 2 && tail[0] === "parts" && /^(0|[1-9][0-9]{0,2})$/.test(tail[1]) && request.method === "PUT") {
    return writeUploadPart(request,db,keys,row,Number(tail[1]));
  }
  if (tail.length === 1 && tail[0] === "commit" && request.method === "POST") {
    if (!row.ready) return fail("archive_incomplete",409);
    const m = JSON.parse(row.manifest);
    return publishArchive(env,owner,id,archiveMeeting(m),m.previous,plainOf(m),structureOf(m),{generation:row.generation,key});
  }
  return fail("not_found",404);
}
