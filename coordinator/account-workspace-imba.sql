-- Imba-Context additive domain schema (HAL-2, HAL-4, HAL-14, HAL-3, HAL-15, HAL-16).
-- Applied after account-workspace-context.sql; preserves all existing tables and semantics.
--
-- A database created before this revision still carries the `ON DELETE CASCADE` foreign keys that
-- pointed imba_project_memberships, imba_project_invitations and imba_publications at
-- account_projects. `CREATE TABLE IF NOT EXISTS` never rebuilds a table, so those keys outlive this
-- file and a fresh database has none. Code must therefore rely on neither: deleting a project
-- removes the rows explicitly (see `sharedProjectCleanup` in src/account-projects.mjs), and account
-- deletion re-links a shared project to its surviving admin before any personal row is removed.

CREATE TABLE IF NOT EXISTS imba_shared_projects (
    project_id         TEXT PRIMARY KEY,
    owner_user_id      TEXT NOT NULL,
    name               TEXT NOT NULL DEFAULT '',
    created_by_user_id TEXT NOT NULL,
    created_at         TEXT NOT NULL,
    updated_at         TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_imba_shared_projects_owner
    ON imba_shared_projects(owner_user_id, project_id);

CREATE TABLE IF NOT EXISTS imba_project_memberships (
    user_id                TEXT NOT NULL,
    project_id             TEXT NOT NULL,
    member_user_id         TEXT NOT NULL,
    member_email           TEXT NOT NULL,
    role                   TEXT NOT NULL CHECK (role IN ('owner', 'admin', 'member', 'guest')),
    status                 TEXT NOT NULL CHECK (status IN ('active', 'pending_approval', 'revoked')),
    historical_scope       TEXT NOT NULL DEFAULT 'from_join' CHECK (historical_scope IN ('from_join', 'explicit_subset', 'full_project')),
    history_cutoff_at      TEXT,
    explicit_item_ids_json TEXT NOT NULL DEFAULT '[]',
    grant_id               TEXT,
    revision               INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at             TEXT NOT NULL,
    revoked_at             TEXT,
    PRIMARY KEY (user_id, project_id, member_user_id)
);

CREATE INDEX IF NOT EXISTS idx_imba_memberships_member
    ON imba_project_memberships(member_user_id, status, project_id);

CREATE TABLE IF NOT EXISTS imba_project_invitations (
    user_id                TEXT NOT NULL,
    id                     TEXT NOT NULL,
    project_id             TEXT NOT NULL,
    target_email           TEXT NOT NULL,
    rotation_id            TEXT,
    retry_key              TEXT,
    issued_by_user_id      TEXT,
    issuer_grant_id        TEXT,
    issuer_grant_revision  INTEGER,
    role                   TEXT NOT NULL CHECK (role IN ('admin', 'member', 'guest')),
    token_hash             TEXT NOT NULL UNIQUE,
    historical_scope       TEXT NOT NULL DEFAULT 'from_join' CHECK (historical_scope IN ('from_join', 'explicit_subset', 'full_project')),
    history_cutoff_at      TEXT,
    explicit_item_ids_json TEXT NOT NULL DEFAULT '[]',
    requires_approval      INTEGER NOT NULL DEFAULT 0 CHECK (requires_approval IN (0, 1)),
    expires_at             INTEGER NOT NULL,
    consumed_at            INTEGER,
    consumed_by_user_id    TEXT,
    revoked_at             INTEGER,
    created_at             INTEGER NOT NULL,
    -- ADR 0013: who sent it. user_id is the project owner and moves with an ownership transfer.
    invited_by_user_id     TEXT,
    invited_by_email       TEXT,
    PRIMARY KEY (user_id, id)
);

CREATE INDEX IF NOT EXISTS idx_imba_invitations_target_email
    ON imba_project_invitations(target_email);

-- ADR 0013 item 5: the name a person chose to be shown by when they invite someone.
CREATE TABLE IF NOT EXISTS account_display_names (
    user_id      TEXT PRIMARY KEY NOT NULL,
    display_name TEXT NOT NULL,
    updated_at   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS imba_source_bindings (
    user_id              TEXT NOT NULL,
    id                   TEXT NOT NULL,
    project_id           TEXT,
    adapter              TEXT NOT NULL,
    external_resource_id TEXT NOT NULL,
    scope                TEXT NOT NULL,
    credential_ref       TEXT,
    state                TEXT NOT NULL CHECK (state IN ('detected', 'requires_permission', 'ready', 'denied', 'expired', 'offline', 'partial_coverage', 'revoked')),
    coverage_json        TEXT NOT NULL DEFAULT '{}',
    cursor               TEXT,
    last_sync_at         TEXT,
    revision             INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    revoked_at           TEXT,
    PRIMARY KEY (user_id, id)
);

CREATE INDEX IF NOT EXISTS idx_imba_source_bindings_project
    ON imba_source_bindings(user_id, project_id, adapter);

CREATE TABLE IF NOT EXISTS imba_sync_tombstones (
    user_id     TEXT NOT NULL,
    scope_id    TEXT NOT NULL,
    entity_type TEXT NOT NULL,
    entity_id   TEXT NOT NULL,
    deleted_at  TEXT NOT NULL,
    deleted_by  TEXT NOT NULL,
    revision    INTEGER NOT NULL CHECK (revision > 0),
    PRIMARY KEY (user_id, scope_id, entity_type, entity_id)
);

CREATE TABLE IF NOT EXISTS imba_sync_outbox (
    user_id         TEXT NOT NULL,
    id              TEXT NOT NULL,
    scope_id        TEXT NOT NULL,
    idempotency_key TEXT NOT NULL UNIQUE,
    event_type      TEXT NOT NULL,
    payload_json    TEXT NOT NULL,
    revision        INTEGER NOT NULL CHECK (revision > 0),
    created_at      TEXT NOT NULL,
    acked_at        TEXT,
    PRIMARY KEY (user_id, id)
);

CREATE INDEX IF NOT EXISTS idx_imba_sync_outbox_scope
    ON imba_sync_outbox(user_id, scope_id, revision);

CREATE TABLE IF NOT EXISTS imba_context_revisions (
    user_id              TEXT NOT NULL,
    id                   TEXT NOT NULL,
    project_id           TEXT,
    session_id           TEXT NOT NULL,
    transcript_rev       INTEGER NOT NULL CHECK (transcript_rev > 0),
    stage                TEXT NOT NULL CHECK (stage IN ('captured', 'transcribed', 'synthesizing', 'md_pending', 'draft', 'reviewed', 'indexed')),
    model_version        TEXT NOT NULL DEFAULT '',
    prompt_version       TEXT NOT NULL DEFAULT '',
    review_state         TEXT NOT NULL DEFAULT 'draft' CHECK (review_state IN ('draft', 'reviewed', 'rejected')),
    summary_md           TEXT NOT NULL DEFAULT '',
    planner_json         TEXT NOT NULL DEFAULT '{}',
    decisions_audit_json TEXT NOT NULL DEFAULT '{}',
    revision             INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    created_at           TEXT NOT NULL,
    updated_at           TEXT NOT NULL,
    PRIMARY KEY (user_id, id)
);

CREATE TABLE IF NOT EXISTS imba_publications (
    user_id         TEXT NOT NULL,
    id              TEXT NOT NULL,
    project_id      TEXT NOT NULL,
    meeting_id      TEXT NOT NULL,
    revision_id     TEXT NOT NULL,
    audience_json   TEXT NOT NULL,
    artifact_type   TEXT NOT NULL CHECK (artifact_type IN ('meeting_full', 'context_export')),
    transcript_text TEXT,
    summary_md      TEXT NOT NULL,
    published_by    TEXT NOT NULL,
    published_at    TEXT NOT NULL,
    revoked_at      TEXT,
    PRIMARY KEY (user_id, id)
);

CREATE INDEX IF NOT EXISTS idx_imba_publications_project
    ON imba_publications(user_id, project_id, published_at);

CREATE TABLE IF NOT EXISTS imba_source_evidence (
    user_id            TEXT NOT NULL,
    id                 TEXT NOT NULL,
    binding_id         TEXT NOT NULL,
    project_id         TEXT NOT NULL,
    external_id        TEXT NOT NULL,
    content_rev        TEXT NOT NULL,
    source_ref         TEXT NOT NULL,
    title              TEXT NOT NULL,
    excerpt            TEXT NOT NULL,
    observed_at        TEXT NOT NULL,
    visibility         TEXT NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'project_shared')),
    untrusted_evidence INTEGER NOT NULL DEFAULT 1 CHECK (untrusted_evidence = 1),
    revoked_at         TEXT,
    PRIMARY KEY (user_id, id),
    UNIQUE (user_id, binding_id, external_id, content_rev)
);

CREATE TABLE IF NOT EXISTS imba_whatsapp_findings (
    user_id           TEXT NOT NULL,
    id                TEXT NOT NULL,
    project_id        TEXT NOT NULL,
    chat_id           TEXT NOT NULL,
    finding           TEXT NOT NULL,
    observed_at       TEXT NOT NULL,
    opaque_source_ref TEXT NOT NULL,
    dedup_fingerprint TEXT NOT NULL,
    observed_from     TEXT NOT NULL,
    observed_to       TEXT NOT NULL,
    revoked_at        TEXT,
    PRIMARY KEY (user_id, id),
    UNIQUE (user_id, project_id, chat_id, dedup_fingerprint)
);

CREATE TABLE IF NOT EXISTS imba_direct_transcription_usage (
    user_id       TEXT NOT NULL,
    month_key     TEXT NOT NULL,
    request_count INTEGER NOT NULL DEFAULT 0,
    updated_at    TEXT NOT NULL,
    PRIMARY KEY (user_id, month_key)
);

-- Phase 2: Epistemic hierarchy items (stakeholder interviews, technical decisions, technical evidence).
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
);

CREATE INDEX IF NOT EXISTS idx_imba_context_items_project
    ON imba_context_items(owner_user_id, project_id, artifact_kind, visibility, occurred_at);

-- Phase 2: Per-(project, user) meeting auto-share preference and internal domain list.
CREATE TABLE IF NOT EXISTS imba_project_auto_share (
    project_id                  TEXT NOT NULL,
    user_id                     TEXT NOT NULL,
    auto_share_project_meetings INTEGER NOT NULL DEFAULT 0 CHECK (auto_share_project_meetings IN (0, 1)),
    internal_domains_json       TEXT NOT NULL DEFAULT '[]',
    updated_at                  TEXT NOT NULL,
    -- ADR 0012 revision 4: when the owner turned meeting sharing on. An existing database gets
    -- this column from ensureImbaSchema's tolerant ADD COLUMN.
    sharing_since               TEXT,
    PRIMARY KEY (project_id, user_id)
);

-- Phase 2: Per-meeting visibility override and Calendar audience signal (separate from confirmed attendees).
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
);

CREATE INDEX IF NOT EXISTS idx_imba_meeting_visibility_project
    ON imba_meeting_visibility(owner_user_id, project_id, visibility_mode);

-- ADR 0012 revision 4: meetings shared with a project. Generated from
-- src/imba-shared-meetings-schema.mjs; keep the two in step. Never drop imba_shared_meetings
-- without dropping these triggers first: the ones on the meeting tables would then fail every
-- meeting write.
CREATE TABLE IF NOT EXISTS imba_shared_meetings (
    owner_user_id TEXT NOT NULL,
    project_id    TEXT NOT NULL,
    meeting_id    TEXT NOT NULL,
    recording_id  TEXT NOT NULL,
    summary_md    TEXT NOT NULL DEFAULT '',
    shared_at     TEXT NOT NULL,
    updated_at    TEXT NOT NULL,
    PRIMARY KEY (owner_user_id, project_id, meeting_id)
    );

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_switch_off AFTER UPDATE ON imba_project_auto_share
    WHEN NEW.auto_share_project_meetings<>1
    BEGIN DELETE FROM imba_shared_meetings WHERE owner_user_id=NEW.user_id AND lower(project_id)=lower(NEW.project_id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_switch_gone AFTER DELETE ON imba_project_auto_share
    BEGIN DELETE FROM imba_shared_meetings WHERE owner_user_id=OLD.user_id AND lower(project_id)=lower(OLD.project_id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_private_new AFTER INSERT ON imba_meeting_visibility
    WHEN NEW.visibility_mode='private_override'
    BEGIN DELETE FROM imba_shared_meetings WHERE owner_user_id=NEW.owner_user_id AND meeting_id=lower(NEW.meeting_id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_private_set AFTER UPDATE ON imba_meeting_visibility
    WHEN NEW.visibility_mode='private_override'
    BEGIN DELETE FROM imba_shared_meetings WHERE owner_user_id=NEW.owner_user_id AND meeting_id=lower(NEW.meeting_id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_project_gone AFTER DELETE ON imba_shared_projects
    BEGIN DELETE FROM imba_shared_meetings WHERE lower(project_id)=lower(OLD.project_id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_project_moved AFTER UPDATE OF owner_user_id ON imba_shared_projects
    WHEN NEW.owner_user_id<>OLD.owner_user_id
    BEGIN DELETE FROM imba_shared_meetings WHERE lower(project_id)=lower(OLD.project_id);
    UPDATE imba_project_auto_share SET auto_share_project_meetings=0, sharing_since=NULL
    WHERE lower(project_id)=lower(OLD.project_id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_meeting_deleted AFTER UPDATE OF deleted ON account_meetings
    WHEN NEW.deleted<>0
    BEGIN DELETE FROM imba_shared_meetings WHERE owner_user_id=NEW.user_id AND meeting_id=lower(NEW.id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_meeting_gone AFTER DELETE ON account_meetings
    BEGIN DELETE FROM imba_shared_meetings WHERE owner_user_id=OLD.user_id AND meeting_id=lower(OLD.id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_unassigned AFTER DELETE ON account_meeting_projects
    BEGIN DELETE FROM imba_shared_meetings WHERE owner_user_id=OLD.user_id AND meeting_id=lower(OLD.meeting_id) AND lower(project_id)=lower(OLD.project_id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_reassigned AFTER UPDATE ON account_meeting_projects
    BEGIN DELETE FROM imba_shared_meetings WHERE owner_user_id=NEW.user_id AND meeting_id=lower(NEW.meeting_id) AND lower(project_id)<>lower(NEW.project_id); END;

CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_assigned AFTER INSERT ON account_meeting_projects
    BEGIN DELETE FROM imba_shared_meetings WHERE owner_user_id=NEW.user_id AND meeting_id=lower(NEW.meeting_id) AND lower(project_id)<>lower(NEW.project_id); END;
