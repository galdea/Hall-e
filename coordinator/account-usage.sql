-- Published UTF-8 bytes in imports and both native archive representations.
-- Initialize owners with pre-existing data only once. Apply this migration atomically.
CREATE TABLE IF NOT EXISTS account_transcript_usage (
    user_id TEXT PRIMARY KEY NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
    bytes INTEGER NOT NULL CHECK (bytes >= 0)
);
INSERT INTO account_transcript_usage(user_id,bytes)
SELECT u.user_id,
    COALESCE((SELECT SUM(length(CAST(i.transcript AS BLOB))) FROM account_transcript_imports i
        WHERE i.user_id=u.user_id AND i.transcript IS NOT NULL),0) +
    COALESCE((SELECT SUM(a.bytes+a.structured_bytes) FROM account_transcript_archives a
        WHERE a.user_id=u.user_id AND a.sha256 IS NOT NULL),0)
FROM account_users u
WHERE NOT EXISTS (SELECT 1 FROM account_transcript_usage usage WHERE usage.user_id=u.user_id);

CREATE TRIGGER IF NOT EXISTS account_usage_owner_insert AFTER INSERT ON account_users
BEGIN
    INSERT INTO account_transcript_usage(user_id,bytes) VALUES(NEW.user_id,0);
END;

CREATE TRIGGER IF NOT EXISTS account_usage_import_insert AFTER INSERT ON account_transcript_imports
WHEN NEW.transcript IS NOT NULL
BEGIN
    UPDATE account_transcript_usage SET bytes=bytes+length(CAST(NEW.transcript AS BLOB))
        WHERE user_id=NEW.user_id;
END;
CREATE TRIGGER IF NOT EXISTS account_usage_import_update AFTER UPDATE OF transcript ON account_transcript_imports
BEGIN
    UPDATE account_transcript_usage SET bytes=bytes-coalesce(length(CAST(OLD.transcript AS BLOB)),0)
        +coalesce(length(CAST(NEW.transcript AS BLOB)),0) WHERE user_id=NEW.user_id;
END;
CREATE TRIGGER IF NOT EXISTS account_usage_import_delete AFTER DELETE ON account_transcript_imports
WHEN OLD.transcript IS NOT NULL
BEGIN
    UPDATE account_transcript_usage SET bytes=bytes-length(CAST(OLD.transcript AS BLOB))
        WHERE user_id=OLD.user_id;
END;

CREATE TRIGGER IF NOT EXISTS account_usage_archive_insert AFTER INSERT ON account_transcript_archives
WHEN NEW.sha256 IS NOT NULL
BEGIN
    UPDATE account_transcript_usage SET bytes=bytes+NEW.bytes+NEW.structured_bytes WHERE user_id=NEW.user_id;
END;
CREATE TRIGGER IF NOT EXISTS account_usage_archive_update
AFTER UPDATE OF sha256,bytes,structured_bytes ON account_transcript_archives
BEGIN
    UPDATE account_transcript_usage SET bytes=bytes
        -(CASE WHEN OLD.sha256 IS NULL THEN 0 ELSE OLD.bytes+OLD.structured_bytes END)
        +(CASE WHEN NEW.sha256 IS NULL THEN 0 ELSE NEW.bytes+NEW.structured_bytes END)
        WHERE user_id=NEW.user_id;
END;
CREATE TRIGGER IF NOT EXISTS account_usage_archive_delete AFTER DELETE ON account_transcript_archives
WHEN OLD.sha256 IS NOT NULL
BEGIN
    UPDATE account_transcript_usage SET bytes=bytes-OLD.bytes-OLD.structured_bytes WHERE user_id=OLD.user_id;
END;
