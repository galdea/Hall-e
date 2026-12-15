import * as api from './calendar-providers.mjs';
import {availableProviders,getGrant,startGrant,callbackGrant,disconnectGrant} from './calendar-grants.mjs';
import {reconcile} from './calendar-reconcile.mjs';

const headers={'Cache-Control':'no-store','X-Content-Type-Options':'nosniff','Referrer-Policy':'no-referrer'};
const json=(value,status=200)=>Response.json(value,{status,headers});
const empty=(status=204)=>new Response(null,{status,headers});
const random=()=>crypto.randomUUID().replaceAll('-','');
const hash=async s=>Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(s))),b=>b.toString(16).padStart(2,'0')).join('');
const stored=watch=>({id:watch.channel,resourceId:watch.resource,expiresAt:new Date(watch.expires_at).toISOString()});
const hour=3600000;
export const enabled=env=>env.CALENDAR_SYNC==='on' && !!env.CALENDAR_TOKEN_ENCRYPTION_KEY;
const config=(db,id)=>db.prepare('SELECT * FROM calendar_protection WHERE user_id=?').bind(id).first();
const defer=(ctx,promise)=>ctx.waitUntil(promise.catch(()=>{}));

async function maintain(env,grant,remove,validate,providers) {
  const db=env.ACCOUNT_DB;
  const old=await db.prepare('SELECT * FROM calendar_watches WHERE grant_id=?').bind(grant.id).first();
  const now=Date.now(), expiresAt=new Date(now+48*hour).toISOString();
  if(remove){
    if(old){
      await validate();
      if(old.expires_at>now) await providers.stopWatch(grant,stored(old));
      await db.prepare('DELETE FROM calendar_watches WHERE grant_id=? AND channel=?').bind(grant.id,old.channel).run();
    }
    return;
  }
  if(old?.expires_at>now+12*hour) return;
  await validate();
  if(old?.expires_at>now && grant.provider==='outlook'){
    const renewed=await providers.renewWatch(grant,stored(old),expiresAt);
    await db.prepare('UPDATE calendar_watches SET expires_at=? WHERE grant_id=? AND channel=?')
      .bind(Date.parse(renewed.expiresAt),grant.id,old.channel).run();
    return;
  }
  const secret=random()+random(), id=crypto.randomUUID();
  const url=env.ACCOUNT_PUBLIC_ORIGIN+'/calendar-sync/hooks/'+grant.provider;
  const watch=await providers.watchCalendar(grant,{url,secret,id,expiresAt});
  try {
    await validate();
    await db.prepare('INSERT OR REPLACE INTO calendar_watches(grant_id,provider,channel,resource,secret_hash,expires_at) VALUES(?,?,?,?,?,?)')
      .bind(grant.id,grant.provider,watch.id,watch.resourceId,await hash(secret),Date.parse(watch.expiresAt)).run();
  } catch(error){
    try { await providers.stopWatch(grant,watch); } catch {}
    throw error;
  }
  if(old?.expires_at>now) try{await providers.stopWatch(grant,stored(old));}catch{} // old secrets no longer match
}

// Claim a durable job before reading calendars. Notifications arriving mid-pass set dirty again.
export async function runCalendar(env,userId,services={api,getGrant,reconcile}){
  const db=env.ACCOUNT_DB;
  if(env.calendarEligible && !await env.calendarEligible(userId)) return;
  // A mirror can trigger a second read just as the original is cancelled.
  // Drain concurrent notifications while the worker has time. A sustained burst
  // must leave dirty=1 for recovery instead of monopolizing the worker.
  const deadline=Date.now()+20000;
  for(let pass=0;pass<6 && (pass===0 || Date.now()<deadline);pass++){
    const lease=random(), now=Date.now();
    const row=await db.prepare(`UPDATE calendar_protection SET lease=?,lease_until=?,dirty=0
      WHERE user_id=? AND lease_until<=? AND (dirty=1 OR lease IS NOT NULL OR last_sync<?) RETURNING *`)
      .bind(lease,now+90000,userId,now,now-15*60000).first();
    if(!row) return;
    const validate=async()=>{
      const current=await config(db,userId);
      if(current?.lease!==lease||current.revision!==row.revision||current.lease_until<=Date.now()) throw Error('lease_lost');
    };
    try {
      const grants=[];
      for(const id of JSON.parse(row.targets)){
        await validate();
        const grant=await services.getGrant(env,userId,id);
        grants.push({...grant,id,allowUnverifiedConditionalDecline:row.mode==='decline' && env.CALENDAR_OUTLOOK_RESPONSES==='on'});
      }
      const remove=row.mode==='remove';
      let watchError=false;
      if(!remove) for(const g of grants){
        try{await maintain(env,g,false,validate,services.api);}catch{watchError=true;}
      }
      // In an isolated live test only the explicitly identified synthetic source events
      // and this job's own mirrors may participate. No RSVP path is available.
      let providers=services.api;
      if(env.CALENDAR_TRIAL_EVENTS!==undefined){
        const allowed=JSON.parse(env.CALENDAR_TRIAL_EVENTS);
        if(!Array.isArray(allowed)||!allowed.length||allowed.some(id=>typeof id!=='string'||!id)||row.mode==='decline')
          throw Error('invalid_trial_scope');
        providers={...services.api,async listEvents(...args){
          return (await services.api.listEvents(...args)).filter(e=>e.marker===row.marker||allowed.includes(e.id));
        },async declineInvite(){throw Error('trial_no_rsvp');}};
      }
      const result=await services.reconcile(env,userId,row,grants,providers,validate);
      if(watchError) throw Error('watch_unavailable');
      if(remove){
        for(const g of grants) await maintain(env,g,true,validate,services.api);
        await db.prepare('DELETE FROM calendar_protection WHERE user_id=? AND lease=? AND revision=?').bind(userId,lease,row.revision).run();
        return;
      }
      const after=await db.prepare(`UPDATE calendar_protection SET lease=NULL,lease_until=0,last_sync=?,attention=?,failed=0
        WHERE user_id=? AND lease=? AND revision=? RETURNING dirty`).bind(Date.now(),result.attention,userId,lease,row.revision).first();
      if(!after?.dirty) return;
    } catch {
      await db.prepare('UPDATE calendar_protection SET lease=NULL,lease_until=0,dirty=1,failed=1 WHERE user_id=? AND lease=?').bind(userId,lease).run();
      return;
    }
  }
}

export async function calendarMaintenance(env) {
  if(!enabled(env)) return;
  const db=env.ACCOUNT_DB, now=Date.now();
  await db.prepare('DELETE FROM calendar_oauth_states WHERE expires_at<=?').bind(now).run();
  await db.prepare('DELETE FROM calendar_management WHERE expires_at<=?').bind(now).run();
  // Filter before LIMIT so a revoked pilot seat cannot crowd out live jobs.
  const roster=env.calendarEligible ? env.ACCOUNT_ALLOWED_EMAILS.split(',') : null;
  const jobs=await db.prepare(`SELECT user_id FROM calendar_protection WHERE lease_until<=?
    AND (? IS NULL OR user_id IN (SELECT user_id FROM account_emails WHERE email IN (SELECT value FROM json_each(?))))
    AND (dirty=1 OR lease IS NOT NULL OR last_sync<?) ORDER BY failed,last_sync,random() LIMIT 4`).bind(now,roster?1:null,JSON.stringify(roster),now-15*60000).all();
  await Promise.allSettled(jobs.results.map(r=>runCalendar(env,r.user_id)));
}

async function bounded(request,max){
  const reader=request.body?.getReader();
  if(!reader) return null;
  const decoder=new TextDecoder();let size=0,body='';
  while(true){
    const {done,value}=await reader.read();
    if(done) break;
    if((size+=value.length)>max){await reader.cancel();return null;}
    body+=decoder.decode(value,{stream:true});
  }
  try{return JSON.parse(body+decoder.decode());}catch{return null;}
}

export async function calendarHook(request,env,ctx,provider,runner=runCalendar){
  if(request.method!=='POST') return empty(405);
  const token=new URL(request.url).searchParams.get('validationToken');
  if(provider==='outlook' && token && token.length<=4096)
    return new Response(token,{headers:{...headers,'Content-Type':'text/plain; charset=utf-8'}});
  const h=request.headers;
  const rows=provider==='google' ? [{subscriptionId:h.get('X-Goog-Channel-ID'),clientState:h.get('X-Goog-Channel-Token'),
    resource:h.get('X-Goog-Resource-ID')}] : (await bounded(request,256*1024))?.value;
  if(!Array.isArray(rows)||rows.length>100) return empty(400);
  const owners=new Set(), seen=new Set();
  for(const item of rows){
    if(typeof item?.subscriptionId!=='string'||item.subscriptionId.length>256||typeof item.clientState!=='string'||item.clientState.length!==64) continue;
    if(seen.has(item.subscriptionId))continue;
    const watch=await env.ACCOUNT_DB.prepare(`SELECT g.user_id,w.resource FROM calendar_watches w JOIN calendar_provider_grants g ON w.grant_id=g.id
      WHERE w.provider=? AND w.channel=? AND w.secret_hash=? AND w.expires_at>?`).bind(provider,item.subscriptionId,await hash(item.clientState),Date.now()).first();
    if(!watch || (provider==='google' && item.resource!==watch.resource)) continue;
    seen.add(item.subscriptionId); owners.add(watch.user_id);
  }
  for(const id of owners){
    await env.ACCOUNT_DB.prepare('UPDATE calendar_protection SET dirty=1 WHERE user_id=?').bind(id).run();
    defer(ctx,runner(env,id));
  }
  return empty(provider==='google'?204:202);
}

export async function calendarRoute(request,env,ctx,userId){
  const path=new URL(request.url).pathname, db=env.ACCOUNT_DB;
  if(!enabled(env)||new URL(request.url).origin!==env.ACCOUNT_PUBLIC_ORIGIN) return empty(404);
  const hook=path.match(/^\/calendar-sync\/hooks\/(google|outlook)$/);
  if(hook) return calendarHook(request,env,ctx,hook[1]);
  if(/^\/calendar-sync\/oauth\/(google|outlook)\/callback$/.test(path)&&request.method==='GET') return callbackGrant(request,env);
  if(!userId) return empty(401);
  const prefix='/account/v1/calendar-sync';
  const cfg=await config(db,userId);
  const {results}=await db.prepare('SELECT id,provider,email FROM calendar_provider_grants WHERE user_id=? ORDER BY id').bind(userId).all();
  if(path===prefix && request.method==='GET') return json({availableProviders:availableProviders(env),accounts:results,mode:cfg?.mode??'off',targets:cfg?JSON.parse(cfg.targets):[],
    lastSync:cfg?.last_sync??null,attention:cfg?.attention??0,pending:!!(cfg?.lease||cfg?.dirty&&!cfg?.failed),failed:!!cfg?.failed,trial:env.CALENDAR_TRIAL_EVENTS!==undefined,outlookResponses:env.CALENDAR_OUTLOOK_RESPONSES==='on'});
  if(request.method!=='POST'||!request.headers.get('content-type')?.startsWith('application/json')) return empty(405);
  const body=await bounded(request,4096);
  if(!body)return empty(400);
  if(path===prefix+'/connect') return startGrant(new Request(request.url,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)}),env,userId);
  if(path===prefix+'/disconnect' && results.some(r=>r.id===body.id)){
    if(cfg) return json({error:'disable_first'},409);
    await disconnectGrant(env,userId,body.id);
    return empty();
  }
  if(path!==prefix||!['notify','decline','remove'].includes(body.mode)) return empty(400);
  if(body.mode==='remove'&&!cfg)return empty();
  const targets=cfg?JSON.parse(cfg.targets):body.targets;
  if(!Array.isArray(targets)||targets.length<2||targets.length>5||new Set(targets).size!==targets.length||
     targets.some(id=>!results.some(r=>r.id===id)))return empty(400);
  if(cfg && body.mode!=='remove' && JSON.stringify(targets)!==JSON.stringify(body.targets)) return json({error:'disable_first'},409);
  if(body.mode==='decline' && env.CALENDAR_TRIAL_EVENTS!==undefined)return json({error:'trial_no_rsvp'},409);
  if(body.mode==='decline' && env.CALENDAR_OUTLOOK_RESPONSES!=='on' && results.some(g=>g.provider==='outlook' && targets.includes(g.id)))
    return json({error:'outlook_notify_only'},409);
  const written=await db.prepare(`INSERT INTO calendar_protection(user_id,mode,since,marker,targets) VALUES(?,?,?,?,?)
    ON CONFLICT(user_id) DO UPDATE SET mode=excluded.mode,since=excluded.since,revision=revision+1,dirty=1
    WHERE lease_until<=? AND calendar_protection.targets=excluded.targets RETURNING user_id`)
    .bind(userId,body.mode,new Date().toISOString(),random()+random(),JSON.stringify(targets),Date.now()).first();
  if(!written)return json({error:'sync_in_progress'},409);
  defer(ctx,runCalendar(env,userId));
  return json({pending:true},202);
}
