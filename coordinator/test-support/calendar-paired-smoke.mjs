import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {startAccountRuntime} from './local-runtime.mjs';
const origin='https://trial.example.test',secret='a'.repeat(64);
const bindings={ACCOUNT_PUBLIC_ORIGIN:origin,ACCOUNT_PILOT_OWNER:'owner@example.test',ACCOUNT_ALLOWED_EMAILS:'owner@example.test',ACCOUNT_AUTH_SECRET:'local synthetic fixture only 123456789',CALENDAR_SYNC:'on',CALENDAR_TOKEN_ENCRYPTION_KEY:'A'.repeat(43),ACCOUNT_GOOGLE_CLIENT_ID:'fixture',ACCOUNT_GOOGLE_CLIENT_SECRET:'fixture',ACCOUNT_MICROSOFT_CLIENT_ID:'fixture',ACCOUNT_MICROSOFT_CLIENT_SECRET:'fixture',CALENDAR_TRIAL_EVENTS:'["demo"]'};
const data={google:[],outlook:[]};
const {db,runtime}=await startAccountRuntime({bindings,outboundService:async req=>{
 const u=new URL(req.url),path=u.pathname;
 if(path.endsWith('/token'))return Response.json({access_token:'fake'});
 assert.ok(['graph.microsoft.com','www.googleapis.com'].includes(u.hostname));
 const google=u.hostname==='www.googleapis.com',calendar=google?'google':'outlook',list=data[calendar];
 if(req.method==='GET' && /\/(events|calendarView)$/.test(path))return Response.json(google?{items:list}:{value:list});
 if(req.method==='POST' && path.endsWith('/events')){
  const b=await req.json();
  assert.equal(b.attendees,undefined);
  const item=google?{...b,organizer:{self:true},etag:'"v1"'}:{...b,id:'mirror',type:'singleInstance',isOrganizer:true,'@odata.etag':'"v1"'};
  list.push(item);return Response.json(item);
 }
 const index=list.findIndex(e=>e.id===path.split('/').pop());
 assert.ok(index>=0);
 if(req.method==='DELETE'){
  assert.equal(req.headers.get('if-match'),'"v1"');
  list.splice(index,1);return new Response(null,{status:204});
 }
 assert.equal(req.method,'GET');return Response.json(list[index]);
}},'src/account-pilot-worker.mjs');
try{
 const key=await crypto.subtle.importKey('raw',new Uint8Array(32),'AES-GCM',false,['encrypt']);
 await db.prepare("INSERT INTO account_users VALUES('user')").run();
 await db.prepare("INSERT INTO account_emails VALUES('owner@example.test','user')").run();
 const bearer='x'.repeat(43);
 await db.prepare("INSERT INTO account_sessions VALUES('mobile',?,'user',?)")
   .bind(createHash('sha256').update(bearer).digest('base64url'),Date.now()+600000).run();
 const post=(path,token,body={})=>runtime.dispatchFetch(origin+path,{method:'POST',
   headers:{'Content-Type':'application/json',Origin:origin,Authorization:'Bearer '+token},body:JSON.stringify(body)});
 const link=new URL((await (await post('/account/v1/calendar-sync/manage',bearer)).json()).url);
 assert.equal(link.origin+link.pathname,origin+'/calendar-sync/manage');
 const exchange=()=>post(link.pathname+'/exchange',link.hash.slice(1));
 const {token}=await (await exchange()).json();
 assert.equal((await exchange()).status,401);
 const state=()=>post(link.pathname+'/state',token);
 assert.equal((await (await state()).json()).mode,'off');
 for(const name of Object.keys(data)){
  const iv=crypto.getRandomValues(new Uint8Array(12));
  const sealed=await crypto.subtle.encrypt({name:'AES-GCM',iv,additionalData:Buffer.from('grant:'+name+':user:'+name+':subject')},key,Buffer.from('test'));
  const cipher=[iv,sealed].map(x=>Buffer.from(x).toString('base64url')).join('.');
  await db.prepare("INSERT INTO calendar_provider_grants VALUES(?,'user',?,'subject',?,?,1,1)").bind(name,name,name+'@example.test',cipher).run();
  await db.prepare("INSERT INTO calendar_watches VALUES(?,?,?,'resource',?,?)").bind(name,name,name,createHash('sha256').update(secret).digest('hex'),Date.now()+86400000).run();
 }
 const save=mode=>post(link.pathname+'/save',token,{mode,targets:Object.keys(data)});
 assert.equal((await save('decline')).status,409);
 assert.equal((await save('notify')).status,202);
 await drain();
 assert.equal((await (await state()).json()).mode,'notify');
 await db.prepare("DELETE FROM account_sessions WHERE session_id='mobile'").run();
 assert.equal((await state()).status,401);
 console.log('PASS single-use management, trial scope, activation and session revocation');
 async function notify(provider){
  const google=provider==='google';
  const response=await runtime.dispatchFetch(origin+'/calendar-sync/hooks/'+provider,{method:'POST',headers:google?{'X-Goog-Channel-ID':provider,'X-Goog-Channel-Token':secret,'X-Goog-Resource-ID':'resource'}:{'content-type':'application/json'},body:google?undefined:JSON.stringify({value:[{subscriptionId:provider,clientState:secret}]})});
  assert.equal(response.status,google?204:202);
  await drain();
 }
 async function drain(){
  for(let i=0;i<100;i++){
   const state=await db.prepare('SELECT failed,dirty,lease FROM calendar_protection').first();
   assert.equal(state.failed,0);
   if(!state.dirty&&!state.lease)return;
   await new Promise(r=>setTimeout(r,20));
  }
  assert.fail('did not drain');
 }
 for(const [source,target] of [['google','outlook'],['outlook','google']]){
  const time=n=>({dateTime:new Date(Date.now()+n*3600000).toISOString(),timeZone:'UTC'});
  for(const offset of [1,3]){
   const item={id:'demo',start:time(offset),end:time(offset+1),isOrganizer:true,showAs:'busy'};
   data[source]=[item];await notify(source);await notify(source);
   assert.equal(data[target].length,1);
   assert.equal(data[target][0].start.dateTime,item.start.dateTime);
  }
  data[source]=[];await notify(source);
  assert.deepEqual(data[target],[]);
  assert.equal((await db.prepare('SELECT count(*) n FROM calendar_sync_blocks').first()).n,0);
  console.log('PASS simulated',source,target,'create, repeat, move, cancel, no residual blocks');
 }
} finally{await runtime.dispose()}
