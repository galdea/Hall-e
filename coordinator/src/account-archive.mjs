import {accountJSON, meetingMutation, projectWrites} from "./account-meetings.mjs";
import {rekeyProjects} from "./account-projects.mjs";
import {archiveStorageLimit, libraryCapacity} from "./account-transcript-quota.mjs";

const fail = (error, status) => accountJSON({error}, status);
const MiB = 1024 * 1024;
const maxForm = 8 * MiB, chunkSize = MiB / 2;
const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", {fatal:true, ignoreBOM:true});
const hex = bytes => Array.from(new Uint8Array(bytes), n => n.toString(16).padStart(2,"0")).join("");

export async function archiveJSON(request, limit = 24 * MiB) {
  // Allow JSON quoting of the nested document, without trusting Content-Length or buffering two Requests.
  // The default bound covers an inline publication: two representations of maxForm each, re-quoted as
  // JSON strings. The structured form is itself JSON, so its quotes and backslashes inflate on the wire
  // and 2*maxForm is not a safe ceiling. Every staged route passes its own far smaller limit.
  if (Number(request.headers.get("content-length")) > limit) return fail("body_too_large", 413);
  const reader = request.body?.getReader();
  if (!reader) return fail("invalid_json",400);
  const utf8 = new TextDecoder("utf-8",{fatal:true});
  let json = "", size = 0;
  try {
    for (;;) {
      const {value,done} = await reader.read();
      if (done) break;
      size += value.length;
      if (size > limit) {
        await reader.cancel();
        return fail("body_too_large",413);
      }
      json += utf8.decode(value,{stream:true});
    }
    return JSON.parse(json + utf8.decode());
  } catch { return fail("invalid_json",400); }
  finally { reader.releaseLock(); }
}

const allowed = (v, keys) => v !== null && typeof v === "object" && !Array.isArray(v) &&
  Object.keys(v).every(key => keys.includes(key));
const time = n => Number.isFinite(n) && n >= 0;
const label = value => typeof value === "string" && /^[a-zA-Z0-9 _.:-]{1,80}$/.test(value);
const confidence = n => n == null || (time(n) && n <= 1);
const speaker = row => (row.speaker == null || (Number.isSafeInteger(row.speaker) && row.speaker >= 0)) &&
  confidence(row.speakerConfidence);
const segmentKeys = ["start","duration","text","track","speaker","speakerConfidence"];
const wordKeys = ["word","punctuatedWord","start","end","confidence","speaker","speakerConfidence"];

export const validSegment = r => allowed(r, segmentKeys) && time(r.start) && time(r.duration) &&
  typeof r.text === "string" && label(r.track) && speaker(r);
export const validWord = w => allowed(w, wordKeys) && typeof w.word === "string" &&
  (w.punctuatedWord == null || typeof w.punctuatedWord === "string") && time(w.start) && time(w.end) &&
  w.end >= w.start && confidence(w.confidence) && speaker(w);

function validStructure(text) {
  try {
    const s = JSON.parse(text);
    return allowed(s, ["version","localeUsed","segments","words"]) && s.version === 1 && label(s.localeUsed) &&
      Array.isArray(s.segments) && s.segments.length > 0 && s.segments.every(validSegment) &&
      (s.words == null || (Array.isArray(s.words) && s.words.every(validWord)));
  } catch { return false; }
}

async function representation(text) {
  const bytes = encoder.encode(text);
  if (bytes.length > maxForm || bytes.length === 0) return null;
  const chunks = [];
  for (let start=0; start<bytes.length;) {
    let end = Math.min(start+chunkSize,bytes.length);
    while (end<bytes.length && (bytes[end]&0xc0)===0x80) end--;
    chunks.push(decoder.decode(bytes.subarray(start,end)));
    start = end;
  }
  return {chunks, size:bytes.length, digest:hex(await crypto.subtle.digest("SHA-256",bytes))};
}

export const archiveSelect = "SELECT publication,sha256,structured_sha256,bytes,structured_bytes FROM account_transcript_archives WHERE user_id=? AND id=?";
export function archiveReceipt(existing, id, plain, structure) {
  if (!existing.sha256) return fail("archive_removed",410);
  if (existing.sha256 !== plain.digest || existing.structured_sha256 !== (structure?.digest ?? null)) {
    return fail("archive_conflict",409);
  }
  return accountJSON({meetingId:id,recordingId:id,sha256:plain.digest,
    ...(structure ? {structuredSHA256:structure.digest} : {})});
}

export async function putArchive(request,env,owner,id) {
  const body = await archiveJSON(request);
  if (body instanceof Response) return body;
  const change = archiveMeeting(body);
  if (!change || body?.consent !== true || typeof body.transcript !== "string" || !body.transcript.trim() ||
      (body.structuredTranscript != null && typeof body.structuredTranscript !== "string")) return fail("invalid_archive",400);
  const plain = await representation(body.transcript);
  const structure = body.structuredTranscript == null ? null : await representation(body.structuredTranscript);
  if (!plain || (body.structuredTranscript != null && !structure)) return fail("transcript_too_large",413);
  if (structure && !validStructure(body.structuredTranscript)) return fail("invalid_transcript_structure",400);
  if (!validPrevious(body.previous)) return fail("invalid_archive",400);
  return publishArchive(env,owner,id,change,body.previous,plain,structure);
}

export function archiveMeeting(body) {
  return meetingMutation({mutationId:crypto.randomUUID(),baseRevision:0,kind:"capture",
    startAt:body?.startAt,endAt:body?.endAt,title:body?.title,project:body?.project});
}

export const validDigest = value => typeof value === "string" && /^[a-f0-9]{64}$/.test(value);
export const validPrevious = previous => previous === undefined || (allowed(previous,["sha256","structuredSHA256"]) &&
    validDigest(previous.sha256) && (previous.structuredSHA256 == null || validDigest(previous.structuredSHA256)));

export async function publishArchive(env,owner,id,change,previous,plain,structure,stage = null) {
  const db = env.ACCOUNT_DB, sql = (q,...args) => db.prepare(q).bind(...args);
  const select = sql(archiveSelect,owner,id);
  const prior = await select.first();
  if (prior) {
    const replay = archiveReceipt(prior,id,plain,structure);
    if (replay.status !== 409 || !previous) return replay;
    if (previous.sha256 !== prior.sha256 || (previous.structuredSHA256 ?? null) !== prior.structured_sha256) return replay;
  } else if (previous) {
    // A historical receipt can update only an existing, live publication under this owner.
    return fail("archive_conflict",409);
  }
  const size = plain.size + (structure?.size ?? 0);
  const {sql:capacity,args:quotaArgs} = env.ACCOUNT_LIBRARY_ONLY
    ? libraryCapacity(env,owner,{entry:id,published:size,committing:stage?.generation})
    : {sql:"COALESCE((SELECT SUM(bytes+structured_bytes) FROM account_transcript_archives WHERE user_id=? AND id<>?),0)<=?",
        args:[owner,id,archiveStorageLimit(env)-size]};
  const ready = stage ? "EXISTS (SELECT 1 FROM account_archive_uploads WHERE user_id=? AND id=? AND generation=? AND expires_at>? AND ready=1)" : "1";
  const readyArgs = stage ? [owner,id,stage.generation,Date.now()] : [];
  const guard = [owner,id,change.id];
  const accepted = "EXISTS (SELECT 1 FROM account_transcript_archives WHERE user_id=? AND id=? AND publication=?)";
  const content = [plain.digest,plain.size,structure?.digest ?? null,structure?.size ?? 0];
  let writes;
  if (previous) {
    // Only the caller whose digests match may replace chunks. The publication ID lives inside this
    // transaction, so another device cannot pass the write guard even if it sent the same content.
    writes = [
      sql(`UPDATE account_transcript_archives SET publication=?,upload_id=?,sha256=?,bytes=?,structured_sha256=?,structured_bytes=?
        WHERE user_id=? AND id=? AND sha256=? AND structured_sha256 IS ? AND ${capacity} AND ${ready}`,
        change.id,stage?.key ?? null,...content,owner,id,previous.sha256,previous.structuredSHA256 ?? null,...quotaArgs,...readyArgs),
      sql(`DELETE FROM account_transcript_archive_chunks WHERE user_id=? AND id=? AND ${accepted}`,owner,id,...guard),
    ];
  } else {
    if (change.project) await rekeyProjects(env,owner);
    const created = "EXISTS (SELECT 1 FROM account_meetings WHERE user_id=? AND id=? AND last_mutation=?)";
    writes = [
      sql(`INSERT INTO account_meetings(user_id,id,title,start_at,end_at,revision,deleted,last_mutation)
        SELECT ?,?,?,?,?,1,0,? WHERE EXISTS(SELECT 1 FROM account_users WHERE user_id=?) AND ${capacity} AND ${ready}
        AND NOT EXISTS (SELECT 1 FROM account_google_bookings WHERE user_id=? AND meeting_id=?)
        AND NOT EXISTS (SELECT 1 FROM account_recordings WHERE user_id=? AND id=?)
        AND NOT EXISTS (SELECT 1 FROM account_recording_tombstones WHERE user_id=? AND id=?)
        AND NOT EXISTS (SELECT 1 FROM account_transcript_imports WHERE user_id=? AND id=?)
        ON CONFLICT(user_id,id) DO NOTHING`,
        owner,id,change.title,change.start,change.end,change.id,owner,...quotaArgs,...readyArgs,owner,id,owner,id,owner,id,owner,id),
      sql(`INSERT INTO account_meeting_details(user_id,meeting_id,kind) SELECT ?,?,'capture' WHERE ${created}`,owner,id,...guard),
      ...projectWrites(db,change,owner,id),
      sql(`INSERT INTO account_transcript_archives(user_id,id,publication,upload_id,sha256,bytes,structured_sha256,structured_bytes)
        SELECT ?,?,?,?,?,?,?,? WHERE ${created}`,owner,id,change.id,stage?.key ?? null,...content,...guard),
    ];
  }
  if (stage) {
    writes.push(sql(`INSERT INTO account_transcript_archive_chunks(user_id,id,form,part,content)
      SELECT user_id,id,form,form_part,content FROM account_archive_upload_chunks
      WHERE user_id=? AND id=? AND generation=? AND ${accepted}`,owner,id,stage.generation,...guard));
    writes.push(sql(`DELETE FROM account_archive_uploads WHERE user_id=? AND id=? AND generation=? AND ${accepted}`,owner,id,stage.generation,...guard));
  } else {
    for (const [form, data] of [["text",plain],["structure",structure]]) {
      data?.chunks.forEach((chunk,part) => writes.push(sql(`INSERT INTO account_transcript_archive_chunks
        (user_id,id,form,part,content) SELECT ?,?,?,?,? WHERE ${accepted}`,owner,id,form,part,chunk,...guard)));
    }
  }
  const results = await db.batch([...writes,select,sql("SELECT deleted FROM account_meetings WHERE user_id=? AND id=?",owner,id),
    sql(`SELECT ${capacity} AS fits`,...quotaArgs)]);
  const [saved,meeting,quota] = results.slice(-3).map(result => result.results[0]);
  if (saved) {
    // Unrelated concurrent edits win over quota errors. Replays win over both.
    if (!quota.fits && previous && saved.sha256 === previous.sha256 &&
        saved.structured_sha256 === (previous.structuredSHA256 ?? null)) return fail("archive_quota",507);
    return archiveReceipt(saved,id,plain,structure);
  }
  if (meeting?.deleted) return fail("archive_removed",410);
  return !meeting && !quota.fits ? fail("archive_quota",507) : fail("archive_conflict",409);
}

export async function archiveRecordingsFor(env,owner) {
  const {results} = await env.ACCOUNT_DB.prepare(`SELECT id,bytes,sha256,structured_sha256 FROM account_transcript_archives
    WHERE user_id=? AND sha256 IS NOT NULL ORDER BY id`).bind(owner).all();
  return results.map(row => ({id:row.id,meetingId:row.id,source:"mac-archive",status:"completed",transcript:null,
    transcriptStoredSeparately:true,transcriptAvailable:true,transcriptBytes:row.bytes,sha256:row.sha256,
    ...(row.structured_sha256 ? {structuredSHA256:row.structured_sha256} : {})}));
}

export async function archiveTranscript(env,[owner,meeting,id],form) {
  if (meeting !== id) return null;
  const db = env.ACCOUNT_DB;
  const meta = await db.prepare(archiveSelect).bind(owner,id).first();
  if (!meta) return null;
  if (!meta.sha256) return fail("archive_removed",410);
  const size = form === "text" ? meta.bytes : meta.structured_bytes;
  if (!size) return fail("not_found",404);
  // Read up to sixteen staged rows per pull. At most 512 parts belong to an entire upload,
  // keeping a full read below the Free D1 query count. A republish/erase aborts the old stream.
  const count = await db.prepare("SELECT COUNT(*) AS n FROM account_transcript_archive_chunks WHERE user_id=? AND id=? AND form=?")
    .bind(owner,id,form).first("n");
  const pageSize = Math.max(1,Math.min(16,Math.ceil(count/8)));
  // Some SQLite adapters truncate TEXT reads at U+0000. Return only those rare rows as hex.
  const chunk = db.prepare(`SELECT CASE WHEN has_nul=0 THEN content END AS text,
    CASE WHEN has_nul=1 THEN hex(content) END AS escaped
    FROM account_transcript_archive_chunks JOIN account_transcript_archives USING(user_id,id)
    WHERE user_id=? AND id=? AND form=? AND part>=? AND publication=? ORDER BY part LIMIT ?`);
  return transcriptStream(chunk,[owner,id,form],meta.publication,size,pageSize,form);
}

// The query binds the owner and document keys before the next part, immutable publication and limit.
// Underlying rows must be selected in ascending part order. Removal or republish interrupts the read.
export function bytesFromHex(hex) {
  if (typeof Uint8Array.fromHex === "function") return Uint8Array.fromHex(hex);
  const bytes = new Uint8Array(hex.length/2);
  for (let i=0;i<bytes.length;i++) bytes[i] = parseInt(hex.slice(i*2,i*2+2),16);
  return bytes;
}

export function transcriptStream(chunk,keys,publication,size,pageSize,form="text") {
  let part=0, remaining=size;
  const stream = new ReadableStream({async pull(controller) {
    const {results} = await chunk.bind(...keys,part,publication,pageSize).all();
    if (!results.length) throw new Error("archive_unavailable");
    for (const row of results) {
      const bytes = row.escaped != null ? bytesFromHex(row.escaped) : encoder.encode(row.text);
      remaining -= bytes.length;
      if (!bytes.length || remaining < 0) throw new Error("archive_unavailable");
      controller.enqueue(bytes);
      part++;
    }
    if (!remaining) controller.close();
  }});
  return new Response(stream,{headers:{"Content-Type":form === "text" ? "text/plain; charset=utf-8" : "application/json; charset=utf-8",
    "Content-Length":String(size),"Cache-Control":"no-store"}});
}

export async function removeArchive(db,owner,meeting,id) {
  if (meeting !== id) return null;
  const removed = await db.prepare(`UPDATE account_transcript_archives SET sha256=NULL,bytes=0,
    structured_sha256=NULL,structured_bytes=0 WHERE user_id=? AND id=? RETURNING id`).bind(owner,id).first();
  return removed ? new Response(null,{status:204}) : null;
}
