-- LLM Project Context v2 — Part B: Atomic Segment & Speaker Binding Table Rebuild
-- Removes legacy `FOREIGN KEY (user_id, meeting_id) REFERENCES account_meetings(user_id, id)`
-- and composite `ON DELETE SET NULL` (which fails on NOT NULL `user_id` during person/project
-- deletion). No other table references `meeting_speaker_bindings` or `meeting_topic_segments`.
--
-- Preflight before running manually against production D1:
--   1. Record a D1 Time Travel recovery bookmark.
--   2. Check `PRAGMA foreign_key_list(meeting_topic_segments);` and `PRAGMA foreign_key_list(meeting_speaker_bindings);`
--   3. Execute inside a single atomic D1 batch / transaction (never run statements piecemeal).
--   4. Recovery if interrupted: inspect `SELECT name FROM sqlite_master WHERE name LIKE '%__v2';`
--      and restore from the Time Travel bookmark before dropping any base table.
--   5. Verify afterward with `PRAGMA foreign_key_check;` and row-count comparison.

-- 1. Rebuild `meeting_speaker_bindings`
CREATE TABLE IF NOT EXISTS meeting_speaker_bindings__v2 (
    user_id       TEXT NOT NULL,
    meeting_id    TEXT NOT NULL,
    speaker_label TEXT NOT NULL,
    person_id     TEXT,
    display_name  TEXT NOT NULL,
    confidence    REAL NOT NULL DEFAULT 0.0 CHECK (confidence >= 0.0 AND confidence <= 1.0),
    source        TEXT NOT NULL DEFAULT 'inferred' CHECK (source IN ('inferred', 'user_confirmed')),
    updated_at    TEXT NOT NULL,
    PRIMARY KEY (user_id, meeting_id, speaker_label),
    FOREIGN KEY (user_id, person_id) REFERENCES account_people(user_id, id) ON DELETE NO ACTION
);
DELETE FROM meeting_speaker_bindings__v2;
INSERT INTO meeting_speaker_bindings__v2 (
    user_id, meeting_id, speaker_label, person_id, display_name, confidence, source, updated_at
) SELECT
    user_id, meeting_id, speaker_label, person_id, display_name, confidence, source, updated_at
FROM meeting_speaker_bindings;
DROP TABLE meeting_speaker_bindings;
ALTER TABLE meeting_speaker_bindings__v2 RENAME TO meeting_speaker_bindings;

-- 2. Rebuild `meeting_topic_segments`
CREATE TABLE IF NOT EXISTS meeting_topic_segments__v2 (
    user_id                    TEXT NOT NULL,
    id                         TEXT NOT NULL,
    meeting_id                 TEXT NOT NULL,
    ordinal                    INTEGER NOT NULL CHECK (ordinal >= 0),
    start_ms                   INTEGER,
    end_ms                     INTEGER,
    segment_kind               TEXT NOT NULL CHECK (segment_kind IN ('project_topic', 'banter', 'logistics', 'unassigned')),
    project_id                 TEXT,
    initiative_tag             TEXT,
    suggested_new_project_name TEXT,
    confidence                 REAL NOT NULL DEFAULT 0.0 CHECK (confidence >= 0.0 AND confidence <= 1.0),
    routing_status             TEXT NOT NULL DEFAULT 'needs_review'
        CHECK (routing_status IN ('auto_assigned', 'needs_review', 'user_confirmed', 'dismissed')),
    title                      TEXT NOT NULL DEFAULT '',
    summary                    TEXT NOT NULL DEFAULT '',
    clean_excerpt_md           TEXT NOT NULL DEFAULT '',
    revision                   INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at                 TEXT NOT NULL,
    PRIMARY KEY (user_id, id),
    FOREIGN KEY (user_id, project_id) REFERENCES account_projects(user_id, id) ON DELETE NO ACTION
);
DELETE FROM meeting_topic_segments__v2;
INSERT INTO meeting_topic_segments__v2 (
    user_id, id, meeting_id, ordinal, start_ms, end_ms, segment_kind,
    project_id, initiative_tag, suggested_new_project_name, confidence, routing_status,
    title, summary, clean_excerpt_md, revision, updated_at
) SELECT
    user_id, id, meeting_id, ordinal, start_ms, end_ms, segment_kind,
    project_id, initiative_tag, suggested_new_project_name, confidence, routing_status,
    title, summary, clean_excerpt_md, revision, updated_at
FROM meeting_topic_segments;
DROP TABLE meeting_topic_segments;
ALTER TABLE meeting_topic_segments__v2 RENAME TO meeting_topic_segments;
CREATE INDEX IF NOT EXISTS idx_meeting_topic_segments_meeting
    ON meeting_topic_segments(user_id, meeting_id, ordinal);
CREATE INDEX IF NOT EXISTS idx_meeting_topic_segments_project
    ON meeting_topic_segments(user_id, project_id, routing_status);
