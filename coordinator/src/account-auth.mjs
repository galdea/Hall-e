import { availableRecordingProviders } from './account-recording.mjs';
import { directCloudTranscriptionEnabled, mcpEnabled, meetingPhotosEnabled, shareLinksEnabled, sharedProjectsEnabled } from './account-features.mjs';

// The account API is independent from calendar OAuth and the pairing coordinator.
const PREFIX = '/account/v1/auth/';
const TEN_MINUTES = 10 * 60 * 1000;
const SESSION_LIFETIME = 30 * 24 * 60 * 60 * 1000;
const SESSION_RENEWAL_WINDOW = 15 * 24 * 60 * 60 * 1000;
const GOOGLE_JWKS = 'https://www.googleapis.com/oauth2/v3/certs';
// ADR 0012 revision 3 I1. Read on 2026-12-04 from
// https://learn.microsoft.com/en-us/entra/identity-platform/access-tokens: the tenant-independent
// key set lives at the "common" endpoint, each key carries the issuer it may sign for (a template
// whose {tenantid} is the token's own tid, or one exact tenant), and the issuer of a v2.0 token is
// https://login.microsoftonline.com/{tid}/v2.0. The personal-account ("consumers") tenant has the
// fixed id below; Microsoft verifies the address on those accounts.
const MICROSOFT_JWKS = 'https://login.microsoftonline.com/common/discovery/v2.0/keys';
const MICROSOFT_ISSUER = tenant => `https://login.microsoftonline.com/${tenant}/v2.0`;
const MICROSOFT_CONSUMERS = '9188040d-6c67-4c5b-b112-36a304b66dad';
const GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const OAUTH_PROVIDERS = {
  google: { jwks: GOOGLE_JWKS, clientId: env => env.ACCOUNT_GOOGLE_CLIENT_ID },
  microsoft: { jwks: MICROSOFT_JWKS, clientId: env => env.ACCOUNT_MICROSOFT_CLIENT_ID },
};
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const json = (value, status = 200) => Response.json(value, { status, headers: { 'Cache-Control': 'no-store' } });
const base64url = bytes => btoa(String.fromCharCode(...bytes)).replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '');
const randomToken = () => base64url(crypto.getRandomValues(new Uint8Array(32)));
const digest = async value => base64url(new Uint8Array(await crypto.subtle.digest('SHA-256', encoder.encode(value))));
const statement = (db, sql, ...values) => db.prepare(sql).bind(...values);

class AuthError extends Error {
  constructor(status, code) { super(code); this.status = status; }
}
function reject(status, code) { throw new AuthError(status, code); }
export function normalizedEmail(value) {
  if (typeof value !== 'string') reject(400, 'invalid_email');
  const email = value.trim().toLowerCase();
  const parts = email.split('@');
  if (email.length > 254 || parts.length !== 2 || parts[0].length > 64 ||
      !/^[a-z0-9.!#$%&'*+/=?^_`{|}~-]+$/.test(parts[0]) || /(^\.|\.$|\.\.)/.test(parts[0]) ||
      !/^[a-z0-9-]+(?:\.[a-z0-9-]+)+$/.test(parts[1])) reject(400, 'invalid_email');
  return email;
}
// ADR 0010 gives every admission precondition one polarity: closed unless a configuration
// opens it. Only local, test and staging environments set the flag; production never does.
// It substitutes for an omitted setting only; a configured roster or provider list stays
// enforced with the flag on, and the rate limits and the mail requirement are never loosened.
const relaxedLimits = env => env.ACCOUNT_RELAXED_LIMITS === 'yes';
// ACCOUNT_ALLOWED_EMAILS is the roster; ACCOUNT_STAGING_TESTER_EMAILS is its legacy alias.
const rosterValue = env =>
  env.ACCOUNT_ALLOWED_EMAILS !== undefined ? env.ACCOUNT_ALLOWED_EMAILS : env.ACCOUNT_STAGING_TESTER_EMAILS;
// An operator can explicitly open verified sign-up for a public release. A configured roster
// always takes precedence. This switch does not change proof, mail, rate or processor limits.
const publicEnrollment = env => env.ACCOUNT_ENROLLMENT === 'verified-public' && rosterValue(env) === undefined;
export function rosterUnconfigured(env) {
  return typeof rosterValue(env) !== 'string' && !relaxedLimits(env) && !publicEnrollment(env);
}
// A configured empty or unparsable roster admits nobody.
export function allowedEmailsList(env) {
  const value = rosterValue(env);
  if (value === undefined) return null;
  return typeof value === 'string' ? value.split(',').map(email => email.trim().toLowerCase()).filter(Boolean) : [];
}
const allowedEmails = allowedEmailsList;
// Spent rate-limit buckets are swept when a sign-in starts, but a service nobody signs in to for
// a while keeps them. The scheduled job clears a bounded slice so the table cannot only grow.
export async function purgeAuthLimits(db) {
  if (!db) return;
  await db.prepare(`DELETE FROM account_auth_limits WHERE rowid IN
    (SELECT rowid FROM account_auth_limits WHERE expires_at<=? ORDER BY expires_at LIMIT 64)`).bind(Date.now()).run();
}

export function accountAuthReady(env) {
  return Boolean(env.ACCOUNT_DB && typeof env.ACCOUNT_AUTH_SECRET === 'string' && env.ACCOUNT_AUTH_SECRET.length >= 32);
}
export function acceptsSignIn(env) {
  return accountAuthReady(env) && !rosterUnconfigured(env) && allowedEmails(env)?.length !== 0;
}
export function emailSignInConfigured(env) {
  if (env.ACCOUNT_CODE_EMAIL) {
    return typeof env.ACCOUNT_CODE_EMAIL.send === 'function' &&
      typeof env.ACCOUNT_MAIL_FROM === 'string' && Boolean(env.ACCOUNT_MAIL_FROM.trim()) &&
      Boolean(allowedEmails(env)?.length);
  }
  return Boolean(typeof env.ACCOUNT_MAILER?.fetch === 'function' || (env.ACCOUNT_RESEND_KEY && env.ACCOUNT_MAIL_FROM));
}
function fromBase64url(value) {
  if (!/^[\w-]+$/.test(value)) throw new Error('invalid encoding');
  return Uint8Array.from(atob(value.replaceAll('-', '+').replaceAll('_', '/')), c => c.charCodeAt(0));
}
async function bodyOf(request) {
  if (!request.body) return {};
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      total += value.length;
      if (total > 16_384) { await reader.cancel(); reject(413, 'body_too_large'); }
      chunks.push(value);
    }
  } finally { reader.releaseLock(); }
  try {
    const bytes = new Uint8Array(total);
    let at = 0;
    for (const chunk of chunks) { bytes.set(chunk, at); at += chunk.length; }
    const result = JSON.parse(decoder.decode(bytes));
    if (result && typeof result === 'object' && !Array.isArray(result)) return result;
  } catch { /* Return a stable client error. */ }
  reject(400, 'invalid_json');
}
export function newNumericCode() {
  // Rejection sampling keeps the eight decimal digits uniformly distributed.
  const n = new Uint32Array(1);
  do { crypto.getRandomValues(n); } while (n[0] >= 4_200_000_000);
  return String(n[0] % 100_000_000).padStart(8, '0');
}
async function hmacKey(env) {
  if (typeof env.ACCOUNT_AUTH_SECRET !== 'string' || env.ACCOUNT_AUTH_SECRET.length < 32) reject(503, 'auth_unavailable');
  return crypto.subtle.importKey('raw', encoder.encode(env.ACCOUNT_AUTH_SECRET), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify']);
}
export async function accountProofTag(env, value) {
  const signature = await crypto.subtle.sign('HMAC', await hmacKey(env), encoder.encode(value));
  return base64url(new Uint8Array(signature));
}
// One counter table for every bucket in the service. The statement carries the window itself, so a
// lapsed bucket restarts at one and a live one is only ever incremented while it is under its cap.
// False means the caller is over it; no caller learns anything else about another caller's bucket.
export async function consumeRateLimit(db, bucket, max, now = Date.now()) {
  const row = await statement(db, `INSERT INTO account_auth_limits (bucket, used, expires_at) VALUES (?, 1, ?)
    ON CONFLICT(bucket) DO UPDATE SET
      used = CASE WHEN expires_at <= ? THEN 1 ELSE used + 1 END,
      expires_at = CASE WHEN expires_at <= ? THEN excluded.expires_at ELSE expires_at END
    WHERE expires_at <= ? OR used < ? RETURNING used`, bucket, now + TEN_MINUTES, now, now, now, max).first();
  return Boolean(row);
}
async function limit(db, bucket, max, now) {
  if (!await consumeRateLimit(db, bucket, max, now)) reject(429, 'rate_limited');
}

async function sessionFor(request, env, now, testers = allowedEmails(env)) {
  const match = /^Bearer ([A-Za-z0-9_-]{43})$/i.exec(request.headers.get('Authorization') || '');
  if (!match || !env.ACCOUNT_DB) return null;
  return liveSession(env,now,testers,'token_digest',await digest(match[1]));
}

export function resumeCalendarSession(id,env) {
  if (rosterUnconfigured(env)) return null;
  return liveSession(env,Date.now(),allowedEmails(env),'session_id',id);
}

function liveSession(env,now,testers,column,value) {
  const eligibility = testers === null ? '' : ` AND EXISTS (
    SELECT 1 FROM json_each(?) AS tester JOIN account_emails AS e ON e.email = tester.value
    WHERE e.user_id = account_sessions.user_id)`;
  return statement(env.ACCOUNT_DB, `SELECT user_id AS userId, session_id AS sessionId, expires_at AS expiresAt
    FROM account_sessions WHERE ${column} = ? AND expires_at > ?${eligibility}`, value, now,
    ...(testers === null ? [] : [JSON.stringify(testers)])).first();
}

// ADR 0012 revision 3, slice S7a. An agent token is a second, narrower bearer: it reaches `/mcp`
// and nothing else, and a session bearer reaches everything else and never `/mcp`. The two can
// never be confused — a session token is exactly 43 characters, so the prefixed form below cannot
// match the session pattern, and this pattern rejects anything without the prefix.
export const AGENT_TOKEN_PREFIX = 'halle_at_';
const AGENT_TOKEN = /^halle_at_[A-Za-z0-9_-]{43}$/;
const OAUTH_ACCESS_TOKEN = /^halle_oauth_[A-Za-z0-9_-]{43}$/;
const AGENT_IDLE = 60_000;
export async function agentTokenFor(request, env, now = Date.now()) {
  const match = /^Bearer (\S{1,200})$/i.exec(request.headers.get('Authorization') || '');
  if (!match || !env.ACCOUNT_DB || rosterUnconfigured(env)) return null;
  const testers = allowedEmails(env);
  if (AGENT_TOKEN.test(match[1])) {
    // The same roster eligibility a session gets: an owner taken off the list loses their tools too.
    const eligibility = testers === null ? '' : ` AND EXISTS (
      SELECT 1 FROM json_each(?) AS tester JOIN account_emails AS e ON e.email = tester.value
      WHERE e.user_id = account_agent_tokens.user_id)`;
    return statement(env.ACCOUNT_DB, `SELECT token_id AS tokenId, user_id AS userId, last_used_at AS lastUsedAt
      FROM account_agent_tokens WHERE token_digest = ? AND revoked_at IS NULL${eligibility}`,
      await digest(match[1]), ...(testers === null ? [] : [JSON.stringify(testers)])).first();
  }
  if (OAUTH_ACCESS_TOKEN.test(match[1])) {
    const eligibility = testers === null ? '' : ` AND EXISTS (
      SELECT 1 FROM json_each(?) AS tester JOIN account_emails AS e ON e.email = tester.value
      WHERE e.user_id = t.user_id)`;
    try {
      const row = await statement(env.ACCOUNT_DB, `SELECT t.token_id AS tokenId, t.grant_id AS grantId, t.user_id AS userId,
          t.scopes_json AS scopesJson, t.last_used_at AS lastUsedAt
        FROM mcp_oauth_tokens t
        JOIN mcp_oauth_grants g ON g.grant_id = t.grant_id AND g.user_id = t.user_id
        WHERE t.access_token_digest = ? AND t.revoked_at IS NULL AND g.revoked_at IS NULL AND t.expires_at > ?${eligibility}`,
        await digest(match[1]), now, ...(testers === null ? [] : [JSON.stringify(testers)])).first();
      if (!row) return null;
      let scopes = ['context:read'];
      try { scopes = JSON.parse(row.scopesJson || '["context:read"]'); } catch {}
      return { tokenId: row.tokenId, grantId: row.grantId, userId: row.userId, lastUsedAt: row.lastUsedAt, scopes, isOAuth: true };
    } catch (error) {
      if (/no such table/i.test(String(error?.message ?? error ?? ''))) return null;
      throw error;
    }
  }
  return null;
}

// "Last used" is a reassurance in the apps, not an audit trail, so one write a minute is enough
// and a busy tool never turns a read-only call into a write.
export async function touchAgentToken(db, token, now = Date.now()) {
  if (token.lastUsedAt != null && now - token.lastUsedAt < AGENT_IDLE) return;
  if (token.isOAuth) {
    await db.batch([
      statement(db, `UPDATE mcp_oauth_tokens SET last_used_at = ?
        WHERE token_id = ? AND (last_used_at IS NULL OR last_used_at <= ?)`,
        now, token.tokenId, now - AGENT_IDLE),
      statement(db, `UPDATE mcp_oauth_grants SET last_used_at = ?
        WHERE grant_id = ? AND (last_used_at IS NULL OR last_used_at <= ?)`,
        now, token.grantId, now - AGENT_IDLE),
    ]);
    return;
  }
  await statement(db, `UPDATE account_agent_tokens SET last_used_at = ?
    WHERE token_id = ? AND (last_used_at IS NULL OR last_used_at <= ?)`,
    now, token.tokenId, now - AGENT_IDLE).run();
}

export async function revokeUserMcpOAuth(db, userId, { sessionId = null, now = Date.now() } = {}) {
  if (!db) return;
  try {
    if (sessionId) {
      await db.batch([
        statement(db, 'UPDATE mcp_oauth_grants SET revoked_at = COALESCE(revoked_at, ?) WHERE user_id = ? AND issued_by_session_id = ? AND revoked_at IS NULL', now, userId, sessionId),
        statement(db, 'UPDATE mcp_oauth_tokens SET revoked_at = COALESCE(revoked_at, ?) WHERE user_id = ? AND issued_by_session_id = ? AND revoked_at IS NULL', now, userId, sessionId),
        statement(db, 'DELETE FROM mcp_oauth_codes WHERE user_id = ? AND issued_by_session_id = ?', userId, sessionId),
      ]);
      return;
    }
    await db.batch([
      statement(db, 'UPDATE mcp_oauth_grants SET revoked_at = COALESCE(revoked_at, ?) WHERE user_id = ? AND revoked_at IS NULL', now, userId),
      statement(db, 'UPDATE mcp_oauth_tokens SET revoked_at = COALESCE(revoked_at, ?) WHERE user_id = ? AND revoked_at IS NULL', now, userId),
      statement(db, 'DELETE FROM mcp_oauth_codes WHERE user_id = ?', userId),
    ]);
  } catch (error) {
    if (!/no such table/i.test(String(error?.message ?? error ?? ''))) throw error;
  }
}

// Sliding expiry: a device that checks in before its seat runs out keeps it, so a client in
// daily use is never locked out on the thirty-first day. The statement carries both invariants
// itself — the row must still be live, and its new end must be later than the one it replaces —
// so a lapsed or concurrently revoked session is never revived and no seat is ever shortened.
async function renewed(db, session, now) {
  if (session.expiresAt - now >= SESSION_RENEWAL_WINDOW) return session.expiresAt;
  const extended = now + SESSION_LIFETIME;
  const row = await statement(db, `UPDATE account_sessions SET expires_at = ?
    WHERE session_id = ? AND expires_at > ? AND expires_at < ? RETURNING expires_at`,
    extended, session.sessionId, now, extended).first('expires_at');
  return row ?? session.expiresAt;
}

// An unconfigured roster admits nobody here either; the worker answers roster_unconfigured.
export function authenticate(request, env) {
  return rosterUnconfigured(env) ? Promise.resolve(null) : sessionFor(request, env, Date.now());
}

async function establishSession(db, provider, subject, email, linkSession, now) {
  // UNIQUE constraints arbitrate concurrent account creation and linking. The
  // losing transaction rolls back in full, then re-reads the canonical owner.
  for (let attempt = 0; attempt < 3; attempt++) {
    const identity = await statement(db, 'SELECT user_id FROM account_identities WHERE provider = ? AND subject = ?', provider, subject).first();
    if (identity && linkSession && identity.user_id !== linkSession.userId) reject(409, 'identity_in_use');
    const userId = identity?.user_id ?? linkSession?.userId ?? crypto.randomUUID();
    const writes = [];
    if (!identity) {
      const owner = await statement(db, 'SELECT user_id FROM account_emails WHERE email = ?', email).first();
      if (owner && owner.user_id !== linkSession?.userId) reject(409, 'link_required');
      if (linkSession) {
        const current = await statement(db, 'SELECT subject FROM account_identities WHERE user_id = ? AND provider = ?', userId, provider).first();
        if (current && current.subject !== subject) reject(409, 'provider_already_linked');
      } else {
        writes.push(statement(db, 'INSERT INTO account_users (user_id) VALUES (?)', userId));
      }
      if (!owner) writes.push(statement(db, 'INSERT INTO account_emails (email, user_id) VALUES (?, ?)', email, userId));
      writes.push(statement(db, 'INSERT INTO account_identities (provider, subject, user_id) VALUES (?, ?, ?)', provider, subject, userId));
    }
    if (identity && provider !== 'email') {
      // An updated verified address can block an accidental second sign-up,
      // but can never silently transfer an email identity between accounts.
      writes.push(statement(db, 'INSERT INTO account_emails (email, user_id) VALUES (?, ?) ON CONFLICT(email) DO NOTHING', email, userId));
    }
    const token = randomToken();
    const sessionId = crypto.randomUUID();
    const expiresAt = now + SESSION_LIFETIME;
    const hash = await digest(token);
    if (linkSession) {
      // NOT NULL guard rolls back all writes if logout won this race.
      writes.push(statement(db, `INSERT INTO account_sessions (session_id, token_digest, user_id, expires_at)
        VALUES (?, ?, (SELECT user_id FROM account_sessions WHERE session_id = ? AND user_id = ? AND expires_at > ?), ?)`,
        sessionId, hash, linkSession.sessionId, userId, now, expiresAt));
      writes.push(statement(db, 'DELETE FROM account_sessions WHERE session_id = ?', linkSession.sessionId));
    } else {
      writes.push(statement(db, 'INSERT INTO account_sessions VALUES (?, ?, ?, ?)', sessionId, hash, userId, expiresAt));
    }
    try { await db.batch(writes); return { userId, token, expiresAt, email }; }
    catch (error) {
      const detail = `${error?.message} ${error?.cause?.message}`;
      if (linkSession && /NOT NULL constraint failed: account_sessions.user_id/i.test(detail)) reject(401, 'unauthorized');
      if (!/UNIQUE constraint failed/i.test(detail) || attempt === 2) throw error;
    }
  }
}

// Network injection is local to the constructor. HTTP callers cannot select a
// key source, a token verifier, a clock, a mail transport or an account id.
export function createAccountAuth({ fetchImpl = (...args) => globalThis.fetch(...args), clock = Date.now } = {}) {
  // One key cache and one issuer rule per provider: a key fetched for one provider can never
  // verify the other's token, so a Google-signed id_token presented as Microsoft finds no key.
  const jwks = { google: { keys: [], until: 0 }, microsoft: { keys: [], until: 0 } };
  async function signedClaims(provider, token, now) {
    let header, payload, signature, signed;
    try {
      const parts = typeof token === 'string' ? token.split('.') : [];
      if (parts.length !== 3) throw new Error();
      header = JSON.parse(decoder.decode(fromBase64url(parts[0])));
      payload = JSON.parse(decoder.decode(fromBase64url(parts[1])));
      signature = fromBase64url(parts[2]);
      signed = encoder.encode(`${parts[0]}.${parts[1]}`);
    } catch { reject(401, 'invalid_proof'); }
    if (header?.alg !== 'RS256' || typeof header?.kid !== 'string' || !payload || typeof payload !== 'object') reject(401, 'invalid_proof');
    const cache = jwks[provider];
    if (now >= cache.until) {
      const response = await fetchImpl(OAUTH_PROVIDERS[provider].jwks, { redirect: 'manual' });
      if (!response.ok) reject(503, `${provider}_unavailable`);
      const data = await response.json();
      if (!Array.isArray(data.keys)) reject(503, `${provider}_unavailable`);
      cache.keys = data.keys.filter(key => key?.kty === 'RSA' && (!key.use || key.use === 'sig') && (!key.alg || key.alg === 'RS256'));
      const ttl = Number(/\bmax-age=(\d+)/i.exec(response.headers.get('cache-control') || '')?.[1] ?? 60);
      cache.until = now + Math.min(ttl, 3600) * 1000;
    }
    const jwk = cache.keys.find(key => key.kid === header.kid);
    if (!jwk) reject(401, 'invalid_proof');
    const algorithm = { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' };
    // Import only the RSA material: Microsoft keys also carry x5c, x5t and issuer.
    const key = await crypto.subtle.importKey('jwk', { kty: jwk.kty, n: jwk.n, e: jwk.e }, algorithm, false, ['verify']);
    if (!await crypto.subtle.verify(algorithm, key, signature, signed)) reject(401, 'invalid_proof');
    return { payload, jwk };
  }
  // Claims every provider must satisfy. Only the issuer and the address rule differ.
  function commonClaims(payload, challenge, clientId, now) {
    const seconds = Math.floor(now / 1000);
    if (payload.aud !== clientId ||
        !Number.isSafeInteger(payload.exp) || payload.exp <= seconds || !Number.isSafeInteger(payload.iat) || payload.iat > seconds + 60 ||
        (payload.nbf !== undefined && (!Number.isSafeInteger(payload.nbf) || payload.nbf > seconds + 60)) ||
        payload.nonce !== challenge.proof || typeof payload.sub !== 'string' || !payload.sub.length || payload.sub.length > 255) reject(401, 'invalid_proof');
  }
  async function googleIdentity(token, challenge, clientId, now) {
    const { payload } = await signedClaims('google', token, now);
    commonClaims(payload, challenge, clientId, now);
    if (!['accounts.google.com', 'https://accounts.google.com'].includes(payload.iss) ||
        (payload.azp !== undefined && payload.azp !== clientId) ||
        payload.email_verified !== true) reject(401, 'invalid_proof');
    return { subject: payload.sub, email: normalizedEmail(payload.email) };
  }
  async function microsoftIdentity(token, challenge, clientId, now) {
    const { payload, jwk } = await signedClaims('microsoft', token, now);
    commonClaims(payload, challenge, clientId, now);
    // The signing key names the tenant it may sign for, so a key scoped to one tenant cannot
    // vouch for a token from another. A key with no issuer at all is not trusted to say.
    const tenant = payload.tid;
    if (typeof tenant !== 'string' || !GUID.test(tenant) || typeof jwk.issuer !== 'string' ||
        payload.iss !== MICROSOFT_ISSUER(tenant) || payload.iss !== jwk.issuer.replace('{tenantid}', tenant)) reject(401, 'invalid_proof');
    // nOAuth: outside the personal-account tenant the email claim is not verified unless the
    // app registration returns the optional xms_edov claim, documented as a boolean at
    // https://learn.microsoft.com/en-us/entra/identity-platform/optional-claims-reference.
    // This service merges and gates accounts by address, so an absent claim is a refusal. The
    // rule runs before the address itself is read: a tenant that returns neither claim is the
    // registration that was never given the optional one, and the client is told exactly that.
    if (tenant.toLowerCase() !== MICROSOFT_CONSUMERS && payload.xms_edov !== true) reject(403, 'email_unverified');
    if (typeof payload.email !== 'string') reject(401, 'invalid_proof');
    return { subject: payload.sub, email: normalizedEmail(payload.email) };
  }
  async function sendCode(env, email, code) {
    const message = { from: env.ACCOUNT_MAIL_FROM, to: [email], subject: 'Tu código para Imba Context',
      text: `Tu código de acceso a Imba Context es ${code}. Caduca en diez minutos. Si no lo solicitaste, puedes ignorar este mensaje.` };
    if (env.ACCOUNT_CODE_EMAIL) {
      if (!emailSignInConfigured(env)) reject(503, 'mail_unavailable');
      try {
        await env.ACCOUNT_CODE_EMAIL.send(message);
      } catch {
        reject(503, 'mail_unavailable');
      }
      return;
    }
    let response;
    if (env.ACCOUNT_MAILER) {
      // Private Worker service binding; suitable for the owner's chosen mail provider.
      response = await env.ACCOUNT_MAILER.fetch('https://mail.internal/email-code', { method: 'POST',
        headers: { 'content-type': 'application/json' }, body: JSON.stringify({ email, code }) });
    } else if (env.ACCOUNT_RESEND_KEY && env.ACCOUNT_MAIL_FROM) {
      response = await fetchImpl('https://api.resend.com/emails', { method: 'POST', redirect: 'manual',
        headers: { 'content-type': 'application/json', authorization: `Bearer ${env.ACCOUNT_RESEND_KEY}` }, body: JSON.stringify(message) });
    } else reject(503, 'mail_unavailable');
    if (!response.ok) reject(503, 'mail_unavailable');
  }
  async function handle(request, env) {
    const route = new URL(request.url).pathname;
    if (!route.startsWith(PREFIX)) return json({ error: 'not_found' }, 404);
    const action = route.slice(PREFIX.length);
    const db = env.ACCOUNT_DB;
    if (!db) reject(503, 'auth_unavailable');
    // Before any limit, challenge row or message: a service without a roster serves nobody.
    if (rosterUnconfigured(env)) reject(503, 'roster_unconfigured');
    const now = clock();
    const testers = allowedEmails(env);
    if (action === 'session' || action === 'logout') {
      if (request.method !== (action === 'session' ? 'GET' : 'POST')) reject(405, 'method_not_allowed');
      // A removed tester can still revoke their own bearer.
      const session = await sessionFor(request, env, now, action === 'logout' ? null : testers);
      if (!session) reject(401, 'unauthorized');
      // Clients offer account deletion only when the operator enabled it on this service.
      if (action === 'session') return json({ userId: session.userId, expiresAt: await renewed(db, session, now),
        features: { accountDeletion: env.ACCOUNT_DELETION_ENABLED === 'yes', lazyTranscripts: true,
          transcriptArchive: true, transcriptArchiveChunks: true, transcriptImportChunks: true, ...(env.ACCOUNT_LIBRARY_ONLY ? {transcriptImportQuota:true} : {}),
          projectSync: true, recordingDelete: !env.ACCOUNT_LIBRARY_ONLY,
          scheduleProtection: true, scheduleConflictOverride: true, audioStorage: !env.ACCOUNT_LIBRARY_ONLY && Boolean(env.ACCOUNT_AUDIO),
          recordingProviders: availableRecordingProviders(env),
          audioDelivery: !env.ACCOUNT_LIBRARY_ONLY,
          recordingRequeue: !env.ACCOUNT_LIBRARY_ONLY,
          shareLinks: shareLinksEnabled(env), mcp: mcpEnabled(env), mcpOAuth: mcpEnabled(env),
          meetingPhotos: meetingPhotosEnabled(env),
          directCloudTranscription: directCloudTranscriptionEnabled(env),
          sharedProjects: sharedProjectsEnabled(env),
          idempotentInvitations: sharedProjectsEnabled(env) && Boolean(env.ACCOUNT_AUTH_SECRET) } });
      let revokeAllMcpOAuth = false;
      if (request.body) {
        try {
          const logoutBody = await bodyOf(request);
          revokeAllMcpOAuth = logoutBody?.revokeAllMcpOAuth === true;
        } catch {}
      }
      await statement(db, 'DELETE FROM account_sessions WHERE session_id = ?', session.sessionId).run();
      await revokeUserMcpOAuth(db, session.userId, { sessionId: revokeAllMcpOAuth ? null : session.sessionId, now });
      return new Response(null, { status: 204, headers: { 'Cache-Control': 'no-store' } });
    }
    const match = /^(email|google|microsoft)\/(start|verify)$/.exec(action);
    if (!match) reject(404, 'not_found');
    if (request.method !== 'POST') reject(405, 'method_not_allowed');
    const [, provider, phase] = match;
    const body = await bodyOf(request);
    const clientId = provider === 'email' ? null : OAUTH_PROVIDERS[provider].clientId(env);
    if (provider !== 'email' && !clientId) reject(503, `${provider}_unavailable`);
    const session = request.headers.has('Authorization') ? await sessionFor(request, env, now, testers) : null;
    if (request.headers.has('Authorization') && !session) reject(401, 'unauthorized');
    if (phase === 'start') {
      if (body.link === true && !session) reject(401, 'unauthorized');
      if (session && body.link !== true) reject(400, 'explicit_link_required');
      // A provider reveals the address only after the code exchange; a closed roster stops first.
      if (provider !== 'email' && testers?.length === 0) reject(403, 'tester_required');
      const email = provider === 'email' ? normalizedEmail(body.email) : null;
      const key = await hmacKey(env);
      const fingerprint = async value => base64url(new Uint8Array(await crypto.subtle.sign('HMAC', key, encoder.encode(value))));
      await limit(db, await fingerprint('ip:' + (request.headers.get('CF-Connecting-IP') || 'local')), 30, now);
      await db.batch(['account_auth_challenges', 'account_auth_limits', 'account_sessions'].map(table =>
        statement(db, `DELETE FROM ${table} WHERE expires_at <= ?`, now)));
      if (email) await limit(db, await fingerprint(`email:${email}`), 5, now);
      // Match the normal challenge response without sending mail or persisting an outsider's address.
      if (provider === 'email' && testers !== null && !testers.includes(email)) {
        return json({ challengeId: crypto.randomUUID() });
      }
      const challengeId = crypto.randomUUID();
      const code = email ? newNumericCode() : null;
      const proof = email ? await fingerprint(`otp:${challengeId}:${code}`) : randomToken();
      await statement(db, `INSERT INTO account_auth_challenges (challenge_id, provider, link_session, email, proof, expires_at)
        VALUES (?, ?, ?, ?, ?, ?)`, challengeId, provider, session?.sessionId ?? null, email, proof, now + TEN_MINUTES).run();
      if (email) {
        try { await sendCode(env, email, code); }
        catch (error) { await statement(db, 'DELETE FROM account_auth_challenges WHERE challenge_id = ?', challengeId).run(); throw error; }
        return json({ challengeId });
      }
      return json({ challengeId, nonce: proof, clientId });
    }
    if (typeof body.challengeId !== 'string' || body.challengeId.length !== 36) reject(401, 'invalid_proof');
    const challenge = await statement(db, `UPDATE account_auth_challenges SET attempts = attempts + 1
      WHERE challenge_id = ? AND provider = ? AND expires_at > ? AND attempts < 5 AND link_session IS ?
      RETURNING email, proof`, body.challengeId, provider, now, session?.sessionId ?? null).first();
    if (!challenge) reject(401, 'invalid_proof');
    let subject, email;
    if (provider === 'email') {
      if (typeof body.code !== 'string' || !/^\d{8}$/.test(body.code) ||
          !await crypto.subtle.verify('HMAC', await hmacKey(env), fromBase64url(challenge.proof), encoder.encode(`otp:${body.challengeId}:${body.code}`))) reject(401, 'invalid_proof');
      subject = email = challenge.email;
    } else if (provider === 'microsoft') {
      ({ subject, email } = await microsoftIdentity(body.idToken, challenge, clientId, now));
    } else ({ subject, email } = await googleIdentity(body.idToken, challenge, clientId, now));
    // Single-use for concurrent requests, independent of the client's retry timing.
    const consumed = await statement(db, 'DELETE FROM account_auth_challenges WHERE challenge_id = ? AND expires_at > ? RETURNING challenge_id', body.challengeId, clock()).first();
    if (!consumed) reject(401, 'invalid_proof');
    // Both native and browser Google sign-in reach this point after verifying the signed email claim.
    if (testers !== null && !testers.includes(email)) reject(403, 'tester_required');
    return json(await establishSession(db, provider, subject, email, session, clock()));
  }
  return async function handleAuth(request, env) {
    try { return await handle(request, env); }
    catch (error) { return error instanceof AuthError ? json({ error: error.message }, error.status) : json({ error: 'auth_unavailable' }, 503); }
  };
}

export const handleAuth = createAccountAuth();
