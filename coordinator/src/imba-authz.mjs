import { nameKey } from "./account-meetings.mjs";
import {
  SHARED_MEETINGS_IMBA_TRIGGERS, SHARED_MEETINGS_MEETING_TRIGGERS, SHARED_MEETINGS_TABLE,
} from "./imba-shared-meetings-schema.mjs";

export const VALID_ROLES = new Set(["owner", "admin", "member", "guest"]);
export const VALID_INVITE_ROLES = new Set(["admin", "member", "guest"]);
export const VALID_HISTORICAL_SCOPES = new Set(["from_join", "explicit_subset", "full_project"]);

const migratedDbs = new WeakSet();
// Concurrent requests in one isolate share the same migration instead of each racing its own
// ALTER. A second isolate still races, which is why every ALTER also tolerates the column
// another isolate just added rather than turning a cold deploy into a burst of 503s.
const inFlightMigrations = new WeakMap();

function isDuplicateColumn(error) {
  return /duplicate column name/i.test(String(error?.message ?? error ?? ""));
}

// Whether multi-user sharing is switched on for a database handle. The account worker sets this on
// every request from ACCOUNT_SHARED_PROJECTS / IMBA_SHARED_PROJECTS_ENABLED, so every caller of the
// policy point below (HTTP routes, sync, adapters, MCP) obeys the same switch. Unset (direct unit
// use without the worker) means enabled.
const sharedModeByDb = new WeakMap();
export function setSharedProjectsMode(db, enabled) {
  if (db && typeof db === "object") sharedModeByDb.set(db, Boolean(enabled));
}
function sharingDisabled(db) {
  return db && typeof db === "object" && sharedModeByDb.get(db) === false;
}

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
  const inFlight = inFlightMigrations.get(db);
  if (inFlight) return inFlight;
  const migration = runImbaSchemaMigration(db);
  inFlightMigrations.set(db, migration);
  try {
    await migration;
    migratedDbs.add(db);
  } finally {
    // Cleared on failure too, so a transient error does not pin every later caller to it.
    inFlightMigrations.delete(db);
  }
}

async function runImbaSchemaMigration(db) {
  const ensureColumns = async (table, columns) => {
    const info = await db.prepare(`PRAGMA table_info(${table})`).all();
    const existing = new Set((info?.results ?? []).map(row => row.name));
    if (existing.size === 0) return;
    for (const [colName, ddl] of columns) {
      if (!existing.has(colName)) {
        try {
          await db.prepare(`ALTER TABLE ${table} ADD COLUMN ${colName} ${ddl}`).run();
        } catch (error) {
          if (!isDuplicateColumn(error)) throw error;
        }
      }
    }
  };

  await ensureColumns("imba_project_memberships", [
    ["history_cutoff_at", "TEXT"],
    ["explicit_item_ids_json", "TEXT NOT NULL DEFAULT '[]'"],
    ["grant_id", "TEXT"],
  ]);
  await ensureColumns("imba_project_invitations", [
    ["history_cutoff_at", "TEXT"],
    ["explicit_item_ids_json", "TEXT NOT NULL DEFAULT '[]'"],
    ["retry_key", "TEXT"],
    ["issued_by_user_id", "TEXT"],
    ["issuer_grant_id", "TEXT"],
    ["issuer_grant_revision", "INTEGER"],
    ["rotation_id", "TEXT"],
    // ADR 0013: `user_id` is the project's owner and follows an ownership transfer, so it cannot
    // say who sent the invitation once a co-admin invites. NULL (older rows) reads as the owner.
    ["invited_by_user_id", "TEXT"],
    // Which of that person's verified addresses the invitation is shown as coming from.
    ["invited_by_email", "TEXT"],
  ]);
  // ADR 0013 item 1: pending invitations and account deletion look invitations up by address.
  // Not UNIQUE: a database that already holds two rows for one address must not fail this step.
  const invitationTable = await db.prepare("PRAGMA table_info(imba_project_invitations)").all();
  if ((invitationTable?.results ?? []).length > 0) {
    await db.prepare("CREATE INDEX IF NOT EXISTS idx_imba_invitation_retry ON imba_project_invitations(retry_key)").run();
    await db.prepare(`
      CREATE INDEX IF NOT EXISTS idx_imba_invitations_target_email
        ON imba_project_invitations(target_email)
    `).run();
  }
  // ADR 0013 item 5: the name a person chose to be shown by when they invite. Its own table, so no
  // existing table is altered, and created here because account deletion names it in its batch.
  await db.prepare(`
    CREATE TABLE IF NOT EXISTS account_display_names (
      user_id      TEXT PRIMARY KEY NOT NULL,
      display_name TEXT NOT NULL,
      updated_at   INTEGER NOT NULL
    )
  `).run();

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

  // ADR 0012 revision 4: when the owner turned the project's meeting sharing on. Meetings that
  // start before it are shared only on request.
  await ensureColumns("imba_project_auto_share", [["sharing_since", "TEXT"]]);
  await db.prepare(SHARED_MEETINGS_TABLE).run();
  // The same triggers are in account-workspace-imba.sql, which is how a deployed database gets
  // them. Creating them here covers a database that predates that file's copy.
  for (const trigger of SHARED_MEETINGS_IMBA_TRIGGERS) await db.prepare(trigger).run();
  // A database that only holds the context tables (some tests) has no meetings to follow.
  const meetingTables = await db.prepare(
    "SELECT COUNT(*) AS n FROM sqlite_master WHERE type='table' AND name IN ('account_meetings','account_meeting_projects')"
  ).first();
  if (Number(meetingTables?.n) === 2) {
    for (const trigger of SHARED_MEETINGS_MEETING_TRIGGERS) await db.prepare(trigger).run();
  }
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
  grantId = null,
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
    grantId,
    canAccessItem,
    filterPublications,
    filterRecords,
    filterOutboxEvents,
  };
}

export function canAccessProjectRepo(authz, repo) {
  if (!authz || !repo) return false;
  if (authz.historicalScope === "full_project") return true;
  if (authz.historicalScope === "from_join") {
    return authz.canAccessItem({ id: repo.id, updated_at: repo.updated_at, timestamp: repo.updated_at });
  }
  if (authz.historicalScope === "explicit_subset") {
    return authz.explicitItemIdSet.has(authz.project.id) || authz.canAccessItem({
      id: repo.id,
      itemId: repo.repo_full_name ?? repo.repoFullName,
    });
  }
  return false;
}

export async function isMeetingVisibleToAuthz(db, authz, meetingId) {
  const ownerId = authz?.ownerUserId;
  const normalizedMeetingId = String(meetingId ?? "").trim();
  if (!ownerId || !normalizedMeetingId) {
    return { visible: false, deleted: false, reason: "meeting_not_found" };
  }
  const meetingRow = await db.prepare(
    "SELECT id, deleted FROM account_meetings WHERE user_id=? AND lower(id)=lower(?)"
  ).bind(ownerId, normalizedMeetingId).first();
  if (meetingRow && Number(meetingRow.deleted) === 1) {
    return { visible: false, deleted: true, reason: "meeting_not_found" };
  }
  if (authz.actorUserId === ownerId) {
    return { visible: true, deleted: false, reason: null };
  }
  const visRow = await db.prepare(`
    SELECT visibility_mode FROM imba_meeting_visibility
    WHERE owner_user_id=? AND project_id=? AND lower(meeting_id)=lower(?)
  `).bind(ownerId, authz.project.id, normalizedMeetingId).first().catch(() => null);
  if (visRow && visRow.visibility_mode === "private_override") {
    return { visible: false, deleted: false, reason: "meeting_not_shared" };
  }
  const sharedRow = await db.prepare(`
    SELECT sm.meeting_id, sm.shared_at, sm.updated_at, m.start_at AS meeting_start_at
    FROM imba_shared_meetings sm
    LEFT JOIN account_meetings m ON m.user_id = sm.owner_user_id AND lower(m.id) = lower(sm.meeting_id)
    WHERE sm.owner_user_id=? AND sm.project_id=? AND lower(sm.meeting_id)=lower(?)
    LIMIT 1
  `).bind(ownerId, authz.project.id, normalizedMeetingId).first().catch(() => null);
  if (sharedRow) {
    const ts = sharedRow.meeting_start_at || sharedRow.shared_at || sharedRow.updated_at || null;
    if (authz.canAccessItem({ id: sharedRow.meeting_id, meetingId: sharedRow.meeting_id, timestamp: ts })) {
      return { visible: true, deleted: false, reason: null };
    }
  }
  const { results: pubs = [] } = await db.prepare(`
    SELECT id, project_id, meeting_id, revision_id, audience_json, published_by, published_at, revoked_at
    FROM imba_publications
    WHERE user_id=? AND project_id=? AND lower(meeting_id)=lower(?) AND revoked_at IS NULL
  `).bind(ownerId, authz.project.id, normalizedMeetingId).all().catch(() => ({ results: [] }));
  if (authz.filterPublications(pubs).length > 0) {
    return { visible: true, deleted: false, reason: null };
  }
  return { visible: false, deleted: false, reason: "meeting_not_shared" };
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

/**
 * A shared project lives in its owner's namespace. Once that owner deletes the project, the
 * membership rows a legacy database happens to keep (its ON DELETE CASCADE is gone on fresh
 * databases) must not keep answering: an `imba_shared_projects` row alone is not access.
 */
async function sharedProjectIsDeleted(db, ownerUserId, projectId) {
  const nameRow = await db.prepare("SELECT id FROM account_projects WHERE user_id=? AND id=?")
    .bind(ownerUserId, projectId).first();
  if (!nameRow) return true;
  const state = await db.prepare("SELECT deleted FROM account_project_state WHERE user_id=? AND id=?")
    .bind(ownerUserId, projectId).first();
  return Boolean(state) && Number(state.deleted) === 1;
}

async function resolveTargetProject(db, actorUserId, { ownerUserId = null, projectId = null, projectRef = null }) {
  if (projectId) {
    const shared = await db.prepare(
      "SELECT project_id, owner_user_id, name, created_by_user_id FROM imba_shared_projects WHERE project_id=?"
    ).bind(projectId).first();

    if (shared) {
      if (await sharedProjectIsDeleted(db, shared.owner_user_id, shared.project_id)) {
        return { found: false, status: 404, reason: "project_not_found" };
      }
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
    const ownProj = await db.prepare(`
      SELECT p.id, p.name
      FROM account_projects p
      LEFT JOIN account_project_state s ON s.user_id = p.user_id AND s.id = p.id
      WHERE p.user_id=? AND p.id=? AND (s.id IS NULL OR s.deleted = 0)
    `).bind(actorUserId, projectId).first();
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
      if (await sharedProjectIsDeleted(db, matchedShared.owner_user_id, matchedShared.project_id)) {
        return { found: false, status: 404, reason: "project_not_found" };
      }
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
    const ownRows = (await db.prepare(`
      SELECT p.id, p.name
      FROM account_projects p
      LEFT JOIN account_project_state s ON s.user_id = p.user_id AND s.id = p.id
      WHERE p.user_id=? AND (s.id IS NULL OR s.deleted = 0)
    `).bind(actorUserId).all()).results ?? [];
    const matchedOwn = ownRows.find(r => matchRef(r.id, r.name));
    if (matchedOwn) {
      return { found: true, ownerUserId: actorUserId, project: { id: matchedOwn.id, name: matchedOwn.name } };
    }

    return { found: false, status: 404, reason: "project_not_found" };
  }

  return { found: false, status: 404, reason: "project_not_found" };
}

/**
 * Single Policy Enforcement Point (PEP) for Imba-Context Phase 1.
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
  if (resolvedOwner !== actorUserId && sharingDisabled(db)) {
    return { allowed: false, status: 404, reason: "project_not_found" };
  }

  const membership = await db.prepare(
    "SELECT role, status, historical_scope, history_cutoff_at, explicit_item_ids_json, revision, updated_at, grant_id FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?"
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
    // An account with no membership row of any status must not be able to tell a real project id
    // from one it invented: both answer 404. `membership_revoked` and `membership_pending_approval`
    // stay 403 above, because those actors already know the project exists.
    return { allowed: false, status: 404, reason: "project_not_found" };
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
    grantId: membership.grant_id,
  });
}

/**
 * Lists all projects where `actorUserId` is an active owner or active member,
 * excluding revoked/pending/transferred-away projects.
 */
export async function listAuthorizedProjectsForUser(db, actorUserId, { includeOwn = true } = {}) {
  await ensureImbaSchema(db);
  const seenIds = new Set();
  const projects = [];

  const candidateIds = new Set();
  if (includeOwn) {
    const owned = (await db.prepare("SELECT id FROM account_projects WHERE user_id=?").bind(actorUserId).all()).results ?? [];
    for (const r of owned) candidateIds.add(r.id);
    const shared = (await db.prepare("SELECT project_id FROM imba_shared_projects WHERE owner_user_id=?").bind(actorUserId).all()).results ?? [];
    for (const r of shared) candidateIds.add(r.project_id);
  }
  const memberOf = (await db.prepare("SELECT project_id FROM imba_project_memberships WHERE member_user_id=? AND status='active'").bind(actorUserId).all()).results ?? [];
  for (const r of memberOf) candidateIds.add(r.project_id);

  for (const projectId of candidateIds) {
    if (seenIds.has(projectId)) continue;
    const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, { projectId, capability: "read" });
    if (authz.allowed) {
      if (!includeOwn && authz.ownerUserId === actorUserId) continue;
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
 * Inspects relinked tables for PK or UNIQUE constraint collisions that cannot be safely
 * deduplicated (cross-project same-ID rows or distinct content in the same project).
 */
export async function detectRelinkSharedProjectConflicts(db, {
  projectId,
  fromOwnerUserId,
  toOwnerUserId,
}) {
  await ensureImbaSchema(db);
  if (!fromOwnerUserId || !toOwnerUserId || fromOwnerUserId === toOwnerUserId) return [];
  const conflicts = [];

  const idScopedChecks = [
    { table: "project_tasks", ownerCol: "user_id", projectCol: "project_id", sigCol: "title" },
    { table: "project_decisions", ownerCol: "user_id", projectCol: "project_id", sigCol: "decision" },
    { table: "project_ideas", ownerCol: "user_id", projectCol: "project_id", sigCol: "title" },
    { table: "project_repositories", ownerCol: "user_id", projectCol: "project_id", sigCol: "repo_full_name" },
    { table: "context_correction_rules", ownerCol: "user_id", projectCol: "target_project_id", sigCol: "match_phrase" },
    { table: "project_email_digests", ownerCol: "user_id", projectCol: "project_id", sigCol: "subject" },
    { table: "imba_context_items", ownerCol: "owner_user_id", projectCol: "project_id", sigCol: "title" },
    { table: "imba_context_revisions", ownerCol: "user_id", projectCol: "project_id", sigCol: "summary_md" },
    { table: "imba_publications", ownerCol: "user_id", projectCol: "project_id", sigCol: "meeting_id" },
  ];

  for (const cfg of idScopedChecks) {
    const { results } = await db.prepare(`
      SELECT s.id AS id, d.${cfg.projectCol} AS dest_project_id, s.${cfg.sigCol} AS src_sig, d.${cfg.sigCol} AS dest_sig
      FROM ${cfg.table} s
      JOIN ${cfg.table} d ON d.${cfg.ownerCol}=? AND d.id=s.id
      WHERE s.${cfg.ownerCol}=? AND s.${cfg.projectCol}=?
    `).bind(toOwnerUserId, fromOwnerUserId, projectId).all();
    for (const row of results ?? []) {
      if (row.dest_project_id !== projectId || String(row.src_sig ?? "") !== String(row.dest_sig ?? "")) {
        conflicts.push({ table: cfg.table, reason: "pk_collision", id: row.id, destProjectId: row.dest_project_id });
      }
    }
  }

  // Additional UNIQUE constraints on repo_full_name and (provider, thread_id)
  const { results: repoConflicts } = await db.prepare(`
    SELECT s.id AS src_id, d.id AS dest_id, s.repo_full_name
    FROM project_repositories s
    JOIN project_repositories d ON d.user_id=? AND d.project_id=s.project_id AND d.repo_full_name=s.repo_full_name
    WHERE s.user_id=? AND s.project_id=? AND d.id <> s.id
  `).bind(toOwnerUserId, fromOwnerUserId, projectId).all();
  for (const row of repoConflicts ?? []) {
    conflicts.push({ table: "project_repositories", reason: "unique_repo_collision", repo: row.repo_full_name });
  }

  const { results: mailConflicts } = await db.prepare(`
    SELECT s.id AS src_id, d.project_id AS dest_project_id, s.provider, s.thread_id, s.subject AS src_sig, d.subject AS dest_sig
    FROM project_email_digests s
    JOIN project_email_digests d ON d.user_id=? AND d.provider=s.provider AND d.thread_id=s.thread_id
    WHERE s.user_id=? AND s.project_id=?
  `).bind(toOwnerUserId, fromOwnerUserId, projectId).all();
  for (const row of mailConflicts ?? []) {
    if (row.dest_project_id !== projectId || String(row.src_sig ?? "") !== String(row.dest_sig ?? "")) {
      conflicts.push({ table: "project_email_digests", reason: "unique_thread_collision", threadId: row.thread_id });
    }
  }

  return conflicts;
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

  // The admin these rows are handed to is read once, long before the batch commits, and can delete
  // their own account in between. Every statement therefore re-checks that the account still exists
  // at the moment it runs: a stale plan then moves nothing instead of stranding a project on a
  // namespace nobody owns. The whole relink is one D1 batch, so it is all-or-nothing either way.
  const alive = "EXISTS (SELECT 1 FROM account_users WHERE user_id=?)";

  // A namespace that has already synced this project holds rows with the same keys, and an
  // unguarded `UPDATE ... SET user_id` would raise the primary key and roll the batch back, leaving
  // the account permanently undeletable. Each row moves only where its key is free; what cannot
  // move is a duplicate of a row the new namespace already has, so it is dropped rather than left
  // dangling in a namespace that is going away.
  const relinkRows = (table, ownerColumn, scopeColumn, keyColumns, extraSet = "", globalPkCheck = true) => {
    const scopeGuard = globalPkCheck ? "" : ` AND dup.${scopeColumn}=${table}.${scopeColumn}`;
    const sameKey = keyColumns.map(col => `dup.${col} = ${table}.${col}`).join(" AND ");
    const scope = `WHERE ${ownerColumn}=? AND ${scopeColumn}=? AND ${alive}`;
    const setExtra = extraSet ? `${extraSet}, ` : "";
    return [
      db.prepare(`UPDATE ${table} SET ${setExtra}${ownerColumn}=? ${scope}
        AND NOT EXISTS (SELECT 1 FROM ${table} dup WHERE dup.${ownerColumn}=?${scopeGuard} AND ${sameKey})`)
        .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId, toOwnerUserId),
      db.prepare(`DELETE FROM ${table} ${scope}`).bind(fromOwnerUserId, projectId, toOwnerUserId),
    ];
  };

  const optionalTables = new Set(
    ((await db.prepare(
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('imba_whatsapp_findings','imba_console_project_links','imba_console_work_orders','imba_console_execution_reports')"
    ).all()).results ?? []).map(r => r.name)
  );

  const stmts = [];
  if (!targetProj) {
    stmts.push(
      db.prepare(`INSERT INTO account_projects(user_id, id, name) SELECT ?, ?, ? WHERE ${alive}
        ON CONFLICT(user_id, id) DO NOTHING`)
        .bind(toOwnerUserId, projectId, projectName, toOwnerUserId)
    );
  }
  if (!targetState) {
    stmts.push(
      db.prepare(`INSERT INTO account_project_state(user_id, id, revision, deleted, archived, name_key)
        SELECT ?, ?, 1, 0, 0, ? WHERE ${alive} ON CONFLICT(user_id, id) DO NOTHING`)
        .bind(toOwnerUserId, projectId, targetKey, toOwnerUserId)
    );
  }

  stmts.push(
    db.prepare(`
      INSERT INTO imba_shared_projects (project_id, owner_user_id, name, created_by_user_id, created_at, updated_at)
      SELECT ?, ?, ?, ?, ?, ? WHERE ${alive}
      ON CONFLICT(project_id) DO UPDATE SET
        owner_user_id = excluded.owner_user_id,
        name = CASE WHEN imba_shared_projects.name = '' THEN excluded.name ELSE imba_shared_projects.name END,
        updated_at = excluded.updated_at
    `).bind(projectId, toOwnerUserId, projectName, fromOwnerUserId, nowIso, nowIso, toOwnerUserId),
    ...relinkRows("imba_project_memberships", "user_id", "project_id", ["member_user_id"], "", false),
    ...relinkRows("imba_project_invitations", "user_id", "project_id", ["id"]),
    ...relinkRows("imba_publications", "user_id", "project_id", ["id"]),
    ...relinkRows("imba_context_items", "owner_user_id", "project_id", ["id"]),
    ...relinkRows("imba_context_revisions", "user_id", "project_id", ["id"]),
    ...relinkRows("imba_sync_outbox", "user_id", "scope_id", ["id"]),
    ...relinkRows("imba_sync_tombstones", "user_id", "scope_id", ["entity_type", "entity_id"], "", false),
    ...relinkRows("account_project_cards", "user_id", "project_id", ["project_id"], "organization_id=NULL", false),
    ...relinkRows("project_living_context", "user_id", "project_id", ["project_id"], "", false),
    ...relinkRows("project_tasks", "user_id", "project_id", ["id"], "owner_person_id=NULL, source_meeting_id=NULL"),
    ...relinkRows("project_decisions", "user_id", "project_id", ["id"], "source_meeting_id=NULL"),
    ...relinkRows("project_ideas", "user_id", "project_id", ["id"], "source_meeting_id=NULL"),
    db.prepare(`UPDATE project_repositories SET user_id=? WHERE user_id=? AND project_id=? AND ${alive}
      AND NOT EXISTS (SELECT 1 FROM project_repositories r2 WHERE r2.user_id=? AND r2.id=project_repositories.id)
      AND NOT EXISTS (SELECT 1 FROM project_repositories r3 WHERE r3.user_id=? AND r3.project_id=project_repositories.project_id AND r3.repo_full_name=project_repositories.repo_full_name)`)
      .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId, toOwnerUserId, toOwnerUserId),
    db.prepare(`DELETE FROM project_repositories WHERE user_id=? AND project_id=? AND ${alive}`)
      .bind(fromOwnerUserId, projectId, toOwnerUserId),
    ...relinkRows("context_correction_rules", "user_id", "target_project_id", ["id"]),
    db.prepare(`UPDATE project_email_digests SET user_id=? WHERE user_id=? AND project_id=? AND ${alive}
      AND NOT EXISTS (SELECT 1 FROM project_email_digests d2 WHERE d2.user_id=? AND d2.provider=project_email_digests.provider AND d2.thread_id=project_email_digests.thread_id)
      AND NOT EXISTS (SELECT 1 FROM project_email_digests d3 WHERE d3.user_id=? AND d3.id=project_email_digests.id)`)
      .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId, toOwnerUserId, toOwnerUserId),
    db.prepare(`DELETE FROM project_email_digests WHERE user_id=? AND project_id=? AND ${alive}`)
      .bind(fromOwnerUserId, projectId, toOwnerUserId),
  );

  if (optionalTables.has("imba_whatsapp_findings")) {
    stmts.push(
      db.prepare(`UPDATE imba_whatsapp_findings SET user_id=? WHERE user_id=? AND project_id=? AND ${alive}
        AND NOT EXISTS (SELECT 1 FROM imba_whatsapp_findings w2 WHERE w2.user_id=? AND w2.id=imba_whatsapp_findings.id)
        AND NOT EXISTS (SELECT 1 FROM imba_whatsapp_findings w3 WHERE w3.user_id=? AND w3.project_id=imba_whatsapp_findings.project_id AND w3.chat_id=imba_whatsapp_findings.chat_id AND w3.dedup_fingerprint=imba_whatsapp_findings.dedup_fingerprint)`)
        .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId, toOwnerUserId, toOwnerUserId),
      db.prepare(`DELETE FROM imba_whatsapp_findings WHERE user_id=? AND project_id=? AND ${alive}`)
        .bind(fromOwnerUserId, projectId, toOwnerUserId),
    );
  }
  if (optionalTables.has("imba_console_project_links")) {
    stmts.push(
      ...relinkRows("imba_console_project_links", "user_id", "context_project_id", ["context_project_id"]),
    );
  }
  if (optionalTables.has("imba_console_work_orders")) {
    stmts.push(
      db.prepare(`UPDATE imba_console_work_orders SET user_id=? WHERE user_id=? AND project_id=? AND ${alive}
        AND NOT EXISTS (SELECT 1 FROM imba_console_work_orders c2 WHERE c2.work_order_id=imba_console_work_orders.work_order_id AND c2.user_id=?)`)
        .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId, toOwnerUserId),
    );
  }
  if (optionalTables.has("imba_console_execution_reports")) {
    stmts.push(
      db.prepare(`UPDATE imba_console_execution_reports SET user_id=? WHERE user_id=? AND project_id=? AND ${alive}
        AND NOT EXISTS (SELECT 1 FROM imba_console_execution_reports r2 WHERE r2.user_id=? AND r2.dedupe_key=imba_console_execution_reports.dedupe_key)`)
        .bind(toOwnerUserId, fromOwnerUserId, projectId, toOwnerUserId, toOwnerUserId),
    );
  }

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

    // A project whose canonical owner is somebody else, still holding an account, keeps its admin
    // when this user leaves: the project has an owner, so there is nothing to hand over and no
    // reason to refuse the deletion. Removing this user's own membership row is enough.
    if (shared?.owner_user_id && shared.owner_user_id !== userId) {
      const ownerExists = await db.prepare("SELECT user_id FROM account_users WHERE user_id=?")
        .bind(shared.owner_user_id).first();
      if (ownerExists) continue;
    }

    // Blocking has to say how to get unblocked: which project, what to do, and who can be promoted
    // or made owner. Without that the client can only repeat a 409 it cannot act on.
    const blockedBy = () => ({
      blocked: true,
      status: 409,
      error: "last_admin_required",
      projectId,
      requiredAction: "transfer_or_promote",
      candidateMemberUserIds: state.otherActiveMembers,
    });

    if (state.isTargetLastAdminWithOtherMembers) return blockedBy();

    if (state.canonicalOwner === userId) {
      const survivingAdmin = state.otherActiveAdmins[0];
      if (!survivingAdmin) return blockedBy();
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

  // Rows that survive the handover must not still name the account that left. These run after the
  // relink, so they reach exactly the rows the surviving admin inherited, and they are harmless on
  // the rows the rest of the deletion is about to remove anyway.
  relinkStatements.push(
    db.prepare("UPDATE imba_shared_projects SET created_by_user_id='deleted-user' WHERE created_by_user_id=?")
      .bind(userId),
    db.prepare("UPDATE imba_context_items SET author_user_id='deleted-user' WHERE author_user_id=?")
      .bind(userId),
    db.prepare("UPDATE project_email_digests SET account_email='' WHERE account_email IN (SELECT email FROM account_emails WHERE user_id=?)")
      .bind(userId),
  );

  return { blocked: false, relinkStatements };
}
