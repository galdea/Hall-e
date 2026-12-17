import { createHash, createHmac, randomUUID } from "node:crypto";
import { revokeSharesForOffboardedMember } from "./account-shares.mjs";
import {
  buildRelinkSharedProjectStatements,
  detectRelinkSharedProjectConflicts,
  ensureImbaSchema,
  ensureSharedProjectRecord,
  inspectProjectAdminState,
  parseExplicitItemIds,
  resolveAuthorizedProjectCorpus,
  VALID_HISTORICAL_SCOPES,
  VALID_INVITE_ROLES,
} from "./imba-authz.mjs";
import { applyVersionedMutation } from "./imba-sync.mjs";

// ADR 0013 item 1: no caller can make an invitation outlive this, whatever lifetime it asks for.
export const INVITATION_MAX_TTL_MS = 7 * 24 * 3600 * 1000;
const INVITATION_MIN_TTL_MS = 1_000;

export function invitationLifetimeMs(ttlMs) {
  const asked = Number(ttlMs);
  if (!Number.isFinite(asked)) return INVITATION_MAX_TTL_MS;
  return Math.min(INVITATION_MAX_TTL_MS, Math.max(INVITATION_MIN_TTL_MS, asked));
}

export function newInvitationToken() {
  return randomUUID() + "-" + randomUUID();
}

export function hashToken(token) {
  return createHash("sha256").update(String(token ?? "")).digest("hex");
}

function normalizeEmail(email) {
  return String(email ?? "").trim().toLowerCase();
}

// The last-admin invariant is read before the write and can go stale between the two: two admins
// leaving at once would both see the other and both go. This is the same rule as SQL, evaluated by
// the write itself, so exactly one of them wins and the loser is told why.
//
// An active admin other than the target counts; so does the canonical owner when they hold no
// membership row of their own, because the owner is always an admin of their own project. A project
// with nobody else active left in it is not orphaned by the last person leaving.
const OTHER_ACTIVE_ADMIN_SURVIVES = `(
  EXISTS (SELECT 1 FROM imba_project_memberships other
          WHERE other.user_id=? AND other.project_id=? AND other.member_user_id<>?
            AND other.status='active' AND other.role IN ('owner', 'admin'))
  OR (? <> ? AND NOT EXISTS (SELECT 1 FROM imba_project_memberships own
          WHERE own.user_id=? AND own.project_id=? AND own.member_user_id=?))
  OR NOT EXISTS (SELECT 1 FROM imba_project_memberships rest
          WHERE rest.user_id=? AND rest.project_id=? AND rest.member_user_id<>? AND rest.status='active')
)`;

const otherActiveAdminArgs = (ownerUserId, projectId, targetUserId) => [
  ownerUserId, projectId, targetUserId,
  targetUserId, ownerUserId, ownerUserId, projectId, ownerUserId,
  ownerUserId, projectId, targetUserId,
];

// Deliver a new invitation to the addressed account without storing its bearer token.
export function inboxToken(secret, ownerId, invitationId, email, rotation = null) {
  const hex = createHmac("sha256", secret)
    .update(JSON.stringify(["imba-project-invite-v2", ownerId, invitationId, email, rotation]))
    .digest("hex");
  return hex.replace(/(.{8})(.{4})(.{4})(.{4})(.{12})/g, "$1-$2-$3-$4-$5-").slice(0, -1);
}

function recoverToken(secret, row, email) {
  const token = inboxToken(secret, row.user_id, row.id, email, row.rotation_id);
  if (hashToken(token) === row.token_hash) return token;
  const legacy = createHmac("sha256", secret)
    .update(JSON.stringify(["imba-project-invite-v1", row.user_id, row.id, email]))
    .digest("base64url");
  return hashToken(legacy) === row.token_hash ? legacy : null;
}

// Legacy invitations do not record their issuer; neither an owner nor a co-admin can be
// proven from those rows. Fail closed and issue a fresh invitation instead.
export const inviteAuthoritySQL = (i) => `EXISTS (
  SELECT 1 FROM imba_shared_projects s
  LEFT JOIN imba_project_memberships m ON m.user_id=${i}.user_id AND m.project_id=${i}.project_id
    AND m.member_user_id=${i}.issued_by_user_id
  WHERE s.project_id=${i}.project_id AND s.owner_user_id=${i}.user_id
    AND ${i}.issued_by_user_id IS NOT NULL
    AND ((${i}.issued_by_user_id=${i}.user_id AND (m.status IS NULL OR m.status='active'))
      OR (${i}.issued_by_user_id<>${i}.user_id AND m.status='active' AND m.role='admin'
        AND m.historical_scope='full_project' AND m.revision=${i}.issuer_grant_revision
        AND m.grant_id IS ${i}.issuer_grant_id))
    AND NOT EXISTS (SELECT 1 FROM imba_sync_tombstones t WHERE t.user_id=${i}.user_id
      AND t.scope_id=${i}.project_id AND t.entity_type='membership' AND t.entity_id=${i}.issued_by_user_id
      AND (${i}.issued_by_user_id<>${i}.user_id OR t.revision>=COALESCE(m.revision,0)))
    AND NOT EXISTS (SELECT 1 FROM account_project_state p WHERE p.user_id=${i}.user_id
      AND p.id=${i}.project_id AND p.deleted=1)
)`;

export async function pendingInvitationEmails(db, ownerUserId, projectId, nowMs = Date.now()) {
  const { results } = await db.prepare(`SELECT DISTINCT i.target_email FROM imba_project_invitations i
    WHERE i.user_id=? AND i.project_id=? AND i.consumed_at IS NULL AND i.revoked_at IS NULL
      AND i.expires_at>? AND ${inviteAuthoritySQL("i")}`).bind(ownerUserId, projectId, nowMs).all();
  return results.map(row => row.target_email);
}

export async function projectInbox(db, userId, signingSecret, nowMs = Date.now()) {
  await ensureImbaSchema(db);
  const { results: invitations } = await db.prepare(`
    SELECT i.id, i.user_id, i.project_id, p.name, i.role, i.historical_scope,
           i.requires_approval, i.target_email, i.token_hash, i.rotation_id
    FROM imba_project_invitations i
    JOIN account_emails e ON e.email=i.target_email AND e.user_id=?
    JOIN imba_shared_projects s ON s.project_id=i.project_id AND s.owner_user_id=i.user_id
    JOIN account_projects p ON p.id=i.project_id AND p.user_id=i.user_id
    LEFT JOIN account_project_state ps ON ps.id=p.id AND ps.user_id=p.user_id
    WHERE i.revoked_at IS NULL AND i.consumed_at IS NULL AND i.expires_at>?
      AND ${inviteAuthoritySQL("i")}
      AND COALESCE(ps.deleted,0)=0 AND i.user_id<>?
      AND NOT EXISTS (SELECT 1 FROM imba_project_memberships m WHERE m.user_id=i.user_id
        AND m.project_id=i.project_id AND m.member_user_id=? AND m.status IN ('active','pending_approval'))
      AND NOT EXISTS (SELECT 1 FROM imba_sync_tombstones t WHERE t.user_id=i.user_id
        AND t.scope_id=i.project_id AND t.entity_type='membership' AND t.entity_id=?
        AND strftime('%Y-%m-%dT%H:%M:%fZ',i.created_at/1000.0,'unixepoch')<=strftime('%Y-%m-%dT%H:%M:%fZ',t.deleted_at))
    ORDER BY i.created_at DESC
  `).bind(userId, nowMs, userId, userId, userId).all();
  const { results: projects } = await db.prepare(`
    SELECT p.id, p.name, p.user_id AS ownerUserId, m.role, m.status, m.historical_scope AS historicalScope
    FROM imba_project_memberships m
    JOIN imba_shared_projects s ON s.project_id=m.project_id AND s.owner_user_id=m.user_id
    JOIN account_projects p ON p.id=m.project_id AND p.user_id=m.user_id
    LEFT JOIN account_project_state ps ON ps.id=p.id AND ps.user_id=p.user_id
    WHERE m.member_user_id=? AND m.user_id<>? AND m.status IN ('active','pending_approval')
      AND COALESCE(ps.deleted,0)=0 AND NOT EXISTS (SELECT 1 FROM imba_sync_tombstones t
        WHERE t.user_id=m.user_id AND t.scope_id=m.project_id AND t.entity_type='membership' AND t.entity_id=m.member_user_id)
    ORDER BY p.name COLLATE NOCASE, p.id
  `).bind(userId, userId).all();
  return { projects, invitations: invitations.map(row => {
    const token = signingSecret && recoverToken(signingSecret, row, row.target_email);
    return { id: row.id, projectId: row.project_id, name: row.name, role: row.role,
      historicalScope: row.historical_scope, requiresApproval: Boolean(row.requires_approval),
      token: token || null };
  }) };
}

// Match the grant issuer's current authority inside the same statement that issues or activates access.
export const grantAuthoritySQL = `EXISTS (
  SELECT 1 FROM (SELECT ? AS project, ? AS owner, ? AS actor) grantor
  JOIN imba_shared_projects sp ON sp.project_id=grantor.project AND sp.owner_user_id=grantor.owner
  LEFT JOIN imba_project_memberships m
    ON m.user_id=grantor.owner AND m.project_id=grantor.project AND m.member_user_id=grantor.actor
  WHERE (
    (grantor.actor=grantor.owner AND (m.status IS NULL OR m.status='active'))
    OR (grantor.actor<>grantor.owner AND m.status='active' AND m.role='admin' AND m.historical_scope='full_project')
  )
  AND NOT EXISTS (
    SELECT 1 FROM imba_sync_tombstones t WHERE t.user_id=grantor.owner AND t.scope_id=grantor.project
      AND t.entity_type='membership' AND t.entity_id=grantor.actor
      AND (grantor.actor<>grantor.owner OR t.revision>=COALESCE(m.revision,0))
  )
  AND NOT EXISTS (
    SELECT 1 FROM account_project_state p WHERE p.user_id=grantor.owner AND p.id=grantor.project AND p.deleted=1
  )
)`;

export async function createInvitation(db, actorOrOwnerUserId, {
  ownerUserId = null,
  projectId,
  targetEmail,
  inboxSecret,
  role = "member",
  historicalScope = "from_join",
  historyCutoffAt = null,
  explicitItemIds = [],
  requiresApproval = false,
  ttlMs = INVITATION_MAX_TTL_MS,
  inviterEmail = null,
  nowMs = Date.now(),
  pilotOwnerUserId = null,
  pilotOwnerEmail = null,
}) {
  await ensureImbaSchema(db);
  const email = normalizeEmail(targetEmail);
  if (!email || !email.includes("@")) throw new Error("invalid_target_email");
  if (!VALID_INVITE_ROLES.has(role)) throw new Error("invalid_role");
  if (!VALID_HISTORICAL_SCOPES.has(historicalScope)) throw new Error("invalid_historical_scope");
  if (!Number.isFinite(ttlMs) || ttlMs <= 0) throw new Error("invalid_invitation_ttl");
  const boundedTtlMs = invitationLifetimeMs(ttlMs);

  const authz = await resolveAuthorizedProjectCorpus(db, actorOrOwnerUserId, {
    ownerUserId,
    projectId,
    capability: "admin",
  });
  if (!authz.allowed) {
    throw new Error(authz.reason || "project_not_found");
  }
  if (pilotOwnerUserId && (actorOrOwnerUserId !== pilotOwnerUserId || authz.ownerUserId !== pilotOwnerUserId)) throw new Error("insufficient_role");
  // An invitation is a grant: a co-admin who cannot see the whole project must not be able to hand
  // out (or, by inviting a second account, obtain) more history than they can read themselves.
  if (authz.role !== "owner" && authz.historicalScope !== "full_project") {
    throw new Error("insufficient_scope");
  }

  // The address the invitation is shown as coming from is fixed when it is sent, so it does not
  // change if the inviter later links another address. It must be one of the inviter's own verified
  // addresses; with only one there is nothing to choose. A session does not record which address
  // it signed in with, so with several and none named it stays unset and is resolved when shown.
  const { results: ownEmailRows } = await db.prepare("SELECT email FROM account_emails WHERE user_id=?")
    .bind(actorOrOwnerUserId).all();
  const ownEmails = (ownEmailRows ?? []).map(row => row.email);
  let invitedByEmail = null;
  if (inviterEmail != null && inviterEmail !== "") {
    invitedByEmail = normalizeEmail(inviterEmail);
    if (!ownEmails.includes(invitedByEmail)) throw new Error("invalid_inviter_email");
  } else if (ownEmails.length === 1) {
    invitedByEmail = ownEmails[0];
  }

  const resolvedOwner = authz.ownerUserId;
  const nowIso = new Date(nowMs).toISOString();
  await ensureSharedProjectRecord(db, resolvedOwner, projectId, {
    name: authz.project.name,
    createdByUserId: resolvedOwner,
    nowIso,
  });

  const normalizedExplicitIds = parseExplicitItemIds(explicitItemIds);
  const normalizedCutoff = historyCutoffAt ? String(historyCutoffAt) : null;
  // Only newly issued, recoverable inbox tokens participate. The secret-bound key also isolates
  // different issuers and secret rotations, and includes every field that changes the grant.
  const retryKey = inboxSecret ? createHmac("sha256", inboxSecret).update(JSON.stringify([
    "imba-invite-retry-v1", actorOrOwnerUserId, resolvedOwner, projectId, email, role,
    historicalScope, normalizedCutoff, [...normalizedExplicitIds].sort(), Boolean(requiresApproval),
    boundedTtlMs, invitedByEmail,
  ])).digest("hex") : null;

  const id = randomUUID();
  const rawToken = inboxSecret ? inboxToken(inboxSecret, resolvedOwner, id, email) : randomUUID() + "-" + randomUUID();
  const tokenHash = hashToken(rawToken);
  const expiresAt = nowMs + boundedTtlMs;

  const [inserted] = await db.batch([db.prepare(`
    INSERT INTO imba_project_invitations (
      user_id, id, project_id, target_email, role, token_hash,
      historical_scope, history_cutoff_at, explicit_item_ids_json,
      requires_approval, expires_at, created_at, retry_key, issued_by_user_id,
      issuer_grant_id, issuer_grant_revision, invited_by_user_id, invited_by_email
    ) SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
      (SELECT grant_id FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?),
      (SELECT revision FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?), ?, ?
    WHERE ${grantAuthoritySQL} ${pilotOwnerUserId ? `AND (
      ? = ? OR ? IN (
        SELECT lower(target_email) FROM imba_project_invitations WHERE user_id=? AND issued_by_user_id=? AND consumed_at IS NULL AND revoked_at IS NULL AND expires_at>?
        UNION SELECT lower(member_email) FROM imba_project_memberships WHERE user_id=? AND status IN ('active','pending_approval') AND revoked_at IS NULL
      ) OR (SELECT COUNT(*) FROM (
        SELECT lower(target_email) AS email FROM imba_project_invitations WHERE user_id=? AND issued_by_user_id=? AND consumed_at IS NULL AND revoked_at IS NULL AND expires_at>?
        UNION SELECT lower(member_email) AS email FROM imba_project_memberships WHERE user_id=? AND status IN ('active','pending_approval') AND revoked_at IS NULL
      ) WHERE email<>?) < 19
    )` : ''} AND (? IS NULL OR NOT EXISTS (
      SELECT 1 FROM imba_project_invitations i WHERE i.retry_key=?
        AND i.consumed_at IS NULL AND i.revoked_at IS NULL AND i.expires_at>? AND ${inviteAuthoritySQL("i")}
    ))
  `).bind(
    resolvedOwner,
    id,
    projectId,
    email,
    role,
    tokenHash,
    historicalScope,
    normalizedCutoff,
    JSON.stringify(normalizedExplicitIds),
    requiresApproval ? 1 : 0,
    expiresAt,
    nowMs,
    retryKey,
    actorOrOwnerUserId,
    resolvedOwner, projectId, actorOrOwnerUserId,
    resolvedOwner, projectId, actorOrOwnerUserId,
    actorOrOwnerUserId, invitedByEmail,
    projectId, resolvedOwner, actorOrOwnerUserId,
    ...(pilotOwnerUserId ? [email, pilotOwnerEmail, email, pilotOwnerUserId, pilotOwnerUserId, nowMs, pilotOwnerUserId,
      pilotOwnerUserId, pilotOwnerUserId, nowMs, pilotOwnerUserId, pilotOwnerEmail] : []),
    retryKey,
    retryKey,
    nowMs,
  ), db.prepare(`UPDATE imba_project_invitations SET revoked_at=?
    WHERE user_id=? AND project_id=? AND target_email=? AND id<>?
      AND consumed_at IS NULL AND revoked_at IS NULL
      AND EXISTS (SELECT 1 FROM imba_project_invitations WHERE user_id=? AND id=?)`)
    .bind(nowMs, resolvedOwner, projectId, email, id, resolvedOwner, id)]);

  if (retryKey) {
    const existing = await db.prepare(`SELECT id, user_id, rotation_id, token_hash, expires_at, explicit_item_ids_json
      FROM imba_project_invitations i WHERE retry_key=? AND consumed_at IS NULL
      AND revoked_at IS NULL AND expires_at>? AND ${inviteAuthoritySQL("i")} AND ${grantAuthoritySQL} ORDER BY created_at DESC LIMIT 1`)
      .bind(retryKey, nowMs, projectId, resolvedOwner, actorOrOwnerUserId).first();
    if (!existing) throw new Error(pilotOwnerUserId ? "pilot_seat_limit" : "invitation_no_longer_active");
    const recovered = recoverToken(inboxSecret, existing, email);
    if (!recovered) throw new Error("invitation_token_unrecoverable");
    return {
      invitationId: existing.id, token: recovered, ownerUserId: resolvedOwner, projectId,
      targetEmail: email, role, historicalScope, historyCutoffAt: normalizedCutoff,
      explicitItemIds: parseExplicitItemIds(existing.explicit_item_ids_json),
      requiresApproval, expiresAt: existing.expires_at,
    };
  }

  if (!inserted.meta.changes) throw new Error("invitation_no_longer_active");
  return {
    invitationId: id,
    token: rawToken,
    ownerUserId: resolvedOwner,
    projectId,
    targetEmail: email,
    role,
    historicalScope,
    historyCutoffAt: normalizedCutoff,
    explicitItemIds: normalizedExplicitIds,
    requiresApproval,
    expiresAt,
  };
}

// `invitationId` instead of `token` accepts one of the caller's own pending invitations (ADR 0013
// item 3). The address is part of that lookup, so an id that belongs to someone else's invitation
// answers exactly like one that does not exist.
export async function acceptInvitation(db, {
  token,
  invitationId = null,
  acceptingUserId,
  verifiedEmail,
  nowMs = Date.now(),
}) {
  await ensureImbaSchema(db);
  const email = normalizeEmail(verifiedEmail);
  const invite = invitationId
    ? await db.prepare("SELECT * FROM imba_project_invitations WHERE id=? AND target_email=?")
      .bind(String(invitationId), email).first()
    : await db.prepare("SELECT * FROM imba_project_invitations WHERE token_hash=?").bind(hashToken(token)).first();
  if (!invite) return { ok: false, error: "invalid_invitation" };
  if (invite.revoked_at != null) return { ok: false, error: "invitation_revoked" };
  if (invite.consumed_at != null) return { ok: false, error: "invitation_already_consumed" };
  if (nowMs > invite.expires_at) return { ok: false, error: "invitation_expired" };
  if (normalizeEmail(invite.target_email) !== email) return { ok: false, error: "recipient_mismatch" };

  const shared = await db.prepare("SELECT owner_user_id FROM imba_shared_projects WHERE project_id=?")
    .bind(invite.project_id).first();
  const canonicalOwner = shared?.owner_user_id ?? invite.user_id;

  // Accepting must never rewrite an existing active membership: that would let an invitation widen
  // the role or scope of someone already in the project. Role and scope changes go through
  // changeMemberRole, which enforces who may grant what.
  if (acceptingUserId === canonicalOwner) return { ok: false, error: "already_member" };
  const existing = await db.prepare(
    "SELECT status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
  ).bind(canonicalOwner, invite.project_id, acceptingUserId).first();
  if (existing && ["active", "pending_approval"].includes(existing.status)) return { ok: false, error: "already_member" };

  const tombstone = await db.prepare(
    "SELECT deleted_at, revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=?"
  ).bind(canonicalOwner, invite.project_id, acceptingUserId).first();
  if (tombstone) {
    const tombMs = Date.parse(String(tombstone.deleted_at ?? ""));
    if (!Number.isFinite(tombMs) || invite.created_at <= tombMs) {
      return { ok: false, error: "membership_revoked" };
    }
  }

  const status = invite.requires_approval === 1 ? "pending_approval" : "active";
  const nowIso = new Date(nowMs).toISOString();
  const historyCutoffAt = invite.historical_scope === "from_join"
    ? (Date.parse(invite.history_cutoff_at) > nowMs ? invite.history_cutoff_at : nowIso)
    : (invite.history_cutoff_at || null);
  const explicitIds = parseExplicitItemIds(invite.explicit_item_ids_json);
  const explicitIdsJson = JSON.stringify(explicitIds);
  const idempotencyKey = `invite_accept:${invite.id}:${acceptingUserId}`;

  await ensureSharedProjectRecord(db, canonicalOwner, invite.project_id, { nowIso });

  // One invitation grants one membership. The read above is advisory: two accepts of the same token
  // can both pass it, so the UPDATE decides. Each following statement also requires changes()=1
  // from the immediately preceding statement: two calls can share the same user and timestamp,
  // so the consumed marker alone cannot identify the call that won. D1 batch is transactional.
  const consumedByThisCall = `EXISTS (
    SELECT 1 FROM imba_project_invitations
    WHERE user_id=? AND id=? AND consumed_by_user_id=? AND consumed_at=?
  )`;
  const consumedArgs = [invite.user_id, invite.id, acceptingUserId, nowMs];

  // `token_hash` is re-checked as well: a resend that rotates the token between the read and this
  // write must leave the old link dead, so the accept that arrived with it consumes nothing.
  // Only for an accept by token: by id the person chose the invitation itself, whatever its link is now.
  const sameToken = invitationId ? "" : " AND token_hash=?";
  const batchStatements = [
    db.prepare(`UPDATE imba_project_invitations SET consumed_at=?, consumed_by_user_id=?
      WHERE user_id=? AND id=? AND consumed_at IS NULL AND revoked_at IS NULL AND expires_at>=?
        ${sameToken} AND ${inviteAuthoritySQL("imba_project_invitations")}
        AND EXISTS (SELECT 1 FROM imba_shared_projects WHERE project_id=? AND owner_user_id=?)
        AND NOT EXISTS (SELECT 1 FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=? AND status IN ('active','pending_approval'))
        AND NOT EXISTS (SELECT 1 FROM imba_sync_tombstones t
          WHERE t.user_id=? AND t.scope_id=? AND t.entity_type='membership' AND t.entity_id=?
            AND (strftime('%Y-%m-%dT%H:%M:%fZ',t.deleted_at) IS NULL OR
              strftime('%Y-%m-%dT%H:%M:%fZ',imba_project_invitations.created_at / 1000.0,'unixepoch') <= strftime('%Y-%m-%dT%H:%M:%fZ',t.deleted_at)))`)
      .bind(nowMs, acceptingUserId, invite.user_id, invite.id, nowMs, ...(invitationId ? [] : [invite.token_hash]),
        invite.project_id, canonicalOwner,
        canonicalOwner, invite.project_id, acceptingUserId,
        canonicalOwner, invite.project_id, acceptingUserId),

  ];
  batchStatements.push(
    db.prepare(`
      INSERT INTO imba_project_memberships (
        user_id, project_id, member_user_id, member_email, role, status,
        historical_scope, history_cutoff_at, explicit_item_ids_json, grant_id,
        revision, updated_at, revoked_at
      )
      SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
        COALESCE((SELECT revision + 1 FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=?), 1),
        ?, NULL WHERE ${consumedByThisCall} AND changes()=1
      ON CONFLICT(user_id, project_id, member_user_id) DO UPDATE SET
        member_email = excluded.member_email,
        role = excluded.role,
        status = excluded.status,
        historical_scope = excluded.historical_scope,
        history_cutoff_at = excluded.history_cutoff_at,
        explicit_item_ids_json = excluded.explicit_item_ids_json,
        grant_id = excluded.grant_id,
        revision = MAX(imba_project_memberships.revision + 1, excluded.revision),
        updated_at = excluded.updated_at,
        revoked_at = NULL
      WHERE imba_project_memberships.status = 'revoked'
    `).bind(
      canonicalOwner,
      invite.project_id,
      acceptingUserId,
      email,
      invite.role,
      status,
      invite.historical_scope,
      historyCutoffAt,
      explicitIdsJson,
      invite.id,
      canonicalOwner, invite.project_id, acceptingUserId,
      nowIso,
      ...consumedArgs,
    ),
    db.prepare(`DELETE FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=? AND ${consumedByThisCall} AND changes()=1
      AND EXISTS (SELECT 1 FROM imba_project_memberships m WHERE m.user_id=? AND m.project_id=? AND m.member_user_id=?
        AND m.status IN ('active','pending_approval') AND m.revision > imba_sync_tombstones.revision)`)
      .bind(canonicalOwner, invite.project_id, acceptingUserId, ...consumedArgs, canonicalOwner, invite.project_id, acceptingUserId),
  );
  const [consumed] = await db.batch(batchStatements);
  if (Number(consumed?.meta?.changes ?? 0) === 0) {
    const state = await db.prepare(`SELECT i.token_hash, i.consumed_at, i.revoked_at, i.expires_at,
        ${inviteAuthoritySQL("i")} AS authorized FROM imba_project_invitations i WHERE i.user_id=? AND i.id=?`)
      .bind(invite.user_id, invite.id).first();
    if (!state || (!invitationId && state.token_hash !== invite.token_hash)) return { ok: false, error: "invalid_invitation" };
    const current = await db.prepare("SELECT status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
      .bind(canonicalOwner, invite.project_id, acceptingUserId).first();
    if (current && ["active", "pending_approval"].includes(current.status)) return { ok: false, error: "already_member" };
    const currentTombstone = await db.prepare("SELECT deleted_at FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=?")
      .bind(canonicalOwner, invite.project_id, acceptingUserId).first();
    if (currentTombstone) return { ok: false, error: "membership_revoked" };
    if (state.consumed_at == null) {
      if (state.revoked_at != null || !state.authorized) return { ok: false, error: "invitation_revoked" };
      if (state.expires_at <= nowMs) return { ok: false, error: "invitation_expired" };

    }
    return { ok: false, error: "invitation_already_consumed" };
  }

  await applyVersionedMutation(db, canonicalOwner, {
    scopeId: invite.project_id,
    idempotencyKey,
    eventType: "membership_joined",
    payload: {
      projectId: invite.project_id,
      memberUserId: acceptingUserId,
      role: invite.role,
      status,
      historicalScope: invite.historical_scope,
      historyCutoffAt,
    },
    nowIso,
  });

  return {
    ok: true,
    ownerUserId: canonicalOwner,
    projectId: invite.project_id,
    memberUserId: acceptingUserId,
    role: invite.role,
    status,
    historicalScope: invite.historical_scope,
    historyCutoffAt,
    explicitItemIds: explicitIds,
  };
}

export async function approveMembership(db, actorOrOwnerUserId, {
  ownerUserId = null,
  projectId,
  memberUserId,
  nowIso = new Date().toISOString(),
}) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorOrOwnerUserId, {
    ownerUserId,
    projectId,
    capability: "admin",
  });
  if (!authz.allowed) {
    return { ok: false, error: authz.reason, status: authz.status };
  }

  const row = await db.prepare(
    "SELECT * FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
  ).bind(authz.ownerUserId, projectId, memberUserId).first();
  if (!row) return { ok: false, error: "membership_not_found", status: 404 };
  if (row.status === "revoked") return { ok: false, error: "membership_revoked", status: 409 };
  if (row.status === "active") return { ok: true, projectId, ownerUserId: authz.ownerUserId, memberUserId, status: "active" };
  // Activating a grant is as consequential as issuing it. Match createInvitation:
  // a restricted-history co-admin cannot grant a history they cannot themselves read.
  if (authz.role !== "owner" && authz.historicalScope !== "full_project") {
    return { ok: false, error: "insufficient_scope", status: 403 };
  }

  const approved = await db.prepare(`
    UPDATE imba_project_memberships
    SET status='active',
        history_cutoff_at = CASE WHEN historical_scope='from_join' AND COALESCE(julianday(history_cutoff_at),0)<julianday(?) THEN ? ELSE history_cutoff_at END,
        revision=revision+1,
        updated_at=?
    WHERE user_id=? AND project_id=? AND member_user_id=? AND status='pending_approval'
      AND revision=? AND grant_id IS ?
      AND ${grantAuthoritySQL}
  `).bind(nowIso, nowIso, nowIso, authz.ownerUserId, projectId, memberUserId, row.revision, row.grant_id ?? null,
    projectId, authz.ownerUserId, actorOrOwnerUserId).run();

  if (Number(approved?.meta?.changes ?? 0) === 0) {
    const current = await db.prepare("SELECT status, revision, grant_id FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?")
      .bind(authz.ownerUserId, projectId, memberUserId).first();
    if (!current) return { ok: false, error: "membership_not_found", status: 404 };
    if (current.status === "revoked") return { ok: false, error: "membership_revoked", status: 409 };
    if (current.status !== "active" || current.grant_id !== row.grant_id || Number(current.revision) !== Number(row.revision) + 1) {
      return { ok: false, error: "approval_conflict", status: 409 };
    }
  }

  return { ok: true, projectId, ownerUserId: authz.ownerUserId, memberUserId, status: "active" };
}

export async function changeMemberRole(db, actorUserId, {
  ownerUserId = null,
  projectId,
  memberUserId,
  role = null,
  historicalScope = null,
  historyCutoffAt = undefined,
  explicitItemIds = undefined,
  nowIso = new Date().toISOString(),
}) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "admin",
  });
  if (!authz.allowed) {
    return { ok: false, error: authz.reason, status: authz.status };
  }

  if (role !== null && role !== undefined) {
    if (role === "owner") return { ok: false, error: "use_transfer_project_ownership", status: 400 };
    if (!VALID_INVITE_ROLES.has(role)) return { ok: false, error: "invalid_role", status: 400 };
  }
  if (historicalScope !== null && historicalScope !== undefined) {
    if (!VALID_HISTORICAL_SCOPES.has(historicalScope)) return { ok: false, error: "invalid_historical_scope", status: 400 };
  }

  const canonicalOwner = authz.ownerUserId;
  if (memberUserId === canonicalOwner && authz.role !== "owner") {
    return { ok: false, error: "cannot_demote_owner", status: 403 };
  }

  // Scope changes decide what pre-join history a member can read. A co-admin must not widen
  // their own scope, and only an admin who can already see the whole project may set anyone's.
  const changesScope = (historicalScope !== null && historicalScope !== undefined)
    || historyCutoffAt !== undefined
    || explicitItemIds !== undefined;
  if (changesScope && authz.role !== "owner") {
    if (memberUserId === actorUserId) {
      return { ok: false, error: "cannot_change_own_scope", status: 403 };
    }
    if (authz.historicalScope !== "full_project") {
      return { ok: false, error: "insufficient_scope", status: 403 };
    }
  }

  const state = await inspectProjectAdminState(db, canonicalOwner, projectId, { targetUserId: memberUserId });
  const row = state.rowByMember.get(memberUserId);
  if (!row && memberUserId !== canonicalOwner) {
    return { ok: false, error: "membership_not_found", status: 404 };
  }
  if (row && row.status === "revoked") {
    return { ok: false, error: "membership_revoked", status: 409 };
  }

  const currentRole = row?.role ?? (memberUserId === canonicalOwner ? "owner" : null);
  const nextRole = role ?? currentRole;
  const isDemotingAdmin = ["owner", "admin"].includes(currentRole) && !["owner", "admin"].includes(nextRole);

  if (isDemotingAdmin && state.isTargetLastAdminWithOtherMembers) {
    return { ok: false, error: "last_admin_required", status: 409 };
  }
  if (memberUserId === canonicalOwner && isDemotingAdmin && state.otherActiveAdmins.length === 0) {
    return { ok: false, error: "last_admin_required", status: 409 };
  }

  // If the owner is self-demoting while another active admin exists, re-link project ownership to that surviving admin first.
  let effectiveOwner = canonicalOwner;
  if (memberUserId === canonicalOwner && isDemotingAdmin && state.otherActiveAdmins.length > 0) {
    const survivingAdmin = state.otherActiveAdmins[0];
    const transfer = await transferProjectOwnership(db, canonicalOwner, {
      ownerUserId: canonicalOwner,
      projectId,
      newOwnerUserId: survivingAdmin,
      previousOwnerRole: nextRole,
      nowIso,
    });
    if (!transfer.ok) return transfer;
    effectiveOwner = transfer.ownerUserId;
  }

  const updatedRow = await db.prepare(
    "SELECT * FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
  ).bind(effectiveOwner, projectId, memberUserId).first();
  if (!updatedRow) {
    // The canonical owner has no membership row of their own; their scope is always the full project.
    return { ok: false, error: "membership_not_found", status: 404 };
  }

  const nextScope = historicalScope ?? updatedRow.historical_scope;
  // A role edit cannot move a from-join boundary backwards.
  const floor = updatedRow.historical_scope === "from_join" && Number.isFinite(Date.parse(updatedRow.history_cutoff_at))
    ? updatedRow.history_cutoff_at : nowIso;
  const nextCutoff = nextScope === "from_join"
    ? (Date.parse(historyCutoffAt) > Date.parse(floor) ? String(historyCutoffAt) : floor)
    : null;
  const nextExplicitIds = explicitItemIds !== undefined
    ? parseExplicitItemIds(explicitItemIds)
    : parseExplicitItemIds(updatedRow.explicit_item_ids_json);
  const nextRev = Number(updatedRow.revision) + 1;

  const guardLastAdmin = ["owner", "admin"].includes(updatedRow.role) && !["owner", "admin"].includes(nextRole);
  const applied = await db.prepare(`
    UPDATE imba_project_memberships
    SET role=?, historical_scope=?, history_cutoff_at=?, explicit_item_ids_json=?,
        revision=?, updated_at=?
    WHERE user_id=? AND project_id=? AND member_user_id=?
    ${guardLastAdmin ? `AND ${OTHER_ACTIVE_ADMIN_SURVIVES}` : ""}
  `).bind(
    nextRole,
    nextScope,
    nextCutoff,
    JSON.stringify(nextExplicitIds),
    nextRev,
    nowIso,
    effectiveOwner,
    projectId,
    memberUserId,
    ...(guardLastAdmin ? otherActiveAdminArgs(effectiveOwner, projectId, memberUserId) : []),
  ).run();
  if (guardLastAdmin && Number(applied?.meta?.changes ?? 0) === 0) {
    return { ok: false, error: "last_admin_required", status: 409 };
  }

  await applyVersionedMutation(db, effectiveOwner, {
    scopeId: projectId,
    idempotencyKey: `membership_role:${projectId}:${memberUserId}:${nextRev}`,
    eventType: "membership_updated",
    payload: {
      projectId,
      memberUserId,
      role: nextRole,
      historicalScope: nextScope,
      historyCutoffAt: nextCutoff,
    },
    nowIso,
  });

  return {
    ok: true,
    projectId,
    ownerUserId: effectiveOwner,
    memberUserId,
    role: nextRole,
    historicalScope: nextScope,
    historyCutoffAt: nextCutoff,
    explicitItemIds: nextExplicitIds,
    revision: nextRev,
  };
}

export async function transferProjectOwnership(db, actorUserId, {
  ownerUserId = null,
  projectId,
  newOwnerUserId,
  previousOwnerRole = "admin",
  nowIso = new Date().toISOString(),
}) {
  if (!newOwnerUserId) return { ok: false, error: "new_owner_required", status: 400 };
  if (!["admin", "member"].includes(previousOwnerRole)) {
    return { ok: false, error: "invalid_role", status: 400 };
  }

  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "owner",
  });
  if (!authz.allowed) {
    return { ok: false, error: authz.reason, status: authz.status };
  }

  const currentOwner = authz.ownerUserId;
  if (newOwnerUserId === currentOwner) {
    return {
      ok: true,
      projectId,
      ownerUserId: currentOwner,
      previousOwnerUserId: currentOwner,
      newOwnerUserId,
    };
  }

  const targetRow = await db.prepare(
    "SELECT * FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
  ).bind(currentOwner, projectId, newOwnerUserId).first();
  if (!targetRow) return { ok: false, error: "target_member_not_found", status: 404 };
  if (targetRow.status !== "active") return { ok: false, error: `membership_${targetRow.status}`, status: 409 };

  const actorEmailRow = await db.prepare("SELECT email FROM account_emails WHERE user_id=? LIMIT 1")
    .bind(currentOwner).first();
  const actorEmail = actorEmailRow?.email ?? "";

  const conflicts = await detectRelinkSharedProjectConflicts(db, {
    projectId,
    fromOwnerUserId: currentOwner,
    toOwnerUserId: newOwnerUserId,
  });
  if (conflicts.length > 0) {
    return {
      ok: false,
      status: 409,
      error: "ownership_transfer_conflict",
      conflicts,
    };
  }

  const relinkStmts = await buildRelinkSharedProjectStatements(db, {
    projectId,
    fromOwnerUserId: currentOwner,
    toOwnerUserId: newOwnerUserId,
    nowIso,
  });

  await db.batch([
    ...relinkStmts,
    db.prepare(`
      UPDATE imba_project_memberships
      SET role='owner', historical_scope='full_project', history_cutoff_at=NULL,
          explicit_item_ids_json='[]', revision=revision+1, updated_at=?
      WHERE user_id=? AND project_id=? AND member_user_id=?
    `).bind(nowIso, newOwnerUserId, projectId, newOwnerUserId),
    db.prepare(`
      INSERT INTO imba_project_memberships (
        user_id, project_id, member_user_id, member_email, role, status,
        historical_scope, history_cutoff_at, explicit_item_ids_json,
        revision, updated_at, revoked_at
      ) VALUES (?, ?, ?, ?, ?, 'active', 'full_project', NULL, '[]', 1, ?, NULL)
      ON CONFLICT(user_id, project_id, member_user_id) DO UPDATE SET
        role = excluded.role,
        status = 'active',
        historical_scope = 'full_project',
        history_cutoff_at = NULL,
        explicit_item_ids_json = '[]',
        revision = imba_project_memberships.revision + 1,
        updated_at = excluded.updated_at,
        revoked_at = NULL
    `).bind(newOwnerUserId, projectId, currentOwner, actorEmail, previousOwnerRole, nowIso),
  ]);

  await applyVersionedMutation(db, newOwnerUserId, {
    scopeId: projectId,
    idempotencyKey: `ownership_transfer:${projectId}:${currentOwner}:${newOwnerUserId}:${nowIso}`,
    eventType: "ownership_transferred",
    payload: {
      projectId,
      previousOwnerUserId: currentOwner,
      newOwnerUserId,
      previousOwnerRole,
    },
    nowIso,
  });

  return {
    ok: true,
    projectId,
    ownerUserId: newOwnerUserId,
    previousOwnerUserId: currentOwner,
    newOwnerUserId,
    previousOwnerRole,
  };
}

async function relinkAndRevokeCurrentOwner(db, {
  projectId,
  currentOwner,
  survivingAdmin,
  existingRow = null,
  deletedBy = currentOwner,
  nowIso = new Date().toISOString(),
}) {
  const nextRev = existingRow ? Number(existingRow.revision) + 1 : 2;
  const emailRow = await db.prepare("SELECT email FROM account_emails WHERE user_id=? LIMIT 1")
    .bind(currentOwner).first();
  const actorEmail = existingRow?.member_email || emailRow?.email || "";

  const relinkStmts = await buildRelinkSharedProjectStatements(db, {
    projectId,
    fromOwnerUserId: currentOwner,
    toOwnerUserId: survivingAdmin,
    nowIso,
  });
  await db.batch([
    ...relinkStmts,
    db.prepare(`
      UPDATE imba_project_memberships
      SET role='owner', historical_scope='full_project', history_cutoff_at=NULL,
          explicit_item_ids_json='[]', revision=revision+1, updated_at=?
      WHERE user_id=? AND project_id=? AND member_user_id=?
    `).bind(nowIso, survivingAdmin, projectId, survivingAdmin),
    db.prepare(`
      INSERT INTO imba_project_memberships (
        user_id, project_id, member_user_id, member_email, role, status,
        historical_scope, history_cutoff_at, explicit_item_ids_json,
        revision, updated_at, revoked_at
      ) VALUES (?, ?, ?, ?, 'admin', 'revoked', 'full_project', NULL, '[]', ?, ?, ?)
      ON CONFLICT(user_id, project_id, member_user_id) DO UPDATE SET
        status = 'revoked',
        revoked_at = excluded.revoked_at,
        revision = MAX(imba_project_memberships.revision + 1, excluded.revision),
        updated_at = excluded.updated_at
    `).bind(survivingAdmin, projectId, currentOwner, actorEmail, nextRev, nowIso, nowIso),
    db.prepare(`
      INSERT INTO imba_sync_tombstones (user_id, scope_id, entity_type, entity_id, deleted_at, deleted_by, revision)
      VALUES (?, ?, 'membership', ?, ?, ?, ?)
      ON CONFLICT(user_id, scope_id, entity_type, entity_id) DO UPDATE SET
        deleted_at = excluded.deleted_at,
        deleted_by = excluded.deleted_by,
        revision = MAX(imba_sync_tombstones.revision, excluded.revision)
    `).bind(survivingAdmin, projectId, currentOwner, nowIso, deletedBy, nextRev),
  ]);

  return { effectiveOwner: survivingAdmin, nextRev };
}

export async function offboardMember(db, actorUserId, {
  ownerUserId = null,
  projectId,
  memberUserId = actorUserId,
  nowIso = new Date().toISOString(),
  nowMs = Date.now(),
}) {
  const targetMemberId = memberUserId || actorUserId;
  const isSelf = targetMemberId === actorUserId;
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: isSelf ? "read" : "admin",
  });
  if (!authz.allowed) {
    return {
      ok: false,
      error: authz.reason,
      status: authz.status,
      ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId } : {}),
    };
  }

  const canonicalOwner = authz.ownerUserId;
  if (targetMemberId === canonicalOwner && actorUserId !== canonicalOwner) {
    return { ok: false, error: "cannot_revoke_owner", status: 403 };
  }

  const state = await inspectProjectAdminState(db, canonicalOwner, projectId, { targetUserId: targetMemberId });
  if (state.isTargetLastAdminWithOtherMembers) {
    return { ok: false, error: "last_admin_required", status: 409 };
  }
  if (targetMemberId === canonicalOwner && state.otherActiveMembers.length === 0) {
    return { ok: false, error: "last_admin_required", status: 409 };
  }

  let effectiveOwner = canonicalOwner;
  let nextRev = 1;

  if (targetMemberId === canonicalOwner) {
    const survivingAdmin = state.otherActiveAdmins[0];
    if (!survivingAdmin) {
      return { ok: false, error: "last_admin_required", status: 409 };
    }
    const existingRow = state.rowByMember.get(targetMemberId) ?? null;
    const relinked = await relinkAndRevokeCurrentOwner(db, {
      projectId,
      currentOwner: canonicalOwner,
      survivingAdmin,
      existingRow,
      deletedBy: actorUserId,
      nowIso,
    });
    effectiveOwner = relinked.effectiveOwner;
    nextRev = relinked.nextRev;
  } else {
    const row = await db.prepare(
      "SELECT * FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
    ).bind(canonicalOwner, projectId, targetMemberId).first();
    if (!row) return { ok: false, error: "membership_not_found", status: 404 };

    nextRev = Number(row.revision) + 1;
    const guardLastAdmin = ["owner", "admin"].includes(row.role);
    const [applied] = await db.batch([
      db.prepare(`
        UPDATE imba_project_memberships SET status='revoked', revoked_at=?, revision=?, updated_at=?
        WHERE user_id=? AND project_id=? AND member_user_id=?
        ${guardLastAdmin ? `AND ${OTHER_ACTIVE_ADMIN_SURVIVES}` : ""}
      `).bind(nowIso, nextRev, nowIso, canonicalOwner, projectId, targetMemberId,
        ...(guardLastAdmin ? otherActiveAdminArgs(canonicalOwner, projectId, targetMemberId) : [])),
      // Only if the revocation landed. A tombstone is read as "revoked" by every later check, so
      // writing one for a member who is still active would lock them out of a project they are in.
      db.prepare(`
        INSERT INTO imba_sync_tombstones (user_id, scope_id, entity_type, entity_id, deleted_at, deleted_by, revision)
        SELECT ?, ?, 'membership', ?, ?, ?, ?
        WHERE EXISTS (SELECT 1 FROM imba_project_memberships
                      WHERE user_id=? AND project_id=? AND member_user_id=? AND status='revoked')
        ON CONFLICT(user_id, scope_id, entity_type, entity_id) DO UPDATE SET
          deleted_at = excluded.deleted_at,
          deleted_by = excluded.deleted_by,
          revision = MAX(imba_sync_tombstones.revision, excluded.revision)
      `).bind(canonicalOwner, projectId, targetMemberId, nowIso, actorUserId, nextRev,
        canonicalOwner, projectId, targetMemberId),
    ]);
    // Refused before any share or binding is revoked, so a blocked offboarding changes nothing.
    if (guardLastAdmin && Number(applied?.meta?.changes ?? 0) === 0) {
      return { ok: false, error: "last_admin_required", status: 409 };
    }
  }

  // Revoke public `/s/<token>` shares created by the departing user for meetings
  // associated with shared publications of this project, while preserving their own meetings
  // and preserving all team publications/decisions/evidence intact.
  const { results: pubRows } = await db.prepare(
    "SELECT DISTINCT meeting_id FROM imba_publications WHERE user_id=? AND project_id=?"
  ).bind(effectiveOwner, projectId).all();
  const revokedShareTokens = await revokeSharesForOffboardedMember(db, {
    departingUserId: targetMemberId,
    meetingIds: (pubRows ?? []).map(r => r.meeting_id),
    nowMs,
  });

  // Revoke departing user's per-user source bindings for this project without deleting shared team evidence.
  await db.batch([
    db.prepare(
      "UPDATE imba_source_bindings SET state='revoked', credential_ref=NULL, revoked_at=?, revision=revision+1 WHERE user_id=? AND project_id=? AND revoked_at IS NULL"
    ).bind(nowIso, targetMemberId, projectId),
    db.prepare(`
      UPDATE imba_source_evidence SET revoked_at=?
      WHERE user_id=? AND project_id=? AND revoked_at IS NULL
        AND binding_id IN (SELECT id FROM imba_source_bindings WHERE user_id=? AND project_id=? AND state='revoked')
    `).bind(nowIso, targetMemberId, projectId, targetMemberId, projectId),
  ]);

  await applyVersionedMutation(db, effectiveOwner, {
    scopeId: projectId,
    idempotencyKey: `membership_offboard:${projectId}:${targetMemberId}:${nextRev}`,
    eventType: "membership_revoked",
    payload: {
      projectId,
      revokedProjectId: projectId,
      memberUserId: targetMemberId,
      purgeCaches: true,
      revokedShareTokens,
      ...(isSelf ? { leftBySelf: true } : {}),
    },
    revision: nextRev,
    nowIso,
  });

  return {
    ok: true,
    projectId,
    ownerUserId: effectiveOwner,
    memberUserId: targetMemberId,
    status: "revoked",
    revision: nextRev,
    purgeCaches: true,
    revokedProjectId: projectId,
    revokedShareTokens,
  };
}

export async function revokeMembership(db, actorOrOwnerUserId, {
  ownerUserId = null,
  projectId,
  memberUserId,
  actorUserId = null,
  nowIso = new Date().toISOString(),
  nowMs = Date.now(),
}) {
  return offboardMember(db, actorUserId ?? actorOrOwnerUserId, {
    ownerUserId,
    projectId,
    memberUserId,
    nowIso,
    nowMs,
  });
}

export async function leaveProject(db, actorUserId, {
  ownerUserId = null,
  projectId,
  nowIso = new Date().toISOString(),
  nowMs = Date.now(),
}) {
  return offboardMember(db, actorUserId, {
    ownerUserId,
    projectId,
    memberUserId: actorUserId,
    nowIso,
    nowMs,
  });
}

export async function assertProjectAccess(db, actorUserId, { ownerUserId = null, projectId, capability = "read" }) {
  return resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability,
  });
}

export async function upsertSourceBinding(db, ownerUserId, {
  id = randomUUID(),
  projectId = null,
  adapter,
  externalResourceId,
  scope,
  credentialRef = null,
  state = "ready",
  coverage = {},
  cursor = null,
  nowIso = new Date().toISOString(),
}) {
  // Never store raw bearer tokens or OAuth secrets inside source bindings.
  if (credentialRef && /^(ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|ya29\.|Bearer\s|Basic\s|Authorization:|sk-|eyJ|xox[bp]-|AIza)/i.test(credentialRef)) {
    throw new Error("raw_secret_not_allowed_in_source_binding");
  }
  const saved = await db.prepare(`
    INSERT INTO imba_source_bindings (
      user_id, id, project_id, adapter, external_resource_id, scope,
      credential_ref, state, coverage_json, cursor, last_sync_at, revision, revoked_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, NULL)
    ON CONFLICT(user_id, id) DO UPDATE SET
      project_id = excluded.project_id,
      scope = excluded.scope,
      credential_ref = excluded.credential_ref,
      state = excluded.state,
      coverage_json = excluded.coverage_json,
      cursor = COALESCE(excluded.cursor, imba_source_bindings.cursor),
      last_sync_at = excluded.last_sync_at,
      revision = imba_source_bindings.revision + 1,
      revoked_at = NULL
    RETURNING revision
  `).bind(ownerUserId, id, projectId, adapter, externalResourceId, scope, credentialRef, state, JSON.stringify(coverage), cursor, nowIso).first();

  return { id, projectId, adapter, externalResourceId, scope, state, coverage, cursor, revision: saved.revision };
}

export async function revokeSourceBinding(db, ownerUserId, bindingId, nowIso = new Date().toISOString()) {
  const existing = await db.prepare("SELECT * FROM imba_source_bindings WHERE user_id=? AND id=?").bind(ownerUserId, bindingId).first();
  if (!existing) return { ok: false, error: "binding_not_found" };
  const [updated] = await db.batch([
    db.prepare(
      "UPDATE imba_source_bindings SET state='revoked', credential_ref=NULL, revoked_at=?, revision=revision+1 WHERE user_id=? AND id=? RETURNING revision"
    ).bind(nowIso, ownerUserId, bindingId),
    db.prepare("UPDATE imba_source_evidence SET revoked_at=? WHERE user_id=? AND binding_id=? AND revoked_at IS NULL")
      .bind(nowIso, ownerUserId, bindingId),
  ]);
  if (!updated.results?.length) return { ok: false, error: "binding_not_found" };
  return { ok: true, id: bindingId, state: "revoked", revision: updated.results[0].revision };
}
