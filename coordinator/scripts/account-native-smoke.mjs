// Runs the actual Swift and Kotlin account clients against disposable full and Free library Workers.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { promisify } from "node:util";
import { createAccountAuth } from "../src/account-auth.mjs";
import { coordinatorRoot, startAccountRuntime } from "../test-support/local-runtime.mjs";

import { createNativeMeeting, editFromAndroid, verifyFromMac } from "../test-support/native-clients.mjs";
const temp = await mkdtemp(join(tmpdir(), "halle-native-"));
const fixturePath = join(temp, "fixture.json");
const transcript = "Synthetic native transcript.";
const audio = resolve(coordinatorRoot, "test-support/phone-tone.mp4");
const audioBytes = await readFile(audio);
const codes = new Map();
let submissions = 0;
let runtime;
let library;

async function syntheticProvider(request) {
  const url = new URL(request.url);
  if (request.method === "POST" && url.href === "https://api.resend.com/emails") {
    const { to, text } = await request.json();
    assert.ok(["owner@example.test", "other@example.test"].includes(to[0]));
    codes.set(to[0], text.match(/\b\d{8}\b/)[0]);
    return Response.json({ id: randomUUID() });
  }
  assert.equal(request.method, "POST");
  assert.equal(url.origin, "https://api.deepgram.com");
  assert.deepEqual(Buffer.from(await request.arrayBuffer()), audioBytes);
  submissions++;
  return Response.json({
    metadata: { request_id: "synthetic-native" },
    results: { channels: [{ alternatives: [{ transcript, words: [] }] }] },
  });
}

async function enrollDevices(dispatch, origin) {
  async function post(route, payload) {
    const result = await dispatch(origin + "/account/v1/auth/email/" + route, {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(payload),
    });
    assert.equal(result.status, 200, "email " + route);
    return result.json();
  }
  async function login(email) {
    const { challengeId } = await post("start", { email });
    return post("verify", { challengeId, code: codes.get(email) });
  }
  const desktop = await login("owner@example.test");
  const mobile = await login("owner@example.test");
  const stranger = await login("other@example.test");
  assert.equal(desktop.userId, mobile.userId);
  assert.notEqual(desktop.token, mobile.token);
  assert.notEqual(desktop.userId, stranger.userId);
  return { desktop, mobile, stranger };
}

try {
  // Trust is scoped to each test process. The temporary key is never installed on the host.
  const key = join(temp, "key.pem");
  const certificate = join(temp, "certificate.pem");
  await promisify(execFile)("openssl", [
    "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
    "-addext", "subjectAltName=IP:127.0.0.1", "-addext", "extendedKeyUsage=serverAuth",
    "-keyout", key, "-out", certificate,
  ]);
  const started = await startAccountRuntime({
    https: true, httpsCert: await readFile(certificate, "utf8"), httpsKey: await readFile(key, "utf8"),
    bindings: {
      ACCOUNT_AUTH_SECRET: randomUUID() + randomUUID(),
      ACCOUNT_MAIL_FROM: "Imba-Context QA <qa@example.test>", ACCOUNT_RESEND_KEY: "synthetic-mail",
      ACCOUNT_ENABLE_TRANSCRIPTION: "yes", ACCOUNT_DEEPGRAM_KEY: "synthetic-transcription",
      ACCOUNT_RELAXED_LIMITS: "yes",
    },
    outboundService: syntheticProvider,
  });
  runtime = started.runtime;
  const address = await runtime.ready;
  assert.equal(address.protocol, "https:");
  assert.equal(address.hostname, "127.0.0.1");
  const origin = address.origin;
  const { desktop, mobile, stranger } = await enrollDevices((url, options) => runtime.dispatchFetch(url, options), origin);
  const librarySecret = randomUUID() + randomUUID();
  const free = await startAccountRuntime({
    https: true, httpsCert: await readFile(certificate, "utf8"), httpsKey: await readFile(key, "utf8"),
    r2Buckets: [], bindings: { ACCOUNT_AUTH_SECRET: librarySecret, ACCOUNT_ALLOWED_EMAILS: "owner@example.test",
      ...(process.env.IMBA_PILOT_QA === "1" ? { ACCOUNT_PILOT_OWNER: "owner@example.test",
        ACCOUNT_PUBLIC_ORIGIN: "https://pilot.example.test", ACCOUNT_GOOGLE_CLIENT_ID: "fixture.apps.googleusercontent.com",
        ACCOUNT_GOOGLE_CLIENT_SECRET: "fixture" } : {}) },
    outboundService() { throw new Error("Free native fixture attempted external access"); },
  }, process.env.IMBA_PILOT_QA === "1" ? "src/account-pilot-worker.mjs" : "src/account-library-worker.mjs");
  library = free.runtime;
  const freeAddress = await library.ready;
  assert.equal(freeAddress.protocol, "https:");
  assert.equal(freeAddress.hostname, "127.0.0.1");
  assert.notEqual(freeAddress.origin, origin);
  // Establish independent synthetic sessions in this D1, including a user outside the current roster.
  // The actual Free entry enforces its single-owner roster on every native request.
  const enroll = createAccountAuth();
  const mail = { async fetch(_url, options) {
    const { email, code } = JSON.parse(options.body);
    codes.set(email, code);
    return new Response(null, { status: 204 });
  } };
  const phoneLibrary = { origin: freeAddress.origin, ...await enrollDevices((url, options) => enroll(new Request(url, options), {
    ACCOUNT_DB: free.db, ACCOUNT_AUTH_SECRET: librarySecret, ACCOUNT_RELAXED_LIMITS: "yes", ACCOUNT_MAILER: mail,
  }), freeAddress.origin) };
  assert.notEqual(phoneLibrary.desktop.userId, desktop.userId);
  const meetingId = randomUUID();
  const recordingId = randomUUID();
  const project = { id: randomUUID(), name: "Synthetic native project" };
  await writeFile(fixturePath, JSON.stringify({
    origin, certificate, desktop, mobile, stranger, meetingId, recordingId, project, audio, phoneLibrary,
  }), { mode: 0o600 });

  await createNativeMeeting(temp);
  await editFromAndroid(temp);
  const item = () => started.db.prepare("SELECT status FROM account_recordings WHERE user_id=? AND meeting_id=? AND id=?")
    .bind(desktop.userId, meetingId, recordingId).first();
  assert.ok(["queued", "submitting", "completed"].includes((await item())?.status),
    "Android must submit this fixture's recording");
  const worker = await runtime.getWorker();
  await worker.scheduled({ cron: "* * * * *" });
  await worker.scheduled({ cron: "* * * * *" });
  for (let attempt = 0; attempt < 100 && (await item())?.status !== "completed"; attempt++) {
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  assert.equal((await item())?.status, "completed");
  assert.equal(submissions, 1);
  await verifyFromMac(temp);
  assert.equal(await readFile(join(temp, "swift-verified"), "utf8"), meetingId);
  const phoneText = JSON.parse(await readFile(join(temp, "android-local-transcript.json"), "utf8"));
  const copies = await free.db.prepare("SELECT COUNT(*) AS n FROM account_transcript_imports WHERE user_id=? AND id=?")
    .bind(phoneLibrary.mobile.userId, phoneText.recordingId).first("n");
  assert.equal(copies, 1, "the Free library stores one phone transcript after the lost reply");
  const longPhone = JSON.parse(await readFile(join(temp, "android-long-local-transcript.json"), "utf8"));
  const document = await free.db.prepare(`SELECT i.meeting_id AS meetingId,d.sha256,d.bytes
    FROM account_transcript_imports AS i JOIN account_import_documents AS d USING(user_id,id)
    WHERE i.user_id=? AND i.id=?`).bind(phoneLibrary.mobile.userId, longPhone.recordingId).first();
  assert.equal(longPhone.bytes, 8 * 1024 * 1024);
  assert.deepEqual(document, {meetingId: longPhone.meetingId, sha256: longPhone.sha256, bytes: longPhone.bytes});
  console.log("PASS 8 MiB phone transcript on booked meeting → Free D1 → native Mac read; exact UTF-8 and owner isolation.");
  console.log("PASS real Free library Android text → D1 → Swift lazy read, replay and foreign-owner protection.");
  console.log("PASS Swift → Android JVM → workerd/D1/R2 → Swift: shared meeting and project, resumed AAC upload, one transcription, separate account.");
} finally {
  try { await Promise.all([runtime?.dispose(), library?.dispose()]); }
  finally { await rm(temp, { recursive: true, force: true }); }
}
