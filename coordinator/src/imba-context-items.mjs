import { randomUUID } from "node:crypto";
import { ensureImbaSchema, resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";
import { applyVersionedMutation } from "./imba-sync.mjs";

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

const DEFAULT_STATUS_BY_KIND = {
  stakeholder_interview: "observed_need",
  technical_decision: "proposed",
  technical_evidence: "implemented_verified",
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
    "SELECT id, visibility, author_user_id, occurred_at, source_type, source_id FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=? AND revoked_at IS NULL"
  ).bind(authz.ownerUserId, projectId, targetId).first();
  if (!target) {
    return { ok: false, status: 404, error: notFoundError };
  }
  const denied = authorizeContextItemRow(authz, target);
  if (denied) return denied;
  return { ok: true, target };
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

  const resolvedOwner = authz.ownerUserId;
  const cleanSupersedes = supersedesItemId ? cleanString(supersedesItemId) : null;
  const cleanAddresses = addressesItemId ? cleanString(addressesItemId) : null;

  if (cleanSupersedes) {
    const res = await resolveAccessibleContextItemLink(db, authz, projectId, cleanSupersedes, "superseded_item_not_found");
    if (!res.ok) return res;
  }
  if (cleanAddresses) {
    const res = await resolveAccessibleContextItemLink(db, authz, projectId, cleanAddresses, "addressed_item_not_found");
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
      projectId,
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
      `).bind(nowIso, resolvedOwner, projectId, cleanSupersedes)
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

  if (cleanVisibility === "project_shared") {
    await applyVersionedMutation(db, resolvedOwner, {
      scopeId: projectId,
      idempotencyKey: `context_item_create:${id}:r1`,
      eventType: "context_item_upserted",
      payload: {
        itemId: id,
        projectId,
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
  ).bind(resolvedOwner, projectId, id).first();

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
  const existing = await db.prepare(
    "SELECT * FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=? AND revoked_at IS NULL"
  ).bind(resolvedOwner, projectId, itemId).first();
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
  });
  if (!valid.ok) return valid;

  if (supersedesItemId !== undefined && nextSupersedes && nextSupersedes !== existing.id) {
    const res = await resolveAccessibleContextItemLink(db, authz, projectId, nextSupersedes, "superseded_item_not_found");
    if (!res.ok) return res;
  }
  if (addressesItemId !== undefined && nextAddresses && nextAddresses !== existing.id) {
    const res = await resolveAccessibleContextItemLink(db, authz, projectId, nextAddresses, "addressed_item_not_found");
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
          visibility = ?, revision = ?, updated_at = ?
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
      nextVisibility,
      nextRev,
      nowIso,
      resolvedOwner,
      projectId,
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
      `).bind(nowIso, resolvedOwner, projectId, nextSupersedes,
        resolvedOwner, projectId, existing.id, nextRev)
    );
  }

  const [applied] = await db.batch(stmts);
  if (Number(applied?.meta?.changes ?? 0) === 0) {
    return { ok: false, status: 409, error: "revision_conflict" };
  }

  if (nextVisibility === "project_shared") {
    // The outbox key carries the revision this edit won, so a replay deduplicates. A collision that
    // still reaches the unique index means another writer owns that revision: a conflict, not a 503.
    try {
      await applyVersionedMutation(db, resolvedOwner, {
        scopeId: projectId,
        idempotencyKey: `context_item_update:${existing.id}:r${nextRev}`,
        eventType: "context_item_upserted",
        payload: {
          itemId: existing.id,
          projectId,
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
  }

  const updated = await db.prepare(
    "SELECT * FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=?"
  ).bind(resolvedOwner, projectId, existing.id).first();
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
  const existing = await db.prepare(
    "SELECT * FROM imba_context_items WHERE owner_user_id=? AND project_id=? AND id=? AND revoked_at IS NULL"
  ).bind(resolvedOwner, projectId, itemId).first();
  if (!existing) return { ok: false, status: 404, error: "context_item_not_found" };

  const denied = authorizeContextItemRow(authz, existing);
  if (denied) return denied;

  if (!authz.isAdmin && existing.author_user_id !== actorUserId) {
    return { ok: false, status: 403, error: "insufficient_role" };
  }

  const nextRev = Number(existing.revision) + 1;
  await db.prepare(
    "UPDATE imba_context_items SET revoked_at=?, revision=?, updated_at=? WHERE owner_user_id=? AND project_id=? AND id=?"
  ).bind(nowIso, nextRev, nowIso, resolvedOwner, projectId, existing.id).run();

  return { ok: true, id: existing.id, projectId, revokedAt: nowIso, revision: nextRev };
}

/**
 * Returns authorized epistemic items split into 3 distinct blocks:
 * - `technical_evidence`
 * - `technical_decisions`
 * - `stakeholder_interviews`
 * Hard epistemic rule: `implementationVerified: technical_evidence.length > 0`.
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
    implementationVerified: technical_evidence.length > 0,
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
