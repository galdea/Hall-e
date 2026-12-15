// Offline calendar access for the account owner. Tokens and PKCE verifiers are
// encrypted with a dedicated AES-256-GCM key and bound to their owner and purpose.
import {normalizedEmail} from './account-auth.mjs';

const enc = new TextEncoder();
const dec = new TextDecoder('utf-8', {fatal: true});
const originPath = '/calendar-sync/oauth/';
const lifetime = 10 * 60 * 1000;
const privateHeaders = {
  'Cache-Control':'no-store', 'Referrer-Policy':'no-referrer',
  'X-Content-Type-Options':'nosniff',
  'Content-Security-Policy':"default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
};
const json = (body, status = 200) => Response.json(body,{status,headers:privateHeaders});
const providers = {
  google: {
    authorize:'https://accounts.google.com/o/oauth2/v2/auth',
    token:'https://oauth2.googleapis.com/token',
    user:'https://openidconnect.googleapis.com/v1/userinfo',
    scope:'openid email https://www.googleapis.com/auth/calendar.events',
    id:e=>e.ACCOUNT_GOOGLE_CLIENT_ID, secret:e=>e.ACCOUNT_GOOGLE_CLIENT_SECRET,
  },
  outlook: {
    authorize:'https://login.microsoftonline.com/common/oauth2/v2.0/authorize',
    token:'https://login.microsoftonline.com/common/oauth2/v2.0/token',
    user:'https://graph.microsoft.com/v1.0/me?$select=id,mail,userPrincipalName',
    scope:'openid email profile offline_access User.Read Calendars.ReadWrite',
    id:e=>e.ACCOUNT_MICROSOFT_CLIENT_ID, secret:e=>e.ACCOUNT_MICROSOFT_CLIENT_SECRET,
  },
};
const b64 = bytes => btoa(String.fromCharCode(...bytes)).replaceAll('+','-').replaceAll('/','_').replace(/=+$/,'');
function unb64(s) {
  if (typeof s !== 'string' || !/^[A-Za-z0-9_-]+$/.test(s) || s.length % 4 === 1) throw new Error('invalid_encoding');
  return Uint8Array.from(atob(s.replaceAll('-','+').replaceAll('_','/')), c=>c.charCodeAt(0));
}
const random = () => b64(crypto.getRandomValues(new Uint8Array(32)));
async function digest(s) { return b64(new Uint8Array(await crypto.subtle.digest('SHA-256',enc.encode(s)))); }
async function key(env) {
  let raw;
  try { raw = unb64(env.CALENDAR_TOKEN_ENCRYPTION_KEY); } catch { throw new Error('calendar_unavailable'); }
  if (raw.length !== 32) throw new Error('calendar_unavailable');
  return crypto.subtle.importKey('raw',raw,{name:'AES-GCM'},false,['encrypt','decrypt']);
}
async function seal(env,value,aad) {
  const iv=crypto.getRandomValues(new Uint8Array(12));
  const data=await crypto.subtle.encrypt({name:'AES-GCM',iv,additionalData:enc.encode(aad)},await key(env),enc.encode(value));
  return b64(iv)+'.'+b64(new Uint8Array(data));
}
async function unseal(env,value,aad) {
  const parts=typeof value==='string' ? value.split('.') : [];
  if (parts.length!==2) throw new Error('calendar_unavailable');
  const iv=unb64(parts[0]);
  if (iv.length!==12) throw new Error('calendar_unavailable');
  const data=await crypto.subtle.decrypt({name:'AES-GCM',iv,additionalData:enc.encode(aad)},await key(env),unb64(parts[1]));
  return dec.decode(data);
}
export const availableProviders = env => Object.keys(providers).filter(provider => config(env,provider));
function config(env,provider) {
  const p=Object.hasOwn(providers,provider) ? providers[provider] : null;
  if (!p || !env.ACCOUNT_DB || typeof p.id(env)!=='string' || !p.id(env).trim() ||
      typeof p.secret(env)!=='string' || !p.secret(env).trim() || typeof env.ACCOUNT_PUBLIC_ORIGIN!=='string') return null;
  let u;
  try { u=new URL(env.ACCOUNT_PUBLIC_ORIGIN); } catch { return null; }
  if (u.protocol!=='https:' || u.origin!==env.ACCOUNT_PUBLIC_ORIGIN || u.username || u.password) return null;
  return {...p,redirect:u.origin+originPath+provider+'/callback'};
}
async function readRequest(request) {
  if (!request.headers.get('content-type')?.toLowerCase().startsWith('application/json')) return null;
  const reader=request.body?.getReader();
  if (!reader) return null;
  const parts=[]; let count=0;
  for (;;) {
    const {done,value}=await reader.read();
    if (done) break;
    count+=value.byteLength;
    if (count>2048) { await reader.cancel(); return null; }
    parts.push(value);
  }
  try { const value=JSON.parse(await new Blob(parts).text()); return value && typeof value==='object' && !Array.isArray(value) ? value : null; } catch { return null; }
}
const html = (message,status=200) => new Response('<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Imba Context</title><main><h1>Imba Context</h1><p>'+message+'</p></main>',{
  status,headers:{...privateHeaders,'Content-Type':'text/html; charset=utf-8'}
});
async function exchange(url,params) {
  const response=await fetch(url,{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded','Accept':'application/json'},body:new URLSearchParams(params),redirect:'manual'});
  if (!response.ok) throw new Error('calendar_provider_error');
  const data=await response.json();
  if (!data || typeof data.access_token!=='string' || !data.access_token || data.access_token.length>16384) throw new Error('calendar_provider_error');
  return data;
}
function verifyScopes(provider,token) {
  if (typeof token.scope !== 'string') throw new Error('calendar_missing_scope');
  const scope=new Set(token.scope.toLowerCase().split(/\s+/).map(item =>
    provider === 'outlook' && item.startsWith('https://graph.microsoft.com/') ? item.slice('https://graph.microsoft.com/'.length) : item));
  const needed=provider==='google' ? ['https://www.googleapis.com/auth/calendar.events'] : ['calendars.readwrite','user.read'];
  if (needed.some(value=>!scope.has(value))) throw new Error('calendar_missing_scope');
}
async function identity(provider,accessToken) {
  const p=providers[provider];
  const response=await fetch(p.user,{headers:{Authorization:'Bearer '+accessToken,Accept:'application/json'},redirect:'manual'});
  if (!response.ok) throw new Error('calendar_provider_error');
  const data=await response.json();
  const subject=provider==='google' ? data.sub : data.id;
  const raw=provider==='google' ? data.email : (data.mail || data.userPrincipalName);
  if (provider==='google' && data.email_verified!==true) throw new Error('calendar_identity_unverified');
  if (typeof subject!=='string' || !subject || subject.length>512 || typeof raw!=='string') throw new Error('calendar_identity_unverified');
  let email;
  try { email=normalizedEmail(raw); } catch { throw new Error('calendar_identity_unverified'); }
  return {subject,email};
}
function authorizeParams(env,provider,state,challenge,cfg) {
  const p=new URLSearchParams({client_id:cfg.id(env),redirect_uri:cfg.redirect,response_type:'code',
    scope:cfg.scope,state,code_challenge:challenge,code_challenge_method:'S256'});
  if (provider==='google') { p.set('access_type','offline'); p.set('prompt','consent'); }
  else p.set('response_mode','query');
  return p;
}

// Caller authenticates the owner before invoking this entry point.
export async function startGrant(request,env,userId) {
  if (request.method!=='POST' || typeof userId!=='string' || !userId) return json({error:'invalid_request'},400);
  const body=await readRequest(request);
  const provider=body?.provider;
  const cfg=config(env,provider);
  if (!cfg) return json({error:'calendar_unavailable'},503);
  try {
    await key(env);
    const state=random(), verifier=random(), stateHash=await digest(state);
    const cipher=await seal(env,verifier,'state:'+stateHash+':'+userId+':'+provider);
    await env.ACCOUNT_DB.prepare('DELETE FROM calendar_oauth_states WHERE expires_at<=?').bind(Date.now()).run();
    await env.ACCOUNT_DB.prepare('INSERT INTO calendar_oauth_states(state_hash,user_id,provider,verifier_cipher,expires_at) VALUES(?,?,?,?,?)')
      .bind(stateHash,userId,provider,cipher,Date.now()+lifetime).run();
    return json({url:cfg.authorize+'?'+authorizeParams(env,provider,state,await digest(verifier),cfg)});
  } catch { return json({error:'calendar_unavailable'},503); }
}

// The random state is single-use and identifies the already authenticated owner.
// No provider response values are interpolated into the page.
export async function callbackGrant(request,env) {
  const url=new URL(request.url);
  const match=/^\/calendar-sync\/oauth\/(google|outlook)\/callback$/.exec(url.pathname);
  const provider=match?.[1], cfg=config(env,provider);
  if (!cfg || request.method!=='GET') return html('No fue posible conectar el calendario. Vuelve a intentarlo en Imba Context.',400);
  const states=url.searchParams.getAll('state'), codes=url.searchParams.getAll('code');
  if (states.length!==1 || !/^[A-Za-z0-9_-]{43}$/.test(states[0]) || codes.length!==1 || !codes[0] || codes[0].length>8192)
    return html('No fue posible conectar el calendario. Vuelve a intentarlo en Imba Context.',400);
  let stage='estado';
  try {
    const hash=await digest(states[0]);
    const row=await env.ACCOUNT_DB.prepare('DELETE FROM calendar_oauth_states WHERE state_hash=? AND provider=? AND expires_at>? RETURNING user_id,verifier_cipher')
      .bind(hash,provider,Date.now()).first();
    if (!row || (env.calendarEligible && !await env.calendarEligible(row.user_id))) return html('La solicitud venció. Vuelve a intentarlo en Imba Context.',400);
    stage='clave';
    const verifier=await unseal(env,row.verifier_cipher,'state:'+hash+':'+row.user_id+':'+provider);
    stage='intercambio';
    const token=await exchange(cfg.token,{client_id:cfg.id(env),client_secret:cfg.secret(env),code:codes[0],redirect_uri:cfg.redirect,grant_type:'authorization_code',code_verifier:verifier});
    stage='permisos';
    verifyScopes(provider,token);
    stage='renovación';
    if (typeof token.refresh_token!=='string' || !token.refresh_token || token.refresh_token.length>16384)
      throw new Error('calendar_offline_unavailable');
    stage='identidad';
    const {subject,email}=await identity(provider,token.access_token);
    // An identity can be connected to only one Imba account. Upsert binds the
    // ciphertext to the stored row id and never moves it across users.
    stage='registro';
    for (let attempt=0;attempt<2;attempt++) {
      const existing=await env.ACCOUNT_DB.prepare('SELECT id,user_id FROM calendar_provider_grants WHERE provider=? AND provider_subject=?')
        .bind(provider,subject).first();
      if (existing && existing.user_id!==row.user_id) throw new Error('calendar_already_connected');
      const id=existing?.id || crypto.randomUUID();
      const cipher=await seal(env,token.refresh_token,'grant:'+id+':'+row.user_id+':'+provider+':'+subject);
      const result=await env.ACCOUNT_DB.prepare(`INSERT INTO calendar_provider_grants(id,user_id,provider,provider_subject,email,refresh_cipher,created_at,updated_at)
        VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(provider,provider_subject) DO UPDATE SET email=excluded.email,
        refresh_cipher=excluded.refresh_cipher,updated_at=excluded.updated_at
        WHERE calendar_provider_grants.user_id=excluded.user_id AND calendar_provider_grants.id=excluded.id RETURNING id`)
        .bind(id,row.user_id,provider,subject,email,cipher,Date.now(),Date.now()).first();
      if (result) return html('Calendario conectado. Ya puedes volver a Imba Context.');
    }
    throw new Error('calendar_already_connected');
  } catch {
    if (env.CALENDAR_TRIAL_EVENTS !== undefined) return html('Error de conexión en el ensayo ('+stage+').',400);
    return html('No fue posible conectar el calendario. Vuelve a intentarlo en Imba Context.',400); }
}

// Always refresh server-side. Ciphertext is never returned to a caller.
export async function getGrant(env,userId,id) {
  if (typeof userId!=='string' || !userId || typeof id!=='string' || !id) throw new Error('calendar_unavailable');
  const row=await env.ACCOUNT_DB.prepare('SELECT id,user_id,provider,provider_subject,email,refresh_cipher FROM calendar_provider_grants WHERE id=? AND user_id=?')
    .bind(id,userId).first();
  const cfg=row && config(env,row.provider);
  if (!cfg) throw new Error('calendar_unavailable');
  let refresh;
  try { refresh=await unseal(env,row.refresh_cipher,'grant:'+row.id+':'+row.user_id+':'+row.provider+':'+row.provider_subject); }
  catch { throw new Error('calendar_unavailable'); }
  const token=await exchange(cfg.token,{client_id:cfg.id(env),client_secret:cfg.secret(env),refresh_token:refresh,grant_type:'refresh_token',
    ...(row.provider==='outlook'?{scope:cfg.scope}:{})});
  if (token.scope !== undefined) verifyScopes(row.provider,token);
  const next=typeof token.refresh_token==='string' && token.refresh_token ? token.refresh_token : refresh;
  if (next.length>16384) throw new Error('calendar_provider_error');
  const cipher=next===refresh ? row.refresh_cipher : await seal(env,next,'grant:'+row.id+':'+row.user_id+':'+row.provider+':'+row.provider_subject);
  const updated=await env.ACCOUNT_DB.prepare('UPDATE calendar_provider_grants SET refresh_cipher=?,updated_at=? WHERE id=? AND user_id=? AND refresh_cipher=? RETURNING id')
    .bind(cipher,Date.now(),id,userId,row.refresh_cipher).first();
  if (!updated) throw new Error('calendar_grant_changed');
  return {provider:row.provider,email:row.email,accessToken:token.access_token};
}

// The caller must stop provider subscriptions and clean up owned busy blocks
// before disconnecting, otherwise remote blocks can keep time occupied.
export async function disconnectGrant(env,userId,id) {
  if (typeof userId!=='string' || !userId || typeof id!=='string' || !id) throw new Error('calendar_unavailable');
  await env.ACCOUNT_DB.prepare('DELETE FROM calendar_provider_grants WHERE id=? AND user_id=?').bind(id,userId).run();
}
