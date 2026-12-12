import { cacheGrantVersion } from "./imba-sync.mjs";
// ADR 0013 "First release (consolidated)", server items 2–5: what an owner can do with invitations
// already sent (list, revoke, resend), what an invited person sees once signed in (their pending
// invitations), the public page an invitation link opens, the name a person chose to be shown by,
// and the purge. Nothing here sends email, admits anyone to the service, or joins anyone to a
// project: joining is always acceptInvitation, called by a signed-in person from the app.

import { accountProofTag, consumeRateLimit } from "./account-auth.mjs";
import { publicOrigin, sharedProjectsEnabled } from "./account-features.mjs";
import { ensureImbaSchema, parseExplicitItemIds, resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";
import { hashToken, invitationLifetimeMs, newInvitationToken, inboxToken, inviteAuthoritySQL, grantAuthoritySQL } from "./imba-memberships.mjs";

export const INVITATION_PREFIX = "/i/";
const DAY = 24 * 60 * 60 * 1000;
export const INVITATION_PURGE_AFTER_MS = 30 * DAY;
const PUBLIC_REQUESTS = 30;
// Two UUIDs joined by a hyphen, as newInvitationToken mints them.
const tokenShape = /^(?:[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|[A-Za-z0-9_-]{43})$/;

// ---------------------------------------------------------------------------------------------
// Display name
// ---------------------------------------------------------------------------------------------

export const DISPLAY_NAME_MAX = 60;
// Control characters, every format character (bidirectional overrides and isolates, zero-width
// space, the byte-order mark, soft hyphen), line and paragraph separators, and lone surrogates.
// A name is one visible line of text and nothing that can reorder or hide what follows.
const UNSAFE_NAME_CHARACTERS = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Cs}]/u;
// The two joiners are format characters too, and some writing needs them: Persian and the Indic
// scripts between letters, and emoji built from several pictures. They are let through only there.
const LETTER_JOINER = /(?<=[\p{L}\p{M}])[\u200C\u200D](?=[\p{L}\p{M}])/gu;
const EMOJI_JOINER = /(?<=\p{Extended_Pictographic}[\uFE0F\p{Emoji_Modifier}]?)\u200D(?=\p{Extended_Pictographic})/gu;
// Letters and marks that draw nothing: Hangul fillers, the blank Braille pattern, the combining
// grapheme joiner and the Khmer inherent vowels.
const BLANK_CHARACTERS = /[\u115F\u1160\u3164\uFFA0\u2800\u034F\u17B4\u17B5]/u;

// Addresses and links, looked for on a compatibility-folded copy, so a fullwidth "＠" or "ｈｔｔｐ"
// is caught like the plain one. Shared by every user-authored name that reaches an invitation.
// Invisible characters are dropped first: one of them inside "www." must not hide it from this
// check and then be shown as a space or as nothing.
export function namesAddressOrLink(value) {
  const folded = String(value ?? "").replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Cs}]/gu, "").normalize("NFKC").toLowerCase();
  return folded.includes("@") || folded.includes("http") || folded.includes("www.");
}

// Returns the name to store, or null when it must be refused.
export function validDisplayName(value) {
  if (typeof value !== "string") return null;
  // Tested before trimming: trim() itself removes a leading byte-order mark or a trailing line
  // separator, which would let them through as if they had never been sent.
  if (UNSAFE_NAME_CHARACTERS.test(value.replace(LETTER_JOINER, "").replace(EMOJI_JOINER, ""))) return null;
  if (BLANK_CHARACTERS.test(value) || BLANK_CHARACTERS.test(value.normalize("NFKC"))) return null;
  const name = value.normalize("NFC").trim();
  const length = [...name].length;
  if (length < 1 || length > DISPLAY_NAME_MAX) return null;
  // Something a person can read: marks, symbols or pictures alone are not a name.
  if (!/[\p{L}\p{N}]/u.test(name)) return null;
  if (namesAddressOrLink(name)) return null;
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
// one. The address is the one recorded when the invitation was sent, while it still belongs to
// that person. Rows from before that was recorded, and people with several addresses who named
// none, fall back to a stable choice by order, since no address is marked as the main one.
async function inviterOf(db, userId, recordedEmail = null) {
  if (!userId) return null;
  let email = recordedEmail
    ? await db.prepare("SELECT email FROM account_emails WHERE user_id=? AND email=?").bind(userId, recordedEmail).first("email")
    : null;
  email ??= await db.prepare("SELECT email FROM account_emails WHERE user_id=? ORDER BY email LIMIT 1")
    .bind(userId).first("email");
  if (!email) return null;
  const name = await db.prepare("SELECT display_name FROM account_display_names WHERE user_id=?")
    .bind(userId).first("display_name");
  return { email, name: name ?? null };
}

// Whether an invited person will find meetings there: the project's owner turned its meeting
// sharing on (ADR 0012 revision 4). A guest reads none, which the texts that use this respect.
const sharesMeetings = async (db, ownerUserId, projectId) => Boolean(await db.prepare(
  `SELECT 1 AS yes FROM imba_project_auto_share WHERE user_id=? AND lower(project_id)=lower(?)
     AND auto_share_project_meetings=1 AND sharing_since IS NOT NULL`
).bind(ownerUserId, projectId).first());

const inviterOfRow = async (db, row) =>
  await inviterOf(db, row.invited_by_user_id, row.invited_by_email) ?? await inviterOf(db, row.user_id);

// An opaque position in a list. Anything that does not decode to the expected shape is refused
// rather than read as "from the start", so a client bug cannot silently loop over page one.
const encodeCursor = value => btoa(JSON.stringify(value)).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
function decodeCursor(cursor, shape) {
  if (cursor == null || cursor === "") return null;
  try {
    const value = JSON.parse(atob(String(cursor).replaceAll("-", "+").replaceAll("_", "/")));
    return Array.isArray(value) && value.length === shape.length && value.every((item, index) => typeof item === shape[index])
      ? value : undefined;
  } catch { return undefined; }
}
function pageSize(limit, fallback, max) {
  const asked = Number(limit);
  return limit == null || limit === "" || !Number.isInteger(asked) || asked < 1 ? fallback : Math.min(max, asked);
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
// Live invitations first, then the rest, newest first within each. Nothing is cut off silently:
// `nextCursor` is set whenever there is more, and passing it back continues from there. The clock
// the first page ordered by travels in the cursor, so an invitation expiring between two pages
// cannot move across the boundary and be skipped or repeated.
export async function listProjectInvitations(db, actorUserId, { ownerUserId = null, projectId, limit = null, cursor = null, nowMs = Date.now() }) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, { ownerUserId, projectId, capability: "admin" });
  if (!authz.allowed) return denied(authz);
  const after = decodeCursor(cursor, ["number", "number", "number", "string"]);
  if (after === undefined) return { ok: false, error: "invalid_cursor", status: 400 };
  const size = pageSize(limit, 100, 200);
  const clock = after ? after[0] : nowMs;
  const position = after ? "AND (rank > ? OR (rank = ? AND (created_at < ? OR (created_at = ? AND id > ?))))" : "";
  const { results } = await db.prepare(`
    SELECT * FROM (
      SELECT id, target_email, role, historical_scope, requires_approval, expires_at,
             consumed_at, revoked_at, created_at,
             CASE WHEN consumed_at IS NULL AND revoked_at IS NULL AND expires_at >= ? THEN 0 ELSE 1 END AS rank
      FROM imba_project_invitations
      WHERE user_id=? AND project_id=?
    ) WHERE 1=1 ${position}
    ORDER BY rank, created_at DESC, id
    LIMIT ?
  `).bind(clock, authz.ownerUserId, projectId,
    ...(after ? [after[1], after[1], after[2], after[2], after[3]] : []), size + 1).all();
  const rows = (results ?? []).slice(0, size);
  const last = rows.at(-1);
  return {
    ok: true,
    projectId,
    ownerUserId: authz.ownerUserId,
    invitations: rows.map(row => ({
      invitationId: row.id,
      targetEmail: row.target_email,
      role: row.role,
      historicalScope: row.historical_scope,
      requiresApproval: row.requires_approval === 1,
      status: statusOf(row, clock),
      createdAt: row.created_at,
      expiresAt: row.expires_at,
      consumedAt: row.consumed_at ?? null,
      revokedAt: row.revoked_at ?? null,
    })),
    nextCursor: (results ?? []).length > size ? encodeCursor([clock, last.rank, last.created_at, last.id]) : null,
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

// A new link for the same invitation. Who invited does not change: a co-admin pressing "Reenviar"
// is delivering the original invitation again, not making it their own.
// Only the hash of a token is stored, so the old one cannot be
// sent again: it is replaced, and the link already out there stops working at the same instant.
export async function resendInvitation(db, actorUserId, { inboxSecret, ownerUserId = null, projectId, invitationId, nowMs = Date.now(), pilotOnlyLive = false }) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, { ownerUserId, projectId, capability: "admin" });
  if (!authz.allowed) return denied(authz);
  // Re-issuing a grant is granting it: the same rule createInvitation applies to a co-admin.
  if (authz.role !== "owner" && authz.historicalScope !== "full_project") {
    return { ok: false, error: "insufficient_scope", status: 403 };
  }
  const id = String(invitationId);
  const owner = authz.ownerUserId;
  const current = await db.prepare(`SELECT target_email FROM imba_project_invitations i
    WHERE i.user_id=? AND i.project_id=? AND i.id=? AND ${inviteAuthoritySQL("i")}`)
    .bind(owner, projectId, id).first();
  if (!current) return terminalReason(db, owner, projectId, id);
  const rotation = newInvitationToken();
  const rawToken = inboxSecret ? inboxToken(inboxSecret, owner, id, current.target_email, rotation) : newInvitationToken();
  const expiresAt = nowMs + invitationLifetimeMs();
  const [rotated] = await db.batch([
    db.prepare(`
      UPDATE imba_project_invitations SET token_hash=?, expires_at=?, rotation_id=?, retry_key=NULL,
        issued_by_user_id=?, issuer_grant_id=(SELECT grant_id FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?),
        issuer_grant_revision=(SELECT revision FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?)
      WHERE user_id=? AND project_id=? AND id=? AND consumed_at IS NULL AND revoked_at IS NULL
        AND ${grantAuthoritySQL} AND ${inviteAuthoritySQL("imba_project_invitations")}
        ${pilotOnlyLive ? "AND expires_at > ?" : ""}
      RETURNING id, target_email, role, historical_scope, history_cutoff_at, explicit_item_ids_json, requires_approval
    `).bind(hashToken(rawToken), expiresAt, rotation, actorUserId, owner, projectId, actorUserId,
      owner, projectId, actorUserId, owner, projectId, id, projectId, owner, actorUserId, ...(pilotOnlyLive ? [nowMs] : [])),
    db.prepare(`UPDATE imba_project_invitations SET revoked_at=?
      WHERE user_id=? AND project_id=? AND id<>? AND consumed_at IS NULL AND revoked_at IS NULL
        AND target_email=(SELECT target_email FROM imba_project_invitations WHERE user_id=? AND project_id=? AND id=? AND token_hash=?)`)
      .bind(nowMs, owner, projectId, id, owner, projectId, id, hashToken(rawToken)),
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
export async function pendingInvitationsFor(db, userId, { limit = null, cursor = null, nowMs = Date.now() } = {}) {
  await ensureImbaSchema(db);
  const after = decodeCursor(cursor, ["number", "string"]);
  if (after === undefined) return { ok: false, error: "invalid_cursor", status: 400 };
  const size = pageSize(limit, 50, 100);
  const { results } = await db.prepare(`
    SELECT i.id, i.user_id, i.project_id, i.target_email, i.role, i.requires_approval,
           i.expires_at, i.created_at, i.invited_by_user_id, i.invited_by_email, ${PROJECT_NAME} AS project_name
    FROM imba_project_invitations i ${PROJECT_JOINS}
    WHERE i.target_email IN (SELECT email FROM account_emails WHERE user_id=?)
      AND i.consumed_at IS NULL AND i.revoked_at IS NULL AND i.expires_at >= ?
      AND i.user_id <> ? AND ${inviteAuthoritySQL("i")}
      AND NOT EXISTS (SELECT 1 FROM imba_project_memberships m
                      WHERE m.user_id=i.user_id AND m.project_id=i.project_id
                        AND m.member_user_id=? AND m.status IN ('active','pending_approval'))
      AND NOT EXISTS (SELECT 1 FROM imba_sync_tombstones t WHERE t.user_id=i.user_id
        AND t.scope_id=i.project_id AND t.entity_type='membership' AND t.entity_id=?
        AND (julianday(t.deleted_at) IS NULL OR julianday(i.created_at/1000.0,'unixepoch')<=julianday(t.deleted_at)))
      ${after ? "AND (i.created_at < ? OR (i.created_at = ? AND i.id > ?))" : ""}
    ORDER BY i.created_at DESC, i.id
    LIMIT ?
  `).bind(userId, nowMs, userId, userId, userId, ...(after ? [after[0], after[0], after[1]] : []), size + 1).all();
  const rows = (results ?? []).slice(0, size);
  const invitations = [];
  for (const row of rows) {
    const inviter = await inviterOfRow(db, row);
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
      sharesMeetings: await sharesMeetings(db, row.user_id, row.project_id),
      createdAt: row.created_at,
      expiresAt: row.expires_at,
    });
  }
  const last = rows.at(-1);
  return { ok: true, invitations, nextCursor: (results ?? []).length > size ? encodeCursor([last.created_at, last.id]) : null };
}

// Projects of other people that the signed-in person belongs to, or is waiting to be approved in:
// what the app lists as "shared with me". It reads and never writes. Every active row is confirmed
// through the policy point with its own owner, so the kill switch, a deleted project and a removal
// recorded by tombstone all keep a project out exactly as they keep its content out. The answer
// carries nothing about other members and nothing of the project beyond its name and who shares it.
const MEMBERSHIPS_LISTED = 200;
export async function membershipsOf(db, userId) {
  await ensureImbaSchema(db);
  const { results } = await db.prepare(`
    SELECT m.user_id, m.project_id, m.role, m.status, m.historical_scope, m.updated_at,
           COALESCE(NULLIF(p.name, ''), NULLIF(s.name, ''), '') AS project_name
    FROM imba_project_memberships m
    LEFT JOIN account_projects p ON p.user_id=m.user_id AND p.id=m.project_id
    LEFT JOIN imba_shared_projects s ON s.owner_user_id=m.user_id AND s.project_id=m.project_id
    WHERE m.member_user_id=? AND m.user_id<>? AND m.status IN ('active', 'pending_approval')
    ORDER BY m.updated_at DESC, m.user_id, m.project_id
    LIMIT ?
  `).bind(userId, userId, MEMBERSHIPS_LISTED).all();
  const memberships = [];
  for (const row of results ?? []) {
    const authz = await resolveAuthorizedProjectCorpus(db, userId, {
      ownerUserId: row.user_id, projectId: row.project_id, capability: "read",
    });
    const active = authz.allowed === true && authz.ownerUserId === row.user_id;
    const waiting = !authz.allowed && authz.reason === "membership_pending_approval";
    if (!active && !waiting) continue;
    const sharer = await inviterOf(db, row.user_id);
    memberships.push({
      projectId: row.project_id,
      projectName: (active ? authz.project?.name : "") || row.project_name || "",
      ownerUserId: row.user_id,
      sharedByEmail: sharer?.email ?? null,
      sharedByName: sharer?.name ?? null,
      role: active ? authz.role : row.role,
      status: active ? "active" : "pending_approval",
      historicalScope: active ? authz.historicalScope : row.historical_scope,
      ...(active ? { cacheGrantVersion: cacheGrantVersion(authz, userId) } : {}),
      updatedAt: row.updated_at,
    });
  }
  return { ok: true, memberships };
}

// What the app shows on its confirm card when a person arrives with a link: who invites and to
// what, before anything is joined. It reads and never writes. It answers with data only for a live
// invitation addressed to one of the caller's verified addresses; every other case gets the same
// code, in the same order, that accepting by that token would give, and nothing else. So holding a
// token teaches no more here than it already does there.
const PREVIEW_REQUESTS = 30;
export async function previewInvitation(env, userId, token, { nowMs = Date.now() } = {}) {
  const db = env.ACCOUNT_DB;
  if (!await consumeRateLimit(db, await accountProofTag(env, `invite-preview:${userId}`), PREVIEW_REQUESTS, nowMs)) {
    return { ok: false, error: "rate_limited", status: 429 };
  }
  const invalid = { ok: false, error: "invalid_invitation", status: 404 };
  if (typeof token !== "string" || !tokenShape.test(token)) return invalid;
  await ensureImbaSchema(db);
  const row = await db.prepare(`
    SELECT i.id, i.user_id, i.project_id, i.target_email, i.role, i.requires_approval, i.expires_at,
           i.created_at, i.consumed_at, i.revoked_at, i.invited_by_user_id, i.invited_by_email,
           ${inviteAuthoritySQL("i")} AS authorized,
           ${PROJECT_NAME} AS project_name
    FROM imba_project_invitations i ${PROJECT_JOINS}
    WHERE i.token_hash=?
  `).bind(hashToken(token)).first();
  if (!row) return invalid;
  if (!row.authorized) return { ok: false, error: "invitation_revoked", status: 403 };
  if (row.revoked_at != null) return { ok: false, error: "invitation_revoked", status: 403 };
  if (row.consumed_at != null) return { ok: false, error: "invitation_already_consumed", status: 409 };
  if (nowMs > row.expires_at) return { ok: false, error: "invitation_expired", status: 410 };
  const mine = await db.prepare("SELECT 1 AS hit FROM account_emails WHERE user_id=? AND email=?")
    .bind(userId, row.target_email).first();
  if (!mine) return { ok: false, error: "recipient_mismatch", status: 403 };
  const member = userId === row.user_id || await db.prepare(`
    SELECT 1 AS hit FROM imba_project_memberships
    WHERE user_id=? AND project_id=? AND member_user_id=? AND status='active'
  `).bind(row.user_id, row.project_id, userId).first();
  if (member) return { ok: false, error: "already_member", status: 409 };
  const inviter = await inviterOfRow(db, row);
  // The same rule as the public page: a name carrying an address or a link is not passed on.
  const projectName = namesAddressOrLink(row.project_name) ? null : (oneLine(row.project_name) || null);
  return {
    ok: true,
    invitation: {
      invitationId: row.id,
      projectId: row.project_id,
      projectName,
      ownerUserId: row.user_id,
      inviterEmail: inviter?.email ?? null,
      inviterName: inviter?.name ?? null,
      targetEmail: row.target_email,
      role: row.role,
      requiresApproval: row.requires_approval === 1,
      sharesMeetings: await sharesMeetings(db, row.user_id, row.project_id),
      createdAt: row.created_at,
      expiresAt: row.expires_at,
    },
  };
}

// ---------------------------------------------------------------------------------------------
// Purge
// ---------------------------------------------------------------------------------------------

// Rows that can no longer be used keep an invited person's address, so they go 30 days after they
// were used, revoked or ran out. Bounded statements, repeated until one finds less than its limit,
// so a backlog is cleared in the run that meets it; the cap on passes keeps one run bounded too,
// and whatever is left goes on the next.
export async function purgeInvitations(db, nowMs = Date.now(), { batch = 200, maxPasses = 25, preserveActiveGrants = false } = {}) {
  if (!db) return 0;
  const cutoff = nowMs - INVITATION_PURGE_AFTER_MS;
  let removed = 0;
  for (let pass = 0; pass < maxPasses; pass += 1) {
    const result = await db.prepare(`
      DELETE FROM imba_project_invitations WHERE rowid IN (
        SELECT rowid FROM imba_project_invitations
        WHERE (consumed_at<=? OR revoked_at<=? OR expires_at<=?)
          ${preserveActiveGrants ? `AND NOT EXISTS (SELECT 1 FROM imba_project_memberships m
            WHERE m.user_id=imba_project_invitations.user_id AND m.project_id=imba_project_invitations.project_id
              AND m.grant_id=imba_project_invitations.id AND m.status IN ('active','pending_approval') AND m.revoked_at IS NULL)` : ""} LIMIT ?)
    `).bind(cutoff, cutoff, cutoff, batch).run();
    const changes = Number(result?.meta?.changes ?? 0);
    removed += changes;
    if (changes < batch) break;
  }
  return removed;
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

// Where to get the app is the operator's to say: the service does not know which build an invited
// person can install. Without a configured https address the page offers no download at all.
function downloadUrl(env) {
  const configured = env?.ACCOUNT_INVITE_DOWNLOAD_URL;
  return URL.canParse(configured) && new URL(configured).protocol === "https:" ? new URL(configured).href : null;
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
const DEAD_PAGE = page("Invitación · Imba-Context", `<h1>Esta invitación ya no sirve</h1>
<p>Puede haber vencido, haberse usado ya o haber sido reemplazada por una más nueva.</p>
<p>Pídele a quien te invitó que te envíe otra.</p>
<footer>Imba-Context</footer>`);

const deadPage = headOnly => new Response(headOnly ? null : DEAD_PAGE, { status: 404, headers: PAGE_HEADERS });
const plain = (text, status, extra = {}) => new Response(text, { status, headers: {
  "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "private, no-store",
  "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'", "X-Robots-Tag": "noindex, nofollow", ...extra,
} });

// What the page promises is only what a member is handed today: the project's documents. Meetings
// are not named until a member can read them, and a guest is handed no documents at all.
const WHAT_A_MEMBER_SEES = "<p>Vas a ver el resumen, las tareas y los acuerdos del proyecto. Nunca el audio ni el video.</p>\n";
// Only when the project's owner has turned meeting sharing on.
const WITH_MEETINGS = "<p>Vas a ver el resumen, las tareas, los acuerdos y las reuniones compartidas del proyecto, como texto. Nunca el audio ni el video.</p>\n";

function livePage(env, token, { inviter, projectName, targetEmail, role, meetings = false }) {
  // A project name is user-authored like a display name and is held to the same rule: one that
  // carries an address or a link is not shown. The invitation is still good, so the page says
  // "un proyecto" instead of pretending the link is dead.
  const named = !namesAddressOrLink(projectName);
  const project = named ? escapeHTML(oneLine(projectName)) : "un proyecto";
  const address = escapeHTML(oneLine(inviter.email, 254));
  const name = inviter.name ? escapeHTML(oneLine(inviter.name, DISPLAY_NAME_MAX)) : "";
  // The address is always there, so a chosen name can never pass for someone else.
  const who = name ? `<strong>${name}</strong> <small>(${address})</small>` : `<strong>${address}</strong>`;
  const open = escapeHTML("halle://invite?t=" + encodeURIComponent(token));
  const download = downloadUrl(env);
  const downloadLink = download ? `<a class="boton" href="${escapeHTML(download)}" rel="noopener noreferrer">Descargar Imba-Context</a>` : "";
  return page(named ? `Invitación a ${project} · Imba-Context` : "Invitación · Imba-Context", `<p class="quien">${who} te invitó a</p>
<h1>${project}</h1>
<p>La invitación es para <strong>${escapeHTML(oneLine(maskEmail(targetEmail), 254))}</strong>. Abre la app, entra con ese correo y presiona «Unirme».</p>
${role === "guest" ? "" : (meetings ? WITH_MEETINGS : WHAT_A_MEMBER_SEES)}<nav><a class="boton principal" href="${open}">Abrir la app</a>${downloadLink}</nav>
<p>Si todavía no tienes la app, instálala primero. La invitación solo sirve para ese correo.</p>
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
    SELECT i.user_id, i.project_id, i.target_email, i.role, i.invited_by_user_id, i.invited_by_email, ${PROJECT_NAME} AS project_name
    FROM imba_project_invitations i ${PROJECT_JOINS}
    WHERE i.token_hash=? AND i.consumed_at IS NULL AND i.revoked_at IS NULL AND i.expires_at >= ? AND ${inviteAuthoritySQL("i")}
  `).bind(hashToken(token), Date.now()).first();
  if (!row || !oneLine(row.project_name)) return deadPage(headOnly);
  const inviter = await inviterOfRow(db, row);
  if (!inviter) return deadPage(headOnly);
  const html = livePage(env, token, { inviter, projectName: row.project_name, targetEmail: row.target_email, role: row.role,
    meetings: await sharesMeetings(db, row.user_id, row.project_id) });
  return new Response(headOnly ? null : html, { headers: PAGE_HEADERS });
}
