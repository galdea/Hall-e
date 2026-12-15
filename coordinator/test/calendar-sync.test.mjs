import {test} from 'node:test';
import assert from 'node:assert/strict';
import {openAccountDatabase} from '../test-support/account.mjs';
import {calendarHook,calendarRoute,runCalendar,calendarMaintenance} from '../src/calendar-sync.mjs';
import {reconcile} from '../src/calendar-reconcile.mjs';
const origin='https://example.test';
const request=(path,body)=>new Request(origin+path,body?{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)}:{});
async function setup(t){
 const db=openAccountDatabase();t.after(()=>db.close());
 const env={ACCOUNT_DB:db,ACCOUNT_PUBLIC_ORIGIN:origin,CALENDAR_SYNC:'on',CALENDAR_TOKEN_ENCRYPTION_KEY:'A'.repeat(43)};
 const jobs=[],ctx={waitUntil:p=>jobs.push(p)};
 const rows={google:[],outlook:[]},channels={},calls=[];
 await db.exec("INSERT INTO account_users VALUES('a'),('b')");
 for(const id of Object.keys(rows))await db.prepare("INSERT INTO calendar_provider_grants VALUES(?,'a',?,?,?,'dummy',1,1)").bind(id,id,id,id+'@example.test').run();
 await db.prepare("INSERT INTO calendar_protection(user_id,mode,since,marker,targets) VALUES('a','notify',?,?,?)")
   .bind(new Date().toISOString(),'f'.repeat(64),JSON.stringify(Object.keys(rows))).run();
 const read=()=>db.prepare("SELECT * FROM calendar_protection WHERE user_id='a'").first();
 const services={reconcile,getGrant:async(_,u,id)=>({provider:id,email:id+'@example.test'}),api:{
  async watchCalendar(g,w){channels[g.id]=w;return {id:w.id,resourceId:g.id,expiresAt:w.expiresAt}},
  async stopWatch(g){calls.push('stop '+g.id)},
  async renewWatch(g,w,expiresAt){calls.push('renew '+g.id);return {...w,expiresAt}},
  async listEvents(g){return structuredClone(rows[g.id])},
  async createBlock(g,e){const event={...e,id:e.requestId,status:'busy',safeBlock:true,etag:'v1'};rows[g.id].push(event);calls.push('block '+g.id);return event},
  async removeBlock(g,e){rows[g.id]=rows[g.id].filter(r=>r.id!==e.id);calls.push('release '+g.id)},
 }};
 const run=()=>runCalendar(env,'a',services);
 const deliver=async(provider,valid=true)=>{
  const w=channels[provider],secret=valid?w.secret:'x'.repeat(64);
  const path='/calendar-sync/hooks/'+provider;
  const req=provider==='google'?new Request(origin+path,{method:'POST',headers:{'X-Goog-Channel-ID':w.id,'X-Goog-Channel-Token':secret,'X-Goog-Resource-ID':'google'}}):
    request(path,{value:[{subscriptionId:w.id,clientState:secret},{subscriptionId:w.id,clientState:secret}]});
  const response=await calendarHook(req,env,ctx,provider,run);
  await Promise.all(jobs.splice(0));return response.status;
 };
 return {db,env,ctx,read,run,rows,calls,deliver,services};
}
const event=()=>({id:'appointment',uid:'one',status:'busy',start:new Date(Date.now()+3600000).toISOString(),end:new Date(Date.now()+7200000).toISOString()});
for(const [from,to] of [['google','outlook'],['outlook','google']]){
 test(from+' notification releases '+to+' block with no client connected',async t=>{
  const {run,rows,calls,deliver,read}=await setup(t);
  rows[from]=[event()];await run();
  assert.equal((await read()).failed,0);assert.deepEqual(calls,['block '+to]);
  rows[from]=[];await deliver(from,false);assert.equal(calls.length,1);
  await deliver(from);await deliver(from);assert.deepEqual(calls,['block '+to,'release '+to]);
  assert.equal(rows[to].length,0);
 });
}
test('Graph validation echoes only plain text, no job',async t=>{
 const {env,ctx}=await setup(t);
 const r=await calendarRoute(request('/calendar-sync/hooks/outlook?validationToken=a%2Bb',{}),env,ctx,null);
 assert.equal(await r.text(),'a+b');assert.match(r.headers.get('content-type'),/^text\/plain/);
});
test('grants are private, opt-in requires exact owner targets, cleanup before disconnect',async t=>{
 const {env,ctx,db,run,calls,read}=await setup(t);
 const get=id=>calendarRoute(request('/account/v1/calendar-sync'),env,ctx,id);
 assert.equal((await get(null)).status,401);
 assert.deepEqual((await (await get('b')).json()).accounts,[]);
 assert.ok(!(await (await get('a')).text()).includes('dummy'));
 assert.equal((await calendarRoute(request('/account/v1/calendar-sync',{targets:['google','outlook'],mode:'notify'}),env,ctx,'b')).status,400);
 assert.equal((await calendarRoute(request('/account/v1/calendar-sync/disconnect',{id:'google'}),env,ctx,'a')).status,409);
 await run();await db.exec("UPDATE calendar_protection SET mode='remove',dirty=1");await run();
 assert.deepEqual(calls,['stop google','stop outlook']);assert.equal(await read(),null);
 await db.exec("DELETE FROM account_users WHERE user_id='a'");
 assert.equal(await db.prepare('SELECT COUNT(*) AS n FROM calendar_provider_grants').first('n'),0);
});
test('a crash or simultaneous delivery does not duplicate blocks, and fallback retries errors',async t=>{
 const {run,db,read,rows,calls,services,deliver}=await setup(t);
 rows.google=[event()];await Promise.all([run(),run()]);assert.deepEqual(calls,['block outlook']);
 const list=services.api.listEvents;services.api.listEvents=async()=>{throw Error('offline')};
 rows.google=[];await deliver('google');assert.equal((await read()).dirty,1);assert.equal(calls.length,1);
 services.api.listEvents=list;await run();assert.deepEqual(calls,['block outlook','release outlook']);
 await db.exec("UPDATE calendar_protection SET dirty=0,lease='lost',lease_until=1; UPDATE calendar_watches SET expires_at=expires_at-140400000");
 await run();assert.ok(calls.includes('renew outlook'));assert.equal((await read()).lease,null);
});
test('disabled integration performs no provider or database work', async()=>{
 await calendarMaintenance({});assert.equal((await calendarRoute(request('/calendar-sync/hooks/outlook',{}),{},null,null)).status,404);
});
test('isolated trial ignores work meetings and prohibits external replies',async t=>{
 const {env,ctx,rows,run,calls,deliver}=await setup(t);
 env.CALENDAR_TRIAL_EVENTS='["demo"]';
 rows.google=[event()];await run();assert.deepEqual(calls,[]);
 rows.google.push({...event(),id:'demo'});await deliver('google');assert.deepEqual(calls,['block outlook']);
 rows.google.pop();await deliver('google');assert.deepEqual(calls,['block outlook','release outlook']);
 const response=await calendarRoute(request('/account/v1/calendar-sync',{targets:['google','outlook'],mode:'decline'}),env,ctx,'a');
 assert.equal(response.status,409);
});
for (const [source,target] of [['google','outlook'],['outlook','google']]) {
 test(source+' cancellation while '+target+' is creating the block is drained without waiting for cron',async t=>{
  const {env,rows,run,services,deliver,calls,read}=await setup(t);
  env.CALENDAR_TRIAL_EVENTS='["appointment"]';
  const unrelated={...event(),id:'outside-trial',uid:'unrelated'};
  rows[source]=[unrelated,event()];
  const create=services.api.createBlock;
  services.api.createBlock=async (...args)=>{
   const block=await create(...args);
   rows[source]=[unrelated];
   await deliver(source);
   return block;
  };
  await run();
  assert.deepEqual(calls,['block '+target,'release '+target]);
  assert.deepEqual(rows[source],[unrelated]);
  assert.deepEqual(rows[target],[]);
  const state=await read();
  assert.equal(state.failed,0);
  assert.equal(state.dirty,0);
  assert.equal(state.lease,null);
 });
}
for (const [source,target] of [['google','outlook'],['outlook','google']]) {
 test(source+' cancellation during the second snapshot drains before the scheduled fallback',async t=>{
  const {env,rows,run,services,deliver,calls,read}=await setup(t);
  env.CALENDAR_TRIAL_EVENTS='["appointment"]';
  rows[source]=[event()];
  const create=services.api.createBlock, list=services.api.listEvents;
  let reads=0;
  services.api.createBlock=async (...args)=>{
   const result=await create(...args);
   await deliver(target); // provider echoes our write
   return result;
  };
  services.api.listEvents=async (g,...args)=>{
   const snapshot=await list(g,...args);
   if(g.id===source && ++reads===2){
    rows[source]=[];
    await deliver(source); // cancellation after the snapshot but before lease release
   }
   return snapshot;
  };
  await run();
  assert.deepEqual(calls,['block '+target,'release '+target]);
  assert.deepEqual(rows[target],[]);
  assert.equal((await read()).dirty,0);
  assert.equal((await read()).failed,0);
 });
}
