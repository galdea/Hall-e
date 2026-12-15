-- HAL-22: OAuth 2.0 + PKCE for MCP clients (Codex, Claude, Antigravity, dynamic clients).
-- All secrets (authorization codes, poll tokens, access tokens, refresh tokens) are stored
-- exclusively as SHA-256 base64url digests.

CREATE TABLE IF NOT EXISTS mcp_oauth_clients (
    client_id          TEXT PRIMARY KEY NOT NULL,
    client_name        TEXT NOT NULL,
    client_kind        TEXT NOT NULL CHECK (client_kind IN ('codex', 'claude', 'antigravity', 'other')),
    redirect_uris_json TEXT NOT NULL,
    created_at         INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_oauth_grants (
    grant_id             TEXT PRIMARY KEY NOT NULL,
    user_id              TEXT NOT NULL REFERENCES account_users(user_id),
    client_id            TEXT NOT NULL,
    client_name          TEXT NOT NULL,
    kind                 TEXT NOT NULL CHECK (kind IN ('codex', 'claude', 'antigravity', 'other')),
    scopes_json          TEXT NOT NULL,
    issued_by_session_id TEXT,
    created_at           INTEGER NOT NULL,
    last_used_at         INTEGER,
    revoked_at           INTEGER
);
CREATE INDEX IF NOT EXISTS mcp_oauth_grants_owner ON mcp_oauth_grants(user_id, kind, revoked_at);

CREATE TABLE IF NOT EXISTS mcp_oauth_requests (
    request_id            TEXT PRIMARY KEY NOT NULL,
    poll_digest           TEXT NOT NULL UNIQUE,
    client_id             TEXT NOT NULL,
    client_name           TEXT NOT NULL,
    client_kind           TEXT NOT NULL CHECK (client_kind IN ('codex', 'claude', 'antigravity', 'other')),
    redirect_uri          TEXT NOT NULL,
    state                 TEXT,
    code_challenge        TEXT NOT NULL,
    code_challenge_method TEXT NOT NULL CHECK (code_challenge_method = 'S256'),
    scopes_json           TEXT NOT NULL,
    status                TEXT NOT NULL CHECK (status IN ('pending', 'approved', 'denied', 'consumed')),
    user_id               TEXT,
    grant_id              TEXT,
    issued_by_session_id  TEXT,
    created_at            INTEGER NOT NULL,
    expires_at            INTEGER NOT NULL,
    decided_at            INTEGER
);
CREATE INDEX IF NOT EXISTS mcp_oauth_requests_expiry ON mcp_oauth_requests(expires_at);

CREATE TABLE IF NOT EXISTS mcp_oauth_codes (
    code_digest           TEXT PRIMARY KEY NOT NULL,
    grant_id              TEXT NOT NULL REFERENCES mcp_oauth_grants(grant_id),
    user_id               TEXT NOT NULL REFERENCES account_users(user_id),
    client_id             TEXT NOT NULL,
    redirect_uri          TEXT NOT NULL,
    code_challenge        TEXT NOT NULL,
    code_challenge_method TEXT NOT NULL CHECK (code_challenge_method = 'S256'),
    scopes_json           TEXT NOT NULL,
    issued_by_session_id  TEXT,
    created_at            INTEGER NOT NULL,
    expires_at            INTEGER NOT NULL,
    consumed_at           INTEGER
);
CREATE INDEX IF NOT EXISTS mcp_oauth_codes_expiry ON mcp_oauth_codes(expires_at);

CREATE TABLE IF NOT EXISTS mcp_oauth_tokens (
    token_id             TEXT PRIMARY KEY NOT NULL,
    grant_id             TEXT NOT NULL REFERENCES mcp_oauth_grants(grant_id),
    user_id              TEXT NOT NULL REFERENCES account_users(user_id),
    client_id            TEXT NOT NULL,
    scopes_json          TEXT NOT NULL,
    access_token_digest  TEXT NOT NULL UNIQUE,
    refresh_token_digest TEXT UNIQUE,
    auth_code_digest     TEXT,
    issued_by_session_id TEXT,
    created_at           INTEGER NOT NULL,
    expires_at           INTEGER NOT NULL,
    refresh_expires_at   INTEGER,
    last_used_at         INTEGER,
    revoked_at           INTEGER
);
CREATE INDEX IF NOT EXISTS mcp_oauth_tokens_owner ON mcp_oauth_tokens(user_id, grant_id, revoked_at);
