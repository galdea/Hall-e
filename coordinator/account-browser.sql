-- Additional short-lived handshake state for system-browser sign-in.
CREATE TABLE IF NOT EXISTS account_browser_attempts (
  poll_hash TEXT PRIMARY KEY,
  state_hash TEXT NOT NULL UNIQUE,
  link_bearer_hash TEXT NOT NULL,
  challenge_id TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  phase TEXT NOT NULL CHECK (phase IN ('waiting','ready','denied')),
  authorization_code TEXT,
  confirmation_tag TEXT,
  failed_confirmations INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS account_browser_expiry ON account_browser_attempts(expires_at);

-- ADR 0012 revision 3 I1: what the client chose when it started the attempt — which provider's
-- account picker to open, and where to send the user back to. A companion table because
-- migrations are re-applied in sorted order and never ALTER an existing one. The trigger retires
-- the row with its attempt, so the expiry sweep, a denial, a consumed finish and deleteAccount
-- all clean up without naming this table. A missing row is an older client: Google, typed code.
CREATE TABLE IF NOT EXISTS account_browser_attempt_options (
  state_hash TEXT PRIMARY KEY,
  provider TEXT NOT NULL CHECK (provider IN ('google','microsoft')),
  return_to TEXT CHECK (return_to IS NULL OR return_to IN ('mac','android'))
);
CREATE TRIGGER IF NOT EXISTS account_browser_options_retired
AFTER DELETE ON account_browser_attempts
BEGIN
  DELETE FROM account_browser_attempt_options WHERE state_hash = OLD.state_hash;
END;
