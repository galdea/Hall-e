// Run with the same ACCOUNT_WORKER_TOOLS setting as account-workerd-smoke.mjs.
// The native send_email emulator captures synthetic messages on disk. Egress is disabled.
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { mkdtemp, readFile, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { startAccountRuntime } from '../test-support/local-runtime.mjs';

const captureDirectory = await mkdtemp(join(tmpdir(), 'halle-library-mail-'));
const recipient = 'captured-owner@example.test';
const origin = 'https://fixture.test';
const partBytes = 64 * 1024;
const maxBytes = 8 * 1024 * 1024;
const digest = value => createHash('sha256').update(value).digest('hex');
let runtime;
try {
  ({ runtime } = await startAccountRuntime({
    resourceTmpPath: captureDirectory, r2Buckets: [],
    email: { send_email: [{ name: 'ACCOUNT_CODE_EMAIL', destination_address: recipient }] },
    bindings: { ACCOUNT_ALLOWED_EMAILS: recipient, ACCOUNT_AUTH_SECRET: 'synthetic local email proof fixture signing key',
      ACCOUNT_MAIL_FROM: 'codes@example.test', ACCOUNT_PUBLIC_ORIGIN: origin, ACCOUNT_ARCHIVE_BYTES_PER_OWNER: String(maxBytes + 6) },
    outboundService() { throw new Error('Unexpected external request'); },
  }, 'src/account-library-worker.mjs'));
  const auth = (path, body, token) => runtime.dispatchFetch(origin + '/account/v1/auth/' + path, {
    method: body ? 'POST' : 'GET',
    headers: { ...(token && { authorization: 'Bearer ' + token }), 'content-type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  assert.deepEqual(await (await auth('methods')).json(), { google: false, microsoft: false, email: true });
  assert.equal((await auth('email/start', { email: 'other@example.test' })).status, 200);
  const usedCaptures = new Set();
  async function signIn() {
    const started = await auth('email/start', { email: recipient });
    assert.equal(started.status, 200);
    const { challengeId } = await started.json();
    // workerd saves the recipient capture in the background after accepting the send.
    let captures = [];
    for (let attempt = 0; attempt < 50 && captures.length === 0; attempt++) {
      const entries = await readdir(captureDirectory, { recursive: true });
      captures = entries.filter(name => name.endsWith('.txt') && !usedCaptures.has(name));
      if (captures.length === 0) await delay(100);
    }
    assert.equal(captures.length, 1, 'the emulator captured one new message for the owner');
    usedCaptures.add(captures[0]);
    const message = await readFile(join(captureDirectory, captures[0]), 'utf8');
    const code = message.match(/\b\d{8}\b/)[0];
    const verified = await auth('email/verify', { challengeId, code });
    assert.equal(verified.status, 200);
    const session = await verified.json();
    assert.equal(session.email, recipient);
    return session;
  }
  const session = await signIn();
  const desktop = await signIn();
  assert.equal(desktop.userId, session.userId);
  assert.notEqual(desktop.token, session.token);
  const { features } = await (await auth('session', undefined, session.token)).json();
  assert.equal(features.audioStorage, false);
  assert.equal(features.transcriptArchive, true);
  assert.equal(features.transcriptImportQuota, true);
  assert.equal(features.transcriptImportChunks, true);
  const write = (path, method, body, token = session.token) => runtime.dispatchFetch(origin + '/account/v1/' + path, {
    method, headers: { authorization: 'Bearer ' + token, 'content-type':'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const meeting = randomUUID(), archive = 'transcript-archive/'+randomUUID();
  const base = {title:'Synthetic capture', startAt:'2026-01-03T14:00:00Z',endAt:'2026-01-03T14:30:00Z'};
  assert.equal((await write('meetings/'+meeting,'PUT',{...base,kind:'capture',baseRevision:0,mutationId:randomUUID()})).status,200);
  const read = path => write(path, 'GET', undefined, desktop.token);
  const recordings = async () => {
    const result = await read('meetings?transcripts=lazy');
    assert.equal(result.status, 200);
    return (await result.json()).meetings.find(row => row.id === meeting).recordings;
  };
  // The first emoji straddles the nominal 64 KiB boundary. Preserve its UTF-8 bytes
  // in the next part. Such input needs 129 parts to deliver the maximum 8 MiB file.
  const parts = [
    'a'.repeat(partBytes - 4) + '\0é',
    ...Array.from({length:127}, (_, index) => '🙂' + String(index % 10).repeat(partBytes - 4)),
    '!',
  ];
  const expected = Buffer.from(parts.join(''), 'utf8');
  assert.equal(expected.byteLength, maxBytes);
  const sha256 = digest(expected);
  const recording = randomUUID();
  const importPath = 'meetings/'+meeting+'/imports/'+recording;
  const transcriptPath = 'meetings/'+meeting+'/recordings/'+recording+'/transcript';
  const upload = importPath+'/uploads/'+sha256;
  const manifest = {consent:true, bytes:maxBytes, parts:parts.length, sha256};
  const begin = () => write(upload, 'PUT', manifest);
  const sendPart = index => write(upload+'/parts/'+index, 'PUT', {type:'text', data:parts[index]});
  const commit = () => write(upload+'/commit', 'POST', {});
  const checkedJSON = async (response, label) => {
    assert.equal(response.status, 200, label);
    return response.json();
  };
  assert.deepEqual(await checkedJSON(await begin(), 'start upload'), {nextPart:0});
  assert.deepEqual(await checkedJSON(await sendPart(0), 'first part'), {nextPart:1});
  assert.deepEqual(await checkedJSON(await begin(), 'resume upload'), {nextPart:1});
  assert.deepEqual(await checkedJSON(await sendPart(0), 'replay first part'), {nextPart:1});
  assert.equal((await read(transcriptPath)).status, 404);
  assert.equal((await recordings()).length, 0);
  const imports = [randomUUID(), randomUUID()].map(id => 'meetings/'+meeting+'/imports/'+id);
  const content = {consent:true,transcript:'á🙂'};
  const contenders = await Promise.all(imports.map(path => write(path,'PUT',content)));
  assert.deepEqual(contenders.map(r => r.status).sort(),[200,507]);
  const accepted = imports[contenders.findIndex(r => r.ok)];
  assert.equal((await write(accepted,'PUT',content)).status,200);
  assert.equal((await write(archive,'PUT',{...base,...content})).status,507);
  assert.equal((await write(accepted,'DELETE')).status,204);
  assert.equal((await write(archive,'PUT',{...base,...content})).status,200);
  for (let index = 1; index < parts.length; index++) {
    assert.deepEqual(await checkedJSON(await sendPart(index), 'part '+index), {nextPart:index+1});
  }
  const receipt = {meetingId:meeting, recordingId:recording, sha256, bytes:maxBytes};
  assert.deepEqual(await checkedJSON(await commit(), 'commit'), receipt);
  assert.deepEqual(await checkedJSON(await commit(), 'replay commit'), receipt);
  assert.deepEqual(await checkedJSON(await begin(), 'replay manifest'), receipt);
  const published = (await recordings()).filter(row => row.id === recording);
  assert.equal(published.length, 1);
  assert.equal(published[0].source, 'local-import');
  assert.equal(published[0].transcriptBytes, maxBytes);
  assert.equal(published[0].transcript, null);
  const transcript = await read(transcriptPath);
  assert.equal(transcript.status, 200);
  assert.match(transcript.headers.get('content-type'), /^text\/plain\b/i);
  const received = Buffer.from(await transcript.arrayBuffer());
  assert.equal(digest(received), sha256);
  assert.ok(received.equals(expected), 'desktop session reads the original UTF-8 bytes');
  assert.equal((await write(importPath, 'DELETE')).status, 204);
  assert.equal((await begin()).status, 410);
  assert.equal((await recordings()).some(row => row.id === recording), false);
  console.log('PASS local workerd/D1: two verified sessions, shared quota, 8 MiB phone import, retry, desktop readback and deletion.');
} finally {
  await runtime?.dispose();
  await rm(captureDirectory, { force: true, recursive: true });
}
