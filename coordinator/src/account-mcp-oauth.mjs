import { accountProofTag, authenticate, allowedEmailsList, consumeRateLimit, revokeUserMcpOAuth, rosterUnconfigured } from "./account-auth.mjs";
import { mcpEnabled, publicOrigin } from "./account-features.mjs";
import { accountJSON, isAccountId } from "./account-meetings.mjs";

const ACCESS_TTL_MS = 60 * 60 * 1000;
const REFRESH_TTL_MS = 30 * 24 * 60 * 60 * 1000;
const REQUEST_TTL_MS = 5 * 60 * 1000;
const CODE_TTL_MS = 5 * 60 * 1000;

export const OAUTH_ACCESS_PREFIX = "halle_oauth_";
export const OAUTH_REFRESH_PREFIX = "halle_rt_";
const REQUEST_ID_RE = /^[A-Za-z0-9_-]{16,128}$/;
const CODE_CHALLENGE_RE = /^[A-Za-z0-9_-]{43}$/;
const CODE_VERIFIER_RE = /^[A-Za-z0-9._~-]{43,128}$/;

const encoder = new TextEncoder();
const base64url = bytes =>
  btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
const randomSecret = () => base64url(crypto.getRandomValues(new Uint8Array(32)));
const sha256Base64Url = async value =>
  base64url(new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(value))));

const BUILTIN_CLIENTS = new Map([
  ["codex", {
    clientId: "codex",
    clientName: "Codex",
    kind: "codex",
    redirectUris: [
      "http://127.0.0.1/callback",
      "http://localhost/callback",
      "http://[::1]/callback",
      "halle-mcp://codex/callback",
      "halle-mcp://callback",
    ],
  }],
  ["claude", {
    clientId: "claude",
    clientName: "Claude",
    kind: "claude",
    redirectUris: [
      "http://127.0.0.1/callback",
      "http://localhost/callback",
      "http://[::1]/callback",
      "https://claude.ai/api/mcp/auth_callback",
      "halle-mcp://claude/callback",
      "halle-mcp://callback",
    ],
  }],
  ["claude-code", {
    clientId: "claude-code",
    clientName: "Claude Code",
    kind: "claude",
    redirectUris: [
      "http://127.0.0.1/callback",
      "http://localhost/callback",
      "http://[::1]/callback",
      "halle-mcp://claude/callback",
      "halle-mcp://callback",
    ],
  }],
  ["antigravity", {
    clientId: "antigravity",
    clientName: "Antigravity",
    kind: "antigravity",
    redirectUris: [
      "http://127.0.0.1/callback",
      "http://localhost/callback",
      "http://[::1]/callback",
      "halle-mcp://antigravity/callback",
      "halle-mcp://callback",
    ],
  }],
]);

const VALID_KINDS = new Set(["codex", "claude", "antigravity", "other"]);

const escapeHTML = value =>
  String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");

const fail = (error, status, extra = {}) =>
  Response.json({ error, ...extra }, { status, headers: { "Cache-Control": "no-store" } });

const oauthError = (error, description, status = 400) =>
  Response.json({ error, error_description: description }, { status, headers: { "Cache-Control": "no-store" } });

const PAGE_POLICY = "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'";
const POLL_SCRIPT = `(function(){var l=document.getElementById("continue-link");if(!l)return;var u=l.getAttribute("href");if(!u)return;var t=0,b=false;function c(){if(b)return;b=true;fetch(u,{headers:{Accept:"application/json"},cache:"no-store"}).then(function(r){if(r.status===410){clearInterval(t);return null;}return r.ok?r.json():null;}).then(function(d){if(d&&d.redirectTo){clearInterval(t);window.location.assign(d.redirectTo);}}).catch(function(){}).finally(function(){b=false;});}t=setInterval(c,1500);document.addEventListener("visibilitychange",function(){if(!document.hidden)c();});window.addEventListener("focus",c);})();`;
const POLL_SCRIPT_HASH = "sha256-fa0pFcnc3yg3vCXDrAllR7WFx0Wn52qK2WU2EJg+wqc=";
const POLL_PAGE_POLICY = `default-src 'none'; style-src 'unsafe-inline'; script-src '${POLL_SCRIPT_HASH}'; connect-src 'self'; frame-ancestors 'none'`;
const STYLE = `:root{color-scheme:light dark;--ink:#111;--quiet:#5c5c5c;--accent:#1f6feb;--paper:#fff}
@media(prefers-color-scheme:dark){:root{--ink:#f2f2f2;--quiet:#a8a8a8;--accent:#4c8dff;--paper:#111}}
*{box-sizing:border-box}
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:2rem 1.5rem;
background:#f2f1ee;color:#30333a;text-align:center;font:1rem/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}
@media(prefers-color-scheme:dark){body{background:#292b30;color:#f6f4f0;--paper:#33353a;--quiet:#d4d7de;--accent:#235fad}}
main{width:100%;max-width:28rem;padding:2rem;background:var(--paper);border-radius:1.25rem;box-shadow:0 10px 40px #0001}
h1{font-size:1.35rem;margin:0 0 .5rem;font-weight:650}
p{margin:0 0 1.1rem;color:var(--quiet)}
a.primary{display:block;padding:.9rem 1.2rem;border-radius:.75rem;background:var(--accent);color:#fff;text-decoration:none;font-weight:650;margin-bottom:.75rem}
a.secondary{display:block;padding:.65rem 1rem;border-radius:.75rem;border:1px solid #0002;color:var(--ink);text-decoration:none;font-weight:550;margin-bottom:.75rem}
.meta{font-size:.9rem;background:#0001;padding:.75rem 1rem;border-radius:.65rem;margin-bottom:1.2rem;text-align:left}`;

function htmlPage(title, body, refreshUrl = null, status = 200) {
  const refreshTag = refreshUrl ? `<noscript><meta http-equiv="refresh" content="10; url=${escapeHTML(refreshUrl)}"></noscript>` : "";
  const scriptTag = refreshUrl ? `<script>${POLL_SCRIPT}</script>` : "";
  const policy = refreshUrl ? POLL_PAGE_POLICY : PAGE_POLICY;
  return new Response(`<!doctype html>
<html lang="es"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">${refreshTag}
<title>${escapeHTML(title)}</title><style>${STYLE}</style></head>
<body><main>${body}</main>${scriptTag}</body></html>
`, {
    status,
    headers: {
      "Cache-Control": "no-store",
      "Referrer-Policy": "no-referrer",
      "X-Content-Type-Options": "nosniff",
      "Content-Security-Policy": policy,
      "Content-Type": "text/html; charset=utf-8",
    },
  });
}

export function oauthOrigin(env, request) {
  const configured = publicOrigin(env);
  if (configured) return configured;
  if (request) {
    const url = new URL(request.url);
    if (["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)) return url.origin;
  }
  return null;
}

export function supportedMcpScopes(env) {
  return env?.ACCOUNT_CONTEXT_MCP_WRITE === "on"
    ? ["context:read", "context:write"]
    : ["context:read"];
}

export function mcpWwwAuthenticate(env, request, { error = null, scope = "context:read" } = {}) {
  const origin = oauthOrigin(env, request);
  if (!origin) return 'Bearer realm="Imba-Context"';
  const parts = ['Bearer realm="Imba-Context"'];
  if (error) parts.push(`error="${error}"`);
  parts.push(`resource_metadata="${origin}/.well-known/oauth-protected-resource/mcp"`);
  if (scope) parts.push(`scope="${scope}"`);
  return parts.join(", ");
}

function inferClientKind(clientIdOrName, explicitKind = null) {
  if (explicitKind && VALID_KINDS.has(String(explicitKind).toLowerCase())) {
    return String(explicitKind).toLowerCase();
  }
  const text = String(clientIdOrName ?? "").toLowerCase();
  if (text.includes("codex")) return "codex";
  if (text.includes("claude")) return "claude";
  if (text.includes("antigravity")) return "antigravity";
  return "other";
}

function isLoopbackHost(hostname) {
  return hostname === "127.0.0.1" || hostname === "localhost" || hostname === "[::1]";
}

const BLOCKED_REDIRECT_SCHEMES = new Set([
  "javascript:", "data:", "file:", "vbscript:", "blob:", "about:", "ftp:", "mailto:", "tel:", "sms:",
]);
const ALLOWED_CUSTOM_SCHEMES = new Set([
  "halle-mcp:", "cursor:", "vscode:", "vscode-insiders:", "windsurf:", "antigravity:", "claude:",
]);

function isPrivateOrLocalHttpsHost(hostname) {
  const host = String(hostname ?? "").toLowerCase().replace(/^\[|\]$/g, "");
  if (!host) return true;
  if (
    host === "localhost" ||
    host.endsWith(".localhost") ||
    host.endsWith(".local") ||
    host.endsWith(".internal") ||
    host.endsWith(".invalid")
  ) {
    return true;
  }
  if (host === "::1" || host === "::" || /^fe80:/i.test(host) || /^f[cd][0-9a-f]{2}:/i.test(host)) {
    return true;
  }
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(host);
  if (!m) return false;
  const [a, b] = [Number(m[1]), Number(m[2])];
  if (a === 10 || a === 127 || a === 0) return true;
  if (a === 169 && b === 254) return true;
  if (a === 192 && b === 168) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  if (a === 100 && b >= 64 && b <= 127) return true;
  return false;
}

function isAllowedRedirectUri(raw) {
  if (typeof raw !== "string" || !raw.trim() || raw.length > 1024) return false;
  let parsed;
  try { parsed = new URL(raw); } catch { return false; }
  if (parsed.hash) return false;
  if (parsed.username || parsed.password) return false;
  const proto = parsed.protocol.toLowerCase();
  if (BLOCKED_REDIRECT_SCHEMES.has(proto)) return false;
  if (proto === "http:") {
    return isLoopbackHost(parsed.hostname);
  }
  if (proto === "https:") {
    return Boolean(parsed.hostname) && !isPrivateOrLocalHttpsHost(parsed.hostname);
  }
  if (ALLOWED_CUSTOM_SCHEMES.has(proto)) {
    return Boolean(parsed.hostname || (parsed.pathname && parsed.pathname !== "/"));
  }
  return false;
}

function redirectMatches(requested, registeredList) {
  let reqUrl;
  try { reqUrl = new URL(requested); } catch { return false; }
  for (const candidate of registeredList) {
    let regUrl;
    try { regUrl = new URL(candidate); } catch { continue; }
    if (reqUrl.protocol === "http:" && regUrl.protocol === "http:" &&
        isLoopbackHost(reqUrl.hostname) && isLoopbackHost(regUrl.hostname) &&
        reqUrl.hostname === regUrl.hostname && reqUrl.pathname === regUrl.pathname &&
        reqUrl.search === regUrl.search && reqUrl.hash === regUrl.hash &&
        reqUrl.username === regUrl.username && reqUrl.password === regUrl.password) {
      return true;
    }
    if (requested === candidate) return true;
  }
  return false;
}

function redirectDisplayHost(raw) {
  try {
    const u = new URL(raw);
    return u.host || u.protocol.replace(/:$/, "");
  } catch {
    return "";
  }
}

const IGNORED_STANDARD_SCOPES = new Set(["offline_access", "openid"]);

function parseScopes(rawScope, env) {
  const supported = new Set(supportedMcpScopes(env));
  const text = typeof rawScope === "string" ? rawScope.trim() : "";
  if (!text) return ["context:read"];
  const rawParts = [...new Set(text.split(/\s+/).filter(Boolean))];
  const parts = rawParts.filter(s => !IGNORED_STANDARD_SCOPES.has(s)).sort();
  if (rawParts.length > 0 && parts.length === 0) return ["context:read"];
  if (!parts.length || parts.some(s => !supported.has(s))) return null;
  return parts;
}

function isValidResourceParam(rawResource, origin) {
  if (rawResource === undefined || rawResource === null || rawResource === "") return true;
  if (typeof rawResource !== "string" || rawResource.length > 512) return false;
  try {
    const u = new URL(rawResource);
    if (u.search || u.hash || u.username || u.password) return false;
    const normalized = `${u.origin}${u.pathname.replace(/\/+$/, "")}`;
    return normalized === `${origin}/mcp`;
  } catch {
    return false;
  }
}

function extractBasicClientId(request) {
  const auth = request.headers.get("authorization") || "";
  if (!auth.toLowerCase().startsWith("basic ")) return null;
  const b64 = auth.slice(6).trim();
  if (!b64) return null;
  try {
    const decoded = atob(b64);
    const sep = decoded.indexOf(":");
    const rawId = sep >= 0 ? decoded.slice(0, sep) : decoded;
    return decodeURIComponent(rawId).trim() || null;
  } catch {
    return null;
  }
}

function normalizeState(value) {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string" || value.length > 512 || /[\u0000-\u001f\u007f]/u.test(value)) return undefined;
  return value;
}

function cleanClientName(value, fallback = "MCP Client") {
  const text = typeof value === "string" ? value.trim() : "";
  if (!text) return fallback;
  if (text.length > 80 || /[\u0000-\u001f\u007f]/u.test(text)) return null;
  return text;
}

async function resolveClient(db, clientId) {
  if (typeof clientId !== "string" || !clientId.trim() || clientId.length > 128) return null;
  const builtin = BUILTIN_CLIENTS.get(clientId);
  if (builtin) return builtin;
  const row = await db.prepare(
    "SELECT client_id, client_name, client_kind, redirect_uris_json FROM mcp_oauth_clients WHERE client_id=?"
  ).bind(clientId).first();
  if (!row) return null;
  let redirectUris = [];
  try { redirectUris = JSON.parse(row.redirect_uris_json || "[]"); } catch { redirectUris = []; }
  return {
    clientId: row.client_id,
    clientName: row.client_name,
    kind: row.client_kind,
    redirectUris,
  };
}

async function userIsRosterEligible(db, env, userId) {
  if (rosterUnconfigured(env)) return false;
  const testers = allowedEmailsList(env);
  if (testers === null) return true;
  if (testers.length === 0) return false;
  const row = await db.prepare(
    "SELECT 1 FROM json_each(?) AS tester JOIN account_emails AS e ON e.email = tester.value WHERE e.user_id = ?"
  ).bind(JSON.stringify(testers), userId).first();
  return Boolean(row);
}

async function parseFormOrJson(request, maxBytes = 16_384) {
  const contentLength = Number(request.headers.get("content-length"));
  if (Number.isFinite(contentLength) && contentLength > maxBytes) return { error: "body_too_large", status: 413 };
  const reader = request.body?.getReader();
  if (!reader) return { data: {} };
  const chunks = [];
  let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > maxBytes) {
        await reader.cancel();
        return { error: "body_too_large", status: 413 };
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  const text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  const contentType = (request.headers.get("content-type") || "").toLowerCase();
  if (contentType.includes("application/x-www-form-urlencoded")) {
    const params = new URLSearchParams(text);
    const out = {};
    for (const [k, v] of params.entries()) out[k] = v;
    return { data: out };
  }
  if (!text.trim()) return { data: {} };
  try {
    const parsed = JSON.parse(text);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return { error: "invalid_request", status: 400 };
    return { data: parsed };
  } catch {
    return { error: "invalid_request", status: 400 };
  }
}

async function findActiveGrant(db, userId, clientId, scopes) {
  const scopesJson = JSON.stringify([...scopes].sort());
  return db.prepare(`
    SELECT grant_id, client_id, client_name, kind, scopes_json, created_at, last_used_at
    FROM mcp_oauth_grants
    WHERE user_id=? AND client_id=? AND scopes_json=? AND revoked_at IS NULL
    ORDER BY created_at DESC LIMIT 1
  `).bind(userId, clientId, scopesJson).first();
}

async function findOrCreateGrant(db, { userId, client, scopes, sessionId = null, now = Date.now() }) {
  const sortedScopes = [...scopes].sort();
  const existing = await findActiveGrant(db, userId, client.clientId, sortedScopes);
  if (existing) {
    if (sessionId) {
      await db.prepare(
        "UPDATE mcp_oauth_grants SET issued_by_session_id=? WHERE grant_id=? AND user_id=?"
      ).bind(sessionId, existing.grant_id, userId).run();
    }
    return existing.grant_id;
  }
  const grantId = crypto.randomUUID();
  await db.prepare(`
    INSERT INTO mcp_oauth_grants (
      grant_id, user_id, client_id, client_name, kind, scopes_json, issued_by_session_id, created_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  `).bind(
    grantId, userId, client.clientId, client.clientName, client.kind,
    JSON.stringify(sortedScopes), sessionId, now
  ).run();
  return grantId;
}

async function issueAuthCode(db, {
  grantId,
  userId,
  clientId,
  redirectUri,
  codeChallenge,
  scopes,
  sessionId = null,
  now = Date.now(),
}) {
  const code = randomSecret();
  const codeDigest = await sha256Base64Url(code);
  await db.prepare(`
    INSERT INTO mcp_oauth_codes (
      code_digest, grant_id, user_id, client_id, redirect_uri, code_challenge,
      code_challenge_method, scopes_json, issued_by_session_id, created_at, expires_at
    ) VALUES (?, ?, ?, ?, ?, ?, 'S256', ?, ?, ?, ?)
  `).bind(
    codeDigest, grantId, userId, clientId, redirectUri, codeChallenge,
    JSON.stringify([...scopes].sort()), sessionId, now, now + CODE_TTL_MS
  ).run();
  return code;
}

function buildRedirectUrl(redirectUri, params) {
  const u = new URL(redirectUri);
  for (const [k, v] of Object.entries(params)) {
    if (v !== null && v !== undefined) u.searchParams.set(k, String(v));
  }
  return u.toString();
}

function wantsJson(request) {
  const accept = (request.headers.get("accept") || "").toLowerCase();
  return accept.includes("application/json") && !accept.includes("text/html");
}

function wantsHtml(request) {
  const accept = (request.headers.get("accept") || "").toLowerCase();
  return accept.includes("text/html");
}

function authorizeRedirectError(request, redirectUri, state, error, description) {
  if (wantsHtml(request) && !wantsJson(request)) {
    const target = buildRedirectUrl(redirectUri, {
      error,
      error_description: description,
      ...(state ? { state } : {}),
    });
    return Response.redirect(target, 302);
  }
  return oauthError(error, description);
}

async function handleProtectedResourceMetadata(request, env) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  if (request.method !== "GET") return fail("method_not_allowed", 405);
  const origin = oauthOrigin(env, request);
  if (!origin) return fail("not_found", 404);
  return Response.json({
    resource: `${origin}/mcp`,
    authorization_servers: [origin],
    scopes_supported: supportedMcpScopes(env),
    bearer_methods_supported: ["header"],
  }, { headers: { "Cache-Control": "no-store" } });
}

async function handleAuthorizationServerMetadata(request, env) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  if (request.method !== "GET") return fail("method_not_allowed", 405);
  const origin = oauthOrigin(env, request);
  if (!origin) return fail("not_found", 404);
  return Response.json({
    issuer: origin,
    authorization_endpoint: `${origin}/oauth/authorize`,
    token_endpoint: `${origin}/oauth/token`,
    registration_endpoint: `${origin}/oauth/register`,
    revocation_endpoint: `${origin}/oauth/revoke`,
    code_challenge_methods_supported: ["S256"],
    grant_types_supported: ["authorization_code", "refresh_token"],
    token_endpoint_auth_methods_supported: ["none"],
    response_types_supported: ["code"],
    scopes_supported: supportedMcpScopes(env),
  }, { headers: { "Cache-Control": "no-store" } });
}

async function handleRegister(request, env) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  if (request.method !== "POST") return fail("method_not_allowed", 405);
  if (!env.ACCOUNT_DB) return fail("service_unavailable", 503);
  const now = Date.now();
  if (typeof env.ACCOUNT_AUTH_SECRET === "string" && env.ACCOUNT_AUTH_SECRET.length >= 32) {
    const clientIp = (request.headers.get("cf-connecting-ip") || "unknown").trim();
    const bucket = await accountProofTag(env, `oauth-register:${clientIp}`);
    if (!await consumeRateLimit(env.ACCOUNT_DB, bucket, 20, now)) {
      return oauthError("temporarily_unavailable", "Too many client registrations.", 429);
    }
  }
  const parsed = await parseFormOrJson(request, 16_384);
  if (parsed.error) return oauthError(parsed.error, "Invalid registration payload.", parsed.status);
  const body = parsed.data;
  const rawUris = body.redirect_uris;
  if (!Array.isArray(rawUris) || rawUris.length === 0 || rawUris.length > 10 || !rawUris.every(isAllowedRedirectUri)) {
    return oauthError("invalid_redirect_uri", "At least one loopback or HTTPS redirect_uri is required.", 400);
  }
  const clientName = cleanClientName(body.client_name, "MCP Client");
  if (!clientName) {
    return oauthError("invalid_client_metadata", "client_name must be a valid short string.", 400);
  }
  // Dynamically registered clients are unauthenticated; never let them claim first-party kinds.
  const kind = "other";
  const clientId = `mcp_${randomSecret().slice(0, 24)}`;
  await env.ACCOUNT_DB.prepare(`
    INSERT INTO mcp_oauth_clients (client_id, client_name, client_kind, redirect_uris_json, created_at)
    VALUES (?, ?, ?, ?, ?)
  `).bind(clientId, clientName, kind, JSON.stringify(rawUris), now).run();

  return Response.json({
    client_id: clientId,
    client_name: clientName,
    client_kind: kind,
    redirect_uris: rawUris,
    token_endpoint_auth_method: "none",
    grant_types: ["authorization_code", "refresh_token"],
    response_types: ["code"],
    code_challenge_methods: ["S256"],
  }, { status: 201, headers: { "Cache-Control": "no-store" } });
}

async function handleAuthorizeGet(request, env) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  if (!env.ACCOUNT_DB || rosterUnconfigured(env)) return fail("service_unavailable", 503);
  const origin = oauthOrigin(env, request);
  if (!origin) return fail("not_found", 404);

  const url = new URL(request.url);
  const responseType = url.searchParams.get("response_type");
  const clientId = url.searchParams.get("client_id");
  const redirectUri = url.searchParams.get("redirect_uri");
  const codeChallenge = url.searchParams.get("code_challenge");
  const codeChallengeMethod = url.searchParams.get("code_challenge_method");
  const state = normalizeState(url.searchParams.get("state"));
  const scopes = parseScopes(url.searchParams.get("scope"), env);
  const resource = url.searchParams.get("resource");

  if (state === undefined) return oauthError("invalid_request", "Invalid state parameter.");
  const client = await resolveClient(env.ACCOUNT_DB, clientId);
  if (!client) return oauthError("invalid_client", "Unknown client_id.");
  if (!redirectUri || !isAllowedRedirectUri(redirectUri) || !redirectMatches(redirectUri, client.redirectUris)) {
    return oauthError("invalid_redirect_uri", "redirect_uri is not registered for this client.");
  }
  if (responseType !== "code") {
    return authorizeRedirectError(request, redirectUri, state, "unsupported_response_type", "Only response_type=code is supported.");
  }
  if (codeChallengeMethod !== "S256" || !codeChallenge || !CODE_CHALLENGE_RE.test(codeChallenge)) {
    return authorizeRedirectError(request, redirectUri, state, "invalid_request", "PKCE with code_challenge_method=S256 is required.");
  }
  if (!scopes) {
    return authorizeRedirectError(request, redirectUri, state, "invalid_scope", "Requested scope is not supported.");
  }
  if (!isValidResourceParam(resource, origin)) {
    return authorizeRedirectError(request, redirectUri, state, "invalid_target", "Requested resource is not valid for this server.");
  }

  const now = Date.now();
  // Clean up expired requests opportunistically.
  await env.ACCOUNT_DB.prepare("DELETE FROM mcp_oauth_requests WHERE expires_at <= ?").bind(now).run();

  // If the caller already holds a valid Imba-Context session bearer, reuse active grant immediately
  // if one exists for (userId, clientId, same scopes) AND the redirect destination is safe to reuse.
  if (request.headers.has("Authorization")) {
    const session = await authenticate(request, env);
    if (!session) return oauthError("access_denied", "Invalid session bearer.", 401);
    const activeGrant = await findActiveGrant(env.ACCOUNT_DB, session.userId, client.clientId, scopes);
    const reqParsed = new URL(redirectUri);
    const isSafeReuseDestination = (() => {
      if (reqParsed.protocol === "http:" && isLoopbackHost(reqParsed.hostname)) return true;
      if (ALLOWED_CUSTOM_SCHEMES.has(reqParsed.protocol)) return true;
      if (reqParsed.protocol === "https:") {
        const httpsOrigins = new Set(
          (client.redirectUris || []).map(u => { try { const p = new URL(u); return p.protocol === "https:" ? p.origin : null; } catch { return null; } }).filter(Boolean)
        );
        return httpsOrigins.size === 1 && httpsOrigins.has(reqParsed.origin);
      }
      return false;
    })();
    if (activeGrant && isSafeReuseDestination) {
      if (session.sessionId) {
        await env.ACCOUNT_DB.prepare(
          "UPDATE mcp_oauth_grants SET issued_by_session_id=? WHERE grant_id=? AND user_id=?"
        ).bind(session.sessionId, activeGrant.grant_id, session.userId).run();
      }
      const code = await issueAuthCode(env.ACCOUNT_DB, {
        grantId: activeGrant.grant_id,
        userId: session.userId,
        clientId: client.clientId,
        redirectUri,
        codeChallenge,
        scopes,
        sessionId: session.sessionId,
        now,
      });
      const redirectTo = buildRedirectUrl(redirectUri, { code, ...(state ? { state } : {}) });
      if (wantsJson(request)) {
        return Response.json({
          autoApproved: true,
          code,
          state,
          redirectTo,
          grantId: activeGrant.grant_id,
        }, { headers: { "Cache-Control": "no-store" } });
      }
      return Response.redirect(redirectTo, 302);
    }
  }

  const requestId = randomSecret();
  const pollSecret = randomSecret();
  const pollDigest = await sha256Base64Url(pollSecret);
  await env.ACCOUNT_DB.prepare(`
    INSERT INTO mcp_oauth_requests (
      request_id, poll_digest, client_id, client_name, client_kind, redirect_uri, state,
      code_challenge, code_challenge_method, scopes_json, status, created_at, expires_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'S256', ?, 'pending', ?, ?)
  `).bind(
    requestId, pollDigest, client.clientId, client.clientName, client.kind,
    redirectUri, state, codeChallenge, JSON.stringify(scopes), now, now + REQUEST_TTL_MS
  ).run();

  const pollUrl = `${origin}/oauth/authorize/poll?request=${encodeURIComponent(requestId)}&poll=${encodeURIComponent(pollSecret)}`;
  const appLink = `halle://mcp-consent?request=${encodeURIComponent(requestId)}`;
  if (wantsJson(request)) {
    return Response.json({
      requestId,
      pollSecret,
      pollUrl,
      consentUri: appLink,
      clientId: client.clientId,
      clientName: client.clientName,
      kind: client.kind,
      scopes,
      redirectHost: redirectDisplayHost(redirectUri),
      expiresAt: now + REQUEST_TTL_MS,
    }, { headers: { "Cache-Control": "no-store" } });
  }

  const hasWrite = scopes.includes("context:write");
  const isExternalDcr = client.kind === "other" || String(client.clientId).startsWith("mcp_");
  const accessSummary = hasWrite
    ? "Autoriza el acceso de lectura y <strong>MODIFICACIÓN</strong> a tus proyectos, tareas, decisiones y repositorios."
    : "Autoriza el acceso de solo lectura a tus reuniones y contexto.";
  const externalBadge = isExternalDcr
    ? `<div><strong>Verificación:</strong> Cliente externo registrado dinámicamente (no verificado)</div>`
    : "";

  return htmlPage(
    `Conectar ${client.clientName} — Imba Context`,
    `<h1>Conectar ${escapeHTML(client.clientName)}</h1>
<p>${accessSummary}</p>
<div class="meta">
  <div><strong>Aplicación:</strong> ${escapeHTML(client.clientName)}</div>
  ${externalBadge}
  <div><strong>Permiso:</strong> ${escapeHTML(scopes.join(" "))}</div>
  <div><strong>Destino:</strong> <strong>${escapeHTML(redirectDisplayHost(redirectUri))}</strong></div>
</div>
<a class="primary" href="${escapeHTML(appLink)}">Abrir en Imba Context</a>
<a id="continue-link" class="secondary" href="${escapeHTML(pollUrl)}">Continuar después de aprobar</a>
<p>Si ya iniciaste sesión en la app de Imba Context, confírmalo allí; esta página continuará automáticamente.</p>`,
    pollUrl
  );
}

async function handleAuthorizePoll(request, env) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  if (request.method !== "GET") return fail("method_not_allowed", 405);
  const origin = oauthOrigin(env, request);
  if (!origin || !env.ACCOUNT_DB) return fail("not_found", 404);

  const url = new URL(request.url);
  const requestId = url.searchParams.get("request") || "";
  const pollSecret = url.searchParams.get("poll") || "";
  if (!REQUEST_ID_RE.test(requestId) || !pollSecret) return oauthError("invalid_request", "Invalid poll parameters.");

  const pollDigest = await sha256Base64Url(pollSecret);
  const now = Date.now();
  const row = await env.ACCOUNT_DB.prepare(
    "SELECT * FROM mcp_oauth_requests WHERE request_id=? AND poll_digest=?"
  ).bind(requestId, pollDigest).first();
  if (!row) return oauthError("invalid_request", "Authorization request not found.", 404);
  if (row.status === "consumed") return oauthError("invalid_request", "Authorization request already consumed.", 410);
  if (row.expires_at <= now && row.status === "pending") {
    return wantsJson(request)
      ? Response.json({ status: "expired" }, { status: 410, headers: { "Cache-Control": "no-store" } })
      : htmlPage("Solicitud caducada", "<h1>Solicitud caducada</h1><p>Vuelve a iniciar la conexión desde tu herramienta.</p>", null, 410);
  }

  if (row.status === "pending") {
    const pollUrl = `${origin}/oauth/authorize/poll?request=${encodeURIComponent(requestId)}&poll=${encodeURIComponent(pollSecret)}`;
    const appLink = `halle://mcp-consent?request=${encodeURIComponent(requestId)}`;
    if (wantsJson(request)) {
      return Response.json({ status: "pending", expiresAt: row.expires_at }, { headers: { "Cache-Control": "no-store" } });
    }
    return htmlPage(
      `Esperando confirmación — ${row.client_name}`,
      `<h1>Confirma en Imba Context</h1>
<p>Esperando tu aprobación para ${escapeHTML(row.client_name)}.</p>
<a class="primary" href="${escapeHTML(appLink)}">Abrir en Imba Context</a>
<a id="continue-link" class="secondary" href="${escapeHTML(pollUrl)}">Continuar después de aprobar</a>`,
      pollUrl
    );
  }

  const previousStatus = row.status;
  const consumed = await env.ACCOUNT_DB.prepare(
    "UPDATE mcp_oauth_requests SET status='consumed' WHERE request_id=? AND poll_digest=? AND status IN ('approved','denied') RETURNING *"
  ).bind(requestId, pollDigest).first();
  if (!consumed) return oauthError("invalid_request", "Authorization request already consumed.", 410);

  if (previousStatus === "denied") {
    const redirectTo = buildRedirectUrl(consumed.redirect_uri, {
      error: "access_denied",
      ...(consumed.state ? { state: consumed.state } : {}),
    });
    if (wantsJson(request)) {
      return Response.json({ status: "denied", redirectTo }, { headers: { "Cache-Control": "no-store" } });
    }
    return Response.redirect(redirectTo, 302);
  }

  const scopes = JSON.parse(consumed.scopes_json || '["context:read"]');
  const code = await issueAuthCode(env.ACCOUNT_DB, {
    grantId: consumed.grant_id,
    userId: consumed.user_id,
    clientId: consumed.client_id,
    redirectUri: consumed.redirect_uri,
    codeChallenge: consumed.code_challenge,
    scopes,
    sessionId: consumed.issued_by_session_id,
    now,
  });
  const redirectTo = buildRedirectUrl(consumed.redirect_uri, {
    code,
    ...(consumed.state ? { state: consumed.state } : {}),
  });
  if (wantsJson(request)) {
    return Response.json({ status: "approved", code, state: consumed.state, redirectTo }, { headers: { "Cache-Control": "no-store" } });
  }
  return Response.redirect(redirectTo, 302);
}

async function handleAuthorizePost(request, env) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  if (!env.ACCOUNT_DB || rosterUnconfigured(env)) return fail("service_unavailable", 503);
  const session = await authenticate(request, env);
  if (!session) return oauthError("access_denied", "Authentication required.", 401);

  const parsed = await parseFormOrJson(request, 8192);
  if (parsed.error) return oauthError(parsed.error, "Invalid request body.", parsed.status);
  const body = parsed.data;
  const now = Date.now();

  if (body.requestId) {
    const res = await decideConsentRequest(env.ACCOUNT_DB, session, body.requestId, body.decision, now);
    if (!res.ok) return oauthError(res.error, res.error, res.status);
    return Response.json({ ok: true, status: res.decision }, { headers: { "Cache-Control": "no-store" } });
  }

  const client = await resolveClient(env.ACCOUNT_DB, body.client_id);
  if (!client) return oauthError("invalid_client", "Unknown client_id.");
  const redirectUri = body.redirect_uri;
  if (!redirectUri || !isAllowedRedirectUri(redirectUri) || !redirectMatches(redirectUri, client.redirectUris)) {
    return oauthError("invalid_redirect_uri", "redirect_uri is not registered for this client.");
  }
  const state = normalizeState(body.state);
  if (state === undefined) return oauthError("invalid_request", "Invalid state.");
  const scopes = parseScopes(body.scope, env);
  if (!scopes) return oauthError("invalid_scope", "Invalid scope.");
  const origin = oauthOrigin(env, request);
  if (origin && !isValidResourceParam(body.resource, origin)) {
    return oauthError("invalid_target", "Requested resource is not valid for this server.");
  }
  if (body.code_challenge_method !== "S256" || !CODE_CHALLENGE_RE.test(String(body.code_challenge ?? ""))) {
    return oauthError("invalid_request", "PKCE S256 is required.");
  }
  if (body.decision === "deny") {
    const redirectTo = buildRedirectUrl(redirectUri, { error: "access_denied", ...(state ? { state } : {}) });
    return wantsJson(request)
      ? Response.json({ error: "access_denied", redirectTo }, { headers: { "Cache-Control": "no-store" } })
      : Response.redirect(redirectTo, 302);
  }

  const grantId = await findOrCreateGrant(env.ACCOUNT_DB, {
    userId: session.userId,
    client,
    scopes,
    sessionId: session.sessionId,
    now,
  });
  const code = await issueAuthCode(env.ACCOUNT_DB, {
    grantId,
    userId: session.userId,
    clientId: client.clientId,
    redirectUri,
    codeChallenge: body.code_challenge,
    scopes,
    sessionId: session.sessionId,
    now,
  });
  const redirectTo = buildRedirectUrl(redirectUri, { code, ...(state ? { state } : {}) });
  return wantsJson(request)
    ? Response.json({ code, state, redirectTo, grantId }, { headers: { "Cache-Control": "no-store" } })
    : Response.redirect(redirectTo, 302);
}

async function handleToken(request, env) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  if (request.method !== "POST") return fail("method_not_allowed", 405);
  if (!env.ACCOUNT_DB || rosterUnconfigured(env)) return oauthError("temporarily_unavailable", "Service unavailable.", 503);

  const parsed = await parseFormOrJson(request, 16_384);
  if (parsed.error) return oauthError("invalid_request", "Invalid token request.", parsed.status);
  const body = parsed.data;
  const grantType = String(body.grant_type ?? "");
  if ((request.headers.get("authorization") || "").toLowerCase().startsWith("basic ")) {
    return oauthError("invalid_client", "Public PKCE clients must authenticate with token_endpoint_auth_method=none.", 401);
  }
  const clientId = String(body.client_id ?? "").trim();
  if (!clientId) return oauthError("invalid_request", "client_id is required.");
  const origin = oauthOrigin(env, request);
  if (origin && !isValidResourceParam(body.resource, origin)) {
    return oauthError("invalid_target", "Requested resource is not valid for this server.");
  }
  const now = Date.now();
  const db = env.ACCOUNT_DB;

  if (grantType === "authorization_code") {
    const code = String(body.code ?? "");
    const verifier = String(body.code_verifier ?? "");
    const redirectUri = String(body.redirect_uri ?? "");
    if (!code || !verifier || !redirectUri) {
      return oauthError("invalid_request", "code, code_verifier, and redirect_uri are required.");
    }
    if (!CODE_VERIFIER_RE.test(verifier)) {
      return oauthError("invalid_grant", "Malformed code_verifier.");
    }

    const codeDigest = await sha256Base64Url(code);
    const existing = await db.prepare("SELECT * FROM mcp_oauth_codes WHERE code_digest=?").bind(codeDigest).first();
    if (!existing) return oauthError("invalid_grant", "Invalid authorization code.");
    if (existing.consumed_at != null) {
      // RFC 6819 / OAuth 2.1: authorization code replay revokes any tokens minted from it.
      await db.prepare("UPDATE mcp_oauth_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE auth_code_digest=?")
        .bind(now, codeDigest).run();
      return oauthError("invalid_grant", "Authorization code already used.");
    }

    const consumed = await db.prepare(`
      UPDATE mcp_oauth_codes SET consumed_at=?
      WHERE code_digest=? AND consumed_at IS NULL AND expires_at>?
      RETURNING *
    `).bind(now, codeDigest, now).first();
    if (!consumed) return oauthError("invalid_grant", "Authorization code expired or already used.");

    if (consumed.client_id !== clientId || consumed.redirect_uri !== redirectUri) {
      return oauthError("invalid_grant", "client_id or redirect_uri mismatch.");
    }
    const computedChallenge = await sha256Base64Url(verifier);
    if (computedChallenge !== consumed.code_challenge) {
      return oauthError("invalid_grant", "PKCE verification failed.");
    }

    const grant = await db.prepare(
      "SELECT grant_id, user_id, revoked_at FROM mcp_oauth_grants WHERE grant_id=? AND user_id=?"
    ).bind(consumed.grant_id, consumed.user_id).first();
    if (!grant || grant.revoked_at != null) {
      return oauthError("invalid_grant", "Grant was revoked.");
    }
    if (!await userIsRosterEligible(db, env, consumed.user_id)) {
      return oauthError("invalid_grant", "Account not eligible.");
    }

    const accessToken = OAUTH_ACCESS_PREFIX + randomSecret();
    const refreshToken = OAUTH_REFRESH_PREFIX + randomSecret();
    const tokenId = crypto.randomUUID();
    const scopes = JSON.parse(consumed.scopes_json || '["context:read"]');

    await db.prepare(`
      INSERT INTO mcp_oauth_tokens (
        token_id, grant_id, user_id, client_id, scopes_json,
        access_token_digest, refresh_token_digest, auth_code_digest, issued_by_session_id,
        created_at, expires_at, refresh_expires_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).bind(
      tokenId, consumed.grant_id, consumed.user_id, consumed.client_id, consumed.scopes_json,
      await sha256Base64Url(accessToken), await sha256Base64Url(refreshToken), codeDigest,
      consumed.issued_by_session_id ?? null, now, now + ACCESS_TTL_MS, now + REFRESH_TTL_MS
    ).run();

    return Response.json({
      access_token: accessToken,
      token_type: "Bearer",
      expires_in: Math.floor(ACCESS_TTL_MS / 1000),
      refresh_token: refreshToken,
      scope: scopes.join(" "),
    }, { headers: { "Cache-Control": "no-store" } });
  }

  if (grantType === "refresh_token") {
    const refreshToken = String(body.refresh_token ?? "");
    if (!refreshToken.startsWith(OAUTH_REFRESH_PREFIX)) {
      return oauthError("invalid_grant", "Invalid refresh_token.");
    }
    const refreshDigest = await sha256Base64Url(refreshToken);
    const existing = await db.prepare("SELECT * FROM mcp_oauth_tokens WHERE refresh_token_digest=?").bind(refreshDigest).first();
    if (!existing) return oauthError("invalid_grant", "Invalid refresh_token.");
    const grant = await db.prepare(
      "SELECT grant_id, user_id, revoked_at FROM mcp_oauth_grants WHERE grant_id=? AND user_id=?"
    ).bind(existing.grant_id, existing.user_id).first();

    if (existing.revoked_at != null) {
      // RFC 9700 §4.14: refresh token replay revokes the entire grant and all issued tokens.
      await db.batch([
        db.prepare("UPDATE mcp_oauth_grants SET revoked_at=COALESCE(revoked_at,?) WHERE grant_id=?").bind(now, existing.grant_id),
        db.prepare("UPDATE mcp_oauth_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE grant_id=?").bind(now, existing.grant_id),
      ]);
      return oauthError("invalid_grant", "Refresh token revoked or replayed.");
    }
    if (existing.client_id !== clientId || (existing.refresh_expires_at ?? 0) <= now) {
      return oauthError("invalid_grant", "Refresh token expired or client mismatch.");
    }

    if (!grant || grant.revoked_at != null) {
      return oauthError("invalid_grant", "Grant was revoked.");
    }
    if (!await userIsRosterEligible(db, env, existing.user_id)) {
      return oauthError("invalid_grant", "Account not eligible.");
    }

    // Rotate atomically: consume this refresh token once before issuing a single successor pair.
    const rotated = await db.prepare(
      "UPDATE mcp_oauth_tokens SET revoked_at=? WHERE token_id=? AND revoked_at IS NULL RETURNING token_id"
    ).bind(now, existing.token_id).first();
    if (!rotated) {
      await db.batch([
        db.prepare("UPDATE mcp_oauth_grants SET revoked_at=COALESCE(revoked_at,?) WHERE grant_id=?").bind(now, existing.grant_id),
        db.prepare("UPDATE mcp_oauth_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE grant_id=?").bind(now, existing.grant_id),
      ]);
      return oauthError("invalid_grant", "Refresh token already rotated.");
    }

    const nextAccess = OAUTH_ACCESS_PREFIX + randomSecret();
    const nextRefresh = OAUTH_REFRESH_PREFIX + randomSecret();
    const nextTokenId = crypto.randomUUID();
    const scopes = JSON.parse(existing.scopes_json || '["context:read"]');

    await db.prepare(`
      INSERT INTO mcp_oauth_tokens (
        token_id, grant_id, user_id, client_id, scopes_json,
        access_token_digest, refresh_token_digest, auth_code_digest, issued_by_session_id,
        created_at, expires_at, refresh_expires_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).bind(
      nextTokenId, existing.grant_id, existing.user_id, existing.client_id, existing.scopes_json,
      await sha256Base64Url(nextAccess), await sha256Base64Url(nextRefresh), existing.auth_code_digest,
      existing.issued_by_session_id ?? null, now, now + ACCESS_TTL_MS, now + REFRESH_TTL_MS
    ).run();

    return Response.json({
      access_token: nextAccess,
      token_type: "Bearer",
      expires_in: Math.floor(ACCESS_TTL_MS / 1000),
      refresh_token: nextRefresh,
      scope: scopes.join(" "),
    }, { headers: { "Cache-Control": "no-store" } });
  }

  return oauthError("unsupported_grant_type", "Only authorization_code and refresh_token are supported.");
}

async function handleRevoke(request, env) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  if (request.method !== "POST") return fail("method_not_allowed", 405);
  if (!env.ACCOUNT_DB) return fail("service_unavailable", 503);

  const parsed = await parseFormOrJson(request, 8192);
  if (parsed.error) return oauthError("invalid_request", "Invalid revocation request.", parsed.status);
  const token = String(parsed.data?.token ?? "");
  if (token.startsWith(OAUTH_ACCESS_PREFIX) || token.startsWith(OAUTH_REFRESH_PREFIX)) {
    const digest = await sha256Base64Url(token);
    const now = Date.now();
    const row = await env.ACCOUNT_DB.prepare(
      "SELECT grant_id, user_id FROM mcp_oauth_tokens WHERE access_token_digest=? OR refresh_token_digest=?"
    ).bind(digest, digest).first();
    if (row) {
      await env.ACCOUNT_DB.batch([
        env.ACCOUNT_DB.prepare("UPDATE mcp_oauth_grants SET revoked_at=COALESCE(revoked_at,?) WHERE grant_id=? AND user_id=?")
          .bind(now, row.grant_id, row.user_id),
        env.ACCOUNT_DB.prepare("UPDATE mcp_oauth_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE grant_id=? AND user_id=?")
          .bind(now, row.grant_id, row.user_id),
      ]);
    }
  }
  return Response.json({}, { status: 200, headers: { "Cache-Control": "no-store" } });
}

async function decideConsentRequest(db, session, requestId, decision, now = Date.now()) {
  if (!REQUEST_ID_RE.test(String(requestId ?? ""))) {
    return { ok: false, status: 404, error: "consent_not_found" };
  }
  if (!["approve", "deny"].includes(decision)) {
    return { ok: false, status: 400, error: "invalid_decision" };
  }
  const existing = await db.prepare("SELECT * FROM mcp_oauth_requests WHERE request_id=?").bind(requestId).first();
  if (!existing) return { ok: false, status: 404, error: "consent_not_found" };
  if (existing.status !== "pending" || existing.expires_at <= now) {
    return { ok: false, status: 410, error: "consent_expired" };
  }

  const nextStatus = decision === "approve" ? "approved" : "denied";
  if (decision === "deny") {
    const updated = await db.prepare(`
      UPDATE mcp_oauth_requests
      SET status='denied', user_id=?, grant_id=NULL, issued_by_session_id=?, decided_at=?
      WHERE request_id=? AND status='pending' AND expires_at>?
      RETURNING request_id
    `).bind(session.userId, session.sessionId, now, requestId, now).first();
    if (!updated) return { ok: false, status: 410, error: "consent_expired" };
    return { ok: true, decision: "denied", grantId: null };
  }

  let scopes = ["context:read"];
  try { scopes = JSON.parse(existing.scopes_json || '["context:read"]'); } catch { scopes = ["context:read"]; }
  const sortedScopes = [...scopes].sort();
  const activeGrant = await findActiveGrant(db, session.userId, existing.client_id, sortedScopes);
  const grantId = activeGrant ? activeGrant.grant_id : crypto.randomUUID();
  const pendingGuard = "EXISTS (SELECT 1 FROM mcp_oauth_requests WHERE request_id=? AND status='pending' AND expires_at>?)";
  const stmts = activeGrant
    ? [
      ...(session.sessionId
        ? [db.prepare(`UPDATE mcp_oauth_grants SET issued_by_session_id=? WHERE grant_id=? AND user_id=? AND ${pendingGuard}`)
          .bind(session.sessionId, grantId, session.userId, requestId, now)]
        : []),
      db.prepare(`
        UPDATE mcp_oauth_requests
        SET status='approved', user_id=?, grant_id=?, issued_by_session_id=?, decided_at=?
        WHERE request_id=? AND status='pending' AND expires_at>?
        RETURNING request_id
      `).bind(session.userId, grantId, session.sessionId, now, requestId, now),
    ]
    : [
      db.prepare(`
        INSERT INTO mcp_oauth_grants (
          grant_id, user_id, client_id, client_name, kind, scopes_json, issued_by_session_id, created_at
        )
        SELECT ?, ?, ?, ?, ?, ?, ?, ?
        WHERE ${pendingGuard}
      `).bind(
        grantId, session.userId, existing.client_id, existing.client_name, existing.client_kind,
        JSON.stringify(sortedScopes), session.sessionId, now, requestId, now
      ),
      db.prepare(`
        UPDATE mcp_oauth_requests
        SET status='approved', user_id=?, grant_id=?, issued_by_session_id=?, decided_at=?
        WHERE request_id=? AND status='pending' AND expires_at>?
        RETURNING request_id
      `).bind(session.userId, grantId, session.sessionId, now, requestId, now),
    ];

  const batchResults = await db.batch(stmts);
  const updated = batchResults[batchResults.length - 1]?.results?.[0];
  if (!updated) return { ok: false, status: 410, error: "consent_expired" };
  return { ok: true, decision: nextStatus, grantId };
}

export async function mcpConsentRoutes(request, env, session, requestId) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  if (!requestId || !REQUEST_ID_RE.test(requestId)) return fail("consent_not_found", 404);
  const db = env.ACCOUNT_DB;
  const now = Date.now();

  if (request.method === "GET") {
    const row = await db.prepare("SELECT * FROM mcp_oauth_requests WHERE request_id=?").bind(requestId).first();
    if (!row) return fail("consent_not_found", 404);
    if (row.status !== "pending" || row.expires_at <= now) return fail("consent_expired", 410);
    const scopes = JSON.parse(row.scopes_json || '["context:read"]');
    const activeGrant = await findActiveGrant(db, session.userId, row.client_id, scopes);
    return accountJSON({
      requestId: row.request_id,
      clientId: row.client_id,
      clientName: row.client_name,
      kind: row.client_kind,
      scopes,
      redirectHost: redirectDisplayHost(row.redirect_uri),
      expiresAt: row.expires_at,
      alreadyGranted: Boolean(activeGrant),
    });
  }

  if (request.method === "POST") {
    const parsed = await parseFormOrJson(request, 2048);
    if (parsed.error) return fail(parsed.error, parsed.status);
    const res = await decideConsentRequest(db, session, requestId, parsed.data?.decision, now);
    if (!res.ok) return fail(res.error, res.status);
    return new Response(null, { status: 204, headers: { "Cache-Control": "private, no-store" } });
  }

  return fail("method_not_allowed", 405);
}

export async function mcpClientRoutes(request, env, session, target) {
  if (!mcpEnabled(env)) return fail("not_found", 404);
  const db = env.ACCOUNT_DB;
  const now = Date.now();

  if (target === undefined) {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    const { results } = await db.prepare(`
      SELECT grant_id, client_id, client_name, kind, scopes_json, created_at, last_used_at, revoked_at,
        (SELECT MAX(t.last_used_at) FROM mcp_oauth_tokens t
         WHERE t.user_id=g.user_id AND t.grant_id=g.grant_id AND t.client_id=g.client_id
         AND t.revoked_at IS NULL AND t.expires_at>?) AS active_use
      FROM mcp_oauth_grants g
      WHERE user_id=?
      ORDER BY created_at ASC, grant_id ASC
    `).bind(now, session.userId).all();
    return accountJSON({
      clients: results.map(row => ({
        grantId: row.grant_id,
        clientId: row.client_id,
        clientName: row.client_name,
        kind: row.kind,
        scopes: JSON.parse(row.scopes_json || '["context:read"]'),
        createdAt: row.created_at,
        lastUsedAt: row.last_used_at ?? null,
        activeUseAt: row.active_use ?? null,
        revokedAt: row.revoked_at ?? null,
      })),
    });
  }

  if (target === "revoke-all") {
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    await revokeUserMcpOAuth(db, session.userId, { now });
    return new Response(null, { status: 204, headers: { "Cache-Control": "private, no-store" } });
  }

  if (request.method !== "DELETE") return fail("method_not_allowed", 405);
  if (!isAccountId(target)) return fail("not_found", 404);
  const grantId = target.toLowerCase();
  const existing = await db.prepare(
    "SELECT grant_id FROM mcp_oauth_grants WHERE grant_id=? AND user_id=?"
  ).bind(grantId, session.userId).first();
  if (!existing) return fail("not_found", 404);

  await db.batch([
    db.prepare("UPDATE mcp_oauth_grants SET revoked_at=COALESCE(revoked_at,?) WHERE grant_id=? AND user_id=?")
      .bind(now, grantId, session.userId),
    db.prepare("UPDATE mcp_oauth_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE grant_id=? AND user_id=?")
      .bind(now, grantId, session.userId),
  ]);
  return new Response(null, { status: 204, headers: { "Cache-Control": "private, no-store" } });
}

export { revokeUserMcpOAuth };

export async function mcpOAuthPublicRoute(request, env, pathname) {
  if (pathname === "/.well-known/oauth-protected-resource" || pathname === "/.well-known/oauth-protected-resource/mcp") {
    return handleProtectedResourceMetadata(request, env);
  }
  if (pathname === "/.well-known/oauth-authorization-server") {
    return handleAuthorizationServerMetadata(request, env);
  }
  if (pathname === "/oauth/register") return handleRegister(request, env);
  if (pathname === "/oauth/authorize") {
    if (request.method === "GET") return handleAuthorizeGet(request, env);
    if (request.method === "POST") return handleAuthorizePost(request, env);
    return fail("method_not_allowed", 405);
  }
  if (pathname === "/oauth/authorize/poll") return handleAuthorizePoll(request, env);
  if (pathname === "/oauth/token") return handleToken(request, env);
  if (pathname === "/oauth/revoke") return handleRevoke(request, env);
  return null;
}
