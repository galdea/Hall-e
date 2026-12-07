// ADR 0009 sections 4 and 7: the Mac confirms it holds a transcript, and seven days later the
// cloud copy of the audio goes while the text stays. The seven days of STALE_UPLOAD are a
// different clock on a different predicate and are exercised in account-recording.test.mjs.
import test from "node:test";
import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import accountWorker from "../src/account-worker.mjs";
import { openAccountDatabase, memoryRecordingBucket } from "../test-support/account.mjs";
import {
  disposeRemoved,
  handleRecording,
  processPending,
  recordingTranscript,
  recordingsFor,
  removeDeliveredAudio,
} from "../src/account-recording.mjs";
import { deleteAccount } from "../src/account-deletion.mjs";
import { accountVersion } from "../src/account-meetings.mjs";

const DAY = 24 * 60 * 60 * 1000;
const MiB = 1024 * 1024;
const body = new Uint8Array([0x52, 0x49, 0x46, 0x46, 0, 1, 2, 3]);
const manifest = {
  size: body.length,
  sha256: createHash("sha256").update(body).digest("hex"),
  consent: true,
  mimeType: "audio/wav",
  provider: "deepgram",
};
const deepgramTurn = (transcript) => async () =>
  Response.json({
    metadata: { request_id: "dg-delivery-fixture" },
    results: { channels: [{ alternatives: [{ transcript: "x" }] }], utterances: [{ speaker: 0, start: 0, end: 1, transcript }] },
  });
const line = (text) => `[0:00:00.000–0:00:01.000 · S0] ${text}`;
const sqlFile = (name) => readFileSync(new URL(`../${name}`, import.meta.url), "utf8");

async function setup(t) {
  const db = openAccountDatabase();
  const bucket = memoryRecordingBucket();
  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUDIO: bucket,
    ACCOUNT_ENABLE_TRANSCRIPTION: "yes",
    ACCOUNT_DEEPGRAM_KEY: "fixture",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_DELETION_ENABLED: "yes",
  };
  t.after(() => db.close());
  for (const user of ["one", "two"]) {
    await db
      .prepare(
        "INSERT INTO account_meetings VALUES (?, 'meeting', 'Fixture', '2026-11-20T00:00:00Z', '2026-11-20T00:30:00Z', 1, 0, 'fixture')",
      )
      .bind(user)
      .run();
  }
  const call = async (method, tail, data, { user = "one", id = "recording" } = {}) => {
    const request = new Request("https://fixture.invalid/", {
      method,
      body: data instanceof Uint8Array ? data : data === undefined ? undefined : JSON.stringify(data),
    });
    return handleRecording(request, env, user, "meeting", id, tail);
  };
  const read = async (where = {}) => (await call("GET", "", undefined, where)).json();
  // An uploaded recording that has not been transcribed yet.
  const queue = async (where = {}) => {
    assert.equal((await call("PUT", "", manifest, where)).status, 200);
    assert.equal((await call("PUT", "parts/0", body, where)).status, 200);
    assert.equal((await (await call("POST", "complete", undefined, where)).json()).status, "queued");
    return db.prepare("SELECT blob_id FROM account_recordings WHERE user_id=? AND id=?")
      .bind(where.user ?? "one", where.id ?? "recording").first("blob_id");
  };
  // The same, carried through to a published transcript.
  const record = async (where = {}, text = "Sí, señor.") => {
    const blob = await queue(where);
    await processPending(env, { fetch: deepgramTurn(text) });
    assert.equal((await read(where)).status, "completed");
    return blob;
  };
  const deliver = async (where = {}) => {
    const response = await call("POST", "delivered", undefined, where);
    return { status: response.status, body: await response.json() };
  };
  // Move a delivery back in time instead of waiting a week; the pass reads only this column.
  const backdate = async (blob, ago) =>
    db.prepare("UPDATE account_recording_delivery SET delivered_at=? WHERE blob_id=?").bind(Date.now() - ago, blob).run();
  const delivery = async (blob) =>
    db.prepare("SELECT * FROM account_recording_delivery WHERE blob_id=?").bind(blob).first();
  return { env, db, bucket, call, read, queue, record, deliver, backdate, delivery };
}

test("delivered is idempotent, scoped to the owner, and reported to both clients", async (t) => {
  const { env, db, call, read, record, deliver, delivery } = await setup(t);
  const blob = await record();
  const before = await read();
  assert.deepEqual([before.audioSha256, before.deliveredAt, before.audioDeletedAt], [manifest.sha256, null, null]);
  const idle = await accountVersion(env, "one");

  const first = await deliver();
  assert.equal(first.status, 200);
  assert.equal(typeof first.body.deliveredAt, "number");
  assert.equal(first.body.audioDeletedAt, null);
  assert.equal(first.body.status, "completed");
  // The agenda must not answer `unchanged` to a device that has not seen the flag yet.
  const published = await accountVersion(env, "one");
  assert.notEqual(published, idle);

  // A replay returns the same instant and writes nothing, so no version is burnt either.
  const replay = await deliver();
  assert.deepEqual(replay, first);
  assert.equal(await accountVersion(env, "one"), published);
  assert.equal((await delivery(blob)).delivered_at, first.body.deliveredAt);

  // Both listings carry it, so a client can warn before deleting text the Mac has not got.
  for (const lazy of [false, true]) {
    const [listed] = await recordingsFor(env, "one", { lazy });
    assert.deepEqual([listed.deliveredAt, listed.audioDeletedAt, listed.audioSha256],
      [first.body.deliveredAt, null, manifest.sha256]);
  }

  // Another account cannot mark, or even see, this recording.
  const stranger = await call("POST", "delivered", undefined, { user: "two" });
  assert.equal(stranger.status, 404);
  assert.deepEqual(await stranger.json(), { error: "not_found" });
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recording_delivery").first("n"), 1);
  assert.deepEqual(await recordingsFor(env, "two"), []);
});

test("delivered is refused while the service holds no text, and accepted once it does", async (t) => {
  const { db, queue, deliver, read } = await setup(t);
  await queue();
  const empty = await deliver();
  assert.deepEqual(empty, { status: 409, body: { error: "transcript_unavailable" } });
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recording_delivery").first("n"), 0);
  assert.equal((await read()).deliveredAt, null);

  // The same recording, once its transcript is published, is accepted.
  await db.prepare("UPDATE account_recordings SET status='completed',transcript=? WHERE user_id='one'").bind("Texto.").run();
  assert.equal((await deliver()).status, 200);
});

test("cloud audio goes seven days after delivery and not before; the transcript stays", async (t) => {
  const { env, db, bucket, read, record, deliver, backdate, delivery } = await setup(t);
  const text = "Sí, señor.";
  const blob = await record({}, text);
  await deliver();
  const audio = `recordings/${blob}/0`;
  assert.ok(bucket.objects.has(audio));

  await backdate(blob, 7 * DAY - 60 * 60 * 1000);
  await removeDeliveredAudio(env);
  assert.ok(bucket.objects.has(audio), "six days and twenty-three hours is not seven days");
  assert.equal((await delivery(blob)).audio_removed_at, null);
  assert.equal((await read()).audioDeletedAt, null);

  const seen = await accountVersion(env, "one");
  await backdate(blob, 7 * DAY);
  await removeDeliveredAudio(env);
  assert.equal(bucket.objects.has(audio), false);
  const removedAt = (await delivery(blob)).audio_removed_at;
  assert.equal(typeof removedAt, "number");
  assert.notEqual(await accountVersion(env, "one"), seen);

  // The row is still a completed recording with its text, not a disposal.
  const after = await read();
  assert.deepEqual([after.status, after.transcript, after.audioDeletedAt], ["completed", line(text), removedAt]);
  assert.equal(await recordingTranscript(env, ["one", "meeting", "recording"]), line(text));
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recordings").first("n"), 1);
  // Re-running the pass changes nothing, including the instant already recorded.
  await removeDeliveredAudio(env);
  await removeDeliveredAudio(env);
  assert.equal((await delivery(blob)).audio_removed_at, removedAt);
});

test("the retention pass deletes the audio parts only, never the separately stored transcript", async (t) => {
  const { env, bucket, read, record, deliver, backdate } = await setup(t);
  const text = "é".repeat(600 * 1024);
  const blob = await record({}, text);
  const stored = `recordings/${blob}/transcript`;
  assert.ok(bucket.objects.get(stored).size <= 8 * MiB);
  assert.equal((await read()).transcriptStoredSeparately, true);
  await deliver();
  await backdate(blob, 8 * DAY);
  await removeDeliveredAudio(env);
  assert.deepEqual([...bucket.objects.keys()], [stored]);
  assert.equal(await recordingTranscript(env, ["one", "meeting", "recording"]), line(text));
  const [lazy] = await recordingsFor(env, "one", { lazy: true });
  assert.equal(lazy.transcriptAvailable, true);
  assert.equal(typeof lazy.audioDeletedAt, "number");
});

test("an undelivered recording keeps its audio however old it is, in this account and in another", async (t) => {
  const { env, bucket, record, deliver, backdate } = await setup(t);
  const mine = await record();
  const theirs = await record({ user: "two" });
  await deliver();
  await backdate(mine, 400 * DAY);
  // The other account's recording has no delivery record at all, so it is never a candidate.
  await db_age(env, theirs);
  await removeDeliveredAudio(env);
  assert.deepEqual([...bucket.objects.keys()].sort(), [`recordings/${theirs}/0`]);
  assert.equal((await recordingsFor(env, "two"))[0].deliveredAt, null);
});

// Only `updated_at` is moved here: it is what the stale-upload clock reads, and it must not make
// an undelivered recording a retention candidate.
async function db_age(env, blob) {
  await env.ACCOUNT_DB.prepare("UPDATE account_recordings SET updated_at=? WHERE blob_id=?")
    .bind(Date.now() - 400 * DAY, blob)
    .run();
}

test("the pass is switched off by 0 and by any value that is not a positive whole number of days", async (t) => {
  const { env, bucket, record, deliver, backdate } = await setup(t);
  const blob = await record();
  await deliver();
  await backdate(blob, 30 * DAY);
  const audio = `recordings/${blob}/0`;
  for (const value of ["0", "-1", "-7", "abc", "", "  ", "1.5", "7 days", "Infinity", 0, null]) {
    env.ACCOUNT_AUDIO_RETENTION_DAYS = value;
    await removeDeliveredAudio(env);
    assert.ok(bucket.objects.has(audio), `retention must stay off for ${JSON.stringify(value)}`);
  }
  // A configured period, and the default when the variable is absent, both remove it.
  env.ACCOUNT_AUDIO_RETENTION_DAYS = "31";
  await removeDeliveredAudio(env);
  assert.ok(bucket.objects.has(audio), "thirty days old is inside a thirty-one day period");
  env.ACCOUNT_AUDIO_RETENTION_DAYS = "7";
  await removeDeliveredAudio(env);
  assert.equal(bucket.objects.has(audio), false);
});

test("the pass is bounded per invocation and the rest follows on the next run", async (t) => {
  const { env, db, bucket, record, deliver, backdate } = await setup(t);
  const ids = ["one-a", "one-b", "one-c"];
  const blobs = [];
  // Every recording is published before any of them is backdated: the cron inside `record` runs the
  // pass itself, and would otherwise clear the earlier ones before the bounded run under test.
  for (const id of ids) blobs.push(await record({ id }));
  for (const id of ids) await deliver({ id });
  for (const blob of blobs) await backdate(blob, 9 * DAY);
  const removed = () => db.prepare("SELECT COUNT(*) AS n FROM account_recording_delivery WHERE audio_removed_at IS NOT NULL").first("n");
  await removeDeliveredAudio(env, { limit: 2 });
  assert.equal(await removed(), 2);
  assert.equal(bucket.objects.size, 1);
  await removeDeliveredAudio(env, { limit: 2 });
  assert.equal(await removed(), 3);
  assert.equal(bucket.objects.size, 0);
});

test("a failed R2 delete leaves the row for the next run and does not stop the others", async (t) => {
  const { env, bucket, record, deliver, backdate, delivery } = await setup(t);
  const first = await record({ id: "one-a" });
  const second = await record({ id: "one-b" });
  for (const id of ["one-a", "one-b"]) await deliver({ id });
  for (const blob of [first, second]) await backdate(blob, 9 * DAY);
  const original = bucket.delete.bind(bucket);
  bucket.delete = async (keys) => {
    if ([keys].flat().some((name) => name.startsWith(`recordings/${first}/`))) throw new Error("R2 unavailable");
    return original(keys);
  };
  await removeDeliveredAudio(env);
  assert.deepEqual([...bucket.objects.keys()], [`recordings/${first}/0`]);
  assert.equal((await delivery(first)).audio_removed_at, null);
  assert.equal(typeof (await delivery(second)).audio_removed_at, "number");

  bucket.delete = original;
  await removeDeliveredAudio(env);
  assert.equal(bucket.objects.size, 0);
  assert.equal(typeof (await delivery(first)).audio_removed_at, "number");
});

test("the cron runs the pass between disposal and job processing without disposing the row", async (t) => {
  const { env, db, bucket, read, record, deliver, backdate, delivery } = await setup(t);
  const blob = await record();
  await deliver();
  await backdate(blob, 8 * DAY);
  await processPending(env, { fetch: () => assert.fail("unexpected provider request") });
  assert.equal(bucket.objects.size, 0);
  assert.equal(typeof (await delivery(blob)).audio_removed_at, "number");

  // A completed row whose audio is gone is not a `disposing` row: the cron must leave it alone.
  await disposeRemoved(env);
  await processPending(env, { fetch: () => assert.fail("unexpected provider request") });
  assert.equal((await read()).status, "completed");
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recordings").first("n"), 1);
});

test("a replayed upload after the audio is gone recreates no object and resurrects no job", async (t) => {
  const { env, bucket, call, read, record, deliver, backdate } = await setup(t);
  const blob = await record();
  await deliver();
  await backdate(blob, 8 * DAY);
  await removeDeliveredAudio(env);

  assert.equal((await call("PUT", "", manifest)).status, 200);
  assert.equal((await call("PUT", "parts/0", body)).status, 200);
  assert.equal((await (await call("POST", "complete")).json()).status, "completed");
  assert.equal(bucket.objects.size, 0);
  const current = await read();
  assert.equal(current.status, "completed");
  assert.equal(typeof current.audioDeletedAt, "number");
  // An explicit owner deletion also applies when the retention pass already removed the audio.
  const ended = await call("DELETE", "");
  assert.equal(ended.status, 204);
  await processPending(env, { fetch: () => assert.fail("unexpected provider request") });
  assert.equal(bucket.objects.size, 0);
});

test("discarding a recording whose audio is already gone finishes and leaves no delivery row", async (t) => {
  const { env, db, bucket, call, record, deliver, backdate } = await setup(t);
  const blob = await record();
  await deliver();
  await backdate(blob, 8 * DAY);
  await removeDeliveredAudio(env);
  // A late provider failure left the transcript object in R2.
  await db.prepare("UPDATE account_recordings SET status='failed',detail='provider_rejected' WHERE blob_id=?")
    .bind(blob).run();
  assert.equal((await call("DELETE", "")).status, 204);
  await disposeRemoved(env);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recordings").first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recording_delivery").first("n"), 0);
  assert.equal(bucket.objects.size, 0);
  // A repeated delete of a recording that is already gone is still acknowledged.
  assert.equal((await call("DELETE", "")).status, 204);
});

test("a meeting delete and an account delete after the audio is gone leave no delivery row behind", async (t) => {
  const { env, db, bucket, record, deliver, backdate } = await setup(t);
  const mine = await record();
  const theirs = await record({ user: "two" });
  for (const where of [{}, { user: "two" }]) await deliver(where);
  for (const blob of [mine, theirs]) await backdate(blob, 8 * DAY);
  await removeDeliveredAudio(env);
  assert.equal(bucket.objects.size, 0);
  const rows = () => db.prepare("SELECT COUNT(*) AS n FROM account_recording_delivery").first("n");
  assert.equal(await rows(), 2);

  await db.prepare("UPDATE account_meetings SET deleted=1 WHERE user_id='one'").run();
  await disposeRemoved(env);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recordings WHERE user_id='one'").first("n"), 0);
  assert.equal(await rows(), 1);

  const request = new Request("https://fixture.invalid/", { method: "POST", body: JSON.stringify({ confirmation: "DELETE" }) });
  assert.equal((await deleteAccount(request, env, "two")).status, 202);
  assert.equal(await rows(), 0);
  await disposeRemoved(env);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_disposals").first("n"), 0);
});

test("the delivery schema and its version triggers apply twice without disturbing a stored row", async (t) => {
  const { env, db, record, deliver, delivery } = await setup(t);
  const blob = await record();
  await deliver();
  const before = await delivery(blob);
  for (const name of ["account-recording-delivery.sql", "account-versions.sql"]) await db.exec(sqlFile(name));
  assert.deepEqual(await delivery(blob), before);
  assert.equal((await recordingsFor(env, "one"))[0].deliveredAt, before.delivered_at);
  // The CHECK is what keeps an empty row from existing.
  await assert.rejects(
    db.prepare("INSERT INTO account_recording_delivery(blob_id) VALUES ('synthetic')").run(),
    /CHECK|constraint/i,
  );
});

test("M22: GET auth/session advertises features.audioDelivery and Worker POST delivered enables 7-day retention", async (t) => {
  const db = openAccountDatabase();
  const bucket = memoryRecordingBucket();
  const codes = new Map();
  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUDIO: bucket,
    ACCOUNT_AUTH_SECRET: "synthetic-delivery-worker-secret-never-deployed",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_ENABLE_TRANSCRIPTION: "yes",
    ACCOUNT_DEEPGRAM_KEY: "fixture",
    ACCOUNT_AUDIO_RETENTION_DAYS: "7",
    ACCOUNT_MAILER: {
      async fetch(_url, options) {
        const { email, code } = JSON.parse(options.body);
        codes.set(email, code);
        return new Response(null, { status: 204 });
      },
    },
  };
  t.after(() => db.close());
  const api = async (method, route, { token, body } = {}) => {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) {
      const bin = body instanceof Uint8Array;
      headers.set("content-type", bin ? "application/octet-stream" : "application/json");
      if (!bin) body = JSON.stringify(body);
    }
    const res = await accountWorker.fetch(new Request(`https://halle.test/account/v1${route}`, { method, headers, body }), env);
    return { status: res.status, body: await res.json().catch(() => null) };
  };
  const start = await api("POST", "/auth/email/start", { body: { email: "mac@example.test" } });
  const { token } = (await api("POST", "/auth/email/verify", {
    body: { challengeId: start.body.challengeId, code: codes.get("mac@example.test") },
  })).body;
  const session = await api("GET", "/auth/session", { token });
  assert.equal(session.status, 200);
  assert.equal(session.body.features.audioDelivery, true);

  const meetingId = randomUUID(), recordingId = randomUUID();
  assert.equal((await api("PUT", `/meetings/${meetingId}`, {
    token, body: { title: "Entrega Mac", startAt: "2026-11-20T10:00:00Z", endAt: "2026-11-20T10:30:00Z", baseRevision: 0, mutationId: randomUUID() },
  })).status, 200);
  const recRoute = `/meetings/${meetingId}/recordings/${recordingId}`;
  assert.equal((await api("PUT", recRoute, { token, body: manifest })).status, 200);
  assert.equal((await api("PUT", `${recRoute}/parts/0`, { token, body })).status, 200);
  assert.equal((await api("POST", `${recRoute}/complete`, { token, body: {} })).status, 200);
  await processPending(env, { fetch: deepgramTurn("Texto entregado.") });

  const delivered = await api("POST", `${recRoute}/delivered`, { token, body: {} });
  assert.equal(delivered.status, 200);
  assert.equal(typeof delivered.body.deliveredAt, "number");
  assert.equal(delivered.body.audioDeletedAt, null);
  const blob = await db.prepare("SELECT blob_id FROM account_recordings WHERE id=?").bind(recordingId).first("blob_id");
  await db.prepare("UPDATE account_recording_delivery SET delivered_at=? WHERE blob_id=?").bind(Date.now() - 8 * DAY, blob).run();
  await removeDeliveredAudio(env);
  assert.equal(bucket.objects.size, 0);
  assert.equal(await recordingTranscript(env, [(await db.prepare("SELECT user_id FROM account_recordings WHERE id=?").bind(recordingId).first("user_id")), meetingId, recordingId]), line("Texto entregado."));
});
