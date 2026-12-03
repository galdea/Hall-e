// Run with the same ACCOUNT_WORKER_TOOLS setting as account-workerd-smoke.mjs.
// The native send_email emulator captures synthetic messages on disk. Egress is disabled.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { mkdtemp, readFile, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { startAccountRuntime } from '../test-support/local-runtime.mjs';

const captureDirectory = await mkdtemp(join(tmpdir(), 'halle-library-mail-'));
const recipient = 'captured-owner@example.test';
const origin = 'https://fixture.test';
let runtime;
try {
  ({ runtime } = await startAccountRuntime({
    resourceTmpPath: captureDirectory, r2Buckets: [],
    email: { send_email: [{ name: 'ACCOUNT_CODE_EMAIL', destination_address: recipient }] },
    bindings: { ACCOUNT_ALLOWED_EMAILS: recipient, ACCOUNT_AUTH_SECRET: 'synthetic local email proof fixture signing key',
      ACCOUNT_MAIL_FROM: 'codes@example.test', ACCOUNT_PUBLIC_ORIGIN: origin, ACCOUNT_ARCHIVE_BYTES_PER_OWNER: '6' },
    outboundService() { throw new Error('Unexpected external request'); },
  }, 'src/account-library-worker.mjs'));
  const auth = (path, body, token) => runtime.dispatchFetch(origin + '/account/v1/auth/' + path, {
    method: body ? 'POST' : 'GET',
    headers: { ...(token && { authorization: 'Bearer ' + token }), 'content-type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  assert.deepEqual(await (await auth('methods')).json(), { google: false, email: true });
  assert.equal((await auth('email/start', { email: 'other@example.test' })).status, 200);
  const started = await auth('email/start', { email: recipient });
  assert.equal(started.status, 200);
  const { challengeId } = await started.json();
  // workerd saves the recipient capture in the background after accepting the send.
  let captures = [];
  for (let attempt = 0; attempt < 50 && captures.length === 0; attempt++) {
    const entries = await readdir(captureDirectory, { recursive: true });
    captures = entries.filter(name => name.endsWith('.txt'));
    if (captures.length === 0) await delay(100);
  }
  assert.equal(captures.length, 1, 'the emulator captured mail only for the owner');
  const message = await readFile(join(captureDirectory, captures[0]), 'utf8');
  const code = message.match(/\b\d{8}\b/)[0];
  const verified = await auth('email/verify', { challengeId, code });
  assert.equal(verified.status, 200);
  const session = await verified.json();
  assert.equal(session.email, recipient);
  const { features } = await (await auth('session', undefined, session.token)).json();
  assert.equal(features.audioStorage, false);
  assert.equal(features.transcriptArchive, true);
  assert.equal(features.transcriptImportQuota, true);
  const write = (path, method, body) => runtime.dispatchFetch(origin + '/account/v1/' + path, {
    method, headers: { authorization: 'Bearer ' + session.token, 'content-type':'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const meeting = randomUUID(), archive = 'transcript-archive/'+randomUUID();
  const base = {title:'Synthetic capture', startAt:'2026-01-03T14:00:00Z',endAt:'2026-01-03T14:30:00Z'};
  assert.equal((await write('meetings/'+meeting,'PUT',{...base,kind:'capture',baseRevision:0,mutationId:randomUUID()})).status,200);
  const imports = [randomUUID(), randomUUID()].map(id => 'meetings/'+meeting+'/imports/'+id);
  const content = {consent:true,transcript:'á🙂'};
  const contenders = await Promise.all(imports.map(path => write(path,'PUT',content)));
  assert.deepEqual(contenders.map(r => r.status).sort(),[200,507]);
  const accepted = imports[contenders.findIndex(r => r.ok)];
  assert.equal((await write(accepted,'PUT',content)).status,200);
  assert.equal((await write(archive,'PUT',{...base,...content})).status,507);
  assert.equal((await write(accepted,'DELETE')).status,204);
  assert.equal((await write(archive,'PUT',{...base,...content})).status,200);
  console.log('PASS library Worker with local D1, captured owner sign-in, capabilities and shared import/archive quota.');
} finally {
  await runtime?.dispose();
  await rm(captureDirectory, { force: true, recursive: true });
}
