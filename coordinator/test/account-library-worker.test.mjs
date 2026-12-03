import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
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
  async function signIn() {
    const started = await request('auth/email/start', 'POST', { email: owner });
    assert.equal(started.status, 200);
    const { challengeId } = await started.json();
    assert.deepEqual(messages.at(-1).to, [owner]);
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
  assert.deepEqual(features, { accountDeletion: true, lazyTranscripts: true, transcriptArchive: true, transcriptArchiveChunks: true,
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
