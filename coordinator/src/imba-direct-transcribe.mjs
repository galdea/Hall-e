import { accountJSON } from "./account-meetings.mjs";
import { directCloudTranscriptionEnabled } from "./account-features.mjs";

const MAX_DIRECT_AUDIO_BYTES = 25 * 1024 * 1024;
const DEFAULT_MONTHLY_CAP = 20;
const ALLOWED_AUDIO_MIME = new Set([
  "audio/mp4",
  "audio/m4a",
  "audio/x-m4a",
  "audio/wav",
  "audio/x-wav",
  "audio/mpeg",
  "audio/mp3",
  "application/octet-stream",
]);

const fail = (error, status, extra = {}) => accountJSON({ error, ...extra }, status);

function monthlyCap(env) {
  const parsed = Number(env?.ACCOUNT_DIRECT_TRANSCRIBE_MONTHLY_CAP);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : DEFAULT_MONTHLY_CAP;
}

function monthKeyUtc(ms) {
  return new Date(ms).toISOString().slice(0, 7);
}

async function readBoundedBytes(body, limit) {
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
  const combined = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    combined.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return combined;
}

function speakerIndexFromId(speakerId, seenMap) {
  const trimmed = typeof speakerId === "string" ? speakerId.trim() : "";
  const m = /^speaker_(\d+)$/i.exec(trimmed);
  if (m) return Number(m[1]);
  if (seenMap.has(trimmed)) return seenMap.get(trimmed);
  const next = seenMap.size;
  seenMap.set(trimmed, next);
  return next;
}

function normalizeElevenLabsSegments(data) {
  const words = Array.isArray(data?.words) ? data.words : [];
  const seenSpeakers = new Map();
  const segments = [];
  let current = null;

  for (const item of words) {
    if (!item || item.type === "audio_event") continue;
    if (item.type === "spacing") {
      if (current && typeof item.text === "string") current.text += item.text;
      continue;
    }
    const text = typeof item.text === "string" ? item.text : "";
    if (!text) continue;
    const spk = speakerIndexFromId(item.speaker_id, seenSpeakers);
    const start = typeof item.start === "number" ? item.start : (current?.end ?? 0);
    const end = typeof item.end === "number" ? item.end : start;
    if (!current || current.speaker !== spk) {
      if (current) {
        current.text = current.text.trim();
        if (current.text) segments.push(current);
      }
      current = { speaker: spk, start, end, text };
    } else {
      current.end = Math.max(current.end, end);
      current.text += text;
    }
  }
  if (current) {
    current.text = current.text.trim();
    if (current.text) segments.push(current);
  }

  const plainText = String(data?.text || segments.map((s) => s.text).join(" ")).trim();
  if (segments.length === 0 && plainText) {
    segments.push({ speaker: 0, start: 0, end: 0, text: plainText });
  }
  return { plainText, segments };
}

async function ensureUsageTable(db) {
  await db
    .prepare(
      `CREATE TABLE IF NOT EXISTS imba_direct_transcription_usage (
        user_id TEXT NOT NULL,
        month_key TEXT NOT NULL,
        request_count INTEGER NOT NULL DEFAULT 0,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (user_id, month_key)
      )`,
    )
    .run();
}

/**
 * Synchronous ElevenLabs Scribe v2 proxy for signed-in beta users with zero client keys
 * and zero R2 bucket required, guarded by a per-user monthly quota in D1.
 */
export async function handleDirectTranscribe(
  request,
  env,
  userId,
  { fetchImpl = globalThis.fetch.bind(globalThis), now = Date.now } = {},
) {
  if (!directCloudTranscriptionEnabled(env)) {
    return fail("direct_transcription_disabled", 404);
  }
  if (request.method !== "POST") {
    return fail("method_not_allowed", 405);
  }

  const rawContentType = String(request.headers.get("content-type") || "audio/mp4")
    .split(";")[0]
    .trim()
    .toLowerCase();
  if (!ALLOWED_AUDIO_MIME.has(rawContentType)) {
    return fail("unsupported_media_type", 415);
  }

  const contentLength = Number(request.headers.get("content-length"));
  if (Number.isFinite(contentLength) && contentLength > MAX_DIRECT_AUDIO_BYTES) {
    return fail("body_too_large", 413);
  }

  let audioBytes;
  try {
    audioBytes = await readBoundedBytes(request.body, MAX_DIRECT_AUDIO_BYTES);
  } catch (err) {
    if (err instanceof RangeError) return fail("body_too_large", 413);
    return fail("invalid_audio_body", 400);
  }
  if (!audioBytes || audioBytes.byteLength === 0) {
    return fail("empty_audio", 400);
  }

  const db = env.ACCOUNT_DB;
  await ensureUsageTable(db);
  const currentMs = now();
  const month = monthKeyUtc(currentMs);
  const cap = monthlyCap(env);

  const url = new URL(request.url);
  const language = String(url.searchParams.get("language") || "").trim().toLowerCase();
  const ext = rawContentType.includes("wav") ? "wav" : rawContentType.includes("mpeg") || rawContentType.includes("mp3") ? "mp3" : "m4a";
  const filename = String(url.searchParams.get("filename") || `recording.${ext}`).replace(/[^a-zA-Z0-9._-]/g, "_") || `recording.${ext}`;

  const form = new FormData();
  form.append("model_id", "scribe_v2");
  form.append("diarize", "true");
  form.append("timestamps_granularity", "word");
  if (/^[a-z]{2,3}$/.test(language) && language !== "auto") {
    form.append("language_code", language === "es" ? "spa" : language === "en" ? "eng" : language);
  }
  form.append("file", new Blob([audioBytes], { type: rawContentType }), filename);

  // Reserve atomically before sending audio. A conditional UPSERT serializes
  // competing requests for the same user and month in D1.
  const nowIso = new Date(currentMs).toISOString();
  const reservation = await db.prepare(
    `INSERT INTO imba_direct_transcription_usage (user_id, month_key, request_count, updated_at)
     VALUES (?, ?, 1, ?)
     ON CONFLICT(user_id, month_key) DO UPDATE SET
       request_count = request_count + 1, updated_at = excluded.updated_at
     WHERE request_count < ?
     RETURNING request_count`,
  ).bind(userId, month, nowIso, cap).first();
  if (!reservation) {
    const row = await db.prepare(
      "SELECT request_count FROM imba_direct_transcription_usage WHERE user_id=? AND month_key=?",
    ).bind(userId, month).first();
    return fail("beta_monthly_quota_exceeded", 429, { limit: cap, used: Number(row?.request_count ?? cap), month });
  }
  const used = Number(reservation.request_count);
  const releaseReservation = () => db.prepare(
    `UPDATE imba_direct_transcription_usage SET request_count=request_count-1, updated_at=?
     WHERE user_id=? AND month_key=? AND request_count>0`,
  ).bind(new Date(now()).toISOString(), userId, month).run();

  let providerRes;
  try {
    providerRes = await fetchImpl("https://api.elevenlabs.io/v1/speech-to-text", {
      method: "POST",
      headers: { "xi-api-key": String(env.ACCOUNT_ELEVENLABS_KEY).trim() },
      body: form,
      signal: AbortSignal.timeout(120_000),
    });
  } catch {
    return fail("provider_unavailable", 502);
  }

  if (providerRes.status === 429) {
    await releaseReservation();
    return fail("provider_busy", 429);
  }
  if ([401, 402, 403].includes(providerRes.status)) {
    await releaseReservation();
    return fail("provider_credentials", 503);
  }
  if (!providerRes.ok) {
    // These responses definitively reject the submitted request. Timeouts,
    // network failures, 5xx and invalid success bodies are ambiguous: the
    // provider may have processed (and billed) the audio, so retain the slot.
    if ([400, 404, 413, 415, 422].includes(providerRes.status)) await releaseReservation();
    return fail("provider_failed", 502);
  }

  const providerJson = await providerRes.json().catch(() => null);
  if (!providerJson || typeof providerJson !== "object") {
    return fail("provider_invalid_response", 502);
  }

  const { plainText, segments } = normalizeElevenLabsSegments(providerJson);
  return accountJSON(
    {
      provider: "elevenlabs",
      model: "scribe_v2",
      transcriptionId: providerJson.transcription_id ?? null,
      languageCode: providerJson.language_code ?? null,
      text: plainText,
      segments,
      quota: { used, limit: cap, month },
    },
    200,
  );
}
