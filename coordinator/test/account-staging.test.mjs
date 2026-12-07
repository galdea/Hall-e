import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { readFile } from "node:fs/promises";
import test from "node:test";

import staging from "../src/account-staging-worker.mjs";
import stagingMail from "../src/staging-mailbox.mjs";
import { handleRecording } from "../src/account-recording.mjs";
import { runStagingSmoke } from "../scripts/account-staging-smoke.mjs";
import { memoryRecordingBucket, openAccountDatabase } from "../test-support/account.mjs";

const tone = await readFile(new URL("../test-support/phone-tone.mp4", import.meta.url));

function setup(t) {
  const db = openAccountDatabase();
  t.after(() => db.close());
  return { ACCOUNT_DB: db, ACCOUNT_AUDIO: memoryRecordingBucket(), ACCOUNT_STAGING_FIXTURE: "yes", ACCOUNT_RELAXED_LIMITS: "yes" };
}

test("hosted QA story exercises the actual staging entrypoint, shared fixture result and revocation", async t => {
  const env = setup(t);
  await env.ACCOUNT_DB.exec(await readFile(new URL("../staging/mailbox.sql", import.meta.url), "utf8"));
  env.ACCOUNT_AUTH_SECRET = randomUUID() + randomUUID();
  env.ACCOUNT_STAGING_TESTER_EMAILS = "halle-owner@example.test,halle-other@example.test";
  env.ACCOUNT_MAILER = { fetch: (url, init) => stagingMail.fetch(new Request(url, init), env) };
  const background = [];
  const ctx = { waitUntil: task => background.push(task) };
  await runStagingSmoke({
    origin: "https://fixture.test", send: request => staging.fetch(request, env, ctx), tone,
    readCode: email => env.ACCOUNT_DB.prepare("DELETE FROM staging_qa_mailbox WHERE email=? AND expires_at>unixepoch()*1000 RETURNING code").bind(email).first("code"),
    waitForCron: () => Promise.all(background),
  });
  // Two completions start the fixture processor; the cleanup delete starts R2 disposal without the cron.
  assert.equal(background.length, 3);
  await Promise.all(background);
  assert.equal(env.ACCOUNT_AUDIO.objects.size, 0);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT count(*) AS n FROM account_recordings").first("n"), 0);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT count(*) AS n FROM staging_qa_mailbox").first("n"), 0);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT count(*) AS n FROM account_sessions").first("n"), 0);
  await staging.scheduled({}, env);
  assert.equal(env.ACCOUNT_AUDIO.objects.size, 0);
});

test("staging never mocks unrecognized audio and rehashes the stored tone before producing a fixture result", async t => {
  const env = setup(t);
  // Even accidentally configured production provider settings cannot enable external sends in this entrypoint.
  env.ACCOUNT_ENABLE_TRANSCRIPTION = "yes";
  env.ACCOUNT_DEEPGRAM_KEY = "unit-test-double";
  const user = randomUUID(), meeting = randomUUID();
  await env.ACCOUNT_DB.prepare("INSERT INTO account_meetings VALUES (?,?,'Fixture','a','b',1,0,'initial')").bind(user, meeting).run();
  async function queue(bytes) {
    const recording = randomUUID();
    const call = (method, tail, data) => handleRecording(new Request("https://fixture.test", {
      method, body: data instanceof Uint8Array ? data : JSON.stringify(data),
    }), env, user, meeting, recording, tail);
    const spec = {
      consent: true, mimeType: "audio/mp4", provider: "deepgram",
      size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex"),
    };
    assert.equal((await call("PUT", "", spec)).status, 200);
    assert.equal((await call("PUT", "parts/0", bytes)).status, 200);
    assert.equal((await (await call("POST", "complete", {})).json()).status, "queued");
    return () => call("GET", "").then(result => result.json());
  }
  const changed = Buffer.from(tone);
  changed[0] ^= 1;
  const other = await queue(changed);
  await staging.scheduled({}, env);
  assert.equal((await other()).detail, "provider_unconfigured");
  assert.equal((await other()).transcript, null);

  const known = await queue(tone);
  const object = [...env.ACCOUNT_AUDIO.objects.values()].find(obj => Buffer.from(obj.bytes).equals(tone));
  assert.ok(object);
  object.bytes[0] ^= 1;
  await staging.scheduled({}, env);
  assert.equal((await known()).detail, "staging_fixture_mismatch");
  assert.equal((await known()).transcript, null);
});

test("unrecognized queued recordings do not starve a newly completed staging test tone", async t => {
  const env = setup(t);
  const user = randomUUID(), meeting = randomUUID();
  await env.ACCOUNT_DB.prepare("INSERT INTO account_meetings VALUES (?,?,'Fixture','a','b',1,0,'initial')").bind(user, meeting).run();
  async function queue(bytes) {
    const recording = randomUUID();
    const call = (method, tail, data) => handleRecording(new Request("https://fixture.test", {
      method, body: data instanceof Uint8Array ? data : JSON.stringify(data),
    }), env, user, meeting, recording, tail);
    const spec = {
      consent: true, mimeType: "audio/mp4", provider: "deepgram",
      size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex"),
    };
    assert.equal((await call("PUT", "", spec)).status, 200);
    assert.equal((await call("PUT", "parts/0", bytes)).status, 200);
    assert.equal((await (await call("POST", "complete", {})).json()).status, "queued");
    return () => call("GET", "").then(result => result.json());
  }
  const changed = Buffer.from(tone);
  changed[0] ^= 1;
  const blocked = await queue(changed);
  const eligible = await queue(tone);
  await staging.scheduled({}, env);
  assert.equal((await blocked()).detail, "provider_unconfigured");
  assert.equal((await eligible()).status, "completed");
  assert.equal((await eligible()).detail, "staging_synthetic_fixture");
});

test("staging fetch never triggers external provider requests on complete or requeue even if transcription vars are set", async t => {
  const env = setup(t);
  await env.ACCOUNT_DB.exec(await readFile(new URL("../staging/mailbox.sql", import.meta.url), "utf8"));
  env.ACCOUNT_AUTH_SECRET = randomUUID() + randomUUID();
  env.ACCOUNT_STAGING_TESTER_EMAILS = "halle-owner@example.test";
  env.ACCOUNT_MAILER = { fetch: (url, init) => stagingMail.fetch(new Request(url, init), env) };
  env.ACCOUNT_ENABLE_TRANSCRIPTION = "yes";
  env.ACCOUNT_DEEPGRAM_KEY = "unit-test-double";

  t.mock.method(globalThis, "fetch", () => assert.fail("staging must never call external providers"));

  const tasks = [];
  const ctx = { waitUntil: task => tasks.push(task) };
  const call = async (method, path, { token, body } = {}) => {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) {
      const bin = body instanceof Uint8Array;
      headers.set("content-type", bin ? "application/octet-stream" : "application/json");
      if (!bin) body = JSON.stringify(body);
    }
    const res = await staging.fetch(new Request(`https://fixture.test/account/v1${path}`, { method, headers, body }), env, ctx);
    return { status: res.status, body: await res.json().catch(() => null) };
  };

  const started = await call("POST", "/auth/email/start", { body: { email: "halle-owner@example.test" } });
  assert.equal(started.status, 200);
  const code = await env.ACCOUNT_DB.prepare("DELETE FROM staging_qa_mailbox WHERE email=? RETURNING code")
    .bind("halle-owner@example.test").first("code");
  const { token } = (await call("POST", "/auth/email/verify", {
    body: { challengeId: started.body.challengeId, code },
  })).body;

  const meetingId = randomUUID(), recordingId = randomUUID();
  assert.equal((await call("PUT", `/meetings/${meetingId}`, {
    token, body: { title: "Staging guard", startAt: "2026-11-20T10:00:00Z", endAt: "2026-11-20T10:30:00Z", baseRevision: 0, mutationId: randomUUID() },
  })).status, 200);
  const changed = Buffer.from(tone);
  changed[0] ^= 1;
  const recPath = `/meetings/${meetingId}/recordings/${recordingId}`;
  assert.equal((await call("PUT", recPath, {
    token, body: { size: changed.length, sha256: createHash("sha256").update(changed).digest("hex"), consent: true, mimeType: "audio/mp4", provider: "deepgram" },
  })).status, 200);
  assert.equal((await call("PUT", `${recPath}/parts/0`, { token, body: changed })).status, 200);
  assert.equal((await call("POST", `${recPath}/complete`, { token, body: {} })).status, 200);
  assert.equal(tasks.length, 1, "only runStagingProcessor may be queued by staging.fetch");
  await Promise.all(tasks);
  assert.equal((await call("GET", recPath, { token })).body.detail, "provider_unconfigured");

  tasks.length = 0;
  assert.equal((await call("POST", `${recPath}/requeue`, { token, body: {} })).status, 200);
  assert.equal(tasks.length, 1, "requeue must also queue only runStagingProcessor");
  await Promise.all(tasks);
  assert.equal((await call("GET", recPath, { token })).body.detail, "provider_unconfigured");
});
