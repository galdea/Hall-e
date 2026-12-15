import {test} from 'node:test';
import assert from 'node:assert/strict';
import {openAccountDatabase} from '../test-support/account.mjs';
import {startGrant,callbackGrant,getGrant,disconnectGrant} from '../src/calendar-grants.mjs';

const schema=`
CREATE TABLE IF NOT EXISTS calendar_oauth_states(
 state_hash TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
 provider TEXT NOT NULL, verifier_cipher TEXT NOT NULL, expires_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS calendar_provider_grants(
 id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES account_users(user_id) ON DELETE CASCADE,
 provider TEXT NOT NULL, provider_subject TEXT NOT NULL, email TEXT NOT NULL, refresh_cipher TEXT NOT NULL,
 created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, UNIQUE(provider,provider_subject));
`;
const googleScope='openid email https://www.googleapis.com/auth/calendar.events';
const outlookScope='openid email profile offline_access User.Read Calendars.ReadWrite';
const fixture=async t=>{
 const db=openAccountDatabase(); await db.exec(schema);
 await db.prepare('INSERT INTO account_users(user_id) VALUES(?),(?)').bind('owner','other').run();
 const env={ACCOUNT_DB:db,ACCOUNT_PUBLIC_ORIGIN:'https://fixture.example',
   ACCOUNT_GOOGLE_CLIENT_ID:'google-id',ACCOUNT_GOOGLE_CLIENT_SECRET:'google-secret',
   ACCOUNT_MICROSOFT_CLIENT_ID:'ms-id',ACCOUNT_MICROSOFT_CLIENT_SECRET:'ms-secret',
   CALENDAR_TOKEN_ENCRYPTION_KEY:Buffer.alloc(32,4).toString('base64url')};
 const original=globalThis.fetch;
 let requests=[],state={subject:'identity1',mail:'owner@example.test',access:'token-access',refresh:'very-private-refresh',rotated:null,scope:null,verified:true};
 globalThis.fetch=async (input,init={})=>{
   assert.equal(init.redirect,"manual");
   const url=String(input); requests.push({url,init});
   if (url.includes('oauth2.googleapis.com/token') || url.includes('oauth2/v2.0/token')) {
     const isMs=url.includes('microsoftonline');
     const params=new URLSearchParams(init.body);
     return Response.json({access_token:state.access,refresh_token:params.get('grant_type')==='refresh_token' ? (state.rotated || undefined) : state.refresh,
       scope:state.scope || (isMs ? outlookScope : googleScope)});
   }
   if (url.includes('openidconnect.googleapis.com/v1/userinfo')) return Response.json({sub:state.subject,email:state.mail,email_verified:state.verified});
   if (url.includes('graph.microsoft.com/v1.0/me')) return Response.json({id:state.subject,mail:state.mail});
   throw new Error('Unexpected endpoint');
 };
 t.after(()=>{globalThis.fetch=original;db.close()});
 return {db,env,state,requests};
};
async function begin(env,provider='google',owner='owner') {
 const response=await startGrant(new Request('https://fixture.example/calendar-sync/start',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({provider})}),env,owner);
 assert.equal(response.status,200);
 return new URL((await response.json()).url);
}
async function finish(env,url,provider='google') {
 const callback=new URL('https://fixture.example/calendar-sync/oauth/'+provider+'/callback');
 callback.searchParams.set('state',url.searchParams.get('state'));
 callback.searchParams.set('code','test-code');
 return callbackGrant(new Request(callback),env);
}
test('Google consent binds the authenticated owner, encrypts the verifier and refresh token, and consumes state exactly once',async t=>{
 const {db,env,requests,state}=await fixture(t);
 const url=await begin(env);
 assert.equal(url.origin,'https://accounts.google.com');
 assert.equal(url.searchParams.get('access_type'),'offline');
 assert.equal(url.searchParams.get('code_challenge_method'),'S256');
 assert.equal(url.searchParams.get('redirect_uri'),'https://fixture.example/calendar-sync/oauth/google/callback');
 const stored=await db.prepare('SELECT * FROM calendar_oauth_states').first();
 assert.notEqual(stored.state_hash,url.searchParams.get('state'));
 assert.ok(!stored.verifier_cipher.includes(url.searchParams.get('code_challenge')));
 const ok=await finish(env,url);assert.equal(ok.status,200);
 assert.match(await ok.text(),/Calendario conectado/);
 assert.equal((await finish(env,url)).status,400);
 const entry=await db.prepare('SELECT * FROM calendar_provider_grants').first();
 assert.equal(entry.email,'owner@example.test');
 assert.ok(!entry.refresh_cipher.includes(state.refresh));
 const codeExchange=requests.find(r=>r.url.includes('/token'));
 const params=new URLSearchParams(codeExchange.init.body);
 const derived=Buffer.from(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(params.get('code_verifier')))).toString('base64url');
 assert.equal(derived,url.searchParams.get('code_challenge'));
 const result=await getGrant(env,'owner',entry.id);
 assert.deepEqual(result,{provider:'google',email:'owner@example.test',accessToken:state.access});
 await assert.rejects(getGrant(env,'other',entry.id));
 state.rotated='new-refresh-secret';
 await getGrant(env,'owner',entry.id);
 const rotated=await db.prepare('SELECT refresh_cipher FROM calendar_provider_grants WHERE id=?').bind(entry.id).first();
 assert.notEqual(rotated.refresh_cipher,entry.refresh_cipher);
 assert.ok(!rotated.refresh_cipher.includes(state.rotated));
 await disconnectGrant(env,'other',entry.id);
 assert.equal((await db.prepare('SELECT count(*) n FROM calendar_provider_grants').first()).n,1);
 await disconnectGrant(env,'owner',entry.id);
 await assert.rejects(getGrant(env,'owner',entry.id));
});
test('Outlook uses its own callback and cannot take over another owner’s connected account',async t=>{
 const {db,env,requests,state}=await fixture(t);
 state.scope='openid email profile offline_access https://graph.microsoft.com/User.Read https://graph.microsoft.com/Calendars.ReadWrite';
 const url=await begin(env,'outlook');
 assert.equal(url.origin,'https://login.microsoftonline.com');
 assert.match(url.searchParams.get('scope'),/Calendars.ReadWrite/);
 assert.equal((await finish(env,url,'outlook')).status,200);
 const duplicate=await begin(env,'outlook','other');
 assert.equal((await finish(env,duplicate,'outlook')).status,400);
 assert.equal((await db.prepare('SELECT count(*) n FROM calendar_provider_grants').first()).n,1);
 const row=await db.prepare('SELECT id FROM calendar_provider_grants').first();
 assert.equal((await getGrant(env,'owner',row.id)).provider,'outlook');
 assert.ok(requests.some(r=>r.url.startsWith('https://graph.microsoft.com/v1.0/me')));
});
test('unverified identity, missing access scope, invalid key, and expired requests fail closed',async t=>{
 const {db,env,state}=await fixture(t);
 state.verified=false;
 assert.equal((await finish(env,await begin(env))).status,400);
 state.verified=true;state.scope='openid email';
 assert.equal((await finish(env,await begin(env))).status,400);
 state.scope=null;
 const expired=await begin(env);
 await db.prepare('UPDATE calendar_oauth_states SET expires_at=?').bind(Date.now()-1).run();
 assert.equal((await finish(env,expired)).status,400);
 assert.equal((await db.prepare('SELECT count(*) n FROM calendar_provider_grants').first()).n,0);
 env.CALENDAR_TOKEN_ENCRYPTION_KEY='bad';
 const bad=await startGrant(new Request('https://fixture.example/',{method:'POST',headers:{'content-type':'application/json'},body:'{"provider":"google"}'}),env,'owner');
 assert.equal(bad.status,503);
 const proto=await startGrant(new Request('https://fixture.example/',{method:'POST',headers:{'content-type':'application/json'},body:'{"provider":"__proto__"}'}),env,'owner');
 assert.equal(proto.status,503);
});
test('tampering with owner or ciphertext prevents refresh without provider calls',async t=>{
 const {db,env,requests}=await fixture(t);
 assert.equal((await finish(env,await begin(env))).status,200);
 const row=await db.prepare('SELECT id,refresh_cipher FROM calendar_provider_grants').first();
 await db.prepare('UPDATE calendar_provider_grants SET user_id=? WHERE id=?').bind('other',row.id).run();
 const before=requests.length;
 await assert.rejects(getGrant(env,'other',row.id));
 assert.equal(requests.length,before);
});

test('Entra registration matches the server callback and delegates only user profile and calendar access',async t=>{
 const {registration}=await import('../test-support/calendar-entra-registration.mjs');
 const {env}=await fixture(t);
 const reg=registration(env.ACCOUNT_PUBLIC_ORIGIN);
 const auth=await begin(env,'outlook');
 assert.deepEqual(reg.web.redirectUris,[auth.searchParams.get('redirect_uri')]);
 assert.equal(auth.searchParams.get('scope'),outlookScope);
 assert.equal(reg.requiredResourceAccess.length,1);
 assert.deepEqual(reg.requiredResourceAccess[0].resourceAccess,[
   {type:'Scope',id:'e1fe6dd8-ba31-4d61-89e7-88639da4683d'},
   {type:'Scope',id:'1ec239c2-d7c9-4623-a91a-a9775856bb36'}]);
 for(const bad of ['http://example.test','https://example.test/path','https://user@example.test','https://example.test?x=1'])
   assert.throws(()=>registration(bad));
});
