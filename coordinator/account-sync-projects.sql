-- Synchronised project registry, applied after account-projects and before account-versions.
-- Names stay in account_projects, so the foreign key from account_meeting_projects is untouched.
-- name_key is NULL exactly for tombstones, which therefore hold no name anywhere.
CREATE TABLE IF NOT EXISTS account_project_state (
    user_id  TEXT NOT NULL,
    id       TEXT NOT NULL,
    revision INTEGER NOT NULL CHECK (revision > 0),
    deleted  INTEGER NOT NULL CHECK (deleted IN (0, 1)),
    archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
    name_key TEXT,
    PRIMARY KEY (user_id, id),
    CHECK ((deleted = 1) = (name_key IS NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_project_name_key
    ON account_project_state(user_id, name_key) WHERE deleted = 0;

-- Idempotent backfill. SQLite cannot casefold or decompose, so it writes a provisional ASCII key
-- and, for an already-colliding pair, a key no valid name can produce: U+001F is rejected in names
-- (the Worker bounds names at 120 characters and rejects control characters). The Worker's re-key
-- pass replaces every provisional key it can with its own normalisation on the next request.
-- A label whose ASCII key is already held by a live state row also takes the provisional form, so
-- the file stays re-runnable against a populated table instead of failing the unique index.
INSERT INTO account_project_state(user_id, id, revision, deleted, archived, name_key)
SELECT p.user_id, p.id, 1, 0, 0,
       CASE WHEN p.id = (SELECT MIN(q.id) FROM account_projects q
                         WHERE q.user_id = p.user_id AND lower(trim(q.name)) = lower(trim(p.name)))
             AND NOT EXISTS (SELECT 1 FROM account_project_state s
                             WHERE s.user_id = p.user_id AND s.deleted = 0
                               AND s.name_key = lower(trim(p.name)))
            THEN lower(trim(p.name))
            ELSE lower(trim(p.name)) || char(31) || p.id END
FROM account_projects p
-- `WHERE true` is required: without a WHERE clause SQLite reads `ON CONFLICT` as a join constraint.
WHERE true
ON CONFLICT(user_id, id) DO NOTHING;
