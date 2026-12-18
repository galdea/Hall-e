import { randomUUID } from "node:crypto";
import { ensureImbaSchema, resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";
import { applyVersionedMutation, recordTombstone } from "./imba-sync.mjs";

export const VALID_ARTIFACT_KINDS = new Set([
  "stakeholder_interview",
  "technical_decision",
  "technical_evidence",
]);

export const VALID_CLAIM_STATUSES = new Set([
  "observed_need",
  "hypothesis",
  "proposed",
  "accepted",
  "superseded",
  "pr_open",
  "implemented_verified",
]);

export const VALID_VISIBILITIES = new Set([
  "private_draft",
  "project_shared",
  "private_override",
]);

export const FORBIDDEN_INTERVIEW_STATUSES = new Set([
  "accepted",
  "pr_open",
  "implemented_verified",
]);

const ALLOWED_STATUSES_BY_KIND = {
  stakeholder_interview: new Set(["observed_need", "hypothesis", "proposed", "superseded"]),
  technical_decision: new Set(["hypothesis", "proposed", "accepted", "superseded"]),
  technical_evidence: new Set(["proposed", "pr_open", "implemented_verified", "superseded"]),
};

const DEFAULT_STATUS_BY_KIND = {
  stakeholder_interview: "observed_need",
  technical_decision: "proposed",
  technical_evidence: "proposed",
};

function cleanString(value) {
  return String(value ?? "").trim();
}

function validateEpistemicItemFields({
  artifactKind,
  claimStatus,
  title,
  sourceType,
  sourceId,
  excerptQuote,
  visibility,
  allowExistingStatus = null,
}) {
  if (!VALID_ARTIFACT_KINDS.has(artifactKind)) {
    return { ok: false, status: 400, error: "invalid_artifact_kind" };
  }
  if (!VALID_CLAIM_STATUSES.has(claimStatus)) {
    return { ok: false, status: 400, error: "invalid_claim_status" };
  }
  if (artifactKind === "stakeholder_interview" && FORBIDDEN_INTERVIEW_STATUSES.has(claimStatus)) {
    return {
      ok: false,
      status: 400,
      error: "stakeholder_interview_cannot_be_implemented_or_closed_decision",
    };
  }
  if (claimStatus !== allowExistingStatus && !ALLOWED_STATUSES_BY_KIND[artifactKind]?.has(claimStatus)) {
    return { ok: false, status: 400, error: "invalid_claim_status_for_kind" };
  }
  if (!VALID_VISIBILITIES.has(visibility)) {
    return { ok: false, status: 400, error: "invalid_visibility" };
  }
  if (!title) {
    return { ok: false, status: 400, error: "title_required" };
  }
  if (!sourceType || !sourceId || !excerptQuote) {
    return { ok: false, status: 400, error: "citation_fields_required" };
  }
  return { ok: true };
}

export function serializeContextItem(row) {
  const isInterview = row.artifact_kind === "stakeholder_interview";
  return {
    id: row.id,
    ownerUserId: row.owner_user_id,
    projectId: row.project_id,
    artifactKind: row.artifact_kind,
    claimStatus: row.claim_status,
    title: row.title,
    bodyMd: row.body_md,
    supersedesItemId: row.supersedes_item_id ?? null,
    addressesItemId: row.addresses_item_id ?? null,
    sourceType: row.source_type,
    sourceId: row.source_id,
    sourceRef: row.source_ref,
    repoFullName: row.repo_full_name,
    excerptQuote: row.excerpt_quote,
    untrustedEvidence: Boolean(row.untrusted_evidence),
    authorUserId: row.author_user_id,
    occurredAt: row.occurred_at,
    visibility: row.visibility,
    revokedAt: row.revoked_at ?? null,
    revision: Number(row.revision),
    createdAt: row.created_at,
    updatedAt: row.updated_at,
    ...(isInterview ? { isImplementationVerified: false, isClosedDecision: false } : {}),
  };
}

function authzFailure(authz, projectId) {
  return {
    ok: false,
    error: authz.reason,
    status: authz.status,
    ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId } : {}),
  };
}

function canAccessContextItemTimestamped(authz, row) {
  return authz.canAccessItem({
    id: row.id,
    itemId: row.id,
    timestamp: row.occurred_at,
    ...(row.source_type === "meeting" && row.source_id ? { meetingId: row.source_id } : {}),
  });
}

function authorizeContextItemRow(authz, row) {
  if (row.visibility !== "project_shared" && row.author_user_id !== authz.actorUserId) {
    return { ok: false, status: 403, error: "private_context_item_forbidden" };
  }
  if (!canAccessContextItemTimestamped(authz, row)) {
    return { ok: false, status: 403, error: "historical_scope_restricted" };
  }
  return null;
}

async function resolveAccessibleContextItemLink(db, authz, projectId, targetId, notFoundError) {
  const target = await db.prepare(
    "SELECT id, artifact_kind, supersedes_item_id, visibility, author_user_id, occurred_at, source_type, source_id FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=? AND revoked_at IS NULL"
  ).bind(authz.ownerUserId, projectId, targetId).first();
  if (!target) {
    return { ok: false, status: 404, error: notFoundError };
  }
  const denied = authorizeContextItemRow(authz, target);
  if (denied) return denied;
  return { ok: true, target };
}

async function detectSupersedeCycle(db, ownerUserId, projectId, selfId, startTargetId) {
  const seen = new Set([selfId]);
  let cursor = startTargetId;
  for (let hop = 0; hop < 50 && cursor; hop++) {
    if (seen.has(cursor)) return true;
    seen.add(cursor);
    const row = await db.prepare(
      "SELECT supersedes_item_id FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=?"
    ).bind(ownerUserId, projectId, cursor).first();
    cursor = row?.supersedes_item_id ?? null;
  }
  return false;
}

/**
 * Creates a versioned epistemic item in `imba_context_items`.
 * - Enforces `resolveAuthorizedProjectCorpus` with `capability: "write"` (blocks `guest`).
 * - Requires non-empty citations (`sourceType`, `sourceId`, `excerptQuote`).
 * - Enforces hard epistemic rule: `stakeholder_interview` can never be `accepted`, `pr_open`, or `implemented_verified`.
 * - Validates and applies `supersedesItemId` and `addressesItemId` links within the same project.
 */
export async function createContextItem(db, actorUserId, {
  ownerUserId = null,
  projectId,
  id = randomUUID(),
  artifactKind,
  claimStatus = null,
  title,
  bodyMd = "",
  supersedesItemId = null,
  addressesItemId = null,
  sourceType,
  sourceId,
  sourceRef = "",
  repoFullName = "",
  excerptQuote,
  untrustedEvidence = false,
  occurredAt = null,
  visibility = "project_shared",
  verifiedSourceBacked = false,
  nowIso = new Date().toISOString(),
}) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "write",
  });
  if (!authz.allowed) return authzFailure(authz, projectId);

  const kind = cleanString(artifactKind);
  const resolvedStatus = cleanString(claimStatus || DEFAULT_STATUS_BY_KIND[kind] || "");
  const cleanTitle = cleanString(title);
  const cleanSourceType = cleanString(sourceType);
  const cleanSourceId = cleanString(sourceId);
  const cleanSourceRef = cleanString(sourceRef);
  const cleanRepo = cleanString(repoFullName);
  const cleanQuote = cleanString(excerptQuote);
  const cleanVisibility = cleanString(visibility || "project_shared");
  const resolvedOccurredAt = cleanString(occurredAt) || nowIso;

  const valid = validateEpistemicItemFields({
    artifactKind: kind,
    claimStatus: resolvedStatus,
    title: cleanTitle,
    sourceType: cleanSourceType,
    sourceId: cleanSourceId,
    excerptQuote: cleanQuote,
    visibility: cleanVisibility,
  });
  if (!valid.ok) return valid;

  if (
    kind === "technical_evidence" &&
    resolvedStatus === "implemented_verified" &&
    !((authz.isAdmin && Boolean(cleanSourceRef)) || verifiedSourceBacked === true)
  ) {
    return { ok: false, status: 403, error: "verified_evidence_requires_admin_or_verified_bridge" };
  }

  const resolvedOwner = authz.ownerUserId;
  const resolvedProjectId = authz.project.id;
  const cleanSupersedes = supersedesItemId ? cleanString(supersedesItemId) : null;
  const cleanAddresses = addressesItemId ? cleanString(addressesItemId) : null;

  if (cleanSupersedes && cleanSupersedes === id) {
    return { ok: false, status: 400, error: "cannot_supersede_self" };
  }
  if (cleanAddresses && cleanAddresses === id) {
    return { ok: false, status: 400, error: "cannot_address_self" };
  }

  let supersededTarget = null;
  if (cleanSupersedes) {
    const res = await resolveAccessibleContextItemLink(db, authz, resolvedProjectId, cleanSupersedes, "superseded_item_not_found");
    if (!res.ok) return res;
    if (cleanVisibility === "private_draft" && res.target.visibility === "project_shared") {
      return { ok: false, status: 403, error: "private_draft_cannot_supersede_shared" };
    }
    if (!authz.isAdmin && res.target.author_user_id !== actorUserId) {
      return { ok: false, status: 403, error: "insufficient_role" };
    }
    if (res.target.artifact_kind !== kind) {
      return { ok: false, status: 400, error: "invalid_supersede_kind_transition" };
    }
    if (await detectSupersedeCycle(db, resolvedOwner, resolvedProjectId, id, cleanSupersedes)) {
      return { ok: false, status: 409, error: "supersede_cycle_detected" };
    }
    supersededTarget = res.target;
  }
  if (cleanAddresses) {
    const res = await resolveAccessibleContextItemLink(db, authz, resolvedProjectId, cleanAddresses, "addressed_item_not_found");
    if (!res.ok) return res;
  }

  // The id may come from the client and the primary key is `(owner_user_id, id)`, so a replay, a
  // second project or a revoked item can already hold it. That is a conflict the caller can act on,
  // not the unique index escaping as a 503.
  const taken = await db.prepare("SELECT id FROM imba_context_items WHERE owner_user_id=? AND id=?")
    .bind(resolvedOwner, id).first();
  if (taken) return { ok: false, status: 409, error: "context_item_exists" };

  const untrustedFlag = untrustedEvidence ? 1 : 0;
  const stmts = [
    db.prepare(`
      INSERT INTO imba_context_items (
        owner_user_id, id, project_id, artifact_kind, claim_status, title, body_md,
        supersedes_item_id, addresses_item_id, source_type, source_id, source_ref,
        repo_full_name, excerpt_quote, untrusted_evidence, author_user_id, occurred_at,
        visibility, revoked_at, revision, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 1, ?, ?)
    `).bind(
      resolvedOwner,
      id,
      resolvedProjectId,
      kind,
      resolvedStatus,
      cleanTitle,
      String(bodyMd ?? ""),
      cleanSupersedes,
      cleanAddresses,
      cleanSourceType,
      cleanSourceId,
      cleanSourceRef,
      cleanRepo,
      cleanQuote,
      untrustedFlag,
      actorUserId,
      resolvedOccurredAt,
      cleanVisibility,
      nowIso,
      nowIso,
    ),
  ];

  if (cleanSupersedes) {
    stmts.push(
      db.prepare(`
        UPDATE imba_context_items
        SET claim_status = 'superseded', revision = revision + 1, updated_at = ?
        WHERE owner_user_id = ? AND project_id = ? AND id = ? AND revoked_at IS NULL
      `).bind(nowIso, resolvedOwner, resolvedProjectId, cleanSupersedes)
    );
  }

  try {
    await db.batch(stmts);
  } catch (error) {
    // Two creates with the same id can still cross after the read above; the batch rolled back, so
    // nothing was superseded either.
    if (!/UNIQUE constraint failed|PRIMARY KEY/i.test(String(error?.message ?? error))) throw error;
    return { ok: false, status: 409, error: "context_item_exists" };
  }

  if (supersededTarget && supersededTarget.visibility === "project_shared") {
    const updatedTarget = await db.prepare(
      "SELECT revision FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=?"
    ).bind(resolvedOwner, resolvedProjectId, cleanSupersedes).first();
    await applyVersionedMutation(db, resolvedOwner, {
      scopeId: resolvedProjectId,
      idempotencyKey: `context_item_superseded:${cleanSupersedes}:by:${id}:r${Number(updatedTarget?.revision ?? 2)}`,
      eventType: "context_item_upserted",
      payload: {
        itemId: cleanSupersedes,
        projectId: resolvedProjectId,
        artifactKind: supersededTarget.artifact_kind,
        claimStatus: "superseded",
        supersededByItemId: id,
        revision: Number(updatedTarget?.revision ?? 2),
      },
      actorUserId,
      nowIso,
    });
  }

  if (cleanVisibility === "project_shared") {
    await applyVersionedMutation(db, resolvedOwner, {
      scopeId: resolvedProjectId,
      idempotencyKey: `context_item_create:${id}:r1`,
      eventType: "context_item_upserted",
      payload: {
        itemId: id,
        projectId: resolvedProjectId,
        artifactKind: kind,
        claimStatus: resolvedStatus,
        supersedesItemId: cleanSupersedes,
        addressesItemId: cleanAddresses,
      },
      actorUserId,
      nowIso,
    });
  }

  const saved = await db.prepare(
    "SELECT * FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=?"
  ).bind(resolvedOwner, resolvedProjectId, id).first();

  return { ok: true, item: serializeContextItem(saved) };
}

/**
 * Updates/versions an epistemic item (`revision = revision + 1`).
 */
export async function updateContextItem(db, actorUserId, {
  ownerUserId = null,
  projectId,
  itemId,
  claimStatus = undefined,
  title = undefined,
  bodyMd = undefined,
  supersedesItemId = undefined,
  addressesItemId = undefined,
  sourceType = undefined,
  sourceId = undefined,
  sourceRef = undefined,
  repoFullName = undefined,
  excerptQuote = undefined,
  untrustedEvidence = undefined,
  visibility = undefined,
  expectedRevision = undefined,
  nowIso = new Date().toISOString(),
}) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "write",
  });
  if (!authz.allowed) return authzFailure(authz, projectId);

  const resolvedOwner = authz.ownerUserId;
  const resolvedProjectId = authz.project.id;
  const existing = await db.prepare(
    "SELECT * FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=? AND revoked_at IS NULL"
  ).bind(resolvedOwner, resolvedProjectId, itemId).first();
  if (!existing) return { ok: false, status: 404, error: "context_item_not_found" };

  const denied = authorizeContextItemRow(authz, existing);
  if (denied) return denied;

  // Same rule as revoking: an item is its author's to rewrite, and an admin's to moderate. A plain
  // member rewriting a colleague's cited claim would rewrite the project's record of who said what.
  if (!authz.isAdmin && existing.author_user_id !== actorUserId) {
    return { ok: false, status: 403, error: "insufficient_role" };
  }
  // Taking a shared item out of the project's view is the author's call alone: not even an admin
  // may hide somebody else's claim by relabelling it private.
  const requestedVisibility = visibility !== undefined ? cleanString(visibility) : existing.visibility;
  if (existing.visibility === "project_shared"
    && requestedVisibility !== "project_shared"
    && existing.author_user_id !== actorUserId) {
    return { ok: false, status: 403, error: "only_author_can_unshare_context_item" };
  }

  if (expectedRevision !== undefined && Number(existing.revision) !== Number(expectedRevision)) {
    return { ok: false, status: 409, error: "revision_conflict" };
  }

  const nextStatus = claimStatus !== undefined ? cleanString(claimStatus) : existing.claim_status;
  const nextTitle = title !== undefined ? cleanString(title) : existing.title;
  const nextBodyMd = bodyMd !== undefined ? String(bodyMd ?? "") : existing.body_md;
  const nextSourceType = sourceType !== undefined ? cleanString(sourceType) : existing.source_type;
  const nextSourceId = sourceId !== undefined ? cleanString(sourceId) : existing.source_id;
  const nextSourceRef = sourceRef !== undefined ? cleanString(sourceRef) : existing.source_ref;
  const nextRepo = repoFullName !== undefined ? cleanString(repoFullName) : existing.repo_full_name;
  const nextQuote = excerptQuote !== undefined ? cleanString(excerptQuote) : existing.excerpt_quote;
  const nextUntrusted = untrustedEvidence !== undefined
    ? (untrustedEvidence ? 1 : 0)
    : Number(existing.untrusted_evidence ?? 0);
  const nextVisibility = visibility !== undefined ? cleanString(visibility) : existing.visibility;
  const nextSupersedes = supersedesItemId !== undefined
    ? (supersedesItemId ? cleanString(supersedesItemId) : null)
    : existing.supersedes_item_id;
  const nextAddresses = addressesItemId !== undefined
    ? (addressesItemId ? cleanString(addressesItemId) : null)
    : existing.addresses_item_id;

  const valid = validateEpistemicItemFields({
    artifactKind: existing.artifact_kind,
    claimStatus: nextStatus,
    title: nextTitle,
    sourceType: nextSourceType,
    sourceId: nextSourceId,
    excerptQuote: nextQuote,
    visibility: nextVisibility,
    allowExistingStatus: existing.claim_status,
  });
  if (!valid.ok) return valid;

  if (
    existing.artifact_kind === "technical_evidence" &&
    nextStatus === "implemented_verified" &&
    existing.claim_status !== "implemented_verified" &&
    !(authz.isAdmin && Boolean(nextSourceRef))
  ) {
    return { ok: false, status: 403, error: "verified_evidence_requires_admin_or_verified_bridge" };
  }

  if (nextSupersedes && nextSupersedes === existing.id) {
    return { ok: false, status: 400, error: "cannot_supersede_self" };
  }
  if (nextAddresses && nextAddresses === existing.id) {
    return { ok: false, status: 400, error: "cannot_address_self" };
  }

  let supersededTarget = null;
  if (supersedesItemId !== undefined && nextSupersedes) {
    const res = await resolveAccessibleContextItemLink(db, authz, resolvedProjectId, nextSupersedes, "superseded_item_not_found");
    if (!res.ok) return res;
    if (nextVisibility === "private_draft" && res.target.visibility === "project_shared") {
      return { ok: false, status: 403, error: "private_draft_cannot_supersede_shared" };
    }
    if (!authz.isAdmin && res.target.author_user_id !== actorUserId) {
      return { ok: false, status: 403, error: "insufficient_role" };
    }
    if (res.target.artifact_kind !== existing.artifact_kind) {
      return { ok: false, status: 400, error: "invalid_supersede_kind_transition" };
    }
    if (await detectSupersedeCycle(db, resolvedOwner, resolvedProjectId, existing.id, nextSupersedes)) {
      return { ok: false, status: 409, error: "supersede_cycle_detected" };
    }
    supersededTarget = res.target;
  }
  if (addressesItemId !== undefined && nextAddresses) {
    const res = await resolveAccessibleContextItemLink(db, authz, resolvedProjectId, nextAddresses, "addressed_item_not_found");
    if (!res.ok) return res;
  }

  const nextRev = Number(existing.revision) + 1;
  // The revision read above is only a promise until it is part of the write. Two updates that both
  // read revision 1 would otherwise both write revision 2 and the second would silently discard the
  // first; with the revision in the WHERE clause the loser matches no row and is told so.
  const stmts = [
    db.prepare(`
      UPDATE imba_context_items
      SET claim_status = ?, title = ?, body_md = ?, supersedes_item_id = ?, addresses_item_id = ?,
          source_type = ?, source_id = ?, source_ref = ?, repo_full_name = ?, excerpt_quote = ?,
          untrusted_evidence = ?, visibility = ?, revision = ?, updated_at = ?
      WHERE owner_user_id = ? AND project_id = ? AND id = ? AND revision = ? AND revoked_at IS NULL
    `).bind(
      nextStatus,
      nextTitle,
      nextBodyMd,
      nextSupersedes,
      nextAddresses,
      nextSourceType,
      nextSourceId,
      nextSourceRef,
      nextRepo,
      nextQuote,
      nextUntrusted,
      nextVisibility,
      nextRev,
      nowIso,
      resolvedOwner,
      resolvedProjectId,
      existing.id,
      Number(existing.revision),
    ),
  ];

  if (nextSupersedes && nextSupersedes !== existing.supersedes_item_id) {
    stmts.push(
      // Only if the edit above actually landed: a losing writer must not mark anything superseded.
      db.prepare(`
        UPDATE imba_context_items
        SET claim_status = 'superseded', revision = revision + 1, updated_at = ?
        WHERE owner_user_id = ? AND project_id = ? AND id = ? AND revoked_at IS NULL
          AND EXISTS (SELECT 1 FROM imba_context_items won
                      WHERE won.owner_user_id = ? AND won.project_id = ? AND won.id = ? AND won.revision = ?)
      `).bind(nowIso, resolvedOwner, resolvedProjectId, nextSupersedes,
        resolvedOwner, resolvedProjectId, existing.id, nextRev)
    );
  }

  const [applied] = await db.batch(stmts);
  if (Number(applied?.meta?.changes ?? 0) === 0) {
    return { ok: false, status: 409, error: "revision_conflict" };
  }

  if (supersededTarget && nextSupersedes !== existing.supersedes_item_id && supersededTarget.visibility === "project_shared") {
    const updatedTarget = await db.prepare(
      "SELECT revision FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=?"
    ).bind(resolvedOwner, resolvedProjectId, nextSupersedes).first();
    await applyVersionedMutation(db, resolvedOwner, {
      scopeId: resolvedProjectId,
      idempotencyKey: `context_item_superseded:${nextSupersedes}:by:${existing.id}:r${Number(updatedTarget?.revision ?? 2)}`,
      eventType: "context_item_upserted",
      payload: {
        itemId: nextSupersedes,
        projectId: resolvedProjectId,
        artifactKind: supersededTarget.artifact_kind,
        claimStatus: "superseded",
        supersededByItemId: existing.id,
        revision: Number(updatedTarget?.revision ?? 2),
      },
      actorUserId,
      nowIso,
    });
  }

  if (nextVisibility === "project_shared") {
    // The outbox key carries the revision this edit won, so a replay deduplicates. A collision that
    // still reaches the unique index means another writer owns that revision: a conflict, not a 503.
    try {
      await applyVersionedMutation(db, resolvedOwner, {
        scopeId: resolvedProjectId,
        idempotencyKey: `context_item_update:${existing.id}:r${nextRev}`,
        eventType: "context_item_upserted",
        payload: {
          itemId: existing.id,
          projectId: resolvedProjectId,
          artifactKind: existing.artifact_kind,
          claimStatus: nextStatus,
          revision: nextRev,
        },
        actorUserId,
        nowIso,
      });
    } catch (error) {
      if (!/UNIQUE constraint failed/i.test(String(error?.message ?? error))) throw error;
      return { ok: false, status: 409, error: "revision_conflict" };
    }
  } else if (existing.visibility === "project_shared" && nextVisibility !== "project_shared") {
    try {
      await applyVersionedMutation(db, resolvedOwner, {
        scopeId: resolvedProjectId,
        idempotencyKey: `context_item_unshare:${existing.id}:r${nextRev}`,
        eventType: "context_item_unshared",
        payload: {
          itemId: existing.id,
          projectId: resolvedProjectId,
          artifactKind: existing.artifact_kind,
          visibility: nextVisibility,
          revision: nextRev,
        },
        actorUserId,
        nowIso,
      });
    } catch (error) {
      if (!/UNIQUE constraint failed/i.test(String(error?.message ?? error))) throw error;
      return { ok: false, status: 409, error: "revision_conflict" };
    }
  }

  const updated = await db.prepare(
    "SELECT * FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=?"
  ).bind(resolvedOwner, resolvedProjectId, existing.id).first();
  return { ok: true, item: serializeContextItem(updated) };
}

export async function revokeContextItem(db, actorUserId, {
  ownerUserId = null,
  projectId,
  itemId,
  nowIso = new Date().toISOString(),
}) {
  await ensureImbaSchema(db);
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "write",
  });
  if (!authz.allowed) return authzFailure(authz, projectId);

  const resolvedOwner = authz.ownerUserId;
  const resolvedProjectId = authz.project.id;
  const existing = await db.prepare(
    "SELECT * FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=? AND revoked_at IS NULL"
  ).bind(resolvedOwner, resolvedProjectId, itemId).first();
  if (!existing) return { ok: false, status: 404, error: "context_item_not_found" };

  const denied = authorizeContextItemRow(authz, existing);
  if (denied) return denied;

  if (!authz.isAdmin && existing.author_user_id !== actorUserId) {
    return { ok: false, status: 403, error: "insufficient_role" };
  }

  const nextRev = Number(existing.revision) + 1;
  await db.prepare(
    "UPDATE imba_context_items SET revoked_at=?, revision=?, updated_at=? WHERE owner_user_id=? AND project_id=? AND id=?"
  ).bind(nowIso, nextRev, nowIso, resolvedOwner, resolvedProjectId, existing.id).run();

  if (existing.visibility === "project_shared") {
    await recordTombstone(db, resolvedOwner, {
      scopeId: resolvedProjectId,
      entityType: "context_item",
      entityId: existing.id,
      deletedBy: actorUserId,
      actorUserId,
      revision: nextRev,
      nowIso,
    });
    await applyVersionedMutation(db, resolvedOwner, {
      scopeId: resolvedProjectId,
      idempotencyKey: `context_item_revoke:${existing.id}:r${nextRev}`,
      eventType: "context_item_revoked",
      payload: {
        itemId: existing.id,
        projectId: resolvedProjectId,
        artifactKind: existing.artifact_kind,
        revision: nextRev,
      },
      actorUserId,
      nowIso,
    });
  }

  return { ok: true, id: existing.id, projectId: resolvedProjectId, revokedAt: nowIso, revision: nextRev };
}

/**
 * Returns authorized epistemic items split into 3 distinct blocks:
 * - `technical_evidence`
 * - `technical_decisions`
 * - `stakeholder_interviews`
 * Hard epistemic rule: `implementationVerified` requires at least one non-superseded
 * `technical_evidence` item with `claimStatus === "implemented_verified"`.
 */
export async function getAuthorizedEpistemicBlocks(db, authz, {
  artifactKind = null,
  includeOwnDrafts = false,
} = {}) {
  await ensureImbaSchema(db);
  let sql = `
    SELECT * FROM imba_context_items
    WHERE owner_user_id = ? AND project_id = ? AND revoked_at IS NULL
  `;
  const params = [authz.ownerUserId, authz.project.id];
  if (artifactKind && VALID_ARTIFACT_KINDS.has(artifactKind)) {
    sql += " AND artifact_kind = ?";
    params.push(artifactKind);
  }
  sql += " ORDER BY occurred_at DESC, created_at DESC";

  const { results: rawRows } = await db.prepare(sql).bind(...params).all();

  const visFiltered = rawRows.filter(row => {
    if (row.visibility === "project_shared") return true;
    if (includeOwnDrafts && row.visibility === "private_draft" && row.author_user_id === authz.actorUserId) {
      return true;
    }
    return false;
  });

  const scopedRows = visFiltered.filter(row => canAccessContextItemTimestamped(authz, row));

  const items = scopedRows.map(serializeContextItem);
  const technical_evidence = items.filter(i => i.artifactKind === "technical_evidence");
  const technical_decisions = items.filter(i => i.artifactKind === "technical_decision");
  const stakeholder_interviews = items.filter(i => i.artifactKind === "stakeholder_interview");

  return {
    implementationVerified: technical_evidence.some(i => i.claimStatus === "implemented_verified"),
    technical_evidence,
    technical_decisions,
    stakeholder_interviews,
    items,
  };
}

export async function listContextItems(db, actorUserId, {
  ownerUserId = null,
  projectId,
  artifactKind = null,
  includeOwnDrafts = false,
}) {
  const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    capability: "read",
  });
  if (!authz.allowed) return authzFailure(authz, projectId);

  const blocks = await getAuthorizedEpistemicBlocks(db, authz, {
    artifactKind,
    includeOwnDrafts,
  });

  return {
    ok: true,
    projectId: authz.project.id,
    ownerUserId: authz.ownerUserId,
    role: authz.role,
    historicalScope: authz.historicalScope,
    ...blocks,
  };
}
