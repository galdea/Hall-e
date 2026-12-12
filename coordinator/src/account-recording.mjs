import { createHash } from "node:crypto";

const MiB = 1024 * 1024;
const PART_SIZE = 8 * MiB;
const MAX_AUDIO = 256 * MiB;
const INLINE_TRANSCRIPT = 512 * 1024;
const STORED_TRANSCRIPT = 8 * MiB;
const MINUTE = 60_000;
const DAY = 24 * 60 * MINUTE;
const STALE_UPLOAD = 7 * DAY;
// ADR 0009 section 7. A different seven days from STALE_UPLOAD: this one runs from delivered_at and
// removes audio only, that one runs from updated_at and removes a whole unfinished recording.
const AUDIO_RETENTION_DAYS = 7;
const CLAIM_TTL = 15 * MINUTE;
const CREDENTIAL_BACKOFF = 5 * MINUTE;
const POLL_INTERVAL = 15_000;
const DEFAULT_MAX_JOBS = 8;
const DEFAULT_MAX_DURATION_MS = 25_000;
const liveMeeting = `EXISTS (SELECT 1 FROM account_meetings m
  WHERE m.user_id = account_recordings.user_id AND m.id = account_recordings.meeting_id AND m.deleted = 0)`;
// The regions each processor accepts. Deepgram and ElevenLabs have no region choice, so their only value is "".
const PROVIDER_REGIONS = { deepgram: [""], elevenlabs: [""], speechmatics: ["eu1", "us1"] };

function json(value, status = 200) {
  return Response.json(value, { status, headers: { "Cache-Control": "private, no-store" } });
}
const error = (code, status) => json({ error: code }, status);
const key = (blob, index) => `recordings/${blob}/${index}`;
const transcriptKey = (blob) => `recordings/${blob}/transcript`;
const parts = (row) => Math.ceil(row.size / PART_SIZE);
const partBytes = (row, index) => Math.min(PART_SIZE, row.size - index * PART_SIZE);
const hash = (bytes) => createHash("sha256").update(bytes).digest("hex");
// The audio of a recording, and every R2 object under its prefix: the retention pass of ADR 0009
// section 7 deletes the audio parts and never the separately stored transcript; a disposal takes both.
const audioKeys = (row) => Array.from({ length: parts(row) }, (_, i) => key(row.blob_id, i));
const objectKeys = (row) => [...audioKeys(row), transcriptKey(row.blob_id)];
const withStored = `account_recordings LEFT JOIN account_recording_transcripts stored USING (blob_id)
  LEFT JOIN account_recording_delivery delivery USING (blob_id)`;

function view(row) {
  const result = {
    id: row.id,
    meetingId: row.meeting_id,
    status: row.status,
    detail: row.detail,
    transcript: row.transcript,
    partSize: PART_SIZE,
    provider: row.provider,
    region: row.region || null,
    // The manifest digest of the uploaded file (ADR 0009 section 11), so the Mac can link an
    // account recording to a session imported from the same bytes instead of importing it twice.
    audioSha256: row.sha256,
    // When the Mac confirmed it holds the transcript, and when the cloud audio was removed because
    // of it. A reader that finds audioDeletedAt set still has the transcript; a reader that finds
    // deliveredAt null must warn before destroying text no device has yet.
    deliveredAt: row.delivered_at ?? null,
    audioDeletedAt: row.audio_removed_at ?? null,
  };
  // Older clients keep the same shape; text kept in R2 is read from the transcript endpoint.
  if (row.stored_bytes != null) result.transcriptStoredSeparately = true;
  if (row.provider === "hall-e") result.audioAvailable = row.status === "stored";
  return result;
}

function lazyView(row) {
  const { transcriptStoredSeparately, ...result } = view({ ...row, transcript: null });
  const bytes = row.stored_bytes ?? row.text_bytes;
  return { ...result, audioAvailable: row.status !== "uploading" && row.audio_removed_at == null,
    transcriptAvailable: bytes != null, transcriptBytes: bytes ?? null };
}

// Lazy listings never read transcript text from D1, only its size.
export async function recordingsFor(env, userId, { lazy = false } = {}) {
  const text = lazy ? "length(CAST(transcript AS BLOB)) AS text_bytes" : "transcript";
  const { results } = await env.ACCOUNT_DB.prepare(
    `SELECT id, meeting_id, status, detail, ${text}, provider, region, sha256, stored.bytes AS stored_bytes,
      delivery.delivered_at, delivery.audio_removed_at
    FROM ${withStored} WHERE user_id=? AND status!='disposing' AND ${liveMeeting} ORDER BY consent_at, id`,
  )
    .bind(userId)
    .all();
  return results.map(lazy ? lazyView : view);
}

async function find(db, ids) {
  return db
    .prepare(
      `SELECT account_recordings.*, stored.bytes AS stored_bytes,
      delivery.delivered_at, delivery.audio_removed_at FROM ${withStored}
    WHERE user_id=? AND meeting_id=? AND id=? AND status!='disposing' AND ${liveMeeting}`,
    )
    .bind(...ids)
    .first();
}

// The owner's transcript text, wherever it is kept; null when the recording has none.
export async function recordingTranscript(env, ids) {
  const row = await find(env.ACCOUNT_DB, ids);
  if (!row || row.stored_bytes == null) return row?.transcript ?? null;
  const object = await env.ACCOUNT_AUDIO.get(transcriptKey(row.blob_id));
  if (!object) throw new Error("missing_transcript");
  return object.text();
}

// Absent meetings stay indistinguishable from another account's meetings.
export async function recordingDeletion(db, [userId, meetingId, recordingId]) {
  const row = await db.prepare(`SELECT m.deleted,
    EXISTS (SELECT 1 FROM account_recording_tombstones t WHERE t.user_id=m.user_id AND t.meeting_id=m.id AND t.id=?) AS removed
    FROM account_meetings m WHERE m.user_id=? AND m.id=?`).bind(recordingId, userId, meetingId).first();
  if (row?.deleted) return error("meeting_deleted", 410);
  return row?.removed ? error("recording_deleted", 410) : null;
}

async function isDisposing(db, ids) {
  return Boolean(
    await db
      .prepare(
        `SELECT 1 FROM account_recordings WHERE user_id=? AND meeting_id=? AND id=?
      AND status='disposing' AND ${liveMeeting}`,
      )
      .bind(...ids)
      .first(),
  );
}

// Keep input bounded even when the sender omits or understates Content-Length.
async function bytesAtMost(body, limit) {
  if (!body) return new Uint8Array(0);
  const reader = body.getReader();
  const chunks = [];
  let size = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > limit) {
        await reader.cancel();
        throw new RangeError("body_too_large");
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  if (chunks.length === 1) return chunks[0];
  const result = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    result.set(chunk, offset);
    offset += chunk.length;
  }
  return result;
}

function configuredSpeechmaticsRegion(env) {
  const region = typeof env.ACCOUNT_SPEECHMATICS_REGION === "string"
    ? env.ACCOUNT_SPEECHMATICS_REGION.trim().toLowerCase()
    : "";
  return PROVIDER_REGIONS.speechmatics.includes(region) ? region : null;
}

// ADR 0010: the operator chooses the processor, not the client. ACCOUNT_ALLOWED_PROVIDERS is a
// comma-separated list of "provider" or "provider:region". For a regional processor like
// Speechmatics, a region-less entry only permits the Worker's configured ACCOUNT_SPEECHMATICS_REGION
// (and any pinned region must match it too), so the Worker never accepts an upload it cannot
// process. One polarity with the roster: an omitted list rejects every upload unless
// ACCOUNT_RELAXED_LIMITS opens it, and any unrecognised entry invalidates the whole list, so a
// typo at deploy time rejects uploads instead of widening them.
function providerAllowed(env, provider, region) {
  const value = env.ACCOUNT_ALLOWED_PROVIDERS;
  if (value === undefined) return env.ACCOUNT_RELAXED_LIMITS === "yes";
  if (typeof value !== "string") return false;
  const entries = value.split(",").map((entry) => entry.trim().toLowerCase()).filter(Boolean);
  if (entries.length === 0) return false;
  const speechmaticsRegion = configuredSpeechmaticsRegion(env);
  let permitted = false;
  for (const entry of entries) {
    const [name, ...rest] = entry.split(":");
    if (!Object.hasOwn(PROVIDER_REGIONS, name) || rest.length > 1) return false;
    const regions = PROVIDER_REGIONS[name];
    if (rest.length === 1 && !regions.includes(rest[0])) return false;
    if (name === provider) {
      if (name === "speechmatics") {
        if (speechmaticsRegion && speechmaticsRegion === region && (rest.length === 0 || rest[0] === region)) {
          permitted = true;
        }
      } else if (rest.length === 0 || rest[0] === region) {
        permitted = true;
      }
    }
  }
  return permitted;
}

async function initialize(request, env, ids, onQueued) {
  const db = env.ACCOUNT_DB;
  let spec;
  try {
    spec = JSON.parse(new TextDecoder().decode(await bytesAtMost(request.body, 2048)));
  } catch {
    return error("invalid_manifest", 400);
  }
  const region = spec?.region ?? "";
  if (
    !spec ||
    spec.consent !== true ||
    !Number.isSafeInteger(spec.size) ||
    spec.size < 1 ||
    spec.size > MAX_AUDIO ||
    typeof spec.sha256 !== "string" ||
    !/^[a-f0-9]{64}$/.test(spec.sha256) ||
    !["audio/mp4", "audio/wav"].includes(spec.mimeType) ||
    !(
      (spec.provider === "hall-e" && region === "") ||
      (spec.provider === "deepgram" && region === "") ||
      (spec.provider === "elevenlabs" && region === "") ||
      (spec.provider === "speechmatics" && ["eu1", "us1"].includes(region))
    )
  ) {
    return error("invalid_manifest", 400);
  }
  // Checked before the row is written, so a replay naming a provider the operator has since
  // withdrawn is rejected as well.
  if (spec.provider !== "hall-e" && !providerAllowed(env, spec.provider, region)) return error("provider_not_allowed", 400);
  const now = Date.now();
  await db
    .prepare(
      `INSERT INTO account_recordings(user_id,meeting_id,id,blob_id,size,sha256,mime_type,provider,region,consent_at,status,updated_at)
    SELECT ?,?,?,?,?,?,?,?,?,?,'uploading',? WHERE EXISTS
    (SELECT 1 FROM account_meetings WHERE user_id=? AND id=? AND deleted=0)
    AND NOT EXISTS (SELECT 1 FROM account_recording_tombstones WHERE user_id=? AND meeting_id=? AND id=?)
    AND NOT EXISTS (SELECT 1 FROM account_transcript_archives WHERE user_id=? AND id=?)
    AND NOT EXISTS (SELECT 1 FROM account_transcript_imports WHERE user_id=? AND meeting_id=? AND id=?)
    ON CONFLICT(user_id,meeting_id,id) DO NOTHING`,
    )
    .bind(
      ...ids,
      crypto.randomUUID(),
      spec.size,
      spec.sha256,
      spec.mimeType,
      spec.provider,
      region,
      now,
      now,
      ids[0],
      ids[1],
      ...ids,
      ids[0], ids[2],
      ...ids,
    )
    .run();
  // A separate, deliberate transcription request can reuse already verified private audio.
  // The content hash, media type and size bind that consent to precisely the same file.
  let promoted = false;
  if (spec.transcribeStored === true && spec.provider !== "hall-e") {
    const updated = await db.prepare(`UPDATE account_recordings SET provider=?,region=?,consent_at=?,updated_at=?,
      status=CASE WHEN status='stored' THEN 'queued' ELSE status END
      WHERE user_id=? AND meeting_id=? AND id=? AND provider='hall-e' AND status IN ('stored','uploading')
      AND sha256=? AND size=? AND mime_type=? AND ${liveMeeting}`)
      .bind(spec.provider, region, now, now, ...ids, spec.sha256, spec.size, spec.mimeType).run();
    promoted = Boolean(updated.meta.changes);
  }
  const row = await find(db, ids);
  if (!row) return await recordingDeletion(db, ids) ??
    ((await isDisposing(db, ids)) ? error("upload_disposing", 503) : error("not_found", 404));
  if (
    row.size !== spec.size ||
    row.sha256 !== spec.sha256 ||
    row.mime_type !== spec.mimeType ||
    row.provider !== spec.provider ||
    row.region !== region
  )
    return error("manifest_conflict", 409);
  if (promoted && row.status === "queued") onQueued?.();
  return json(view(row));
}

async function putPart(request, env, row, index) {
  const count = parts(row);
  if (!Number.isSafeInteger(index) || index < 0 || index >= count) return error("unknown_part", 400);
  const expected = partBytes(row, index);
  const length = request.headers.get("Content-Length");
  if (length !== null && Number(length) !== expected) return error("part_length", 400);
  let bytes;
  try {
    bytes = await bytesAtMost(request.body, expected);
  } catch (e) {
    if (e instanceof RangeError) return error("part_length", 400);
    throw e;
  }
  if (bytes.byteLength !== expected) return error("part_length", 400);
  const digest = hash(bytes);
  const db = env.ACCOUNT_DB;
  // Reserve the immutable digest before R2 IO; a crash between operations is repairable by replay.
  await db
    .prepare(
      `INSERT INTO account_recording_parts(blob_id,part_index,digest)
    SELECT blob_id,?,? FROM account_recordings WHERE blob_id=? AND status='uploading' AND ${liveMeeting}
    ON CONFLICT(blob_id,part_index) DO NOTHING`,
    )
    .bind(index, digest, row.blob_id)
    .run();
  const saved = await db
    .prepare("SELECT * FROM account_recording_parts WHERE blob_id=? AND part_index=?")
    .bind(row.blob_id, index)
    .first();
  if (!saved || saved.digest !== digest) return error("part_conflict", 409);
  if (!saved.stored) {
    const objectKey = key(row.blob_id, index);
    await env.ACCOUNT_AUDIO.put(objectKey, bytes);
    const [updated] = await db.batch([
      db
        .prepare(
          `UPDATE account_recording_parts SET stored=1 WHERE blob_id=? AND part_index=?
        AND EXISTS (SELECT 1 FROM account_recordings WHERE blob_id=? AND status!='disposing' AND ${liveMeeting})`,
        )
        .bind(row.blob_id, index, row.blob_id),
      db
        .prepare("UPDATE account_recordings SET updated_at=? WHERE blob_id=? AND status='uploading'")
        .bind(Date.now(), row.blob_id),
    ]);
    if (!updated.meta.changes) {
      await env.ACCOUNT_AUDIO.delete(objectKey);
      return error("not_found", 404);
    }
  }
  return json({ index });
}

async function* audioParts(bucket, row) {
  for (let i = 0; i < parts(row); i++) {
    const object = await bucket.get(key(row.blob_id, i));
    if (!object || object.size !== partBytes(row, i)) throw new Error("missing_audio");
    for await (const bytes of object.body) yield bytes;
  }
}

// D1 can record a part that R2 no longer holds. Ask the sender for those parts again; their
// reserved digests stay, so only the same bytes are accepted. Present objects are never deleted.
async function lostParts(env, row) {
  const lost = [];
  for (let i = 0; i < parts(row); i++) {
    const object = await env.ACCOUNT_AUDIO.head(key(row.blob_id, i));
    if (object?.size !== partBytes(row, i)) lost.push(i);
  }
  if (!lost.length) return false;
  const db = env.ACCOUNT_DB;
  await db.batch([
    db
      .prepare(
        `UPDATE account_recording_parts SET stored=0 WHERE blob_id=? AND part_index IN (SELECT value FROM json_each(?))
      AND EXISTS (SELECT 1 FROM account_recordings WHERE blob_id=? AND status='uploading')`,
      )
      .bind(row.blob_id, JSON.stringify(lost), row.blob_id),
    db
      .prepare("UPDATE account_recordings SET updated_at=? WHERE blob_id=? AND status='uploading'")
      .bind(Date.now(), row.blob_id),
  ]);
  return true;
}

async function complete(env, row, ids, onQueued) {
  if (row.status !== "uploading") return json(view(row));
  const db = env.ACCOUNT_DB;
  const saved = await db
    .prepare("SELECT COUNT(*) AS n FROM account_recording_parts WHERE blob_id=? AND stored=1")
    .bind(row.blob_id)
    .first();
  if (saved.n !== parts(row) || (await lostParts(env, row))) return error("missing_parts", 409);
  const digest = createHash("sha256");
  for await (const bytes of audioParts(env.ACCOUNT_AUDIO, row)) digest.update(bytes);
  if (digest.digest("hex") !== row.sha256) return error("digest_mismatch", 409);
  // The verified manifest and parts are immutable. This row is also the persistent, unique job.
  await db
    .prepare(
      `UPDATE account_recordings SET status=CASE WHEN provider='hall-e' THEN 'stored' ELSE 'queued' END,updated_at=?
    WHERE blob_id=? AND status='uploading' AND ${liveMeeting}`,
    )
    .bind(Date.now(), row.blob_id)
    .run();
  const current = await find(db, ids);
  if (current?.status === "queued") onQueued?.();
  return current ? json(view(current)) : (await recordingDeletion(db, ids) ?? error("not_found", 404));
}

const discarded = () => new Response(null, { status: 204, headers: { "Cache-Control": "private, no-store" } });

// Mark the identity even if the first upload has not arrived. Stale-upload cleanup, in
// contrast, does not write a tombstone: a retry with its original identity may still succeed.
async function discard(db, ids) {
  const [userId, meetingId] = ids;
  const now = Date.now();
  const [, , receipt] = await db.batch([
    db.prepare(`INSERT INTO account_recording_tombstones(user_id,meeting_id,id,deleted_at)
      SELECT ?,?,?,? WHERE EXISTS (SELECT 1 FROM account_meetings WHERE user_id=? AND id=? AND deleted=0)
      AND NOT EXISTS (SELECT 1 FROM account_transcript_archives WHERE user_id=? AND id=?)
      AND (NOT EXISTS (SELECT 1 FROM account_transcript_imports WHERE user_id=? AND meeting_id=? AND id=?)
        OR EXISTS (SELECT 1 FROM account_recordings WHERE user_id=? AND meeting_id=? AND id=?))
      ON CONFLICT DO NOTHING`).bind(...ids, now, userId, meetingId, userId, ids[2], ...ids, ...ids),
    db.prepare(`UPDATE account_recordings SET status='disposing',transcript=NULL,claim=NULL,updated_at=?
      WHERE user_id=? AND meeting_id=? AND id=? AND status!='disposing' AND ${liveMeeting}`).bind(now, ...ids),
    db.prepare("SELECT id FROM account_recording_tombstones WHERE user_id=? AND meeting_id=? AND id=?").bind(...ids),
  ]);
  if (receipt.results.length) return discarded();
  return await recordingDeletion(db, ids) ?? error("not_found", 404);
}

// ADR 0009 section 4. The Mac calls this once it has written session.json, and keeps calling until
// it is acknowledged. Idempotent: the first call fixes delivered_at and every replay returns it.
// `find` already scopes the row to its owner and a live meeting, so nobody else can mark a
// delivery. Text must already exist on the service — the ADR is silent, and accepting a recording
// with nothing to deliver would start the retention clock on audio that is still the only copy.
async function delivered(env, row, ids) {
  if (row.transcript == null && row.stored_bytes == null) return error("transcript_unavailable", 409);
  const db = env.ACCOUNT_DB;
  // INSERT … ON CONFLICT DO NOTHING, never DO UPDATE: a replay must not move the timestamp, and the
  // version trigger's INSERT OR REPLACE would inherit an upsert's conflict handling.
  await db
    .prepare(
      `INSERT INTO account_recording_delivery(blob_id,delivered_at)
    SELECT blob_id,? FROM account_recordings WHERE blob_id=? AND status!='disposing' AND ${liveMeeting}
    ON CONFLICT(blob_id) DO NOTHING`,
    )
    .bind(Date.now(), row.blob_id)
    .run();
  const current = await find(db, ids);
  return current ? json(view(current)) : (await recordingDeletion(db, ids) ?? error("not_found", 404));
}

// Owner-safe recovery for failed, review or backed-off recordings without deleting R2 audio.
// Verifies every audio part still exists in R2, clears stale failure/backoff state, and kicks
// immediate processing. Preserves an active remote `provider_job` when nudging `processing`.
async function requeue(env, row, ids, onQueued) {
  if (row.audio_removed_at != null) return error("audio_removed", 410);
  if (
    row.provider === "hall-e" ||
    row.transcript != null ||
    row.stored_bytes != null ||
    !["failed", "review", "queued", "processing"].includes(row.status)
  ) {
    return error("recording_not_requeueable", 409);
  }
  if (!providerAllowed(env, row.provider, row.region)) return error("provider_not_allowed", 400);
  for (let i = 0; i < parts(row); i++) {
    const object = await env.ACCOUNT_AUDIO.head(key(row.blob_id, i));
    if (object?.size !== partBytes(row, i)) return error("audio_removed", 410);
  }
  const db = env.ACCOUNT_DB;
  const now = Date.now();
  if (row.status === "failed" || row.status === "review") {
    await db
      .prepare(
        `UPDATE account_recordings SET status='queued',detail=NULL,provider_job=NULL,claim=NULL,next_at=0,updated_at=?
      WHERE blob_id=? AND status IN ('failed','review') AND ${liveMeeting}`,
      )
      .bind(now, row.blob_id)
      .run();
  } else {
    await db
      .prepare(
        `UPDATE account_recordings SET detail=NULL,next_at=0,updated_at=?
      WHERE blob_id=? AND status=? AND claim IS NULL AND ${liveMeeting}`,
      )
      .bind(now, row.blob_id, row.status)
      .run();
  }
  const current = await find(db, ids);
  if (current && current.claim == null && (current.status === "queued" || current.status === "processing")) onQueued?.();
  return current ? json(view(current)) : (await recordingDeletion(db, ids) ?? error("not_found", 404));
}

export async function handleRecording(request, env, userId, meetingId, recordingId, tail, { onQueued } = {}) {
  const ids = [userId, meetingId, recordingId];
  if (!tail && request.method === "DELETE") return discard(env.ACCOUNT_DB, ids);
  if (!tail && request.method === "PUT") return initialize(request, env, ids, onQueued);
  const row = await find(env.ACCOUNT_DB, ids);
  const part = /^parts\/(0|[1-9]\d{0,3})$/.exec(tail);
  if (!row) {
    const deleted = await recordingDeletion(env.ACCOUNT_DB, ids);
    if (deleted) return deleted;
    const write = (part && request.method === "PUT") || (tail === "complete" && request.method === "POST");
    return write && (await isDisposing(env.ACCOUNT_DB, ids)) ? error("upload_disposing", 503) : error("not_found", 404);
  }
  if (!tail && request.method === "GET") return json(view(row));
  if (tail === "audio" && request.method === "GET") {
    if (row.audio_removed_at != null) return error("audio_removed", 410);
    if (row.status === "uploading") return error("audio_incomplete", 409);
    return new Response(streamBody(audioParts(env.ACCOUNT_AUDIO, row), row.size), { headers: {
      "Content-Type": row.mime_type, "Content-Length": String(row.size), "Cache-Control": "private, no-store",
      "X-Content-Type-Options": "nosniff",
    } });
  }
  if (part && request.method === "PUT") return putPart(request, env, row, Number(part[1]));
  if (tail === "complete" && request.method === "POST") {
    // Existing clients send an empty JSON object. Consume it before replying so
    // the connection can safely carry the next request, including a replay.
    try { await bytesAtMost(request.body, 2048); }
    catch { return error("body_too_large", 413); }
    return complete(env, row, ids, onQueued);
  }
  if (tail === "requeue" && request.method === "POST") return requeue(env, row, ids, onQueued);
  if (tail === "delivered" && request.method === "POST") return delivered(env, row, ids);
  return error("not_found", 404);
}

// Send a bounded stream with a known length, including the Speechmatics multipart envelope.
function streamBody(iterable, length) {
  const iterator = iterable[Symbol.asyncIterator]();
  const body = new ReadableStream({
    async pull(controller) {
      const { done, value } = await iterator.next();
      if (done) controller.close();
      else controller.enqueue(value);
    },
    cancel() {
      return iterator.return?.();
    },
  });
  if (typeof FixedLengthStream === "undefined") return body;
  const fixed = new FixedLengthStream(length);
  // A source error also errors the readable end consumed by fetch.
  body.pipeTo(fixed.writable).catch(() => {});
  return fixed.readable;
}

function ready(env, row) {
  if (env.ACCOUNT_ENABLE_TRANSCRIPTION !== "yes") return false;
  if (row.provider === "deepgram") return Boolean(env.ACCOUNT_DEEPGRAM_KEY);
  if (row.provider === "elevenlabs") return Boolean(env.ACCOUNT_ELEVENLABS_KEY);
  return (
    Boolean(env.ACCOUNT_SPEECHMATICS_KEY) &&
    configuredSpeechmaticsRegion(env) === row.region &&
    env.ACCOUNT_SPEECHMATICS_TRAINING_OPT_OUT === "confirmed"
  );
}

// Report only processors that can accept a recording under the current policy.
// A regional processor must also match the region shown in the client consent.
export function availableRecordingProviders(env) {
  if (!env.ACCOUNT_AUDIO || env.ACCOUNT_LIBRARY_ONLY) return [];
  return Object.entries(PROVIDER_REGIONS).flatMap(([provider, regions]) =>
    regions.filter(region => providerAllowed(env, provider, region) && ready(env, {provider, region}))
      .map(region => region ? provider + ":" + region : provider));
}

async function jsonBody(response, maxSize) {
  return JSON.parse(new TextDecoder().decode(await bytesAtMost(response.body, maxSize)));
}

function resultText(text) {
  // Keep one D1 row bounded and move longer text to R2; report a review state instead of publishing a truncated result.
  const bytes = typeof text === "string" ? new TextEncoder().encode(text) : null;
  if (!bytes || bytes.length > STORED_TRANSCRIPT) {
    return { status: "review", detail: "transcript_unreadable_or_oversize" };
  }
  return bytes.length > INLINE_TRANSCRIPT ? { status: "completed", stored: bytes } : { status: "completed", transcript: text };
}

function timeLabel(seconds) {
  if (!Number.isFinite(seconds) || seconds < 0) return "";
  const ms = Math.round(seconds * 1000);
  const hours = Math.floor(ms / 3_600_000);
  const minutes = String(Math.floor(ms / 60_000) % 60).padStart(2, "0");
  const remainder = String(Math.floor(ms / 1000) % 60).padStart(2, "0");
  return `${hours}:${minutes}:${remainder}.${String(ms % 1000).padStart(3, "0")}`;
}

function segmentLine(text, speaker, start, end) {
  const range = [timeLabel(start), timeLabel(end)].filter(Boolean).join("–");
  const label = [range, speaker].filter(Boolean).join(" · ");
  return label ? `[${label}] ${text}` : text;
}

// Publish readable turns while retaining the provider's actual time boundaries and speaker IDs.
function wordTurns(tokens) {
  const lines = [];
  let speaker,
    start,
    end,
    words = "";
  function flush() {
    if (words) lines.push(segmentLine(words, speaker, start, end));
    words = "";
    start = undefined;
    end = undefined;
  }
  for (const token of tokens) {
    if (typeof token.text !== "string") throw new Error("invalid_word");
    if (!token.punctuation) {
      if (speaker !== token.speaker) flush();
      speaker = token.speaker;
    }
    start ??= token.start;
    end = token.end ?? end;
    words += (words && !token.attach ? " " : "") + token.text;
    if (token.eos) flush();
  }
  flush();
  return lines.join("\n");
}

function deepgramText(data) {
  const alternative = data.results?.channels?.[0]?.alternatives?.[0];
  if (typeof alternative?.transcript !== "string") throw new Error("invalid_result");
  const utterances = data.results.utterances;
  const speakerLabel = (id) => (Number.isInteger(id) ? `S${id}` : undefined);
  if (Array.isArray(utterances) && utterances.length) {
    return utterances
      .map((turn) => {
        if (typeof turn.transcript !== "string") throw new Error("invalid_utterance");
        return segmentLine(turn.transcript, speakerLabel(turn.speaker), turn.start, turn.end);
      })
      .join("\n");
  }
  if (Array.isArray(alternative.words) && alternative.words.length) {
    return wordTurns(
      alternative.words.map((word) => ({
        text: word.punctuated_word ?? word.word,
        speaker: speakerLabel(word.speaker),
        start: word.start,
        end: word.end,
      })),
    );
  }
  return alternative.transcript;
}

function speechmaticsText(data) {
  if (!Array.isArray(data.results)) throw new Error("invalid_result");
  return wordTurns(
    data.results
      .filter((item) => item.type === "word" || item.type === "punctuation")
      .map((item) => {
        const first = item.alternatives?.[0];
        const punctuation = item.type === "punctuation";
        const speaker =
          typeof first?.speaker === "string" && first.speaker && first.speaker !== "UU"
            ? first.speaker
            : undefined;
        return {
          text: first?.content,
          speaker,
          start: item.start_time,
          end: item.end_time,
          punctuation,
          attach: item.attaches_to === "previous",
          eos: item.is_eos,
        };
      }),
  );
}

function elevenlabsSpeakerLabel(speakerId) {
  if (typeof speakerId !== "string" || !speakerId) return undefined;
  const match = /^speaker_(\d+)$/i.exec(speakerId.trim());
  return match ? `S${match[1]}` : speakerId.trim();
}

function elevenlabsText(data) {
  const words = Array.isArray(data?.words)
    ? data.words.filter((item) => item && item.type !== "spacing" && item.type !== "audio_event")
    : null;
  if (words && words.length > 0) {
    return wordTurns(
      words.map((item) => {
        const text = typeof item.text === "string" ? item.text : "";
        const punctuation = /^[.,;:!?…]+$/.test(text);
        return {
          text,
          speaker: elevenlabsSpeakerLabel(item.speaker_id),
          start: item.start,
          end: item.end,
          punctuation,
          attach: punctuation,
        };
      }),
    );
  }
  if (typeof data?.text === "string" && data.text.trim()) return data.text.trim();
  throw new Error("invalid_result");
}

function retryAfterSeconds(response) {
  const raw = response.headers.get("retry-after");
  if (raw === null || !raw.trim()) return NaN;
  return Number(raw);
}

function failure(response, polling) {
  // 401/402/403 are operator credential, quota or balance problems rather than malformed audio:
  // keep the job recoverable on backoff (preserving provider_job when polling) instead of
  // permanently bricking recordings uploaded during a key rotation or top-up.
  if (response.status === 401 || response.status === 402 || response.status === 403) {
    const seconds = retryAfterSeconds(response);
    return {
      status: polling ? "processing" : "queued",
      detail: "provider_credentials",
      delay: Math.max(CREDENTIAL_BACKOFF, Math.min(3600, Number.isFinite(seconds) ? seconds : 300) * 1000),
    };
  }
  const transient = response.status === 429 || (polling && (response.status === 408 || response.status >= 500));
  if (transient) {
    const seconds = retryAfterSeconds(response);
    return {
      status: polling ? "processing" : "queued",
      detail: "provider_busy",
      delay: Math.max(MINUTE, Math.min(3600, Number.isFinite(seconds) ? seconds : 60) * 1000),
    };
  }
  if (!polling && (response.status === 408 || response.status >= 500)) {
    return { status: "review", detail: "submission_uncertain" };
  }
  return { status: "failed", detail: "provider_rejected" };
}

const providerReference = (value) => (typeof value === "string" && value && value.length <= 200 ? value : undefined);

async function publishedTranscript(response, provider) {
  // An unpublishable result keeps the provider reference, so the paid job stays traceable.
  const header = provider === "deepgram" ? providerReference(response.headers.get("dg-request-id")) : undefined;
  try {
    const data = await jsonBody(response, 12 * MiB);
    if (provider === "speechmatics") return resultText(speechmaticsText(data));
    if (provider === "elevenlabs") {
      const result = resultText(elevenlabsText(data));
      const requestId = providerReference(data.transcription_id);
      if (requestId) result.job = requestId;
      return result;
    }
    const result = resultText(deepgramText(data));
    const requestId = providerReference(data.metadata?.request_id) ?? header;
    if (requestId) result.job = requestId;
    return result;
  } catch {
    return { status: "review", detail: "transcript_unreadable_or_oversize", job: header };
  }
}

async function submit(env, row, send) {
  const audio = audioParts(env.ACCOUNT_AUDIO, row);
  const options = { method: "POST", redirect: "manual", duplex: "half", signal: AbortSignal.timeout(10 * MINUTE) };
  if (row.provider === "deepgram") {
    const url = new URL("https://api.deepgram.com/v1/listen");
    url.search = new URLSearchParams({
      model: "nova-3",
      language: "multi",
      smart_format: "true",
      utterances: "true",
      diarize_model: "v2",
      mip_opt_out: "true",
    }).toString();
    const response = await send(url, {
      ...options,
      headers: { Authorization: `Token ${env.ACCOUNT_DEEPGRAM_KEY}`, "Content-Type": row.mime_type },
      body: streamBody(audio, row.size),
    });
    if (!response.ok) return failure(response, false);
    return publishedTranscript(response, "deepgram");
  }
  if (row.provider === "elevenlabs") {
    const encoder = new TextEncoder();
    const boundary = `hall-e-${crypto.randomUUID()}`;
    const ext = row.mime_type === "audio/wav" ? "wav" : "m4a";
    const fieldPart = (name, val) =>
      `--${boundary}\r\nContent-Disposition: form-data; name="${name}"\r\n\r\n${val}\r\n`;
    const prefix = encoder.encode(
      fieldPart("model_id", "scribe_v2") +
      fieldPart("diarize", "true") +
      fieldPart("timestamps_granularity", "word") +
      `--${boundary}\r\nContent-Disposition: form-data; name="file"; filename="recording.${ext}"\r\nContent-Type: ${row.mime_type}\r\n\r\n`,
    );
    const suffix = encoder.encode(`\r\n--${boundary}--\r\n`);
    async function* multipart() {
      yield prefix;
      yield* audio;
      yield suffix;
    }
    const response = await send("https://api.elevenlabs.io/v1/speech-to-text", {
      ...options,
      headers: {
        "xi-api-key": env.ACCOUNT_ELEVENLABS_KEY,
        "Content-Type": `multipart/form-data; boundary=${boundary}`,
      },
      body: streamBody(multipart(), prefix.length + row.size + suffix.length),
    });
    if (!response.ok) return failure(response, false);
    return publishedTranscript(response, "elevenlabs");
  }
  const encoder = new TextEncoder();
  const boundary = `hall-e-${crypto.randomUUID()}`;
  const config = {
    type: "transcription",
    transcription_config: {
      model: "melia-1",
      language: "multi",
      diarization: "speaker",
      speaker_diarization_config: { prefer_current_speaker: true },
    },
    tracking: { reference: row.blob_id },
  };
  const prefix = encoder.encode(
    `--${boundary}\r\nContent-Disposition: form-data; name="config"\r\nContent-Type: application/json\r\n\r\n${JSON.stringify(config)}\r\n--${boundary}\r\nContent-Disposition: form-data; name="data_file"; filename="recording.${row.mime_type === "audio/wav" ? "wav" : "m4a"}"\r\nContent-Type: ${row.mime_type}\r\n\r\n`,
  );
  const suffix = encoder.encode(`\r\n--${boundary}--\r\n`);
  async function* multipart() {
    yield prefix;
    yield* audio;
    yield suffix;
  }
  const url = `https://${row.region}.asr.api.speechmatics.com/v2/jobs/?wait=0&format=json-v2`;
  const response = await send(url, {
    ...options,
    headers: {
      Authorization: `Bearer ${env.ACCOUNT_SPEECHMATICS_KEY}`,
      "Content-Type": `multipart/form-data; boundary=${boundary}`,
    },
    body: streamBody(multipart(), prefix.length + row.size + suffix.length),
  });
  if (response.status !== 201) return failure(response, false);
  const data = await jsonBody(response, MiB);
  if (typeof data.id !== "string" || !/^[a-zA-Z0-9_-]{1,200}$/.test(data.id))
    return { status: "review", detail: "submission_uncertain" };
  return { status: "processing", job: data.id, delay: POLL_INTERVAL };
}

async function pollSpeechmatics(env, row, send) {
  const url = `https://${row.region}.asr.api.speechmatics.com/v2/jobs/${encodeURIComponent(row.provider_job)}`;
  const options = {
    headers: { Authorization: `Bearer ${env.ACCOUNT_SPEECHMATICS_KEY}` },
    redirect: "manual",
    signal: AbortSignal.timeout(30_000),
  };
  const response = await send(url, options);
  if (!response.ok) return failure(response, true);
  const { job } = await jsonBody(response, MiB);
  const reference = job?.tracking?.reference ?? job?.config?.tracking?.reference;
  if (job?.id !== row.provider_job || (reference && reference !== row.blob_id))
    return { status: "review", detail: "job_identity_mismatch" };
  if (["rejected", "deleted", "expired"].includes(job.status))
    return { status: "failed", detail: "provider_rejected" };
  if (job.status !== "done") return { status: "processing", delay: POLL_INTERVAL };
  const transcript = await send(`${url}/transcript?format=json-v2`, options);
  if (!transcript.ok) return failure(transcript, true);
  return publishedTranscript(transcript, "speechmatics");
}

async function disposeOne(env, now) {
  const db = env.ACCOUNT_DB;
  // Claim first. Deletion can be resumed after a crash at any point, including after R2 deletion.
  const row = await db
    .prepare(
      `UPDATE account_recordings SET status='disposing',transcript=NULL WHERE blob_id=(
    SELECT blob_id FROM account_recordings WHERE status='disposing' OR NOT ${liveMeeting}
      OR (status='uploading' AND updated_at<?) ORDER BY updated_at LIMIT 1) RETURNING blob_id,size`,
    )
    .bind(now - STALE_UPLOAD)
    .first();
  if (!row) return false;
  await env.ACCOUNT_AUDIO.delete(objectKeys(row));
  // The delivery record has no foreign key, so nothing cascades: it goes with the row it describes.
  await db.batch([
    db.prepare("DELETE FROM account_recording_delivery WHERE blob_id=?").bind(row.blob_id),
    db.prepare("DELETE FROM account_recordings WHERE blob_id=? AND status='disposing'").bind(row.blob_id),
  ]);
  return true;
}

// ADR 0009 section 7. Cloud audio is removed ACCOUNT_AUDIO_RETENTION_DAYS after the Mac confirmed
// delivery; "0", a negative or an unreadable value switches the pass off rather than falling back
// to a figure the operator did not choose.
function retentionWindow(env) {
  const value = env.ACCOUNT_AUDIO_RETENTION_DAYS;
  if (value === undefined) return AUDIO_RETENTION_DAYS * DAY;
  const days = Number(value);
  return Number.isSafeInteger(days) && days > 0 ? days * DAY : 0;
}

// Delete the audio parts of delivered recordings, keeping the row, its status and its transcript —
// the stored transcript object is a separate key under the same prefix and is never touched here.
// Bounded per invocation like disposeRemoved; a crash between the R2 delete and the conditional
// UPDATE only repeats a harmless delete on the next run.
export async function removeDeliveredAudio(env, { now = Date.now, limit = 16 } = {}) {
  const window = retentionWindow(env);
  if (!window) return;
  const db = env.ACCOUNT_DB;
  const at = now();
  const { results } = await db
    .prepare(
      `SELECT account_recordings.blob_id, size FROM account_recordings
      JOIN account_recording_delivery delivery USING (blob_id)
      WHERE delivery.audio_removed_at IS NULL AND delivery.delivered_at<=?
        AND status!='disposing' AND ${liveMeeting}
      ORDER BY delivery.delivered_at, account_recordings.blob_id LIMIT ?`,
    )
    .bind(at - window, limit)
    .all();
  for (const row of results) {
    try {
      await env.ACCOUNT_AUDIO.delete(audioKeys(row));
    } catch (failure) {
      // One stuck object must not stop the rest or the job processing that follows. The row keeps
      // audio_removed_at NULL and is picked up again by the next run.
      console.error("account_audio_retention_failed", failure?.name ?? "Error");
      continue;
    }
    await db
      .prepare("UPDATE account_recording_delivery SET audio_removed_at=? WHERE blob_id=? AND audio_removed_at IS NULL")
      .bind(at, row.blob_id)
      .run();
  }
}

// Objects of a deleted account. The queue row goes only after R2 confirms; repeating a delete is harmless.
async function disposeQueued(env) {
  const db = env.ACCOUNT_DB;
  const row = await db.prepare("SELECT blob_id, size FROM account_disposals ORDER BY queued_at, blob_id LIMIT 1").first();
  if (!row) return false;
  await env.ACCOUNT_AUDIO.delete(objectKeys(row));
  await db.prepare("DELETE FROM account_disposals WHERE blob_id=?").bind(row.blob_id).run();
  return true;
}

// Run after a delete is acknowledged. The cron remains the fallback for anything left or failed.
export async function disposeRemoved(env, { now = Date.now, limit = 16 } = {}) {
  for (let i = 0; i < limit && ((await disposeQueued(env)) || (await disposeOne(env, now()))); i++);
}

// Drain up to `maxJobs` due jobs per invocation within `maxDurationMs` wall time (always running at
// least one job so large uploads still make progress). Calls can overlap: each job's conditional
// claim is persisted before POST.
export async function processPending(
  env,
  {
    fetch: send = globalThis.fetch.bind(globalThis),
    now: clock = Date.now,
    selectLocalProcessor,
    maxJobs = DEFAULT_MAX_JOBS,
    maxDurationMs = DEFAULT_MAX_DURATION_MS,
  } = {},
) {
  const startedAt = clock();
  const db = env.ACCOUNT_DB;
  await disposeOne(env, startedAt);
  for (let i = 0; i < 16 && (await disposeQueued(env)); i++);
  // After disposal and before job processing (ADR 0009 section 7).
  await removeDeliveredAudio(env, { now: clock });
  await db
    .prepare(
      `UPDATE account_recordings SET status='review',detail='submission_uncertain'
    WHERE status='submitting' AND next_at<=?`,
    )
    .bind(startedAt)
    .run();
  let skipped = 0;
  let processed = 0;
  for (let attempt = 0; processed < maxJobs && attempt < maxJobs * 2; attempt++) {
    const now = clock();
    if (processed > 0 && maxDurationMs > 0 && now - startedAt >= maxDurationMs) break;
    let row = null;
    let localProcessor;
    while (skipped < 16) {
      const candidate = await db
        .prepare(
          `SELECT * FROM account_recordings WHERE status IN ('queued','processing')
        AND next_at<=? AND ${liveMeeting} ORDER BY next_at,updated_at,blob_id LIMIT 1`,
        )
        .bind(now)
        .first();
      if (!candidate) break;
      const local = candidate.status === "queued" ? selectLocalProcessor?.(candidate) : undefined;
      if (local || ready(env, candidate)) {
        row = candidate;
        localProcessor = local;
        break;
      }
      skipped++;
      await db
        .prepare(
          `UPDATE account_recordings SET detail='provider_unconfigured',next_at=?
        WHERE blob_id=? AND status=? AND next_at=?`,
        )
        .bind(now + MINUTE, candidate.blob_id, candidate.status, candidate.next_at)
        .run();
    }
    if (!row) break;
    const polling = row.status === "processing";
    const claim = crypto.randomUUID();
    const leased = await db
      .prepare(
        `UPDATE account_recordings SET status=?,claim=?,next_at=?,detail=NULL
      WHERE blob_id=? AND status=? AND next_at=? AND ${liveMeeting}`,
      )
      .bind(polling ? "processing" : "submitting", claim, now + CLAIM_TTL, row.blob_id, row.status, row.next_at)
      .run();
    if (!leased.meta.changes) continue;
    processed++;
    let result;
    try {
      if (localProcessor) result = await localProcessor(audioParts(env.ACCOUNT_AUDIO, row));
      else result = polling ? await pollSpeechmatics(env, row, send) : await submit(env, row, send);
    } catch {
      // A network failure after POST cannot distinguish a rejected connection from a paid, accepted job.
      result = polling
        ? { status: "processing", detail: "poll_retry", delay: MINUTE }
        : { status: "review", detail: "submission_uncertain" };
    }
    const owned = `blob_id=? AND claim=? AND status!='disposing' AND ${liveMeeting}`;
    const writes = [];
    if (result.stored) {
      // Write the object before publishing it. The marker and the result commit together, or neither does.
      await env.ACCOUNT_AUDIO.put(transcriptKey(row.blob_id), result.stored, {
        httpMetadata: { contentType: "text/plain; charset=utf-8" },
      });
      writes.push(
        db
          .prepare(
            `INSERT INTO account_recording_transcripts(blob_id,bytes) SELECT blob_id,? FROM account_recordings
        WHERE ${owned} ON CONFLICT(blob_id) DO UPDATE SET bytes=excluded.bytes`,
          )
          .bind(result.stored.length, row.blob_id, claim),
      );
    }
    const finishedAt = clock();
    writes.push(
      db
        .prepare(
          `UPDATE account_recordings SET status=?,detail=?,transcript=?,provider_job=COALESCE(?,provider_job),
      claim=NULL,next_at=?,updated_at=? WHERE ${owned}`,
        )
        .bind(
          result.status,
          result.detail ?? null,
          result.transcript ?? null,
          result.job ?? null,
          finishedAt + (result.delay ?? 0),
          finishedAt,
          row.blob_id,
          claim,
        ),
    );
    const updated = (await db.batch(writes)).at(-1);
    if (result.stored && !updated.meta.changes) {
      // A removal won the race and its disposal may already have run. A live row can still publish this key.
      const live = await db
        .prepare(`SELECT 1 FROM account_recordings WHERE blob_id=? AND status!='disposing' AND ${liveMeeting}`)
        .bind(row.blob_id)
        .first();
      if (!live) await env.ACCOUNT_AUDIO.delete(transcriptKey(row.blob_id));
    }
  }
  return processed;
}
