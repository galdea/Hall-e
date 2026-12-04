-- ADR 0012 revision 3, P1: photos attached to a meeting (paper notes photographed on the phone
-- while the Mac recorded the call). Applied after account-meetings and account-disposals, which
-- the trigger below reads and writes; the sync-version triggers live in account-versions.sql,
-- which is applied last.
--
-- The bytes live in R2 under an opaque blob ID, keyed exactly like a one-part recording
-- (`recordings/{blob}/0`), so the disposal queue — which keeps only the ID and the size — deletes
-- a photo with the same code that deletes audio. Blob IDs are UUIDs and are unique across both.
CREATE TABLE IF NOT EXISTS account_meeting_photos (
    user_id TEXT NOT NULL,
    meeting_id TEXT NOT NULL,
    photo_id TEXT NOT NULL,
    blob_id TEXT NOT NULL UNIQUE,
    content_type TEXT NOT NULL CHECK (content_type IN ('image/jpeg', 'image/png')),
    bytes INTEGER NOT NULL CHECK (bytes > 0),
    -- The hex SHA-256 of the bytes. A PUT that replays the same id must be the same picture:
    -- equal length and media type are not enough to say two images are one.
    sha256 TEXT NOT NULL,
    -- The pixel size and which device sent it, as the client reported them. Absent is absent.
    width INTEGER,
    height INTEGER,
    source TEXT CHECK (source IS NULL OR source IN ('phone', 'mac')),
    -- 0 until R2 confirms the object, exactly like account_recording_parts.stored: a row written
    -- before a put that never finished is never listed and never served.
    stored INTEGER NOT NULL DEFAULT 0 CHECK (stored IN (0, 1)),
    created_at INTEGER NOT NULL,
    deleted_at INTEGER,
    PRIMARY KEY (user_id, meeting_id, photo_id)
);
CREATE INDEX IF NOT EXISTS account_meeting_photos_owner ON account_meeting_photos(user_id, deleted_at);

-- Deleting the meeting disposes of its photos. The queue row is written from the photo row while
-- it is still live, inside the same statement that retires it, so no blob can be orphaned in R2.
CREATE TRIGGER IF NOT EXISTS account_photo_meeting_deleted
AFTER UPDATE OF deleted ON account_meetings WHEN NEW.deleted = 1
BEGIN
    INSERT INTO account_disposals (blob_id, size, queued_at)
    SELECT blob_id, bytes, CAST(strftime('%s','now') AS INTEGER) * 1000 FROM account_meeting_photos
    WHERE user_id = NEW.user_id AND meeting_id = NEW.id AND deleted_at IS NULL
    ON CONFLICT(blob_id) DO NOTHING;
    UPDATE account_meeting_photos SET deleted_at = CAST(strftime('%s','now') AS INTEGER) * 1000
    WHERE user_id = NEW.user_id AND meeting_id = NEW.id AND deleted_at IS NULL;
END;
