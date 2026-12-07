import test from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { openAccountDatabase, memoryRecordingBucket } from "../test-support/account.mjs";
import {
  disposeRemoved,
  handleRecording,
  processPending,
  recordingTranscript,
  recordingsFor,
} from "../src/account-recording.mjs";

const body = new Uint8Array([0x52, 0x49, 0x46, 0x46, 0, 1, 2, 3]);
const manifest = {
  size: body.length,
  sha256: createHash("sha256").update(body).digest("hex"),
  consent: true,
  mimeType: "audio/wav",
  provider: "deepgram",
};

async function setup(t) {
  const db = openAccountDatabase();
  const bucket = memoryRecordingBucket();
  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUDIO: bucket,
    ACCOUNT_ENABLE_TRANSCRIPTION: "yes",
    ACCOUNT_DEEPGRAM_KEY: "fixture",
    ACCOUNT_SPEECHMATICS_KEY: "fixture",
    ACCOUNT_SPEECHMATICS_REGION: "eu1",
    ACCOUNT_SPEECHMATICS_TRAINING_OPT_OUT: "confirmed",
    ACCOUNT_RELAXED_LIMITS: "yes",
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
  const call = async (method, tail, data, user = "one") => {
    const request = new Request("https://fixture.invalid/", {
      method,
      body: data instanceof Uint8Array ? data : data === undefined ? undefined : JSON.stringify(data),
    });
    return handleRecording(request, env, user, "meeting", "recording", tail);
  };
  const queue = async (spec = manifest) => {
    assert.equal((await call("PUT", "", spec)).status, 200);
    assert.equal((await call("PUT", "parts/0", body)).status, 200);
    assert.equal((await (await call("POST", "complete")).json()).status, "queued");
  };
  const read = async (user = "one") => (await call("GET", "", undefined, user)).json();
  return { env, db, bucket, call, queue, read };
}

test("a phone can privately store audio and the owner downloads the same bytes with no transcription job", async (t) => {
  const { env, call } = await setup(t);
  env.ACCOUNT_ALLOWED_PROVIDERS = "";
  const storageOnly = { ...manifest, provider: "hall-e" };
  assert.equal((await call("PUT", "", storageOnly)).status, 200);
  assert.equal((await call("GET", "audio")).status, 409);
  assert.equal((await call("PUT", "parts/0", body)).status, 200);
  for (let replay = 0; replay < 2; replay++) {
    assert.equal((await (await call("POST", "complete")).json()).status, "stored");
    await processPending(env, { selectLocalProcessor: () => assert.fail("unexpected job"), fetch: () => assert.fail("unexpected provider") });
  }
  const [entry] = await recordingsFor(env, "one", { lazy: true });
  assert.equal(entry.audioAvailable, true);
  assert.equal(entry.audioSha256, manifest.sha256);
  assert.equal(entry.transcriptAvailable, false);
  const playback = await call("GET", "audio");
  assert.equal(playback.headers.get("Content-Type"), manifest.mimeType);
  assert.equal(playback.headers.get("Content-Length"), String(body.length));
  assert.deepEqual(new Uint8Array(await playback.arrayBuffer()), body);
  assert.equal((await call("GET", "audio", undefined, "two")).status, 404);
  assert.equal((await call("POST", "delivered")).status, 409);
  assert.equal((await call("PUT", "", { ...manifest, transcribeStored: true })).status, 400);
  env.ACCOUNT_ALLOWED_PROVIDERS = "deepgram";
  assert.equal((await call("PUT", "", manifest)).status, 409);
  assert.equal((await call("PUT", "", { ...manifest, transcribeStored: true, size: body.length + 1 })).status, 409);
  assert.equal((await (await call("PUT", "", { ...manifest, transcribeStored: true })).json()).status, "queued");
  assert.equal((await call("DELETE", "")).status, 204);
  assert.equal((await call("GET", "audio")).status, 410);
});

test("replay repairs R2 IO interrupted after the write, without accepting a different part or manifest", async (t) => {
  const { env, bucket, call, read } = await setup(t);
  await call("PUT", "", manifest);
  const original = bucket.put.bind(bucket);
  bucket.put = async (...args) => {
    await original(...args);
    throw new Error("lost acknowledgement");
  };
  await assert.rejects(call("PUT", "parts/0", body), /acknowledgement/);
  bucket.put = original;
  assert.equal((await call("POST", "complete")).status, 409);
  assert.equal((await call("PUT", "parts/0", body.subarray(0, 4))).status, 400);
  assert.equal(
    (
      await call(
        "PUT",
        "parts/0",
        body.map((b) => b + 1),
      )
    ).status,
    409,
  );
  assert.equal((await call("PUT", "", { ...manifest, mimeType: "audio/mp4" })).status, 409);
  await call("PUT", "parts/0", body);
  assert.equal((await call("POST", "complete")).status, 200);
  assert.equal((await read()).status, "queued");
  assert.equal(bucket.objects.size, 1);
  assert.deepEqual(await recordingsFor(env, "two"), []);
});

test("a verified size without the declared full file digest never reaches the processor", async (t) => {
  const { env, call, read } = await setup(t);
  await call("PUT", "", { ...manifest, sha256: "a".repeat(64) });
  await call("PUT", "parts/0", body);
  assert.equal((await call("POST", "complete")).status, 409);
  await processPending(env, { fetch: () => assert.fail("unexpected processor") });
  assert.equal((await read()).status, "uploading");
});

test("a dropped provider acknowledgement or expired submission claim requires review and never resubmits", async (t) => {
  const { env, db, queue, call, read } = await setup(t);
  await queue();
  let calls = 0;
  async function lostAck(_, { body: sent }) {
    calls++;
    assert.deepEqual(new Uint8Array(await new Response(sent).arrayBuffer()), body);
    throw new Error("provider accepted, connection dropped");
  }
  await Promise.all([processPending(env, { fetch: lostAck }), processPending(env, { fetch: lostAck })]);
  assert.equal((await read()).status, "review");
  await call("POST", "complete");
  await processPending(env, { fetch: lostAck });
  assert.equal(calls, 1);
  await db.prepare("UPDATE account_recordings SET status='submitting',next_at=1,detail=NULL").run();
  await processPending(env, { fetch: lostAck });
  assert.equal((await read()).detail, "submission_uncertain");
  assert.equal(calls, 1);
});

test("Speechmatics uses the consented region and persists the remote job before retry-safe polling", async (t) => {
  const { env, queue, read } = await setup(t);
  const spec = { ...manifest, provider: "speechmatics", region: "eu1" };
  await queue(spec);
  let at = Date.now(),
    submitted = 0,
    polls = 0,
    reference;
  const options = {
    now: () => at,
    fetch: async (url, init) => {
      const address = new URL(url);
      assert.equal(address.hostname, "eu1.asr.api.speechmatics.com");
      if (init.method === "POST") {
        submitted++;
        const payload = await new Response(init.body).text();
        assert.match(payload, /"model":"melia-1"/);
        reference = /"reference":"([^"]+)"/.exec(payload)[1];
        return Response.json({ id: "remote_fixture" }, { status: 201 });
      }
      if (address.pathname.endsWith("/transcript"))
        return Response.json({
          results: [
            { type: "word", start_time: 1.25, end_time: 1.5, alternatives: [{ content: "Hola", speaker: "S1" }] },
            { type: "punctuation", attaches_to: "previous", is_eos: true, alternatives: [{ content: "." }] },
          ],
        });
      polls++;
      return polls === 1
        ? new Response(null, { status: 503 })
        : Response.json({ job: { id: "remote_fixture", status: "done", tracking: { reference } } });
    },
  };
  env.ACCOUNT_SPEECHMATICS_REGION = "us1";
  await processPending(env, options);
  assert.equal(submitted, 0);
  assert.equal((await read()).detail, "provider_unconfigured");
  env.ACCOUNT_SPEECHMATICS_REGION = "eu1";
  at += 61_000;
  await processPending(env, options);
  assert.equal((await read()).status, "processing");
  at += 61_000;
  await processPending(env, options);
  assert.equal((await read()).status, "processing");
  at += 61_000;
  await processPending(env, options);
  assert.equal((await read()).transcript, "[0:00:01.250–0:00:01.500 · S1] Hola.");
  assert.equal(submitted, 1);
  assert.equal(polls, 2);
});

test("delete hides account artifacts immediately and resumes interrupted garbage collection", async (t) => {
  const { env, db, bucket, queue, call } = await setup(t);
  await queue();
  // A different user's recording with the same client identifiers has independent private storage.
  await call("PUT", "", manifest, "two");
  await call("PUT", "parts/0", body, "two");
  assert.equal(bucket.objects.size, 2);
  await db.prepare("UPDATE account_meetings SET deleted=1 WHERE user_id='one'").run();
  assert.equal((await call("GET", "")).status, 410);
  const del = bucket.delete.bind(bucket);
  bucket.delete = async () => {
    throw new Error("temporary storage failure");
  };
  const noSend = { fetch: () => assert.fail("unexpected provider request") };
  await assert.rejects(processPending(env, noSend), /storage failure/);
  bucket.delete = del;
  await processPending(env, noSend);
  assert.equal(bucket.objects.size, 1);
  assert.equal((await db.prepare("SELECT COUNT(*) n FROM account_recording_parts").first()).n, 1);
  assert.equal((await call("GET", "", undefined, "two")).status, 200);
  const week = 7 * 24 * 60 * 60 * 1000;
  await processPending(env, { ...noSend, now: () => Date.now() + week + 10_000 });
  assert.equal(bucket.objects.size, 0);
});

test("Deepgram publishes the returned turn boundaries and speaker IDs using desktop model options", async (t) => {
  const { env, queue, read } = await setup(t);
  await queue();
  await processPending(env, {
    fetch: async (url, options) => {
      assert.equal(url.searchParams.get("mip_opt_out"), "true");
      assert.equal(url.searchParams.get("model"), "nova-3");
      assert.equal(url.searchParams.get("diarize_model"), "v2");
      assert.deepEqual(new Uint8Array(await new Response(options.body).arrayBuffer()), body);
      return Response.json({
        results: {
          channels: [{ alternatives: [{ transcript: "Hola. Sí." }] }],
          utterances: [
            { speaker: 0, start: 1, end: 2.1, transcript: "Hola." },
            { speaker: 1, start: 5, end: 6.22, transcript: "Sí." },
          ],
        },
      });
    },
  });
  assert.equal(
    (await read()).transcript,
    "[0:00:01.000–0:00:02.100 · S0] Hola.\n[0:00:05.000–0:00:06.220 · S1] Sí.",
  );
});

test("a provider redirect stops locally and cannot forward audio or the authorization header", async (t) => {
  const { env, queue, read } = await setup(t);
  await queue();
  let calls = 0;
  const send = async (url, options) => {
    calls++;
    assert.equal(new URL(url).hostname, "api.deepgram.com");
    assert.equal(options.redirect, "manual");
    await new Response(options.body).arrayBuffer();
    return Response.redirect("https://fixture.invalid/no-follow", 307);
  };
  await processPending(env, { fetch: send });
  await processPending(env, { fetch: send });
  assert.equal((await read()).status, "failed");
  assert.equal(calls, 1);
});

test("Speechmatics accepts UU or missing speaker tokens without discarding the transcript", async (t) => {
  const { env, queue, read } = await setup(t);
  await queue({ ...manifest, provider: "speechmatics", region: "eu1" });
  let at = Date.now(),
    reference;
  const options = {
    now: () => at,
    fetch: async (url, init) => {
      const address = new URL(url);
      if (init.method === "POST") {
        const payload = await new Response(init.body).text();
        reference = /"reference":"([^"]+)"/.exec(payload)[1];
        return Response.json({ id: "remote_uu" }, { status: 201 });
      }
      if (address.pathname.endsWith("/transcript")) {
        return Response.json({
          results: [
            { type: "word", start_time: 1.0, end_time: 1.4, alternatives: [{ content: "Hola", speaker: "UU" }] },
            { type: "punctuation", attaches_to: "previous", is_eos: true, alternatives: [{ content: "." }] },
            { type: "word", start_time: 1.6, end_time: 2.0, alternatives: [{ content: "Mundo", speaker: "S1" }] },
            { type: "punctuation", attaches_to: "previous", is_eos: true, alternatives: [{ content: "." }] },
          ],
        });
      }
      return Response.json({ job: { id: "remote_uu", status: "done", tracking: { reference } } });
    },
  };
  await processPending(env, options);
  at += 61_000;
  await processPending(env, options);
  const done = await read();
  assert.equal(done.status, "completed");
  assert.equal(done.transcript, "[0:00:01.000–0:00:01.400] Hola.\n[0:00:01.600–0:00:02.000 · S1] Mundo.");
});

test("uploading while a stale recording is disposing on a live meeting returns retryable 503", async (t) => {
  const { env, db, call } = await setup(t);
  assert.equal((await call("PUT", "", manifest)).status, 200);
  await db.prepare("UPDATE account_recordings SET status='disposing' WHERE user_id='one'").run();
  const initRes = await call("PUT", "", manifest);
  assert.equal(initRes.status, 503);
  assert.equal((await initRes.json()).error, "upload_disposing");
  assert.equal((await call("PUT", "parts/0", body)).status, 503);
  assert.equal((await call("POST", "complete", {})).status, 503);
  assert.equal((await call("GET", "")).status, 404);
  await db.prepare("UPDATE account_meetings SET deleted=1 WHERE user_id='one'").run();
  assert.equal((await call("PUT", "", manifest)).status, 410);
});

test("a stored part missing from R2 or of the wrong size is requested again, keeping the parts that are present", async (t) => {
  const { db, bucket, call, read } = await setup(t);
  const MiB = 1024 * 1024;
  const large = new Uint8Array(8 * MiB + 8).map((_, i) => i % 251);
  const spec = { ...manifest, size: large.length, sha256: createHash("sha256").update(large).digest("hex") };
  const first = large.subarray(0, 8 * MiB),
    second = large.subarray(8 * MiB);
  await call("PUT", "", spec);
  assert.equal((await call("PUT", "parts/0", first)).status, 200);
  assert.equal((await call("PUT", "parts/1", second)).status, 200);
  const [kept, lost] = [...bucket.objects.keys()].sort();
  bucket.objects.delete(lost);
  const stored = () => db.prepare("SELECT part_index, stored FROM account_recording_parts ORDER BY part_index").all();
  const missing = await call("POST", "complete");
  assert.equal(missing.status, 409);
  assert.equal((await missing.json()).error, "missing_parts");
  assert.deepEqual((await stored()).results.map((p) => p.stored), [1, 0]);
  assert.equal(bucket.objects.get(kept).size, 8 * MiB);
  assert.equal((await call("PUT", "parts/1", second.map((b) => b + 1))).status, 409);
  assert.equal((await call("PUT", "parts/1", second)).status, 200);
  assert.equal((await (await call("POST", "complete")).json()).status, "queued");

  // A truncated object is replaced only by the bytes matching the part's reserved digest.
  const { call: other, bucket: otherBucket, read: otherRead } = await setup(t);
  await other("PUT", "", manifest);
  await other("PUT", "parts/0", body);
  const [only] = otherBucket.objects.keys();
  await otherBucket.put(only, body.subarray(0, 3));
  assert.equal((await (await other("POST", "complete")).json()).error, "missing_parts");
  assert.equal((await otherRead()).status, "uploading");
  await other("PUT", "parts/0", body);
  assert.deepEqual(otherBucket.objects.get(only).bytes, body);
  assert.equal((await (await other("POST", "complete")).json()).status, "queued");
  assert.equal((await read()).status, "queued");
});

test("a transcript over 8 MiB keeps its audio and provider reference until the owner discards the recording", async (t) => {
  const { env, db, bucket, queue, call, read } = await setup(t);
  await queue();
  const turn = { speaker: 0, start: 0, end: 1, transcript: "x".repeat(8 * 1024 * 1024) };
  await processPending(env, {
    fetch: async () =>
      Response.json({
        metadata: { request_id: "dg-fixture-request" },
        results: { channels: [{ alternatives: [{ transcript: "x" }] }], utterances: [turn] },
      }),
  });
  const held = await read();
  assert.equal(held.status, "review");
  assert.equal(held.detail, "transcript_unreadable_or_oversize");
  assert.equal(held.transcript, null);
  const row = () => db.prepare("SELECT status, provider_job FROM account_recordings WHERE user_id='one'").first();
  assert.equal((await row()).provider_job, "dg-fixture-request");
  const week = 7 * 24 * 60 * 60 * 1000;
  const noSend = { fetch: () => assert.fail("unexpected provider request"), now: () => Date.now() + 2 * week };
  await processPending(env, noSend);
  assert.equal(bucket.objects.size, 1);
  assert.equal((await read()).status, "review");
  assert.equal((await call("DELETE", "", undefined, "two")).status, 204);
  assert.equal((await read()).status, "review");

  const discard = await call("DELETE", "");
  assert.equal(discard.status, 204);
  assert.equal((await call("DELETE", "")).status, 204);
  assert.equal((await call("GET", "")).status, 410);
  assert.deepEqual(await recordingsFor(env, "one"), []);
  assert.equal((await row()).status, "disposing");
  await processPending(env, noSend);
  assert.equal(bucket.objects.size, 0);
  assert.equal(await row(), null);
  assert.equal((await call("DELETE", "")).status, 204);
});

test("a provider response over 12 MiB keeps Deepgram's request header until discarded", async (t) => {
  const { env, db, queue, call, read } = await setup(t);
  await queue();
  await processPending(env, {
    fetch: async () =>
      new Response(new Uint8Array(12 * 1024 * 1024 + 1), { headers: { "dg-request-id": "dg-header-request" } }),
  });
  assert.equal((await read()).detail, "transcript_unreadable_or_oversize");
  const job = await db.prepare("SELECT provider_job FROM account_recordings WHERE user_id='one'").first("provider_job");
  assert.equal(job, "dg-header-request");
  assert.equal((await call("DELETE", "")).status, 204);
});

const MiB = 1024 * 1024;
const deepgramTurn = (transcript) => async () =>
  Response.json({
    metadata: { request_id: "dg-large-request" },
    results: { channels: [{ alternatives: [{ transcript: "x" }] }], utterances: [{ speaker: 0, start: 0, end: 1, transcript }] },
  });

test("a transcript over 512 KiB and up to 8 MiB completes, is kept in R2 under the recording and served on request", async (t) => {
  const { env, db, bucket, queue, read } = await setup(t);
  await queue();
  const words = "é".repeat(4 * MiB - 64);
  await processPending(env, { fetch: deepgramTurn(words) });
  const expected = `[0:00:00.000–0:00:01.000 · S0] ${words}`;
  const bytes = new TextEncoder().encode(expected).length;
  assert.ok(bytes > 512 * 1024 && bytes <= 8 * MiB);
  const done = await read();
  assert.equal(done.status, "completed");
  assert.equal(done.detail, null);
  assert.equal(done.transcript, null);
  assert.equal(done.transcriptStoredSeparately, true);
  const blob = await db.prepare("SELECT blob_id, transcript, provider_job FROM account_recordings").first();
  assert.equal(blob.transcript, null);
  assert.equal(blob.provider_job, "dg-large-request");
  const stored = bucket.objects.get(`recordings/${blob.blob_id}/transcript`);
  assert.equal(stored.size, bytes);
  assert.equal(stored.httpMetadata.contentType, "text/plain; charset=utf-8");
  assert.equal(await recordingTranscript(env, ["one", "meeting", "recording"]), expected);
  assert.equal(await recordingTranscript(env, ["two", "meeting", "recording"]), null);
  const [lazy] = await recordingsFor(env, "one", { lazy: true });
  assert.deepEqual(
    { transcript: lazy.transcript, available: lazy.transcriptAvailable, bytes: lazy.transcriptBytes },
    { transcript: null, available: true, bytes },
  );
  assert.equal("transcriptStoredSeparately" in lazy, false);

  // Deleting the meeting disposes of the audio and the stored text together.
  await db.prepare("UPDATE account_meetings SET deleted=1 WHERE user_id='one'").run();
  await disposeRemoved(env);
  assert.equal(bucket.objects.size, 0);
  assert.equal(await db.prepare("SELECT COUNT(*) n FROM account_recording_transcripts").first("n"), 0);
});

test("a stored transcript published after its meeting was removed is not left behind in R2", async (t) => {
  const { env, db, bucket, queue } = await setup(t);
  await queue();
  const provider = deepgramTurn("x".repeat(600 * 1024));
  await processPending(env, {
    fetch: async (...args) => {
      // The owner deletes the meeting and disposal finishes while the provider is still answering.
      await db.prepare("UPDATE account_meetings SET deleted=1 WHERE user_id='one'").run();
      await disposeRemoved(env);
      return provider(...args);
    },
  });
  assert.equal(bucket.objects.size, 0);
  assert.equal(await db.prepare("SELECT COUNT(*) n FROM account_recording_transcripts").first("n"), 0);
});

test("small transcripts stay inline and keep the original shape; the lazy listing reports their UTF-8 size", async (t) => {
  const { env, queue } = await setup(t);
  await queue();
  await processPending(env, { fetch: deepgramTurn("Sí, señor.") });
  const transcript = "[0:00:00.000–0:00:01.000 · S0] Sí, señor.";
  const [inline] = await recordingsFor(env, "one");
  assert.deepEqual(Object.keys(inline), ["id", "meetingId", "status", "detail", "transcript", "partSize", "provider",
    "region", "audioSha256", "deliveredAt", "audioDeletedAt"]);
  assert.deepEqual([inline.audioSha256, inline.deliveredAt, inline.audioDeletedAt], [manifest.sha256, null, null]);
  assert.equal(inline.transcript, transcript);
  const [lazy] = await recordingsFor(env, "one", { lazy: true });
  assert.deepEqual(lazy, {
    ...inline,
    audioAvailable: true,
    transcript: null,
    transcriptAvailable: true,
    transcriptBytes: new TextEncoder().encode(transcript).length,
  });
  assert.equal(await recordingTranscript(env, ["one", "meeting", "recording"]), transcript);
});

test("a queued recording has no transcript to serve and the lazy listing says so", async (t) => {
  const { env, queue } = await setup(t);
  await queue();
  const [lazy] = await recordingsFor(env, "one", { lazy: true });
  assert.equal(lazy.status, "queued");
  assert.equal(lazy.transcriptAvailable, false);
  assert.equal(lazy.transcriptBytes, null);
  assert.equal(await recordingTranscript(env, ["one", "meeting", "recording"]), null);
});

// ADR 0010: the operator, not the client, chooses the processor and its region.
test("ADR 0010 providers: the operator's list decides, and an omitted list rejects every upload", async (t) => {
  const { env, db, call } = await setup(t);
  const speechmatics = { ...manifest, provider: "speechmatics", region: "eu1" };
  const stored = () => db.prepare("SELECT COUNT(*) AS n FROM account_recordings").first("n");

  // An omitted list is a configuration error, not permission for whatever the client asked for.
  delete env.ACCOUNT_RELAXED_LIMITS;
  for (const spec of [manifest, speechmatics]) {
    const refused = await call("PUT", "", spec);
    assert.equal(refused.status, 400);
    assert.deepEqual(await refused.json(), { error: "provider_not_allowed" });
  }
  assert.equal(await stored(), 0);

  // A shape the manifest itself rejects stays invalid_manifest, list or no list.
  assert.deepEqual(await (await call("PUT", "", { ...manifest, provider: "whisper" })).json(), { error: "invalid_manifest" });
  assert.deepEqual(await (await call("PUT", "", { ...speechmatics, region: "ap1" })).json(), { error: "invalid_manifest" });

  // A region-less Speechmatics entry only permits ACCOUNT_SPEECHMATICS_REGION, never an unprocessable region.
  env.ACCOUNT_ALLOWED_PROVIDERS = " Speechmatics , deepgram ";
  assert.equal((await call("PUT", "", speechmatics)).status, 200);
  assert.deepEqual(await (await call("PUT", "", { ...speechmatics, region: "us1" })).json(), { error: "provider_not_allowed" });
  assert.equal((await call("PUT", "", { ...speechmatics, mimeType: "audio/mp4" })).status, 409);

  // Without ACCOUNT_SPEECHMATICS_REGION or with a mismatched region, Speechmatics uploads are rejected up front.
  const originalRegion = env.ACCOUNT_SPEECHMATICS_REGION;
  delete env.ACCOUNT_SPEECHMATICS_REGION;
  assert.deepEqual(await (await call("PUT", "", speechmatics, "two")).json(), { error: "provider_not_allowed" });
  env.ACCOUNT_ALLOWED_PROVIDERS = "speechmatics:eu1";
  assert.deepEqual(await (await call("PUT", "", speechmatics, "two")).json(), { error: "provider_not_allowed" });
  env.ACCOUNT_SPEECHMATICS_REGION = "us1";
  assert.deepEqual(await (await call("PUT", "", speechmatics, "two")).json(), { error: "provider_not_allowed" });
  env.ACCOUNT_SPEECHMATICS_REGION = originalRegion;

  // An entry with a region pins it, and the other provider is then refused.
  const other = async (spec, user) => (await call("PUT", "", spec, user)).json();
  env.ACCOUNT_ALLOWED_PROVIDERS = "speechmatics:eu1";
  assert.deepEqual(await other({ ...speechmatics, region: "us1" }, "two"), { error: "provider_not_allowed" });
  assert.deepEqual(await other(manifest, "two"), { error: "provider_not_allowed" });
  // A replay of an accepted manifest is refused once the operator withdraws that provider.
  env.ACCOUNT_ALLOWED_PROVIDERS = "deepgram";
  assert.deepEqual(await (await call("PUT", "", speechmatics)).json(), { error: "provider_not_allowed" });

  // One unrecognised or malformed entry invalidates the whole list, so a typo rejects uploads.
  for (const value of ["", "deepgram,whisper", "deepgram:us1", "speechmatics:eu1:extra", "  ", 7,
    "deepgram,constructor", "constructor:eu1", "__proto__"]) {
    env.ACCOUNT_ALLOWED_PROVIDERS = value;
    assert.deepEqual(await other(manifest, "two"), { error: "provider_not_allowed" });
  }
  assert.equal(await stored(), 1);

  // The flag only substitutes for an omitted list; a configured one stays enforced.
  env.ACCOUNT_RELAXED_LIMITS = "yes";
  env.ACCOUNT_ALLOWED_PROVIDERS = "speechmatics:eu1";
  assert.deepEqual(await other(manifest, "two"), { error: "provider_not_allowed" });
  delete env.ACCOUNT_ALLOWED_PROVIDERS;
  assert.equal((await call("PUT", "", manifest, "two")).status, 200);
  assert.equal(await stored(), 2);
});

test("an explicit deletion during a provider request suppresses the late result and preserves the tombstone", async t => {
  const { env, db, queue, call, bucket } = await setup(t);
  await queue();
  let submissions = 0;
  await processPending(env, {
    fetch: async () => {
      submissions++;
      assert.equal((await call("DELETE", "")).status, 204);
      await disposeRemoved(env);
      return new Response(JSON.stringify(deepgramTurn("Synthetic late result")));
    },
  });
  assert.equal(submissions, 1);
  assert.equal((await call("PUT", "", manifest)).status, 410);
  assert.equal(await recordingTranscript(env, ["one", "meeting", "recording"]), null);
  assert.equal(bucket.objects.size, 0);
  assert.equal(await db.prepare("SELECT count(*) AS n FROM account_recording_tombstones").first("n"), 1);
  await processPending(env, {fetch: () => assert.fail("a deleted job cannot run again")});
});

test("M21: provider 401/402/403 stays recoverable on backoff during submit and poll and succeeds once credentials recover", async t => {
  const { env, db, bucket, queue, read } = await setup(t);
  await queue();
  let at = Date.now();
  const statuses = [401, 402, 403];
  let calls = 0;
  const deepgramFetch = async (_url, options) => {
    await new Response(options.body).arrayBuffer();
    const status = statuses[calls++];
    if (status) return new Response(null, { status });
    return Response.json({
      results: {
        channels: [{ alternatives: [{ transcript: "Recuperado." }] }],
        utterances: [{ speaker: 0, start: 0, end: 1, transcript: "Recuperado." }],
      },
    });
  };
  for (let i = 0; i < 3; i++) {
    await processPending(env, { now: () => at, fetch: deepgramFetch });
    const state = await read();
    assert.equal(state.status, "queued", `HTTP ${statuses[i]} must not mark recording failed`);
    assert.equal(state.detail, "provider_credentials");
    assert.equal(bucket.objects.size, 1);
    // Inside the 5-minute backoff window, the job waits rather than hammering the provider.
    await processPending(env, { now: () => at + 4 * 60_000, fetch: () => assert.fail("must respect credential backoff") });
    at += 5 * 60_000 + 1000;
  }
  await processPending(env, { now: () => at, fetch: deepgramFetch });
  const completed = await read();
  assert.equal(completed.status, "completed");
  assert.equal(completed.detail, null);
  assert.equal(completed.transcript, "[0:00:00.000–0:00:01.000 · S0] Recuperado.");
  assert.equal(calls, 4);

  // Speechmatics 402 during polling keeps status='processing' and preserves provider_job.
  const sm = await setup(t);
  await sm.queue({ ...manifest, provider: "speechmatics", region: "eu1" });
  let smAt = Date.now(), smReference, smPolls = 0;
  const smFetch = async (url, init) => {
    const address = new URL(url);
    if (init.method === "POST") {
      const payload = await new Response(init.body).text();
      smReference = /"reference":"([^"]+)"/.exec(payload)[1];
      return Response.json({ id: "sm_cred_job" }, { status: 201 });
    }
    if (address.pathname.endsWith("/transcript")) {
      return Response.json({
        results: [{ type: "word", start_time: 0.5, end_time: 1.0, alternatives: [{ content: "Listo", speaker: "S1" }] }],
      });
    }
    smPolls++;
    if (smPolls === 1) return new Response(null, { status: 402 });
    return Response.json({ job: { id: "sm_cred_job", status: "done", tracking: { reference: smReference } } });
  };
  await processPending(sm.env, { now: () => smAt, fetch: smFetch });
  assert.equal((await sm.read()).status, "processing");
  smAt += 20_000;
  await processPending(sm.env, { now: () => smAt, fetch: smFetch });
  assert.equal((await sm.read()).status, "processing");
  assert.equal((await sm.read()).detail, "provider_credentials");
  assert.equal(
    await sm.db.prepare("SELECT provider_job FROM account_recordings WHERE user_id='one'").first("provider_job"),
    "sm_cred_job",
  );
  smAt += 5 * 60_000 + 1000;
  await processPending(sm.env, { now: () => smAt, fetch: smFetch });
  assert.equal((await sm.read()).status, "completed");
  assert.equal((await sm.read()).transcript, "[0:00:00.500–0:00:01.000 · S1] Listo");
});

test("M21: owner-safe POST requeue recovers failed, review and backed-off recordings without deleting R2 audio", async t => {
  const { env, db, bucket, call, queue, read } = await setup(t);
  await queue();
  // A hard 400 marks the row failed while R2 audio remains intact.
  await processPending(env, {
    fetch: async (_url, options) => {
      await new Response(options.body).arrayBuffer();
      return new Response(null, { status: 400 });
    },
  });
  assert.equal((await read()).status, "failed");
  assert.equal(bucket.objects.size, 1);

  // Another owner cannot requeue this recording.
  assert.equal((await call("POST", "requeue", {}, "two")).status, 404);
  // A withdrawn provider refuses requeue before changing state.
  env.ACCOUNT_ALLOWED_PROVIDERS = "speechmatics:eu1";
  assert.deepEqual(await (await call("POST", "requeue", {})).json(), { error: "provider_not_allowed" });
  assert.equal((await read()).status, "failed");
  env.ACCOUNT_ALLOWED_PROVIDERS = "deepgram";

  // Owner requeues failed recording: R2 audio stays intact, status returns to queued, onQueued fires.
  let kicked = 0;
  const requeueReq = new Request("https://fixture.invalid/", { method: "POST", body: "{}" });
  const requeued = await handleRecording(requeueReq, env, "one", "meeting", "recording", "requeue", {
    onQueued: () => kicked++,
  });
  assert.equal(requeued.status, 200);
  const bodyAfter = await requeued.json();
  assert.equal(bodyAfter.status, "queued");
  assert.equal(bodyAfter.detail, null);
  assert.equal(kicked, 1);
  assert.equal(bucket.objects.size, 1);

  // Review (submission_uncertain) is also safely requeueable, clearing stale provider_job.
  await db.prepare("UPDATE account_recordings SET status='review',detail='submission_uncertain',provider_job='stale_job' WHERE user_id='one'").run();
  const fromReview = await call("POST", "requeue", {});
  assert.equal(fromReview.status, 200);
  assert.equal((await fromReview.json()).status, "queued");
  assert.equal(await db.prepare("SELECT provider_job FROM account_recordings WHERE user_id='one'").first("provider_job"), null);

  // A processing recording in credential backoff keeps provider_job and resets next_at to 0.
  await db.prepare("UPDATE account_recordings SET status='processing',detail='provider_credentials',provider_job='live_job',next_at=? WHERE user_id='one'")
    .bind(Date.now() + 600_000).run();
  const fromProcessing = await call("POST", "requeue", {});
  assert.equal(fromProcessing.status, 200);
  assert.equal((await fromProcessing.json()).status, "processing");
  const procRow = await db.prepare("SELECT provider_job, next_at, detail FROM account_recordings WHERE user_id='one'").first();
  assert.deepEqual({ ...procRow }, { provider_job: "live_job", next_at: 0, detail: null });

  // Reset to queued and complete it; completed recordings cannot be requeued.
  await db.prepare("UPDATE account_recordings SET status='queued',provider_job=NULL,next_at=0 WHERE user_id='one'").run();
  await processPending(env, { fetch: deepgramTurn("Reencolado.") });
  assert.equal((await read()).status, "completed");
  assert.deepEqual(await (await call("POST", "requeue", {})).json(), { error: "recording_not_requeueable" });

  // Missing R2 audio fails closed with 410 audio_removed instead of queueing a doomed job.
  await db.prepare("UPDATE account_recordings SET status='failed',transcript=NULL WHERE user_id='one'").run();
  bucket.objects.clear();
  const missingAudio = await call("POST", "requeue", {});
  assert.equal(missingAudio.status, 410);
  assert.deepEqual(await missingAudio.json(), { error: "audio_removed" });
});

test("processPending drains multiple queued jobs per tick within maxJobs and maxDurationMs bounds", async t => {
  const { env, db } = await setup(t);
  const ids = ["rec-1", "rec-2", "rec-3", "rec-4", "rec-5", "rec-6"];
  for (const id of ids) {
    const req = (method, data) => new Request("https://fixture.invalid/", {
      method, body: data instanceof Uint8Array ? data : JSON.stringify(data),
    });
    assert.equal((await handleRecording(req("PUT", manifest), env, "one", "meeting", id, "")).status, 200);
    assert.equal((await handleRecording(req("PUT", body), env, "one", "meeting", id, "parts/0")).status, 200);
    assert.equal((await handleRecording(req("POST", {}), env, "one", "meeting", id, "complete")).status, 200);
  }
  let calls = 0;
  const fetchStub = async (_url, options) => {
    await new Response(options.body).arrayBuffer();
    const n = ++calls;
    return Response.json({
      results: { channels: [{ alternatives: [{ transcript: `Turno ${n}` }] }], utterances: [{ speaker: 0, start: 0, end: 1, transcript: `Turno ${n}` }] },
    });
  };
  // Bounded by maxJobs: first tick drains 3, second tick drains remaining 3.
  const first = await processPending(env, { fetch: fetchStub, maxJobs: 3 });
  assert.equal(first, 3);
  assert.equal(calls, 3);
  const doneAfterFirst = await db.prepare("SELECT COUNT(*) AS n FROM account_recordings WHERE status='completed'").first("n");
  assert.equal(doneAfterFirst, 3);

  const second = await processPending(env, { fetch: fetchStub, maxJobs: 8 });
  assert.equal(second, 3);
  assert.equal(calls, 6);
  const doneAfterSecond = await db.prepare("SELECT COUNT(*) AS n FROM account_recordings WHERE status='completed'").first("n");
  assert.equal(doneAfterSecond, 6);

  // Bounded by maxDurationMs: always processes at least 1 job, then stops once elapsed >= budget.
  const slowIds = ["slow-1", "slow-2"];
  for (const id of slowIds) {
    const req = (method, data) => new Request("https://fixture.invalid/", {
      method, body: data instanceof Uint8Array ? data : JSON.stringify(data),
    });
    await handleRecording(req("PUT", manifest), env, "one", "meeting", id, "");
    await handleRecording(req("PUT", body), env, "one", "meeting", id, "parts/0");
    await handleRecording(req("POST", {}), env, "one", "meeting", id, "complete");
  }
  let fakeNow = 1_000_000;
  const timed = await processPending(env, {
    now: () => fakeNow,
    maxJobs: 8,
    maxDurationMs: 10_000,
    fetch: async (...args) => {
      fakeNow += 12_000;
      return fetchStub(...args);
    },
  });
  assert.equal(timed, 1);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recordings WHERE status='queued'").first("n"), 1);
});
