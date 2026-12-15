-- HAL-23 (Corte 1A: Context Ontology) + HAL-24 (Corte 1B: Console Bridge) D1 upgrade.
-- For existing databases created before these revisions. Fresh databases get the full
-- schema directly from `account-workspace-context.sql`.
--
-- Preflight before applying to an existing D1 database:
--   1. Record a D1 Time Travel recovery bookmark.
--   2. Inspect `PRAGMA table_info(project_tasks)` and `PRAGMA table_info(project_decisions)`.
--   3. Apply only the `ALTER TABLE` statements for columns not yet present; the
--      `CREATE TABLE IF NOT EXISTS` and `CREATE INDEX IF NOT EXISTS` statements are repeatable.

-- HAL-23 + HAL-24: project_tasks ontology & Console Bridge columns
ALTER TABLE project_tasks ADD COLUMN claim_status TEXT NOT NULL DEFAULT 'confirmed';
ALTER TABLE project_tasks ADD COLUMN promoted_for_console INTEGER NOT NULL DEFAULT 0;
ALTER TABLE project_tasks ADD COLUMN task_revision INTEGER NOT NULL DEFAULT 1;
ALTER TABLE project_tasks ADD COLUMN execution_state TEXT;
ALTER TABLE project_tasks ADD COLUMN provider_state TEXT;
ALTER TABLE project_tasks ADD COLUMN execution_evidence_json TEXT;
ALTER TABLE project_tasks ADD COLUMN origin_kind TEXT NOT NULL DEFAULT 'meeting';

-- HAL-23: project_decisions ontology columns (updated_by already exists on legacy tables)
ALTER TABLE project_decisions ADD COLUMN source_quote TEXT NOT NULL DEFAULT '';
ALTER TABLE project_decisions ADD COLUMN claim_status TEXT NOT NULL DEFAULT 'confirmed';
ALTER TABLE project_decisions ADD COLUMN supersedes_decision_id TEXT;
ALTER TABLE project_decisions ADD COLUMN updated_at TEXT;

-- HAL-23: Capa Reunión candidate findings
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
