-- LLM Project Context v2 — Part A: Project Card Disambiguation Columns
-- For existing D1 databases created before domains_json / aliases_json were added.
--
-- Preflight before running manually (never re-run blindly if already applied):
--   1. Record a D1 Time Travel recovery bookmark.
--   2. Run `PRAGMA table_info(account_project_cards);`
--   3. Execute only the ALTER TABLE statement(s) for columns not yet present.
--      (`ensureContextOntologySchema()` in coordinator/src/account-context-engine.mjs
--       also adds missing columns idempotently via PRAGMA table_info checks.)

ALTER TABLE account_project_cards ADD COLUMN domains_json TEXT NOT NULL DEFAULT '[]';
ALTER TABLE account_project_cards ADD COLUMN aliases_json TEXT NOT NULL DEFAULT '[]';
