CREATE TABLE IF NOT EXISTS calendar_oauth_states (
 state_hash TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
 provider TEXT NOT NULL, verifier_cipher TEXT NOT NULL, expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS calendar_state_expiry ON calendar_oauth_states(expires_at);
CREATE TABLE IF NOT EXISTS calendar_provider_grants (
 id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
 provider TEXT NOT NULL CHECK(provider IN ('google','outlook')), provider_subject TEXT NOT NULL,
 email TEXT NOT NULL, refresh_cipher TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
 UNIQUE(provider,provider_subject)
);
CREATE INDEX IF NOT EXISTS calendar_grant_owner ON calendar_provider_grants(user_id);
CREATE TABLE IF NOT EXISTS calendar_sync_blocks (
 user_id TEXT NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
 grant_id TEXT NOT NULL REFERENCES calendar_provider_grants(id) ON DELETE CASCADE,
 event_id TEXT NOT NULL, start_at TEXT NOT NULL, end_at TEXT NOT NULL, etag TEXT NOT NULL,
 PRIMARY KEY(user_id,grant_id,event_id)
);
CREATE TABLE IF NOT EXISTS calendar_protection (
 user_id TEXT PRIMARY KEY REFERENCES account_users(user_id) ON DELETE CASCADE,
 mode TEXT NOT NULL CHECK(mode IN ('notify','decline','remove')), since TEXT NOT NULL, marker TEXT NOT NULL, targets TEXT NOT NULL,
 revision INTEGER NOT NULL DEFAULT 1, dirty INTEGER NOT NULL DEFAULT 1, lease TEXT, lease_until INTEGER NOT NULL DEFAULT 0,
 last_sync INTEGER NOT NULL DEFAULT 0, attention INTEGER NOT NULL DEFAULT 0, failed INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS calendar_watches (
 grant_id TEXT PRIMARY KEY REFERENCES calendar_provider_grants(id) ON DELETE CASCADE,
 provider TEXT NOT NULL, channel TEXT NOT NULL UNIQUE, resource TEXT NOT NULL, secret_hash TEXT NOT NULL, expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS calendar_sync_intents (
 user_id TEXT NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
 grant_id TEXT NOT NULL REFERENCES calendar_provider_grants(id) ON DELETE CASCADE,
 start_at TEXT NOT NULL, end_at TEXT NOT NULL, request_id TEXT NOT NULL, state TEXT NOT NULL,
 PRIMARY KEY(user_id,grant_id,start_at,end_at)
);

CREATE TABLE IF NOT EXISTS calendar_management (
 token_hash TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES account_sessions(session_id) ON DELETE CASCADE,
 kind TEXT NOT NULL CHECK(kind IN ('launch','session')), expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS calendar_management_expiry ON calendar_management(expires_at);
