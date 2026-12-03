-- Completed native transcripts. The capture, both representations and their receipts commit together.
CREATE TABLE IF NOT EXISTS account_transcript_archives (
    user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    publication TEXT NOT NULL,
    upload_id TEXT,
    sha256 TEXT,
    bytes INTEGER NOT NULL CHECK (bytes BETWEEN 0 AND 8388608),
    structured_sha256 TEXT,
    structured_bytes INTEGER NOT NULL CHECK (structured_bytes BETWEEN 0 AND 8388608),
    PRIMARY KEY (user_id,id),
    FOREIGN KEY (user_id,id) REFERENCES account_meetings(user_id,id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS account_transcript_archive_chunks (
    user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    form TEXT NOT NULL CHECK (form IN ('text','structure')),
    part INTEGER NOT NULL,
    content TEXT NOT NULL CHECK (length(CAST(content AS BLOB)) BETWEEN 1 AND 524288),
    has_nul INTEGER GENERATED ALWAYS AS (instr(content,char(0))>0) STORED,
    PRIMARY KEY (user_id,id,form,part),
    FOREIGN KEY (user_id,id) REFERENCES account_transcript_archives(user_id,id) ON DELETE CASCADE
);
CREATE TRIGGER IF NOT EXISTS account_archive_purge_on_remove
AFTER UPDATE OF sha256 ON account_transcript_archives
WHEN NEW.sha256 IS NULL AND OLD.sha256 IS NOT NULL
BEGIN
    DELETE FROM account_transcript_archive_chunks WHERE user_id=NEW.user_id AND id=NEW.id;
END;
CREATE TRIGGER IF NOT EXISTS account_archive_version_change
AFTER UPDATE OF sha256,structured_sha256 ON account_transcript_archives
WHEN OLD.sha256 IS NOT NEW.sha256 OR OLD.structured_sha256 IS NOT NEW.structured_sha256
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id,lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_archive_remove_with_meeting
AFTER UPDATE OF deleted ON account_meetings WHEN NEW.deleted=1 AND OLD.deleted=0
BEGIN
    UPDATE account_transcript_archives SET sha256=NULL,bytes=0,structured_sha256=NULL,structured_bytes=0
    WHERE user_id=NEW.user_id AND id=NEW.id;
END;

-- A hidden, bounded upload can be retried before its expiration. Its generation prevents
-- a request from an expired/cancelled upload from writing into a later upload with the same hash.
CREATE TABLE IF NOT EXISTS account_archive_uploads (
    user_id TEXT NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    upload_id TEXT NOT NULL,
    generation TEXT NOT NULL,
    manifest TEXT NOT NULL,
    reserved_bytes INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    next_part INTEGER NOT NULL DEFAULT 0,
    progress TEXT NOT NULL,
    ready INTEGER NOT NULL DEFAULT 0,
    step_id TEXT,
    PRIMARY KEY(user_id,id,upload_id),
    UNIQUE(user_id,id,generation)
);
CREATE INDEX IF NOT EXISTS account_archive_upload_expiry ON account_archive_uploads(expires_at);
CREATE TABLE IF NOT EXISTS account_archive_upload_chunks (
    user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    generation TEXT NOT NULL,
    part INTEGER NOT NULL,
    type TEXT NOT NULL,
    form TEXT NOT NULL,
    form_part INTEGER NOT NULL,
    content TEXT NOT NULL CHECK(length(CAST(content AS BLOB)) BETWEEN 1 AND 65536),
    PRIMARY KEY(user_id,id,generation,part),
    FOREIGN KEY(user_id,id,generation) REFERENCES account_archive_uploads(user_id,id,generation) ON DELETE CASCADE
);
CREATE TRIGGER IF NOT EXISTS account_archive_cancel_on_meeting_removal
AFTER UPDATE OF deleted ON account_meetings WHEN NEW.deleted=1 AND OLD.deleted=0
BEGIN
    DELETE FROM account_archive_uploads WHERE user_id=NEW.user_id AND id=NEW.id;
END;
CREATE TRIGGER IF NOT EXISTS account_archive_cancel_on_archive_removal
AFTER UPDATE OF sha256 ON account_transcript_archives WHEN NEW.sha256 IS NULL AND OLD.sha256 IS NOT NULL
BEGIN
    DELETE FROM account_archive_uploads WHERE user_id=NEW.user_id AND id=NEW.id;
END;
