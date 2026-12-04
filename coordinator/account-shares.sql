-- ADR 0012 revision 3, slice S6a: public read-only links to one transcript.
-- Applied after account-meetings and account-recording-deletes, whose tables the triggers read.
-- Only the SHA-256 of the capability token is stored, so a stolen database cannot open a link and
-- the token itself never reaches a log. A row is keyed by its owner like every other table here.
CREATE TABLE IF NOT EXISTS account_transcript_shares (
    share_id TEXT PRIMARY KEY NOT NULL,
    token_digest TEXT NOT NULL UNIQUE,
    user_id TEXT NOT NULL,
    meeting_id TEXT NOT NULL,
    recording_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    revoked_at INTEGER,
    -- The IANA zone the creating client was in, so the shared page dates the meeting the way its
    -- owner saw it. NULL renders UTC, labelled as such: the service has no other clock to borrow.
    time_zone TEXT
);
CREATE INDEX IF NOT EXISTS account_transcript_shares_owner
    ON account_transcript_shares(user_id, meeting_id, recording_id);

-- Revocation is a timestamp rather than a delete, so the owner's list still shows that a link
-- existed and was withdrawn. The public route treats revoked and expired alike: 404.
CREATE TRIGGER IF NOT EXISTS account_share_meeting_deleted
AFTER UPDATE OF deleted ON account_meetings WHEN NEW.deleted = 1
BEGIN
    UPDATE account_transcript_shares SET revoked_at = CAST(strftime('%s','now') AS INTEGER) * 1000
    WHERE user_id = NEW.user_id AND meeting_id = NEW.id AND revoked_at IS NULL;
END;

-- A discarded recording writes a tombstone before its row is disposed of; that is the one event
-- every deletion path shares, local imports and provider recordings alike.
CREATE TRIGGER IF NOT EXISTS account_share_recording_deleted
AFTER INSERT ON account_recording_tombstones
BEGIN
    UPDATE account_transcript_shares SET revoked_at = CAST(strftime('%s','now') AS INTEGER) * 1000
    WHERE user_id = NEW.user_id AND meeting_id = NEW.meeting_id AND recording_id = NEW.id
      AND revoked_at IS NULL;
END;
