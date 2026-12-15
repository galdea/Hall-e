import { authenticate, resumeCalendarSession } from './account-auth.mjs';
import { calendarRoute, enabled } from './calendar-sync.mjs';
import { managementPage } from './calendar-manage-page.mjs';

const root = '/calendar-sync/manage';
const api = '/account/v1/calendar-sync';
const headers = {'Cache-Control':'no-store','Referrer-Policy':'no-referrer'};
const reply = (status, data) => data ? Response.json(data,{status,headers}) : new Response(null,{status,headers});
const hex = bytes => Array.from(new Uint8Array(bytes), b=>b.toString(16).padStart(2,'0')).join('');
const digest = token => crypto.subtle.digest('SHA-256', new TextEncoder().encode(token)).then(hex);
async function issue(db, principal, kind) {
  const token = hex(crypto.getRandomValues(new Uint8Array(32)));
  const expiry = Math.min(principal.expiresAt, Date.now() + (kind==='launch' ? 90000 : 600000));
  await db.prepare('INSERT INTO calendar_management(token_hash,session_id,kind,expires_at) VALUES(?,?,?,?)')
    .bind(await digest(token),principal.sessionId,kind,expiry).run();
  return token;
}

// The browser never receives the device's bearer. Resolve the original session
// and its current roster on each operation, even after the initial exchange.
export async function calendarAccess(request, env, ctx) {
  const {pathname:path,origin} = new URL(request.url);
  if (!enabled(env) || origin!==env.ACCOUNT_PUBLIC_ORIGIN || !origin.startsWith('https://')) return reply(404);
  const db = env.ACCOUNT_DB;
  if (path===root && request.method==='GET') return managementPage();
  if (path.startsWith(api+'/') || path===api) {
    const principal = await authenticate(request,env);
    if (!principal) return reply(404);
    if (path!==api+'/manage') return calendarRoute(request,env,ctx,principal.userId);
    if (request.method!=='POST' || !request.headers.get('Content-Type')?.startsWith('application/json')) return reply(405);
    await db.prepare('DELETE FROM calendar_management WHERE expires_at<=?').bind(Date.now()).run();
    return reply(200,{url:origin+root+'#'+await issue(db,principal,'launch')});
  }
  if (!path.startsWith(root+'/')) return calendarRoute(request,env,ctx,null);
  if (request.method!=='POST' || request.headers.get('Origin')!==origin ||
      !request.headers.get('Content-Type')?.startsWith('application/json')) return reply(403);
  const action = path.slice(root.length+1);
  if (!['exchange','state','save','connect','disconnect'].includes(action)) return reply(404);
  const token = /^Bearer ([a-f0-9]{64})$/.exec(request.headers.get('Authorization')||'')?.[1];
  if (!token) return reply(401);
  const exchange = action==='exchange';
  const row = await db.prepare(exchange ?
    "DELETE FROM calendar_management WHERE token_hash=? AND kind='launch' AND expires_at>? RETURNING session_id" :
    "SELECT session_id FROM calendar_management WHERE token_hash=? AND kind='session' AND expires_at>?")
    .bind(await digest(token),Date.now()).first();
  const principal = row && await resumeCalendarSession(row.session_id, env);
  if (!principal) return reply(401);
  if (exchange) return reply(200,{token:await issue(db,principal,'session')});
  const suffix = ['connect','disconnect'].includes(action) ? '/'+action : '';
  const options = action==='state' ? {} : {method:'POST',headers:{'Content-Type':'application/json'},body:request.body,duplex:'half'};
  return calendarRoute(new Request(origin+api+suffix, options), env, ctx, principal.userId);
}
