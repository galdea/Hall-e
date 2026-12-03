-- Explicit recording deletions survive a lost response, R2 disposal and a late upload.
CREATE TABLE IF NOT EXISTS account_recording_tombstones (
    user_id TEXT NOT NULL,
    meeting_id TEXT NOT NULL,
    id TEXT NOT NULL,
    deleted_at INTEGER NOT NULL,
    PRIMARY KEY (user_id,meeting_id,id),
    FOREIGN KEY (user_id,meeting_id) REFERENCES account_meetings(user_id,id)
);
