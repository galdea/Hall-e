// Usage: ACCOUNT_WORKER_TOOLS=/absolute/path/to/node_modules node scripts/account-workerd-smoke.mjs
// Miniflare creates only disposable local D1/R2 instances. All Worker egress is intercepted.
import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, randomUUID, sign } from "node:crypto";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { coordinatorRoot as root, startAccountRuntime } from "../test-support/local-runtime.mjs";
const codes = new Map();
const oauthCodes = new Map();
const runtimeOrigin = "https://fixture.test";
const audience = "fixture-app.apps.googleusercontent.com";
const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const kid = randomUUID();
const publicJwk = { ...publicKey.export({ format: "jwk" }), kid, alg: "RS256", use: "sig" };
const redirect = () => new Response(null, {status: 307, headers:{location:"https://unexpected.invalid/blocked"}});
let redirectJwks = false;
function idToken(nonce) {
  const encode = data => Buffer.from(JSON.stringify(data)).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  const payload = { iss:"https://accounts.google.com", aud:audience, azp:audience, iat:now, exp:now+300, nonce,
    sub:"fixture-google-subject", email:"fixture@example.test", email_verified:true };
  const signed = `${encode({alg:"RS256", kid})}.${encode(payload)}`;
  return `${signed}.${sign("sha256", Buffer.from(signed), privateKey).toString("base64url")}`;
}
const networkAttempts = [];
const transcript = "Synthetic local runtime transcript.";
// Above the 512 KiB row limit: published from R2 through the transcript endpoint.
const largeTranscript = "Transcripción sintética extensa. ".repeat(20 * 1024);
let deepgramTranscript = transcript;
// This mono AAC fixture is a 0.20-second synthesized 440 Hz tone. An MP4
// 'free' box preserves the playable recording while exercising a second part.
const tone = await readFile(resolve(root, "test-support/phone-tone.mp4"));
const audio = Buffer.alloc(8 * 1024 * 1024 + 64);
tone.copy(audio);
audio.writeUInt32BE(audio.length - tone.length, tone.length);
audio.write("free", tone.length + 4, "ascii");
let regionalReference;
let regionalSubmissions = 0;
const options = {
  bindings: {
    ACCOUNT_AUTH_SECRET: "synthetic-local-runtime-secret-never-for-deployment",
    ACCOUNT_RESEND_KEY: "synthetic-resend-key", ACCOUNT_MAIL_FROM: "Imba-Context QA <qa@example.test>",
    ACCOUNT_GOOGLE_CLIENT_ID: audience, ACCOUNT_GOOGLE_CLIENT_SECRET: "synthetic-google-secret", ACCOUNT_PUBLIC_ORIGIN: runtimeOrigin,
    ACCOUNT_ENABLE_TRANSCRIPTION: "yes", ACCOUNT_DEEPGRAM_KEY: "synthetic-local-runtime-key",
    ACCOUNT_SPEECHMATICS_REGION: "eu1", ACCOUNT_SPEECHMATICS_KEY: "synthetic-region-key",
    ACCOUNT_SPEECHMATICS_TRAINING_OPT_OUT: "confirmed", ACCOUNT_DELETION_ENABLED: "yes",
    ACCOUNT_RELAXED_LIMITS: "yes",
  },
  async outboundService(request) {
    const url = new URL(request.url);
    networkAttempts.push(url.hostname);
    if (url.href === "https://api.resend.com/emails") {
      assert.equal(request.method, "POST");
      assert.equal(request.headers.get("authorization"), "Bearer synthetic-resend-key");
      const message = await request.json();
      assert.equal(message.from, "Imba-Context QA <qa@example.test>");
      assert.equal(message.to.length, 1);
      const [email] = message.to;
      assert.ok(email.endsWith("@example.test"));
      if (email === "redirect@example.test") return redirect();
      const code = message.text.match(/\b\d{8}\b/)[0];
      codes.set(email, code);
      return Response.json({id:randomUUID()});
    }
    if (url.href === "https://oauth2.googleapis.com/token") {
      assert.equal(request.method, "POST");
      const form = new URLSearchParams(await request.text());
      const grant = oauthCodes.get(form.get("code"));
      assert.ok(grant);
      oauthCodes.delete(form.get("code"));
      assert.equal(form.get("grant_type"), "authorization_code");
      assert.equal(form.get("client_id"), audience);
      assert.equal(form.get("client_secret"), "synthetic-google-secret");
      assert.equal(form.get("redirect_uri"), runtimeOrigin + "/account/v1/auth/browser/callback");
      assert.equal(createHash("sha256").update(form.get("code_verifier")).digest("base64url"), grant.challenge);
      if (grant.redirectToken) return redirect();
      return Response.json({id_token:idToken(grant.nonce)});
    }
    if (url.href === "https://www.googleapis.com/oauth2/v3/certs") {
      assert.equal(request.method, "GET");
      if (redirectJwks) return redirect();
      return Response.json({keys:[publicJwk]}, {headers:{"cache-control":"max-age=600"}});
    }
    if (url.origin === "https://eu1.asr.api.speechmatics.com") {
      assert.equal(request.headers.get("authorization"), "Bearer synthetic-region-key");
      if (request.method === "POST") {
        regionalSubmissions++;
        const form = await request.formData();
        assert.deepEqual(Buffer.from(await form.get("data_file").arrayBuffer()), tone);
        const config = JSON.parse(form.get("config"));
        assert.equal(config.transcription_config.language, "multi");
        regionalReference = config.tracking.reference;
        return Response.json({id:"runtime_eu"}, {status:201});
      }
      if (url.pathname.endsWith("/transcript")) return Response.json({results:[
        {type:"word",start_time:0,end_time:0.2,alternatives:[{content:"Sintético",speaker:"S1"}]},
      ]});
      return Response.json({job:{id:"runtime_eu",status:"done",tracking:{reference:regionalReference}}});
    }
    assert.equal(url.origin, "https://api.deepgram.com");
    assert.equal(request.method, "POST");
    assert.deepEqual(Buffer.from(await request.arrayBuffer()), audio);
    return Response.json({
      metadata: { request_id: "synthetic-local-id" },
      results: { channels: [{ alternatives: [{ transcript: deepgramTranscript, words: [] }] }] },
    });
  },
};
const { runtime, db } = await startAccountRuntime(options);

try {
  const worker = await runtime.getWorker();
  async function call(method, route, token, payload, expected) {
    const bytes = payload instanceof Uint8Array;
    const headers = {};
    if (token) headers.authorization = "Bearer " + token;
    if (payload !== undefined) headers["content-type"] = bytes ? "application/octet-stream" : "application/json";
    const result = await runtime.dispatchFetch(runtimeOrigin + "/account/v1" + route, {
      method, headers, body: bytes ? payload : JSON.stringify(payload),
    });
    const body = await result.text();
    if (expected) assert.ok(expected.includes(result.status), method + " " + route + " " + result.status + " " + body);
    else assert.ok(result.ok, method + " " + route + " " + result.status + " " + body);
    return body && JSON.parse(body);
  }
  async function login(email) {
    const {challengeId} = await call("POST", "/auth/email/start", null, {email});
    return call("POST", "/auth/email/verify", null, {challengeId, code:codes.get(email)});
  }
  async function finishGoogle(bearer, expected, {redirectToken = false} = {}) {
    const {url, pollToken} = await call("POST", "/auth/browser/start", bearer, {link:Boolean(bearer)});
    const authorize = new URL(url);
    assert.equal(authorize.origin, "https://accounts.google.com");
    assert.equal(authorize.searchParams.get("scope"), "openid email");
    const callback = new URL(authorize.searchParams.get("redirect_uri"));
    assert.equal(callback.origin, runtimeOrigin);
    const code = randomUUID();
    oauthCodes.set(code,{nonce:authorize.searchParams.get("nonce"), challenge:authorize.searchParams.get("code_challenge"), redirectToken});
    callback.search = new URLSearchParams({code,state:authorize.searchParams.get("state")});
    const returned = await runtime.dispatchFetch(callback.href);
    assert.equal(returned.status,200);
    assert.equal(returned.headers.get("cache-control"),"no-store");
    const confirmationCode = (await returned.text()).match(/\b\d{8}\b/)[0];
    const pending = await call("POST", "/auth/browser/finish", bearer, {pollToken}, [202]);
    assert.deepEqual(pending,{status:"confirmation_required"});
    const payload = {pollToken,confirmationCode};
    const result = await call("POST", "/auth/browser/finish", bearer, payload, [expected]);
    await call("POST", "/auth/browser/finish", bearer, payload, [410]);
    return result;
  }
  let desktop = await login("fixture@example.test");
  const mobile = await login("fixture@example.test");
  const stranger = await login("other@example.test");
  assert.equal(desktop.userId, mobile.userId);
  assert.notEqual(desktop.token, mobile.token);
  assert.equal((await call("POST", "/auth/email/start", null, {email:"redirect@example.test"}, [503])).error, "mail_unavailable");
  assert.equal((await finishGoogle(null,401,{redirectToken:true})).error,"google_exchange_failed");
  redirectJwks = true;
  assert.equal((await finishGoogle(null,503)).error,"google_unavailable");
  redirectJwks = false;
  assert.equal((await finishGoogle(null,409)).error,"link_required");
  const previous = desktop;
  desktop = await finishGoogle(previous.token,200);
  assert.equal(desktop.userId,previous.userId);
  await call("GET", "/auth/session", previous.token, undefined, [401]);
  assert.equal((await finishGoogle(null,200)).userId, desktop.userId);
  const meeting = "/meetings/" + randomUUID();
  const recording = meeting + "/recordings/" + randomUUID();
  const project = {id: randomUUID(), name: "Synthetic field survey"};
  const proposalFromDesktop = {
    title:"Synthetic runtime meeting", startAt:"2026-11-20T15:00:00Z", endAt:"2026-11-20T16:00:00Z",
    baseRevision:0, mutationId:randomUUID(),
  };
  await call("PUT", meeting, desktop.token, proposalFromDesktop);
  await call("PUT", meeting, mobile.token, {...proposalFromDesktop,baseRevision:1,mutationId:randomUUID(),project});
  const desktopSnapshot = await call("GET","/meetings",desktop.token);
  assert.deepEqual(desktopSnapshot.meetings[0].project,project);
  assert.deepEqual(desktopSnapshot.meetings[0].recordings,[]);
  const editedOnLegacyClient = await call("PUT", meeting, desktop.token, {
    ...proposalFromDesktop,baseRevision:2,mutationId:randomUUID(),title:"Synthetic updated title",
  });
  assert.deepEqual(editedOnLegacyClient.meeting.project,project);
  assert.deepEqual((await call("GET","/meetings",stranger.token)).meetings,[]);
  const proposal = {size:audio.length, sha256:createHash("sha256").update(audio).digest("hex"), mimeType:"audio/mp4", consent:true, provider:"deepgram"};
  const {partSize} = await call("PUT", recording, mobile.token, proposal);
  assert.ok(partSize < audio.length && audio.length <= 2 * partSize);
  const first = audio.subarray(0, partSize);
  await call("PUT", recording + "/parts/0", mobile.token, first);
  await call("POST", recording + "/complete", mobile.token, {}, [409]);
  await call("PUT", recording + "/parts/0", mobile.token, first);
  await call("PUT", recording + "/parts/1", mobile.token, audio.subarray(partSize));
  await call("POST", recording + "/complete", mobile.token, {});
  await call("POST", recording + "/complete", mobile.token, {});
  await worker.scheduled({cron:"* * * * *"});
  await worker.scheduled({cron:"* * * * *"});
  const state = await db.prepare("SELECT status, detail FROM account_recordings").first();
  const outboundCount = host => networkAttempts.filter(name => name === host).length;
  assert.equal(outboundCount("api.deepgram.com"),1, JSON.stringify(state));
  assert.equal(outboundCount("api.resend.com"),4);
  assert.equal(outboundCount("oauth2.googleapis.com"),5);
  assert.equal(outboundCount("www.googleapis.com"),2);
  assert.equal(outboundCount("unexpected.invalid"),0);
  assert.equal(networkAttempts.length,12);
  for (const {token} of [desktop,mobile]) {
    const {meetings} = await call("GET", "/meetings", token);
    const [result] = meetings[0].recordings;
    assert.equal(result.status, "completed");
    assert.ok(JSON.stringify(result.transcript).includes(transcript));
  }
  assert.deepEqual((await call("GET", "/meetings", stranger.token)).meetings, []);
  await call("GET", recording, stranger.token, undefined, [403,404]);
  const regional = meeting + "/recordings/" + randomUUID();
  await call("PUT", regional, mobile.token, {...proposal, provider:"speechmatics", region:"eu1",
    size:tone.length, sha256:createHash("sha256").update(tone).digest("hex")});
  await call("PUT", regional + "/parts/0", mobile.token, tone);
  await call("POST", regional + "/complete", mobile.token, {});
  await worker.scheduled({cron:"* * * * *"});
  const pending = await call("GET", regional, desktop.token);
  assert.equal(pending.status,"processing");
  // Advance this synthetic job's eligibility without waiting for a real minute.
  await db.prepare("UPDATE account_recordings SET next_at=0 WHERE id=?").bind(pending.id).run();
  await worker.scheduled({cron:"* * * * *"});
  assert.equal(regionalSubmissions,1);
  assert.match((await call("GET", regional, desktop.token)).transcript,/S1.*Sintético/);
  assert.deepEqual((await call("GET", "/auth/session", desktop.token)).features,
    {accountDeletion:true, lazyTranscripts:true, transcriptArchive:true, transcriptArchiveChunks:true,
      transcriptImportChunks:true, projectSync:true, recordingDelete:true, scheduleProtection:true,
      audioStorage:true, audioDelivery:true, recordingRequeue:true, shareLinks:false, mcp:false,
      meetingPhotos:true, directCloudTranscription:false, sharedProjects:false});
  // The project registry over the real runtime. The meeting write above already registered `project`.
  assert.deepEqual((await call("GET", "/projects", desktop.token)).projects,
    [{...project, revision:1, deleted:false, archived:false}]);
  // A second device minting its own id for the same name is answered with the record it must adopt.
  const adopted = await call("PUT", "/projects/" + randomUUID(), mobile.token,
    {baseRevision:0, name:"  synthetic   FIELD survey "}, [409]);
  assert.deepEqual([adopted.error, adopted.project.id, adopted.project.name], ["name_taken", project.id, project.name]);
  // A project a meeting still uses is archived, not deleted.
  assert.deepEqual(await call("PUT", "/projects/" + project.id, mobile.token, {baseRevision:1, deleted:true}, [409]),
    {error:"project_in_use", meetings:1});
  await call("PUT", "/projects/" + project.id, mobile.token, {baseRevision:1, archived:true});
  assert.deepEqual((await call("GET", "/projects", desktop.token)).projects,
    [{...project, revision:2, deleted:false, archived:true}]);
  // The list is gated by the same account version as the agenda, and both devices read one version.
  const projectsVersion = (await call("GET", "/projects", desktop.token)).version;
  assert.deepEqual(await call("GET", "/projects?since=" + projectsVersion, mobile.token),
    {unchanged:true, version:projectsVersion});
  // An empty project is kept, is deletable, and its tombstone releases the name for the next create.
  const emptyProject = randomUUID();
  await call("PUT", "/projects/" + emptyProject, desktop.token, {baseRevision:0, name:"Synthetic empty label"});
  await call("PUT", "/projects/" + emptyProject, desktop.token, {baseRevision:1, deleted:true});
  assert.deepEqual((await call("GET", "/projects", mobile.token)).projects.find(row => row.id === emptyProject),
    {id:emptyProject, name:null, revision:2, deleted:true, archived:false});
  await call("PUT", "/projects/" + randomUUID(), mobile.token, {baseRevision:0, name:"synthetic empty label"});
  assert.notEqual((await call("GET", "/projects", desktop.token)).version, projectsVersion);
  assert.deepEqual((await call("GET", "/projects", stranger.token)).projects, []);
  await call("PUT", "/projects/" + project.id, stranger.token, {baseRevision:2, name:"Otra obra"}, [404]);
  const recordingId = recording.split("/").at(-1);
  const lazy = await call("GET", "/meetings?transcripts=lazy", mobile.token);
  const listed = lazy.meetings[0].recordings.find(item => item.id === recordingId);
  assert.deepEqual([listed.transcript, listed.transcriptAvailable, listed.transcriptBytes], [null, true, Buffer.byteLength(transcript)]);
  const text = await runtime.dispatchFetch(runtimeOrigin + "/account/v1" + recording + "/transcript", {
    headers: {authorization: "Bearer " + desktop.token},
  });
  assert.equal(text.status, 200);
  assert.equal(text.headers.get("content-type"), "text/plain; charset=utf-8");
  assert.equal(await text.text(), transcript);
  await call("GET", recording + "/transcript", stranger.token, undefined, [404]);
  deepgramTranscript = largeTranscript;
  const large = meeting + "/recordings/" + randomUUID();
  await call("PUT", large, mobile.token, proposal);
  await call("PUT", large + "/parts/0", mobile.token, audio.subarray(0, partSize));
  await call("PUT", large + "/parts/1", mobile.token, audio.subarray(partSize));
  await call("POST", large + "/complete", mobile.token, {});
  await worker.scheduled({cron:"* * * * *"});
  const stored = await call("GET", large, desktop.token);
  assert.deepEqual([stored.status, stored.transcript, stored.transcriptStoredSeparately], ["completed", null, true]);
  const largeText = await runtime.dispatchFetch(runtimeOrigin + "/account/v1" + large + "/transcript", {
    headers: {authorization: "Bearer " + desktop.token},
  });
  assert.equal(await largeText.text(), largeTranscript);
  assert.equal((await (await runtime.getR2Bucket("ACCOUNT_AUDIO")).list()).objects.length, 6);
  // ADR 0009 sections 4 and 7 over the real runtime: the Mac confirms it holds this transcript, and
  // seven days later the cron removes the cloud audio and nothing else. The delivery is back-dated
  // in D1 rather than waited for; no test-only clock exists in the Worker.
  const delivered = await call("POST", large + "/delivered", desktop.token, {});
  assert.equal(typeof delivered.deliveredAt, "number");
  assert.equal(delivered.audioDeletedAt, null);
  assert.deepEqual(await call("POST", large + "/delivered", desktop.token, {}), delivered);
  await call("POST", large + "/delivered", stranger.token, {}, [404]);
  await db.prepare("UPDATE account_recording_delivery SET delivered_at=? WHERE delivered_at IS NOT NULL")
    .bind(Date.now() - 8 * 24 * 60 * 60 * 1000).run();
  await worker.scheduled({cron:"* * * * *"});
  const kept = await call("GET", large, mobile.token);
  assert.equal(kept.status, "completed");
  assert.equal(typeof kept.audioDeletedAt, "number");
  assert.equal(kept.audioSha256, proposal.sha256);
  // Two audio parts of that recording are gone; its stored transcript and the other recordings stay.
  assert.equal((await (await runtime.getR2Bucket("ACCOUNT_AUDIO")).list()).objects.length, 4);
  const afterRetention = await runtime.dispatchFetch(runtimeOrigin + "/account/v1" + large + "/transcript", {
    headers: {authorization: "Bearer " + desktop.token},
  });
  assert.equal(await afterRetention.text(), largeTranscript);
  const slot = {title:"Reunión sintética",startAt:"2026-11-21T10:00:00Z",endAt:"2026-11-21T11:00:00Z"};
  const bookings = [randomUUID(),randomUUID()].map(id => `/meetings/${id}/google-booking`);
  const refs = bookings.map(() => ({googleAccount:"fixture@example.test",googleCalendarId:"qa@calendar.example.test",
    googleEventId:randomUUID().replaceAll("-",""),googleMarker:randomUUID()}));
  const reservations = await Promise.all([desktop,mobile].map(({token},i) =>
    call("PUT",bookings[i],token,{action:"reserve",...slot,...refs[i]},[200,409])));
  const winner = reservations.findIndex(result => result.state === "reserved");
  assert.notEqual(winner,-1);
  assert.deepEqual(reservations[1-winner],{error:"schedule_conflict"});
  const conflicted = await call("PUT","/meetings/"+randomUUID(),desktop.token,
    {mutationId:randomUUID(),baseRevision:0,...slot},[409]);
  assert.deepEqual(conflicted,{error:"schedule_conflict"});
  const meetingUrl = "https://meet.example.test/mock";
  await call("PUT",bookings[winner],mobile.token,{action:"commit",meetingUrl});
  const published = (await call("GET","/meetings",desktop.token)).meetings.filter(m => m.meetingUrl === meetingUrl);
  assert.equal(published.length,1);
  assert.equal(published[0].kind,"meeting");
  assert.equal(published[0].googleBooking.eventId,refs[winner].googleEventId);
  await call("PUT",bookings[winner],desktop.token,{action:"observe",...refs[winner],status:"cancelled",updatedAt:"2026-11-22T10:00:00Z"});
  assert.deepEqual(await call("PUT",bookings[1-winner],mobile.token,{action:"reserve",...slot,...refs[1-winner]}),{state:"reserved"});
  assert.deepEqual((await call("GET","/meetings",stranger.token)).meetings,[]);
  const archived = randomUUID();
  const nativeText = "🟡 Mac → teléfono\n".repeat(33000);
  const portable = JSON.stringify({version:1,localeUsed:"es-CL",segments:[
    {start:1.125,duration:3,text:nativeText,track:"mixed",speaker:1}],
    words:Array.from({length:34000},()=>({word:"sintético",start:1.125,end:4.125,speaker:1,confidence:0.8}))});
  const archiveBody = {consent:true,...slot,transcript:nativeText,structuredTranscript:portable};
  const archivePath = "/transcript-archive/"+archived;
  const saved = await call("PUT",archivePath,desktop.token,archiveBody);
  const digest = value => createHash("sha256").update(value).digest("hex");
  assert.deepEqual(saved,{meetingId:archived,recordingId:archived,sha256:digest(nativeText),structuredSHA256:digest(portable)});
  assert.deepEqual(await call("PUT",archivePath,desktop.token,archiveBody),saved);
  for (const [suffix,expected] of [["transcript",nativeText],["transcript-structure",portable]]) {
    const path = runtimeOrigin + "/account/v1/meetings/" + archived + "/recordings/" + archived + "/" + suffix;
    const ownerRead = await runtime.dispatchFetch(path,{headers:{authorization:"Bearer "+mobile.token}});
    assert.equal(ownerRead.status,200);
    assert.equal(digest(await ownerRead.text()),digest(expected));
    assert.equal((await runtime.dispatchFetch(path,{headers:{authorization:"Bearer "+stranger.token}})).status,404);
  }
  const updatedBody = {...archiveBody,previous:{sha256:saved.sha256,structuredSHA256:saved.structuredSHA256},transcript:"Edited on Mac"};
  const corrected = await call("PUT",archivePath,desktop.token,updatedBody);
  assert.equal(corrected.sha256,digest(updatedBody.transcript));
  assert.deepEqual(await call("PUT",archivePath,desktop.token,updatedBody),corrected);
  const fresh = (await call("GET","/meetings?transcripts=lazy",mobile.token)).meetings.find(m => m.id === archived);
  assert.equal(fresh.recordings[0].sha256,corrected.sha256);
  assert.equal((await call("PUT",archivePath,desktop.token,archiveBody,[409])).error,"archive_conflict");
  // Stage a second, representative word-timed copy. Each request performs bounded work and
  // workerd's actual D1 binding certifies that a lost reply can be retried independently.
  const stageId = randomUUID(), stagedText = "🟡".repeat(35000);
  const prefixPart = '{"localeUsed":"es","segments":[';
  const sentence = JSON.stringify({text:"Sintético",start:1.3,duration:1,track:"mixed"});
  const wordsStart = '],"version":1,"words":[';
  const word = JSON.stringify({word:"prueba",start:1.3,end:2.3,speaker:1,confidence:0.9});
  const stagedParts = [["text",stagedText.slice(0,32000)],["text",stagedText.slice(32000,64000)],
    ["text",stagedText.slice(64000)],["head",prefixPart],["segments",sentence],["words-start",wordsStart],
    ...Array.from({length:45},(_,i)=>["words",(i?",":"")+Array(Math.floor(65536/(Buffer.byteLength(word)+1))).fill(word).join(",")]),["end","]}"]];
  const stageStructure = stagedParts.filter(([t])=>t!=="text").map(([,d])=>d).join("");
  const stageContent = {sha256:digest(stagedText),structuredSHA256:digest(stageStructure)};
  const uploadKey = digest([stageContent.sha256,stageContent.structuredSHA256,"",""].join(":"));
  const upload = "/transcript-archive/"+stageId+"/uploads/"+uploadKey;
  const begin = {...slot,...stageContent,consent:true,bytes:Buffer.byteLength(stagedText),
    structuredBytes:Buffer.byteLength(stageStructure),parts:stagedParts.length};
  assert.deepEqual(await call("PUT",upload,desktop.token,begin),{nextPart:0});
  for (const [i,[type,data]] of stagedParts.entries()) {
    const route = upload+"/parts/"+i;
    assert.deepEqual(await call("PUT",route,desktop.token,{type,data}),{nextPart:i+1});
    if (i===3) assert.deepEqual(await call("PUT",upload,desktop.token,begin),{nextPart:i+1});
  }
  const committed = {meetingId:stageId,recordingId:stageId,...stageContent};
  assert.deepEqual(await call("POST",upload+"/commit",desktop.token,{}),committed);
  assert.deepEqual(await call("POST",upload+"/commit",desktop.token,{}),committed);
  for (const [suffix,expected] of [["transcript",stageContent.sha256],["transcript-structure",stageContent.structuredSHA256]]) {
    const path = runtimeOrigin+"/account/v1/meetings/"+stageId+"/recordings/"+stageId+"/"+suffix;
    const res = await runtime.dispatchFetch(path,{headers:{authorization:"Bearer "+mobile.token}});
    assert.equal(res.status,200);
    assert.equal(digest(await res.text()),expected);
  }
  await call("POST", "/account/delete", mobile.token, {confirmation:"delete"}, [400]);
  assert.deepEqual(await call("POST", "/account/delete", mobile.token, {confirmation:"DELETE"}, [202]), {status:"deleting"});
  for (const {token} of [desktop, mobile]) await call("GET", "/auth/session", token, undefined, [401]);
  assert.equal((await call("GET", "/auth/session", stranger.token)).userId, stranger.userId);
  // The cron drains whatever the immediate disposal has not finished.
  await worker.scheduled({cron:"* * * * *"});
  for (const table of ["account_users", "account_emails", "account_identities", "account_sessions", "account_meetings",
    "account_meeting_mutations", "account_projects", "account_project_state", "account_meeting_projects", "account_recordings",
    "account_transcript_archives", "account_transcript_archive_chunks", "account_transcript_imports", "account_calendar_versions", "account_meeting_details", "account_google_bookings","account_google_event_refs"]) {
    assert.equal(await db.prepare(`SELECT COUNT(*) AS n FROM ${table} WHERE user_id=?`).bind(desktop.userId).first("n"), 0, table);
  }
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recording_parts").first("n"), 0);
  // Keyed by blob_id rather than user_id, so account deletion has to remove it explicitly.
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_recording_delivery").first("n"), 0);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM account_disposals").first("n"), 0);
  assert.equal((await (await runtime.getR2Bucket("ACCOUNT_AUDIO")).list()).objects.length, 0);
  console.log("PASS local workerd + D1 + R2: email, Google PKCE/JWKS/browser proof, linking, revoked session, tenant isolation, AAC upload replay, Deepgram and regional Speechmatics doubles, lazy transcripts, portable Mac archives, the project registry, delivery with 7-day cloud-audio retention and account deletion.");
} finally {
  await runtime.dispose();
}
