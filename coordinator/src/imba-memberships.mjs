import { createHash, randomUUID } from "node:crypto";
import { revokeSharesForOffboardedMember } from "./account-shares.mjs";
import {
  buildRelinkSharedProjectStatements,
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

export async function createInvitation(db, actorOrOwnerUserId, {
  ownerUserId = null,
  projectId,
  targetEmail,
  role = "member",
  historicalScope = "from_join",
  historyCutoffAt = null,
  explicitItemIds = [],
  requiresApproval = false,
  ttlMs = INVITATION_MAX_TTL_MS,
  inviterEmail = null,
  nowMs = Date.now(),
}) {
  await ensureImbaSchema(db);
  const email = normalizeEmail(targetEmail);
  if (!email || !email.includes("@")) throw new Error("invalid_target_email");
  if (!VALID_INVITE_ROLES.has(role)) throw new Error("invalid_role");
  if (!VALID_HISTORICAL_SCOPES.has(historicalScope)) throw new Error("invalid_historical_scope");

  const authz = await resolveAuthorizedProjectCorpus(db, actorOrOwnerUserId, {
    ownerUserId,
    projectId,
    capability: "admin",
  });
  if (!authz.allowed) {
    throw new Error(authz.reason || "project_not_found");
  }
  // An invitation is a grant: a co-admin who cannot see the whole project must not be able to hand
  // out (or, by inviting a second account, obtain) more history than they can read themselves.
  if (authz.role !== "owner" && authz.historicalScope !== "full_project") {
    throw new Error("insufficient_scope");
  }

  const resolvedOwner = authz.ownerUserId;
  const nowIso = new Date(nowMs).toISOString();
  await ensureSharedProjectRecord(db, resolvedOwner, projectId, {
    name: authz.project.name,
    createdByUserId: resolvedOwner,
    nowIso,
  });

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

  const normalizedExplicitIds = parseExplicitItemIds(explicitItemIds);
  const normalizedCutoff = historyCutoffAt ? String(historyCutoffAt) : null;

  const id = randomUUID();
  const rawToken = newInvitationToken();
  const tokenHash = hashToken(rawToken);
  const expiresAt = nowMs + invitationLifetimeMs(ttlMs);

  // One live invitation per address and project: a new one replaces the previous one, whose link
  // stops working. Both writes are one transaction, so the address is never left with two live
  // links or, if the insert fails, with none.
  await db.batch([
    db.prepare(`
      UPDATE imba_project_invitations SET revoked_at=?
      WHERE user_id=? AND project_id=? AND target_email=?
        AND consumed_at IS NULL AND revoked_at IS NULL
    `).bind(nowMs, resolvedOwner, projectId, email),
    db.prepare(`
      INSERT INTO imba_project_invitations (
        user_id, id, project_id, target_email, role, token_hash,
        historical_scope, history_cutoff_at, explicit_item_ids_json,
        requires_approval, expires_at, created_at, invited_by_user_id, invited_by_email
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
      actorOrOwnerUserId,
      invitedByEmail,
    ),
  ]);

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
  if (existing && existing.status === "active") return { ok: false, error: "already_member" };

  const tombstone = await db.prepare(
    "SELECT deleted_at, revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=?"
  ).bind(canonicalOwner, invite.project_id, acceptingUserId).first();
  if (tombstone) {
    const tombMs = Date.parse(String(tombstone.deleted_at ?? ""));
    if (Number.isFinite(tombMs) && invite.created_at < tombMs) {
      return { ok: false, error: "membership_revoked" };
    }
  }

  const status = invite.requires_approval === 1 ? "pending_approval" : "active";
  const nowIso = new Date(nowMs).toISOString();
  const historyCutoffAt = invite.historical_scope === "from_join"
    ? (invite.history_cutoff_at || nowIso)
    : (invite.history_cutoff_at || null);
  const explicitIds = parseExplicitItemIds(invite.explicit_item_ids_json);
  const explicitIdsJson = JSON.stringify(explicitIds);
  const initialRevision = tombstone ? Number(tombstone.revision) + 1 : 1;
  const idempotencyKey = `invite_accept:${invite.id}:${acceptingUserId}`;

  await ensureSharedProjectRecord(db, canonicalOwner, invite.project_id, { nowIso });

  // One invitation grants one membership. The read above is advisory: two accepts of the same token
  // can both pass it, so the UPDATE is the only thing that decides, and everything after it is
  // conditional on this call being the one that consumed the invitation. `revoked_at IS NULL` is
  // re-checked here too, because a revoke can land between the read and this write.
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
    db.prepare(`UPDATE imba_project_invitations SET consumed_at=?, consumed_by_user_id=? WHERE user_id=? AND id=?${sameToken} AND consumed_at IS NULL AND revoked_at IS NULL`)
      .bind(nowMs, acceptingUserId, invite.user_id, invite.id, ...(invitationId ? [] : [invite.token_hash])),
  ];
  if (tombstone) {
    batchStatements.push(
      db.prepare(`DELETE FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=? AND ${consumedByThisCall}`)
        .bind(canonicalOwner, invite.project_id, acceptingUserId, ...consumedArgs)
    );
  }
  batchStatements.push(
    db.prepare(`
      INSERT INTO imba_project_memberships (
        user_id, project_id, member_user_id, member_email, role, status,
        historical_scope, history_cutoff_at, explicit_item_ids_json,
        revision, updated_at, revoked_at
      )
      SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL WHERE ${consumedByThisCall}
      ON CONFLICT(user_id, project_id, member_user_id) DO UPDATE SET
        member_email = excluded.member_email,
        role = excluded.role,
        status = excluded.status,
        historical_scope = excluded.historical_scope,
        history_cutoff_at = excluded.history_cutoff_at,
        explicit_item_ids_json = excluded.explicit_item_ids_json,
        revision = MAX(imba_project_memberships.revision + 1, excluded.revision),
        updated_at = excluded.updated_at,
        revoked_at = NULL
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
      initialRevision,
      nowIso,
      ...consumedArgs,
    )
  );
  const [consumed] = await db.batch(batchStatements);
  if (Number(consumed?.meta?.changes ?? 0) === 0) {
    // Lost a race. If the link was rotated (or the row removed) in between, this token no longer
    // names an invitation at all, which is what any later use of it will be told.
    const current = await db.prepare("SELECT token_hash FROM imba_project_invitations WHERE user_id=? AND id=?")
      .bind(invite.user_id, invite.id).first();
    if (!current || (!invitationId && current.token_hash !== invite.token_hash)) {
      return { ok: false, error: "invalid_invitation" };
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

  await db.prepare(`
    UPDATE imba_project_memberships
    SET status='active',
        history_cutoff_at = CASE WHEN historical_scope='from_join' AND history_cutoff_at IS NULL THEN ? ELSE history_cutoff_at END,
        revision=revision+1,
        updated_at=?
    WHERE user_id=? AND project_id=? AND member_user_id=?
  `).bind(nowIso, nowIso, authz.ownerUserId, projectId, memberUserId).run();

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
  const nextCutoff = historyCutoffAt !== undefined
    ? (historyCutoffAt ? String(historyCutoffAt) : null)
    : (nextScope === "from_join" ? (updatedRow.history_cutoff_at || nowIso) : updatedRow.history_cutoff_at);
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
  await db.prepare(
    "UPDATE imba_source_bindings SET state='revoked', credential_ref=NULL, revoked_at=?, revision=revision+1 WHERE user_id=? AND project_id=? AND revoked_at IS NULL"
  ).bind(nowIso, targetMemberId, projectId).run();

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
  if (credentialRef && /^(ghp_|gho_|ya29\.|Bearer\s|sk-|eyJ)/i.test(credentialRef)) {
    throw new Error("raw_secret_not_allowed_in_source_binding");
  }
  const existing = await db.prepare("SELECT revision FROM imba_source_bindings WHERE user_id=? AND id=?").bind(ownerUserId, id).first();
  const revision = existing ? Number(existing.revision) + 1 : 1;

  await db.prepare(`
    INSERT INTO imba_source_bindings (
      user_id, id, project_id, adapter, external_resource_id, scope,
      credential_ref, state, coverage_json, cursor, last_sync_at, revision, revoked_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
    ON CONFLICT(user_id, id) DO UPDATE SET
      project_id = excluded.project_id,
      scope = excluded.scope,
      credential_ref = excluded.credential_ref,
      state = excluded.state,
      coverage_json = excluded.coverage_json,
      cursor = COALESCE(excluded.cursor, imba_source_bindings.cursor),
      last_sync_at = excluded.last_sync_at,
      revision = excluded.revision,
      revoked_at = NULL
  `).bind(ownerUserId, id, projectId, adapter, externalResourceId, scope, credentialRef, state, JSON.stringify(coverage), cursor, nowIso, revision).run();

  return { id, projectId, adapter, externalResourceId, scope, state, coverage, cursor, revision };
}

export async function revokeSourceBinding(db, ownerUserId, bindingId, nowIso = new Date().toISOString()) {
  const existing = await db.prepare("SELECT * FROM imba_source_bindings WHERE user_id=? AND id=?").bind(ownerUserId, bindingId).first();
  if (!existing) return { ok: false, error: "binding_not_found" };
  const nextRev = Number(existing.revision) + 1;
  await db.batch([
    db.prepare(
      "UPDATE imba_source_bindings SET state='revoked', credential_ref=NULL, revoked_at=?, revision=? WHERE user_id=? AND id=?"
    ).bind(nowIso, nextRev, ownerUserId, bindingId),
    db.prepare("UPDATE imba_source_evidence SET revoked_at=? WHERE user_id=? AND binding_id=? AND revoked_at IS NULL")
      .bind(nowIso, ownerUserId, bindingId),
  ]);
  return { ok: true, id: bindingId, state: "revoked", revision: nextRev };
}
