import test from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {createAccountAuth} from "../src/account-auth.mjs";
import {createBrowserAuth} from "../src/account-browser.mjs";
import accountWorker from "../src/account-worker.mjs";
import {deleteAccount} from "../src/account-deletion.mjs";
import {openAccountDatabase} from "../test-support/account.mjs";

// ADR 0012 revision 3 I1: the Microsoft account picker, the per-platform return page and the
// Android App Link statement file. The tenant ids and the JWKS URL are the documented ones.
const origin = "https://account.example.test";
const browser = origin + "/account/v1/auth/browser/";
const CONSUMERS = "9188040d-6c67-4c5b-b112-36a304b66dad";
const WORK = "11111111-2222-3333-4444-555555555555";
const OTHER = "99999999-8888-7777-6666-555555555555";
const JWKS = "https://login.microsoftonline.com/common/discovery/v2.0/keys";
const issuerOf = tenant => `https://login.microsoftonline.com/${tenant}/v2.0`;
const algorithm = {name:"RSASSA-PKCS1-v1_5", modulusLength:2048, publicExponent:new Uint8Array([1,0,1]), hash:"SHA-256"};
const digest = value => createHash("sha256").update(value).digest("base64url");

async function signer(kid, issuer) {
  const pair = await crypto.subtle.generateKey(algorithm, false, ["sign","verify"]);
  const exported = await crypto.subtle.exportKey("jwk", pair.publicKey);
  // Microsoft publishes x5c, x5t and issuer beside the RSA material; importKey must see none of it.
  const jwk = {kty:exported.kty, n:exported.n, e:exported.e, kid, alg:"RS256", use:"sig",
    x5c:["synthetic-certificate"], x5t:"synthetic-thumbprint", ...(issuer === null ? {} : {issuer})};
  const sign = async claims => {
    const part = value => Buffer.from(JSON.stringify(value)).toString("base64url");
    const signed = `${part({alg:"RS256", kid, typ:"JWT"})}.${part(claims)}`;
    const signature = await crypto.subtle.sign(algorithm, pair.privateKey, new TextEncoder().encode(signed));
    return `${signed}.${Buffer.from(signature).toString("base64url")}`;
  };
  return {jwk, sign};
}

function settings(db, extra = {}) {
  return {ACCOUNT_DB:db, ACCOUNT_AUTH_SECRET:"synthetic-proof-key-generated-for-this-fixture",
    ACCOUNT_MICROSOFT_CLIENT_ID:"synthetic-microsoft-client", ACCOUNT_MICROSOFT_CLIENT_SECRET:"synthetic-microsoft-secret",
    ACCOUNT_PUBLIC_ORIGIN:origin, ...extra};
}

test("Microsoft browser sign-in verifies the tenant key and returns the Mac app its code", async t => {
  const db = openAccountDatabase();
  t.after(() => db.close());
  const env = settings(db, {ACCOUNT_ALLOWED_EMAILS:"owner@example.test"});
  const key = await signer("microsoft-key", issuerOf("{tenantid}"));
  const fetches = [];
  const identity = createAccountAuth({fetchImpl: async url => {
    fetches.push(url);
    return Response.json({keys:[key.jwk]});
  }});
  let nonce;
  const exchanges = [];
  const handle = createBrowserAuth({identity, async fetchImpl(url, options) {
    exchanges.push({url, form:Object.fromEntries(options.body)});
    const seconds = Math.floor(Date.now() / 1000);
    return Response.json({id_token: await key.sign({iss:issuerOf(CONSUMERS), tid:CONSUMERS,
      aud:env.ACCOUNT_MICROSOFT_CLIENT_ID, nonce, sub:"microsoft-subject", email:"Owner@Example.test",
      exp:seconds + 300, iat:seconds})});
  }});
  const post = (action, body) => handle(new Request(browser + action, {
    method:"POST", headers:{"Content-Type":"application/json"}, body:JSON.stringify(body),
  }), env);

  const {url, pollToken} = await (await post("start", {provider:"microsoft", returnTo:"mac"})).json();
  const auth = new URL(url);
  assert.equal(auth.origin + auth.pathname, "https://login.microsoftonline.com/common/oauth2/v2.0/authorize");
  assert.equal(auth.searchParams.get("scope"), "openid email profile");
  assert.equal(auth.searchParams.get("prompt"), "select_account");
  assert.equal(auth.searchParams.get("code_challenge_method"), "S256");
  assert.equal(auth.searchParams.get("redirect_uri"), browser + "callback");
  assert.equal(auth.searchParams.get("client_id"), env.ACCOUNT_MICROSOFT_CLIENT_ID);
  nonce = auth.searchParams.get("nonce");
  const stored = await db.prepare("SELECT provider, return_to FROM account_browser_attempt_options").first();
  assert.deepEqual({...stored}, {provider:"microsoft", return_to:"mac"});

  const returned = await handle(new Request(browser + "callback?" + new URLSearchParams({
    state:auth.searchParams.get("state"), code:"synthetic-microsoft-code"})), env);
  assert.equal(returned.status, 200);
  assert.equal(returned.headers.get("content-type"), "text/html; charset=utf-8");
  assert.equal(returned.headers.get("cache-control"), "no-store");
  const page = await returned.text();
  const confirmationCode = page.match(/\b\d{8}\b/)[0];
  // ref is the first 16 characters of base64url(SHA-256(pollToken)) and never the token itself.
  const reference = digest(pollToken).slice(0, 16);
  assert.ok(page.includes(`halle-auth://return?code=${confirmationCode}&amp;ref=${reference}`), page);
  assert.ok(page.includes(">Volver a Imba-Context</a>"), page);
  assert.ok(page.includes(`<meta http-equiv="refresh" content="0; url=halle-auth://return?`), page);
  assert.equal(page.includes(pollToken), false);

  const finished = await post("finish", {pollToken, confirmationCode});
  assert.equal(finished.status, 200);
  assert.equal((await finished.json()).email, "owner@example.test");
  assert.equal(exchanges.length, 1);
  assert.equal(exchanges[0].url, "https://login.microsoftonline.com/common/oauth2/v2.0/token");
  assert.equal(exchanges[0].form.client_secret, env.ACCOUNT_MICROSOFT_CLIENT_SECRET);
  assert.equal(exchanges[0].form.scope, "openid email profile");
  assert.equal(digest(exchanges[0].form.code_verifier), auth.searchParams.get("code_challenge"));
  assert.deepEqual(fetches, [JWKS]);
  assert.deepEqual({...await db.prepare("SELECT provider, subject FROM account_identities").first()},
    {provider:"microsoft", subject:"microsoft-subject"});
  // The companion row is retired with its attempt, by the trigger rather than by each caller.
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_browser_attempt_options").first("n"), 0);
});

test("Android returns through the App Link, whose statement file is served only when configured", async t => {
  const db = openAccountDatabase();
  t.after(() => db.close());
  const env = settings(db, {ACCOUNT_ALLOWED_EMAILS:"owner@example.test"});
  const handle = createBrowserAuth({
    identity: async request => Response.json(request.url.endsWith("/start")
      ? {challengeId:"synthetic-challenge", nonce:"synthetic-nonce", clientId:env.ACCOUNT_MICROSOFT_CLIENT_ID}
      : {userId:"synthetic-user", token:"synthetic-session", expiresAt:789}),
    fetchImpl: async () => { assert.fail("no exchange in this test"); },
  });
  const begin = async body => {
    const {url, pollToken} = await (await handle(new Request(browser + "start", {
      method:"POST", headers:{"Content-Type":"application/json"}, body:JSON.stringify(body)}), env)).json();
    const auth = new URL(url);
    const returned = await handle(new Request(browser + "callback?" + new URLSearchParams({
      state:auth.searchParams.get("state"), code:"synthetic-code"})), env);
    return {pollToken, response:returned, body:await returned.text()};
  };

  const android = await begin({provider:"microsoft", returnTo:"android"});
  const code = android.body.match(/\b\d{8}\b/)[0];
  const reference = digest(android.pollToken).slice(0, 16);
  const link = `${origin}/account/v1/auth/browser/return?code=${code}&amp;ref=${reference}`;
  assert.ok(android.body.includes(`<a class="back" href="${link}">`), android.body);
  // Only these pages add a stylesheet to the policy; nothing else is allowed, here or elsewhere.
  assert.equal(android.response.headers.get("content-security-policy"),
    "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'");
  assert.equal(/<script/i.test(android.body), false);

  // The App Link target itself: reached only when the app is absent or unverified. No database.
  const fallback = await handle(new Request(`${browser}return?code=${code}&ref=${reference}`), {});
  assert.equal(fallback.status, 200);
  assert.equal(fallback.headers.get("content-type"), "text/html; charset=utf-8");
  assert.equal(fallback.headers.get("content-security-policy"),
    "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'");
  const shown = await fallback.text();
  assert.ok(shown.includes(`<strong class="code">${code}</strong>`), shown);
  // Nothing to return to from here, so there is no button and no redirect away from the code.
  assert.equal(shown.includes('class="back"'), false);
  assert.equal(shown.includes("http-equiv=\"refresh\""), false);
  const invalid = await handle(new Request(`${browser}return?code=1234&ref=${reference}`), {});
  assert.equal(invalid.status, 200);
  assert.equal((await invalid.text()).includes("no es válido"), true);
  assert.equal((await handle(new Request(`${browser}return`, {method:"POST"}), {})).status, 405);

  // An older client asks for no return target and keeps the plain typed-code page.
  const legacy = await begin({provider:"microsoft"});
  assert.equal(legacy.response.headers.get("content-type"), "text/plain; charset=utf-8");
  assert.ok(/\b\d{8}\b/.test(legacy.body));
  assert.equal(legacy.body.includes("halle-auth://"), false);
  // A target the service does not serve is refused before any attempt row exists.
  for (const body of [{returnTo:"watch"}, {provider:["google"]}, {provider:"apple"}]) {
    const refused = await handle(new Request(browser + "start", {method:"POST",
      headers:{"Content-Type":"application/json"}, body:JSON.stringify(body)}), env);
    assert.equal(refused.status, 400, JSON.stringify(body));
    assert.deepEqual(await refused.json(), {error:"invalid_request"});
  }

  const statement = url => accountWorker.fetch(new Request(origin + url), env);
  assert.equal((await statement("/.well-known/assetlinks.json")).status, 404);
  env.ACCOUNT_ANDROID_PACKAGE = "com.halle.app";
  env.ACCOUNT_ANDROID_CERT_SHA256 = ` ${"ab:".repeat(31)}cd , not-a-fingerprint, ${"11:".repeat(31)}22`;
  const served = await statement("/.well-known/assetlinks.json");
  assert.equal(served.status, 200);
  assert.ok(served.headers.get("content-type").startsWith("application/json"));
  assert.deepEqual(await served.json(), [{relation:["delegate_permission/common.handle_all_urls"],
    target:{namespace:"android_app", package_name:"com.halle.app",
      sha256_cert_fingerprints:[`${"AB:".repeat(31)}CD`, `${"11:".repeat(31)}22`]}}]);
  env.ACCOUNT_ANDROID_CERT_SHA256 = "not-a-fingerprint";
  assert.equal((await statement("/.well-known/assetlinks.json")).status, 404);
});

test("Microsoft id_token verification binds issuer, tenant, audience, nonce, expiry and a verified address", async t => {
  const db = openAccountDatabase();
  t.after(() => db.close());
  const env = settings(db, {ACCOUNT_GOOGLE_CLIENT_ID:"synthetic-google-client", ACCOUNT_GOOGLE_CLIENT_SECRET:"synthetic-google-secret",
    ACCOUNT_ALLOWED_EMAILS:"personal@example.test,work@example.test,tenant@example.test,google@example.test"});
  const common = await signer("microsoft-common", issuerOf("{tenantid}"));
  const scoped = await signer("microsoft-scoped", issuerOf(OTHER));
  const unscoped = await signer("microsoft-unscoped", null);
  const google = await signer("google-key", null);
  const identity = createAccountAuth({fetchImpl: async url => Response.json({
    keys: url === JWKS ? [common.jwk, scoped.jwk, unscoped.jwk] : [google.jwk],
  })});
  const call = (path, body) => identity(new Request(origin + "/account/v1/auth/" + path, {
    method:"POST", headers:{"Content-Type":"application/json"}, body:JSON.stringify(body)}), env);
  const verify = async (key, claims, provider = "microsoft") => {
    const {challengeId, nonce} = await (await call(`${provider}/start`, {})).json();
    const seconds = Math.floor(Date.now() / 1000);
    const idToken = await key.sign({iss:issuerOf(CONSUMERS), tid:CONSUMERS, aud:env.ACCOUNT_MICROSOFT_CLIENT_ID,
      nonce, sub:"microsoft-" + (claims.email ?? "personal@example.test"), email:"personal@example.test",
      exp:seconds + 300, iat:seconds, ...claims});
    const response = await call(`${provider}/verify`, {challengeId, idToken});
    return {status:response.status, body:await response.json()};
  };
  const refusal = (status, error) => ({status, body:{error}});

  // A personal account: Microsoft verified the address, so no optional claim is needed.
  assert.equal((await verify(common, {})).status, 200);
  // Issuer, tenant, audience, nonce and expiry.
  assert.deepEqual(await verify(common, {iss:issuerOf(WORK)}), refusal(401, "invalid_proof"));
  assert.deepEqual(await verify(common, {tid:"consumers"}), refusal(401, "invalid_proof"));
  assert.deepEqual(await verify(common, {aud:"another-application"}), refusal(401, "invalid_proof"));
  assert.deepEqual(await verify(common, {nonce:"not-the-challenge"}), refusal(401, "invalid_proof"));
  assert.deepEqual(await verify(common, {exp:Math.floor(Date.now() / 1000) - 1}), refusal(401, "invalid_proof"));
  // A key scoped to one tenant cannot vouch for a token from another, and a key that names no
  // issuer cannot vouch for any tenant.
  assert.deepEqual(await verify(scoped, {}), refusal(401, "invalid_proof"));
  assert.equal((await verify(scoped, {iss:issuerOf(OTHER), tid:OTHER, email:"tenant@example.test", xms_edov:true})).status, 200);
  assert.deepEqual(await verify(unscoped, {}), refusal(401, "invalid_proof"));
  // nOAuth: a work or school tenant must prove the email domain was verified, as a boolean.
  const work = extra => verify(common, {iss:issuerOf(WORK), tid:WORK, email:"work@example.test", ...extra});
  assert.deepEqual(await work({}), refusal(403, "email_unverified"));
  // A registration that returns neither claim is told which one is missing, not "invalid_proof".
  assert.deepEqual(await work({email:undefined}), refusal(403, "email_unverified"));
  assert.deepEqual(await work({xms_edov:"true"}), refusal(403, "email_unverified"));
  assert.deepEqual(await work({xms_edov:false}), refusal(403, "email_unverified"));
  assert.equal((await work({xms_edov:true})).status, 200);
  // Separate caches: a Google sign-in cannot lend its key to Microsoft inside the key lifetime.
  assert.equal((await verify(google, {iss:"https://accounts.google.com", aud:env.ACCOUNT_GOOGLE_CLIENT_ID,
    email:"google@example.test", email_verified:true}, "google")).status, 200);
  assert.deepEqual(await verify(google, {}), refusal(401, "invalid_proof"));
});

test("method discovery reports Microsoft only once its client, secret and callback are configured", async t => {
  const db = openAccountDatabase();
  t.after(() => db.close());
  const env = settings(db, {ACCOUNT_ALLOWED_EMAILS:"owner@example.test"});
  const flags = async () => (await accountWorker.fetch(new Request(origin + "/account/v1/auth/methods"), env)).json();
  assert.deepEqual(await flags(), {google:false, microsoft:true, email:false});
  delete env.ACCOUNT_MICROSOFT_CLIENT_SECRET;
  assert.deepEqual(await flags(), {google:false, microsoft:false, email:false});
  env.ACCOUNT_MICROSOFT_CLIENT_SECRET = "synthetic-microsoft-secret";
  env.ACCOUNT_PUBLIC_ORIGIN = "http://account.example.test";
  assert.deepEqual(await flags(), {google:false, microsoft:false, email:false});
  env.ACCOUNT_PUBLIC_ORIGIN = origin;
  const unconfigured = createBrowserAuth({identity: async () => assert.fail("no identity call")});
  delete env.ACCOUNT_MICROSOFT_CLIENT_ID;
  const refused = await unconfigured(new Request(browser + "start", {method:"POST",
    headers:{"Content-Type":"application/json"}, body:JSON.stringify({provider:"microsoft"})}), env);
  assert.equal(refused.status, 503);
  assert.deepEqual(await refused.json(), {error:"microsoft_unavailable"});
});

test("deleting the account takes the pending attempt and the options the trigger owns", async t => {
  const db = openAccountDatabase();
  t.after(() => db.close());
  const env = settings(db, {ACCOUNT_ALLOWED_EMAILS:"owner@example.test", ACCOUNT_DELETION_ENABLED:"yes"});
  await db.batch([
    db.prepare("INSERT INTO account_users (user_id) VALUES ('owner')"),
    db.prepare("INSERT INTO account_sessions VALUES ('session','digest','owner',?)").bind(Date.now() + 1000),
    db.prepare(`INSERT INTO account_auth_challenges (challenge_id, provider, link_session, proof, expires_at)
      VALUES ('challenge','microsoft','session','proof',?)`).bind(Date.now() + 1000),
    db.prepare(`INSERT INTO account_browser_attempts (poll_hash,state_hash,link_bearer_hash,challenge_id,expires_at,phase)
      VALUES ('poll','state','bearer','challenge',?,'waiting')`).bind(Date.now() + 1000),
    db.prepare("INSERT INTO account_browser_attempt_options VALUES ('state','microsoft','android')"),
  ]);
  const removed = await deleteAccount(new Request("https://account.example.test/account/v1/account/delete",
    {method:"POST", body:JSON.stringify({confirmation:"DELETE"})}), env, "owner");
  assert.equal(removed.status, 202);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_browser_attempts").first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_browser_attempt_options").first("n"), 0);
});
