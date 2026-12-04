-- ADR 0012 revision 3, slice S7a: read-only tokens an AI tool holds to reach `/mcp`.
-- Hashed exactly like account_sessions.token_digest, so the service can verify a token it can
-- never reproduce. Revocation is a timestamp: the owner's list keeps showing a token they withdrew.
CREATE TABLE IF NOT EXISTS account_agent_tokens (
    token_id TEXT PRIMARY KEY NOT NULL,
    token_digest TEXT NOT NULL UNIQUE,
    user_id TEXT NOT NULL,
    label TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    last_used_at INTEGER,
    revoked_at INTEGER
);
CREATE INDEX IF NOT EXISTS account_agent_tokens_owner ON account_agent_tokens(user_id);
