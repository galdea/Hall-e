import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { processPending } from "../src/account-recording.mjs";
import { ensureConsoleBridgeSchema } from "../src/imba-console-bridge.mjs";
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

  async function request(method, route, { token, body, ctx, contentType } = {}) {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (body !== undefined) {
      const binary = body instanceof Uint8Array;
      headers.set("content-type", contentType ?? (binary ? "application/octet-stream" : "application/json"));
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

  return { env, request, login, restart, codes };
}

test("calendar account labels follow the Imba-Context owner across devices and grant no Google access", async t => {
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

test("private pilot isolates twenty accounts, denies an outsider and revokes a removed tester", async t => {
  const {env, request, login, restart, codes} = accountFlow(t);
  delete env.ACCOUNT_RELAXED_LIMITS;
  const roster = Array.from({length: 20}, (_, i) => `pilot-${i}@example.test`);
  env.ACCOUNT_ALLOWED_EMAILS = roster.join(",");
  const sessions = [];
  for (const email of roster) {
    const session = await login(email);
    sessions.push(session);
    expectSuccess(await request("PUT", "/calendar-accounts", {token: session.token, body: {email}}));
  }
  assert.equal(new Set(sessions.map(session => session.userId)).size, 20);
  restart();
  for (const [index, {token}] of sessions.entries()) {
    assert.deepEqual(expectSuccess(await request("GET", "/calendar-accounts", {token})), {emails: [roster[index]]});
  }
  const email = "not-in-pilot@example.test";
  const {challengeId} = expectSuccess(await request("POST", "/auth/email/start", {body: {email}}));
  assert.equal(codes.has(email), false);
  assert.equal((await request("POST", "/auth/email/verify", {body: {challengeId, code: "000000"}})).status, 401);
  env.ACCOUNT_ALLOWED_EMAILS = roster.slice(1).join(",");
  assert.equal((await request("GET", "/auth/session", {token: sessions[0].token})).status, 401);
  assert.equal((await request("GET", "/auth/session", {token: sessions[1].token})).status, 200);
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

const archiveHash = value => createHash("sha256").update(value).digest("hex");

const meetingChange = (title, baseRevision = 0, extras = {}) => ({
  title, startAt, endAt, baseRevision, mutationId: randomUUID(), ...extras,
});

test("explicit conflict acceptance is bound to the booking and survives retries", async t => {
  const {request,login} = accountFlow(t);
  const owner = await login(verifiedEmail);
  const first = randomUUID(), confirmed = randomUUID();
  const book = (id,body) => request("PUT",`/meetings/${id}/google-booking`,{token:owner.token,body});
  const reserve = {action:"reserve",title:"Synthetic booking",startAt,endAt};
  expectSuccess(await book(first,reserve));
  assert.deepEqual((await book(confirmed,reserve)).body,{error:"schedule_conflict"});
  const accepted = {...reserve,acceptScheduleConflict:true};
  assert.deepEqual(expectSuccess(await book(confirmed,accepted)),{state:"reserved"});
  assert.deepEqual(expectSuccess(await book(confirmed,accepted)),{state:"reserved"});
  assert.deepEqual((await book(confirmed,{...accepted,endAt:"2026-11-20T15:00:00Z"})).body,{error:"booking_key_reused"});
  assert.deepEqual(expectSuccess(await book(confirmed,{action:"commit"})),{state:"committed"});
  assert.deepEqual(expectSuccess(await book(confirmed,{action:"commit"})),{state:"committed"});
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
  assert.equal((await request("POST", `${recording}/complete`, {
    token: phone.token, body: { padding: "x".repeat(2048) },
  })).status, 413);
  expectSuccess(await request("POST", `${recording}/complete`, { token: phone.token, body: {} }));
  expectSuccess(await request("POST", `${recording}/complete`, { token: phone.token }));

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

test("session offers only configured and permitted speech processors in the approved region", async t => {
  const { env, request, login } = accountFlow(t);
  const { token } = await login(verifiedEmail);
  const offered = async () => expectSuccess(await request("GET", "/auth/session", {token})).features.recordingProviders;
  env.ACCOUNT_ALLOWED_PROVIDERS = "speechmatics:eu1,elevenlabs";
  env.ACCOUNT_SPEECHMATICS_KEY = "fixture";
  env.ACCOUNT_SPEECHMATICS_REGION = "eu1";
  assert.deepEqual(await offered(), []);
  env.ACCOUNT_SPEECHMATICS_TRAINING_OPT_OUT = "confirmed";
  assert.deepEqual(await offered(), ["speechmatics:eu1"]);
  env.ACCOUNT_SPEECHMATICS_REGION = "us1";
  env.ACCOUNT_ELEVENLABS_KEY = "fixture";
  assert.deepEqual(await offered(), ["elevenlabs"]);
  env.ACCOUNT_ALLOWED_PROVIDERS = "elevenlabs,typo";
  assert.deepEqual(await offered(), []);
  env.ACCOUNT_ALLOWED_PROVIDERS = "deepgram";
  env.ACCOUNT_ENABLE_TRANSCRIPTION = "no";
  assert.deepEqual(await offered(), []);
});

test("the session advertises account deletion only when the operator enables it, and lazy transcripts and project sync always", async (t) => {
  const { env, request, login } = accountFlow(t);
  const { token } = await login(verifiedEmail);
  const features = async () => expectSuccess(await request("GET", "/auth/session", { token })).features;
  const expected = { accountDeletion: false, lazyTranscripts: true, transcriptArchive: true, transcriptArchiveChunks: true, transcriptImportChunks: true,
    projectSync: true, recordingDelete: true, scheduleProtection: true, scheduleConflictOverride: true, audioStorage: true, recordingProviders: ["deepgram"], audioDelivery: true, recordingRequeue: true,
    shareLinks: false, mcp: false, mcpOAuth: false, meetingPhotos: true, directCloudTranscription: false, sharedProjects: false,
    idempotentInvitations: false };
  assert.deepEqual(await features(), expected);
  for (const value of ["true", "YES", "1", " yes"]) {
    env.ACCOUNT_DELETION_ENABLED = value;
    assert.deepEqual(await features(), expected);
  }
  env.ACCOUNT_DELETION_ENABLED = "yes";
  assert.deepEqual(await features(), { ...expected, accountDeletion: true });
});

test("POST complete, transcribeStored and POST requeue kick immediate background transcription via ctx.waitUntil", async (t) => {
  const { env, request, login } = accountFlow(t);
  const { token } = await login(verifiedEmail);
  const meetingId = randomUUID();
  const meeting = `/meetings/${meetingId}`;
  expectSuccess(await request("PUT", meeting, { token, body: meetingChange("Immediate transcription meeting") }));

  let providerCalls = 0;
  t.mock.method(globalThis, "fetch", async (url, options) => {
    assert.equal(new URL(url).hostname, "api.deepgram.com");
    await new Response(options.body).arrayBuffer();
    providerCalls++;
    return Response.json({
      results: {
        channels: [{ alternatives: [{ transcript: `Auto ${providerCalls}`, words: [] }] }],
      },
    });
  });

  // 1. Standard upload + POST complete immediately kicks background transcription without waiting for cron.
  const firstId = randomUUID();
  const firstPath = `${meeting}/recordings/${firstId}`;
  const bytes = new TextEncoder().encode("synthetic immediate kick audio");
  const spec = {
    size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex"),
    consent: true, mimeType: "audio/mp4", provider: "deepgram",
  };
  const initTasks = [];
  expectSuccess(await request("PUT", firstPath, { token, body: spec, ctx: { waitUntil: task => initTasks.push(task) } }));
  assert.equal(initTasks.length, 0, "uploading manifest must not kick transcription");
  expectSuccess(await request("PUT", `${firstPath}/parts/0`, { token, body: bytes }));
  const completeTasks = [];
  expectSuccess(await request("POST", `${firstPath}/complete`, { token, body: {}, ctx: { waitUntil: task => completeTasks.push(task) } }));
  assert.equal(completeTasks.length, 1);
  await Promise.all(completeTasks);
  assert.equal(providerCalls, 1);
  const done = expectSuccess(await request("GET", firstPath, { token }));
  assert.equal(done.status, "completed");
  assert.equal(done.transcript, "Auto 1");

  // 2. Storage-only (hall-e) complete does NOT kick transcription, but transcribeStored promotion DOES.
  const secondId = randomUUID();
  const secondPath = `${meeting}/recordings/${secondId}`;
  expectSuccess(await request("PUT", secondPath, { token, body: { ...spec, provider: "hall-e" } }));
  expectSuccess(await request("PUT", `${secondPath}/parts/0`, { token, body: bytes }));
  const storeTasks = [];
  expectSuccess(await request("POST", `${secondPath}/complete`, { token, body: {}, ctx: { waitUntil: task => storeTasks.push(task) } }));
  assert.equal(storeTasks.length, 0);
  const promoteTasks = [];
  expectSuccess(await request("PUT", secondPath, {
    token, body: { ...spec, transcribeStored: true }, ctx: { waitUntil: task => promoteTasks.push(task) },
  }));
  assert.equal(promoteTasks.length, 1);
  await Promise.all(promoteTasks);
  assert.equal(providerCalls, 2);
  assert.equal(expectSuccess(await request("GET", secondPath, { token })).status, "completed");

  // 3. POST requeue on a failed recording also kicks immediate background transcription.
  await env.ACCOUNT_DB.prepare("UPDATE account_recordings SET status='failed',detail='provider_rejected',transcript=NULL WHERE id=?")
    .bind(secondId).run();
  const requeueTasks = [];
  expectSuccess(await request("POST", `${secondPath}/requeue`, { token, body: {}, ctx: { waitUntil: task => requeueTasks.push(task) } }));
  assert.equal(requeueTasks.length, 1);
  await Promise.all(requeueTasks);
  assert.equal(providerCalls, 3);
  assert.equal(expectSuccess(await request("GET", secondPath, { token })).status, "completed");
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
  // Whichever device the server answered first named the project; both spellings are one key.
  assert.equal(linked.project.name, live[0].name);
  assert.ok(["Obra del Puerto", "obra del puerto"].includes(live[0].name));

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
  await ensureConsoleBridgeSchema(db);
  env.ACCOUNT_DELETION_ENABLED = "yes";
  // Share links are part of the account too: the scan below demands their table be filled and emptied.
  env.ACCOUNT_SHARE_LINKS = "on";
  env.ACCOUNT_MCP = "on";
  env.ACCOUNT_PUBLIC_ORIGIN = "https://halle.test";
  t.mock.method(console, "log", () => {});
  async function populate(email) {
    const device = await login(email);
    await login(email);
    expectSuccess(await request("PUT", "/calendar-accounts", {token: device.token, body: {email}}));
    const archiveId = randomUUID();
    expectSuccess(await request("PUT", "/transcript-archive/" + archiveId, {token:device.token,
      body:{consent:true, title:"Synthetic library", startAt, endAt, transcript:"Synthetic archived text"}}));
    const draftId = randomUUID(), draftHash = archiveHash("onetwo");
    const draft = "/transcript-archive/"+draftId+"/uploads/"+archiveHash(draftHash+":::");
    expectSuccess(await request("PUT",draft,{token:device.token,body:{consent:true,title:"Partial",startAt,endAt,
      parts:2,bytes:6,sha256:draftHash}}));
    expectSuccess(await request("PUT",draft+"/parts/0",{token:device.token,body:{type:"text",data:"one"}}));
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
    const largeImportId = randomUUID();
    const fixture = "Document " + device.userId;
    const digest = archiveHash(fixture);
    const uploadPath = meeting+"/imports/"+largeImportId+"/uploads/"+digest;
    expectSuccess(await request("PUT",uploadPath,{token:device.token,body:{sha256:digest,bytes:Buffer.byteLength(fixture),parts:1,consent:true}}));
    expectSuccess(await request("PUT",uploadPath+"/parts/0",{token:device.token,body:{type:"text",data:fixture}}));
    expectSuccess(await request("POST",uploadPath+"/commit",{token:device.token,body:{}}));
    expectSuccess(await request("POST", `${meeting}/recordings/${importId}/shares`, {token: device.token, body: {}}));
    expectSuccess(await request("POST", "/agent-tokens", {token: device.token, body: {label: "Synthetic tool"}}));
    const photoId = randomUUID();
    expectSuccess(await request("PUT", `${meeting}/photos/${photoId}`, {token: device.token,
      body: new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]), contentType: "image/jpeg"}));
    // A phone which retries after its meeting was deleted must not attach its old import to a different meeting.
    const deletedPath = "/meetings/" + randomUUID();
    const retiredSlot = {startAt: "2026-11-21T10:00:00Z", endAt: "2026-11-21T11:00:00Z"};
    const deletedMeeting = expectSuccess(await request("PUT", deletedPath, {
      token: device.token, body: meetingChange("Retired import fixture", 0, retiredSlot),
    })).meeting;
    const retiredId = randomUUID();
    const imported = {token: device.token, body: {transcript: fixture, consent: true}};
    expectSuccess(await request("PUT", deletedPath + "/imports/" + retiredId, imported));
    expectSuccess(await request("PUT", deletedPath, {
      token: device.token, body: meetingChange(deletedMeeting.title, deletedMeeting.revision, {...retiredSlot, deleted: true}),
    }));
    assert.equal((await request("PUT", meeting + "/imports/" + retiredId, imported)).status, 410);
    // Workspace context tables keyed by user_id (children referencing project.id, meetingId, org, person).
    const orgId = randomUUID();
    const personId = randomUUID();
    const segmentId = randomUUID();
    const taskId = randomUUID();
    const decisionId = randomUUID();
    const auditId = randomUUID();
    const ruleId = randomUUID();
    const digestId = randomUUID();
    const ideaId = randomUUID();
    const repoId = randomUUID();
    const insightId = randomUUID();
    const nowIso = "2026-11-20T14:35:00.000Z";
    await db.batch([
      db.prepare(`INSERT INTO account_organizations (user_id, id, name, kind, updated_at) VALUES (?,?,?,'company',?)`)
        .bind(device.userId, orgId, `Org ${email}`, nowIso),
      db.prepare(`INSERT INTO account_project_cards (user_id, project_id, organization_id, summary, updated_at) VALUES (?,?,?,'Synthetic card',?)`)
        .bind(device.userId, project.id, orgId, nowIso),
      db.prepare(`INSERT INTO account_people (user_id, id, name, updated_at) VALUES (?,?,?,?)`)
        .bind(device.userId, personId, `Person ${email}`, nowIso),
      db.prepare(`INSERT INTO account_person_project_roles (user_id, person_id, project_id, role, updated_at) VALUES (?,?,?,'member',?)`)
        .bind(device.userId, personId, project.id, nowIso),
      db.prepare(`INSERT INTO meeting_speaker_bindings (user_id, meeting_id, speaker_label, person_id, display_name, confidence, source, updated_at) VALUES (?,?,'Speaker 1',?,?,0.9,'user_confirmed',?)`)
        .bind(device.userId, meetingId, personId, `Person ${email}`, nowIso),
      db.prepare(`INSERT INTO meeting_topic_segments (user_id, id, meeting_id, ordinal, segment_kind, project_id, title, updated_at) VALUES (?,?,?,0,'project_topic',?,'Topic',?)`)
        .bind(device.userId, segmentId, meetingId, project.id, nowIso),
      db.prepare(`INSERT INTO meeting_findings (id, user_id, meeting_id, segment_id, project_id, kind, title, detail_text, source_quote, quote_verified, claim_status, created_at, updated_at) VALUES (?,?,?,?,?,'task','Finding','Detail','Quote',1,'confirmed',?,?)`)
        .bind(randomUUID(), device.userId, meetingId, segmentId, project.id, nowIso, nowIso),
      db.prepare(`INSERT INTO imba_console_project_links (user_id, context_project_id, console_project_id, repo_hint, created_at, updated_at) VALUES (?,?,?,'galdea/Hall-e',?,?)`)
        .bind(device.userId, project.id, `console-${project.id}`, nowIso, nowIso),
      db.prepare(`INSERT INTO imba_console_work_orders (work_order_id, user_id, project_id, task_id, ticket_rev, context_rev, snapshot_id, status, payload_json, created_at, updated_at) VALUES (?,?,?,?,1,'ctx-rev','snap-1','issued','{}',?,?)`)
        .bind(`wo-${device.userId}`, device.userId, project.id, taskId, nowIso, nowIso),
      db.prepare(`INSERT INTO imba_console_execution_reports (dedupe_key, work_order_id, user_id, project_id, task_id, ticket_rev, context_rev, execution_state, provider_state, witness, outcome, payload_json, created_at) VALUES (?,?,?,?,?,1,'ctx-rev','tests_passed','ok','tests','accepted','{}',?)`)
        .bind(`rep-${device.userId}`, `wo-${device.userId}`, device.userId, project.id, taskId, nowIso),
      db.prepare(`INSERT INTO project_tasks (user_id, id, project_id, title, owner_person_id, source_meeting_id, updated_at) VALUES (?,?,?,'Task',?,?,?)`)
        .bind(device.userId, taskId, project.id, personId, meetingId, nowIso),
      db.prepare(`INSERT INTO project_decisions (user_id, id, project_id, decision, decided_at, source_meeting_id) VALUES (?,?,?,'Decision',?,?)`)
        .bind(device.userId, decisionId, project.id, nowIso, meetingId),
      db.prepare(`INSERT INTO project_living_context (user_id, project_id, executive_summary, generated_at) VALUES (?,?,'Summary',?)`)
        .bind(device.userId, project.id, nowIso),
      db.prepare(`INSERT INTO context_mutation_audit (id, user_id, actor_type, actor_name, entity_type, entity_id, created_at) VALUES (?,?,'user','tester','task',?,?)`)
        .bind(auditId, device.userId, taskId, nowIso),
      db.prepare(`INSERT INTO context_correction_rules (user_id, id, match_phrase, target_project_id, created_at) VALUES (?,?,'phrase',?,?)`)
        .bind(device.userId, ruleId, project.id, nowIso),
      db.prepare(`INSERT INTO project_email_digests (user_id, id, provider, thread_id, account_email, project_id, subject, summary, last_message_at, updated_at) VALUES (?,?,'gmail',?,?,?,?,?,?,?)`)
        .bind(device.userId, digestId, `thread-${device.userId}`, email, project.id, "Subject", "Digest", nowIso, nowIso),
      db.prepare(`INSERT INTO project_ideas (user_id, id, project_id, title, source_meeting_id, updated_at) VALUES (?,?,?,'Idea',?,?)`)
        .bind(device.userId, ideaId, project.id, meetingId, nowIso),
      db.prepare(`INSERT INTO project_repositories (user_id, id, project_id, repo_full_name, updated_at) VALUES (?,?,?,'galdea/Hall-e',?)`)
        .bind(device.userId, repoId, project.id, nowIso),
      db.prepare(`INSERT INTO project_insights (user_id, id, project_id, title, body_md, created_at, updated_at) VALUES (?,?,?,'Insight','Body',?,?)`)
        .bind(device.userId, insightId, project.id, nowIso, nowIso),
      db.prepare(`INSERT INTO imba_project_memberships (user_id, project_id, member_user_id, member_email, role, status, updated_at) VALUES (?,?,?,?,'member','active',?)`)
        .bind(device.userId, project.id, `member-${device.userId}`, `member-${email}`, nowIso),
      db.prepare(`INSERT INTO imba_project_invitations (user_id, id, project_id, target_email, role, token_hash, expires_at, created_at) VALUES (?,?,?,?,'member',?,?,?)`)
        .bind(device.userId, randomUUID(), project.id, `invitee-${email}`, randomUUID(), Date.now() + 60_000, Date.now()),
      db.prepare(`INSERT INTO imba_source_bindings (user_id, id, project_id, adapter, external_resource_id, scope, state) VALUES (?,?,?,'github','galdea/Hall-e','read_only','ready')`)
        .bind(device.userId, `bind-${device.userId}`, project.id),
      db.prepare(`INSERT INTO imba_sync_tombstones (user_id, scope_id, entity_type, entity_id, deleted_at, deleted_by, revision) VALUES (?,?, 'note', ?, ?, ?, 1)`)
        .bind(device.userId, project.id, `ent-${device.userId}`, nowIso, device.userId),
      db.prepare(`INSERT INTO imba_sync_outbox (user_id, id, scope_id, idempotency_key, event_type, payload_json, revision, created_at) VALUES (?,?,?,?, 'created', '{}', 1, ?)`)
        .bind(device.userId, randomUUID(), project.id, `idem-${device.userId}`, nowIso),
      db.prepare(`INSERT INTO imba_context_revisions (user_id, id, project_id, session_id, transcript_rev, stage, summary_md, created_at, updated_at) VALUES (?,?,?,?,1,'draft','Summary',?,?)`)
        .bind(device.userId, `rev-${device.userId}`, project.id, meetingId, nowIso, nowIso),
      db.prepare(`INSERT INTO imba_publications (user_id, id, project_id, meeting_id, revision_id, audience_json, artifact_type, transcript_text, summary_md, published_by, published_at) VALUES (?,?,?,?,?,'[]','meeting_full','Transcript','Summary',?,?)`)
        .bind(device.userId, `pub-${device.userId}`, project.id, meetingId, `rev-${device.userId}`, device.userId, nowIso),
      db.prepare(`INSERT INTO imba_source_evidence (user_id, id, binding_id, project_id, external_id, content_rev, source_ref, title, excerpt, observed_at) VALUES (?,?,?,?,?,'r1','ref','Title','Excerpt',?)`)
        .bind(device.userId, `ev-${device.userId}`, `bind-${device.userId}`, project.id, `ext-${device.userId}`, nowIso),
      db.prepare(`INSERT INTO imba_whatsapp_findings (user_id, id, project_id, chat_id, finding, observed_at, opaque_source_ref, dedup_fingerprint, observed_from, observed_to) VALUES (?,?,?,'chat-1','Work finding',?,'ref',?,?,?)`)
        .bind(device.userId, `wa-${device.userId}`, project.id, nowIso, `fp-${device.userId}`, nowIso, nowIso),
      db.prepare(`INSERT INTO imba_direct_transcription_usage (user_id, month_key, request_count, updated_at) VALUES (?, '2026-12', 1, ?)`)
        .bind(device.userId, nowIso),
      db.prepare(`INSERT INTO imba_project_auto_share (project_id, user_id, auto_share_project_meetings, internal_domains_json, updated_at) VALUES (?, ?, 0, '[]', ?)`)
        .bind(project.id, device.userId, nowIso),
      db.prepare(`INSERT INTO account_display_names (user_id, display_name, updated_at) VALUES (?, ?, ?)`)
        .bind(device.userId, `Name ${device.userId}`, Date.now()),
      db.prepare(`INSERT INTO mcp_oauth_grants (grant_id, user_id, client_id, client_name, kind, scopes_json, created_at) VALUES (?, ?, 'codex', 'Codex', 'codex', '["context:read"]', ?)`)
        .bind(`grant-${device.userId}`, device.userId, Date.now()),
      db.prepare(`INSERT INTO mcp_oauth_codes (code_digest, grant_id, user_id, client_id, redirect_uri, code_challenge, code_challenge_method, scopes_json, created_at, expires_at) VALUES (?, ?, ?, 'codex', 'http://127.0.0.1/callback', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 'S256', '["context:read"]', ?, ?)`)
        .bind(`code-${device.userId}`, `grant-${device.userId}`, device.userId, Date.now(), Date.now() + 60_000),
      db.prepare(`INSERT INTO mcp_oauth_tokens (token_id, grant_id, user_id, client_id, scopes_json, access_token_digest, refresh_token_digest, created_at, expires_at, refresh_expires_at) VALUES (?, ?, ?, 'codex', '["context:read"]', ?, ?, ?, ?, ?)`)
        .bind(`tok-${device.userId}`, `grant-${device.userId}`, device.userId, `at-${device.userId}`, `rt-${device.userId}`, Date.now(), Date.now() + 60_000, Date.now() + 120_000),
      db.prepare(`INSERT INTO mcp_oauth_requests (request_id, poll_digest, client_id, client_name, client_kind, redirect_uri, code_challenge, code_challenge_method, scopes_json, status, user_id, created_at, expires_at) VALUES (?, ?, 'codex', 'Codex', 'codex', 'http://127.0.0.1/callback', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 'S256', '["context:read"]', 'pending', ?, ?, ?)`)
        .bind(`req-${device.userId}`, `poll-${device.userId}`, device.userId, Date.now(), Date.now() + 60_000),
    ]);
    // Unfinished sign-in elsewhere and an unfinished link from this session, including a browser attempt.
    const linkEmail = `link-${email}`;
    expectSuccess(await request("POST", "/auth/email/start", { body: { email } }));
    const { challengeId } = expectSuccess(await request("POST", "/auth/email/start", { token: device.token, body: { email: linkEmail, link: true } }));
    await db.prepare(`INSERT INTO account_browser_attempts (poll_hash,state_hash,link_bearer_hash,challenge_id,expires_at,phase)
      VALUES (?,?,?,?,?,'waiting')`).bind(randomUUID(), randomUUID(), randomUUID(), challengeId, Date.now() + 60_000).run();
    const sessions = (await db.prepare("SELECT session_id FROM account_sessions WHERE user_id=?").bind(device.userId).all()).results;
    const blobs = (await db.prepare("SELECT blob_id FROM account_recordings WHERE user_id=?").bind(device.userId).all()).results;
    const grant = randomUUID();
    await db.prepare("INSERT INTO calendar_provider_grants VALUES(?,?,'google',?,?,'encrypted',1,1)").bind(grant,device.userId,grant,email).run();
    await db.prepare("INSERT INTO calendar_oauth_states VALUES(?,?,'google','encrypted',?)").bind(randomUUID(),device.userId,Date.now()+60000).run();
    await db.prepare("INSERT INTO calendar_watches VALUES(?,'google',?,'resource','digest',?)").bind(grant,randomUUID(),Date.now()+60000).run();
    await db.prepare("INSERT INTO calendar_protection(user_id,mode,since,marker,targets) VALUES(?,'notify','today','fixture',?)").bind(device.userId,JSON.stringify([grant])).run();
    await db.prepare("INSERT INTO calendar_sync_blocks VALUES(?,?,'event','start','end','v1')").bind(device.userId,grant).run();
    await db.prepare("INSERT INTO calendar_sync_intents VALUES(?,?,'start','end','id','active')").bind(device.userId,grant).run();
    const markers = [device.userId, grant, email, linkEmail, challengeId, meetingId, project.id, importId, archiveId, ...recordingIds,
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
    "account_agent_tokens", "account_archive_upload_chunks", "account_archive_uploads", "account_auth_challenges", "account_browser_attempts", "account_calendar_accounts", "account_calendar_versions", "account_display_names", "account_emails",
    "account_google_bookings", "account_google_event_refs", "account_identities", "account_import_document_chunks", "account_import_documents",
    "account_meeting_details", "account_meeting_mutations", "account_meeting_photos", "account_meeting_projects", "account_meetings",
    "account_organizations", "account_people", "account_person_project_roles", "account_project_cards", "account_project_state",
    "account_projects", "account_recording_parts", "account_recording_tombstones",
    "account_recording_transcripts", "account_recordings", "account_removed_import_ids", "account_sessions", "account_transcript_archive_chunks",
    "account_transcript_archives", "account_transcript_imports", "account_transcript_shares", "account_transcript_usage", "account_users",
    "calendar_oauth_states", "calendar_protection", "calendar_provider_grants", "calendar_sync_blocks", "calendar_sync_intents", "calendar_watches",
    "context_correction_rules", "context_mutation_audit",
    "imba_console_execution_reports", "imba_console_project_links", "imba_console_work_orders",
    "imba_context_revisions", "imba_direct_transcription_usage", "imba_project_auto_share", "imba_project_invitations", "imba_project_memberships", "imba_publications",
    "imba_source_bindings", "imba_source_evidence", "imba_sync_outbox", "imba_sync_tombstones", "imba_whatsapp_findings",
    "mcp_oauth_codes", "mcp_oauth_grants", "mcp_oauth_requests", "mcp_oauth_tokens",
    "meeting_findings", "meeting_speaker_bindings", "meeting_topic_segments",
    "project_decisions", "project_email_digests", "project_ideas", "project_insights", "project_living_context", "project_repositories", "project_tasks",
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

test("native archive copies preserve exact segmented content across devices, restarts, retries and owner deletion", async t => {
  const {env,request,login,restart} = accountFlow(t);
  const phone = await login(verifiedEmail), mac = await login(verifiedEmail), stranger = await login("other@example.test");
  const id = randomUUID(), path = "/transcript-archive/" + id, route = "/meetings/" + id + "/recordings/" + id;
  const project = {id:randomUUID(),name:"Archive project"};
  // Cross a storage chunk inside a multi-byte code point, and include a BOM and embedded NUL.
  const transcript = "x".repeat(524287) + "🌙\uFEFF\u0000\n" + "ñ".repeat(80000);
  const structuredTranscript = JSON.stringify({version:1,localeUsed:"es-CL",
    segments:[{start:1.125,duration:2.5,track:"mixed",text:"prueba",speaker:3,speakerConfidence:0.75}],
    words:Array.from({length:29000},() => ({word:"prueba",start:1.125,end:3.625,speaker:3,confidence:0.9}))});
  const body = {consent:true,title:"Completa",startAt,endAt,transcript,structuredTranscript,project};
  const put = (device, value=body) => request("PUT",path,{token:device.token,body:value});
  const get = (device,path) => request("GET",path,{token:device.token});
  const digest = value => createHash("sha256").update(value).digest("hex");
  const receipt = {meetingId:id,recordingId:id,sha256:digest(transcript),structuredSHA256:digest(structuredTranscript)};
  const snapshot = (device, query="") => get(device,"/meetings"+query).then(expectSuccess);
  assert.equal((await request("PUT",path,{body})).status,401);
  assert.equal(expectSuccess(await get(mac,"/auth/session")).features.transcriptArchive,true);
  const version = (await snapshot(phone)).version;
  const first = await Promise.all([put(mac),put(mac)]);
  for (const result of first) assert.deepEqual(expectSuccess(result), receipt);
  restart();
  assert.deepEqual(expectSuccess(await put(mac)),receipt);
  for (const query of ["?since="+version,"?transcripts=lazy"]) {
    const agenda = await snapshot(phone,query);
    assert.equal(agenda.meetings.length,1);
    const [meeting] = agenda.meetings;
    assert.deepEqual([meeting.id,meeting.kind,meeting.project,meeting.revision],[id,"capture",project,1]);
    const [recording] = meeting.recordings;
    assert.deepEqual([recording.id,recording.source,recording.transcript,recording.transcriptBytes,recording.structuredSHA256],
      [id,"mac-archive",null,Buffer.byteLength(transcript),receipt.structuredSHA256]);
    assert.ok(recording.transcriptAvailable && recording.transcriptStoredSeparately);
    assert.ok(JSON.stringify(agenda).length < 4096);
  }
  assert.equal(digest(expectSuccess(await get(phone,route+"/transcript"))),receipt.sha256);
  const restored = expectSuccess(await get(phone,route+"/transcript-structure"));
  assert.deepEqual(restored.segments,JSON.parse(structuredTranscript).segments);
  assert.equal(digest(JSON.stringify(restored)),receipt.structuredSHA256);
  assert.equal((await get(stranger,route+"/transcript")).status,404);
  assert.equal((await get(stranger,route+"/transcript-structure")).status,404);
  assert.deepEqual((await snapshot(stranger)).meetings,[]);
  assert.equal(env.ACCOUNT_AUDIO.objects.size,0);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_recordings").first("n"),0);
  assert.equal((await put(mac,{...body,transcript:"different"})).body.error,"archive_conflict");
  assert.equal((await put(mac,{...body,structuredTranscript:null})).body.error,"archive_conflict");
  // An ordinary scheduled meeting can share an archival capture's time.
  expectSuccess(await request("PUT","/meetings/"+randomUUID(),{token:phone.token,body:meetingChange("Scheduled")}));
  expectSuccess(await request("PUT","/meetings/"+id,{token:phone.token,body:meetingChange("Edited on phone",1)}));
  assert.deepEqual(expectSuccess(await put(mac)),receipt);
  assert.equal((await snapshot(mac)).meetings.find(m=>m.id===id).title,"Edited on phone");
  // Older audio clients must not report success or create an unrelated audio tombstone here.
  assert.equal((await request("DELETE",route,{token:phone.token})).status,404);
  const beforeRemoval = (await snapshot(mac)).version;
  const remove = device => request("DELETE","/meetings/"+id+"/imports/"+id,{token:device.token});
  assert.equal((await remove(stranger)).status,404);
  assert.equal((await remove(phone)).status,204);
  assert.equal((await remove(phone)).status,204);
  assert.deepEqual((await snapshot(mac,"?since="+beforeRemoval)).meetings.find(m=>m.id===id).recordings,[]);
  assert.equal((await get(phone,route+"/transcript")).status,410);
  assert.equal((await put(mac)).body.error,"archive_removed");
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_transcript_archive_chunks").first("n"),0);

  // A different owner may independently have exactly the same local recording UUID.
  expectSuccess(await put(stranger,{...body,project:null,transcript:"Another owner's text",structuredTranscript:null}));
  assert.equal(expectSuccess(await get(stranger,route+"/transcript")),"Another owner's text");
  env.ACCOUNT_DELETION_ENABLED="yes";
  expectSuccess(await request("POST","/account/delete",{token:stranger.token,body:{confirmation:"DELETE"}}));
  for (const table of ["account_transcript_archives","account_transcript_archive_chunks"]) {
    assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM "+table+" WHERE user_id=?").bind(stranger.userId).first("n"),0);
  }
});

test("an incomplete, oversized, privacy-invalid, conflicting or over-quota archive creates no partial records", async t => {
  const {env,request,login} = accountFlow(t);
  const {token} = await login(verifiedEmail);
  const put = (id,body) => request("PUT","/transcript-archive/"+id,{token,body});
  const base = {consent:true,title:"Example",startAt,endAt,transcript:"hello"};
  const struct = {version:1,localeUsed:"en",segments:[{start:0,duration:0,track:"mic",text:"hello"}]};
  assert.equal((await put(randomUUID(),{...base,consent:false})).status,400);
  assert.equal((await put(randomUUID(),{...base,structuredTranscript:JSON.stringify({...struct,providerMetadata:{}})})).status,400);
  assert.equal((await put(randomUUID(),{...base,structuredTranscript:"{"})).status,400);
  assert.equal((await put(randomUUID(),{...base,transcript:"x".repeat(8*1024*1024+1)})).status,413);
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER = 5;
  assert.deepEqual((await put(randomUUID(),{...base,transcript:"hello!"})).body,{error:"archive_quota"});
  assert.deepEqual(expectSuccess(await request("GET","/meetings",{token})).meetings,[]);
  const id = randomUUID();
  expectSuccess(await request("PUT","/meetings/"+id,{token,body:meetingChange("Existing meeting")}));
  assert.deepEqual((await put(id,base)).body,{error:"archive_conflict"});
  const archiveId = randomUUID();
  expectSuccess(await put(archiveId,base));
  const versions = await Promise.all([put(randomUUID(),base),put(archiveId,base)]);
  assert.deepEqual(versions.map(r=>r.status),[507,200]);
  expectSuccess(await request("PUT","/meetings/"+archiveId,{token,body:{baseRevision:1,mutationId:randomUUID(),deleted:true}}));
  assert.deepEqual((await put(archiveId,base)).body,{error:"archive_removed"});
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_transcript_archive_chunks").first("n"),0);
  expectSuccess(await put(randomUUID(),base));
});

test("retranscribed archives atomically replace both versions, survive lost responses and reject stale editors", async t => {
  const {env,request,login,restart} = accountFlow(t);
  const mac = await login(verifiedEmail), phone = await login(verifiedEmail), other = await login("unrelated@example.test");
  const id = randomUUID(), path = "/transcript-archive/" + id, meeting = "/meetings/" + id;
  const read = token => request("GET",meeting+"/recordings/"+id+"/transcript",{token});
  const write = (body,token=mac.token) => request("PUT",path,{token,body});
  const agenda = () => request("GET","/meetings?transcripts=lazy",{token:phone.token}).then(expectSuccess);
  const timing = n => JSON.stringify({version:1, localeUsed:"en", segments:[{start:n,duration:1,text:"test",track:"mic"}]});
  const initial = {consent:true,title:"Finished",startAt,endAt,transcript:"one",structuredTranscript:timing(1)};
  const previous = receipt => ({sha256:receipt.sha256,structuredSHA256:receipt.structuredSHA256});
  const first = expectSuccess(await write(initial));
  const before = (await agenda()).version;
  const edit = {...initial,previous:previous(first),title:"Ignore stale title",transcript:"two",structuredTranscript:timing(2)};
  assert.equal((await write({...edit,previous:{sha256:first.sha256}})).status,409);
  assert.equal((await write(edit,other.token)).status,409);
  assert.equal((await write({...edit, previous:{sha256:"invalid"}})).status,400);
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER = Buffer.byteLength(initial.structuredTranscript) + 3;
  assert.deepEqual((await write({...edit,transcript:"four"})).body,{error:"archive_quota"});
  assert.equal(expectSuccess(await read(phone.token)),"one");
  // The quota permits a same-size replacement at the ceiling. Competing writes cannot both win.
  const results = await Promise.all([write(edit),write({...edit,transcript:"alt"})]);
  assert.deepEqual(results.map(r=>r.status).sort(),[200,409]);
  const winner = results[0].status === 200 ? edit : {...edit,transcript:"alt"};
  const receipt = expectSuccess(results.find(r=>r.status === 200));
  restart();
  assert.deepEqual(expectSuccess(await write(winner)),receipt);
  const snapshot = await agenda();
  assert.notEqual(snapshot.version,before);
  assert.equal(snapshot.meetings.length,1);
  const [updated] = snapshot.meetings;
  assert.equal(updated.revision,1);
  assert.equal(updated.title,initial.title);
  assert.equal(updated.recordings[0].sha256,receipt.sha256);
  assert.equal(updated.recordings[0].structuredSHA256,receipt.structuredSHA256);
  assert.equal(expectSuccess(await read(phone.token)),winner.transcript);
  assert.deepEqual((await write(initial)).body,{error:"archive_conflict"});
  // A time-only correction changes the refresh version even when the phone's readable text is unchanged.
  const corrected = {...winner,previous:previous(receipt),structuredTranscript:timing(3)};
  const times = expectSuccess(await write(corrected));
  assert.equal(times.sha256,receipt.sha256);
  assert.notEqual(times.structuredSHA256,receipt.structuredSHA256);
  assert.notEqual((await agenda()).version,snapshot.version);
  assert.equal((await request("DELETE",meeting+"/imports/"+id,{token:phone.token})).status,204);
  assert.deepEqual((await write({...corrected,previous:previous(times)})).body,{error:"archive_removed"});
});

test("a native chunked archive resumes privately and publishes matching text and structure together exactly once", async t => {
  const {env,request,login,restart} = accountFlow(t);
  const {token} = await login(verifiedEmail), phone = await login(verifiedEmail), other = await login("unrelated@example.test");
  const id = randomUUID();
  const text = "🦎".repeat(15000) + "Á".repeat(26000) + "\nend";
  const head = '{"localeUsed":"es-CL","segments":[';
  const seg = JSON.stringify({start:0,duration:1,track:"mic",text:'quote " comma, backslash \\ separator } ]'});
  const mark = '],"version":1,"words":[';
  const w = JSON.stringify({end:2.5,speaker:0,start:1.25,word:"sintético"});
  const parts = [
    ["text","🦎".repeat(15000)],["text","Á".repeat(26000)+"\nend"],["head",head],["segments",seg],
    ["segments",","+seg],["words-start",mark],
    ...Array.from({length:48},(_,i)=>["words",(i ? "," : "")+Array(970).fill(w).join(",")]),["end","]}"],
  ];
  const structure = parts.filter(([type])=> type !== "text").map(([,data])=>data).join("");
  const manifest = {consent:true,title:"Native archive",startAt,endAt,parts:parts.length,bytes:Buffer.byteLength(text),
    sha256:archiveHash(text),structuredBytes:Buffer.byteLength(structure),structuredSHA256:archiveHash(structure)};
  const base = "/transcript-archive/"+id+"/uploads/"+archiveHash([manifest.sha256,manifest.structuredSHA256,"",""].join(":"));
  const begin = () => request("PUT",base,{token,body:manifest});
  const commit = () => request("POST",base+"/commit",{token,body:{}});
  const upload = (i,override,session=token) => {
    const [type,data] = parts[i];
    return request("PUT",base+"/parts/"+i,{token:session,body:override ?? {type,data}});
  };
  assert.deepEqual(expectSuccess(await begin()),{nextPart:0});
  assert.deepEqual((await commit()).body,{error:"archive_incomplete"});
  assert.equal((await upload(0,undefined,other.token)).status,404);
  assert.equal((await upload(1)).status,409);
  assert.equal((await upload(0,{type:"text",data:"x".repeat(65537)})).status,413);
  assert.deepEqual(expectSuccess(await upload(0)),{nextPart:1});
  restart(); // The connection dropped after the first chunk was written. A fresh client can resume.
  assert.deepEqual(expectSuccess(await begin()),{nextPart:1});
  assert.deepEqual(expectSuccess(await upload(0)),{nextPart:1});
  assert.equal((await upload(0,{type:"text",data:"other"})).status,409);
  assert.deepEqual(expectSuccess(await request("GET","/meetings",{token:phone.token})).meetings,[]);
  for (let i=1;i<parts.length;i++) {
    if (i===3) assert.equal((await upload(i,{type:"segments",data:'{"start":0,"duration":1,"text":"test","track":"mic","providerMetadata":{}}'})).status,400);
    if (i===parts.length-1) assert.equal((await upload(i,{type:"end",data:'}}'})).status,400);
    assert.deepEqual(expectSuccess(await upload(i)),{nextPart:i+1});
  }
  const receipt = {meetingId:id,recordingId:id,sha256:manifest.sha256,structuredSHA256:manifest.structuredSHA256};
  assert.deepEqual(expectSuccess(await commit()),receipt);
  assert.deepEqual(expectSuccess(await commit()),receipt);
  assert.deepEqual(expectSuccess(await begin()),receipt);
  const agenda = expectSuccess(await request("GET","/meetings?transcripts=lazy",{token:phone.token})).meetings;
  assert.equal(agenda.length,1);
  assert.equal(agenda[0].recordings[0].sha256,manifest.sha256);
  const path = "/meetings/"+id+"/recordings/"+id;
  assert.equal(archiveHash(expectSuccess(await request("GET",path+"/transcript",{token:phone.token}))),receipt.sha256);
  // Compare the raw public representation, including escape spelling and ordering.
  const raw = await accountWorker.fetch(new Request(prefix+path+"/transcript-structure",{headers:{authorization:"Bearer "+phone.token}}),env);
  assert.equal(archiveHash(await raw.text()),receipt.structuredSHA256);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT count(*) AS n FROM account_archive_uploads").first("n"),0);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT count(*) AS n FROM account_archive_upload_chunks").first("n"),0);
});

test("expired or cancelled uploads release reservations, and staged corrections compare the original version at commit", async t => {
  const {env,request,login} = accountFlow(t);
  const {token} = await login(verifiedEmail);
  const id=randomUUID(), path="/transcript-archive/"+id;
  const base={consent:true,title:"Synthetic",startAt,endAt};
  const put=(p,body)=>request("PUT",p,{token,body});
  const begin = async (text,previous,parts=1) => {
    const sha256 = archiveHash(text), key = archiveHash([sha256,"",previous?.sha256 ?? "",""].join(":"));
    const url=path+"/uploads/"+key;
    return {url, reply:await put(url,{...base,sha256,bytes:Buffer.byteLength(text),parts,previous})};
  };
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER=12;
  const aborted=await begin("part1+2",undefined,2);
  expectSuccess(aborted.reply);
  expectSuccess(await put(aborted.url+"/parts/0",{type:"text",data:"part1"}));
  assert.equal((await begin("another")).reply.status,507);
  await env.ACCOUNT_DB.exec("UPDATE account_archive_uploads SET expires_at=0");
  assert.equal((await put(aborted.url+"/parts/1",{type:"text",data:"+2"})).status,404);
  const next=await begin("another");
  expectSuccess(next.reply);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT count(*) AS n FROM account_archive_upload_chunks").first("n"),0);
  expectSuccess(await request("DELETE",next.url,{token}));
  const first=expectSuccess(await put(path,{...base,transcript:"old"}));
  const previous={sha256:first.sha256};
  const change=await begin("new",previous);
  expectSuccess(change.reply);
  assert.equal((await put(change.url+"/parts/0",{type:"text",data:"bad"})).status,400);
  expectSuccess(await put(change.url+"/parts/0",{type:"text",data:"new"}));
  const won=expectSuccess(await put(path,{...base,transcript:"wins",previous}));
  assert.equal((await request("POST",change.url+"/commit",{token})).status,409);
  const listing = expectSuccess(await request("GET","/meetings",{token})).meetings;
  assert.equal(listing[0].recordings[0].sha256,won.sha256);
  const late=await begin("later",{sha256:won.sha256});
  expectSuccess(late.reply);
  expectSuccess(await put(late.url+"/parts/0",{type:"text",data:"later"}));
  expectSuccess(await request("DELETE","/meetings/"+id+"/imports/"+id,{token}));
  assert.equal((await request("POST",late.url+"/commit",{token})).status,404);
  assert.equal((await begin("later",{sha256:won.sha256})).reply.status,410);
});

test("the full account service retains legacy phone imports independently of its archive quota", async t => {
  const {env,request,login}=accountFlow(t);
  const {token}=await login(verifiedEmail);
  env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER=0;
  const id=randomUUID(), path="/meetings/"+id, recording=randomUUID();
  expectSuccess(await request("PUT",path,{token,body:meetingChange("Legacy phone")}));
  const imported=await request("PUT",path+"/imports/"+recording,{token,body:{consent:true,transcript:"Legacy text"}});
  assert.equal(expectSuccess(imported).recording.transcript,"Legacy text");
  assert.equal(expectSuccess(await request("GET","/auth/session",{token})).features.transcriptImportQuota,undefined);
  const blocked=await request("PUT","/transcript-archive/"+randomUUID(),
    {token,body:{consent:true,title:"Legacy archive",startAt,endAt,transcript:"x"}});
  assert.equal(blocked.status,507);
});

test("a phone import and an audio upload cannot publish two recordings at the same address", async t => {
  const {request,login}=accountFlow(t);
  const {token}=await login(verifiedEmail);
  const meeting=randomUUID(), path="/meetings/"+meeting;
  const call=(method,route,body)=>request(method,route,{token,body});
  expectSuccess(await call("PUT",path,meetingChange("Private synthetic capture")));
  const audio={consent:true,provider:"hall-e",size:4,sha256:archiveHash("tone"),mimeType:"audio/mp4"};
  const text="Local sample", sha256=archiveHash(text);
  const begin = async id => {
    const upload=path+"/imports/"+id+"/uploads/"+sha256;
    expectSuccess(await call("PUT",upload,{consent:true,sha256,bytes:text.length,parts:1}));
    expectSuccess(await call("PUT",upload+"/parts/0",{type:"text",data:text}));
    return upload;
  };
  const rid=randomUUID(), recording=path+"/recordings/"+rid, first=await begin(rid);
  expectSuccess(await call("POST",first+"/commit",{}));
  assert.equal((await call("PUT",recording,audio)).status,404);
  assert.equal((await call("DELETE",recording)).status,404);
  assert.equal(expectSuccess(await call("GET",recording+"/transcript")),text);
  const secondId=randomUUID(), second=await begin(secondId);
  expectSuccess(await call("PUT",path+"/recordings/"+secondId,audio));
  assert.equal((await call("POST",second+"/commit",{})).status,409);
  expectSuccess(await call("DELETE",second));
  const rows=expectSuccess(await call("GET","/meetings?transcripts=lazy")).meetings[0].recordings;
  assert.deepEqual(rows.map(r=>r.id).sort(),[rid,secondId].sort());
});

test("an owner's own expired drafts never outlive their slot while another owner waits for the global sweep", async t => {
  const {env,request,login}=accountFlow(t);
  const mine=await login(verifiedEmail), theirs=await login("vecina@example.test");
  const base={consent:true,title:"Synthetic",startAt,endAt};
  const draft=(session,text)=>{
    const sha256=archiveHash(text), id=randomUUID();
    const url="/transcript-archive/"+id+"/uploads/"+archiveHash([sha256,"","",""].join(":"));
    return {id,url,begin:()=>request("PUT",url,{token:session.token,
      body:{...base,sha256,bytes:Buffer.byteLength(text),parts:1}})};
  };
  const open=async (session,label,count)=>{
    const drafts=[];
    for (let n=0;n<count;n++) {
      const entry=draft(session,label+n);
      assert.deepEqual(expectSuccess(await entry.begin()),{nextPart:0});
      drafts.push(entry);
    }
    return drafts;
  };
  const expire=(session,at)=>env.ACCOUNT_DB.prepare(
    "UPDATE account_archive_uploads SET expires_at=? WHERE user_id=?").bind(at,session.userId).run();
  const ours=await open(mine,"mine",4), others=await open(theirs,"theirs",4);
  // The neighbour's drafts are the four oldest, so the global sweep spends its whole budget on them.
  await expire(theirs,1);
  await expire(mine,2);
  assert.deepEqual(expectSuccess(await ours[0].begin()),{nextPart:0});
  assert.deepEqual(expectSuccess(await draft(mine,"fresh").begin()),{nextPart:0});
  assert.deepEqual(expectSuccess(await others[0].begin()),{nextPart:0});
  // Live drafts still cost a slot: the fifth is refused while the first four are unexpired.
  const live=await open(mine,"live",2);
  assert.equal((await draft(mine,"excess").begin()).status,507);
  expectSuccess(await request("DELETE",live[0].url,{token:mine.token}));
  assert.deepEqual(expectSuccess(await draft(mine,"replacement").begin()),{nextPart:0});
});
