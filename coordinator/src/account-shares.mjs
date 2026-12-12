import {accountProofTag, consumeRateLimit} from "./account-auth.mjs";
import {publicOrigin, shareLinksEnabled} from "./account-features.mjs";
import {accountJSON, isAccountId} from "./account-meetings.mjs";
import {transcriptTextOf} from "./account-transcript.mjs";

// ADR 0012 revision 3, slice S6a. A share link is a capability: whoever holds the token reads one
// transcript, until the owner revokes it or it expires. Only the token's SHA-256 is stored, the
// token itself is returned once and never written to a log, and every log line here carries the
// share id instead (ADR 0012 revision 2 item 7).
export const SHARE_PREFIX = "/s/";
const DAY = 24 * 60 * 60 * 1000;
const DEFAULT_DAYS = 30, MAX_DAYS = 365;
const PUBLIC_REQUESTS = 30;

const fail = (error, status) => accountJSON({error}, status);
const base64url = bytes => btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
const encoder = new TextEncoder();
const sha256 = value => crypto.subtle.digest("SHA-256", encoder.encode(value));
const digestOf = async value => base64url(new Uint8Array(await sha256(value)));
const tokenShape = /^[\w-]{43}$/;

// The page's only script. A constant, because the Content-Security-Policy hash below is computed
// from exactly these bytes: an edit that forgets the hash would be refused by the browser, not
// silently widened. It reads textContent, never innerHTML, so the transcript stays data.
const COPY_SCRIPT = "document.getElementById('copiar').addEventListener('click',function(){" +
  "var boton=this,texto=document.getElementById('transcripcion').textContent;" +
  "navigator.clipboard.writeText(texto).then(function(){boton.textContent='Copiado';},function(){boton.textContent='No se pudo copiar';});});";
let scriptHash = null;
async function copyScriptHash() {
  scriptHash ??= "sha256-" + btoa(String.fromCharCode(...new Uint8Array(await sha256(COPY_SCRIPT))));
  return scriptHash;
}

const STYLE = "body{margin:0;background:#faf9f7;color:#1c1b19;font:16px/1.6 -apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif}" +
  "main{max-width:44rem;margin:0 auto;padding:2rem 1.25rem 4rem}h1{font-size:1.6rem;line-height:1.25;margin:0 0 .5rem}" +
  "p.fecha{margin:0 0 1.5rem;color:#5b584f}nav{display:flex;gap:.75rem;flex-wrap:wrap;margin:0 0 1.5rem}" +
  "button,a.descargar{font:inherit;padding:.55rem 1rem;border-radius:.5rem;border:1px solid #c9c4b8;background:#fff;color:inherit;text-decoration:none;cursor:pointer}" +
  "button{background:#1c1b19;color:#fff;border-color:#1c1b19}" +
  "pre{white-space:pre-wrap;word-wrap:break-word;font:inherit;margin:0}" +
  "footer{margin-top:3rem;color:#5b584f;font-size:.85rem}";

function escapeHTML(value) {
  return String(value).replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;").replaceAll("'", "&#39;");
}

// A title reaches a Markdown heading and an HTML element verbatim, like the Mac formatter's
// `inline`: newlines would split the document in two, so they become spaces, and nothing else is
// rewritten because the user wrote it and it is their meeting.
function inline(value) {
  return String(value ?? "").replace(/[\u0000-\u001f\u007f]/gu, " ").replace(/\s+/gu, " ").trim();
}

// An IANA zone the creating client sent. Rejected rather than guessed: the service has no clock of
// the user's own, and a zone it cannot resolve would silently date the meeting somewhere else.
export function validTimeZone(value) {
  if (typeof value !== "string" || !/^[A-Za-z][A-Za-z0-9+_-]*(?:\/[A-Za-z0-9+_-]+){0,2}$/.test(value) || value.length > 64) return null;
  try {
    return new Intl.DateTimeFormat("es-ES", {timeZone: value}).resolvedOptions().timeZone ? value : null;
  } catch {
    return null;
  }
}

function dateLabel(startAt, zone) {
  const time = Date.parse(startAt);
  if (!Number.isFinite(time)) return null;
  const options = {dateStyle: "long", timeStyle: "short", timeZone: zone ?? "UTC"};
  let rendered;
  try {
    rendered = new Intl.DateTimeFormat("es-ES", options).format(new Date(time));
  } catch {
    rendered = new Date(time).toISOString().replace("T", " ").slice(0, 16);
    return rendered + " (UTC)";
  }
  // Without a zone the reader has no way to know whose afternoon this was, so say so.
  return zone ? rendered : rendered + " (UTC)";
}

// The shape the Mac's TranscriptShareFormatter produces for a transcript that only ever arrives as
// text (its `body` branch): heading, the facts line, then the transcript under its own heading.
// The service renders no duration and no participants because it holds neither.
export function shareMarkdown({title, startAt, timeZone}, text) {
  const blocks = ["# " + (inline(title) || "Reunión")];
  const date = dateLabel(startAt, timeZone);
  if (date) blocks.push("**Fecha:** " + date);
  blocks.push("## Transcripción\n\n" + text.trim());
  return blocks.join("\n\n") + "\n";
}

// `YYYY-MM-DD Título.md`, by integer arithmetic so no locale can put a slash in a file name.
function fileName(title, startAt) {
  const clean = inline(title).replace(/[\\/:*?"<>|]/gu, "-").slice(0, 80).trim() || "Transcripción";
  const time = Date.parse(startAt);
  const stamp = Number.isFinite(time) ? new Date(time).toISOString().slice(0, 10) + " " : "";
  return stamp + clean + ".md";
}

// RFC 6266: a plain ASCII fallback for old agents and the real name as UTF-8 for the rest.
function contentDisposition(name) {
  const ascii = name.replace(/[^\x20-\x7e]/gu, "_").replaceAll('"', "'").replaceAll("\\", "-");
  return `attachment; filename="${ascii}"; filename*=UTF-8''${encodeURIComponent(name)}`;
}

async function bodyOf(request) {
  const reader = request.body?.getReader();
  if (!reader) return {};
  const parts = [];
  let size = 0;
  try {
    for (;;) {
      const {done, value} = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > 1024) {
        await reader.cancel();
        return null;
      }
      parts.push(value);
    }
  } finally { reader.releaseLock(); }
  if (!size) return {};
  try {
    const value = JSON.parse(new TextDecoder("utf-8", {fatal: true}).decode(await new Blob(parts).arrayBuffer()));
    return value && typeof value === "object" && !Array.isArray(value) ? value : null;
  } catch { return null; }
}

const serialize = row => ({shareId: row.share_id, createdAt: row.created_at,
  expiresAt: row.expires_at, revokedAt: row.revoked_at ?? null, timeZone: row.time_zone ?? null});

async function createShare(request, env, [owner, meetingId, recordingId]) {
  const body = await bodyOf(request);
  if (body === null) return fail("invalid_request", 400);
  const days = body.expiresInDays === undefined ? DEFAULT_DAYS : body.expiresInDays;
  if (!Number.isSafeInteger(days) || days < 1 || days > MAX_DAYS) return fail("invalid_request", 400);
  const timeZone = body.timeZone === undefined || body.timeZone === null ? null : validTimeZone(body.timeZone);
  if (body.timeZone !== undefined && body.timeZone !== null && !timeZone) return fail("invalid_request", 400);
  const db = env.ACCOUNT_DB;
  const now = Date.now();
  if (!await consumeRateLimit(db, await accountProofTag(env, `share-create:${owner}`), PUBLIC_REQUESTS, now)) {
    return fail("rate_limited", 429);
  }
  // A link must point at something the owner can actually read now, so a mistyped recording id or
  // another account's id never becomes a live URL. The text itself is discarded here.
  const meeting = await db.prepare("SELECT title, start_at FROM account_meetings WHERE user_id=? AND id=? AND deleted=0")
    .bind(owner, meetingId).first();
  if (!meeting) return fail("not_found", 404);
  if (await transcriptTextOf(env, [owner, meetingId, recordingId]) === null) return fail("not_found", 404);
  const token = base64url(crypto.getRandomValues(new Uint8Array(32)));
  const shareId = crypto.randomUUID();
  const expiresAt = now + days * DAY;
  await db.prepare(`INSERT INTO account_transcript_shares
    (share_id,token_digest,user_id,meeting_id,recording_id,created_at,expires_at,revoked_at,time_zone)
    VALUES (?,?,?,?,?,?,?,NULL,?)`)
    .bind(shareId, await digestOf(token), owner, meetingId, recordingId, now, expiresAt, timeZone).run();
  console.log("account_share_created", shareId);
  return accountJSON({shareId, url: `${publicOrigin(env)}${SHARE_PREFIX}${token}`, expiresAt, timeZone});
}

// Owner-only routes under an already authenticated meeting recording.
export async function shareRoutes(request, env, ids, shareId) {
  if (!shareLinksEnabled(env)) return fail("not_found", 404);
  const [owner, meetingId, recordingId] = ids;
  const db = env.ACCOUNT_DB;
  if (shareId === undefined) {
    if (request.method === "POST") return createShare(request, env, ids);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const {results} = await db.prepare(`SELECT share_id,created_at,expires_at,revoked_at,time_zone
      FROM account_transcript_shares WHERE user_id=? AND meeting_id=? AND recording_id=?
      ORDER BY created_at, share_id`).bind(owner, meetingId, recordingId).all();
    return accountJSON({shares: results.map(serialize)});
  }
  if (request.method !== "DELETE") return fail("method_not_allowed", 405);
  if (!isAccountId(shareId)) return fail("not_found", 404);
  // Revoking twice is the same answer as revoking once: the link is dead either way.
  const row = await db.prepare(`UPDATE account_transcript_shares SET revoked_at=COALESCE(revoked_at,?)
    WHERE share_id=? AND user_id=? AND meeting_id=? AND recording_id=? RETURNING share_id`)
    .bind(Date.now(), shareId.toLowerCase(), owner, meetingId, recordingId).first();
  if (!row) return fail("not_found", 404);
  return new Response(null, {status: 204, headers: {"Cache-Control": "private, no-store"}});
}

const notFound = () => new Response("No encontrado", {status: 404, headers: {
  "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "private, no-store",
  "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'", "X-Robots-Tag": "noindex, nofollow",
}});

async function sharePage(token, meeting, markdown, headOnly = false) {
  const title = escapeHTML(inline(meeting.title) || "Reunión");
  const date = dateLabel(meeting.startAt, meeting.timeZone);
  const html = `<!DOCTYPE html>
<html lang="es"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<title>${title}</title>
<style>${STYLE}</style></head>
<body><main>
<h1>${title}</h1>
${date ? `<p class="fecha">${escapeHTML(date)}</p>` : ""}
<nav><button type="button" id="copiar">Copiar</button><a class="descargar" href="${escapeHTML(token)}.md" download>Descargar .md</a></nav>
<pre id="transcripcion">${escapeHTML(markdown)}</pre>
<footer>Enlace compartido desde Imba-Context. Solo lectura.</footer>
</main>
<script>${COPY_SCRIPT}</script>
</body></html>
`;
  return new Response(headOnly ? null : html, {headers: {
    "Content-Type": "text/html; charset=utf-8",
    "Cache-Control": "private, no-store",
    "Content-Security-Policy": `default-src 'none'; script-src '${await copyScriptHash()}'; style-src 'unsafe-inline'; frame-ancestors 'none'`,
    "X-Robots-Tag": "noindex, nofollow",
    "X-Content-Type-Options": "nosniff",
  }});
}

// The public surface. Everything that is not a live link answers the same 404, so a holder of a
// revoked, expired or invented token cannot tell which of those it is.
export async function publicShareRoute(request, env, pathname) {
  if (!shareLinksEnabled(env)) return notFound();
  if (request.method !== "GET" && request.method !== "HEAD") {
    return new Response(null, {status: 405, headers: {"Cache-Control": "private, no-store"}});
  }
  let token = pathname.slice(SHARE_PREFIX.length);
  const wantsMarkdown = token.endsWith(".md");
  if (wantsMarkdown) token = token.slice(0, -3);
  if (!tokenShape.test(token)) return notFound();
  const db = env.ACCOUNT_DB;
  const address = request.headers.get("CF-Connecting-IP") || "local";
  if (!await consumeRateLimit(db, await accountProofTag(env, `share-read:${address}`), PUBLIC_REQUESTS)) {
    return new Response("Demasiadas peticiones", {status: 429, headers: {
      "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "private, no-store", "Retry-After": "60",
    }});
  }
  const row = await db.prepare(`SELECT s.share_id,s.user_id,s.meeting_id,s.recording_id,s.time_zone,m.title,m.start_at
    FROM account_transcript_shares s
    JOIN account_meetings m ON m.user_id=s.user_id AND m.id=s.meeting_id AND m.deleted=0
    WHERE s.token_digest=? AND s.revoked_at IS NULL AND s.expires_at>?`)
    .bind(await digestOf(token), Date.now()).first();
  if (!row) return notFound();
  const text = await transcriptTextOf(env, [row.user_id, row.meeting_id, row.recording_id]);
  if (text === null) return notFound();
  const headOnly = request.method === "HEAD";
  const meeting = {title: row.title, startAt: row.start_at, timeZone: row.time_zone};
  const markdown = shareMarkdown(meeting, text);
  if (!wantsMarkdown) return sharePage(token, meeting, markdown, headOnly);
  return new Response(headOnly ? null : markdown, {headers: {
    "Content-Type": "text/markdown; charset=utf-8",
    "Content-Disposition": contentDisposition(fileName(row.title, row.start_at)),
    "Cache-Control": "private, no-store",
    "X-Robots-Tag": "noindex, nofollow",
    "X-Content-Type-Options": "nosniff",
  }});
}

/**
 * Revokes all active `/s/<token>` transcript shares created by `departingUserId`
 * for meetings associated with a shared project's publications.
 * Returns the revoked `share_id`s (`revokedShareTokens`).
 */
export async function revokeSharesForOffboardedMember(db, {
  departingUserId,
  meetingIds = [],
  nowMs = Date.now(),
}) {
  const normalized = [...new Set(
    (Array.isArray(meetingIds) ? meetingIds : [])
      .map(id => String(id ?? "").trim().toLowerCase())
      .filter(Boolean)
  )];
  if (!departingUserId || normalized.length === 0) return [];

  const placeholders = normalized.map(() => "?").join(", ");
  const { results: liveRows } = await db.prepare(`
    SELECT share_id
    FROM account_transcript_shares
    WHERE user_id = ? AND lower(meeting_id) IN (${placeholders}) AND revoked_at IS NULL
  `).bind(departingUserId, ...normalized).all();

  if (!liveRows || liveRows.length === 0) return [];

  await db.prepare(`
    UPDATE account_transcript_shares
    SET revoked_at = COALESCE(revoked_at, ?)
    WHERE user_id = ? AND lower(meeting_id) IN (${placeholders}) AND revoked_at IS NULL
  `).bind(nowMs, departingUserId, ...normalized).run();

  return liveRows.map(r => r.share_id);
}
