import { createHash, randomUUID } from "node:crypto";
import { applyVersionedMutation, isTombstoned } from "./imba-sync.mjs";

const VALID_ROLES = new Set(["owner", "admin", "member", "guest"]);
const VALID_INVITE_ROLES = new Set(["admin", "member", "guest"]);
const VALID_HISTORICAL_SCOPES = new Set(["from_join", "explicit_subset", "full_project"]);

function hashToken(token) {
  return createHash("sha256").update(String(token ?? "")).digest("hex");
}

function normalizeEmail(email) {
  return String(email ?? "").trim().toLowerCase();
}

export async function createInvitation(db, ownerUserId, {
  projectId,
  targetEmail,
  role = "member",
  historicalScope = "from_join",
  requiresApproval = false,
  ttlMs = 7 * 24 * 3600 * 1000,
  nowMs = Date.now(),
}) {
  const email = normalizeEmail(targetEmail);
  if (!email || !email.includes("@")) throw new Error("invalid_target_email");
  if (!VALID_INVITE_ROLES.has(role)) throw new Error("invalid_role");
  if (!VALID_HISTORICAL_SCOPES.has(historicalScope)) throw new Error("invalid_historical_scope");

  const project = await db.prepare("SELECT id FROM account_projects WHERE user_id=? AND id=?").bind(ownerUserId, projectId).first();
  if (!project) throw new Error("project_not_found");

  const id = randomUUID();
  const rawToken = randomUUID() + "-" + randomUUID();
  const tokenHash = hashToken(rawToken);
  const expiresAt = nowMs + Math.max(1_000, ttlMs);

  await db.prepare(`
    INSERT INTO imba_project_invitations (
      user_id, id, project_id, target_email, role, token_hash,
      historical_scope, requires_approval, expires_at, created_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `).bind(ownerUserId, id, projectId, email, role, tokenHash, historicalScope, requiresApproval ? 1 : 0, expiresAt, nowMs).run();

  return { invitationId: id, token: rawToken, projectId, targetEmail: email, role, historicalScope, requiresApproval, expiresAt };
}

export async function acceptInvitation(db, {
  token,
  acceptingUserId,
  verifiedEmail,
  nowMs = Date.now(),
}) {
  const email = normalizeEmail(verifiedEmail);
  const tokenHash = hashToken(token);
  const invite = await db.prepare("SELECT * FROM imba_project_invitations WHERE token_hash=?").bind(tokenHash).first();
  if (!invite) return { ok: false, error: "invalid_invitation" };
  if (invite.revoked_at != null) return { ok: false, error: "invitation_revoked" };
  if (invite.consumed_at != null) return { ok: false, error: "invitation_already_consumed" };
  if (nowMs > invite.expires_at) return { ok: false, error: "invitation_expired" };
  if (normalizeEmail(invite.target_email) !== email) return { ok: false, error: "recipient_mismatch" };

  if (await isTombstoned(db, invite.user_id, invite.project_id, "membership", acceptingUserId)) {
    // Explicit re-invite creates a fresh membership only if not currently blocked; still mark invite consumed safely.
  }

  const status = invite.requires_approval === 1 ? "pending_approval" : "active";
  const nowIso = new Date(nowMs).toISOString();
  const idempotencyKey = `invite_accept:${invite.id}:${acceptingUserId}`;

  await db.batch([
    db.prepare("UPDATE imba_project_invitations SET consumed_at=?, consumed_by_user_id=? WHERE id=? AND consumed_at IS NULL")
      .bind(nowMs, acceptingUserId, invite.id),
    db.prepare(`
      INSERT INTO imba_project_memberships (
        user_id, project_id, member_user_id, member_email, role, status,
        historical_scope, revision, updated_at, revoked_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, NULL)
      ON CONFLICT(user_id, project_id, member_user_id) DO UPDATE SET
        member_email = excluded.member_email,
        role = excluded.role,
        status = excluded.status,
        historical_scope = excluded.historical_scope,
        revision = imba_project_memberships.revision + 1,
        updated_at = excluded.updated_at,
        revoked_at = NULL
    `).bind(invite.user_id, invite.project_id, acceptingUserId, email, invite.role, status, invite.historical_scope, nowIso),
  ]);

  await applyVersionedMutation(db, invite.user_id, {
    scopeId: invite.project_id,
    idempotencyKey,
    eventType: "membership_joined",
    payload: { projectId: invite.project_id, memberUserId: acceptingUserId, role: invite.role, status, historicalScope: invite.historical_scope },
    nowIso,
  });

  return {
    ok: true,
    ownerUserId: invite.user_id,
    projectId: invite.project_id,
    memberUserId: acceptingUserId,
    role: invite.role,
    status,
    historicalScope: invite.historical_scope,
  };
}

export async function approveMembership(db, ownerUserId, { projectId, memberUserId, nowIso = new Date().toISOString() }) {
  const row = await db.prepare(
    "SELECT * FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
  ).bind(ownerUserId, projectId, memberUserId).first();
  if (!row) return { ok: false, error: "membership_not_found" };
  if (row.status === "revoked") return { ok: false, error: "membership_revoked" };

  await db.prepare(
    "UPDATE imba_project_memberships SET status='active', revision=revision+1, updated_at=? WHERE user_id=? AND project_id=? AND member_user_id=?"
  ).bind(nowIso, ownerUserId, projectId, memberUserId).run();

  return { ok: true, projectId, memberUserId, status: "active" };
}

export async function revokeMembership(db, ownerUserId, { projectId, memberUserId, nowIso = new Date().toISOString() }) {
  const row = await db.prepare(
    "SELECT * FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
  ).bind(ownerUserId, projectId, memberUserId).first();
  if (!row) return { ok: false, error: "membership_not_found" };

  const nextRev = Number(row.revision) + 1;
  await db.batch([
    db.prepare(
      "UPDATE imba_project_memberships SET status='revoked', revoked_at=?, revision=?, updated_at=? WHERE user_id=? AND project_id=? AND member_user_id=?"
    ).bind(nowIso, nextRev, nowIso, ownerUserId, projectId, memberUserId),
    db.prepare(`
      INSERT INTO imba_sync_tombstones (user_id, scope_id, entity_type, entity_id, deleted_at, deleted_by, revision)
      VALUES (?, ?, 'membership', ?, ?, ?, ?)
      ON CONFLICT(user_id, scope_id, entity_type, entity_id) DO UPDATE SET
        deleted_at = excluded.deleted_at,
        deleted_by = excluded.deleted_by,
        revision = MAX(imba_sync_tombstones.revision, excluded.revision)
    `).bind(ownerUserId, projectId, memberUserId, nowIso, ownerUserId, nextRev),
  ]);

  await applyVersionedMutation(db, ownerUserId, {
    scopeId: projectId,
    idempotencyKey: `membership_revoke:${projectId}:${memberUserId}:${nextRev}`,
    eventType: "membership_revoked",
    payload: { projectId, memberUserId, purgeCaches: true },
    revision: nextRev,
    nowIso,
  });

  return { ok: true, projectId, memberUserId, status: "revoked", revision: nextRev };
}

export async function assertProjectAccess(db, actorUserId, { ownerUserId, projectId, capability = "read" }) {
  if (actorUserId === ownerUserId) {
    const owned = await db.prepare("SELECT id FROM account_projects WHERE user_id=? AND id=?").bind(ownerUserId, projectId).first();
    if (!owned) return { allowed: false, reason: "project_not_found" };
    return { allowed: true, role: "owner", historicalScope: "full_project" };
  }

  if (await isTombstoned(db, ownerUserId, projectId, "membership", actorUserId)) {
    return { allowed: false, reason: "membership_revoked" };
  }

  const membership = await db.prepare(
    "SELECT role, status, historical_scope FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
  ).bind(ownerUserId, projectId, actorUserId).first();

  if (!membership) return { allowed: false, reason: "not_a_member" };
  if (membership.status !== "active") return { allowed: false, reason: `membership_${membership.status}` };
  if (!VALID_ROLES.has(membership.role)) return { allowed: false, reason: "invalid_role" };
  if (capability === "publish" && !["owner", "admin"].includes(membership.role)) {
    return { allowed: false, reason: "insufficient_role" };
  }
  if (capability === "write" && membership.role === "guest") {
    return { allowed: false, reason: "guest_read_only" };
  }
  return { allowed: true, role: membership.role, historicalScope: membership.historical_scope };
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
