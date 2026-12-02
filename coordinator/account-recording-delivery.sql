-- ADR 0009 sections 4 and 7. One row per recording the Mac has saved in its library, and the
-- 7-day cloud-audio retention that follows it. Applied before account-recording.sql, which its
-- name orders it ahead of; it carries no foreign key, so that order is harmless and the project
-- slice and this one never edit the same schema file.
--
-- Both columns are nullable because the two facts are independent: section 7's option (c) would
-- remove audio before any delivery. Under the chosen option (a) `audio_removed_at` is only ever
-- set after `delivered_at`. The CHECK keeps a row from existing for no reason.
--
-- `audio_removed_at` is not a disposal: the account_recordings row stays at status='completed'
-- with its transcript, and the stored transcript object survives the pass.
CREATE TABLE IF NOT EXISTS account_recording_delivery (
    blob_id          TEXT PRIMARY KEY NOT NULL,
    delivered_at     INTEGER,
    audio_removed_at INTEGER,
    CHECK (delivered_at IS NOT NULL OR audio_removed_at IS NOT NULL)
);
-- The retention pass reads exactly this: rows still holding audio, oldest delivery first.
CREATE INDEX IF NOT EXISTS idx_delivery_retention ON account_recording_delivery(audio_removed_at, delivered_at);
