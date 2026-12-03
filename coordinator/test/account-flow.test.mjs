import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { processPending } from "../src/account-recording.mjs";
import { memoryRecordingBucket, openAccountDatabase } from "../test-support/account.mjs";

const prefix = "https://halle.test/account/v1";
const verifiedEmail = "alex@example.test";
const transcriptText = "This is a synthetic account flow transcript.";
const startAt = "2026-11-20T14:00:00.000Z";
const endAt = "2026-11-20T14:30:00.000Z";

function accountFlow(t) {
  const directory = mkdtempSync(join(tmpdir(), "halle-account-flow-"));
  const path = join(directory, "accounts.sqlite");
  const codes = new Map();
  const env = {
    ACCOUNT_DB: openAccountDatabase(path),
    ACCOUNT_AUDIO: memoryRecordingBucket(),
    ACCOUNT_ENABLE_TRANSCRIPTION: "yes",
    ACCOUNT_DEEPGRAM_KEY: "fixture-provider-key",
    ACCOUNT_AUTH_SECRET: "synthetic-fixture-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_MAILER: {
      async fetch(url, options) {
        assert.equal(url, "https://mail.internal/email-code");
        const { email, code } = JSON.parse(options.body);
        codes.set(email, code);
        return new Response(null, { status: 204 });
      },
    },
  };
  t.after(() => {
    env.ACCOUNT_DB.close();
    rmSync(directory, { recursive: true, force: true });
  });
  function restart() {
    env.ACCOUNT_DB.close();
    env.ACCOUNT_DB = openAccountDatabase(path, { migrate: false });
  }

  async function request(method, route, { token, body, ctx } = {}) {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) {
      const binary = body instanceof Uint8Array;
      headers.set("content-type", binary ? "application/octet-stream" : "application/json");
      if (!binary) body = JSON.stringify(body);
    }
    const response = await accountWorker.fetch(new Request(prefix + route, { method, headers, body }), env, ctx);
    assert.match(response.headers.get("cache-control") ?? "", /\bno-store\b/);
    const content = await response.text();
    const type = response.headers.get("content-type") ?? "";
    const parsed = content && type.startsWith("application/json") ? JSON.parse(content) : content || null;
    return { status: response.status, body: parsed, type };
  }

  async function login(email, checkReplay = false) {
    const started = await request("POST", "/auth/email/start", { body: { email } });
    expectSuccess(started);
    assert.ok(started.body.challengeId);
    assert.equal(started.body.code, undefined);
    const code = codes.get(email);
    assert.ok(code);
    const verify = { challengeId: started.body.challengeId, code };
    const verified = await request("POST", "/auth/email/verify", { body: verify });
    expectSuccess(verified);
    assert.ok(verified.body.token);
    assert.ok(verified.body.userId);
    if (checkReplay) {
      const replay = await request("POST", "/auth/email/verify", { body: verify });
      assert.ok([400, 401, 409, 410].includes(replay.status));
      assert.equal(replay.body?.token, undefined);
    }
    return verified.body;
  }

  return { env, request, login, restart };
}

test("calendar account labels follow the Hall-e owner across devices and grant no Google access", async t => {
  const {request, login, restart} = accountFlow(t);
  const phone = await login(verifiedEmail);
  const mac = await login(verifiedEmail);
  const other = await login("other@example.test");
  const path = "/calendar-accounts";
  const update = (method, token, email) => request(method, path, {token, body: {email}});
  assert.equal((await request("GET", path)).status, 401);
  assert.equal((await update("PUT", phone.token, "bad address")).status, 400);
  assert.equal((await update("PUT", phone.token, "a".repeat(2048))).status, 413);
  await update("PUT", phone.token, " Work@Example.Test ");
  await update("PUT", mac.token, "work@example.test");
  await update("PUT", mac.token, "personal@example.test");
  restart();
  assert.deepEqual(expectSuccess(await request("GET", path, {token: phone.token})),
    {emails: ["personal@example.test", "work@example.test"]});
  assert.deepEqual(expectSuccess(await update("DELETE", other.token, "work@example.test")), {emails: []});
  assert.deepEqual(expectSuccess(await update("DELETE", phone.token, "work@example.test")), {emails: ["personal@example.test"]});
  assert.deepEqual(expectSuccess(await request("GET", path, {token: mac.token})), {emails: ["personal@example.test"]});
});

test("public sign-up requires explicit enrollment and verified email, and a configured roster wins", async t => {
  const {env, request, login} = accountFlow(t);
  delete env.ACCOUNT_RELAXED_LIMITS;
  const email = "customer@example.test";
  const start = () => request("POST", "/auth/email/start", {body: {email}});
  assert.equal((await start()).status, 503);
  env.ACCOUNT_ENROLLMENT = "verified-public";
  const {challengeId} = expectSuccess(await start());
  assert.equal((await request("POST", "/auth/email/verify", {body: {challengeId, code: "wrong"}})).status, 401);
  const joined = await login(email);
  assert.equal((await request("GET", "/auth/session", {token: joined.token})).status, 200);
  env.ACCOUNT_ALLOWED_EMAILS = "pilot@example.test";
  assert.equal((await request("GET", "/auth/session", {token: joined.token})).status, 401);
});

function expectSuccess(response) {
  assert.ok(response.status >= 200 && response.status < 300, JSON.stringify(response));
  return response.body;
}

function expectInaccessible(response) {
  assert.ok([403, 404].includes(response.status), JSON.stringify(response));
}

const meetingChange = (title, baseRevision = 0, extras = {}) => ({
  title, startAt, endAt, baseRevision, mutationId: randomUUID(), ...extras,
});

test("two signed-in devices fence Google inserts and publish the confirmed link to this owner only", async t => {
  const {request,login,restart} = accountFlow(t);
  const phone = await login(verifiedEmail), mac = await login(verifiedEmail);
  const stranger = await login("outsider@example.test");
  const path = id => `/meetings/${id}/google-booking`;
  const book = (device,id,body) => request("PUT",path(id),{token:device.token,body});
  const reserve = {action:"reserve",title:"Mock Google meeting",startAt,endAt};
  const ids = [randomUUID(),randomUUID()];
  assert.equal((await request("PUT",path(ids[0]),{body:reserve})).status,401);
  const race = await Promise.all([book(phone,ids[0],reserve),book(mac,ids[1],reserve)]);
  const winner = race.findIndex(reply => reply.body.state === "reserved");
  assert.notEqual(winner,-1);
  assert.deepEqual(race[1-winner].body,{error:"schedule_conflict"});
  const id = ids[winner], loser = ids[1-winner];
  const put = (mid,body) => request("PUT",`/meetings/${mid}`,{token:mac.token,body});
  assert.deepEqual((await put(loser,meetingChange("Same time"))).body,{error:"schedule_conflict"});
  assert.deepEqual((await put(id,meetingChange("Same UUID outside slot",0,
    {startAt:endAt,endAt:"2026-11-20T15:00:00Z"}))).body,{error:"schedule_conflict"});
  assert.deepEqual((await book(mac,id,{...reserve,title:"Different intent"})).body,{error:"booking_key_reused"});
  const foreign = await book(stranger,id,{action:"commit"});
  assert.equal(foreign.status,404);
  assert.deepEqual(expectSuccess(await request("GET","/meetings",{token:mac.token})).meetings,[]);
  restart();
  assert.deepEqual(expectSuccess(await book(phone,id,reserve)),{state:"reserved"});
  assert.deepEqual(expectSuccess(await book(stranger,id,reserve)),{state:"reserved"});
  const adjacent = randomUUID(), slot = {startAt:endAt,endAt:"2026-11-20T15:00:00Z"};
  assert.deepEqual(expectSuccess(await book(mac,adjacent,{...reserve,...slot})),{state:"reserved"});
  assert.deepEqual(expectSuccess(await book(mac,adjacent,{action:"cancel"})),{state:"cancelled"});
  assert.deepEqual(expectSuccess(await book(mac,adjacent,{...reserve,...slot})),{state:"cancelled"});
  assert.deepEqual(expectSuccess(await book(mac,adjacent,{action:"commit"})),{state:"cancelled"});
  const version = expectSuccess(await request("GET","/meetings",{token:mac.token})).version;
  const link = "https://meet.example.test/synthetic";
  for (const invalid of ["file:///tmp/private","https://token@meet.example.test/room","https://example.test/\nroom"]) {
    assert.equal((await book(phone,id,{action:"commit",meetingUrl:invalid})).status,400);
  }
  // Losing the commit response cannot publish a duplicate meeting or undo the winning state.
  for (let attempt=0; attempt<2; attempt++) {
    assert.deepEqual(expectSuccess(await book(phone,id,{action:"commit",meetingUrl:link})),{state:"committed"});
  }
  assert.deepEqual(expectSuccess(await book(mac,id,{action:"cancel"})),{state:"committed"});
  const snapshot = expectSuccess(await request("GET",`/meetings?since=${version}`,{token:mac.token}));
  assert.notEqual(snapshot.version,version);
  assert.deepEqual(snapshot.meetings.map(m => [m.id,m.meetingUrl,m.revision,m.kind]),[[id,link,1,"meeting"]]);
  assert.deepEqual(expectSuccess(await request("GET","/meetings",{token:stranger.token})).meetings,[]);
  assert.deepEqual((await book(mac,loser,reserve)).body,{error:"schedule_conflict"});
  const regular = randomUUID();
  const next = meetingChange("Adjacent",0,slot);
  expectSuccess(await put(regular,next));
  assert.deepEqual((await put(regular,meetingChange("Move into Google",1))).body,{error:"schedule_conflict"});
  expectSuccess(await put(id,{baseRevision:1,mutationId:randomUUID(),deleted:true}));
  assert.deepEqual(expectSuccess(await book(phone,id,reserve)),{state:"committed"});
  assert.deepEqual(expectSuccess(await book(mac,loser,reserve)),{state:"reserved"});
  assert.deepEqual(expectSuccess(await put(regular,next)).meeting.title,"Adjacent");
});

test("matched Google changes move or free the shared slot, preserve recordings and ignore stale observations", async t => {
  const {request,login} = accountFlow(t);
  const phone = await login(verifiedEmail), mac = await login(verifiedEmail);
  const other = await login("other@example.test");
  const id = randomUUID(), meeting = "/meetings/" + id;
  const ref = {googleAccount:"owner@example.test",googleCalendarId:"project@group.calendar.google.com",
    googleEventId:randomUUID().replaceAll("-",""),googleMarker:randomUUID()};
  const slot = {title:"Original",startAt,endAt};
  const book = (device,mid,body) => request("PUT",mid+"/google-booking",{token:device.token,body});
  const baseline = expectSuccess(await request("GET","/meetings",{token:mac.token})).version;
  expectSuccess(await book(phone,meeting,{action:"reserve",...slot,...ref}));
  const pending = expectSuccess(await request("GET",`/meetings?since=${baseline}`,{token:mac.token}));
  assert.deepEqual(pending.meetings,[]);
  assert.deepEqual(pending.pendingGoogleBookings.map(b => [b.id,b.googleBooking.eventId,b.googleBooking.marker]),[[id,ref.googleEventId,ref.googleMarker]]);
  assert.deepEqual(expectSuccess(await request("GET","/meetings",{token:other.token})).pendingGoogleBookings,[]);
  assert.equal((await book(phone,meeting,{action:"reserve",...slot,...ref,googleAccount:"other@example.test"})).status,409);
  expectSuccess(await book(phone,meeting,{action:"commit",meetingUrl:"https://meet.example.test/old"}));
  expectSuccess(await request("PUT",meeting+"/imports/"+randomUUID(),{token:phone.token,body:{consent:true,transcript:"synthetic"}}));
  const snapshot = async () => expectSuccess(await request("GET","/meetings",{token:mac.token})).meetings.find(m=>m.id===id);
  const first = await snapshot();
  assert.deepEqual(first.googleBooking,{account:ref.googleAccount,calendarId:ref.googleCalendarId,eventId:ref.googleEventId,
    marker:ref.googleMarker,updatedAt:null,busy:true,status:"confirmed"});
  assert.deepEqual((await request("PUT",meeting,{token:mac.token,body:{mutationId:randomUUID(),baseRevision:1,deleted:true}})).body,
    {error:"google_managed"});
  const update = {action:"observe",...ref,status:"confirmed",title:"Moved in Google",startAt:endAt,endAt:"2026-11-20T15:00:00Z",
    updatedAt:"2026-11-19T10:00:00Z",meetingUrl:"https://meet.example.test/new"};
  for (const invalidRef of [{googleAccount:"different@example.test"},{googleCalendarId:"other"},{googleEventId:"abcde"},{googleMarker:randomUUID()}]) {
    assert.equal((await book(mac,meeting,{...update,...invalidRef})).status,409);
  }
  assert.equal((await book(other,meeting,update)).status,409);
  assert.deepEqual(await snapshot(),first);
  assert.deepEqual(expectSuccess(await book(mac,meeting,update)),{state:"committed"});
  const moved = await snapshot();
  assert.deepEqual([moved.title,moved.startAt,moved.meetingUrl,moved.revision],[update.title,endAt,update.meetingUrl,2]);
  assert.equal(moved.recordings[0].transcript,"synthetic");
  expectSuccess(await book(phone,"/meetings/"+randomUUID(),{action:"reserve",...slot}));
  const adjacent = "/meetings/"+randomUUID();
  assert.deepEqual((await book(phone,adjacent,{...update,action:"reserve",googleEventId:"1234567",googleMarker:randomUUID()})).body,{error:"schedule_conflict"});
  const cancelled = {action:"observe",...ref,status:"cancelled",updatedAt:"2026-11-19T10:15:00Z"};
  expectSuccess(await book(mac,meeting,cancelled));
  for (const stale of [update,{...update,updatedAt:cancelled.updatedAt},cancelled]) expectSuccess(await book(phone,meeting,stale));
  const archived = await snapshot();
  assert.deepEqual([archived.googleBooking.status,archived.googleBooking.busy,archived.meetingUrl,archived.revision],["cancelled",false,null,3]);
  assert.equal(archived.recordings[0].transcript,"synthetic");
  expectSuccess(await book(phone,adjacent,{action:"reserve",title:"Released slot",startAt:update.startAt,endAt:update.endAt}));
  expectSuccess(await request("PUT",meeting,{token:phone.token,body:{mutationId:randomUUID(),baseRevision:3,deleted:true}}));
  assert.equal((await snapshot()).googleBooking,null);
});

test("another device recovers a lost Google insert only after seeing the exact reserved Google event", async t => {
  const {request,login,restart} = accountFlow(t);
  const phone = await login(verifiedEmail), mac = await login(verifiedEmail);
  const id = randomUUID(), path = `/meetings/${id}/google-booking`;
  const ref = {googleAccount:"owner@example.test",googleCalendarId:"calendar@example.test",
    googleEventId:"ed90ab33",googleMarker:randomUUID()};
  const send = (device,body) => request("PUT",path,{token:device.token,body});
  const slot = {title:"Interrupted",startAt,endAt};
  expectSuccess(await send(phone,{action:"reserve",...ref,...slot}));
  restart();
  const observed = {action:"observe",...ref,...slot,title:"Accepted by Google",status:"confirmed",
    updatedAt:"2026-11-01T15:00:00Z",meetingUrl:"https://meet.example.test/room",busy:false};
  assert.equal((await send(mac,{...observed,googleMarker:randomUUID()})).status,409);
  const get = async () => expectSuccess(await request("GET","/meetings",{token:mac.token}));
  assert.equal((await get()).pendingGoogleBookings.length,1);
  expectSuccess(await send(mac,observed));
  const snapshot = await get();
  assert.deepEqual(snapshot.pendingGoogleBookings,[]);
  assert.deepEqual(snapshot.meetings.map(m => [m.title,m.meetingUrl,m.googleBooking.busy]),[[observed.title,observed.meetingUrl,false]]);
  assert.deepEqual(expectSuccess(await send(phone,{action:"commit"})),{state:"committed"});
  expectSuccess(await request("PUT","/meetings/"+randomUUID(),{token:mac.token,body:meetingChange("Google shows free")}));
});

test("two devices sync a private meeting and recover one transcription after an interrupted upload", async (t) => {
  const { env, request, login, restart } = accountFlow(t);
  const mac = await login(verifiedEmail, true);
  const phone = await login(verifiedEmail);
  const other = await login("jamie@example.test");
  assert.equal(mac.userId, phone.userId);
  assert.notEqual(mac.token, phone.token);
  assert.notEqual(other.userId, mac.userId);

  const meetingId = randomUUID();
  const recordingId = randomUUID();
  const meeting = `/meetings/${meetingId}`;
  const recording = `${meeting}/recordings/${recordingId}`;
  const created = expectSuccess(await request("PUT", meeting, {
    token: mac.token, body: meetingChange("Synthetic desktop meeting"),
  })).meeting;
  const phoneCalendar = expectSuccess(await request("GET", "/meetings", { token: phone.token }));
  assert.deepEqual(phoneCalendar.meetings.map(({ id, title }) => ({ id, title })), [
    { id: meetingId, title: "Synthetic desktop meeting" },
  ]);
  const phoneUpdate = meetingChange("Synthetic phone update", created.revision);
  const updated = expectSuccess(await request("PUT", meeting, {
    token: phone.token, body: phoneUpdate,
  })).meeting;
  assert.equal(updated.title, "Synthetic phone update");
  assert.deepEqual(expectSuccess(await request("GET", "/meetings", { token: other.token })).meetings, []);

  // The provider never sees actual media. The API stores only these deterministic fixture bytes.
  const fixture = new TextEncoder().encode("synthetic fixture bytes");
  const audio = new Uint8Array(8 * 1024 * 1024 + fixture.length);
  audio.set(fixture);
  audio.set(fixture, audio.length - fixture.length);
  const proposal = {
    size: audio.length,
    sha256: createHash("sha256").update(audio).digest("hex"),
    mimeType: "audio/mp4",
    consent: true,
    provider: "deepgram",
  };
  expectInaccessible(await request("PUT", recording, { token: other.token, body: proposal }));
  const noConsent = await request("PUT", recording, {
    token: phone.token, body: { ...proposal, consent: false },
  });
  assert.ok([400, 403, 422].includes(noConsent.status), JSON.stringify(noConsent));
  const upload = expectSuccess(await request("PUT", recording, { token: phone.token, body: proposal }));
  assert.ok(upload.partSize > 0 && upload.partSize < audio.length);
  const firstPart = audio.subarray(0, upload.partSize);
  const remaining = audio.subarray(upload.partSize);
  assert.ok(remaining.length <= upload.partSize);
  expectSuccess(await request("PUT", `${recording}/parts/0`, { token: phone.token, body: firstPart }));
  const incomplete = await request("POST", `${recording}/complete`, { token: phone.token, body: {} });
  assert.ok([400, 409, 422].includes(incomplete.status), JSON.stringify(incomplete));

  restart();
  let prematureCalls = 0;
  await processPending(env, { fetch: async () => { prematureCalls++; return Response.json({}); } });
  assert.equal(prematureCalls, 0);
  expectInaccessible(await request("PUT", `${recording}/parts/0`, { token: other.token, body: firstPart }));
  // A client that lost the acknowledgement must safely repeat a saved part and completion.
  expectSuccess(await request("PUT", `${recording}/parts/0`, { token: phone.token, body: firstPart }));
  const altered = firstPart.slice();
  altered[0] ^= 1;
  assert.equal((await request("PUT", `${recording}/parts/0`, { token: phone.token, body: altered })).status, 409);
  expectSuccess(await request("PUT", `${recording}/parts/1`, { token: phone.token, body: remaining }));
  expectInaccessible(await request("POST", `${recording}/complete`, { token: other.token, body: {} }));
  expectSuccess(await request("POST", `${recording}/complete`, { token: phone.token, body: {} }));
  expectSuccess(await request("POST", `${recording}/complete`, { token: phone.token, body: {} }));

  restart();
  let processorCalls = 0;
  const processor = async (url, options) => {
    processorCalls++;
    assert.equal(new URL(url).hostname, "api.deepgram.com");
    assert.deepEqual(new Uint8Array(await new Response(options.body).arrayBuffer()), audio);
    return Response.json({
      metadata: { request_id: "synthetic-request" },
      results: {
        channels: [{ alternatives: [{ transcript: transcriptText, words: [] }] }],
      },
    });
  };
  await processPending(env, { fetch: processor });
  await processPending(env, { fetch: processor });
  assert.equal(processorCalls, 1);
  for (const { token } of [mac, phone]) {
    const { meetings } = expectSuccess(await request("GET", "/meetings", { token }));
    assert.equal(meetings.length, 1);
    assert.equal(meetings[0].title, updated.title);
    assert.equal(meetings[0].recordings.length, 1);
    const [saved] = meetings[0].recordings;
    assert.equal(saved.id, recordingId);
    assert.equal(saved.status, "completed");
    assert.match(JSON.stringify(saved.transcript), /This is a synthetic account flow transcript/);
  }
  assert.deepEqual(expectSuccess(await request("GET", "/meetings", { token: other.token })).meetings, []);
  expectInaccessible(await request("GET", recording, { token: other.token }));
  assert.equal((await request("GET", recording)).status, 401);
  expectSuccess(await request("POST", "/auth/logout", { token: phone.token, body: {} }));
  assert.equal((await request("GET", recording, { token: phone.token })).status, 401);
  assert.equal(expectSuccess(await request("GET", recording, { token: mac.token })).id, recordingId);
});

test("meeting replay, concurrent revisions, deletion and session revocation survive reopening storage", async (t) => {
  const { request, login, restart } = accountFlow(t);
  const first = await login(verifiedEmail);
  const second = await login(verifiedEmail);
  const other = await login("jamie@example.test");
  const id = randomUUID();
  const route = `/meetings/${id}`;
  const create = meetingChange("Synthetic mobile meeting");
  assert.equal((await request("GET", "/meetings")).status, 401);
  const initial = expectSuccess(await request("PUT", route, { token: first.token, body: create })).meeting;

  restart();
  const replay = expectSuccess(await request("PUT", route, { token: first.token, body: create })).meeting;
  assert.equal(replay.revision, initial.revision);
  assert.equal((await request("PUT", route, {
    token: first.token, body: { ...create, title: "Different payload with same mutation ID" },
  })).status, 409);
  const update = meetingChange("Desktop moved the meeting", initial.revision, {
    startAt: "2026-11-20T15:00:00.000Z", endAt: "2026-11-20T15:30:00.000Z",
  });
  const latest = expectSuccess(await request("PUT", route, { token: second.token, body: update })).meeting;
  assert.equal(latest.startAt, update.startAt);
  assert.equal(latest.endAt, update.endAt);
  assert.equal((await request("PUT", route, {
    token: first.token, body: meetingChange("Stale update", initial.revision),
  })).status, 409);
  expectInaccessible(await request("PUT", route, {
    token: other.token, body: meetingChange("Different account update", latest.revision),
  }));

  expectSuccess(await request("PUT", route, {
    token: first.token, body: meetingChange(latest.title, latest.revision, { deleted: true }),
  }));
  assert.equal((await request("PUT", route, {
    token: second.token, body: meetingChange("Stale resurrection", latest.revision),
  })).status, 409);
  const { meetings } = expectSuccess(await request("GET", "/meetings", { token: second.token }));
  assert.equal(meetings.find(({ id: meetingId }) => meetingId === id)?.deleted, true);
  expectSuccess(await request("POST", "/auth/logout", { token: first.token, body: {} }));

  restart();
  assert.equal((await request("GET", "/auth/session", { token: first.token })).status, 401);
  assert.equal((await request("GET", "/meetings", { token: first.token })).status, 401);
  assert.equal((await request("PUT", route, { token: first.token, body: create })).status, 401);
  assert.equal(expectSuccess(await request("GET", "/auth/session", { token: second.token })).userId, second.userId);
});

test("an unconfirmed provider submission is held for review after restart", async (t) => {
  const { env, request, login, restart } = accountFlow(t);
  const { token } = await login(verifiedEmail);
  const route = `/meetings/${randomUUID()}`;
  const recording = `${route}/recordings/${randomUUID()}`;
  const audio = new TextEncoder().encode("synthetic uncertain submission");
  expectSuccess(await request("PUT", route, { token, body: meetingChange("Synthetic uncertain meeting") }));
  expectSuccess(await request("PUT", recording, {
    token,
    body: {
      size: audio.length,
      sha256: createHash("sha256").update(audio).digest("hex"),
      mimeType: "audio/mp4",
      consent: true,
      provider: "deepgram",
    },
  }));
  expectSuccess(await request("PUT", `${recording}/parts/0`, { token, body: audio }));
  expectSuccess(await request("POST", `${recording}/complete`, { token, body: {} }));
  let submissions = 0;
  const processor = async (_url, options) => {
    submissions++;
    assert.deepEqual(new Uint8Array(await new Response(options.body).arrayBuffer()), audio);
    throw new Error("synthetic loss of response after provider had the payload");
  };
  await processPending(env, { fetch: processor });
  restart();
  expectSuccess(await request("POST", `${recording}/complete`, { token, body: {} }));
  await processPending(env, { fetch: processor, now: () => Date.now() + 30 * 60 * 1000 });
  assert.equal(submissions, 1);
  const result = expectSuccess(await request("GET", recording, { token }));
  assert.equal(result.status, "review");
  assert.equal(result.detail, "submission_uncertain");
  assert.equal(result.transcript, null);
});

test("an explicitly copied local transcript is private, immutable, and removable", async (t) => {
  const { env, request, login, restart } = accountFlow(t);
  const mac = await login(verifiedEmail);
  const phone = await login(verifiedEmail);
  const other = await login("jamie@example.test");
  const first = `/meetings/${randomUUID()}`;
  const second = `/meetings/${randomUUID()}`;
  const importId = randomUUID();
  const route = `${first}/imports/${importId}`;
  const otherMeeting = `${second}/imports/${importId}`;
  const fixture = { transcript: "Una transcripción sintética del Mac.", consent: true };
  const sourceMeeting = expectSuccess(await request("PUT", first, {
    token: mac.token, body: meetingChange("Synthetic import destination"),
  })).meeting;
  expectSuccess(await request("PUT", second, {
    token: mac.token, body: meetingChange("Synthetic second destination",0,{startAt:endAt,endAt:"2026-11-20T15:00:00Z"}),
  }));
  assert.equal((await request("PUT", route, { body: fixture })).status, 401);
  assert.equal((await request("PUT", route, { token: other.token, body: fixture })).status, 404);
  assert.equal((await request("PUT", route, {
    token: mac.token, body: { ...fixture, consent: false },
  })).status, 400);
  assert.equal((await request("PUT", route, {
    token: mac.token, body: { ...fixture, transcript: "é".repeat(256 * 1024 + 1) },
  })).status, 413);
  const uppercaseIds = `/meetings/${sourceMeeting.id.toUpperCase()}/imports/${importId.toUpperCase()}`;
  assert.equal(expectSuccess(await request("PUT", uppercaseIds, {
    token: mac.token, body: fixture,
  })).recording.id, importId);

  restart();
  expectSuccess(await request("PUT", route, { token: mac.token, body: fixture }));
  assert.equal((await request("PUT", route, {
    token: mac.token, body: { ...fixture, transcript: "Changed synthetic text" },
  })).status, 409);
  assert.equal((await request("PUT", otherMeeting, { token: mac.token, body: fixture })).status, 409);
  const copied = expectSuccess(await request("GET", "/meetings", { token: phone.token }))
    .meetings.find(({id}) => id === sourceMeeting.id).recordings;
  assert.deepEqual(copied, [{ id: importId, status: "completed", transcript: fixture.transcript, source: "local-import" }]);
  assert.deepEqual(expectSuccess(await request("GET", "/meetings", { token: other.token })).meetings, []);
  assert.equal((await request("DELETE", route, { token: other.token })).status, 404);
  assert.equal((await request("DELETE", route, { token: phone.token })).status, 204);
  assert.equal((await request("DELETE", route, { token: phone.token })).status, 204);
  assert.equal((await request("PUT", route, { token: mac.token, body: fixture })).status, 410);
  assert.equal((await request("PUT", otherMeeting, { token: mac.token, body: fixture })).status, 409);
  const movedImport = `${second}/imports/${randomUUID()}`;
  expectSuccess(await request("PUT", movedImport, { token: mac.token, body: fixture }));
  assert.deepEqual(expectSuccess(await request("GET", "/meetings", { token: mac.token }))
    .meetings.find(({id}) => id === sourceMeeting.id).recordings, []);

  const attachedToDeletedMeeting = `${first}/imports/${randomUUID()}`;
  expectSuccess(await request("PUT", attachedToDeletedMeeting, { token: mac.token, body: fixture }));
  expectSuccess(await request("PUT", first, {
    token: mac.token, body: meetingChange(sourceMeeting.title, sourceMeeting.revision, { deleted: true }),
  }));
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) FROM account_transcript_imports WHERE meeting_id=?")
    .bind(sourceMeeting.id).first("COUNT(*)"), 0);
  assert.equal((await request("PUT", attachedToDeletedMeeting, { token: mac.token, body: fixture })).status, 404);
  assert.equal(env.ACCOUNT_AUDIO.objects.size, 0);
});

test("a meeting delete starts R2 disposal at once, logs only the error class and leaves the cron as fallback", async (t) => {
  const { env, request, login } = accountFlow(t);
  const owner = await login(verifiedEmail);
  const bytes = new TextEncoder().encode("synthetic disposal fixture");
  const proposal = {
    size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex"),
    consent: true, mimeType: "audio/mp4", provider: "deepgram",
  };
  const logged = t.mock.method(console, "error", () => {});
  async function removeWithAudio(failStorage) {
    const meeting = `/meetings/${randomUUID()}`;
    const recording = `${meeting}/recordings/${randomUUID()}`;
    const created = expectSuccess(await request("PUT", meeting, { token: owner.token, body: meetingChange("Synthetic disposal") })).meeting;
    expectSuccess(await request("PUT", recording, { token: owner.token, body: proposal }));
    expectSuccess(await request("PUT", `${recording}/parts/0`, { token: owner.token, body: bytes }));
    assert.equal(env.ACCOUNT_AUDIO.objects.size, 1);
    const tasks = [];
    const ctx = { waitUntil: (task) => tasks.push(task) };
    const remove = env.ACCOUNT_AUDIO.delete;
    if (failStorage) env.ACCOUNT_AUDIO.delete = async () => { throw new TypeError("synthetic storage failure for alex@example.test"); };
    expectSuccess(await request("PUT", meeting, {
      token: owner.token, ctx, body: meetingChange("Synthetic disposal", created.revision, { deleted: true }),
    }));
    assert.equal(tasks.length, 1);
    await Promise.all(tasks);
    env.ACCOUNT_AUDIO.delete = remove;
  }
  await removeWithAudio(false);
  assert.equal(env.ACCOUNT_AUDIO.objects.size, 0);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_recordings").first("n"), 0);
  assert.equal(logged.mock.callCount(), 0);

  await removeWithAudio(true);
  assert.equal(env.ACCOUNT_AUDIO.objects.size, 1);
  assert.deepEqual(logged.mock.calls.map((call) => call.arguments), [["account_disposal_failed", "TypeError"]]);
  await processPending(env, { fetch: () => assert.fail("unexpected provider request") });
  assert.equal(env.ACCOUNT_AUDIO.objects.size, 0);

  const ctx = { waitUntil: () => assert.fail("an edit must not start disposal") };
  const kept = `/meetings/${randomUUID()}`;
  const draft = expectSuccess(await request("PUT", kept, { token: owner.token, body: meetingChange("Synthetic kept") })).meeting;
  expectSuccess(await request("PUT", kept, { token: owner.token, ctx, body: meetingChange("Synthetic edit", draft.revision) }));
});

// Synthetic Deepgram result without turns: the published transcript is exactly `words`.
const deepgramWords = (words) => async (_url, options) => {
  await new Response(options.body).arrayBuffer();
  return Response.json({ results: { channels: [{ alternatives: [{ transcript: words, words: [] }] }] } });
};
// About 760 KiB of UTF-8: above the 512 KiB row limit, below the 8 MiB stored limit.
const largeWords = "Línea sintética de prueba. ".repeat(28 * 1024);

async function uploadRecording(env, request, token, meeting, words) {
  const recordingId = randomUUID();
  const recording = `${meeting}/recordings/${recordingId}`;
  const bytes = new TextEncoder().encode(`synthetic audio ${recordingId}`);
  expectSuccess(await request("PUT", recording, { token, body: {
    size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex"),
    consent: true, mimeType: "audio/mp4", provider: "deepgram",
  } }));
  expectSuccess(await request("PUT", `${recording}/parts/0`, { token, body: bytes }));
  expectSuccess(await request("POST", `${recording}/complete`, { token, body: {} }));
  if (words !== undefined) await processPending(env, { fetch: deepgramWords(words) });
  return recordingId;
}

test("the session advertises account deletion only when the operator enables it, and lazy transcripts and project sync always", async (t) => {
  const { env, request, login } = accountFlow(t);
  const { token } = await login(verifiedEmail);
  const features = async () => expectSuccess(await request("GET", "/auth/session", { token })).features;
  assert.deepEqual(await features(), { accountDeletion: false, lazyTranscripts: true, projectSync: true, recordingDelete: true, scheduleProtection: true, audioStorage: true });
  for (const value of ["true", "YES", "1", " yes"]) {
    env.ACCOUNT_DELETION_ENABLED = value;
    assert.deepEqual(await features(), { accountDeletion: false, lazyTranscripts: true, projectSync: true, recordingDelete: true, scheduleProtection: true, audioStorage: true });
  }
  env.ACCOUNT_DELETION_ENABLED = "yes";
  assert.deepEqual(await features(), { accountDeletion: true, lazyTranscripts: true, projectSync: true, recordingDelete: true, scheduleProtection: true, audioStorage: true });
});

test("the project registry is routed, scoped to its owner and converges when two devices race", async (t) => {
  const { request, login } = accountFlow(t);
  const mac = await login(verifiedEmail);
  const phone = await login(verifiedEmail);
  const stranger = await login("jamie@example.test");
  const projects = async (token) => expectSuccess(await request("GET", "/projects", { token })).projects;
  assert.deepEqual(await projects(mac.token), []);

  // Both devices mint their own id for one name offline; the second is answered with the first record.
  const [fromMac, fromPhone] = [randomUUID(), randomUUID()];
  const raced = await Promise.all([
    request("PUT", `/projects/${fromMac}`, { token: mac.token, body: { baseRevision: 0, name: "Obra del Puerto" } }),
    request("PUT", `/projects/${fromPhone}`, { token: phone.token, body: { baseRevision: 0, name: "obra del puerto" } }),
  ]);
  assert.deepEqual(raced.map((r) => r.status).sort(), [200, 409]);
  const loser = raced.find((r) => r.status === 409);
  assert.equal(loser.body.error, "name_taken");
  const live = await projects(mac.token);
  assert.deepEqual(live.map((p) => p.id), [loser.body.project.id]);
  assert.deepEqual(await projects(phone.token), live);

  // A meeting written by either device links to that one record, whichever id it offers.
  const meetingId = randomUUID();
  const linked = expectSuccess(await request("PUT", `/meetings/${meetingId}`, { token: phone.token,
    body: meetingChange("Synthetic shared project", 0, { project: { id: fromPhone, name: "OBRA DEL PUERTO" } }) })).meeting;
  assert.equal(linked.project.id, live[0].id);
  assert.equal(linked.project.name, "Obra del Puerto");

  // Deleting a project with meetings is refused; archiving is the reversible action the UI offers.
  const inUse = await request("PUT", `/projects/${live[0].id}`, { token: mac.token, body: { baseRevision: 1, deleted: true } });
  assert.equal(inUse.status, 409);
  assert.deepEqual(inUse.body, { error: "project_in_use", meetings: 1 });
  expectSuccess(await request("PUT", `/projects/${live[0].id}`,
    { token: mac.token, body: { baseRevision: 1, archived: true } }));
  assert.deepEqual((await projects(phone.token)).map((p) => [p.archived, p.revision]), [[true, 2]]);

  assert.deepEqual(await projects(stranger.token), []);
  assert.equal((await request("PUT", `/projects/${live[0].id}`,
    { token: stranger.token, body: { baseRevision: 2, name: "Obra del Puerto" } })).status, 404);
  assert.equal((await request("GET", "/projects", {})).status, 401);
  assert.equal((await request("POST", "/projects", { token: mac.token, body: {} })).status, 405);
  assert.equal((await request("GET", `/projects/${live[0].id}`, { token: mac.token })).status, 405);
  assert.equal((await request("PUT", "/projects/not-a-uuid", { token: mac.token, body: {} })).status, 404);
  assert.equal((await request("PUT", `/projects/${live[0].id}/extra`, { token: mac.token, body: {} })).status, 404);
  assert.equal((await request("PUT", `/projects/${randomUUID()}`,
    { token: mac.token, body: { baseRevision: 0, name: "x".repeat(9000) } })).status, 413);
});

test("a lazy agenda carries transcript sizes only and each owner fetches the text per recording", async (t) => {
  const { env, request, login } = accountFlow(t);
  const mac = await login(verifiedEmail);
  const other = await login("jamie@example.test");
  const meetingId = randomUUID();
  const meeting = `/meetings/${meetingId}`;
  const created = expectSuccess(await request("PUT", meeting, { token: mac.token, body: meetingChange("Synthetic lazy agenda") })).meeting;
  const short = "Texto breve sintético.";
  const small = await uploadRecording(env, request, mac.token, meeting, short);
  const large = await uploadRecording(env, request, mac.token, meeting, largeWords);
  const queued = await uploadRecording(env, request, mac.token, meeting);
  const importId = randomUUID();
  const copied = "Copia local sintética del Mac.";
  expectSuccess(await request("PUT", `${meeting}/imports/${importId}`, { token: mac.token, body: { transcript: copied, consent: true } }));
  const size = (text) => new TextEncoder().encode(text).length;

  const full = expectSuccess(await request("GET", "/meetings", { token: mac.token }));
  const byId = (list) => Object.fromEntries(list.meetings[0].recordings.map((recording) => [recording.id, recording]));
  const inline = byId(full);
  assert.equal(inline[small].transcript, short);
  assert.equal("transcriptStoredSeparately" in inline[small], false);
  assert.equal(inline[large].status, "completed");
  assert.equal(inline[large].transcript, null);
  assert.equal(inline[large].transcriptStoredSeparately, true);
  assert.deepEqual(inline[importId], { id: importId, status: "completed", transcript: copied, source: "local-import" });

  const lazy = expectSuccess(await request("GET", "/meetings?transcripts=lazy", { token: mac.token }));
  assert.equal(lazy.version, full.version);
  const sized = byId(lazy);
  assert.deepEqual(Object.values(sized).map(({ transcript }) => transcript), [null, null, null, null]);
  assert.deepEqual(
    [small, large, queued, importId].map((id) => [sized[id].transcriptAvailable, sized[id].transcriptBytes]),
    [[true, size(short)], [true, size(largeWords)], [false, null], [true, size(copied)]],
  );
  assert.equal(sized[importId].source, "local-import");
  assert.ok(Object.values(sized).every((recording) => !("transcriptStoredSeparately" in recording)));
  assert.deepEqual(expectSuccess(await request("GET", `/meetings?transcripts=lazy&since=${lazy.version}`, { token: mac.token })),
    { unchanged: true, version: lazy.version });
  const stale = expectSuccess(await request("GET", "/meetings?since=00000000000000000000000000000000&transcripts=lazy", { token: mac.token }));
  assert.deepEqual(stale, lazy);

  const transcriptOf = (id, token = mac.token) => request("GET", `${meeting}/recordings/${id}/transcript`, { token });
  for (const [id, text] of [[small, short], [large, largeWords], [importId, copied]]) {
    const response = await transcriptOf(id);
    assert.equal(response.status, 200);
    assert.equal(response.type, "text/plain; charset=utf-8");
    assert.equal(response.body, text);
    assert.deepEqual(await transcriptOf(id, other.token), { status: 404, body: { error: "not_found" }, type: "application/json" });
    assert.equal((await transcriptOf(id, null)).status, 401);
  }
  assert.deepEqual((await transcriptOf(queued)).body, { error: "not_found" });
  assert.deepEqual((await transcriptOf(randomUUID())).body, { error: "not_found" });
  assert.equal((await request("GET", `/meetings/${randomUUID()}/recordings/${small}/transcript`, { token: mac.token })).status, 404);

  expectSuccess(await request("PUT", meeting, {
    token: mac.token, body: meetingChange(created.title, created.revision, { deleted: true }),
  }));
  for (const id of [small, large, importId]) assert.equal((await transcriptOf(id)).status, 410);
  await processPending(env, { fetch: () => assert.fail("unexpected provider request") });
  await processPending(env, { fetch: () => assert.fail("unexpected provider request") });
  await processPending(env, { fetch: () => assert.fail("unexpected provider request") });
  assert.equal(env.ACCOUNT_AUDIO.objects.size, 0);
});

test("account deletion needs the operator flag, a session and the typed confirmation, then revokes every session", async (t) => {
  const { env, request, login } = accountFlow(t);
  const mac = await login(verifiedEmail);
  const phone = await login(verifiedEmail);
  const other = await login("jamie@example.test");
  const confirmation = { confirmation: "DELETE" };
  const logs = t.mock.method(console, "log", () => {});
  const errors = t.mock.method(console, "error", () => {});
  for (const token of [mac.token, other.token]) {
    const meeting = `/meetings/${randomUUID()}`;
    expectSuccess(await request("PUT", meeting, { token, body: meetingChange("Synthetic deletion fixture") }));
    await uploadRecording(env, request, token, meeting, largeWords);
  }
  assert.equal(env.ACCOUNT_AUDIO.objects.size, 4);

  assert.deepEqual(await request("POST", "/account/delete", { token: mac.token, body: confirmation }),
    { status: 403, body: { error: "deletion_disabled" }, type: "application/json" });
  env.ACCOUNT_DELETION_ENABLED = "yes";
  assert.equal((await request("POST", "/account/delete", { body: confirmation })).status, 401);
  assert.equal((await request("POST", "/account/delete", { token: "x".repeat(43), body: confirmation })).status, 401);
  assert.equal((await request("GET", "/account/delete", { token: mac.token })).status, 405);
  assert.equal((await request("POST", "/account/remove", { token: mac.token, body: confirmation })).status, 404);
  for (const body of [undefined, {}, { confirmation: "delete" }, { confirmation: "DELETE ".repeat(200) }, ["DELETE"]]) {
    assert.deepEqual((await request("POST", "/account/delete", { token: mac.token, body })).body, { error: "confirmation_required" });
  }
  const malformed = await accountWorker.fetch(new Request(`${prefix}/account/delete`, {
    method: "POST", headers: { authorization: `Bearer ${mac.token}` }, body: "{confirmation: DELETE}",
  }), env);
  assert.equal(malformed.status, 400);
  assert.equal(expectSuccess(await request("GET", "/auth/session", { token: phone.token })).userId, mac.userId);
  assert.equal(logs.mock.callCount(), 0);

  // R2 fails during the immediate disposal; the queue keeps the objects for the cron.
  const tasks = [];
  const remove = env.ACCOUNT_AUDIO.delete;
  env.ACCOUNT_AUDIO.delete = async () => { throw new TypeError(`synthetic storage failure for ${verifiedEmail}`); };
  const deleted = await request("POST", "/account/delete", { token: mac.token, body: confirmation, ctx: { waitUntil: (task) => tasks.push(task) } });
  assert.deepEqual(deleted, { status: 202, body: { status: "deleting" }, type: "application/json" });
  assert.equal(tasks.length, 1);
  await Promise.all(tasks);
  env.ACCOUNT_AUDIO.delete = remove;
  assert.deepEqual(errors.mock.calls.map((call) => call.arguments), [["account_disposal_failed", "TypeError"]]);
  const [audit] = logs.mock.calls.map((call) => call.arguments);
  assert.equal(logs.mock.callCount(), 1);
  assert.equal(audit[0], "account_deleted");
  assert.match(audit[1], /^[0-9a-f]{12}$/);
  assert.ok(!JSON.stringify(audit).includes(mac.userId) && !JSON.stringify(audit).includes(verifiedEmail));

  for (const token of [mac.token, phone.token]) {
    assert.equal((await request("GET", "/auth/session", { token })).status, 401);
    assert.equal((await request("GET", "/meetings", { token })).status, 401);
    assert.equal((await request("POST", "/account/delete", { token, body: confirmation })).status, 401);
  }
  assert.equal(env.ACCOUNT_AUDIO.objects.size, 4);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_disposals").first("n"), 1);
  await processPending(env, { fetch: () => assert.fail("unexpected provider request") });
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_disposals").first("n"), 0);
  const [otherBlob] = (await env.ACCOUNT_DB.prepare("SELECT blob_id FROM account_recordings").all()).results.map((row) => row.blob_id);
  assert.deepEqual([...env.ACCOUNT_AUDIO.objects.keys()].sort(), [`recordings/${otherBlob}/0`, `recordings/${otherBlob}/transcript`]);
  assert.equal(expectSuccess(await request("GET", "/meetings", { token: other.token })).meetings.length, 1);

  // The address can start again as a new, empty account.
  const again = await login(verifiedEmail);
  assert.notEqual(again.userId, mac.userId);
  assert.deepEqual(expectSuccess(await request("GET", "/meetings", { token: again.token })).meetings, []);
});

test("account deletion removes every row that refers to the user in every table, and keeps another user's", async (t) => {
  const { env, request, login } = accountFlow(t);
  const db = env.ACCOUNT_DB;
  env.ACCOUNT_DELETION_ENABLED = "yes";
  t.mock.method(console, "log", () => {});
  async function populate(email) {
    const device = await login(email);
    await login(email);
    expectSuccess(await request("PUT", "/calendar-accounts", {token: device.token, body: {email}}));
    const meetingId = randomUUID();
    const meeting = `/meetings/${meetingId}`;
    const project = { id: randomUUID(), name: `Synthetic project ${email}` };
    const created = expectSuccess(await request("PUT", meeting, { token: device.token,
      body: meetingChange("Synthetic full account", 0, {project,meetingUrl:"https://meet.example.test/synthetic"}) })).meeting;
    expectSuccess(await request("PUT", `/meetings/${randomUUID()}/google-booking`, {token:device.token,
      body:{action:"reserve",title:"Synthetic reservation",startAt:endAt,endAt:"2026-11-20T15:00:00Z",
        googleAccount:email,googleCalendarId:email,googleEventId:"123abcdef",googleMarker:randomUUID()}}));
    expectSuccess(await request("PUT", meeting, { token: device.token, body: meetingChange("Synthetic edited", created.revision, { project }) }));
    assert.equal((await request("DELETE", `${meeting}/recordings/${randomUUID()}`, { token: device.token })).status, 204);
    const recordingIds = [await uploadRecording(env, request, device.token, meeting, largeWords), await uploadRecording(env, request, device.token, meeting, "Texto sintético breve.")];
    const importId = randomUUID();
    expectSuccess(await request("PUT", `${meeting}/imports/${importId}`, { token: device.token, body: { transcript: "Copia sintética.", consent: true } }));
    // Unfinished sign-in elsewhere and an unfinished link from this session, including a browser attempt.
    const linkEmail = `link-${email}`;
    expectSuccess(await request("POST", "/auth/email/start", { body: { email } }));
    const { challengeId } = expectSuccess(await request("POST", "/auth/email/start", { token: device.token, body: { email: linkEmail, link: true } }));
    await db.prepare(`INSERT INTO account_browser_attempts (poll_hash,state_hash,link_bearer_hash,challenge_id,expires_at,phase)
      VALUES (?,?,?,?,?,'waiting')`).bind(randomUUID(), randomUUID(), randomUUID(), challengeId, Date.now() + 60_000).run();
    const sessions = (await db.prepare("SELECT session_id FROM account_sessions WHERE user_id=?").bind(device.userId).all()).results;
    const blobs = (await db.prepare("SELECT blob_id FROM account_recordings WHERE user_id=?").bind(device.userId).all()).results;
    const markers = [device.userId, email, linkEmail, challengeId, meetingId, project.id, importId, ...recordingIds,
      ...sessions.map((row) => row.session_id), ...blobs.map((row) => row.blob_id)];
    return { ...device, markers, blobs: blobs.map((row) => row.blob_id) };
  }
  const target = await populate(verifiedEmail);
  const other = await populate("jamie@example.test");
  const tables = (await db.prepare("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name").all())
    .results.map((row) => row.name);
  const userTables = [];
  for (const table of tables) {
    const columns = (await db.prepare("SELECT name FROM pragma_table_info(?)").bind(table).all()).results.map((row) => row.name);
    if (columns.includes("user_id")) userTables.push(table);
  }
  const owned = async (table, userId) => db.prepare(`SELECT COUNT(*) AS n FROM ${table} WHERE user_id=?`).bind(userId).first("n");
  // A new user-keyed table fails here until this fixture fills it, and then the scan below requires its deletion.
  for (const table of userTables) assert.ok(await owned(table, target.userId) > 0, `fixture does not populate ${table}`);
  const mentions = async (markers) => {
    const found = [];
    for (const table of tables) {
      for (const row of (await db.prepare(`SELECT * FROM ${table}`).all()).results) {
        const text = JSON.stringify(row);
        if (markers.some((marker) => text.includes(marker))) found.push(table);
      }
    }
    return [...new Set(found)];
  };
  for (const table of ["account_recording_parts", "account_recording_transcripts", "account_auth_challenges", "account_browser_attempts"]) {
    assert.ok((await mentions(target.markers)).includes(table), table);
  }

  const tasks = [];
  expectSuccess(await request("POST", "/account/delete", { token: target.token, body: { confirmation: "DELETE" }, ctx: { waitUntil: (task) => tasks.push(task) } }));
  await Promise.all(tasks);
  assert.deepEqual(await mentions(target.markers), []);
  for (const table of userTables) assert.ok(await owned(table, other.userId) > 0, `${table} lost another user's rows`);
  assert.deepEqual((await mentions(other.markers)).sort(), [
    "account_auth_challenges", "account_browser_attempts", "account_calendar_accounts", "account_calendar_versions", "account_emails",
    "account_google_bookings", "account_google_event_refs", "account_identities",
    "account_meeting_details", "account_meeting_mutations", "account_meeting_projects", "account_meetings", "account_project_state",
    "account_projects", "account_recording_parts", "account_recording_tombstones",
    "account_recording_transcripts", "account_recordings", "account_sessions", "account_transcript_imports", "account_users",
  ]);
  const keys = [...env.ACCOUNT_AUDIO.objects.keys()];
  assert.ok(target.blobs.every((blob) => !keys.some((key) => key.includes(blob))));
  assert.ok(other.blobs.every((blob) => keys.includes(`recordings/${blob}/0`)));
});

test("a phone deletes one account recording even before upload; Mac sees the tombstone and old writes cannot revive it", async t => {
  const { env, request, login } = accountFlow(t);
  const phone = await login(verifiedEmail);
  const mac = await login(verifiedEmail);
  const other = await login("another@example.test");
  const meetingId = randomUUID(), id = randomUUID(), meeting = `/meetings/${meetingId}`, path = `${meeting}/recordings/${id}`;
  const create = token => request("PUT", meeting, {token, body: meetingChange("Fixture", 0)});
  expectSuccess(await create(phone.token));
  const listed = async token => expectSuccess(await request("GET", "/meetings?transcripts=lazy", {token}));
  const before = (await listed(mac.token)).version;
  assert.equal((await request("DELETE", path, {token: other.token})).status, 404);
  assert.equal((await request("DELETE", path, {token: phone.token})).status, 204);
  const updated = expectSuccess(await request("GET", `/meetings?since=${before}`, {token: mac.token}));
  assert.notEqual(updated.version, before);
  const [{ deletedAt, id: removedId }] = updated.meetings[0].deletedRecordings;
  assert.equal(removedId, id);
  assert.equal(typeof deletedAt, "number");
  assert.equal((await request("DELETE", path, {token: mac.token})).status, 204);
  assert.deepEqual((await listed(phone.token)).meetings[0].deletedRecordings, [{ id, deletedAt }]);
  const audio = new Uint8Array([1,2,3]);
  const manifest = {consent:true, size:3, sha256:createHash("sha256").update(audio).digest("hex"), mimeType:"audio/mp4", provider:"deepgram"};
  for (const [method, suffix, body] of [["PUT", "", manifest], ["PUT", "/parts/0", audio], ["POST", "/complete", {}],
    ["POST", "/delivered", {}], ["GET", "/transcript", undefined]]) {
    const reply = await request(method, path + suffix, {token: mac.token, body});
    assert.deepEqual([reply.status, reply.body], [410, {error:"recording_deleted"}]);
  }
  expectSuccess(await create(other.token));
  assert.deepEqual((await listed(other.token)).meetings[0].deletedRecordings, []);
  expectSuccess(await request("PUT", path, {token: other.token, body:manifest}));
  const sibling = await uploadRecording(env, request, phone.token, meeting, "Synthetic text to keep.");
  const removeMe = await uploadRecording(env, request, phone.token, meeting, "Synthetic text to remove.");
  assert.equal((await request("DELETE", `${meeting}/recordings/${removeMe}`, {token: phone.token})).status, 204);
  assert.deepEqual((await listed(mac.token)).meetings[0].recordings.map(x => x.id), [sibling]);
  await processPending(env, {fetch: () => assert.fail("unexpected provider request")});
  assert.equal((await request("DELETE", `${meeting}/recordings/${removeMe}`, {token: mac.token})).status, 204);
  expectSuccess(await request("GET", path, {token: other.token}));
});
