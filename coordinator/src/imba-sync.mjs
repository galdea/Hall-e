import { createHash, randomUUID } from "node:crypto";
import { ensureImbaSchema, resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";

export async function isTombstoned(db, userId, scopeId, entityType, entityId) {
  await ensureImbaSchema(db);
  const row = await db.prepare(
    "SELECT revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type=? AND entity_id=?"
  ).bind(userId, scopeId, entityType, entityId).first();
  return Boolean(row);
}

/**
 * Atomically writes a tombstone and an outbox invalidation event so stale offline devices
 * cannot resurrect deleted items upon reconnect.
 */
export async function recordTombstone(db, userId, {
  scopeId,
  entityType,
  entityId,
  deletedBy = userId,
  actorUserId = deletedBy,
  revision = 1,
  nowIso = new Date().toISOString(),
}) {
  if (entityType === "membership") {
    // Membership revocation is written only by the admin-gated membership code paths.
    return { tombstoned: false, applied: false, error: "membership_tombstone_forbidden", status: 403 };
  }
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId: userId,
    projectId: scopeId,
    capability: "write",
  });
  if (!authz.allowed) {
    return { tombstoned: false, applied: false, error: authz.reason, status: authz.status };
  }

  const resolvedOwner = authz.ownerUserId;
  const outboxId = randomUUID();
  const idempotencyKey = `tombstone:${scopeId}:${entityType}:${entityId}:r${revision}`;

  await db.batch([
    db.prepare(`
      INSERT INTO imba_sync_tombstones (user_id, scope_id, entity_type, entity_id, deleted_at, deleted_by, revision)
      VALUES (?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(user_id, scope_id, entity_type, entity_id) DO UPDATE SET
        deleted_at = excluded.deleted_at,
        deleted_by = excluded.deleted_by,
        revision = MAX(imba_sync_tombstones.revision, excluded.revision)
    `).bind(resolvedOwner, scopeId, entityType, entityId, nowIso, deletedBy, revision),
    db.prepare(`
      INSERT INTO imba_sync_outbox (user_id, id, scope_id, idempotency_key, event_type, payload_json, revision, created_at)
      VALUES (?, ?, ?, ?, 'entity_tombstoned', ?, ?, ?)
      ON CONFLICT(idempotency_key) DO NOTHING
    `).bind(resolvedOwner, outboxId, scopeId, idempotencyKey, JSON.stringify({ entityType, entityId, revision }), revision, nowIso),
  ]);

  return { tombstoned: true, entityType, entityId, revision };
}

/**
 * Records an idempotent outbox mutation. Duplicate replays with the same idempotencyKey
 * return `{ deduplicated: true }` without creating duplicate events.
 */
export async function applyVersionedMutation(db, userId, {
  scopeId,
  idempotencyKey,
  eventType,
  payload,
  revision = null,
  entityType = null,
  entityId = null,
  actorUserId = userId,
  nowIso = new Date().toISOString(),
}) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId: userId,
    projectId: scopeId,
    capability: "write",
  });
  if (!authz.allowed) {
    return { applied: false, error: authz.reason, rejectedReason: authz.reason, status: authz.status };
  }

  const resolvedOwner = authz.ownerUserId;
  if (entityType && entityId && await isTombstoned(db, resolvedOwner, scopeId, entityType, entityId)) {
    return { applied: false, rejectedReason: "tombstoned_anti_resurrection" };
  }

  const existing = await db.prepare(
    "SELECT id, revision, event_type FROM imba_sync_outbox WHERE user_id=? AND idempotency_key=?"
  ).bind(resolvedOwner, idempotencyKey).first();
  if (existing) {
    return { applied: true, deduplicated: true, outboxId: existing.id, revision: existing.revision };
  }

  const maxRow = await db.prepare(
    "SELECT COALESCE(MAX(revision), 0) AS max_rev FROM imba_sync_outbox WHERE user_id=? AND scope_id=?"
  ).bind(resolvedOwner, scopeId).first();
  const nextRevision = revision ?? (Number(maxRow?.max_rev ?? 0) + 1);
  const outboxId = randomUUID();

  await db.prepare(`
    INSERT INTO imba_sync_outbox (user_id, id, scope_id, idempotency_key, event_type, payload_json, revision, created_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  `).bind(resolvedOwner, outboxId, scopeId, idempotencyKey, eventType, JSON.stringify(payload ?? {}), nextRevision, nowIso).run();

  return { applied: true, deduplicated: false, outboxId, revision: nextRevision };
}

export async function pullOutboxSince(db, actorUserId, scopeId, sinceRevision = 0, { ownerUserId = null, limit = null } = {}) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId: scopeId,
    capability: "read",
  });
  if (!authz.allowed) {
    return {
      ok: false,
      error: authz.reason,
      ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId: scopeId } : {}),
      status: authz.status,
      scopeId,
      sinceRevision,
      latestRevision: sinceRevision,
      hasMore: false,
      events: [],
      tombstones: [],
    };
  }

  const resolvedOwner = authz.ownerUserId;
  const { results: allRawEvents } = await db.prepare(
    "SELECT id, event_type, payload_json, revision, created_at, acked_at FROM imba_sync_outbox WHERE user_id=? AND scope_id=? AND revision > ? ORDER BY revision ASC"
  ).bind(resolvedOwner, scopeId, sinceRevision).all();

  const boundedLimit = Number.isSafeInteger(limit) && limit > 0 ? Math.min(limit, 500) : null;
  const hasMore = boundedLimit !== null && allRawEvents.length > boundedLimit;
  const rawEvents = hasMore ? allRawEvents.slice(0, boundedLimit) : allRawEvents;
  const maxEventRev = rawEvents.reduce((acc, row) => Math.max(acc, Number(row.revision)), sinceRevision);

  const { results: rawTombstones } = await db.prepare(
    hasMore
      ? "SELECT entity_type, entity_id, deleted_at, revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND revision > ? AND revision <= ? ORDER BY revision ASC"
      : "SELECT entity_type, entity_id, deleted_at, revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND revision > ? ORDER BY revision ASC"
  ).bind(...(hasMore ? [resolvedOwner, scopeId, sinceRevision, maxEventRev] : [resolvedOwner, scopeId, sinceRevision])).all();

  const parsedEvents = rawEvents.map(e => ({ ...e, payload: JSON.parse(e.payload_json) }));
  const events = authz.filterOutboxEvents(parsedEvents).filter(event =>
    // Current authorization wins over the old revocation notification for a replaced grant.
    event.event_type !== "membership_revoked" || event.payload?.memberUserId !== actorUserId
  );
  const tombstones = rawTombstones.filter(tb => authz.canAccessItem({
    entityId: tb.entity_id,
    id: tb.entity_id,
    timestamp: tb.deleted_at,
  }));

  const latestRevision = rawTombstones.reduce((acc, row) => Math.max(acc, Number(row.revision)), maxEventRev);
  return {
    ok: true,
    scopeId,
    ownerUserId: resolvedOwner,
    historicalScope: authz.historicalScope,
    ...(actorUserId === resolvedOwner ? {} : {
      // A cache may outlive both a scope change and an offboard/reinvite while the device is offline.
      cacheGrantVersion: cacheGrantVersion(authz, actorUserId),
    }),
    sinceRevision,
    latestRevision,
    hasMore,
    nextSinceRevision: latestRevision,
    events,
    tombstones,
  };
}

export async function ackOutboxUpTo(db, actorUserId, scopeId, {
  ownerUserId = null,
  upToRevision,
  nowIso = new Date().toISOString(),
}) {
  if (!Number.isSafeInteger(upToRevision) || upToRevision < 0) {
    return { ok: false, status: 400, error: "invalid_revision" };
  }
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId: scopeId,
    capability: "read",
  });
  if (!authz.allowed) {
    return { ok: false, status: authz.status, error: authz.reason };
  }
  const res = await db.prepare(
    "UPDATE imba_sync_outbox SET acked_at = COALESCE(acked_at, ?) WHERE user_id=? AND scope_id=? AND revision <= ? AND acked_at IS NULL"
  ).bind(nowIso, authz.ownerUserId, scopeId, upToRevision).run();
  return {
    ok: true,
    scopeId,
    ownerUserId: authz.ownerUserId,
    upToRevision,
    ackedCount: Number(res.meta?.changes ?? 0),
    ackedAt: nowIso,
  };
}

// List and sync must invalidate exactly the same cached grant.
export function cacheGrantVersion(authz, actorUserId) {
  return createHash("sha256").update(JSON.stringify([
    authz.ownerUserId, authz.project.id, actorUserId, authz.grantId, authz.role, authz.historicalScope,
    authz.historyCutoffAt, [...authz.explicitItemIdSet].sort(),
  ])).digest("hex");
}
