import { randomUUID } from "node:crypto";

export async function isTombstoned(db, userId, scopeId, entityType, entityId) {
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
  revision = 1,
  nowIso = new Date().toISOString(),
}) {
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
    `).bind(userId, scopeId, entityType, entityId, nowIso, deletedBy, revision),
    db.prepare(`
      INSERT INTO imba_sync_outbox (user_id, id, scope_id, idempotency_key, event_type, payload_json, revision, created_at)
      VALUES (?, ?, ?, ?, 'entity_tombstoned', ?, ?, ?)
      ON CONFLICT(idempotency_key) DO NOTHING
    `).bind(userId, outboxId, scopeId, idempotencyKey, JSON.stringify({ entityType, entityId, revision }), revision, nowIso),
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
  nowIso = new Date().toISOString(),
}) {
  if (entityType && entityId && await isTombstoned(db, userId, scopeId, entityType, entityId)) {
    return { applied: false, rejectedReason: "tombstoned_anti_resurrection" };
  }

  const existing = await db.prepare(
    "SELECT id, revision, event_type FROM imba_sync_outbox WHERE user_id=? AND idempotency_key=?"
  ).bind(userId, idempotencyKey).first();
  if (existing) {
    return { applied: true, deduplicated: true, outboxId: existing.id, revision: existing.revision };
  }

  const maxRow = await db.prepare(
    "SELECT COALESCE(MAX(revision), 0) AS max_rev FROM imba_sync_outbox WHERE user_id=? AND scope_id=?"
  ).bind(userId, scopeId).first();
  const nextRevision = revision ?? (Number(maxRow?.max_rev ?? 0) + 1);
  const outboxId = randomUUID();

  await db.prepare(`
    INSERT INTO imba_sync_outbox (user_id, id, scope_id, idempotency_key, event_type, payload_json, revision, created_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  `).bind(userId, outboxId, scopeId, idempotencyKey, eventType, JSON.stringify(payload ?? {}), nextRevision, nowIso).run();

  return { applied: true, deduplicated: false, outboxId, revision: nextRevision };
}

export async function pullOutboxSince(db, userId, scopeId, sinceRevision = 0) {
  const { results: events } = await db.prepare(
    "SELECT id, event_type, payload_json, revision, created_at FROM imba_sync_outbox WHERE user_id=? AND scope_id=? AND revision > ? ORDER BY revision ASC"
  ).bind(userId, scopeId, sinceRevision).all();
  const { results: tombstones } = await db.prepare(
    "SELECT entity_type, entity_id, deleted_at, revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND revision > ? ORDER BY revision ASC"
  ).bind(userId, scopeId, sinceRevision).all();

  const latestRevision = events.reduce((acc, row) => Math.max(acc, Number(row.revision)), sinceRevision);
  return {
    scopeId,
    sinceRevision,
    latestRevision,
    events: events.map(e => ({ ...e, payload: JSON.parse(e.payload_json) })),
    tombstones,
  };
}
