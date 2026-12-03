-- Each device authorizes Google locally. The directory contains labels only, so the other
-- device can tell an unavailable calendar from an empty one when checking a booking.
CREATE TABLE IF NOT EXISTS account_calendar_accounts (
  user_id TEXT NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
  email TEXT NOT NULL,
  PRIMARY KEY (user_id, email)
);
