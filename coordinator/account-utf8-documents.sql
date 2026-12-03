-- Multipart imports share the stable ID and deletion marker of the original import API.
-- Neither pending uploads nor committed chunks store a whole document in one D1 value.
CREATE TABLE IF NOT EXISTS account_import_documents (
    user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    bytes INTEGER NOT NULL CHECK (bytes BETWEEN 1 AND 8388608),
    PRIMARY KEY(user_id,id),
    FOREIGN KEY(user_id,id) REFERENCES account_transcript_imports(user_id,id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS account_import_document_chunks (
    user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    part INTEGER NOT NULL,
    content TEXT NOT NULL CHECK(length(CAST(content AS BLOB)) BETWEEN 1 AND 65536),
    has_nul INTEGER GENERATED ALWAYS AS (instr(content,char(0))>0) STORED,
    PRIMARY KEY(user_id,id,part),
    FOREIGN KEY(user_id,id) REFERENCES account_import_documents(user_id,id) ON DELETE CASCADE
);
CREATE TRIGGER IF NOT EXISTS account_usage_document_insert AFTER INSERT ON account_import_documents
BEGIN
    UPDATE account_transcript_usage SET bytes=bytes+NEW.bytes WHERE user_id=NEW.user_id;
END;
CREATE TRIGGER IF NOT EXISTS account_usage_document_delete AFTER DELETE ON account_import_documents
BEGIN
    UPDATE account_transcript_usage SET bytes=bytes-OLD.bytes WHERE user_id=OLD.user_id;
    INSERT OR REPLACE INTO account_calendar_versions VALUES(OLD.user_id,lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_remove_document_on_import_removal
AFTER UPDATE OF transcript ON account_transcript_imports WHEN NEW.transcript IS NULL
BEGIN
    DELETE FROM account_import_documents WHERE user_id=NEW.user_id AND id=NEW.id;
    DELETE FROM account_archive_uploads WHERE user_id=NEW.user_id AND id='import:'||NEW.id
        AND json_extract(manifest,'$.meetingId')=NEW.meeting_id;
END;
CREATE TRIGGER IF NOT EXISTS account_cancel_document_on_meeting_removal
AFTER UPDATE OF deleted ON account_meetings WHEN NEW.deleted=1 AND OLD.deleted=0
BEGIN
    DELETE FROM account_archive_uploads WHERE user_id=NEW.user_id AND id LIKE 'import:%'
        AND json_extract(manifest,'$.meetingId')=NEW.id;
END;

-- Soft-deleting a meeting purges all of its imports and staging rows. Remember only consumed
-- import IDs, so a stale device cannot rebind one to a different meeting in the same account.
CREATE TABLE IF NOT EXISTS account_removed_import_ids (
    user_id TEXT NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    PRIMARY KEY(user_id,id)
);
CREATE TRIGGER IF NOT EXISTS account_retire_import_ids_before_parent_removal
BEFORE UPDATE OF deleted ON account_meetings WHEN NEW.deleted=1 AND OLD.deleted=0
BEGIN
    INSERT OR IGNORE INTO account_removed_import_ids(user_id,id)
        SELECT user_id,id FROM account_transcript_imports WHERE user_id=NEW.user_id AND meeting_id=NEW.id;
    INSERT OR IGNORE INTO account_removed_import_ids(user_id,id)
        SELECT user_id,substr(id,8) FROM account_archive_uploads WHERE user_id=NEW.user_id AND id LIKE 'import:%'
        AND json_extract(manifest,'$.meetingId')=NEW.id;
END;
