import assert from 'node:assert/strict';
import { test } from 'node:test';
import worker from '../src/account-worker.mjs';
import { openAccountDatabase } from '../test-support/account.mjs';

const recipient = 'owner@example.test';
const sender = 'codes@example.test';

function fixture(t) {
  const db = openAccountDatabase();
  t.after(() => db.close());
  const messages = [];
  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUTH_SECRET: 'local fixture signing key long enough for authentication',
    ACCOUNT_ALLOWED_EMAILS: recipient,
    ACCOUNT_MAIL_FROM: sender,
    ACCOUNT_CODE_EMAIL: { async send(message) { messages.push(message); return { messageId: 'fixture' }; } },
  };
  async function call(route, body) {
    const request = new Request('https://app.example.test/account/v1/auth/' + route, body === undefined ? {} : {
      method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body),
    });
    const response = await worker.fetch(request, env);
    return { status: response.status, value: await response.json() };
  }
  return { db, env, messages, call };
}

test('private email sign-in delivers codes only to the owner and creates separate device sessions', async t => {
  const { call, messages } = fixture(t);
  assert.deepEqual((await call('methods')).value, { google: false, microsoft: false, email: true });
  const outsider = await call('email/start', { email: 'other@example.test' });
  assert.equal(outsider.status, 200);
  assert.deepEqual(Object.keys(outsider.value), ['challengeId']);
  assert.equal(messages.length, 0);
  const sessions = [];
  for (let device = 0; device < 2; device++) {
    const start = await call('email/start', { email: ' Owner@Example.Test ' });
    assert.equal(start.status, 200);
    assert.deepEqual(Object.keys(start.value), ['challengeId']);
    const message = messages[device];
    assert.equal(message.from, sender);
    assert.deepEqual(message.to, [recipient]);
    assert.match(message.subject, /Imba-Context/);
    const code = message.text.match(/\b\d{8}\b/)[0];
    const verified = await call('email/verify', { ...start.value, code });
    assert.equal(verified.status, 200);
    assert.equal(verified.value.email, recipient);
    sessions.push(verified.value);
  }
  assert.equal(messages.length, 2);
  assert.equal(sessions[0].userId, sessions[1].userId);
  assert.notEqual(sessions[0].token, sessions[1].token);
});

test('native sender requires a roster and sender and cleans up after delivery failures', async t => {
  const { call, db, env, messages } = fixture(t);
  delete env.ACCOUNT_ALLOWED_EMAILS;
  env.ACCOUNT_ENROLLMENT = 'verified-public';
  assert.equal((await call('methods')).value.email, false);
  assert.deepEqual(await call('email/start', { email: recipient }), { status: 503, value: { error: 'mail_unavailable' } });
  env.ACCOUNT_ALLOWED_EMAILS = recipient;
  delete env.ACCOUNT_MAIL_FROM;
  assert.equal((await call('methods')).value.email, false);
  env.ACCOUNT_MAIL_FROM = sender;
  env.ACCOUNT_CODE_EMAIL.send = async () => { throw new Error('E_SENDER_NOT_VERIFIED'); };
  assert.deepEqual(await call('email/start', { email: recipient }), { status: 503, value: { error: 'mail_unavailable' } });
  assert.equal(messages.length, 0);
  assert.equal(await db.prepare('SELECT COUNT(*) AS n FROM account_auth_challenges').first('n'), 0);
});
