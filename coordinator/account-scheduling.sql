-- Additive and repeatable. Existing agenda rows are scheduled meetings with no stored link.
CREATE TABLE IF NOT EXISTS account_meeting_details (
    user_id TEXT NOT NULL,
    meeting_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('meeting', 'capture')),
    meeting_url TEXT,
    PRIMARY KEY (user_id, meeting_id),
    FOREIGN KEY (user_id, meeting_id) REFERENCES account_meetings(user_id, id) ON DELETE CASCADE
);

-- A hold survives an interrupted Google insert. A terminal receipt keeps the fingerprint so a
-- late reserve cannot recreate a cancelled or deleted event. It no longer needs the form fields.
CREATE TABLE IF NOT EXISTS account_google_bookings (
    user_id TEXT NOT NULL,
    meeting_id TEXT NOT NULL,
    fingerprint TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('reserved', 'committed', 'cancelled')),
    title TEXT,
    start_at TEXT,
    end_at TEXT,
    PRIMARY KEY (user_id, meeting_id)
);
CREATE INDEX IF NOT EXISTS account_google_reserved_slot ON account_google_bookings(user_id,end_at)
    WHERE state='reserved';
CREATE INDEX IF NOT EXISTS account_meeting_busy_slot ON account_meetings(user_id,end_at) WHERE deleted=0;

-- Exact provider identifiers let another signed-in device reconcile a moved or cancelled event.
-- These references grant no Google access. Each device still authorizes its own Google account.
CREATE TABLE IF NOT EXISTS account_google_event_refs (
    user_id TEXT NOT NULL,
    meeting_id TEXT NOT NULL,
    google_account TEXT NOT NULL,
    calendar_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    marker TEXT NOT NULL,
    updated_at TEXT,
    status TEXT NOT NULL DEFAULT 'confirmed' CHECK (status IN ('confirmed','tentative','cancelled')),
    busy INTEGER NOT NULL DEFAULT 1 CHECK (busy IN (0,1)),
    PRIMARY KEY (user_id, meeting_id),
    UNIQUE (user_id, calendar_id, event_id),
    FOREIGN KEY (user_id, meeting_id) REFERENCES account_google_bookings(user_id, meeting_id) ON DELETE CASCADE
);
