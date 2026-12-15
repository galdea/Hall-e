-- AI Project Context Engine schema (Phase 1).
-- Applied after account-meetings, account-projects, account-sync-projects, and account-versions.
-- Preserves full backwards compatibility with 1:1 account_meeting_projects while enabling
-- 1:N topic segmentation, banter filtering, speaker inference, living context, tasks, and audit logs.

CREATE TABLE IF NOT EXISTS account_organizations (
    user_id    TEXT NOT NULL,
    id         TEXT NOT NULL,
    name       TEXT NOT NULL,
    kind       TEXT NOT NULL DEFAULT 'company' CHECK (kind IN ('company', 'client', 'personal')),
    notes      TEXT NOT NULL DEFAULT '',
    archived   INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
    revision   INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at TEXT NOT NULL,
    PRIMARY KEY (user_id, id)
);

CREATE TABLE IF NOT EXISTS account_project_cards (
    user_id              TEXT NOT NULL,
    project_id           TEXT NOT NULL,
    organization_id      TEXT,
    summary              TEXT NOT NULL DEFAULT '',
    active_goals_json    TEXT NOT NULL DEFAULT '[]',
    key_entities_json    TEXT NOT NULL DEFAULT '[]',
    disambiguation_hints TEXT NOT NULL DEFAULT '',
    anti_signals_json    TEXT NOT NULL DEFAULT '[]',
    revision             INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at           TEXT NOT NULL,
    PRIMARY KEY (user_id, project_id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, organization_id) REFERENCES account_organizations(user_id, id) ON DELETE SET NULL
);

CREATE TABLE IF NOT EXISTS account_people (
    user_id      TEXT NOT NULL,
    id           TEXT NOT NULL,
    name         TEXT NOT NULL,
    aliases_json TEXT NOT NULL DEFAULT '[]',
    emails_json  TEXT NOT NULL DEFAULT '[]',
    notes        TEXT NOT NULL DEFAULT '',
    archived     INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
    revision     INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at   TEXT NOT NULL,
    PRIMARY KEY (user_id, id)
);

CREATE TABLE IF NOT EXISTS account_person_project_roles (
    user_id    TEXT NOT NULL,
    person_id  TEXT NOT NULL,
    project_id TEXT NOT NULL,
    role       TEXT NOT NULL DEFAULT 'member',
    updated_at TEXT NOT NULL,
    PRIMARY KEY (user_id, person_id, project_id),
    FOREIGN KEY (user_id, person_id) REFERENCES account_people(user_id, id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS meeting_speaker_bindings (
    user_id       TEXT NOT NULL,
    meeting_id    TEXT NOT NULL,
    speaker_label TEXT NOT NULL,
    person_id     TEXT,
    display_name  TEXT NOT NULL,
    confidence    REAL NOT NULL DEFAULT 0.0 CHECK (confidence >= 0.0 AND confidence <= 1.0),
    source        TEXT NOT NULL DEFAULT 'inferred' CHECK (source IN ('inferred', 'user_confirmed')),
    updated_at    TEXT NOT NULL,
    PRIMARY KEY (user_id, meeting_id, speaker_label),
    FOREIGN KEY (user_id, meeting_id) REFERENCES account_meetings(user_id, id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, person_id) REFERENCES account_people(user_id, id) ON DELETE SET NULL
);

CREATE TABLE IF NOT EXISTS meeting_topic_segments (
    user_id                    TEXT NOT NULL,
    id                         TEXT NOT NULL,
    meeting_id                 TEXT NOT NULL,
    ordinal                    INTEGER NOT NULL CHECK (ordinal >= 0),
    start_ms                   INTEGER,
    end_ms                     INTEGER,
    segment_kind               TEXT NOT NULL CHECK (segment_kind IN ('project_topic', 'banter', 'logistics', 'unassigned')),
    project_id                 TEXT,
    initiative_tag             TEXT,
    suggested_new_project_name TEXT,
    confidence                 REAL NOT NULL DEFAULT 0.0 CHECK (confidence >= 0.0 AND confidence <= 1.0),
    routing_status             TEXT NOT NULL DEFAULT 'needs_review'
        CHECK (routing_status IN ('auto_assigned', 'needs_review', 'user_confirmed', 'dismissed')),
    title                      TEXT NOT NULL DEFAULT '',
    summary                    TEXT NOT NULL DEFAULT '',
    clean_excerpt_md           TEXT NOT NULL DEFAULT '',
    revision                   INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at                 TEXT NOT NULL,
    PRIMARY KEY (user_id, id),
    FOREIGN KEY (user_id, meeting_id) REFERENCES account_meetings(user_id, id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE SET NULL
);

CREATE INDEX IF NOT EXISTS idx_meeting_topic_segments_meeting
    ON meeting_topic_segments(user_id, meeting_id, ordinal);
CREATE INDEX IF NOT EXISTS idx_meeting_topic_segments_project
    ON meeting_topic_segments(user_id, project_id, routing_status);

CREATE TABLE IF NOT EXISTS project_tasks (
    user_id           TEXT NOT NULL,
    id                TEXT NOT NULL,
    project_id        TEXT NOT NULL,
    title             TEXT NOT NULL,
    details           TEXT NOT NULL DEFAULT '',
    owner_person_id   TEXT,
    owner_name_raw    TEXT NOT NULL DEFAULT '',
    status            TEXT NOT NULL DEFAULT 'open'
        CHECK (status IN ('open', 'in_progress', 'done', 'blocked', 'dropped')),
    priority          TEXT NOT NULL DEFAULT 'medium'
        CHECK (priority IN ('high', 'medium', 'low')),
    depends_on_json   TEXT NOT NULL DEFAULT '[]',
    github_issue_url  TEXT,
    due_date          TEXT,
    source_meeting_id TEXT,
    source_segment_id TEXT,
    source_quote      TEXT NOT NULL DEFAULT '',
    updated_by        TEXT NOT NULL DEFAULT 'halle_ai',
    updated_at        TEXT NOT NULL,
    claim_status      TEXT NOT NULL DEFAULT 'confirmed',
    promoted_for_console INTEGER NOT NULL DEFAULT 0,
    task_revision     INTEGER NOT NULL DEFAULT 1,
    execution_state   TEXT,
    provider_state    TEXT,
    execution_evidence_json TEXT,
    origin_kind       TEXT NOT NULL DEFAULT 'meeting',
    revision          INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    PRIMARY KEY (user_id, id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, owner_person_id) REFERENCES account_people(user_id, id) ON DELETE SET NULL,
    FOREIGN KEY (user_id, source_meeting_id) REFERENCES account_meetings(user_id, id) ON DELETE SET NULL
);

CREATE INDEX IF NOT EXISTS idx_project_tasks_project_status
    ON project_tasks(user_id, project_id, status);

CREATE TABLE IF NOT EXISTS project_decisions (
    user_id           TEXT NOT NULL,
    id                TEXT NOT NULL,
    project_id        TEXT NOT NULL,
    decision          TEXT NOT NULL,
    rationale         TEXT NOT NULL DEFAULT '',
    decided_by        TEXT NOT NULL DEFAULT '',
    decided_at        TEXT NOT NULL,
    source_meeting_id TEXT,
    source_segment_id TEXT,
    source_quote      TEXT NOT NULL DEFAULT '',
    claim_status      TEXT NOT NULL DEFAULT 'confirmed',
    supersedes_decision_id TEXT,
    updated_by        TEXT NOT NULL DEFAULT 'system:context_engine',
    updated_at        TEXT,
    revision          INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    PRIMARY KEY (user_id, id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, source_meeting_id) REFERENCES account_meetings(user_id, id) ON DELETE SET NULL
);

CREATE INDEX IF NOT EXISTS idx_project_decisions_project
    ON project_decisions(user_id, project_id, decided_at);

CREATE TABLE IF NOT EXISTS project_living_context (
    user_id             TEXT NOT NULL,
    project_id          TEXT NOT NULL,
    executive_summary   TEXT NOT NULL DEFAULT '',
    active_goals_json   TEXT NOT NULL DEFAULT '[]',
    blockers_risks_json TEXT NOT NULL DEFAULT '[]',
    open_questions_json TEXT NOT NULL DEFAULT '[]',
    key_people_summary  TEXT NOT NULL DEFAULT '',
    last_meeting_id     TEXT,
    source_revision     TEXT NOT NULL DEFAULT '',
    generated_at        TEXT NOT NULL,
    PRIMARY KEY (user_id, project_id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS context_mutation_audit (
    id          TEXT NOT NULL PRIMARY KEY,
    user_id     TEXT NOT NULL,
    actor_type  TEXT NOT NULL CHECK (actor_type IN ('halle_ai', 'user', 'mcp_agent')),
    actor_name  TEXT NOT NULL,
    entity_type TEXT NOT NULL,
    entity_id   TEXT NOT NULL,
    before_json TEXT,
    after_json  TEXT,
    created_at  TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_context_mutation_audit_user
    ON context_mutation_audit(user_id, created_at);

-- Auditable user-correction rules (e.g. "Autositu y Habu -> Southwest AI #hackathon-autositu-habu")
-- Applied before and after LLM routing so corrected mistakes never recur.
CREATE TABLE IF NOT EXISTS context_correction_rules (
    user_id           TEXT NOT NULL,
    id                TEXT NOT NULL,
    match_phrase      TEXT NOT NULL,
    match_kind        TEXT NOT NULL DEFAULT 'keyword' CHECK (match_kind IN ('keyword', 'domain', 'email', 'calendar_id', 'suggested_project')),
    target_project_id TEXT NOT NULL,
    initiative_tag    TEXT,
    notes             TEXT NOT NULL DEFAULT '',
    created_at        TEXT NOT NULL,
    PRIMARY KEY (user_id, id),
    FOREIGN KEY (user_id, target_project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_context_correction_rules_user
    ON context_correction_rules(user_id, target_project_id);

-- Selective opt-in email thread digests (Gmail / Outlook) linked to projects.
-- Never stores raw personal/bank/spam emails; only filtered project-relevant summaries & signals.
CREATE TABLE IF NOT EXISTS project_email_digests (
    user_id        TEXT NOT NULL,
    id             TEXT NOT NULL,
    provider       TEXT NOT NULL CHECK (provider IN ('gmail', 'outlook')),
    thread_id      TEXT NOT NULL,
    account_email  TEXT NOT NULL,
    project_id     TEXT NOT NULL,
    initiative_tag TEXT,
    subject        TEXT NOT NULL,
    participants   TEXT NOT NULL DEFAULT '[]',
    summary        TEXT NOT NULL,
    last_message_at TEXT NOT NULL,
    updated_at     TEXT NOT NULL,
    PRIMARY KEY (user_id, id),
    UNIQUE (user_id, provider, thread_id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_project_email_digests_project
    ON project_email_digests(user_id, project_id, last_message_at);

-- Exploratory ideas ("soñar un proyecto") kept cleanly separate from rigid execution tasks.
CREATE TABLE IF NOT EXISTS project_ideas (
    user_id           TEXT NOT NULL,
    id                TEXT NOT NULL,
    project_id        TEXT NOT NULL,
    title             TEXT NOT NULL,
    notes             TEXT NOT NULL DEFAULT '',
    status            TEXT NOT NULL DEFAULT 'idea'
        CHECK (status IN ('idea', 'exploring', 'promoted', 'parked', 'discarded')),
    initiative_tag    TEXT,
    source_meeting_id TEXT,
    source_segment_id TEXT,
    source_quote      TEXT NOT NULL DEFAULT '',
    updated_by        TEXT NOT NULL DEFAULT 'halle_ai',
    updated_at        TEXT NOT NULL,
    revision          INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    PRIMARY KEY (user_id, id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, source_meeting_id) REFERENCES account_meetings(user_id, id) ON DELETE SET NULL
);

CREATE INDEX IF NOT EXISTS idx_project_ideas_project
    ON project_ideas(user_id, project_id, status);

-- 1 Project -> N GitHub/local repositories linked by user or AI for sharper routing and agent context.
CREATE TABLE IF NOT EXISTS project_repositories (
    user_id        TEXT NOT NULL,
    id             TEXT NOT NULL,
    project_id     TEXT NOT NULL,
    repo_full_name TEXT NOT NULL,
    repo_url       TEXT NOT NULL DEFAULT '',
    local_path     TEXT NOT NULL DEFAULT '',
    default_branch TEXT NOT NULL DEFAULT 'main',
    readme_excerpt TEXT NOT NULL DEFAULT '',
    linked_by      TEXT NOT NULL DEFAULT 'user',
    updated_at     TEXT NOT NULL,
    PRIMARY KEY (user_id, id),
    UNIQUE (user_id, project_id, repo_full_name),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_project_repositories_project
    ON project_repositories(user_id, project_id);

-- Compounding query insights filed back into a project's wiki (Karpathy LLM Wiki pattern).
CREATE TABLE IF NOT EXISTS project_insights (
    user_id        TEXT NOT NULL,
    id             TEXT NOT NULL,
    project_id     TEXT NOT NULL,
    title          TEXT NOT NULL,
    body_md        TEXT NOT NULL,
    initiative_tag TEXT,
    created_by     TEXT NOT NULL DEFAULT 'user',
    created_at     TEXT NOT NULL,
    updated_at     TEXT NOT NULL,
    PRIMARY KEY (user_id, id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_project_insights_project
    ON project_insights(user_id, project_id, updated_at);

-- Capa Reunión: every candidate finding, including those not promoted to the project layer.
CREATE TABLE IF NOT EXISTS meeting_findings (
    id                     TEXT NOT NULL,
    user_id                TEXT NOT NULL,
    meeting_id             TEXT NOT NULL,
    segment_id             TEXT,
    project_id             TEXT,
    kind                   TEXT NOT NULL CHECK (kind IN ('decision', 'task', 'idea')),
    title                  TEXT NOT NULL DEFAULT '',
    detail_text            TEXT NOT NULL DEFAULT '',
    source_quote           TEXT NOT NULL DEFAULT '',
    quote_verified         INTEGER NOT NULL DEFAULT 0,
    claim_status           TEXT NOT NULL DEFAULT 'confirmed'
        CHECK (claim_status IN ('confirmed', 'conditional', 'held_unverified', 'supersedes_candidate', 'dismissed')),
    routing_confidence     REAL,
    supersedes_decision_id TEXT,
    promoted_entity_id     TEXT,
    payload_json           TEXT,
    created_at             TEXT NOT NULL,
    updated_at             TEXT NOT NULL,
    PRIMARY KEY (user_id, id)
);

CREATE INDEX IF NOT EXISTS idx_meeting_findings_meeting
    ON meeting_findings(user_id, meeting_id);
CREATE INDEX IF NOT EXISTS idx_meeting_findings_project_claim
    ON meeting_findings(user_id, project_id, claim_status);

-- HAL-24: Console Bridge tables and indexes
CREATE TABLE IF NOT EXISTS imba_console_project_links (
    user_id            TEXT NOT NULL,
    context_project_id TEXT NOT NULL,
    console_project_id TEXT NOT NULL,
    repo_hint          TEXT NOT NULL DEFAULT '',
    created_at         TEXT NOT NULL,
    updated_at         TEXT NOT NULL,
    PRIMARY KEY (user_id, context_project_id)
);

CREATE TABLE IF NOT EXISTS imba_console_work_orders (
    work_order_id TEXT PRIMARY KEY,
    user_id       TEXT NOT NULL,
    project_id    TEXT NOT NULL,
    task_id       TEXT NOT NULL,
    ticket_rev    INTEGER NOT NULL,
    context_rev   TEXT NOT NULL,
    snapshot_id   TEXT NOT NULL,
    status        TEXT NOT NULL DEFAULT 'issued',
    payload_json  TEXT NOT NULL DEFAULT '{}',
    created_at    TEXT NOT NULL,
    updated_at    TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_imba_console_work_orders_task
    ON imba_console_work_orders(user_id, project_id, task_id, created_at);

CREATE TABLE IF NOT EXISTS imba_console_execution_reports (
    dedupe_key       TEXT PRIMARY KEY,
    work_order_id    TEXT NOT NULL,
    user_id          TEXT NOT NULL,
    project_id       TEXT NOT NULL,
    task_id          TEXT NOT NULL,
    ticket_rev       INTEGER,
    context_rev      TEXT,
    execution_state  TEXT,
    provider_state   TEXT,
    witness          TEXT,
    outcome          TEXT NOT NULL,
    conflict_reason  TEXT,
    evidence_item_id TEXT,
    payload_json     TEXT NOT NULL DEFAULT '{}',
    created_at       TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_imba_console_execution_reports_work_order
    ON imba_console_execution_reports(work_order_id, created_at);
CREATE INDEX IF NOT EXISTS idx_imba_console_execution_reports_task
    ON imba_console_execution_reports(user_id, project_id, task_id, created_at);
