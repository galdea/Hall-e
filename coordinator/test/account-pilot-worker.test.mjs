import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { test } from 'node:test';
import worker from '../src/account-pilot-worker.mjs';
import accountWorker from '../src/account-worker.mjs';
import { openAccountDatabase } from '../test-support/account.mjs';
const origin = 'https://pilot.example.test';
function setup(t) {
  const db = openAccountDatabase(); t.after(() => db.close());
  const codes = new Map();
  const env = { ACCOUNT_DB:db, ACCOUNT_AUTH_SECRET:'fixture secret for the pilot account worker',
    ACCOUNT_PUBLIC_ORIGIN:origin, ACCOUNT_PILOT_OWNER:'owner@example.test', ACCOUNT_ALLOWED_EMAILS:'owner@example.test',
    ACCOUNT_GOOGLE_CLIENT_ID:'fixture.apps.googleusercontent.com', ACCOUNT_GOOGLE_CLIENT_SECRET:'fixture',
    ACCOUNT_SHARE_LINKS:'on', ACCOUNT_MCP:'on', ACCOUNT_CONTEXT_MCP:'on', ACCOUNT_CONTEXT_LLM_KEY:'fixture' };
  const fixture = {...env, ACCOUNT_RELAXED_LIMITS:'yes', ACCOUNT_ALLOWED_EMAILS:undefined,
    ACCOUNT_MAILER:{async fetch(_url, options) { const {email,code} = JSON.parse(options.body); codes.set(email,code); return new Response(null,{status:204}); }}};
  async function call(path, method='GET', body, token, target=worker, bindings=env) {
    const headers = new Headers(); if (token) headers.set('Authorization', `Bearer ${token}`);
    if (body !== undefined) headers.set('Content-Type','application/json');
    return target.fetch(new Request(origin+'/account/v1/'+path,{method,headers,body:body===undefined?undefined:JSON.stringify(body)}),bindings);
  }
  async function login(email) {
    const start = await call('auth/email/start','POST',{email},undefined,accountWorker,fixture);
    assert.equal(start.status,200); const {challengeId}=await start.json();
    const verify=await call('auth/email/verify','POST',{challengeId,code:codes.get(email)},undefined,accountWorker,fixture);
    assert.equal(verify.status,200); return verify.json();
  }
  return {env,db,call,login};
}
test('only owner-issued live invitations and memberships admit users', async t => {
  const {env,db,call,login}=setup(t);
  const owner=await login('owner@example.test'), member=await login('member@example.test'), outsider=await login('outsider@example.test');
  assert.equal((await call('auth/session','GET',undefined,member.token)).status,401);
  const project=randomUUID();
  assert.equal((await call(`projects/${project}`,'PUT',{baseRevision:0,name:'Atlas'},owner.token)).status,200);
  const create=email=>call(`context/projects/${project}/invitations`,'POST',{targetEmail:email},owner.token);
  const issued=await create('member@example.test'); assert.equal(issued.status,201,await issued.clone().text());
  const invite=await issued.json();
  assert.equal((await call('auth/session','GET',undefined,member.token)).status,200);
  assert.equal((await call('auth/session','GET',undefined,outsider.token)).status,401);
  assert.equal((await call('context/invitations/accept','POST',{token:invite.token},member.token)).status,200);
  for (const [status, grant, expected] of [['pending_approval',invite.invitationId,401],['active',randomUUID(),401],['active',invite.invitationId,200]]) {
    await db.prepare('UPDATE imba_project_memberships SET status=?,grant_id=? WHERE member_user_id=?').bind(status,grant,member.userId).run();
    assert.equal((await call('auth/session','GET',undefined,member.token)).status,expected);
  }
  const ownFeatures=(await (await call('auth/session','GET',undefined,owner.token)).json()).features;
  const memberFeatures=(await (await call('auth/session','GET',undefined,member.token)).json()).features;
  assert.equal(ownFeatures.mcp,true); assert.equal(memberFeatures.mcp,false); assert.equal(memberFeatures.shareLinks,false);
  assert.equal((await call(`context/projects/${project}/invitations`,'POST',{targetEmail:'outside@example.test'},member.token)).status,403);
  assert.equal((await call(`context/projects/${project}/memberships/${member.userId}`,'DELETE',undefined,owner.token)).status,200);
  assert.equal((await call('auth/session','GET',undefined,member.token)).status,401);
  env.ACCOUNT_ALLOWED_EMAILS='owner@example.test,outsider@example.test';
  assert.equal((await call('auth/methods')).status,503);
  assert.equal(await db.prepare('SELECT COUNT(*) n FROM account_recordings').first('n'),0);
});
test('seat limit is atomic for concurrent invitations; expiry frees seats and expired resend cannot reclaim one', async t => {
  const {call,login,db}=setup(t); const owner=await login('owner@example.test'); const project=randomUUID();
  assert.equal((await call(`projects/${project}`,'PUT',{baseRevision:0,name:'Atlas'},owner.token)).status,200);
  const create=email=>call(`context/projects/${project}/invitations`,'POST',{targetEmail:email},owner.token);
  let first;
  for(let i=0;i<18;i++) { const r=await create(`u${i}@example.test`); assert.equal(r.status,201); if (!i) first=await r.json(); }
  const results=await Promise.all([create('last1@example.test'),create('last2@example.test')]);
  assert.deepEqual(results.map(r=>r.status).sort(),[201,409]);
  assert.equal((await create('overflow@example.test')).status,409);
  await db.prepare('UPDATE imba_project_invitations SET expires_at=? WHERE id=?').bind(Date.now()-1,first.invitationId).run();
  assert.equal((await create('overflow@example.test')).status,201);
  assert.notEqual((await call(`context/projects/${project}/invitations/${first.invitationId}/resend`,'POST',{},owner.token)).status,200);
});

test('pilot seat allocation atomically admits one final invite, allows existing participants and rejects a twenty-first account', async t => {
  const {call,login}=setup(t); const owner=await login('owner@example.test'); const project=randomUUID();
  assert.equal((await call(`projects/${project}`,'PUT',{baseRevision:0,name:'Atlas'},owner.token)).status,200);
  const issue=email=>call(`context/projects/${project}/invitations`,'POST',{targetEmail:email},owner.token);
  let lastMember;
  for(let i=1;i<=18;i++) {
    const email=`pilot-${i}@example.test`, member=await login(email), invitationResponse=await issue(email);
    assert.equal(invitationResponse.status,201,await invitationResponse.clone().text());
    const invitation=await invitationResponse.json();
    assert.equal((await call('context/invitations/accept','POST',{token:invitation.token},member.token)).status,200);
    lastMember=member;
  }
  const finalInvites=await Promise.all([issue('pilot-19@example.test'),issue('pilot-20@example.test')]);
  assert.deepEqual(finalInvites.map(r=>r.status).sort(),[201,409]);
  const successfulInvite=await finalInvites.find(r=>r.status===201).json();
  const finalEmail=successfulInvite.targetEmail;
  lastMember=await login(finalEmail);
  assert.equal((await call('context/invitations/accept','POST',{token:successfulInvite.token},lastMember.token)).status,200);

  assert.equal((await call('auth/session','GET',undefined,owner.token)).status,200);
  assert.equal((await call('auth/session','GET',undefined,lastMember.token)).status,200);

  const secondProject=randomUUID();
  assert.equal((await call(`projects/${secondProject}`,'PUT',{baseRevision:0,name:'Second'},owner.token)).status,200);
  const duplicate=await call(`context/projects/${secondProject}/invitations`,'POST',{targetEmail:'pilot-1@example.test'},owner.token);
  assert.equal(duplicate.status,201,await duplicate.clone().text());

  const twentyFirst=await issue('pilot-21@example.test');
  assert.equal(twentyFirst.status,409,await twentyFirst.clone().text());
  assert.deepEqual(await twentyFirst.json(),{error:'pilot_seat_limit'});
  assert.equal((await call('auth/session','GET',undefined,owner.token)).status,200);
  assert.equal((await call('auth/session','GET',undefined,lastMember.token)).status,200);
});

test('pilot history follows each invitation across devices and revocation closes both sessions', async t => {
  const {call,login}=setup(t);
  const owner=await login('owner@example.test');
  const full=await login('history@example.test');
  const secondDevice=await login('history@example.test');
  const recent=await login('recent@example.test');
  const project={id:randomUUID(),name:'Imba'};
  const base='context/projects/'+project.id;
  async function checked(who,path,method='GET',body,status=[200,201]) {
    const response=await call(path,method,body,who.token);
    const value=await response.json();
    assert.ok(status.includes(response.status),method+' '+path+' '+response.status+' '+(value.error??''));
    return value;
  }
  await checked(owner,'projects/'+project.id,'PUT',{baseRevision:0,name:project.name});
  async function previousMeeting(day) {
    const meetingId=randomUUID(),recordingId=randomUUID();
    await checked(owner,'meetings/'+meetingId,'PUT',{title:'Fixture '+day,project,baseRevision:0,mutationId:randomUUID(),
      startAt:'2020-01-'+day+'T10:00:00.000Z',endAt:'2020-01-'+day+'T11:00:00.000Z'});
    await checked(owner,'meetings/'+meetingId+'/imports/'+recordingId,'PUT',{consent:true,transcript:'Fixture transcript '+day});
    return {meetingId,recordingId};
  }
  const visible=await previousMeeting('10'),hidden=await previousMeeting('11');
  await checked(owner,base+'/meetings/'+hidden.meetingId+'/visibility','PUT',{visibilityMode:'private_override'});
  await checked(owner,base+'/auto-share','PUT',{autoShareProjectMeetings:true});
  await checked(owner,base+'/meetings/'+visible.meetingId+'/share','PUT',{recordingId:visible.recordingId});
  const blocked=await checked(owner,base+'/meetings/'+hidden.meetingId+'/share','PUT',{recordingId:hidden.recordingId},[409]);
  assert.equal(blocked.error,'meeting_marked_private');
  for(const [user,targetEmail,access] of [[full,'history@example.test',{historicalScope:'full_project'}],[recent,'recent@example.test',{}]]) {
    await checked(user,'auth/session','GET',undefined,[401]);
    const invite=await checked(owner,base+'/invitations','POST',{targetEmail,...access});
    await checked(user,'context/invitations/accept','POST',{token:invite.token});
  }
  const shared=base+'/meetings/shared';
  const query='?ownerUserId='+owner.userId;
  for(const device of [full,secondDevice]) {
    assert.deepEqual((await checked(device,shared+query)).meetings.map(m=>m.meetingId),[visible.meetingId]);
    assert.match(JSON.stringify(await checked(device,shared+'/'+visible.meetingId+query)),/Fixture transcript 10/);
    await checked(device,shared+'/'+hidden.meetingId+query,'GET',undefined,[404,403]);
  }
  assert.deepEqual((await checked(recent,shared+query)).meetings,[]);
  await checked(recent,shared+'/'+visible.meetingId+query,'GET',undefined,[404,403]);
  await checked(owner,base+'/memberships/'+full.userId,'DELETE');
  for(const device of [full,secondDevice]) {
    await checked(device,shared+'/'+visible.meetingId+query,'GET',undefined,[401]);
  }
  await checked(recent,'auth/session');
});

test('four independent sessions share one text library and deletion revokes all four', async t => {
  const {call,login}=setup(t);
  const sessions=[];
  for (let i=0;i<4;i++) sessions.push(await login('owner@example.test'));
  assert.equal(new Set(sessions.map(s=>s.token)).size,4);
  assert.equal(new Set(sessions.map(s=>s.userId)).size,1);
  const project={id:randomUUID(),name:'Atlas'};
  const meeting=randomUUID(), recording=randomUUID();
  const transcript='Tomemos notas. We will meet again el miércoles.';
  const path='meetings/'+meeting;
  assert.equal((await call('projects/'+project.id,'PUT',{baseRevision:0,name:project.name},sessions[0].token)).status,200);
  assert.equal((await call(path,'PUT',{project,title:'Demo',baseRevision:0,mutationId:randomUUID(),
    startAt:'2026-12-12T15:00:00.000Z',endAt:'2026-12-12T15:15:00.000Z'},sessions[1].token)).status,200);
  const imported=await call(path+'/imports/'+recording,'PUT',{transcript,consent:true},sessions[2].token);
  assert.ok([200,201].includes(imported.status));
  for(const {token} of sessions) {
    const {features}=await (await call('auth/session','GET',undefined,token)).json();
    for(const key of ['audioStorage','audioDelivery','directCloudTranscription','meetingPhotos'])assert.equal(features[key],false);
    assert.equal(features.accountDeletion,true);
    const {projects}=await (await call('projects','GET',undefined,token)).json();
    assert.ok(projects.some(p=>p.id===project.id && p.name===project.name));
    const {meetings}=await (await call('meetings','GET',undefined,token)).json();
    assert.equal(meetings.length,1);
    assert.equal(meetings[0].id,meeting);
    assert.equal(meetings[0].project.id,project.id);
    const text=await call(path+'/recordings/'+recording+'/transcript','GET',undefined,token);
    assert.equal((await text.text()).trim(),transcript);
  }
  const deletion=await call('account/delete','POST',{confirmation:'DELETE'},sessions[3].token);
  assert.equal(deletion.status,202);
  assert.equal((await deletion.json()).status,'deleting');
  for(const {token} of sessions)assert.equal((await call('meetings','GET',undefined,token)).status,401);
});

test('calendar management is per active member, single-use, scoped and revocable',async t=>{
  const {env,db,login,call}=setup(t);
  const owner=await login('owner@example.test'), member=await login('member@example.test');
  const project=randomUUID();
  const launch=()=>call('calendar-sync/manage','POST',{},member.token);
  const web=(action,key,body={},site=origin)=>worker.fetch(new Request(origin+'/calendar-sync/manage/'+action,{
    method:'POST',headers:{Origin:site,'Content-Type':'application/json',Authorization:'Bearer '+key},body:JSON.stringify(body)
  }),env);
  assert.equal((await call('calendar-sync','GET',undefined,owner.token)).status,404);
  Object.assign(env,{CALENDAR_SYNC:'on',CALENDAR_TOKEN_ENCRYPTION_KEY:'A'.repeat(43)});
  await call('projects/'+project,'PUT',{baseRevision:0,name:'Atlas'},owner.token);
  const invite=await (await call('context/projects/'+project+'/invitations','POST',{targetEmail:'member@example.test'},owner.token)).json();
  assert.equal((await launch()).status,404);
  await call('context/invitations/accept','POST',{token:invite.token},member.token);
  await db.prepare("UPDATE imba_project_memberships SET status='active' WHERE member_user_id=?").bind(member.userId).run();
  env.CALENDAR_TRIAL_EVENTS='["fake"]';
  assert.equal((await launch()).status,404);
  delete env.CALENDAR_TRIAL_EVENTS;
  for(const id of ['one','two'])await db.prepare("INSERT INTO calendar_provider_grants VALUES(?,?,'google',?,?,'private',1,1)")
    .bind(id,owner.userId,id,id+'@example.test').run();
  const url=new URL((await (await launch()).json()).url);
  assert.equal(url.origin+url.pathname,origin+'/calendar-sync/manage');
  assert.match(url.hash,/^#[a-f0-9]{64}$/);
  const code=url.hash.slice(1);
  assert.equal((await web('exchange',code,{},'https://wrong.test')).status,403);
  assert.equal((await web('state',code)).status,401);
  const {token}=await (await web('exchange',code)).json();
  assert.equal((await web('exchange',code)).status,401);
  assert.equal((await call('auth/session','GET',undefined,token)).status,401);
  const state=await (await web('state',token)).json();
  assert.deepEqual(state.accounts,[]);
  assert.deepEqual(state.availableProviders,['google']);
  assert.equal((await web('save',token,{mode:'notify',targets:['one','two']})).status,400);
  const connect=await web('connect',token,{provider:'google'});
  assert.equal(new URL((await connect.json()).url).hostname,'accounts.google.com');
  await db.exec('UPDATE calendar_management SET expires_at=0');
  assert.equal((await web('state',token)).status,401);
  const fresh=async()=> (await (await web('exchange',new URL((await (await launch()).json()).url).hash.slice(1))).json()).token;
  const scoped=await fresh();
  await db.prepare("UPDATE imba_project_memberships SET status='pending_approval' WHERE member_user_id=?").bind(member.userId).run();
  assert.equal((await web('state',scoped)).status,401);
  await db.prepare("UPDATE imba_project_memberships SET status='active' WHERE member_user_id=?").bind(member.userId).run();
  await db.prepare('DELETE FROM account_sessions WHERE user_id=?').bind(member.userId).run();
  assert.equal((await web('state',scoped)).status,401);
});

test('standard account worker connects both providers from the browser and removes subscriptions',async t=>{
  const {env,login}=setup(t);
  const user=await login('owner@example.test');
  Object.assign(env,{CALENDAR_SYNC:'on',CALENDAR_TOKEN_ENCRYPTION_KEY:'A'.repeat(43),
    ACCOUNT_MICROSOFT_CLIENT_ID:'fixture',ACCOUNT_MICROSOFT_CLIENT_SECRET:'fixture'});
  const jobs=[],ctx={waitUntil:p=>jobs.push(p)};
  const post=(path,token,body={})=>accountWorker.fetch(new Request(origin+path,{method:'POST',
    headers:{Authorization:'Bearer '+token,Origin:origin,'Content-Type':'application/json'},body:JSON.stringify(body)}),env,ctx);
  const link=new URL((await (await post('/account/v1/calendar-sync/manage',user.token)).json()).url);
  const page=await accountWorker.fetch(new Request(link.origin+link.pathname),env,ctx);
  assert.match(page.headers.get('Content-Security-Policy'),/frame-ancestors 'none'/);
  const {token}=await (await post(link.pathname+'/exchange',link.hash.slice(1))).json();
  const request=(action,body)=>post(link.pathname+'/'+action,token,body);
  const state=async()=> (await request('state')).json();
  const original=globalThis.fetch, stopped=[];
  t.after(()=>{globalThis.fetch=original;});
  globalThis.fetch=async(input,init)=>{
    const u=new URL(input);
    if(u.pathname.endsWith('/token'))return Response.json({access_token:'access',refresh_token:'fixture-refresh',
      scope:u.hostname.includes('google')?'https://www.googleapis.com/auth/calendar.events':'Calendars.ReadWrite User.Read'});
    if(u.pathname.endsWith('/userinfo'))return Response.json({email_verified:true,sub:'google',email:'a@example.test'});
    if(u.pathname.endsWith('/me'))return Response.json({id:'ms',mail:'b@example.test'});
    if(u.pathname.endsWith('/watch'))return Response.json({...JSON.parse(init.body),resourceId:'google'});
    if(u.pathname.endsWith('/subscriptions'))return Response.json({...JSON.parse(init.body),id:'subscription'});
    if(u.pathname.endsWith('/events'))return Response.json({items:[]});
    if(u.pathname.endsWith('/calendarView'))return Response.json({value:[]});
    if(u.pathname.endsWith('/channels/stop')||u.pathname.endsWith('/subscriptions/subscription')){
      stopped.push(u.hostname);
      return new Response(null,{status:204});
    }
    throw Error('unexpected provider request');
  };
  for(const provider of ['google','outlook']){
    const auth=new URL((await (await request('connect',{provider})).json()).url);
    const callback=new URL(auth.searchParams.get('redirect_uri'));
    callback.searchParams.set('state',auth.searchParams.get('state'));
    callback.searchParams.set('code','fixture-code');
    assert.equal((await accountWorker.fetch(new Request(callback),env,ctx)).status,200);
  }
  const targets=(await state()).accounts.map(a=>a.id);
  assert.equal(targets.length,2);
  assert.equal((await request('save',{mode:'decline',targets})).status,409);
  assert.equal((await request('save',{mode:'notify',targets})).status,202);
  await Promise.all(jobs);
  const active=await state();
  assert.equal(active.mode,'notify');
  assert.equal(active.failed,false);
  assert.ok(active.lastSync);
  assert.equal((await request('save',{mode:'remove'})).status,202);
  await Promise.all(jobs);
  assert.equal((await state()).mode,'off');
  assert.equal(new Set(stopped).size,2);
});

test('pilot worker exposes public MCP OAuth metadata only when ACCOUNT_MCP is on while keeping private MCP routes owner-only', async t => {
  const { env } = setup(t);
  const resAuthServer = await worker.fetch(new Request(`${origin}/.well-known/oauth-authorization-server`), env);
  assert.equal(resAuthServer.status, 200);
  const meta = await resAuthServer.json();
  assert.equal(meta.issuer, origin);
  assert.deepEqual(meta.scopes_supported, ['context:read']);

  const resProtected = await worker.fetch(new Request(`${origin}/.well-known/oauth-protected-resource/mcp`), env);
  assert.equal(resProtected.status, 200);
  const resInfo = await resProtected.json();
  assert.equal(resInfo.resource, `${origin}/mcp`);

  const unauthClients = await worker.fetch(new Request(`${origin}/account/v1/mcp-clients`), env);
  assert.equal(unauthClients.status, 401);

  const unauthMcp = await worker.fetch(new Request(`${origin}/mcp`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: {} }),
  }), env);
  assert.equal(unauthMcp.status, 401);
  assert.match(unauthMcp.headers.get('WWW-Authenticate') || '', /resource_metadata="https:\/\/pilot\.example\.test\/\.well-known\/oauth-protected-resource\/mcp"/);

  const disabledEnv = { ...env };
  delete disabledEnv.ACCOUNT_MCP;
  const disabledMeta = await worker.fetch(new Request(`${origin}/.well-known/oauth-authorization-server`), disabledEnv);
  assert.equal(disabledMeta.status, 404);
});
