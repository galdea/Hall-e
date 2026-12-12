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
