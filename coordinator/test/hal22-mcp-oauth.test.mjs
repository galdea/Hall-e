import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const origin = "https://halle.test";
const apiPrefix = origin + "/account/v1";
const b64u = buf => Buffer.from(buf).toString("base64url");
const s256 = verifier => createHash("sha256").update(verifier).digest("base64url");

function oauthFixture(t, extraEnv = {}) {
  const codes = new Map();
  const env = {
    ACCOUNT_DB: openAccountDatabase(),
    ACCOUNT_AUTH_SECRET: "synthetic-fixture-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: origin,
    ACCOUNT_MCP: "on",
    ACCOUNT_SHARED_PROJECTS: "on",
    ACCOUNT_DELETION_ENABLED: "yes",
    ACCOUNT_MAILER: {
      async fetch(_url, options) {
        const { email, code } = JSON.parse(options.body);
        codes.set(email, code);
        return new Response(null, { status: 204 });
      },
    },
    ...extraEnv,
  };
  t.after(() => env.ACCOUNT_DB.close());

  async function rawFetch(pathOrUrl, { method = "GET", token, headers: extraHeaders = {}, body } = {}) {
    const url = pathOrUrl.startsWith("http") ? pathOrUrl : origin + pathOrUrl;
    const headers = new Headers(extraHeaders);
    if (token) headers.set("authorization", `Bearer ${token}`);
    let payload = body;
    if (body !== undefined && typeof body !== "string" && !(body instanceof URLSearchParams) && !(body instanceof Uint8Array)) {
      headers.set("content-type", "application/json");
      payload = JSON.stringify(body);
    } else if (body instanceof URLSearchParams) {
      headers.set("content-type", "application/x-www-form-urlencoded");
      payload = body.toString();
    }
    const res = await accountWorker.fetch(new Request(url, { method, headers, body: payload, redirect: "manual" }));
    const text = await res.text();
    const ct = res.headers.get("content-type") || "";
    return {
      status: res.status,
      headers: res.headers,
      body: text && ct.includes("application/json") ? JSON.parse(text) : text || null,
    };
  }

  // In tests, accountWorker.fetch takes (request, env)
  async function callWorker(pathOrUrl, { method = "GET", token, headers: extraHeaders = {}, body } = {}) {
    const url = pathOrUrl.startsWith("http") ? pathOrUrl : origin + pathOrUrl;
    const headers = new Headers(extraHeaders);
    if (token) headers.set("authorization", `Bearer ${token}`);
    let payload = body;
    if (body !== undefined && typeof body !== "string" && !(body instanceof URLSearchParams) && !(body instanceof Uint8Array)) {
      headers.set("content-type", "application/json");
      payload = JSON.stringify(body);
    } else if (body instanceof URLSearchParams) {
      headers.set("content-type", "application/x-www-form-urlencoded");
      payload = body.toString();
    }
    const res = await accountWorker.fetch(new Request(url, { method, headers, body: payload }), env);
    const text = await res.text();
    const ct = res.headers.get("content-type") || "";
    return {
      status: res.status,
      headers: res.headers,
      body: text && ct.includes("application/json") ? JSON.parse(text) : text || null,
    };
  }

  async function login(email) {
    const start = await callWorker(`${apiPrefix}/auth/email/start`, { method: "POST", body: { email } });
    assert.equal(start.status, 200);
    const verify = await callWorker(`${apiPrefix}/auth/email/verify`, {
      method: "POST",
      body: { challengeId: start.body.challengeId, code: codes.get(email) },
    });
    assert.equal(verify.status, 200);
    return verify.body;
  }

  async function authorizeViaConsent({ sessionToken, clientId, redirectUri, scope = "context:read", state = "st-1", decision = "approve" }) {
    const verifier = b64u(crypto.getRandomValues(new Uint8Array(32)));
    const challenge = s256(verifier);
    const authUrl = `/oauth/authorize?response_type=code&client_id=${encodeURIComponent(clientId)}&redirect_uri=${encodeURIComponent(redirectUri)}&code_challenge=${encodeURIComponent(challenge)}&code_challenge_method=S256&scope=${encodeURIComponent(scope)}&state=${encodeURIComponent(state)}`;
    const authRes = await callWorker(authUrl, { headers: { accept: "application/json" } });
    assert.equal(authRes.status, 200);
    assert.equal(authRes.body.consentUri, `halle://mcp-consent?request=${authRes.body.requestId}`);

    const inspect = await callWorker(`${apiPrefix}/mcp-consents/${authRes.body.requestId}`, { token: sessionToken });
    assert.equal(inspect.status, 200);

    const decide = await callWorker(`${apiPrefix}/mcp-consents/${authRes.body.requestId}`, {
      method: "POST",
      token: sessionToken,
      body: { decision },
    });
    assert.equal(decide.status, 204);

    const polled = await callWorker(`${authRes.body.pollUrl}`, { headers: { accept: "application/json" } });
    return { verifier, challenge, authRes: authRes.body, inspect: inspect.body, polled };
  }

  return { env, callWorker, login, authorizeViaConsent, rawFetch };
}

test("HAL-22: well-known metadata, 401 WWW-Authenticate, and PKCE S256 enforcement", async t => {
  const { env, callWorker, login } = oauthFixture(t);

  const prm = await callWorker("/.well-known/oauth-protected-resource/mcp");
  assert.equal(prm.status, 200);
  assert.equal(prm.body.resource, `${origin}/mcp`);
  assert.deepEqual(prm.body.authorization_servers, [origin]);
  assert.deepEqual(prm.body.scopes_supported, ["context:read"]);
  assert.deepEqual(prm.body.bearer_methods_supported, ["header"]);

  const prmBare = await callWorker("/.well-known/oauth-protected-resource");
  assert.equal(prmBare.status, 200);
  assert.equal(prmBare.body.resource, `${origin}/mcp`);

  const asMeta = await callWorker("/.well-known/oauth-authorization-server");
  assert.equal(asMeta.status, 200);
  assert.equal(asMeta.body.issuer, origin);
  assert.equal(asMeta.body.authorization_endpoint, `${origin}/oauth/authorize`);
  assert.equal(asMeta.body.token_endpoint, `${origin}/oauth/token`);
  assert.equal(asMeta.body.registration_endpoint, `${origin}/oauth/register`);
  assert.equal(asMeta.body.revocation_endpoint, `${origin}/oauth/revoke`);
  assert.deepEqual(asMeta.body.code_challenge_methods_supported, ["S256"]);

  const unauthMcp = await callWorker("/mcp", {
    method: "POST",
    body: { jsonrpc: "2.0", id: 1, method: "ping" },
  });
  assert.equal(unauthMcp.status, 401);
  const wwwAuth = unauthMcp.headers.get("www-authenticate") || "";
  assert.match(wwwAuth, /resource_metadata="https:\/\/halle\.test\/\.well-known\/oauth-protected-resource\/mcp"/);
  assert.match(wwwAuth, /scope="context:read"/);

  // Session features include mcpOAuth: true when ACCOUNT_MCP === "on".
  const user = await login("alex@example.test");
  const session = await callWorker(`${apiPrefix}/auth/session`, { token: user.token });
  assert.equal(session.body.features.mcp, true);
  assert.equal(session.body.features.mcpOAuth, true);

  // Reject PKCE plain and missing code_challenge.
  const plainRes = await callWorker(
    `/oauth/authorize?response_type=code&client_id=codex&redirect_uri=${encodeURIComponent("http://127.0.0.1:41234/callback")}&code_challenge=plain-verifier-value&code_challenge_method=plain`
  );
  assert.equal(plainRes.status, 400);
  assert.equal(plainRes.body.error, "invalid_request");

  // Reject unregistered redirect_uri.
  const badRedirect = await callWorker(
    `/oauth/authorize?response_type=code&client_id=codex&redirect_uri=${encodeURIComponent("https://evil.example/steal")}&code_challenge=${"a".repeat(43)}&code_challenge_method=S256`
  );
  assert.equal(badRedirect.status, 400);
  assert.equal(badRedirect.body.error, "invalid_redirect_uri");

  // Disabled ACCOUNT_MCP hides all OAuth endpoints cleanly.
  env.ACCOUNT_MCP = "off";
  assert.equal((await callWorker("/.well-known/oauth-protected-resource/mcp")).status, 404);
  assert.equal((await callWorker("/.well-known/oauth-authorization-server")).status, 404);
});

test("HAL-22: 1-step consent for Codex, Claude, Antigravity + DCR, refresh rotation, individual revocation, and reuse", async t => {
  const { callWorker, login, authorizeViaConsent } = oauthFixture(t);
  const user = await login("alex@example.test");

  // Create a meeting so /mcp calls return real user data.
  const meetingId = randomUUID();
  await callWorker(`${apiPrefix}/meetings/${meetingId}`, {
    method: "PUT",
    token: user.token,
    body: {
      title: "OAuth Pilot Meeting",
      startAt: "2026-12-10T10:00:00.000Z",
      endAt: "2026-12-10T11:00:00.000Z",
      baseRevision: 0,
      mutationId: randomUUID(),
    },
  });

  // Authorize Codex, Claude, and Antigravity (loopback ephemeral ports).
  const codexFlow = await authorizeViaConsent({
    sessionToken: user.token,
    clientId: "codex",
    redirectUri: "http://127.0.0.1:51001/callback",
    state: "st-codex",
  });
  assert.equal(codexFlow.inspect.kind, "codex");
  assert.equal(codexFlow.inspect.alreadyGranted, false);
  assert.equal(codexFlow.polled.status, 200);
  assert.equal(codexFlow.polled.body.status, "approved");

  // Wrong code_verifier is rejected (and burns the single-use code against brute-force).
  const badVerifierFlow = await authorizeViaConsent({
    sessionToken: user.token,
    clientId: "codex",
    redirectUri: "http://127.0.0.1:51000/callback",
    state: "st-bad",
  });
  const wrongVerifier = await callWorker("/oauth/token", {
    method: "POST",
    body: new URLSearchParams({
      grant_type: "authorization_code",
      code: badVerifierFlow.polled.body.code,
      code_verifier: "wrong-verifier-0123456789012345678901234567890123456",
      client_id: "codex",
      redirect_uri: "http://127.0.0.1:51000/callback",
    }),
  });
  assert.equal(wrongVerifier.status, 400);
  assert.equal(wrongVerifier.body.error, "invalid_grant");

  // Correct verifier succeeds.
  const codexTokens = await callWorker("/oauth/token", {
    method: "POST",
    body: new URLSearchParams({
      grant_type: "authorization_code",
      code: codexFlow.polled.body.code,
      code_verifier: codexFlow.verifier,
      client_id: "codex",
      redirect_uri: "http://127.0.0.1:51001/callback",
    }),
  });
  assert.equal(codexTokens.status, 200);
  assert.match(codexTokens.body.access_token, /^halle_oauth_[\w-]{43}$/);
  assert.match(codexTokens.body.refresh_token, /^halle_rt_[\w-]{43}$/);

  // Replaying the same authorization code fails AND revokes the token minted from it.
  const replayCode = await callWorker("/oauth/token", {
    method: "POST",
    body: new URLSearchParams({
      grant_type: "authorization_code",
      code: codexFlow.polled.body.code,
      code_verifier: codexFlow.verifier,
      client_id: "codex",
      redirect_uri: "http://127.0.0.1:51001/callback",
    }),
  });
  assert.equal(replayCode.status, 400);
  assert.equal((await callWorker("/mcp", {
    method: "POST",
    token: codexTokens.body.access_token,
    body: { jsonrpc: "2.0", id: 1, method: "ping" },
  })).status, 401);

  // Re-authorize Codex cleanly + authorize Claude & Antigravity.
  const codex2 = await authorizeViaConsent({
    sessionToken: user.token,
    clientId: "codex",
    redirectUri: "http://127.0.0.1:51002/callback",
  });
  assert.equal(codex2.inspect.alreadyGranted, true);
  const codex2Tok = (await callWorker("/oauth/token", {
    method: "POST",
    body: {
      grant_type: "authorization_code",
      code: codex2.polled.body.code,
      code_verifier: codex2.verifier,
      client_id: "codex",
      redirect_uri: "http://127.0.0.1:51002/callback",
    },
  })).body;

  const claudeFlow = await authorizeViaConsent({
    sessionToken: user.token,
    clientId: "claude",
    redirectUri: "http://localhost:52001/callback",
  });
  const claudeTok = (await callWorker("/oauth/token", {
    method: "POST",
    body: {
      grant_type: "authorization_code",
      code: claudeFlow.polled.body.code,
      code_verifier: claudeFlow.verifier,
      client_id: "claude",
      redirect_uri: "http://localhost:52001/callback",
    },
  })).body;

  // Dynamic Client Registration for Antigravity custom client.
  const dcr = await callWorker("/oauth/register", {
    method: "POST",
    body: {
      client_name: "Antigravity Desktop",
      redirect_uris: ["http://127.0.0.1/antigravity/cb"],
    },
  });
  assert.equal(dcr.status, 201);
  assert.equal(dcr.body.client_kind, "other");

  const agFlow = await authorizeViaConsent({
    sessionToken: user.token,
    clientId: dcr.body.client_id,
    redirectUri: "http://127.0.0.1:53001/antigravity/cb",
  });
  const agTokRes = await callWorker("/oauth/token", {
    method: "POST",
    body: {
      grant_type: "authorization_code",
      code: agFlow.polled.body.code,
      code_verifier: agFlow.verifier,
      client_id: dcr.body.client_id,
      redirect_uri: "http://127.0.0.1:53001/antigravity/cb",
    },
  });
  assert.equal(agTokRes.status, 200);
  const agTok = agTokRes.body;

  // OAuth tokens work at /mcp and are rejected on /account/v1/*.
  const mcpList = await callWorker("/mcp", {
    method: "POST",
    token: codex2Tok.access_token,
    body: { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "list_meetings", arguments: {} } },
  });
  assert.equal(mcpList.status, 200);
  const meetingsPayload = JSON.parse(mcpList.body.result.content[0].text);
  assert.equal(meetingsPayload.meetings.length, 1);
  assert.equal((await callWorker(`${apiPrefix}/meetings`, { token: codex2Tok.access_token })).status, 401);

  // A rejected call is not a usable connection. A date-bounded calendar
  // query succeeds with only the client's own context:read credential.
  const failed = await callWorker("/mcp", {
    method: "POST", token: agTok.access_token,
    body: { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "unknown" } },
  });
  assert.ok(failed.body.error);
  for (const [since, until, count] of [
    ["2026-12-10", "2026-12-11", 1],
    ["2026-12-10T10:30:00Z", "2026-12-10T11:30:00Z", 1],
    ["2026-12-10T11:00:00Z", "2026-12-12", 0],
  ]) {
    const calendar = await callWorker("/mcp", {
      method: "POST", token: claudeTok.access_token,
      body: { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "list_meetings", arguments: { since, until, calendarOnly: true } } },
    });
    const {meetings} = JSON.parse(calendar.body.result.content[0].text);
    assert.equal(meetings.length, count);
    if (count) assert.deepEqual(Object.keys(meetings[0]).sort(), ["endAt", "startAt", "title"]);
  }

  const tooBroad = await callWorker("/mcp", {
    method: "POST", token: agTok.access_token,
    body: { jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "list_meetings", arguments: { calendarOnly: true } } },
  });
  assert.equal(tooBroad.body.result.isError, true);

  // List grants: Codex, Claude, and Antigravity appear with no secrets leaked.
  const listed = await callWorker(`${apiPrefix}/mcp-clients`, { token: user.token });
  assert.equal(listed.status, 200);
  assert.equal(listed.body.clients.length, 3);
  assert.deepEqual(listed.body.clients.map(c => c.kind).sort(), ["other", "codex", "claude"].sort());
  const codexGrant = listed.body.clients.find(c => c.kind === "codex");
  assert.ok(codexGrant.lastUsedAt > 0);
  assert.equal(codexGrant.activeUseAt, codexGrant.lastUsedAt);
  assert.equal(listed.body.clients.find(c => c.kind === "other").activeUseAt, null);
  assert.equal(JSON.stringify(listed.body).includes("halle_oauth_"), false);

  // Refresh rotation for Claude works, and old access token is revoked.
  const claudeRefreshed = await callWorker("/oauth/token", {
    method: "POST",
    body: new URLSearchParams({
      grant_type: "refresh_token",
      refresh_token: claudeTok.refresh_token,
      client_id: "claude",
    }),
  });
  assert.equal(claudeRefreshed.status, 200);
  assert.notEqual(claudeRefreshed.body.access_token, claudeTok.access_token);
  assert.equal((await callWorker("/mcp", {
    method: "POST",
    token: claudeTok.access_token,
    body: { jsonrpc: "2.0", id: 3, method: "ping" },
  })).status, 401);
  assert.equal((await callWorker("/mcp", {
    method: "POST",
    token: claudeRefreshed.body.access_token,
    body: { jsonrpc: "2.0", id: 4, method: "ping" },
  })).status, 200);

  // Individual revocation: revoke ONLY Codex -> Codex blocked, Claude & Antigravity keep working.
  const delCodex = await callWorker(`${apiPrefix}/mcp-clients/${codexGrant.grantId}`, {
    method: "DELETE",
    token: user.token,
  });
  assert.equal(delCodex.status, 204);
  const afterRevoke = await callWorker(apiPrefix + "/mcp-clients", { token: user.token });
  assert.equal(afterRevoke.body.clients.find(c => c.kind === "codex").activeUseAt, null);
  assert.equal((await callWorker("/mcp", {
    method: "POST",
    token: codex2Tok.access_token,
    body: { jsonrpc: "2.0", id: 5, method: "ping" },
  })).status, 401);
  assert.equal((await callWorker("/oauth/token", {
    method: "POST",
    body: { grant_type: "refresh_token", refresh_token: codex2Tok.refresh_token, client_id: "codex" },
  })).status, 400);

  assert.equal((await callWorker("/mcp", {
    method: "POST",
    token: claudeRefreshed.body.access_token,
    body: { jsonrpc: "2.0", id: 6, method: "ping" },
  })).status, 200);
  assert.equal((await callWorker("/mcp", {
    method: "POST",
    token: agTok.access_token,
    body: { jsonrpc: "2.0", id: 7, method: "ping" },
  })).status, 200);

  // After revoking Codex, a new Codex consent request reports alreadyGranted: false.
  const codexReconsent = await authorizeViaConsent({
    sessionToken: user.token,
    clientId: "codex",
    redirectUri: "http://127.0.0.1:51003/callback",
    decision: "deny",
  });
  assert.equal(codexReconsent.inspect.alreadyGranted, false);
  assert.equal(codexReconsent.polled.body.status, "denied");
});

test("HAL-22: account switch, sign-out isolation, and read-only scope enforcement", async t => {
  const { callWorker, login, authorizeViaConsent } = oauthFixture(t, {
    ACCOUNT_CONTEXT_MCP: "on",
    ACCOUNT_CONTEXT_MCP_WRITE: "on",
  });
  const alice = await login("alice@example.test");
  const bob = await login("bob@example.test");

  // Alice creates a private meeting and authorizes Antigravity with context:read.
  const aliceMeetingId = randomUUID();
  await callWorker(`${apiPrefix}/meetings/${aliceMeetingId}`, {
    method: "PUT",
    token: alice.token,
    body: {
      title: "Alice Confidential",
      startAt: "2026-12-10T12:00:00.000Z",
      endAt: "2026-12-10T13:00:00.000Z",
      baseRevision: 0,
      mutationId: randomUUID(),
    },
  });

  const agFlow = await authorizeViaConsent({
    sessionToken: alice.token,
    clientId: "antigravity",
    redirectUri: "http://127.0.0.1:54001/callback",
    scope: "context:read",
  });
  const aliceTok = (await callWorker("/oauth/token", {
    method: "POST",
    body: {
      grant_type: "authorization_code",
      code: agFlow.polled.body.code,
      code_verifier: agFlow.verifier,
      client_id: "antigravity",
      redirect_uri: "http://127.0.0.1:54001/callback",
    },
  })).body;

  // Read-only OAuth token (context:read) cannot execute context write tools even when server write flag is on.
  const writeAttempt = await callWorker("/mcp", {
    method: "POST",
    token: aliceTok.access_token,
    body: {
      jsonrpc: "2.0",
      id: 10,
      method: "tools/call",
      params: { name: "create_project_task", arguments: { project: "Nope", title: "Should fail" } },
    },
  });
  assert.equal(writeAttempt.body.result.isError, true);
  assert.match(writeAttempt.body.result.content[0].text, /insufficient_scope/);

  // Bob cannot inspect or revoke Alice's grants, and Alice's token never sees Bob's data.
  const aliceClients = (await callWorker(`${apiPrefix}/mcp-clients`, { token: alice.token })).body.clients;
  assert.equal(aliceClients.length, 1);
  assert.equal((await callWorker(`${apiPrefix}/mcp-clients`, { token: bob.token })).body.clients.length, 0);
  assert.equal((await callWorker(`${apiPrefix}/mcp-clients/${aliceClients[0].grantId}`, {
    method: "DELETE",
    token: bob.token,
  })).status, 404);

  // Alice signs out -> her session-issued MCP OAuth credentials are isolated & revoked immediately.
  const logoutRes = await callWorker(`${apiPrefix}/auth/logout`, { method: "POST", token: alice.token });
  assert.equal(logoutRes.status, 204);
  assert.equal((await callWorker("/mcp", {
    method: "POST",
    token: aliceTok.access_token,
    body: { jsonrpc: "2.0", id: 11, method: "ping" },
  })).status, 401);

  // Legacy halle_at_ agent tokens keep working when signed in (backwards compatibility).
  const bobAgent = (await callWorker(`${apiPrefix}/agent-tokens`, {
    method: "POST",
    token: bob.token,
    body: { label: "Legacy Codex" },
  })).body;
  const bobMcp = await callWorker("/mcp", {
    method: "POST",
    token: bobAgent.token,
    body: { jsonrpc: "2.0", id: 12, method: "tools/call", params: { name: "list_meetings", arguments: {} } },
  });
  assert.equal(bobMcp.status, 200);
  assert.deepEqual(JSON.parse(bobMcp.body.result.content[0].text).meetings, []);
});

test("HAL-22: HTML consent page, poll 302 redirect, auto-reuse redirect, and RFC 7009 /oauth/revoke", async t => {
  const { callWorker, login } = oauthFixture(t);
  const user = await login("carla@example.test");
  const verifier = b64u(crypto.getRandomValues(new Uint8Array(32)));
  const challenge = s256(verifier);
  const redirectUri = "http://127.0.0.1:55123/callback";
  const authPath = `/oauth/authorize?response_type=code&client_id=claude&redirect_uri=${encodeURIComponent(redirectUri)}&code_challenge=${encodeURIComponent(challenge)}&code_challenge_method=S256&state=s-html`;

  const htmlRes = await callWorker(authPath, { headers: { accept: "text/html" } });
  assert.equal(htmlRes.status, 200);
  assert.match(htmlRes.body, /halle:\/\/mcp-consent\?request=[A-Za-z0-9_-]{16,128}/);
  assert.match(htmlRes.body, /<a id="continue-link" class="secondary" href="[^"]*\/oauth\/authorize\/poll\?/);
  assert.match(htmlRes.body, /<noscript><meta http-equiv="refresh"/);
  const scriptMatch = /<script>([\s\S]*?)<\/script>/.exec(htmlRes.body);
  assert.ok(scriptMatch, "expected inline polling script");
  const expectedHash = `sha256-${createHash("sha256").update(scriptMatch[1]).digest("base64")}`;
  const csp = htmlRes.headers.get("content-security-policy") || "";
  assert.ok(csp.includes(`script-src '${expectedHash}'`), `unexpected script-src CSP: ${csp}`);
  assert.match(csp, /connect-src 'self'/);
  assert.match(csp, /frame-ancestors 'none'/);
  const reqId = /halle:\/\/mcp-consent\?request=([A-Za-z0-9_-]+)/.exec(htmlRes.body)[1];
  const pollHref = /url=([^"]+)"/.exec(htmlRes.body)[1].replaceAll("&amp;", "&");

  const pendingPollHtml = await callWorker(pollHref, { headers: { accept: "text/html" } });
  assert.equal(pendingPollHtml.status, 200);
  assert.match(pendingPollHtml.body, /<a id="continue-link" class="secondary" href="[^"]*\/oauth\/authorize\/poll\?/);
  assert.match(pendingPollHtml.body, /<script>/);

  assert.equal((await callWorker(`${apiPrefix}/mcp-consents/${reqId}`, {
    method: "POST",
    token: user.token,
    body: { decision: "approve" },
  })).status, 204);

  const pollRedirect = await callWorker(pollHref, { headers: { accept: "text/html" } });
  assert.equal(pollRedirect.status, 302);
  const loc = new URL(pollRedirect.headers.get("location"));
  assert.equal(loc.origin + loc.pathname, redirectUri);
  assert.equal(loc.searchParams.get("state"), "s-html");
  const code = loc.searchParams.get("code");
  assert.ok(code);

  const tokens = await callWorker("/oauth/token", {
    method: "POST",
    body: new URLSearchParams({
      grant_type: "authorization_code",
      code,
      code_verifier: verifier,
      client_id: "claude",
      redirect_uri: redirectUri,
    }),
  });
  assert.equal(tokens.status, 200);

  // Reuse with session bearer auto-approves immediately without creating a prompt.
  const v2 = b64u(crypto.getRandomValues(new Uint8Array(32)));
  const autoRes = await callWorker(
    `/oauth/authorize?response_type=code&client_id=claude&redirect_uri=${encodeURIComponent(redirectUri)}&code_challenge=${encodeURIComponent(s256(v2))}&code_challenge_method=S256&state=s-reuse`,
    { token: user.token, headers: { accept: "application/json" } }
  );
  assert.equal(autoRes.status, 200);
  assert.equal(autoRes.body.autoApproved, true);
  assert.ok(autoRes.body.code);

  // RFC 7009 /oauth/revoke revokes the grant immediately.
  const rev = await callWorker("/oauth/revoke", {
    method: "POST",
    body: new URLSearchParams({ token: tokens.body.access_token }),
  });
  assert.equal(rev.status, 200);
  assert.equal((await callWorker("/mcp", {
    method: "POST",
    token: tokens.body.access_token,
    body: { jsonrpc: "2.0", id: 99, method: "ping" },
  })).status, 401);
});

test("Two registrations with the same display name require independent consent and revocation", async t => {
  const { callWorker, login, authorizeViaConsent } = oauthFixture(t);
  const user = await login("independent@example.test");
  const redirectUri = "https://antigravity.google/oauth-callback";
  for (let i = 0; i < 2; i++) {
    const registration = await callWorker("/oauth/register", {
      method: "POST", body: { client_name: "Google Antigravity", redirect_uris: [redirectUri] },
    });
    assert.equal(registration.status, 201);
    const result = await authorizeViaConsent({
      sessionToken: user.token, clientId: registration.body.client_id, redirectUri,
    });
    assert.equal(result.inspect.alreadyGranted, false);
  }
  const list = async () => (await callWorker(apiPrefix + "/mcp-clients", {token: user.token})).body.clients;
  const clients = await list();
  assert.equal(clients.length, 2);
  assert.notEqual(clients[0].clientId, clients[1].clientId);
  await callWorker(apiPrefix + "/mcp-clients/" + clients[0].grantId, {method: "DELETE", token: user.token});
  assert.deepEqual((await list()).filter(c => !c.revokedAt).map(c => c.clientId), [clients[1].clientId]);
});
