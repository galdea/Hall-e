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
    assert.deepEqual(await (await request('auth/methods')).json(), { google: false, microsoft: false, email: false });
    assert.equal((await request('auth/email/start', 'POST', { email: owner })).status, 503);
  }
  env.ACCOUNT_ALLOWED_EMAILS = owner;
  env.ACCOUNT_MAIL_FROM = 'sender@placeholder.invalid';
  assert.deepEqual(await (await request('auth/methods')).json(), { google: false, microsoft: false, email: false });
  env.ACCOUNT_MAIL_FROM = 'codes@example.test';
  delete env.ACCOUNT_CODE_EMAIL;
  assert.deepEqual(await (await request('auth/methods')).json(), { google: false, microsoft: false, email: false });
  assert.equal((await request('auth/email/start', 'POST', { email: owner })).status, 503);
  env.ACCOUNT_GOOGLE_CLIENT_ID = 'fixture.apps.googleusercontent.com';
  env.ACCOUNT_GOOGLE_CLIENT_SECRET = 'fixture';
  assert.deepEqual(await (await request('auth/methods')).json(), { google: true, microsoft: false, email: false });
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
  assert.deepEqual(features, { accountDeletion: true, lazyTranscripts: true, transcriptArchive: true, transcriptArchiveChunks: true, transcriptImportQuota: true, transcriptImportChunks: true,
    projectSync: true, scheduleProtection: true, scheduleConflictOverride: true, recordingDelete: false, audioStorage: false, recordingProviders: [], audioDelivery: false, recordingRequeue: false, shareLinks: false, mcp: false, mcpOAuth: false, meetingPhotos: false,
    directCloudTranscription: false, sharedProjects: false, idempotentInvitations: false });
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
    [recording + '/complete', 'POST'], [recording + '/delivered', 'POST'], [recording + '/requeue', 'POST'],
    [recording + '/audio', 'GET'], [recording, 'DELETE']]) {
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

function phoneUpload(api, meetingId, recordingId, parts) {
  const hash = createHash('sha256');
  for (const part of parts) hash.update(part);
  const sha256 = hash.digest('hex');
  const bytes = parts.reduce((total, part) => total + Buffer.byteLength(part), 0);
  const imported = 'meetings/' + meetingId + '/imports/' + recordingId;
  const path = imported + '/uploads/' + sha256;
  const receipt = {meetingId, recordingId, sha256, bytes};
  return {
    receipt, imported, path,
    begin: (changes = {}) => api(path, 'PUT', {consent:true, sha256, bytes, parts:parts.length, ...changes}),
    part: (index, data = parts[index]) => api(path+'/parts/'+index, 'PUT', {type:'text', data}),
    commit: () => api(path+'/commit','POST',{}),
    remove: () => api(imported,'DELETE'),
  };
}

async function checkedJson(response) {
  assert.equal(response.status, 200, response.ok ? undefined : await response.text());
  return response.json();
}

test('two sessions resume an 8 MiB phone document, publish it once and read the exact bytes through the lazy transcript route', async t => {
  const {env, request, signIn, db} = library(t);
  const phone = await signIn(), desktop = await signIn();
  const {meeting, api, imported} = await quotaClient(request, phone.token);
  const mac = (path, method, body) => request(path,method,body,desktop.token);
  const legacyId = randomUUID(), recordingId = meeting, partSize = 64*1024;
  await checkedJson(await imported(legacyId,'an older small import'));
  const snapshot = () => mac('meetings?transcripts=lazy', 'GET').then(checkedJson);
  const original = await snapshot();
  // Use all 256 permitted parts and include a full 64 KiB part. The three custom sizes sum to 96 KiB.
  const parts = Array.from({length:256},(_,index) => {
    const size = [partSize, 32*1024-32, 32][index] ?? 32*1024;
    const prefix = 'é'+index+(index === 17 ? '\u0000' : ' ');
    return prefix+'x'.repeat(size-Buffer.byteLength(prefix)-4)+'🙂';
  });
  const fromPhone = phoneUpload(api,meeting,recordingId,parts);
  const fromMac = phoneUpload(mac,meeting,recordingId,parts);
  const raw = 'meetings/'+meeting+'/recordings/'+recordingId+'/transcript';
  assert.equal(fromPhone.receipt.bytes,8*1024*1024);
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER = fromPhone.receipt.bytes+Buffer.byteLength('an older small import');
  assert.equal((await fromPhone.begin({consent:false})).status,400);
  assert.ok([400,413].includes((await fromPhone.begin({bytes:fromPhone.receipt.bytes+1})).status));
  assert.deepEqual(await checkedJson(await fromPhone.begin()), {nextPart:0});
  assert.equal((await fromMac.commit()).status,409);
  assert.equal((await fromMac.part(1)).status,409);
  assert.equal((await fromPhone.part(0,'a'.repeat(partSize)+'é')).status,413);
  for (const reply of await Promise.all([fromPhone.part(0),fromMac.part(0)])) {
    assert.deepEqual(await checkedJson(reply),{nextPart:1});
  }
  assert.equal((await fromMac.part(0,'other')).status,409);
  assert.deepEqual(await checkedJson(await fromMac.begin()), {nextPart:1});
  assert.deepEqual(await snapshot(),original);
  assert.equal((await mac(raw,'GET')).status,404);
  for (let i=1;i<parts.length;i++) assert.deepEqual(await checkedJson(await fromMac.part(i)), {nextPart:i+1});
  assert.deepEqual(await snapshot(),original);
  for (const result of await Promise.all([fromPhone.commit(),fromMac.commit()])) {
    assert.deepEqual(await checkedJson(result),fromPhone.receipt);
  }
  assert.deepEqual(await checkedJson(await fromMac.begin()),fromPhone.receipt);
  await quotaExceeded(await imported(randomUUID(),'x'));
  const after = await snapshot();
  assert.notEqual(after.version,original.version);
  const records = after.meetings.find(row=>row.id===meeting).recordings;
  assert.equal(records.length,2);
  const doc = records.find(row=>row.id===recordingId);
  assert.equal(doc.source,'local-import');
  assert.equal(doc.transcriptAvailable,true);
  assert.equal(doc.transcriptBytes,fromPhone.receipt.bytes);
  assert.ok(!doc.transcript);
  assert.equal(await (await mac('meetings/'+meeting+'/recordings/'+legacyId+'/transcript','GET')).text(),'an older small import');
  const oldClient = await checkedJson(await mac('meetings','GET'));
  assert.ok(!oldClient.meetings[0].recordings.find(row=>row.id===recordingId).transcript);
  // Count D1 reads through the public route, including authentication, the native archive
  // lookup (recordingId === meeting), document metadata and the streamed page bindings.
  let reads = 0;
  const prepare = db.prepare;
  const counter = t.mock.method(db,'prepare',query => {
    const stmt = prepare(query);
    return {...stmt, bind(...args) { reads++; return stmt.bind(...args); }};
  });
  const content = await mac(raw,'GET');
  assert.equal(content.status,200);
  const bytes = Buffer.from(await content.arrayBuffer());
  counter.mock.restore();
  assert.equal(reads, 19);
  assert.equal(bytes.length,fromPhone.receipt.bytes);
  assert.equal(createHash('sha256').update(bytes).digest('hex'),fromPhone.receipt.sha256);
  assert.equal(await db.prepare('SELECT bytes FROM account_transcript_usage WHERE user_id=?').bind(phone.userId).first('bytes'),env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER);
  assert.equal((await fromPhone.remove()).status,204);
  assert.equal((await fromMac.begin()).status,410);
  assert.ok([404,410].includes((await fromMac.commit()).status));
  assert.ok([404,410].includes((await mac(raw,'GET')).status));
  assert.equal(await db.prepare('SELECT count(*) AS n FROM account_import_document_chunks WHERE user_id=?').bind(phone.userId).first('n'),0);
});

test('phone draft reservations compete with legacy text and native archives and expire without changing the meeting snapshot', async t => {
  const {env, request, signIn, db}=library(t);
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER=18;
  const {token,userId}=await signIn();
  const {meeting,api,imported,archive,stage}=await quotaClient(request,token);
  await checkedJson(await archive(randomUUID(),'123456'));
  await checkedJson(await imported(randomUUID(),'abc'));
  const draft = phoneUpload(api,meeting,randomUUID(),['abc','def']);
  const spare = phoneUpload(api,meeting,randomUUID(),['abc']);
  const other = phoneUpload(api,meeting,randomUUID(),['abcd']);
  const snapshot=()=>api('meetings?transcripts=lazy','GET').then(checkedJson);
  const initial=await snapshot();
  assert.equal((await draft.begin()).status,200);
  assert.equal((await draft.part(0)).status,200);
  await quotaExceeded(await other.begin());
  await quotaExceeded(await imported(randomUUID(),'abcd'));
  await quotaExceeded(await archive(randomUUID(),'abcd'));
  await quotaExceeded(await (await stage(randomUUID(),'abcd')).begin());
  assert.equal((await spare.begin()).status,200);
  assert.deepEqual(await checkedJson(await draft.begin()),{nextPart:1});
  assert.deepEqual(await snapshot(),initial);
  await db.prepare('UPDATE account_archive_uploads SET expires_at=0 WHERE user_id=? AND id=?')
    .bind(userId,'import:'+draft.receipt.recordingId).run();
  assert.equal((await draft.part(1)).status,404);
  assert.equal((await draft.commit()).status,404);
  await worker.scheduled({}, {ACCOUNT_DB:db});
  assert.equal(await db.prepare("SELECT count(*) AS n FROM account_archive_upload_chunks WHERE user_id=? AND id=?")
    .bind(userId,'import:'+draft.receipt.recordingId).first('n'),0);
  assert.equal((await other.begin()).status,200);
  assert.equal((await spare.part(0)).status,200);
  assert.deepEqual(await checkedJson(await spare.commit()),spare.receipt);
  assert.equal((await other.part(0)).status,200);
  assert.deepEqual(await checkedJson(await other.commit()),other.receipt);
  assert.equal(await db.prepare('SELECT bytes FROM account_transcript_usage WHERE user_id=?').bind(userId).first('bytes'),16);
  assert.equal((await spare.remove()).status,204);
  assert.equal((await archive(randomUUID(),'12345')).status,200);
});

test('phone receipts bind the owner, target meeting and content, including replay across legacy and multipart clients', async t => {
  const {env,request,signIn}=library(t);
  const first=await signIn();
  const one=await quotaClient(request,first.token), two=await quotaClient(request,first.token);
  const otherEmail='other@example.test';
  env.ACCOUNT_ALLOWED_EMAILS=otherEmail;
  const second=await signIn(otherEmail);
  const foreign=await quotaClient(request,second.token);
  env.ACCOUNT_ALLOWED_EMAILS=owner;
  const id=randomUUID(), parts=['hé','llo'];
  const original=phoneUpload(one.api,one.meeting,id,parts);
  const moved=phoneUpload(one.api,two.meeting,id,parts);
  const sameForOther=phoneUpload(foreign.api,foreign.meeting,id,parts);
  assert.equal((await original.begin()).status,200);
  assert.equal((await moved.begin()).status,409);
  assert.equal((await original.part(0)).status,200);
  assert.equal((await one.imported(id,'different text')).status,409);
  assert.ok([404,409].includes((await moved.part(1)).status));
  env.ACCOUNT_ALLOWED_EMAILS=otherEmail;
  const wrong=phoneUpload(foreign.api,one.meeting,id,parts);
  assert.equal((await wrong.begin()).status,404);
  assert.equal((await wrong.part(1)).status,404);
  assert.equal((await wrong.commit()).status,404);
  assert.deepEqual(await checkedJson(await sameForOther.begin()),{nextPart:0});
  env.ACCOUNT_ALLOWED_EMAILS=owner;
  assert.ok([400,409,422].includes((await original.part(1,'bad')).status));
  assert.deepEqual(await checkedJson(await original.part(1)),{nextPart:2});
  assert.deepEqual(await checkedJson(await original.commit()),original.receipt);
  assert.equal((await moved.begin()).status,409);
  assert.equal((await phoneUpload(one.api,one.meeting,id,['different']).begin()).status,409);
  assert.equal((await one.imported(id,'diff')).status,409);
  assert.equal((await checkedJson(await one.imported(id,parts.join('')))).recording.transcript,parts.join(''));
  const legacyId=randomUUID();
  await checkedJson(await one.imported(legacyId,'small'));
  const legacy=phoneUpload(one.api,one.meeting,legacyId,['small']);
  assert.deepEqual(await checkedJson(await legacy.begin()),legacy.receipt);
  assert.equal((await phoneUpload(one.api,one.meeting,legacyId,['different']).begin()).status,409);
  const cancelled=phoneUpload(one.api,one.meeting,randomUUID(),['cancel','led']);
  await checkedJson(await cancelled.begin());
  await checkedJson(await cancelled.part(0));
  assert.equal((await cancelled.remove()).status,204);
  assert.equal((await cancelled.remove()).status,204);
  assert.equal((await cancelled.part(1)).status,410);
  assert.equal((await cancelled.commit()).status,410);
  assert.equal((await cancelled.begin()).status,410);
  assert.equal((await one.imported(cancelled.receipt.recordingId,'cancelled')).status,410);
  const lost=phoneUpload(one.api,one.meeting,randomUUID(),['unfinished']);
  await checkedJson(await lost.begin());
  await checkedJson(await lost.part(0));
  assert.equal((await one.api('meetings/'+one.meeting,'PUT',{mutationId:randomUUID(),baseRevision:1,deleted:true})).status,200);
  assert.ok([404,410].includes((await lost.commit()).status));
  assert.ok([404,410].includes((await lost.begin()).status));
  env.ACCOUNT_ALLOWED_EMAILS=otherEmail;
  assert.deepEqual(await checkedJson(await sameForOther.begin()),{nextPart:0});
  for(let i=0;i<parts.length;i++) await checkedJson(await sameForOther.part(i));
  assert.deepEqual(await checkedJson(await sameForOther.commit()),sameForOther.receipt);
});

test('an owner whose usage row is missing keeps both their quota and their ceiling', async t => {
  const {env,request,signIn,db}=library(t);
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER=8;
  const {token,userId}=await signIn();
  const client=await quotaClient(request,token);
  assert.equal((await client.imported(randomUUID(),'AAAA')).status,200);
  // A row the backfill has not written yet must read as the owner's real published bytes:
  // neither a closed door nor an unmetered account.
  await db.prepare('DELETE FROM account_transcript_usage WHERE user_id=?').bind(userId).run();
  assert.equal((await client.imported(randomUUID(),'BBBB')).status,200);
  await quotaExceeded(await client.imported(randomUUID(),'C'));
  await quotaExceeded(await client.archive(randomUUID(),'x'));
});

// ADR 0012 revision 2 item 9: a share link is text, so the Free profile serves one. The switch is
// still the operator's, and the Free entry point forwards it rather than inventing a default.
test('the Free profile serves a share link only once the operator turns the switch on', async t => {
  const { env, request, signIn } = library(t);
  const phone = await signIn();
  const meeting = randomUUID(), recording = randomUUID(), text = 'Transcripción sintética de biblioteca.';
  assert.equal(template.vars.ACCOUNT_SHARE_LINKS, undefined);
  assert.equal((await request('meetings/' + meeting, 'PUT', { mutationId: randomUUID(), baseRevision: 0,
    title: 'Reunión de biblioteca', startAt: '2026-01-01T16:00:00Z', endAt: '2026-01-01T17:00:00Z' }, phone.token)).status, 200);
  assert.equal((await request('meetings/' + meeting + '/imports/' + recording, 'PUT',
    { consent: true, transcript: text }, phone.token)).status, 200);
  const path = 'meetings/' + meeting + '/recordings/' + recording + '/shares';
  assert.equal((await request(path, 'POST', {}, phone.token)).status, 404);
  env.ACCOUNT_SHARE_LINKS = 'on';
  const created = await request(path, 'POST', {}, phone.token);
  assert.equal(created.status, 200);
  const { url } = await created.json();
  assert.ok(url.startsWith(origin + '/s/'));
  assert.equal((await worker.fetch(new Request(url), env)).status, 200);
  const markdown = await worker.fetch(new Request(url + '.md'), env);
  assert.equal(await markdown.text(),
    `# Reunión de biblioteca\n\n**Fecha:** 1 de enero de 2026 a las 16:00 (UTC)\n\n## Transcripción\n\n${text}\n`);

  // The same profile serves the hosted MCP endpoint, which is text as well.
  assert.equal((await request('agent-tokens', 'POST', { label: 'Claude Code' }, phone.token)).status, 404);
  env.ACCOUNT_MCP = 'on';
  const minted = await request('agent-tokens', 'POST', { label: 'Claude Code' }, phone.token);
  assert.equal(minted.status, 200);
  const agent = (await minted.json()).token;
  const mcp = await worker.fetch(new Request(origin + '/mcp', { method: 'POST',
    headers: { authorization: 'Bearer ' + agent, 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/call',
      params: { name: 'get_transcript', arguments: { meetingId: meeting } } }) }), env);
  assert.equal(mcp.status, 200);
  assert.ok((await mcp.json()).result.content[0].text.includes(text));
});
