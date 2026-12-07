import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import test from "node:test";

import accountWorker from "../src/account-worker.mjs";
import { processPending } from "../src/account-recording.mjs";
import { memoryRecordingBucket, openAccountDatabase } from "../test-support/account.mjs";

const origin = "https://halle.test";
const prefix = origin + "/account/v1";
const verifiedEmail = "alex@example.test";
const startAt = "2026-11-20T14:00:00.000Z";
const endAt = "2026-11-20T15:00:00.000Z";
// About 760 KiB of UTF-8: above the 512 KiB row limit, so the transcript lives in R2.
const largeWords = "Línea sintética de prueba. ".repeat(28 * 1024);
const sha = value => createHash("sha256").update(value).digest("hex");

function shareFixture(t) {
  const codes = new Map();
  const env = {
    ACCOUNT_DB: openAccountDatabase(),
    ACCOUNT_AUDIO: memoryRecordingBucket(),
    ACCOUNT_ENABLE_TRANSCRIPTION: "yes",
    ACCOUNT_DEEPGRAM_KEY: "fixture-provider-key",
    ACCOUNT_AUTH_SECRET: "synthetic-fixture-secret-never-used-externally",
    ACCOUNT_RELAXED_LIMITS: "yes",
    ACCOUNT_PUBLIC_ORIGIN: origin,
    ACCOUNT_SHARE_LINKS: "on",
    ACCOUNT_DELETION_ENABLED: "yes",
    ACCOUNT_MAILER: {
      async fetch(_url, options) {
        const { email, code } = JSON.parse(options.body);
        codes.set(email, code);
        return new Response(null, { status: 204 });
      },
    },
  };
  t.after(() => env.ACCOUNT_DB.close());

  async function request(method, route, { token, body, address } = {}) {
    const headers = new Headers();
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (address) headers.set("CF-Connecting-IP", address);
    if (body !== undefined) {
      const binary = body instanceof Uint8Array;
      headers.set("content-type", binary ? "application/octet-stream" : "application/json");
      if (!binary) body = JSON.stringify(body);
    }
    const response = await accountWorker.fetch(new Request(prefix + route, { method, headers, body }), env);
    return unwrap(response);
  }

  async function open(path, { address = "203.0.113.7", method = "GET" } = {}) {
    const headers = new Headers({ "CF-Connecting-IP": address });
    return unwrap(await accountWorker.fetch(new Request(origin + path, { method, headers }), env));
  }

  async function unwrap(response) {
    const content = await response.text();
    const type = response.headers.get("content-type") ?? "";
    const parsed = content && type.startsWith("application/json") ? JSON.parse(content) : content || null;
    return { status: response.status, body: parsed, type, headers: response.headers };
  }

  async function login(email = verifiedEmail) {
    const started = await request("POST", "/auth/email/start", { body: { email } });
    const verified = await request("POST", "/auth/email/verify",
      { body: { challengeId: started.body.challengeId, code: codes.get(email) } });
    return ok(verified);
  }

  return { env, request, open, login };
}

function ok(response) {
  assert.ok(response.status >= 200 && response.status < 300, JSON.stringify(response.body));
  return response.body;
}

const meetingChange = (title, baseRevision = 0, extras = {}) =>
  ({ title, startAt, endAt, baseRevision, mutationId: randomUUID(), ...extras });

// A Mac recording whose provider transcript lands inline in D1, or in R2 once it is large enough.
async function uploadRecording(env, request, token, meeting, words) {
  const id = randomUUID();
  const path = `${meeting}/recordings/${id}`;
  const bytes = new TextEncoder().encode(`synthetic audio ${id}`);
  ok(await request("PUT", path, { token, body: {
    size: bytes.length, sha256: sha(Buffer.from(bytes)), consent: true, mimeType: "audio/mp4", provider: "deepgram",
  } }));
  ok(await request("PUT", `${path}/parts/0`, { token, body: bytes }));
  ok(await request("POST", `${path}/complete`, { token, body: {} }));
  await processPending(env, { fetch: async (_url, options) => {
    await new Response(options.body).arrayBuffer();
    return Response.json({ results: { channels: [{ alternatives: [{ transcript: words, words: [] }] }] } });
  } });
  return id;
}

test("a share link reads every source a recording id can come from, and only for its owner", async t => {
  const { env, request, open, login } = shareFixture(t);
  const mac = await login();
  const stranger = await login("jamie@example.test");
  const meetingId = randomUUID(), meeting = `/meetings/${meetingId}`;
  ok(await request("PUT", meeting, { token: mac.token, body: meetingChange("Reunión sintética") }));

  const short = "Texto breve sintético.";
  const inlineId = await uploadRecording(env, request, mac.token, meeting, short);
  const storedId = await uploadRecording(env, request, mac.token, meeting, largeWords);

  // A small phone import, kept inline in D1.
  const importId = randomUUID(), imported = "Copia local sintética del teléfono.";
  ok(await request("PUT", `${meeting}/imports/${importId}`, { token: mac.token, body: { transcript: imported, consent: true } }));

  // The same import by parts, which commits an account_import_documents row and D1 chunks.
  const chunkedId = randomUUID(), chunked = "Importación sintética por partes.";
  const upload = `${meeting}/imports/${chunkedId}/uploads/${sha(chunked)}`;
  ok(await request("PUT", upload, { token: mac.token, body: { consent: true, sha256: sha(chunked), bytes: new TextEncoder().encode(chunked).length, parts: 1 } }));
  ok(await request("PUT", `${upload}/parts/0`, { token: mac.token, body: { type: "text", data: chunked } }));
  ok(await request("POST", `${upload}/commit`, { token: mac.token, body: {} }));

  // A Mac transcript archive is its own meeting, with the recording id equal to the meeting id.
  const archiveId = randomUUID(), archived = "Archivo nativo sintético del Mac.";
  ok(await request("PUT", `/transcript-archive/${archiveId}`,
    { token: mac.token, body: { consent: true, title: "Archivo", startAt, endAt, transcript: archived } }));

  const sources = [
    [meeting, inlineId, short, "Reunión sintética"],
    [meeting, storedId, largeWords, "Reunión sintética"],
    [meeting, importId, imported, "Reunión sintética"],
    [meeting, chunkedId, chunked, "Reunión sintética"],
    [`/meetings/${archiveId}`, archiveId, archived, "Archivo"],
  ];
  for (const [route, recordingId, text, title] of sources) {
    const path = `${route}/recordings/${recordingId}/shares`;
    assert.equal((await request("POST", path, { token: stranger.token, body: {} })).status, 404);
    const share = ok(await request("POST", path, { token: mac.token, body: { timeZone: "America/Santiago" } }));
    assert.match(share.url, new RegExp(`^${origin}/s/[\\w-]{43}$`));
    assert.equal(share.timeZone, "America/Santiago");
    assert.ok(share.expiresAt > Date.now());
    const token = share.url.slice(`${origin}/s/`.length);

    const markdown = await open(`/s/${token}.md`);
    assert.equal(markdown.status, 200);
    assert.equal(markdown.type, "text/markdown; charset=utf-8");
    assert.equal(markdown.body, `# ${title}\n\n**Fecha:** 20 de noviembre de 2026 a las 11:00\n\n## Transcripción\n\n${text.trim()}\n`);
    assert.match(markdown.headers.get("content-disposition") ?? "", /^attachment; filename="2026-11-20 /);
    assert.match(markdown.headers.get("cache-control") ?? "", /^private, no-store$/);

    const page = await open(`/s/${token}`);
    assert.equal(page.status, 200);
    assert.equal(page.type, "text/html; charset=utf-8");
    assert.ok(page.body.includes(`<pre id="transcripcion">`));
    assert.equal(page.headers.get("x-robots-tag"), "noindex, nofollow");

    const headPage = await open(`/s/${token}`, { method: "HEAD" });
    assert.equal(headPage.status, 200);
    assert.equal(headPage.type, "text/html; charset=utf-8");
    assert.equal(headPage.body, null);

    const headMd = await open(`/s/${token}.md`, { method: "HEAD" });
    assert.equal(headMd.status, 200);
    assert.equal(headMd.type, "text/markdown; charset=utf-8");
    assert.equal(headMd.body, null);
    assert.match(headMd.headers.get("content-disposition") ?? "", /^attachment; filename="2026-11-20 /);

    // The owner sees the link in the list; a stranger holding the same ids sees nothing of it.
    assert.deepEqual(ok(await request("GET", path, { token: mac.token })).shares.map(s => s.shareId), [share.shareId]);
    // Listing is owner-scoped by the query itself, so a stranger is told nothing: not that the
    // meeting exists, not that a link does. They see their own (empty) set of links.
    assert.deepEqual(ok(await request("GET", path, { token: stranger.token })), { shares: [] });
    assert.equal((await request("DELETE", `${path}/${share.shareId}`, { token: stranger.token })).status, 404);
    assert.equal((await open(`/s/${token}`)).status, 200);
  }
});

test("the shared page carries its own script hash, escapes the meeting and indexes nowhere", async t => {
  const { request, open, login } = shareFixture(t);
  const mac = await login();
  const meetingId = randomUUID(), meeting = `/meetings/${meetingId}`;
  const title = `<script>alert('x')</script> & "comillas"`;
  ok(await request("PUT", meeting, { token: mac.token, body: meetingChange(title) }));
  const recordingId = randomUUID();
  const transcript = "Un <b>guion</b> & una cita: \"hola\".";
  ok(await request("PUT", `${meeting}/imports/${recordingId}`, { token: mac.token, body: { transcript, consent: true } }));
  const share = ok(await request("POST", `${meeting}/recordings/${recordingId}/shares`, { token: mac.token, body: {} }));
  const page = await open(`/s/${share.url.split("/s/")[1]}`);

  assert.equal(page.body.includes("<script>alert"), false);
  assert.equal(page.body.includes("<b>guion</b>"), false);
  assert.ok(page.body.includes("&lt;script&gt;alert"));
  // The declared hash has to be the hash of the one script the page actually ships.
  const script = /<script>([\s\S]*?)<\/script>/.exec(page.body)[1];
  const digest = createHash("sha256").update(script).digest("base64");
  const policy = page.headers.get("content-security-policy");
  assert.equal(policy, `default-src 'none'; script-src 'sha256-${digest}'; style-src 'unsafe-inline'; frame-ancestors 'none'`);
  assert.equal(page.headers.get("referrer-policy"), "no-referrer");
  assert.equal(page.headers.get("x-content-type-options"), "nosniff");
  assert.equal(script.includes("innerHTML"), false);
  // Without a zone the date says which clock it is on.
  const noZone = await open(`/s/${share.url.split("/s/")[1]}.md`);
  assert.match(noZone.body, /\*\*Fecha:\*\* 20 de noviembre de 2026 a las 14:00 \(UTC\)/);
});

test("revocation, expiry, deletion of the meeting, the recording or the account all kill a link", async t => {
  const { env, request, open, login } = shareFixture(t);
  const mac = await login();
  const links = {};
  let hour = 8;
  async function link(meetingId, recordingId, text, expiresInDays) {
    const meeting = `/meetings/${meetingId}`;
    const at = String(hour++).padStart(2, "0");
    const slot = { startAt: `2026-11-21T${at}:00:00.000Z`, endAt: `2026-11-21T${at}:30:00.000Z` };
    ok(await request("PUT", meeting, { token: mac.token, body: meetingChange("Reunión " + text, 0, slot) }));
    ok(await request("PUT", `${meeting}/imports/${recordingId}`, { token: mac.token, body: { transcript: text, consent: true } }));
    const body = expiresInDays === undefined ? {} : { expiresInDays };
    const share = ok(await request("POST", `${meeting}/recordings/${recordingId}/shares`, { token: mac.token, body }));
    return { ...share, token: share.url.split("/s/")[1], meeting, recordingId };
  }
  links.revoked = await link(randomUUID(), randomUUID(), "revocada");
  links.meeting = await link(randomUUID(), randomUUID(), "reunión borrada");
  links.recording = await link(randomUUID(), randomUUID(), "grabación borrada");
  links.account = await link(randomUUID(), randomUUID(), "cuenta borrada");
  for (const live of Object.values(links)) assert.equal((await open(`/s/${live.token}`)).status, 200);

  assert.equal((await request("POST", `${links.revoked.meeting}/recordings/${links.revoked.recordingId}/shares`,
    { token: mac.token, body: { expiresInDays: 0 } })).status, 400);
  assert.equal((await request("POST", `${links.revoked.meeting}/recordings/${links.revoked.recordingId}/shares`,
    { token: mac.token, body: { expiresInDays: 366 } })).status, 400);
  assert.equal((await request("POST", `${links.revoked.meeting}/recordings/${links.revoked.recordingId}/shares`,
    { token: mac.token, body: { timeZone: "Marte/Olympus" } })).status, 400);

  const revoke = `${links.revoked.meeting}/recordings/${links.revoked.recordingId}/shares/${links.revoked.shareId}`;
  assert.equal((await request("DELETE", revoke, { token: mac.token })).status, 204);
  assert.equal((await request("DELETE", revoke, { token: mac.token })).status, 204);
  assert.equal((await open(`/s/${links.revoked.token}`)).status, 404);
  const listed = ok(await request("GET", `${links.revoked.meeting}/recordings/${links.revoked.recordingId}/shares`,
    { token: mac.token })).shares[0];
  assert.ok(listed.revokedAt > 0);

  const current = ok(await request("GET", "/meetings", { token: mac.token })).meetings
    .find(m => links.meeting.meeting.endsWith(m.id));
  ok(await request("PUT", links.meeting.meeting,
    { token: mac.token, body: meetingChange(current.title, current.revision, { deleted: true }) }));
  assert.equal((await open(`/s/${links.meeting.token}`)).status, 404);

  assert.equal((await request("DELETE", `${links.recording.meeting}/imports/${links.recording.recordingId}`,
    { token: mac.token })).status, 204);
  assert.equal((await open(`/s/${links.recording.token}`)).status, 404);

  ok(await request("POST", "/account/delete", { token: mac.token, body: { confirmation: "DELETE" } }));
  assert.equal((await open(`/s/${links.account.token}`)).status, 404);
  assert.equal(env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_transcript_shares").execute().results[0].n, 0);
});

test("an unknown, malformed or over-asked token is answered the same way, and the switch closes the surface", async t => {
  const { env, request, open, login } = shareFixture(t);
  const mac = await login();
  const meetingId = randomUUID(), meeting = `/meetings/${meetingId}`, recordingId = randomUUID();
  ok(await request("PUT", meeting, { token: mac.token, body: meetingChange("Reunión") }));
  ok(await request("PUT", `${meeting}/imports/${recordingId}`, { token: mac.token, body: { transcript: "Texto", consent: true } }));
  const path = `${meeting}/recordings/${recordingId}/shares`;
  const share = ok(await request("POST", path, { token: mac.token, body: {} }));
  const token = share.url.split("/s/")[1];

  for (const unknown of ["/s/", "/s/short", `/s/${"a".repeat(43)}`, `/s/${"a".repeat(43)}.md`, "/s/../account/v1"]) {
    assert.equal((await open(unknown)).status, 404);
  }
  assert.equal((await open(`/s/${token}`, { method: "POST" })).status, 405);

  // One bucket per address: a flood from one reader never closes the link for another.
  for (let i = 0; i < 30; i++) assert.equal((await open(`/s/${token}`, { address: "198.51.100.4" })).status, 200);
  assert.equal((await open(`/s/${token}`, { address: "198.51.100.4" })).status, 429);
  assert.equal((await open(`/s/${token}`, { address: "198.51.100.9" })).status, 200);

  env.ACCOUNT_SHARE_LINKS = "off";
  assert.equal((await open(`/s/${token}`, { address: "198.51.100.9" })).status, 404);
  assert.equal((await request("GET", path, { token: mac.token })).status, 404);
  assert.equal((await request("POST", path, { token: mac.token, body: {} })).status, 404);
  assert.equal(ok(await request("GET", "/auth/session", { token: mac.token })).features.shareLinks, false);
  env.ACCOUNT_SHARE_LINKS = "on";
  assert.equal(ok(await request("GET", "/auth/session", { token: mac.token })).features.shareLinks, true);
  // An origin the operator never configured cannot mint a reachable link either.
  env.ACCOUNT_PUBLIC_ORIGIN = "http://insecure.test";
  assert.equal(ok(await request("GET", "/auth/session", { token: mac.token })).features.shareLinks, false);
  assert.equal((await request("POST", path, { token: mac.token, body: {} })).status, 404);
});

test("retiring the text behind a share revokes it, whichever kind of transcript it was", async t => {
  const { env, request, open, login } = shareFixture(t);
  const mac = await login();
  const meetingId = randomUUID(), meeting = `/meetings/${meetingId}`;
  ok(await request("PUT", meeting, { token: mac.token, body: meetingChange("Reunión sintética") }));

  // A phone import and a portable archive are retired in place rather than tombstoned, so each
  // needs its own revocation: otherwise the owner's list still reads "live" for a dead link.
  const importId = randomUUID();
  ok(await request("PUT", `${meeting}/imports/${importId}`,
    { token: mac.token, body: { transcript: "Copia local sintética.", consent: true } }));
  // The same import written by parts, which commits a document row and its D1 chunks.
  const chunkedId = randomUUID(), chunked = "Importación sintética por partes.";
  const upload = `${meeting}/imports/${chunkedId}/uploads/${sha(chunked)}`;
  ok(await request("PUT", upload, { token: mac.token, body: { consent: true, sha256: sha(chunked),
    bytes: new TextEncoder().encode(chunked).length, parts: 1 } }));
  ok(await request("PUT", `${upload}/parts/0`, { token: mac.token, body: { type: "text", data: chunked } }));
  ok(await request("POST", `${upload}/commit`, { token: mac.token, body: {} }));

  const archiveId = randomUUID();
  const first = ok(await request("PUT", `/transcript-archive/${archiveId}`, { token: mac.token, body: {
    title: "Archivo", startAt, endAt, consent: true, transcript: "Archivo sintético portátil." } }));

  const shareOf = async (route, recording) => ok(await request("POST",
    `${route}/recordings/${recording}/shares`, { token: mac.token, body: {} }));
  const imported = await shareOf(meeting, importId);
  const inParts = await shareOf(meeting, chunkedId);
  const archived = await shareOf(`/meetings/${archiveId}`, archiveId);
  for (const share of [imported, inParts, archived]) assert.equal((await open(new URL(share.url).pathname)).status, 200);

  // Re-transcribing replaces the text under the same id. The link still points at that meeting's
  // transcript, so republishing must not revoke it.
  ok(await request("PUT", `/transcript-archive/${archiveId}`, { token: mac.token, body: {
    title: "Archivo", startAt, endAt, consent: true, transcript: "Archivo sintético corregido.",
    previous: { sha256: first.sha256, structuredSHA256: first.structuredSHA256 ?? null } } }));
  const republished = await open(new URL(archived.url).pathname + ".md");
  assert.equal(republished.status, 200);
  assert.match(republished.body, /corregido/);

  assert.equal((await request("DELETE", `${meeting}/imports/${importId}`, { token: mac.token })).status, 204);
  assert.equal((await request("DELETE", `${meeting}/imports/${chunkedId}`, { token: mac.token })).status, 204);
  assert.equal((await request("DELETE", `/meetings/${archiveId}/imports/${archiveId}`, { token: mac.token })).status, 204);

  const listed = async (route, recording) => ok(await request("GET",
    `${route}/recordings/${recording}/shares`, { token: mac.token })).shares;
  for (const [route, recording, share] of [[meeting, importId, imported], [meeting, chunkedId, inParts],
    [`/meetings/${archiveId}`, archiveId, archived]]) {
    const row = (await listed(route, recording)).find(entry => entry.shareId === share.shareId);
    assert.notEqual(row.revokedAt, null, recording);
    assert.equal((await open(new URL(share.url).pathname)).status, 404);
    assert.equal((await open(`${new URL(share.url).pathname}.md`)).status, 404);
  }
});
