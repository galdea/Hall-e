-- Applied after account-meetings, account-recording and account-transcripts.
-- Track changes visible to the agenda without fetching audio or transcript text on an idle poll.
CREATE TABLE IF NOT EXISTS account_calendar_versions (
    user_id TEXT PRIMARY KEY,
    version TEXT NOT NULL
);

CREATE TRIGGER IF NOT EXISTS account_version_meeting_insert AFTER INSERT ON account_meetings
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_meeting_edit AFTER UPDATE OF revision ON account_meetings
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_booking_insert AFTER INSERT ON account_google_bookings
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_booking_state AFTER UPDATE OF state ON account_google_bookings
WHEN OLD.state <> NEW.state
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_audio_insert AFTER INSERT ON account_recordings
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_audio_change AFTER UPDATE OF status, detail, transcript ON account_recordings
WHEN OLD.status IS NOT NEW.status OR OLD.detail IS NOT NEW.detail OR OLD.transcript IS NOT NEW.transcript
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_audio_delete AFTER DELETE ON account_recordings
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (OLD.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_import_insert AFTER INSERT ON account_transcript_imports
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_import_remove AFTER UPDATE OF transcript ON account_transcript_imports
WHEN OLD.transcript IS NOT NEW.transcript
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_project_insert AFTER INSERT ON account_project_state
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_project_edit AFTER UPDATE OF revision ON account_project_state
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_project_name AFTER UPDATE OF name ON account_projects
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
-- Delivery and cloud-audio removal (ADR 0009 sections 4 and 7) are agenda-visible facts, so an idle
-- poll must not answer `unchanged` after one. The owner is looked up from the recording the row
-- describes, because account_recording_delivery carries no user: once that recording is gone, the
-- SELECT yields nothing and the trigger writes no version.
CREATE TRIGGER IF NOT EXISTS account_version_delivery_insert AFTER INSERT ON account_recording_delivery
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions
    SELECT user_id, lower(hex(randomblob(16))) FROM account_recordings WHERE blob_id = NEW.blob_id;
END;
CREATE TRIGGER IF NOT EXISTS account_version_delivery_change
AFTER UPDATE OF delivered_at, audio_removed_at ON account_recording_delivery
WHEN OLD.delivered_at IS NOT NEW.delivered_at OR OLD.audio_removed_at IS NOT NEW.audio_removed_at
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions
    SELECT user_id, lower(hex(randomblob(16))) FROM account_recordings WHERE blob_id = NEW.blob_id;
END;

CREATE TRIGGER IF NOT EXISTS account_version_recording_tombstone AFTER INSERT ON account_recording_tombstones
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;

-- ADR 0012 revision 3, P1. A photo added or removed is an agenda-visible fact, so an idle poll
-- must not answer `unchanged` after one. The meeting's own revision is the client's CAS value and
-- is never touched here; only the account version moves.
CREATE TRIGGER IF NOT EXISTS account_version_photo_insert AFTER INSERT ON account_meeting_photos
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS account_version_photo_change
AFTER UPDATE OF stored, deleted_at ON account_meeting_photos
WHEN OLD.stored IS NOT NEW.stored OR OLD.deleted_at IS NOT NEW.deleted_at
BEGIN
    INSERT OR REPLACE INTO account_calendar_versions VALUES (NEW.user_id, lower(hex(randomblob(16))));
END;

-- ADR 0012 slice S6a, audit follow-up. A provider recording leaves a tombstone when it goes, and
-- the trigger beside that table revokes its share. A local import and a portable archive are
-- retired in place instead — their text is set to NULL — so each needs its own revocation. These
-- live here rather than in account-shares.sql because that file is applied before the two tables
-- exist, and this one is applied last.
CREATE TRIGGER IF NOT EXISTS account_share_import_retired
AFTER UPDATE OF transcript ON account_transcript_imports WHEN NEW.transcript IS NULL
BEGIN
    UPDATE account_transcript_shares SET revoked_at = CAST(strftime('%s','now') AS INTEGER) * 1000
    WHERE user_id = NEW.user_id AND meeting_id = NEW.meeting_id AND recording_id = NEW.id
      AND revoked_at IS NULL;
END;
-- An archive is keyed by the meeting it belongs to, and that id is also its recording id.
CREATE TRIGGER IF NOT EXISTS account_share_archive_retired
AFTER UPDATE OF sha256 ON account_transcript_archives WHEN NEW.sha256 IS NULL
BEGIN
    UPDATE account_transcript_shares SET revoked_at = CAST(strftime('%s','now') AS INTEGER) * 1000
    WHERE user_id = NEW.user_id AND recording_id = NEW.id AND revoked_at IS NULL;
END;
