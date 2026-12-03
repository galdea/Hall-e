-- Idempotent data backfill, applied after account-meetings and account-projects. Safe to re-run.
-- Deletes now write a neutral instant. This clears rows written earlier.
UPDATE account_meetings SET start_at = '1970-01-01T00:00:00.000Z', end_at = '1970-01-01T00:00:00.000Z'
WHERE deleted = 1 AND (start_at <> '1970-01-01T00:00:00.000Z' OR end_at <> '1970-01-01T00:00:00.000Z');

-- A label no meeting uses was once deleted here. Projects are now synchronised records with their own
-- revision and tombstone (account-sync-projects.sql): an empty project is kept, and only an explicit
-- `PUT projects/:id` with `deleted: true` removes one. The statement is left as this comment so that
-- re-applying the file stays a no-op instead of undoing the registry.
