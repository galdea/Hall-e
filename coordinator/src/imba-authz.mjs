import { nameKey } from "./account-meetings.mjs";

export const VALID_ROLES = new Set(["owner", "admin", "member", "guest"]);
export const VALID_INVITE_ROLES = new Set(["admin", "member", "guest"]);
export const VALID_HISTORICAL_SCOPES = new Set(["from_join", "explicit_subset", "full_project"]);

const migratedDbs = new WeakSet();

export function parseExplicitItemIds(raw) {
  let list = [];
  if (Array.isArray(raw)) {
    list = raw;
  } else if (typeof raw === "string" && raw.trim()) {
    try {
      const parsed = JSON.parse(raw);
      if (Array.isArray(parsed)) list = parsed;
    } catch {
      list = [];
    }
  }
  const seen = new Set();
  const out = [];
  for (const item of list) {
    const clean = String(item ?? "").trim();
    if (clean && !seen.has(clean)) {
      seen.add(clean);
      out.push(clean);
    }
  }
  return out;
}

/**
 * Idempotent additive schema migration helper for existing SQLite/D1 databases:
 * - Adds `history_cutoff_at` and `explicit_item_ids_json` to memberships and invitations if missing.
 * - Ensures `imba_shared_projects` exists so shared projects survive creator departure/account deletion.
 */
export async function ensureImbaSchema(db) {
  if (!db || migratedDbs.has(db)) return;

  const ensureColumns = async (table, columns) => {
    const info = await db.prepare(`PRAGMA table_info(${table})`).all();
    const existing = new Set((info?.results ?? []).map(row => row.name));
    if (existing.size === 0) return;
    for (const [colName, ddl] of columns) {
      if (!existing.has(colName)) {
        await db.prepare(`ALTER TABLE ${table} ADD COLUMN ${colName} ${ddl}`).run();
      }
    }
  };

  await ensureColumns("imba_project_memberships", [
    ["history_cutoff_at", "TEXT"],
    ["explicit_item_ids_json", "TEXT NOT NULL DEFAULT '[]'"],
  ]);
  await ensureColumns("imba_project_invitations", [
    ["history_cutoff_at", "TEXT"],
    ["explicit_item_ids_json", "TEXT NOT NULL DEFAULT '[]'"],
  ]);

  await db.prepare(`
    CREATE TABLE IF NOT EXISTS imba_shared_projects (
      project_id         TEXT PRIMARY KEY,
      owner_user_id      TEXT NOT NULL,
      name               TEXT NOT NULL DEFAULT '',
      created_by_user_id TEXT NOT NULL,
      created_at         TEXT NOT NULL,
      updated_at         TEXT NOT NULL
    )
  `).run();
  await db.prepare(`
    CREATE INDEX IF NOT EXISTS idx_imba_shared_projects_owner
      ON imba_shared_projects(owner_user_id, project_id)
  `).run();

  await db.prepare(`
    CREATE TABLE IF NOT EXISTS imba_context_items (
      owner_user_id      TEXT NOT NULL,
      id                 TEXT NOT NULL,
      project_id         TEXT NOT NULL,
      artifact_kind      TEXT NOT NULL CHECK (artifact_kind IN ('stakeholder_interview', 'technical_decision', 'technical_evidence')),
      claim_status       TEXT NOT NULL CHECK (claim_status IN ('observed_need', 'hypothesis', 'proposed', 'accepted', 'superseded', 'pr_open', 'implemented_verified')),
      title              TEXT NOT NULL,
      body_md            TEXT NOT NULL DEFAULT '',
      supersedes_item_id TEXT,
      addresses_item_id  TEXT,
      source_type        TEXT NOT NULL,
      source_id          TEXT NOT NULL,
      source_ref         TEXT NOT NULL DEFAULT '',
      repo_full_name     TEXT NOT NULL DEFAULT '',
      excerpt_quote      TEXT NOT NULL,
      untrusted_evidence INTEGER NOT NULL DEFAULT 0 CHECK (untrusted_evidence IN (0, 1)),
      author_user_id     TEXT NOT NULL,
      occurred_at        TEXT NOT NULL,
      visibility         TEXT NOT NULL DEFAULT 'project_shared' CHECK (visibility IN ('private_draft', 'project_shared', 'private_override')),
      revoked_at         TEXT,
      revision           INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
      created_at         TEXT NOT NULL,
      updated_at         TEXT NOT NULL,
      PRIMARY KEY (owner_user_id, id)
    )
  `).run();
  await db.prepare(`
    CREATE INDEX IF NOT EXISTS idx_imba_context_items_project
      ON imba_context_items(owner_user_id, project_id, artifact_kind, visibility, occurred_at)
  `).run();

  await db.prepare(`
    CREATE TABLE IF NOT EXISTS imba_project_auto_share (
      project_id                  TEXT NOT NULL,
      user_id                     TEXT NOT NULL,
      auto_share_project_meetings INTEGER NOT NULL DEFAULT 0 CHECK (auto_share_project_meetings IN (0, 1)),
      internal_domains_json       TEXT NOT NULL DEFAULT '[]',
      updated_at                  TEXT NOT NULL,
      PRIMARY KEY (project_id, user_id)
    )
  `).run();

  await db.prepare(`
    CREATE TABLE IF NOT EXISTS imba_meeting_visibility (
      owner_user_id                TEXT NOT NULL,
      project_id                   TEXT NOT NULL,
      meeting_id                   TEXT NOT NULL,
      visibility_mode              TEXT NOT NULL DEFAULT 'private_draft' CHECK (visibility_mode IN ('private_draft', 'project_shared', 'private_override')),
      audience_nature              TEXT NOT NULL DEFAULT 'unknown' CHECK (audience_nature IN ('unknown', 'internal', 'external')),
      calendar_invited_emails_json TEXT NOT NULL DEFAULT '[]',
      confirmed_attendees_json     TEXT NOT NULL DEFAULT '[]',
      updated_at                   TEXT NOT NULL,
      PRIMARY KEY (owner_user_id, project_id, meeting_id)
    )
  `).run();
  await db.prepare(`
    CREATE INDEX IF NOT EXISTS idx_imba_meeting_visibility_project
      ON imba_meeting_visibility(owner_user_id, project_id, visibility_mode)
  `).run();

  migratedDbs.add(db);
}

export async function ensureSharedProjectRecord(db, ownerUserId, projectId, {
  name = null,
  createdByUserId = ownerUserId,
  nowIso = new Date().toISOString(),
} = {}) {
  await ensureImbaSchema(db);
  // `imba_shared_projects.project_id` is global while personal projects are namespaced per user and
  // their ids are client-chosen. Refuse to promote an id another account already uses, so a copied
  // id can never redirect that account's project (or its publications) to a different owner.
  const existingShared = await db.prepare("SELECT owner_user_id FROM imba_shared_projects WHERE project_id=?")
    .bind(projectId).first();
  if (!existingShared) {
    const foreign = await db.prepare("SELECT 1 AS hit FROM account_projects WHERE id=? AND user_id<>? LIMIT 1")
      .bind(projectId, ownerUserId).first();
    if (foreign) throw new Error("project_id_conflict");
  }
  let resolvedName = name;
  if (!resolvedName) {
    const proj = await db.prepare("SELECT name FROM account_projects WHERE user_id=? AND id=?")
      .bind(ownerUserId, projectId).first();
    resolvedName = proj?.name ?? "";
  }
  await db.prepare(`
    INSERT INTO imba_shared_projects (
      project_id, owner_user_id, name, created_by_user_id, created_at, updated_at
    ) VALUES (?, ?, ?, ?, ?, ?)
    ON CONFLICT(project_id) DO NOTHING
  `).bind(projectId, ownerUserId, resolvedName, createdByUserId, nowIso, nowIso).run();
}

function timestampAtOrAfter(value, cutoffIso) {
  if (!cutoffIso) return true;
  if (!value) return false;
  const itemMs = Date.parse(String(value));
  const cutoffMs = Date.parse(String(cutoffIso));
  if (Number.isFinite(itemMs) && Number.isFinite(cutoffMs)) {
    return itemMs >= cutoffMs;
  }
  return String(value) >= String(cutoffIso);
}

function matchesExplicitSubset(item = {}, explicitSet) {
  const candidates = [
    item.id,
    item.publicationId,
    item.publication_id,
    item.meetingId,
    item.meeting_id,
    item.sourceMeetingId,
    item.source_meeting_id,
    item.revisionId,
    item.revision_id,
    item.entityId,
    item.entity_id,
    item.itemId,
    item.item_id,
  ];
  for (const candidate of candidates) {
    if (candidate != null && explicitSet.has(String(candidate))) return true;
  }
  return false;
}

function buildCorpusAuthz({
  ownerUserId,
  project,
  actorUserId,
  role,
  historicalScope,
  historyCutoffAt,
  explicitItemIds,
}) {
  const explicitSet = new Set(explicitItemIds);

  const canAccessItem = (item = {}) => {
    if (historicalScope === "full_project") return true;
    if (historicalScope === "explicit_subset") {
      return matchesExplicitSubset(item, explicitSet);
    }
    if (historicalScope === "from_join") {
      const ts = item.timestamp
        ?? item.publishedAt ?? item.published_at
        ?? item.decidedAt ?? item.decided_at
        ?? item.occurredAt ?? item.occurred_at
        ?? item.lastMessageAt ?? item.last_message_at
        ?? item.updatedAt ?? item.updated_at
        ?? item.createdAt ?? item.created_at
        ?? item.observedAt ?? item.observed_at
        ?? null;
      return timestampAtOrAfter(ts, historyCutoffAt);
    }
    return false;
  };

  const filterPublications = (publications = [], { includeAudienceCheck = true } = {}) => {
    return publications.filter(pub => {
      if (!pub || pub.revoked_at != null) return false;
      if (includeAudienceCheck && actorUserId !== ownerUserId && pub.published_by !== actorUserId) {
        let audience = [];
        try { audience = JSON.parse(pub.audience_json || "[]"); } catch { audience = []; }
        if (!Array.isArray(audience) || !audience.includes(actorUserId)) return false;
      }
      return canAccessItem({
        id: pub.id,
        publicationId: pub.id,
        meetingId: pub.meeting_id ?? pub.meetingId,
        revisionId: pub.revision_id ?? pub.revisionId,
        publishedAt: pub.published_at ?? pub.publishedAt,
      });
    });
  };

  const filterRecords = (records = [], { timestampField = null } = {}) => {
    if (historicalScope === "full_project") return records;
    return records.filter(rec => {
      if (!rec) return false;
      const item = timestampField ? { ...rec, timestamp: rec[timestampField] } : rec;
      return canAccessItem(item);
    });
  };

  const filterOutboxEvents = (events = []) => {
    if (historicalScope === "full_project") return events;
    return events.filter(ev => {
      if (!ev) return false;
      let payload = ev.payload;
      if (!payload && typeof ev.payload_json === "string") {
        try { payload = JSON.parse(ev.payload_json); } catch { payload = {}; }
      }
      if (historicalScope === "from_join") {
        return timestampAtOrAfter(ev.created_at ?? ev.createdAt, historyCutoffAt);
      }
      if (historicalScope === "explicit_subset") {
        return matchesExplicitSubset({ id: ev.id, ...(payload && typeof payload === "object" ? payload : {}) }, explicitSet);
      }
      return false;
    });
  };

  return {
    allowed: true,
    status: 200,
    ownerUserId,
    project,
    actorUserId,
    role,
    isAdmin: role === "owner" || role === "admin",
    historicalScope,
    historyCutoffAt,
    explicitItemIds,
    explicitItemIdSet: explicitSet,
    canAccessItem,
    filterPublications,
    filterRecords,
    filterOutboxEvents,
  };
}

function checkCapability(role, capability) {
  if (capability === "owner" && role !== "owner") {
    return { allowed: false, status: 403, reason: "insufficient_role" };
  }
  if ((capability === "admin" || capability === "manage") && !["owner", "admin"].includes(role)) {
    return { allowed: false, status: 403, reason: "insufficient_role" };
  }
  if (capability === "export" && role === "guest") {
    return { allowed: false, status: 403, reason: "guest_export_forbidden" };
  }
  if ((capability === "publish" || capability === "write") && role === "guest") {
    return { allowed: false, status: 403, reason: "guest_read_only" };
  }
  return null;
}

async function checkProjectRevocation(db, projectId, actorUserId, ownerUserId) {
  const mem = await db.prepare(`
    SELECT status, revision
    FROM imba_project_memberships
    WHERE project_id = ? AND member_user_id = ?
    ORDER BY CASE WHEN status = 'active' THEN 0 ELSE 1 END, updated_at DESC
    LIMIT 1
  `).bind(projectId, actorUserId).first();
  if (!ownerUserId) {
    // Without a known owning namespace there is no tombstone we can trust: any account can write
    // tombstones into its own namespace under any scope id. The resolved-owner check runs later.
    if (mem && mem.status !== "active") {
      return {
        found: false,
        status: 403,
        reason: `membership_${mem.status}`,
        ...(mem.status === "revoked" ? { purgeCaches: true, projectId } : {}),
      };
    }
    return null;
  }
  if (mem && mem.status !== "active") {
    return {
      found: false,
      status: 403,
      reason: `membership_${mem.status}`,
      ...(mem.status === "revoked" ? { purgeCaches: true, projectId } : {}),
    };
  }
  const tomb = await db.prepare(
    "SELECT revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=? ORDER BY revision DESC LIMIT 1"
  ).bind(ownerUserId, projectId, actorUserId).first();
  if (tomb && (!mem || Number(tomb.revision) >= Number(mem.revision))) {
    return { found: false, status: 403, reason: "membership_revoked", purgeCaches: true, projectId };
  }
  return null;
}

async function resolveTargetProject(db, actorUserId, { ownerUserId = null, projectId = null, projectRef = null }) {
  if (projectId) {
    const shared = await db.prepare(
      "SELECT project_id, owner_user_id, name, created_by_user_id FROM imba_shared_projects WHERE project_id=?"
    ).bind(projectId).first();

    if (shared) {
      if (actorUserId !== shared.owner_user_id) {
        const revoked = await checkProjectRevocation(db, projectId, actorUserId, shared.owner_user_id);
        if (revoked) return revoked;
      }
      let projName = shared.name;
      if (!projName) {
        const p = await db.prepare("SELECT name FROM account_projects WHERE user_id=? AND id=?")
          .bind(shared.owner_user_id, shared.project_id).first();
        projName = p?.name ?? "";
      }
      return { found: true, ownerUserId: shared.owner_user_id, project: { id: shared.project_id, name: projName } };
    }

    const revoked = await checkProjectRevocation(db, projectId, actorUserId, ownerUserId);
    if (revoked) return revoked;

    if (ownerUserId) {
      const proj = await db.prepare("SELECT id, name FROM account_projects WHERE user_id=? AND id=?")
        .bind(ownerUserId, projectId).first();
      if (proj) return { found: true, ownerUserId, project: { id: proj.id, name: proj.name } };

      const ownerMem = await db.prepare(
        "SELECT project_id FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
      ).bind(ownerUserId, projectId, actorUserId).first();
      if (ownerMem) return { found: true, ownerUserId, project: { id: projectId, name: "" } };

      return { found: false, status: 404, reason: "project_not_found" };
    }

    // No explicit ownerUserId: check owned projects first, then memberships.
    const ownProj = await db.prepare("SELECT id, name FROM account_projects WHERE user_id=? AND id=?")
      .bind(actorUserId, projectId).first();
    if (ownProj) return { found: true, ownerUserId: actorUserId, project: { id: ownProj.id, name: ownProj.name } };

    const memRow = await db.prepare(`
      SELECT m.user_id, p.name
      FROM imba_project_memberships m
      LEFT JOIN account_projects p ON p.user_id = m.user_id AND p.id = m.project_id
      WHERE m.member_user_id = ? AND m.project_id = ?
      ORDER BY CASE WHEN m.status = 'active' THEN 0 ELSE 1 END, m.updated_at DESC
      LIMIT 1
    `).bind(actorUserId, projectId).first();
    if (memRow) {
      return { found: true, ownerUserId: memRow.user_id, project: { id: projectId, name: memRow.name ?? "" } };
    }

    return { found: false, status: 404, reason: "project_not_found" };
  }

  if (projectRef) {
    const ref = String(projectRef).trim();
    if (!ref) return { found: false, status: 404, reason: "project_not_found" };

    // 1. Shared projects (authoritative for shared projects even if an ex-owner still has a local label).
    const sharedRows = (await db.prepare(`
      SELECT sp.project_id, sp.owner_user_id, sp.name
      FROM imba_shared_projects sp
      WHERE sp.owner_user_id = ?
         OR EXISTS (SELECT 1 FROM imba_project_memberships m WHERE m.project_id = sp.project_id AND m.member_user_id = ?)
         OR EXISTS (SELECT 1 FROM imba_sync_tombstones t WHERE t.user_id = sp.owner_user_id AND t.scope_id = sp.project_id AND t.entity_type = 'membership' AND t.entity_id = ?)
    `).bind(actorUserId, actorUserId, actorUserId).all()).results ?? [];

    const matchRef = (id, name) =>
      id === ref || String(name ?? "").toLowerCase() === ref.toLowerCase() || (name && nameKey(name) === nameKey(ref));

    const matchedShared = sharedRows.find(r => matchRef(r.project_id, r.name));
    if (matchedShared) {
      let name = matchedShared.name;
      if (!name) {
        const p = await db.prepare("SELECT name FROM account_projects WHERE user_id=? AND id=?")
          .bind(matchedShared.owner_user_id, matchedShared.project_id).first();
        name = p?.name ?? "";
      }
      return { found: true, ownerUserId: matchedShared.owner_user_id, project: { id: matchedShared.project_id, name } };
    }

    // 2. Memberships without an imba_shared_projects entry (legacy/direct SQL seed).
    const memRows = (await db.prepare(`
      SELECT m.user_id, m.project_id, p.name, m.status
      FROM imba_project_memberships m
      LEFT JOIN account_projects p ON p.user_id = m.user_id AND p.id = m.project_id
      WHERE m.member_user_id = ?
      ORDER BY CASE WHEN m.status = 'active' THEN 0 ELSE 1 END, m.updated_at DESC
    `).bind(actorUserId).all()).results ?? [];
    const matchedMem = memRows.find(r => matchRef(r.project_id, r.name));
    if (matchedMem) {
      return { found: true, ownerUserId: matchedMem.user_id, project: { id: matchedMem.project_id, name: matchedMem.name ?? "" } };
    }

    // 3. Actor's own projects.
    const ownRows = (await db.prepare(
      "SELECT id, name FROM account_projects WHERE user_id=?"
    ).bind(actorUserId).all()).results ?? [];
    const matchedOwn = ownRows.find(r => matchRef(r.id, r.name));
    if (matchedOwn) {
      return { found: true, ownerUserId: actorUserId, project: { id: matchedOwn.id, name: matchedOwn.name } };
    }

    return { found: false, status: 404, reason: "project_not_found" };
  }

  return { found: false, status: 404, reason: "project_not_found" };
}

/**
 * Single Policy Enforcement Point (PEP) for IMBA Context Phase 1.
 * Resolves owner or active invited membership, rejects revoked/pending/outsider/tombstoned actors,
 * enforces role capabilities (`owner`, `admin`, `member`, `guest`), and returns deterministic
 * `historical_scope` filters (`from_join`, `explicit_subset`, `full_project`).
 */
export async function resolveAuthorizedProjectCorpus(db, actorUserId, {
  ownerUserId = null,
  projectId = null,
  projectRef = null,
  capability = "read",
} = {}) {
  await ensureImbaSchema(db);
  if (!actorUserId) {
    return { allowed: false, status: 401, reason: "unauthorized" };
  }

  const target = await resolveTargetProject(db, actorUserId, { ownerUserId, projectId, projectRef });
  if (!target.found) {
    return {
      allowed: false,
      status: target.status,
      reason: target.reason,
      ...(target.purgeCaches ? { purgeCaches: true, projectId: target.projectId } : {}),
    };
  }

  const resolvedOwner = target.ownerUserId;
  const project = target.project;

  const membership = await db.prepare(
    "SELECT role, status, historical_scope, history_cutoff_at, explicit_item_ids_json, revision, updated_at FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
  ).bind(resolvedOwner, project.id, actorUserId).first();

  const tombstone = await db.prepare(
    "SELECT revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=? ORDER BY revision DESC LIMIT 1"
  ).bind(resolvedOwner, project.id, actorUserId).first();

  if (actorUserId === resolvedOwner) {
    if (membership && membership.status !== "active") {
      return {
        allowed: false,
        status: 403,
        reason: `membership_${membership.status}`,
        ...(membership.status === "revoked" ? { purgeCaches: true, projectId: project.id } : {}),
      };
    }
    if (tombstone && (!membership || Number(tombstone.revision) >= Number(membership.revision))) {
      return { allowed: false, status: 403, reason: "membership_revoked", purgeCaches: true, projectId: project.id };
    }
    const denied = checkCapability("owner", capability);
    if (denied) return denied;
    return buildCorpusAuthz({
      ownerUserId: resolvedOwner,
      project,
      actorUserId,
      role: "owner",
      historicalScope: "full_project",
      historyCutoffAt: null,
      explicitItemIds: [],
    });
  }

  if (tombstone) {
    return { allowed: false, status: 403, reason: "membership_revoked", purgeCaches: true, projectId: project.id };
  }
  if (!membership) {
    return { allowed: false, status: 403, reason: "not_a_member" };
  }
  if (membership.status !== "active") {
    return {
      allowed: false,
      status: 403,
      reason: `membership_${membership.status}`,
      ...(membership.status === "revoked" ? { purgeCaches: true, projectId: project.id } : {}),
    };
  }
  if (!VALID_ROLES.has(membership.role)) {
    return { allowed: false, status: 403, reason: "invalid_role" };
  }

  const denied = checkCapability(membership.role, capability);
  if (denied) return denied;

  const historicalScope = VALID_HISTORICAL_SCOPES.has(membership.historical_scope)
    ? membership.historical_scope
    : "from_join";
  const historyCutoffAt = historicalScope === "from_join"
    ? (membership.history_cutoff_at || membership.updated_at || null)
    : null;
  const explicitItemIds = historicalScope === "explicit_subset"
    ? parseExplicitItemIds(membership.explicit_item_ids_json)
    : [];

  return buildCorpusAuthz({
    ownerUserId: resolvedOwner,
    project,
    actorUserId,
    role: membership.role,
    historicalScope,
    historyCutoffAt,
    explicitItemIds,
  });
}

/**
 * Lists all projects where `actorUserId` is an active owner or active member,
 * excluding revoked/pending/transferred-away projects.
 */
export async function listAuthorizedProjectsForUser(db, actorUserId) {
  await ensureImbaSchema(db);
  const seenIds = new Set();
  const projects = [];

  const candidateIds = new Set();
  const owned = (await db.prepare("SELECT id FROM account_projects WHERE user_id=?").bind(actorUserId).all()).results ?? [];
  for (const r of owned) candidateIds.add(r.id);
  const shared = (await db.prepare("SELECT project_id FROM imba_shared_projects WHERE owner_user_id=?").bind(actorUserId).all()).results ?? [];
  for (const r of shared) candidateIds.add(r.project_id);
  const memberOf = (await db.prepare("SELECT project_id FROM imba_project_memberships WHERE member_user_id=? AND status='active'").bind(actorUserId).all()).results ?? [];
  for (const r of memberOf) candidateIds.add(r.project_id);

  for (const projectId of candidateIds) {
    if (seenIds.has(projectId)) continue;
    const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, { projectId, capability: "read" });
    if (authz.allowed) {
      seenIds.add(projectId);
      projects.push(authz);
    }
  }
  return projects;
}

/**
 * Inspects active admins and active members for a project to enforce the strict last-admin invariant.
 */
export async function inspectProjectAdminState(db, ownerUserId, projectId, { targetUserId = null } = {}) {
  await ensureImbaSchema(db);
  const shared = await db.prepare(
    "SELECT project_id, owner_user_id, name FROM imba_shared_projects WHERE project_id=?"
  ).bind(projectId).first();
  const canonicalOwner = shared?.owner_user_id ?? ownerUserId;

  const { results: rows } = await db.prepare(
    "SELECT * FROM imba_project_memberships WHERE user_id=? AND project_id=?"
  ).bind(canonicalOwner, projectId).all();

  const activeMembers = new Set();
  const activeAdmins = new Set();
  const rowByMember = new Map(rows.map(r => [r.member_user_id, r]));

  const ownerRow = rowByMember.get(canonicalOwner);
  if (!ownerRow || ownerRow.status === "active") {
    activeMembers.add(canonicalOwner);
    if (!ownerRow || ownerRow.role === "owner" || ownerRow.role === "admin") {
      activeAdmins.add(canonicalOwner);
    }
  }

  for (const r of rows) {
    if (r.status === "active") {
      activeMembers.add(r.member_user_id);
      if (r.role === "owner" || r.role === "admin") {
        activeAdmins.add(r.member_user_id);
      }
    }
  }

  const otherActiveMembers = [...activeMembers].filter(id => id !== targetUserId);
  const otherActiveAdmins = [...activeAdmins].filter(id => id !== targetUserId);

  return {
    canonicalOwner,
    projectName: shared?.name ?? "",
    isShared: Boolean(shared) || rows.length > 0,
    activeMembers: [...activeMembers],
    activeAdmins: [...activeAdmins],
    otherActiveMembers,
    otherActiveAdmins,
    isTargetLastAdminWithOtherMembers: Boolean(
      targetUserId &&
      activeAdmins.has(targetUserId) &&
      otherActiveMembers.length > 0 &&
      otherActiveAdmins.length === 0
    ),
    rowByMember,
  };
}

/**
 * Builds SQL statements to re-link a shared project's ownership & storage namespace from
 * `fromOwnerUserId` to `toOwnerUserId` without triggering destructive ON DELETE CASCADE.
 */
export async function buildRelinkSharedProjectStatements(db, {
  projectId,
  fromOwnerUserId,
  toOwnerUserId,
  nowIso = new Date().toISOString(),
}) {
  await ensureImbaSchema(db);
  if (!fromOwnerUserId || !toOwnerUserId || fromOwnerUserId === toOwnerUserId) return [];

  const oldProj = await db.prepare("SELECT name FROM account_projects WHERE user_id=? AND id=?")
    .bind(fromOwnerUserId, projectId).first();
  const sharedProj = await db.prepare("SELECT name FROM imba_shared_projects WHERE project_id=?")
    .bind(projectId).first();
  const projectName = oldProj?.name || sharedProj?.name || projectId;

  const targetProj = await db.prepare("SELECT id FROM account_projects WHERE user_id=? AND id=?")
    .bind(toOwnerUserId, projectId).first();
  const targetState = await db.prepare("SELECT id FROM account_project_state WHERE user_id=? AND id=?")
    .bind(toOwnerUserId, projectId).first();

  let targetKey = nameKey(projectName) || projectId.toLowerCase();
  const existingKey = await db.prepare(
    "SELECT id FROM account_project_state WHERE user_id=? AND deleted=0 AND name_key=? AND id<>?"
  ).bind(toOwnerUserId, targetKey, projectId).first();
  if (existingKey) {
    targetKey = `${targetKey}\u001f${projectId}`;
  }

  const stmts = [];
  if (!targetProj) {
    stmts.push(
      db.prepare("INSERT INTO account_projects(user_id, id, name) VALUES (?, ?, ?) ON CONFLICT(user_id, id) DO NOTHING")
        .bind(toOwnerUserId, projectId, projectName)
    );
  }
  if (!targetState) {
    stmts.push(
      db.prepare("INSERT INTO account_project_state(user_id, id, revision, deleted, archived, name_key) VALUES (?, ?, 1, 0, 0, ?) ON CONFLICT(user_id, id) DO NOTHING")
        .bind(toOwnerUserId, projectId, targetKey)
    );
  }

  stmts.push(
    db.prepare(`
      INSERT INTO imba_shared_projects (project_id, owner_user_id, name, created_by_user_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(project_id) DO UPDATE SET
        owner_user_id = excluded.owner_user_id,
        name = CASE WHEN imba_shared_projects.name = '' THEN excluded.name ELSE imba_shared_projects.name END,
        updated_at = excluded.updated_at
    `).bind(projectId, toOwnerUserId, projectName, fromOwnerUserId, nowIso, nowIso),
    db.prepare("UPDATE imba_project_memberships SET user_id=? WHERE user_id=? AND project_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE imba_project_invitations SET user_id=? WHERE user_id=? AND project_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE imba_publications SET user_id=? WHERE user_id=? AND project_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE imba_context_items SET owner_user_id=? WHERE owner_user_id=? AND project_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE imba_context_revisions SET user_id=? WHERE user_id=? AND project_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE imba_sync_outbox SET user_id=? WHERE user_id=? AND scope_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE imba_sync_tombstones SET user_id=? WHERE user_id=? AND scope_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE account_project_cards SET organization_id=NULL, user_id=? WHERE user_id=? AND project_id=? AND NOT EXISTS (SELECT 1 FROM account_project_cards c2 WHERE c2.user_id=? AND c2.project_id=?)")
      .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId, projectId),
    db.prepare("UPDATE project_living_context SET user_id=? WHERE user_id=? AND project_id=? AND NOT EXISTS (SELECT 1 FROM project_living_context c2 WHERE c2.user_id=? AND c2.project_id=?)")
      .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId, projectId),
    db.prepare("UPDATE project_tasks SET owner_person_id=NULL, source_meeting_id=NULL, user_id=? WHERE user_id=? AND project_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE project_decisions SET source_meeting_id=NULL, user_id=? WHERE user_id=? AND project_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE project_ideas SET source_meeting_id=NULL, user_id=? WHERE user_id=? AND project_id=?")
      .bind(toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE project_repositories SET user_id=? WHERE user_id=? AND project_id=? AND NOT EXISTS (SELECT 1 FROM project_repositories r2 WHERE r2.user_id=? AND r2.project_id=? AND r2.repo_full_name=project_repositories.repo_full_name)")
      .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId, projectId),
    db.prepare("UPDATE context_correction_rules SET target_project_id=?, user_id=? WHERE user_id=? AND target_project_id=?")
      .bind(projectId, toOwnerUserId, fromOwnerUserId, projectId),
    db.prepare("UPDATE project_email_digests SET user_id=? WHERE user_id=? AND project_id=? AND NOT EXISTS (SELECT 1 FROM project_email_digests d2 WHERE d2.user_id=? AND d2.provider=project_email_digests.provider AND d2.thread_id=project_email_digests.thread_id)")
      .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId),
  );

  return stmts;
}

/**
 * Checks whether deleting `userId`'s account would orphan a shared project as the last admin,
 * and returns re-link statements for any shared projects with a surviving admin.
 */
export async function prepareAccountDeletionForSharedProjects(db, userId, nowIso = new Date().toISOString()) {
  await ensureImbaSchema(db);

  const projectIds = new Set();
  const sharedRows = (await db.prepare(
    "SELECT project_id FROM imba_shared_projects WHERE owner_user_id=?"
  ).bind(userId).all()).results ?? [];
  for (const r of sharedRows) projectIds.add(r.project_id);

  const memRows = (await db.prepare(
    "SELECT DISTINCT project_id FROM imba_project_memberships WHERE user_id=? OR member_user_id=?"
  ).bind(userId, userId).all()).results ?? [];
  for (const r of memRows) projectIds.add(r.project_id);

  const relinkStatements = [];
  for (const projectId of projectIds) {
    const shared = await db.prepare("SELECT owner_user_id FROM imba_shared_projects WHERE project_id=?")
      .bind(projectId).first();
    const { results: allMemRows } = await db.prepare(
      "SELECT * FROM imba_project_memberships WHERE project_id=?"
    ).bind(projectId).all();

    const ownerGuess = shared?.owner_user_id ?? allMemRows[0]?.user_id ?? userId;
    const state = await inspectProjectAdminState(db, ownerGuess, projectId, { targetUserId: userId });

    // Check if this is a real shared project (registered in imba_shared_projects OR other active member has an account_users row).
    let hasRealOtherActiveMember = false;
    if (shared && state.otherActiveMembers.length > 0) {
      hasRealOtherActiveMember = true;
    } else if (state.otherActiveMembers.length > 0) {
      for (const memberId of state.otherActiveMembers) {
        const userExists = await db.prepare("SELECT user_id FROM account_users WHERE user_id=?").bind(memberId).first();
        if (userExists) {
          hasRealOtherActiveMember = true;
          break;
        }
      }
    }

    if (!hasRealOtherActiveMember) continue;

    if (state.isTargetLastAdminWithOtherMembers) {
      return {
        blocked: true,
        status: 409,
        error: "last_admin_required",
        projectId,
      };
    }

    if (state.canonicalOwner === userId) {
      const survivingAdmin = state.otherActiveAdmins[0];
      if (!survivingAdmin) {
        return {
          blocked: true,
          status: 409,
          error: "last_admin_required",
          projectId,
        };
      }
      const stmts = await buildRelinkSharedProjectStatements(db, {
        projectId,
        fromOwnerUserId: userId,
        toOwnerUserId: survivingAdmin,
        nowIso,
      });
      relinkStatements.push(...stmts);
      relinkStatements.push(
        db.prepare(`
          UPDATE imba_project_memberships
          SET role='owner', historical_scope='full_project', revision=revision+1, updated_at=?
          WHERE user_id=? AND project_id=? AND member_user_id=?
        `).bind(nowIso, survivingAdmin, projectId, survivingAdmin)
      );
    }
  }

  return { blocked: false, relinkStatements };
}
