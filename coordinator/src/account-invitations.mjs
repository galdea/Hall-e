// ADR 0013 "First release (consolidated)", server items 2–5: what an owner can do with invitations
// already sent (list, revoke, resend), what an invited person sees once signed in (their pending
// invitations), the public page an invitation link opens, the name a person chose to be shown by,
// and the purge. Nothing here sends email, admits anyone to the service, or joins anyone to a
// project: joining is always acceptInvitation, called by a signed-in person from the app.

import { accountProofTag, consumeRateLimit } from "./account-auth.mjs";
import { publicOrigin, sharedProjectsEnabled } from "./account-features.mjs";
import { ensureImbaSchema, parseExplicitItemIds, resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";
import { hashToken, invitationLifetimeMs, newInvitationToken } from "./imba-memberships.mjs";

export const INVITATION_PREFIX = "/i/";
const DAY = 24 * 60 * 60 * 1000;
export const INVITATION_PURGE_AFTER_MS = 30 * DAY;
const PUBLIC_REQUESTS = 30;
const DEFAULT_DOWNLOAD_URL = "https://github.com/galdea/Hall-e/releases/latest";
// Two UUIDs joined by a hyphen, as newInvitationToken mints them.
const tokenShape = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

// ---------------------------------------------------------------------------------------------
// Display name
// ---------------------------------------------------------------------------------------------

export const DISPLAY_NAME_MAX = 60;
// Control characters, every format character (bidirectional overrides and isolates, zero-width
// space and joiners, the byte-order mark, soft hyphen), line and paragraph separators, and lone
// surrogates. A name is one visible line of text and nothing that can reorder or hide what follows.
const UNSAFE_NAME_CHARACTERS = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Cs}]/u;

// Returns the name to store, or null when it must be refused. The checks for addresses and links
// run on a compatibility-folded copy, so a fullwidth "＠" or "ｈｔｔｐ" is caught like the plain one.
export function validDisplayName(value) {
  if (typeof value !== "string") return null;
  // Tested before trimming: trim() itself removes a leading byte-order mark or a trailing line
  // separator, which would let them through as if they had never been sent.
  if (UNSAFE_NAME_CHARACTERS.test(value)) return null;
  const name = value.normalize("NFC").trim();
  const length = [...name].length;
  if (length < 1 || length > DISPLAY_NAME_MAX) return null;
  const folded = name.normalize("NFKC").toLowerCase();
  if (folded.includes("@") || folded.includes("http") || folded.includes("www.")) return null;
  return name;
}

export async function displayNameOf(db, userId) {
  await ensureImbaSchema(db);
  const row = await db.prepare("SELECT display_name FROM account_display_names WHERE user_id=?").bind(userId).first();
  return row?.display_name ?? null;
}

export async function setDisplayName(db, userId, value, nowMs = Date.now()) {
  const name = validDisplayName(value);
  if (!name) return { ok: false, error: "invalid_display_name" };
  await ensureImbaSchema(db);
  await db.prepare(`
    INSERT INTO account_display_names (user_id, display_name, updated_at) VALUES (?, ?, ?)
    ON CONFLICT(user_id) DO UPDATE SET display_name=excluded.display_name, updated_at=excluded.updated_at
  `).bind(userId, name, nowMs).run();
  return { ok: true, displayName: name };
}

export async function clearDisplayName(db, userId) {
  await ensureImbaSchema(db);
  await db.prepare("DELETE FROM account_display_names WHERE user_id=?").bind(userId).run();
  return { ok: true, displayName: null };
}

// Who an invitation is shown as coming from: always an address, and the chosen name when there is
// one. An account can hold several addresses and none is marked as the main one, so the choice is
// made stable by order rather than left to the database.
async function inviterOf(db, userId) {
  const email = await db.prepare("SELECT email FROM account_emails WHERE user_id=? ORDER BY email LIMIT 1")
    .bind(userId).first("email");
  if (!email) return null;
  const name = await db.prepare("SELECT display_name FROM account_display_names WHERE user_id=?")
    .bind(userId).first("display_name");
  return { email, name: name ?? null };
}

// ---------------------------------------------------------------------------------------------
// Owner side: list, revoke, resend
// ---------------------------------------------------------------------------------------------

function statusOf(row, nowMs) {
  if (row.consumed_at != null) return "consumed";
  if (row.revoked_at != null) return "revoked";
  if (nowMs > row.expires_at) return "expired";
  return "live";
}

const denied = authz => ({ ok: false, error: authz.reason || "project_not_found", status: authz.status });

// Every statement below is scoped by the owner the policy point resolved and by the project in the
// path, never by invitation id alone: an id from another project is simply not found.
export async function listProjectInvitations(db, actorUserId, { ownerUserId = null, projectId, nowMs = Date.now() }) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, { ownerUserId, projectId, capability: "admin" });
  if (!authz.allowed) return denied(authz);
  const { results } = await db.prepare(`
    SELECT id, target_email, role, historical_scope, requires_approval, expires_at,
           consumed_at, revoked_at, created_at
    FROM imba_project_invitations
    WHERE user_id=? AND project_id=?
    ORDER BY created_at DESC, id
    LIMIT 200
  `).bind(authz.ownerUserId, projectId).all();
  return {
    ok: true,
    projectId,
    ownerUserId: authz.ownerUserId,
    invitations: (results ?? []).map(row => ({
      invitationId: row.id,
      targetEmail: row.target_email,
      role: row.role,
      historicalScope: row.historical_scope,
      requiresApproval: row.requires_approval === 1,
      status: statusOf(row, nowMs),
      createdAt: row.created_at,
      expiresAt: row.expires_at,
      consumedAt: row.consumed_at ?? null,
      revokedAt: row.revoked_at ?? null,
    })),
  };
}

async function terminalReason(db, ownerUserId, projectId, invitationId) {
  const row = await db.prepare(
    "SELECT consumed_at, revoked_at FROM imba_project_invitations WHERE user_id=? AND project_id=? AND id=?"
  ).bind(ownerUserId, projectId, invitationId).first();
  if (!row) return { ok: false, error: "invitation_not_found", status: 404 };
  if (row.consumed_at != null) return { ok: false, error: "invitation_already_consumed", status: 409 };
  return { ok: false, error: "invitation_revoked", status: 409 };
}

export async function revokeInvitation(db, actorUserId, { ownerUserId = null, projectId, invitationId, nowMs = Date.now() }) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, { ownerUserId, projectId, capability: "admin" });
  if (!authz.allowed) return denied(authz);
  // Revoking twice is the same answer as revoking once. An invitation someone already used is a
  // membership now, and removing that person is a different, deliberate action.
  const row = await db.prepare(`
    UPDATE imba_project_invitations SET revoked_at=COALESCE(revoked_at, ?)
    WHERE user_id=? AND project_id=? AND id=? AND consumed_at IS NULL
    RETURNING id, revoked_at
  `).bind(nowMs, authz.ownerUserId, projectId, String(invitationId)).first();
  if (!row) return terminalReason(db, authz.ownerUserId, projectId, String(invitationId));
  return { ok: true, projectId, ownerUserId: authz.ownerUserId, invitationId: row.id, status: "revoked", revokedAt: row.revoked_at };
}

// A new link for the same invitation. Only the hash of a token is stored, so the old one cannot be
// sent again: it is replaced, and the link already out there stops working at the same instant.
export async function resendInvitation(db, actorUserId, { ownerUserId = null, projectId, invitationId, nowMs = Date.now() }) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, { ownerUserId, projectId, capability: "admin" });
  if (!authz.allowed) return denied(authz);
  // Re-issuing a grant is granting it: the same rule createInvitation applies to a co-admin.
  if (authz.role !== "owner" && authz.historicalScope !== "full_project") {
    return { ok: false, error: "insufficient_scope", status: 403 };
  }
  const id = String(invitationId);
  const owner = authz.ownerUserId;
  const rawToken = newInvitationToken();
  const expiresAt = nowMs + invitationLifetimeMs();
  const [, rotated] = await db.batch([
    // A database from before "one live invitation per address" may hold a second open row for this
    // address. It is closed here, and only if the row being resent is itself still open.
    db.prepare(`
      UPDATE imba_project_invitations SET revoked_at=?
      WHERE user_id=? AND project_id=? AND id<>? AND consumed_at IS NULL AND revoked_at IS NULL
        AND target_email=(SELECT target_email FROM imba_project_invitations
                          WHERE user_id=? AND project_id=? AND id=? AND consumed_at IS NULL AND revoked_at IS NULL)
    `).bind(nowMs, owner, projectId, id, owner, projectId, id),
    db.prepare(`
      UPDATE imba_project_invitations SET token_hash=?, expires_at=?, invited_by_user_id=?
      WHERE user_id=? AND project_id=? AND id=? AND consumed_at IS NULL AND revoked_at IS NULL
      RETURNING id, target_email, role, historical_scope, history_cutoff_at, explicit_item_ids_json, requires_approval
    `).bind(hashToken(rawToken), expiresAt, actorUserId, owner, projectId, id),
  ]);
  const row = rotated?.results?.[0];
  if (!row) return terminalReason(db, owner, projectId, id);
  return {
    ok: true,
    invitationId: row.id,
    token: rawToken,
    ownerUserId: owner,
    projectId,
    targetEmail: row.target_email,
    role: row.role,
    historicalScope: row.historical_scope,
    historyCutoffAt: row.history_cutoff_at ?? null,
    explicitItemIds: parseExplicitItemIds(row.explicit_item_ids_json),
    requiresApproval: row.requires_approval === 1,
    expiresAt,
  };
}

// ---------------------------------------------------------------------------------------------
// Invitee side: pending invitations of the signed-in person
// ---------------------------------------------------------------------------------------------

const PROJECT_NAME = "COALESCE(NULLIF(p.name, ''), NULLIF(s.name, ''), '')";
const PROJECT_JOINS = `
  LEFT JOIN account_projects p ON p.user_id=i.user_id AND p.id=i.project_id
  LEFT JOIN imba_shared_projects s ON s.project_id=i.project_id`;

// Live invitations addressed to an address this account has verified. Reading this list joins
// nobody to anything; it only tells the app which "Unirme" cards to show.
export async function pendingInvitationsFor(db, userId, { nowMs = Date.now() } = {}) {
  await ensureImbaSchema(db);
  const { results } = await db.prepare(`
    SELECT i.id, i.user_id, i.project_id, i.target_email, i.role, i.requires_approval,
           i.expires_at, i.created_at, i.invited_by_user_id, ${PROJECT_NAME} AS project_name
    FROM imba_project_invitations i ${PROJECT_JOINS}
    WHERE i.target_email IN (SELECT email FROM account_emails WHERE user_id=?)
      AND i.consumed_at IS NULL AND i.revoked_at IS NULL AND i.expires_at >= ?
      AND i.user_id <> ?
      AND NOT EXISTS (SELECT 1 FROM imba_project_memberships m
                      WHERE m.user_id=i.user_id AND m.project_id=i.project_id
                        AND m.member_user_id=? AND m.status='active')
    ORDER BY i.created_at DESC, i.id
    LIMIT 50
  `).bind(userId, nowMs, userId, userId).all();
  const invitations = [];
  for (const row of results ?? []) {
    const inviter = await inviterOf(db, row.invited_by_user_id ?? row.user_id) ?? await inviterOf(db, row.user_id);
    invitations.push({
      invitationId: row.id,
      projectId: row.project_id,
      projectName: row.project_name,
      ownerUserId: row.user_id,
      inviterEmail: inviter?.email ?? null,
      inviterName: inviter?.name ?? null,
      targetEmail: row.target_email,
      role: row.role,
      requiresApproval: row.requires_approval === 1,
      createdAt: row.created_at,
      expiresAt: row.expires_at,
    });
  }
  return { ok: true, invitations };
}

// ---------------------------------------------------------------------------------------------
// Purge
// ---------------------------------------------------------------------------------------------

// Rows that can no longer be used keep an invited person's address, so they go 30 days after they
// were used, revoked or ran out. A bounded slice per run, like the other scheduled purges.
export async function purgeInvitations(db, nowMs = Date.now()) {
  if (!db) return;
  const cutoff = nowMs - INVITATION_PURGE_AFTER_MS;
  await db.prepare(`
    DELETE FROM imba_project_invitations WHERE rowid IN (
      SELECT rowid FROM imba_project_invitations
      WHERE consumed_at<=? OR revoked_at<=? OR expires_at<=? LIMIT 200)
  `).bind(cutoff, cutoff, cutoff).run();
}

// ---------------------------------------------------------------------------------------------
// The link
// ---------------------------------------------------------------------------------------------

// Where invitation links point. Its own setting so the link can move to a final domain without
// moving the service; without one it is the service's own public address.
export function invitationOrigin(env) {
  if (URL.canParse(env?.ACCOUNT_INVITE_ORIGIN)) {
    const origin = new URL(env.ACCOUNT_INVITE_ORIGIN);
    if (origin.protocol === "https:" && origin.origin === env.ACCOUNT_INVITE_ORIGIN) return origin.origin;
  }
  return publicOrigin(env ?? {});
}

export function invitationUrl(env, token) {
  const origin = invitationOrigin(env);
  return origin ? `${origin}${INVITATION_PREFIX}${token}` : null;
}

function downloadUrl(env) {
  const configured = env?.ACCOUNT_INVITE_DOWNLOAD_URL;
  return URL.canParse(configured) && new URL(configured).protocol === "https:" ? new URL(configured).href : DEFAULT_DOWNLOAD_URL;
}

function escapeHTML(value) {
  return String(value).replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;").replaceAll("'", "&#39;");
}

// User-authored text on a public page: one line, nothing invisible or direction-changing, and no
// longer than a heading can carry. Escaping is separate and always applied on top.
function oneLine(value, max = 120) {
  const clean = String(value ?? "").replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Cs}]/gu, " ").replace(/\s+/gu, " ").trim();
  return [...clean].slice(0, max).join("");
}

// `a••@estudio.cl`: enough for the invited person to recognise their own address, not enough for
// someone who was forwarded the link to learn it.
export function maskEmail(email) {
  const text = String(email ?? "");
  const at = text.lastIndexOf("@");
  if (at < 0) return "••";
  const local = [...text.slice(0, at)];
  return (local.length > 1 ? local[0] : "") + "••" + text.slice(at);
}

const STYLE = "body{margin:0;background:#faf9f7;color:#1c1b19;font:16px/1.6 -apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif}" +
  "main{max-width:30rem;margin:0 auto;padding:3rem 1.25rem 4rem}" +
  "p.quien{margin:0;color:#5b584f}p.quien strong{color:#1c1b19}p.quien small{font-size:.85rem}" +
  "h1{font-size:1.9rem;line-height:1.2;margin:.25rem 0 1rem;overflow-wrap:anywhere}" +
  "p{margin:0 0 1rem}nav{display:flex;gap:.75rem;flex-wrap:wrap;margin:1.5rem 0}" +
  "a.boton{padding:.6rem 1.1rem;border-radius:.5rem;border:1px solid #c9c4b8;background:#fff;color:inherit;text-decoration:none}" +
  "a.principal{background:#1c1b19;color:#fff;border-color:#1c1b19}" +
  "footer{margin-top:2.5rem;color:#5b584f;font-size:.85rem}";

const PAGE_HEADERS = {
  "Content-Type": "text/html; charset=utf-8",
  "Cache-Control": "private, no-store",
  // No script-src: the page has no script and the browser must refuse any that appears.
  "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "Referrer-Policy": "no-referrer",
  "X-Robots-Tag": "noindex, nofollow",
  "X-Content-Type-Options": "nosniff",
};

const page = (title, body) => `<!DOCTYPE html>
<html lang="es"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<meta name="referrer" content="no-referrer">
<title>${title}</title>
<style>${STYLE}</style></head>
<body><main>
${body}
</main></body></html>
`;

// One constant for every link that cannot be used: never issued, mistyped, expired, revoked,
// replaced, already used, or pointing at a project that is gone. Whoever holds such a link cannot
// tell which, because the bytes, the status and the headers are the same.
const DEAD_PAGE = page("Invitación · Hall-e", `<h1>Esta invitación ya no sirve</h1>
<p>Puede haber vencido, haberse usado ya o haber sido reemplazada por una más nueva.</p>
<p>Pídele a quien te invitó que te envíe otra.</p>
<footer>Hall-e</footer>`);

const deadPage = headOnly => new Response(headOnly ? null : DEAD_PAGE, { status: 404, headers: PAGE_HEADERS });
const plain = (text, status, extra = {}) => new Response(text, { status, headers: {
  "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "private, no-store",
  "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'", "X-Robots-Tag": "noindex, nofollow", ...extra,
} });

function livePage(env, token, { inviter, projectName, targetEmail }) {
  const project = escapeHTML(oneLine(projectName));
  const address = escapeHTML(oneLine(inviter.email, 254));
  const name = inviter.name ? escapeHTML(oneLine(inviter.name, DISPLAY_NAME_MAX)) : "";
  // The address is always there, so a chosen name can never pass for someone else.
  const who = name ? `<strong>${name}</strong> <small>(${address})</small>` : `<strong>${address}</strong>`;
  const open = escapeHTML("halle://invite?t=" + encodeURIComponent(token));
  return page(`Invitación a ${project} · Hall-e`, `<p class="quien">${who} te invitó a</p>
<h1>${project}</h1>
<p>La invitación es para <strong>${escapeHTML(maskEmail(targetEmail))}</strong>. Abre la app, entra con ese correo y presiona «Unirme».</p>
<nav><a class="boton principal" href="${open}">Abrir la app</a><a class="boton" href="${escapeHTML(downloadUrl(env))}" rel="noopener noreferrer">Descargar Hall-e</a></nav>
<p>Si todavía no tienes la app, descárgala y entra con ese mismo correo: la invitación te estará esperando.</p>
<footer>Nadie entra a un proyecto sin presionar «Unirme» dentro de la app. Si no esperabas esta invitación, puedes ignorarla.</footer>`);
}

// The second unauthenticated surface of the service, modelled on `/s/*`. The token in the path
// grants nothing: joining needs a session that holds the invited address. The token is never logged.
export async function publicInvitationRoute(request, env, pathname) {
  if (!sharedProjectsEnabled(env) || env?.IMBA_SHARED_PROJECTS_ENABLED === "off") return plain("No encontrado", 404);
  if (request.method !== "GET" && request.method !== "HEAD") {
    return new Response(null, { status: 405, headers: { "Cache-Control": "private, no-store" } });
  }
  const headOnly = request.method === "HEAD";
  const token = pathname.slice(INVITATION_PREFIX.length);
  if (!tokenShape.test(token)) return deadPage(headOnly);
  const db = env.ACCOUNT_DB;
  const address = request.headers.get("CF-Connecting-IP") || "local";
  if (!await consumeRateLimit(db, await accountProofTag(env, `invite-read:${address}`), PUBLIC_REQUESTS)) {
    return plain("Demasiadas peticiones", 429, { "Retry-After": "60" });
  }
  await ensureImbaSchema(db);
  const row = await db.prepare(`
    SELECT i.user_id, i.target_email, i.invited_by_user_id, ${PROJECT_NAME} AS project_name
    FROM imba_project_invitations i ${PROJECT_JOINS}
    WHERE i.token_hash=? AND i.consumed_at IS NULL AND i.revoked_at IS NULL AND i.expires_at >= ?
  `).bind(hashToken(token), Date.now()).first();
  if (!row || !oneLine(row.project_name)) return deadPage(headOnly);
  const inviter = await inviterOf(db, row.invited_by_user_id ?? row.user_id) ?? await inviterOf(db, row.user_id);
  if (!inviter) return deadPage(headOnly);
  const html = livePage(env, token, { inviter, projectName: row.project_name, targetEmail: row.target_email });
  return new Response(headOnly ? null : html, { headers: PAGE_HEADERS });
}
