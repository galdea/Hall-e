import {AGENT_TOKEN_PREFIX} from "./account-auth.mjs";
import {mcpEnabled} from "./account-features.mjs";
import {accountJSON, isAccountId} from "./account-meetings.mjs";
import {authorizeMcpProjectCall} from "./imba-mcp-scope.mjs";

// ADR 0012 revision 3, slice S7a. The signed-in app mints a read-only token, shows it once and
// then only ever shows its label and last use. Nothing here logs or returns the token again.
const MAX_LIVE_TOKENS = 20;
const fail = (error, status) => accountJSON({error}, status);
const encoder = new TextEncoder();
const base64url = bytes => btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
const digestOf = async value =>
  base64url(new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(value))));

// A label is user content: bounded, free of control characters, never logged.
function tokenLabel(value) {
  const label = typeof value === "string" ? value.trim() : "";
  if (!label || label.length > 80 || /[\u0000-\u001f\u007f]/u.test(label)) return null;
  return label;
}

const serialize = row => ({tokenId: row.token_id, label: row.label, createdAt: row.created_at,
  lastUsedAt: row.last_used_at ?? null, revokedAt: row.revoked_at ?? null});

async function mint(request, env, owner) {
  let body;
  try { body = await request.json(); } catch { return fail("invalid_json", 400); }
  const label = tokenLabel(body?.label);
  if (!label) return fail("invalid_label", 400);
  const db = env.ACCOUNT_DB;
  const token = AGENT_TOKEN_PREFIX + base64url(crypto.getRandomValues(new Uint8Array(32)));
  const tokenId = crypto.randomUUID();
  const createdAt = Date.now();
  // The cap is part of the insert, so two apps minting at once cannot both pass a prior count.
  await db.prepare(`INSERT INTO account_agent_tokens(token_id,token_digest,user_id,label,created_at,last_used_at,revoked_at)
    SELECT ?,?,?,?,?,NULL,NULL
    WHERE (SELECT COUNT(*) FROM account_agent_tokens WHERE user_id=? AND revoked_at IS NULL) < ?`)
    .bind(tokenId, await digestOf(token), owner, label, createdAt, owner, MAX_LIVE_TOKENS).run();
  const saved = await db.prepare("SELECT token_id,label,created_at,last_used_at,revoked_at FROM account_agent_tokens WHERE token_id=? AND user_id=?")
    .bind(tokenId, owner).first();
  if (!saved) return fail("token_limit", 409);
  return accountJSON({...serialize(saved), token});
}

export async function agentTokenRoutes(request, env, owner, tokenId) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  const db = env.ACCOUNT_DB;
  if (tokenId === undefined) {
    if (request.method === "POST") return mint(request, env, owner);
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const {results} = await db.prepare(`SELECT token_id,label,created_at,last_used_at,revoked_at
      FROM account_agent_tokens WHERE user_id=? ORDER BY created_at, token_id`).bind(owner).all();
    return accountJSON({tokens: results.map(serialize)});
  }
  if (request.method !== "DELETE") return fail("method_not_allowed", 405);
  if (!isAccountId(tokenId)) return fail("not_found", 404);
  // Revoking twice answers the same: the tool holding it is locked out either way.
  const row = await db.prepare(`UPDATE account_agent_tokens SET revoked_at=COALESCE(revoked_at,?)
    WHERE token_id=? AND user_id=? RETURNING token_id`).bind(Date.now(), tokenId.toLowerCase(), owner).first();
  if (!row) return fail("not_found", 404);
  return new Response(null, {status: 204, headers: {"Cache-Control": "private, no-store"}});
}

/**
 * Verifies whether an agent-token owner still holds active access to a shared project
 * without revoking their token for personal meetings or other projects.
 */
export async function assertAgentProjectAccess(db, userId, {
  projectId = null,
  projectRef = null,
  write = false,
  env = {},
} = {}) {
  const authz = await authorizeMcpProjectCall(db, {
    actorUserId: userId,
    projectId,
    projectRef,
    write,
    env,
  });
  if (!authz.allowed) {
    return {
      allowed: false,
      status: authz.status ?? 403,
      error: authz.reason,
      ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId: projectId ?? authz.projectId } : {}),
    };
  }
  return authz;
}
