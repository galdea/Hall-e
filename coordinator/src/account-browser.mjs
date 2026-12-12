import { accountAuthReady, accountProofTag, handleAuth, newNumericCode, rosterUnconfigured } from "./account-auth.mjs";
// Native clients open the authorization URL in their system browser and retain the
// independent poll secret. Returning from that browser also requires its one-time code.
const route = "/account/v1/auth/browser/";
const lifetime = 5 * 60 * 1000;
// Entra authorization codes are far longer than Google's; the cap only stops an absurd query.
const maxCode = 8192;
const encode = (bytes) => btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
const secret = () => encode(crypto.getRandomValues(new Uint8Array(32)));
async function hash(value) {
  return encode(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value))));
}

// ADR 0012 revision 3 I1. Endpoints read on 2026-12-04 from the tenant-independent discovery
// document https://login.microsoftonline.com/common/v2.0/.well-known/openid-configuration
// (authorization_endpoint, token_endpoint) and, for Google, unchanged from the existing flow.
const PROVIDERS = {
  google: {
    authorize: "https://accounts.google.com/o/oauth2/v2/auth",
    token: "https://oauth2.googleapis.com/token",
    scope: "openid email",
    id: env => env.ACCOUNT_GOOGLE_CLIENT_ID,
    secret: env => env.ACCOUNT_GOOGLE_CLIENT_SECRET,
  },
  microsoft: {
    authorize: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
    token: "https://login.microsoftonline.com/common/oauth2/v2.0/token",
    // The email-trust rule in account-auth.mjs needs the email claim, which needs this scope.
    scope: "openid email profile",
    id: env => env.ACCOUNT_MICROSOFT_CLIENT_ID,
    secret: env => env.ACCOUNT_MICROSOFT_CLIENT_SECRET,
  },
};
const RETURN_TARGETS = ["mac", "android"];

const headers = {
  "Cache-Control": "no-store",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
  "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
};
function failure(status, error) {
  return Response.json({error}, {status, headers});
}
// One callback URL serves every provider, so the origin alone decides whether the flow can run.
export function browserCallback(env) {
  if (!URL.canParse(env.ACCOUNT_PUBLIC_ORIGIN)) return null;
  const origin = new URL(env.ACCOUNT_PUBLIC_ORIGIN);
  return origin.protocol === "https:" && origin.origin === env.ACCOUNT_PUBLIC_ORIGIN ? origin.origin + route + "callback" : null;
}
function providerCallback(env, provider) {
  const settings = PROVIDERS[provider];
  return settings && settings.id(env) && settings.secret(env) ? browserCallback(env) : null;
}
export const googleBrowserCallback = env => providerCallback(env, "google");
export const microsoftBrowserCallback = env => providerCallback(env, "microsoft");

// Android App Links: the statement file that lets a verified build claim the return URL.
// Shape, uppercase colon-separated fingerprints and the application/json content type follow
// https://developer.android.com/training/app-links/verify-android-applinks ("Declare website
// associations"). Unset package or fingerprint means the association does not exist: 404.
export function assetLinks(env) {
  const bundle = typeof env.ACCOUNT_ANDROID_PACKAGE === "string" ? env.ACCOUNT_ANDROID_PACKAGE.trim() : "";
  const fingerprints = (typeof env.ACCOUNT_ANDROID_CERT_SHA256 === "string" ? env.ACCOUNT_ANDROID_CERT_SHA256 : "")
    .split(",").map(value => value.trim().toUpperCase()).filter(value => /^(?:[0-9A-F]{2}:){31}[0-9A-F]{2}$/.test(value));
  if (!/^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+$/.test(bundle) || !fingerprints.length) return failure(404, "not_found");
  return Response.json([{
    relation: ["delegate_permission/common.handle_all_urls"],
    target: {namespace: "android_app", package_name: bundle, sha256_cert_fingerprints: fingerprints},
  }], {headers: {"X-Content-Type-Options": "nosniff"}});
}

function identityRequest(request, provider, path, data, useBearer) {
  const h = new Headers({"Content-Type":"application/json"});
  if (useBearer && request.headers.has("Authorization")) h.set("Authorization", request.headers.get("Authorization"));
  // Preserve caller address for identity rate limiting.
  if (request.headers.has("CF-Connecting-IP")) h.set("CF-Connecting-IP", request.headers.get("CF-Connecting-IP"));
  return new Request(new URL(`/account/v1/auth/${provider}/` + path, request.url), {
    method:"POST", headers:h, body:JSON.stringify(data),
  });
}
async function readBody(request) {
  if (!request.headers.get("Content-Type")?.toLowerCase().startsWith("application/json")) return null;
  const reader = request.body?.getReader();
  if (!reader) return null;
  const parts = [];
  let size = 0;
  for (;;) {
    const {done, value} = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > 2048) { await reader.cancel(); return null; }
    parts.push(value);
  }
  try {
    const data = JSON.parse(await new Blob(parts).text());
    return data && typeof data === "object" && !Array.isArray(data) ? data : null;
  } catch { return null; }
}

const text = body => new Response(body, {headers:{...headers, "Content-Type":"text/plain; charset=utf-8"}});
const codeMessage = code =>
  `Tu código de confirmación de Imba Context es ${code}.\n\nIntrodúcelo en la app Imba Context del dispositivo donde iniciaste el acceso. No compartas este código con otra persona.`;
const escapeHTML = value => value.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;");

// These two pages are the last thing a person sees before the app takes over, often on a phone,
// so they are laid out rather than dumped. The style is inline and the stylesheet is the only
// thing this CSP adds: no script, no image, no font, no frame, exactly as elsewhere.
const PAGE_POLICY = "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'";
const STYLE = `:root{color-scheme:light dark;--ink:#111;--quiet:#5c5c5c;--accent:#1f6feb;--paper:#fff}
@media (prefers-color-scheme:dark){:root{--ink:#f2f2f2;--quiet:#a8a8a8;--accent:#4c8dff;--paper:#111}}
*{box-sizing:border-box}
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:2rem 1.5rem;
background:var(--paper);color:var(--ink);text-align:center;
font:1rem/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"Helvetica Neue",sans-serif}
main{width:100%;max-width:26rem;padding:clamp(1.1rem,5vw,2.25rem);background:var(--paper);border-radius:1.5rem;box-shadow:0 10px 40px #0001}
body{background:#f2f1ee;color:#30333a;--quiet:#565d69;--accent:#205aab}
.brand{display:flex;justify-content:center;align-items:center;gap:.65rem;margin-bottom:2rem;font-size:1.12rem;font-weight:650}
.brand svg{background:#33353a;border-radius:11px}
@media(prefers-color-scheme:dark){body{background:#292b30;color:#f6f4f0;--paper:#33353a;--quiet:#d4d7de;--accent:#235fad}}
h1{font-size:1.375rem;line-height:1.3;margin:0 0 .5rem;font-weight:650}
p{margin:0 0 1.25rem;color:var(--quiet)}
p.last{margin-bottom:0}
a.back{display:block;padding:.95rem 1.25rem;border-radius:.75rem;background:var(--accent);color:#fff;
text-decoration:none;font-weight:650;font-size:1.0625rem}
strong.code{display:block;margin:.25rem 0 1.25rem;font-weight:650;font-size:clamp(1.45rem,7vw,2.25rem);line-height:1.1;
letter-spacing:.14em;font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}`;
function page(title, body, refresh = null) {
  return new Response(`<!doctype html>
<html lang="es"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">${refresh === null ? "" : `<meta http-equiv="refresh" content="0; url=${refresh}">`}
<title>${title}</title><style>${STYLE}</style></head>
<body><main><div class="brand"><svg class="ic-mark-svg" aria-hidden="true" focusable="false" width="38" height="38" viewBox="0 0 64 64" xmlns="http://www.w3.org/2000/svg"><g fill="none" stroke-linecap="round"><path class="mark-lead" d="M22 54 L22 36 A14 14 0 0 1 36 22 L52 22" stroke="#b5bbc7" stroke-width="3"/><path class="mark-paper" d="M18 54 L18 34 A18 18 0 0 1 36 16 L52 16" stroke="#f6f4f0" stroke-width="3"/><path class="mark-accent" d="M14 54 L14 32 A22 22 0 0 1 36 10 L52 10" stroke="#60a5fa" stroke-width="4"/></g></svg>Imba Context</div>${body}</main></body></html>
`, {headers:{...headers, "Content-Security-Policy": PAGE_POLICY, "Content-Type":"text/html; charset=utf-8"}});
}
// The page that sends the user back to the app. A meta refresh rather than a 302, so the visible
// code stays on screen when the app is not installed or the link is not verified (ADR 0012
// revision 3, "Return target per platform").
function returnPage(target, code) {
  const href = escapeHTML(target);
  return page("Volver a Imba Context",
    `<h1>Continúa en la app</h1>
<p>Si no se abre sola, toca el botón.</p>
<p><a class="back" href="${href}">Volver a Imba Context</a></p>
<p class="last">O introduce este código en la app:</p><strong class="code">${code}</strong>`, href);
}
// The Android App Link target, reached in the browser when no installed build claimed it. There is
// nothing to return to from here, so the code is the whole page.
const fallbackPage = code => page("Tu código de Imba Context",
  `<h1>Tu código de acceso</h1><strong class="code">${code}</strong>
<p class="last">Escríbelo en la app donde iniciaste sesión. No compartas este código.</p>`);

export function createBrowserAuth({identity = handleAuth, fetchImpl = (...args) => globalThis.fetch(...args), clock = Date.now} = {}) {
  async function handle(request, env) {
    const address = new URL(request.url);
    const action = address.pathname.slice(route.length);
    if (!address.pathname.startsWith(route) || !["start","finish","callback","return"].includes(action)) return failure(404, "not_found");
    if (request.method !== (["callback","return"].includes(action) ? "GET" : "POST")) return failure(405, "method_not_allowed");
    // The Android App Link target. Reached only when the app is not installed or not verified, so
    // it reads nothing and decides nothing: it repeats the code the callback already issued.
    if (action === "return") {
      const code = address.searchParams.get("code") ?? "";
      const reference = address.searchParams.get("ref") ?? "";
      if (!/^\d{8}$/.test(code) || !/^[\w-]{16}$/.test(reference)) {
        return page("Enlace no válido", `<h1>Este enlace no es válido</h1>
<p class="last">Vuelve a iniciar el acceso desde la app Imba Context.</p>`);
      }
      return fallbackPage(code);
    }
    const db = env.ACCOUNT_DB;
    const callback = browserCallback(env);
    if (!accountAuthReady(env) || !callback) return failure(503, "google_unavailable");
    // Stop at the entry so an unconfigured roster never reaches a provider or the token exchange.
    if (rosterUnconfigured(env)) return failure(503, "roster_unconfigured");
    const now = clock();
    if (action === "callback") {
      if (address.origin !== new URL(callback).origin) return failure(400, "invalid_callback");
      const query = address.searchParams;
      const state = query.get("state");
      if (!/^[\w-]{43}$/.test(state ?? "") || query.getAll("state").length !== 1) return failure(400, "invalid_callback");
      const denied = query.has("error");
      const code = query.get("code");
      if (!denied && (!code || code.length > maxCode || query.getAll("code").length !== 1)) return failure(400, "invalid_callback");
      const stateHash = await hash(state);
      const confirmationCode = denied ? null : newNumericCode();
      const proof = denied ? null : await accountProofTag(env, `browser-return:${stateHash}:${confirmationCode}`);
      const row = await db.prepare("UPDATE account_browser_attempts SET phase=?, authorization_code=?, confirmation_tag=? WHERE state_hash=? AND phase='waiting' AND expires_at>? RETURNING poll_hash")
        .bind(denied ? "denied" : "ready", denied ? null : code, proof, stateHash, now).first();
      if (!row) return failure(410, "attempt_expired");
      if (denied) return text("Acceso cancelado. Puedes volver a Imba Context.");
      const choice = await db.prepare("SELECT return_to FROM account_browser_attempt_options WHERE state_hash=?").bind(stateHash).first();
      // Older clients asked for no return target and keep the plain typed-code page.
      if (!choice?.return_to) return request.headers.get("Accept")?.includes("text/html")
        ? fallbackPage(confirmationCode) : text(codeMessage(confirmationCode));
      // The client ignores a return whose ref does not match its own pending attempt. The poll
      // hash is already the digest of the poll token, so its first 16 characters are that tag.
      const back = new URLSearchParams({code:confirmationCode, ref:row.poll_hash.slice(0, 16)});
      return returnPage(choice.return_to === "mac"
        ? `halle-auth://return?${back}`
        : `${new URL(callback).origin}${route}return?${back}`, confirmationCode);
    }
    const body = await readBody(request);
    if (!body) return failure(400, "invalid_request");
    const bearer = request.headers.get("Authorization") ?? "";
    const binding = await hash(bearer);
    if (action === "start") {
      if (body.link !== undefined && typeof body.link !== "boolean") return failure(400, "invalid_request");
      if (bearer && !body.link) return failure(400, "explicit_link_required");
      const provider = body.provider === undefined ? "google" : body.provider;
      const returnTo = body.returnTo === undefined || body.returnTo === null ? null : body.returnTo;
      if (typeof provider !== "string" || !Object.hasOwn(PROVIDERS, provider) ||
          (returnTo !== null && !RETURN_TARGETS.includes(returnTo))) return failure(400, "invalid_request");
      const settings = PROVIDERS[provider];
      if (!providerCallback(env, provider)) return failure(503, `${provider}_unavailable`);
      const initiated = await identity(identityRequest(request, provider, "start", {link:body.link === true}, true), env);
      if (!initiated.ok) return initiated;
      const {challengeId, nonce, clientId} = await initiated.json();
      const pollToken = secret();
      const state = secret();
      const verifier = await hash("pkce:" + pollToken);
      const url = new URL(settings.authorize);
      url.search = new URLSearchParams({
        client_id:clientId, nonce, state, scope:settings.scope, response_type:"code",
        redirect_uri:callback, code_challenge_method:"S256", code_challenge:await hash(verifier), prompt:"select_account",
      });
      const stateHash = await hash(state);
      await db.batch([
        db.prepare("DELETE FROM account_browser_attempts WHERE expires_at<=?").bind(now),
        db.prepare("INSERT INTO account_browser_attempts (poll_hash,state_hash,link_bearer_hash,challenge_id,expires_at,phase) VALUES (?,?,?,?,?,'waiting')")
          .bind(await hash(pollToken), stateHash, binding, challengeId, now + lifetime),
        db.prepare("INSERT INTO account_browser_attempt_options (state_hash,provider,return_to) VALUES (?,?,?)")
          .bind(stateHash, provider, returnTo),
      ]);
      return Response.json({url:url.href, pollToken}, {headers});
    }
    if (typeof body.pollToken !== "string" || !/^[\w-]{43}$/.test(body.pollToken)) return failure(400, "invalid_request");
    const key = await hash(body.pollToken);
    const grant = await db.prepare(`SELECT attempt.phase AS phase, attempt.state_hash AS state_hash, choice.provider AS provider
      FROM account_browser_attempts AS attempt
      LEFT JOIN account_browser_attempt_options AS choice ON choice.state_hash = attempt.state_hash
      WHERE attempt.poll_hash=? AND attempt.link_bearer_hash=? AND attempt.expires_at>? AND attempt.failed_confirmations<5`).bind(key, binding, now).first();
    if (!grant) return failure(410, "attempt_expired");
    // An attempt begun before this revision has no companion row; Google is what it asked for.
    const provider = Object.hasOwn(PROVIDERS, grant.provider) ? grant.provider : "google";
    if (grant.phase === "denied") {
      await db.prepare("DELETE FROM account_browser_attempts WHERE poll_hash=? AND phase='denied'").bind(key).run();
      return failure(403, `${provider}_denied`);
    }
    if (grant.phase === "waiting" || body.confirmationCode === undefined) {
      const status = grant.phase === "ready" ? "confirmation_required" : "pending";
      return Response.json({status}, {status:202, headers:{...headers,"Retry-After":"3"}});
    }
    const validFormat = typeof body.confirmationCode === "string" && /^\d{8}$/.test(body.confirmationCode);
    const tag = validFormat ? await accountProofTag(env, `browser-return:${grant.state_hash}:${body.confirmationCode}`) : "invalid";
    const attempt = await db.prepare(`DELETE FROM account_browser_attempts
      WHERE poll_hash=? AND link_bearer_hash=? AND expires_at>? AND phase='ready' AND failed_confirmations<5 AND confirmation_tag=?
      RETURNING challenge_id,authorization_code`).bind(key, binding, clock(), tag).first();
    if (!attempt) {
      const failed = await db.prepare(`UPDATE account_browser_attempts SET failed_confirmations=failed_confirmations+1
        WHERE poll_hash=? AND link_bearer_hash=? AND expires_at>? AND phase='ready' AND failed_confirmations<5 AND confirmation_tag<>?
        RETURNING failed_confirmations`).bind(key, binding, clock(), tag).first();
      if (!failed || failed.failed_confirmations >= 5) return failure(410, "attempt_expired");
      return failure(401, "invalid_confirmation");
    }
    const settings = PROVIDERS[provider];
    if (!providerCallback(env, provider)) return failure(503, `${provider}_unavailable`);
    const exchanged = await fetchImpl(settings.token, {
      method:"POST", redirect:"manual", body:new URLSearchParams({
        grant_type:"authorization_code", code:attempt.authorization_code, client_id:settings.id(env),
        client_secret:settings.secret(env), redirect_uri:callback, code_verifier:await hash("pkce:" + body.pollToken),
        ...(provider === "google" ? {} : {scope:settings.scope}),
      }),
    });
    if (!exchanged.ok) return failure(401, `${provider}_exchange_failed`);
    const {id_token:idToken} = await exchanged.json();
    if (typeof idToken !== "string" || !idToken) return failure(401, `${provider}_exchange_failed`);
    return identity(identityRequest(request, provider, "verify", {challengeId:attempt.challenge_id, idToken}, Boolean(bearer)), env);
  }
  return async (request, env) => {
    try { return await handle(request, env); }
    catch { return failure(503, "browser_auth_unavailable"); }
  };
}
export const handleBrowserAuth = createBrowserAuth();
