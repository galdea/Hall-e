import { calendarAccess } from './calendar-manage.mjs';
import { calendarMaintenance, enabled as calendarEnabled } from './calendar-sync.mjs';
import { agentTokenFor, authenticate, normalizedEmail, purgeAuthLimits } from './account-auth.mjs';
import { purgeArchiveUploads } from './account-archive-upload.mjs';
import { purgeInvitations } from './account-invitations.mjs';
import accountWorker from './account-worker.mjs';
import { ensureImbaSchema } from './imba-authz.mjs';

// An invalid roster closes the entire pilot, including invitation and existing session routes.
function roster(value) {
  if (typeof value !== 'string') return null;
  const entries = value.split(',');
  if (!entries.length || entries.length > 20) return null;
  try {
    const addresses = entries.map(normalizedEmail);
    if (addresses.some(address => address.endsWith('.invalid')) || new Set(addresses).size !== addresses.length) return null;
    return addresses.join(',');
  } catch {
    return null;
  }
}

// Separate from both production and the single-owner library: only explicit bindings cross this
// boundary. No R2, transcription, or paid mail provider keys are forwarded. Existing
// owner-only text features are selected after authenticating the requesting principal.
async function pilotRoster(env,base,owner) {
  const active = new Set([owner]);
  const ownerRow = await env.ACCOUNT_DB.prepare('SELECT user_id FROM account_emails WHERE email=?').bind(owner).first();
  if (ownerRow) {
    const now = Date.now();
    const {results} = await env.ACCOUNT_DB.prepare(`SELECT lower(i.target_email) AS email, 0 AS active FROM imba_project_invitations i
      JOIN imba_shared_projects p ON p.project_id=i.project_id AND p.owner_user_id=i.user_id
      WHERE i.user_id=? AND i.issued_by_user_id=? AND i.consumed_at IS NULL AND i.revoked_at IS NULL AND i.expires_at>?
      UNION SELECT lower(m.member_email) AS email, 1 AS active FROM imba_project_memberships m
      JOIN imba_shared_projects p ON p.project_id=m.project_id AND p.owner_user_id=m.user_id
      JOIN imba_project_invitations i ON i.id=m.grant_id AND i.project_id=m.project_id AND i.user_id=m.user_id
        AND i.issued_by_user_id=m.user_id AND i.consumed_by_user_id=m.member_user_id
        AND lower(i.target_email)=lower(m.member_email) AND i.consumed_at IS NOT NULL AND i.revoked_at IS NULL
      WHERE m.user_id=? AND m.status='active' AND m.revoked_at IS NULL`).bind(ownerRow.user_id,ownerRow.user_id,now,ownerRow.user_id).all();
    const eligible = new Set([owner]);
    for (const row of results) {
      try { const email = normalizedEmail(row.email); if (!email.endsWith('.invalid')) { eligible.add(email); if(row.active) active.add(email); } } catch {}
    }
    if (eligible.size > 20) return null;
    base.ACCOUNT_ALLOWED_EMAILS = [...eligible].join(',');
    base.ACCOUNT_PILOT_OWNER_USER_ID = ownerRow.user_id;
    base.ACCOUNT_PILOT_OWNER_EMAIL = owner;
  }
  const emails = env.CALENDAR_TRIAL_EVENTS===undefined ? [...active] : [owner];
  return {...env,ACCOUNT_ALLOWED_EMAILS:emails.join(','),
    calendarEligible:id=>env.ACCOUNT_DB.prepare('SELECT 1 FROM account_emails WHERE user_id=? AND email IN (SELECT value FROM json_each(?))')
      .bind(id,JSON.stringify(emails)).first()};
}

export default {
  async fetch(request, env, ctx) {
    const addresses = roster(env.ACCOUNT_ALLOWED_EMAILS);
    let owner;
    try { owner = normalizedEmail(env.ACCOUNT_PILOT_OWNER); } catch {}
    if (!addresses || !owner || addresses !== owner) return Response.json({ error: 'roster_unconfigured' }, {
      status: 503, headers: { 'Cache-Control': 'no-store', 'Referrer-Policy': 'no-referrer', 'X-Content-Type-Options': 'nosniff' },
    });
    const base = {
      ACCOUNT_LIBRARY_ONLY: true,
      ACCOUNT_SHARED_PROJECTS: 'on',
      ACCOUNT_DELETION_ENABLED: 'yes',
      ACCOUNT_DB: env.ACCOUNT_DB,
      ACCOUNT_AUTH_SECRET: env.ACCOUNT_AUTH_SECRET,
      ACCOUNT_ALLOWED_EMAILS: addresses,
      ACCOUNT_PUBLIC_ORIGIN: env.ACCOUNT_PUBLIC_ORIGIN,
      ACCOUNT_GOOGLE_CLIENT_ID: env.ACCOUNT_GOOGLE_CLIENT_ID,
      ACCOUNT_GOOGLE_CLIENT_SECRET: env.ACCOUNT_GOOGLE_CLIENT_SECRET,
      ACCOUNT_ANDROID_PACKAGE: env.ACCOUNT_ANDROID_PACKAGE,
      ACCOUNT_ANDROID_CERT_SHA256: env.ACCOUNT_ANDROID_CERT_SHA256,
      ACCOUNT_ARCHIVE_BYTES_PER_OWNER: env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER,
    };
    try {
      const route = new URL(request.url).pathname;
      await ensureImbaSchema(env.ACCOUNT_DB);
      const calendars = await pilotRoster(env,base,owner);
      if (!calendars) return Response.json({error:'pilot_seat_limit'}, {status:503,headers:{'Cache-Control':'no-store'}});
      if (route.startsWith('/calendar-sync/') || route === '/account/v1/calendar-sync' || route.startsWith('/account/v1/calendar-sync/'))
        return await calendarAccess(request,calendars,ctx);
      const path = new URL(request.url).pathname;
      const principal = path === '/mcp' ? await agentTokenFor(request, base) : await authenticate(request, base);
      const isOwner = principal && await env.ACCOUNT_DB.prepare(
        'SELECT user_id FROM account_emails WHERE email=? AND user_id=?'
      ).bind(owner, principal.userId).first();
      if (/^\/account\/v1\/context\/projects\/[^/]+\/invitations(?:\/|$)/.test(path) && request.method === 'POST' && !isOwner) {
        return Response.json({error:'insufficient_role'}, {status:403,headers:{'Cache-Control':'no-store'}});
      }
      // Existing public share URLs remain reachable. Only the owner can mint or manage them.
      if (!isOwner) base.ACCOUNT_ARCHIVE_BYTES_PER_OWNER = '8388608';
      if (isOwner || path.startsWith('/s/')) base.ACCOUNT_SHARE_LINKS = env.ACCOUNT_SHARE_LINKS;
      // Public MCP OAuth discovery, registration, and PKCE endpoints must see ACCOUNT_MCP without
      // exposing ACCOUNT_CONTEXT_MCP_WRITE (which remains owner-only on authenticated routes).
      const isMcpOAuthPublic = path === '/.well-known/oauth-protected-resource'
        || path === '/.well-known/oauth-protected-resource/mcp'
        || path === '/.well-known/oauth-authorization-server'
        || path === '/oauth/register'
        || path === '/oauth/authorize'
        || path === '/oauth/authorize/poll'
        || path === '/oauth/token'
        || path === '/oauth/revoke';
      if (isMcpOAuthPublic || (path === '/mcp' && !principal)) base.ACCOUNT_MCP = env.ACCOUNT_MCP;
      if (isOwner) Object.assign(base, {
        ACCOUNT_MCP: env.ACCOUNT_MCP, ACCOUNT_CONTEXT_MCP: env.ACCOUNT_CONTEXT_MCP,
        ACCOUNT_CONTEXT_MCP_WRITE: env.ACCOUNT_CONTEXT_MCP_WRITE,
        ACCOUNT_CONTEXT_LLM_KEY: env.ACCOUNT_CONTEXT_LLM_KEY,
        ACCOUNT_CONTEXT_LLM_MODEL: env.ACCOUNT_CONTEXT_LLM_MODEL,
        ACCOUNT_CONTEXT_LLM_BASE_URL: env.ACCOUNT_CONTEXT_LLM_BASE_URL,
      });
      return accountWorker.fetch(request, base, ctx);
    } catch {
      return Response.json({error:'service_unavailable'}, {status:503, headers:{'Cache-Control':'no-store'}});
    }
  },
  async scheduled(_event, env) {
    let owner;
    try { owner = normalizedEmail(env.ACCOUNT_PILOT_OWNER); } catch {}
    if (calendarEnabled(env) && owner && roster(env.ACCOUNT_ALLOWED_EMAILS)===owner) {
      await ensureImbaSchema(env.ACCOUNT_DB);
      const calendars = await pilotRoster(env,{},owner);
      if (calendars) await calendarMaintenance(calendars);
    }
    if (_event?.cron === '*/5 * * * *') return;
    await purgeArchiveUploads(env.ACCOUNT_DB);
    await purgeAuthLimits(env.ACCOUNT_DB);
    await purgeInvitations(env.ACCOUNT_DB, Date.now(), { preserveActiveGrants: true });
  },
};
