import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { readFileSync, readdirSync } from 'node:fs';
import { test } from 'node:test';
import worker from '../src/account-library-worker.mjs';
import { openAccountDatabase } from '../test-support/account.mjs';

const owner = 'owner@example.test';
const origin = 'https://library.example.test';
const template = JSON.parse(readFileSync(new URL('../wrangler.account.library.jsonc', import.meta.url), 'utf8')
  .replace(/^\s*\/\/.*$/gm, ''));

function library(t) {
  const db = openAccountDatabase();
  t.after(() => db.close());
  const messages = [];
  const env = {
    ...template.vars,
    ACCOUNT_DB: db, ACCOUNT_PUBLIC_ORIGIN: origin, ACCOUNT_ALLOWED_EMAILS: owner,
    ACCOUNT_AUTH_SECRET: 'only a fixture key for these temporary databases',
    ACCOUNT_MAIL_FROM: 'codes@example.test',
    ACCOUNT_CODE_EMAIL: { async send(message) { messages.push(message); return { messageId: 'fixture' }; } },
  };
  function request(path, method = 'GET', body, token) {
    const headers = new Headers();
    if (token) headers.set('authorization', 'Bearer ' + token);
    if (body !== undefined) headers.set('content-type', 'application/json');
    return worker.fetch(new Request(origin + '/account/v1/' + path, {
      method, headers, body: body === undefined ? undefined : JSON.stringify(body),
    }), env);
  }
  async function signIn(email = owner) {
    const started = await request('auth/email/start', 'POST', { email });
    assert.equal(started.status, 200);
    const { challengeId } = await started.json();
    assert.deepEqual(messages.at(-1).to, [email]);
    const code = messages.at(-1).text.match(/\b\d{8}\b/)[0];
    const verified = await request('auth/email/verify', 'POST', { challengeId, code });
    assert.equal(verified.status, 200);
    return verified.json();
  }
  return { env, request, messages, signIn, db };
}

test('the Free library template uses only D1 and leaves sign-in closed without one real owner', async t => {
  assert.deepEqual(template.d1_databases.map(db => db.binding), ['ACCOUNT_DB']);
  assert.equal(template.main, 'src/account-library-worker.mjs');
  assert.equal(template.vars.ACCOUNT_ALLOWED_EMAILS, '');
  for (const binding of ['r2_buckets', 'ai', 'services']) assert.equal(template[binding], undefined);
  assert.deepEqual(template.triggers.crons, ['13 * * * *']);
  const { env, request, messages } = library(t);
  Object.assign(env, { ACCOUNT_ENROLLMENT: 'verified-public', ACCOUNT_RELAXED_LIMITS: 'yes',
    ACCOUNT_MAILER: { async fetch() { throw new Error('Unexpected testing mailbox access'); } },
    ACCOUNT_RESEND_KEY: 'fixture-value-must-be-ignored' });
  for (const roster of ['', undefined, 'not an address', 'someone@placeholder.invalid', owner + ',other@example.test']) {
    env.ACCOUNT_ALLOWED_EMAILS = roster;
    assert.deepEqual(await (await request('auth/methods')).json(), { google: false, email: false });
    assert.equal((await request('auth/email/start', 'POST', { email: owner })).status, 503);
  }
  env.ACCOUNT_ALLOWED_EMAILS = owner;
  env.ACCOUNT_MAIL_FROM = 'sender@placeholder.invalid';
  assert.deepEqual(await (await request('auth/methods')).json(), { google: false, email: false });
  env.ACCOUNT_MAIL_FROM = 'codes@example.test';
  delete env.ACCOUNT_CODE_EMAIL;
  assert.deepEqual(await (await request('auth/methods')).json(), { google: false, email: false });
  assert.equal((await request('auth/email/start', 'POST', { email: owner })).status, 503);
  env.ACCOUNT_GOOGLE_CLIENT_ID = 'fixture.apps.googleusercontent.com';
  env.ACCOUNT_GOOGLE_CLIENT_SECRET = 'fixture';
  assert.deepEqual(await (await request('auth/methods')).json(), { google: true, email: false });
  assert.equal(messages.length, 0);
});

test('library housekeeping removes an expired draft and its chunks while retaining a live upload', async t => {
  const { db, signIn } = library(t);
  const { userId } = await signIn();
  for (const [id, expiry] of [['expired', Date.now() - 1000], ['live', Date.now() + 60000]]) {
    await db.prepare(`INSERT INTO account_archive_uploads
      (user_id,id,upload_id,generation,manifest,reserved_bytes,expires_at,progress)
      VALUES(?,?,'test','fixture','{}',1,?,'{}')`).bind(userId,id,expiry).run();
    await db.prepare(`INSERT INTO account_archive_upload_chunks
      (user_id,id,generation,part,type,form,form_part,content) VALUES(?,?,'fixture',0,'text','text',0,'x')`)
      .bind(userId,id).run();
  }
  await worker.scheduled({}, { ACCOUNT_DB: db });
  assert.deepEqual((await db.prepare('SELECT id FROM account_archive_uploads').all()).results.map(r => r.id), ['live']);
  assert.deepEqual((await db.prepare('SELECT id FROM account_archive_upload_chunks').all()).results.map(r => r.id), ['live']);
});

test('Mac archive and Android import each reach the other session; audio is unavailable to both', async t => {
  const { env, request, signIn, db } = library(t);
  const desktop = await signIn(), phone = await signIn();
  assert.equal(desktop.userId, phone.userId);
  assert.notEqual(desktop.token, phone.token);
  const { features } = await (await request('auth/session', 'GET', undefined, phone.token)).json();
  assert.deepEqual(features, { accountDeletion: true, lazyTranscripts: true, transcriptArchive: true, transcriptArchiveChunks: true, transcriptImportQuota: true,
    projectSync: true, scheduleProtection: true, recordingDelete: false, audioStorage: false });
  Object.defineProperty(env, 'ACCOUNT_AUDIO', { get() { throw new Error('Unexpected R2 binding access'); } });
  env.ACCOUNT_ENABLE_TRANSCRIPTION = 'yes';
  const id = randomUUID();
  const recording = 'meetings/' + id + '/recordings/' + id;
  const text = 'Locally completed transcript with accents: reunión.';
  const structure = JSON.stringify({ version: 1, localeUsed: 'es-CL',
    segments: [{ start: 0, duration: 1, text, track: 'microphone' }] });
  const archive = { title: 'Synthetic capture', startAt: '2026-01-01T16:00:00Z',
    endAt: '2026-01-01T16:02:00Z', consent: true, transcript: text, structuredTranscript: structure };
  const created = await request('transcript-archive/' + id, 'PUT', archive, desktop.token);
  assert.equal(created.status, 200);
  const receipt = await created.json();
  assert.equal(receipt.recordingId, id);
  assert.deepEqual(await (await request('transcript-archive/' + id, 'PUT', archive, desktop.token)).json(), receipt);
  const list = await (await request('meetings?transcripts=lazy', 'GET', undefined, phone.token)).json();
  assert.equal(list.meetings[0].recordings[0].source, 'mac-archive');
  assert.equal(await (await request(recording + '/transcript', 'GET', undefined, phone.token)).text(), text);
  assert.equal(await (await request(recording + '/transcript-structure', 'GET', undefined, phone.token)).text(), structure);
  const imported = randomUUID(), phoneText = 'Local phone transcript';
  const upload = await request('meetings/' + id + '/imports/' + imported, 'PUT',
    { consent: true, transcript: phoneText }, phone.token);
  assert.equal(upload.status, 200);
  assert.equal(await (await request('meetings/' + id + '/recordings/' + imported + '/transcript',
    'GET', undefined, desktop.token)).text(), phoneText);

  env.ACCOUNT_ALLOWED_EMAILS = 'different@example.test';
  assert.equal((await request(recording + '/transcript', 'GET', undefined, desktop.token)).status, 401);
  env.ACCOUNT_ALLOWED_EMAILS = owner;
  for (const [path, method] of [[recording, 'PUT'], [recording + '/parts/0', 'PUT'],
    [recording + '/complete', 'POST'], [recording + '/audio', 'GET'], [recording, 'DELETE']]) {
    const blocked = await request(path, method, undefined, phone.token);
    assert.equal(blocked.status, 403);
    assert.deepEqual(await blocked.json(), { error: 'audio_storage_unavailable' });
  }
  assert.equal(await db.prepare('SELECT COUNT(*) AS n FROM account_recordings').first('n'), 0);
  assert.equal((await request('account/delete', 'POST', { confirmation: 'DELETE' }, desktop.token)).status, 202);
  assert.equal((await request('auth/session', 'GET', undefined, phone.token)).status, 401);
  assert.equal(await db.prepare('SELECT COUNT(*) AS n FROM account_transcript_archive_chunks').first('n'), 0);
  assert.equal(await db.prepare('SELECT COUNT(*) AS n FROM account_transcript_imports').first('n'), 0);
});

const quotaArchive = { consent:true, title:'Synthetic recording', startAt:'2026-07-03T11:00:00Z',
  endAt:'2026-07-03T11:01:00Z' };

async function quotaClient(request, token) {
  const meeting = randomUUID();
  const created = await request('meetings/'+meeting, 'PUT', { mutationId:randomUUID(), baseRevision:0, kind:'capture',
    startAt:quotaArchive.startAt, endAt:quotaArchive.endAt, title:'Synthetic phone capture' }, token);
  assert.equal(created.status,200);
  const api = (path, method, body) => request(path,method,body,token);
  const imported = (id, transcript) => api('meetings/'+meeting+'/imports/'+id,'PUT',{consent:true,transcript});
  const archive = (id, transcript, previous) => api('transcript-archive/'+id,'PUT',{...quotaArchive,transcript,previous});
  const stage = async (id, text, previous) => {
    const hash = value => createHash('sha256').update(value).digest('hex');
    const sha256 = hash(text);
    const path = 'transcript-archive/'+id+'/uploads/'+hash([sha256,'',previous?.sha256 ?? '',''].join(':'));
    const begin = () => api(path,'PUT',{...quotaArchive,parts:1,bytes:Buffer.byteLength(text),sha256,previous});
    const part = () => api(path+'/parts/0','PUT',{type:'text',data:text});
    const commit = () => api(path+'/commit','POST',{});
    return {begin,part,commit,cancel:() => api(path,'DELETE')};
  };
  return {meeting,api,imported,archive,stage};
}

async function quotaExceeded(response) {
  assert.equal(response.status,507);
  assert.deepEqual(await response.json(),{error:'archive_quota'});
}

test('Free owner cap combines Unicode phone imports and archive publications in either order and preserves retry receipts', async t => {
  const {env,request,signIn,db} = library(t);
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER=6;
  const {token,userId}=await signIn();
  const {meeting,api,imported,archive}=await quotaClient(request,token);
  const usage=()=>db.prepare('SELECT bytes FROM account_transcript_usage WHERE user_id=?').bind(userId).first('bytes');
  const phone=randomUUID(), mac=randomUUID();
  assert.equal((await imported(phone,'é🙂')).status,200);
  await quotaExceeded(await archive(mac,'x'));
  assert.equal((await imported(phone,'é🙂')).status,200);
  assert.equal((await imported(phone,'different')).status,409);
  assert.equal(await usage(),6);
  assert.equal((await api('meetings/'+meeting+'/imports/'+phone,'DELETE')).status,204);
  assert.equal((await imported(phone,'é🙂')).status,410);
  assert.equal(await usage(),0);
  const published=await archive(mac,'abc');
  assert.equal(published.status,200);
  const macReceipt=await published.json();
  const next=randomUUID();
  assert.equal((await imported(next,'abc')).status,200);
  assert.equal(await usage(),6);
  assert.deepEqual(await (await archive(mac,'abc')).json(),macReceipt);
  assert.equal((await imported(next,'abc')).status,200);
  await quotaExceeded(await imported(randomUUID(),'x'));
  await quotaExceeded(await archive(mac,'abcd',{sha256:macReceipt.sha256}));
  // Removing the parent purges its phone imports and frees only those bytes. A deleted archive cannot be resurrected.
  assert.equal((await api('meetings/'+meeting,'PUT',{mutationId:randomUUID(),baseRevision:1,deleted:true})).status,200);
  assert.equal(await usage(),3);
  assert.equal((await imported(next,'abc')).status,404);
  assert.equal((await api('meetings/'+mac+'/imports/'+mac,'DELETE')).status,204);
  assert.equal((await archive(mac,'abc')).status,410);
  assert.equal(await usage(),0);
});

test('Free imports, reservations and archive writes share one atomic owner budget, including concurrent requests', async t => {
  const {env,request,signIn,db}=library(t);
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER=10;
  const {token,userId}=await signIn();
  const {api,meeting,imported,archive,stage}=await quotaClient(request,token);
  const id=randomUUID(), phone=randomUUID();
  const draft=await stage(id,'1234567');
  assert.equal((await draft.begin()).status,200);
  await quotaExceeded(await imported(phone,'abcd'));
  await quotaExceeded(await archive(randomUUID(),'abcd'));
  await quotaExceeded(await (await stage(randomUUID(),'abcd')).begin());
  assert.equal((await imported(phone,'abc')).status,200);
  assert.equal((await draft.begin()).status,200);
  assert.equal((await draft.part()).status,200);
  const first=await draft.commit();
  assert.equal(first.status,200);
  const receipt=await first.json();
  assert.deepEqual(await (await draft.commit()).json(),receipt);
  const replace=await stage(id,'7654321',{sha256:receipt.sha256});
  assert.equal((await replace.begin()).status,200);
  assert.equal((await replace.part()).status,200);
  assert.equal((await replace.commit()).status,200);
  assert.equal((await api('meetings/'+id+'/imports/'+id,'DELETE')).status,204);
  const abandoned=await stage(randomUUID(),'1234567');
  assert.equal((await abandoned.begin()).status,200);
  await quotaExceeded(await imported(randomUUID(),'z'));
  await db.prepare('UPDATE account_archive_uploads SET expires_at=0 WHERE user_id=?').bind(userId).run();
  const racers=await Promise.all([imported(randomUUID(),'1234567'),archive(randomUUID(),'1234567')]);
  assert.deepEqual(racers.map(r=>r.status).sort(),[200,507]);
  assert.equal(await db.prepare('SELECT bytes FROM account_transcript_usage WHERE user_id=?').bind(userId).first('bytes'),10);
  assert.equal((await api('meetings/'+meeting+'/imports/'+phone,'DELETE')).status,204);
  const cancelled=await stage(randomUUID(),'abc');
  assert.equal((await cancelled.begin()).status,200);
  assert.equal((await cancelled.cancel()).status,204);
  assert.equal((await imported(randomUUID(),'abc')).status,200);
});

test('two owners can fill the same quota and reuse the same import ID independently', async t => {
  const {env,request,signIn,db}=library(t);
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER=4;
  const first=await signIn();
  const phone=await quotaClient(request,first.token);
  const id=randomUUID();
  assert.equal((await phone.imported(id,'AAAA')).status,200);
  const other='other@example.test';
  env.ACCOUNT_ALLOWED_EMAILS=other;
  const second=await signIn(other);
  const another=await quotaClient(request,second.token);
  assert.equal((await another.imported(id,'BBBB')).status,200);
  await quotaExceeded(await another.archive(randomUUID(),'x'));
  assert.equal((await another.api('meetings/'+phone.meeting+'/imports/'+id,'DELETE')).status,404);
  assert.equal((await another.api('account/delete','POST',{confirmation:'DELETE'})).status,202);
  assert.equal(await db.prepare('SELECT COUNT(*) AS n FROM account_transcript_usage WHERE user_id=?').bind(second.userId).first('n'),0);
  env.ACCOUNT_ALLOWED_EMAILS=owner;
  assert.equal(await (await phone.api('meetings/'+phone.meeting+'/recordings/'+id+'/transcript','GET')).text(),'AAAA');
  assert.equal((await phone.imported(id,'AAAA')).status,200);
  await quotaExceeded(await phone.imported(randomUUID(),'x'));
});

test('usage migration backfills historical imports and both archive forms once and preserves legacy rows', async t => {
  const db=openAccountDatabase(':memory:',{migrate:false});
  t.after(()=>db.close());
  const coordinator = new URL('../', import.meta.url);
  const migration='account-usage.sql';
  for (const name of readdirSync(coordinator).filter(n => /^account.*\.sql$/.test(n) && n!==migration).sort()) {
    await db.exec(readFileSync(new URL(name,coordinator),'utf8'));
  }
  for (const owner of ['first','second']) {
    await db.prepare('INSERT INTO account_users VALUES(?)').bind(owner).run();
    await db.prepare("INSERT INTO account_meetings VALUES(?,'one','Historical','start','end',1,0,'mutation')").bind(owner).run();
  }
  await db.exec(`INSERT INTO account_transcript_archives
    (user_id,id,publication,sha256,bytes,structured_bytes) VALUES('first','one','pub','digest',3,9);
    INSERT INTO account_transcript_imports VALUES('first','phone','one','á🙂'),('first','removed','one',NULL),
      ('second','phone','one','b')`);
  const apply=()=>db.exec(readFileSync(new URL(migration,coordinator),'utf8'));
  const used=async id=>db.prepare('SELECT bytes FROM account_transcript_usage WHERE user_id=?').bind(id).first('bytes');
  await apply();
  assert.equal(await used('first'),18);
  assert.equal(await used('second'),1);
  await db.exec("UPDATE account_transcript_imports SET transcript=NULL WHERE user_id='first' AND id='phone'");
  await apply();
  assert.equal(await used('first'),12);
  await db.exec("UPDATE account_meetings SET deleted=1 WHERE user_id='first' AND id='one'");
  assert.equal(await used('first'),0);
  assert.equal(await used('second'),1);
  assert.deepEqual((await db.prepare('PRAGMA foreign_key_check').all()).results,[]);
});
