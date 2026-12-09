import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import test from "node:test";

import { openAccountDatabase, memoryRecordingBucket } from "../test-support/account.mjs";
import {
  handleRecording,
  processPending,
  recordingTranscript,
} from "../src/account-recording.mjs";
import {
  createGeminiDecisionsAdapter,
  selectFlaggedDecisionSpans,
} from "../src/imba-gemini-decisions.mjs";
import { buildPlannerDraft } from "../src/imba-planner.mjs";

const sampleAudio = new Uint8Array([0x52, 0x49, 0x46, 0x46, 0, 1, 2, 3, 4, 5]);
const sampleManifest = {
  size: sampleAudio.length,
  sha256: createHash("sha256").update(sampleAudio).digest("hex"),
  consent: true,
  mimeType: "audio/mp4",
  provider: "elevenlabs",
};

async function setupRecordingEnv(t) {
  const db = openAccountDatabase();
  const bucket = memoryRecordingBucket();
  const env = {
    ACCOUNT_DB: db,
    ACCOUNT_AUDIO: bucket,
    ACCOUNT_ENABLE_TRANSCRIPTION: "yes",
    ACCOUNT_ELEVENLABS_KEY: "test-eleven-key",
    ACCOUNT_ALLOWED_PROVIDERS: "elevenlabs",
    ACCOUNT_RELAXED_LIMITS: "yes",
  };
  t.after(() => db.close());
  await db
    .prepare(
      "INSERT INTO account_meetings VALUES ('u1', 'm1', 'Reunión CL', '2026-12-09T12:00:00Z', '2026-12-09T12:30:00Z', 1, 0, 'fixture')",
    )
    .run();
  const call = (method, tail, data) =>
    handleRecording(
      new Request("https://fixture.invalid/", {
        method,
        body: data instanceof Uint8Array ? data : data === undefined ? undefined : JSON.stringify(data),
      }),
      env,
      "u1",
      "m1",
      "rec-el",
      tail,
    );
  return { env, db, call };
}

test("ElevenLabs scribe_v2: enforces ACCOUNT_ALLOWED_PROVIDERS, submits streaming multipart audio, and normalizes diarized word turns", async (t) => {
  const { env, call } = await setupRecordingEnv(t);

  // Fail closed when elevenlabs is omitted from allowlist
  env.ACCOUNT_ALLOWED_PROVIDERS = "speechmatics:us1";
  const denied = await call("PUT", "", sampleManifest);
  assert.equal(denied.status, 400);
  assert.equal((await denied.json()).error, "provider_not_allowed");

  // Allow elevenlabs and queue recording
  env.ACCOUNT_ALLOWED_PROVIDERS = "elevenlabs";
  assert.equal((await call("PUT", "", sampleManifest)).status, 200);
  assert.equal((await call("PUT", "parts/0", sampleAudio)).status, 200);
  assert.equal((await (await call("POST", "complete")).json()).status, "queued");

  let capturedUrl = null;
  let capturedHeaders = null;
  let capturedBody = null;
  const processed = await processPending(env, {
    fetch: async (url, init) => {
      capturedUrl = String(url);
      capturedHeaders = init.headers;
      const reader = init.body.getReader();
      const chunks = [];
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        chunks.push(value);
      }
      capturedBody = Buffer.concat(chunks.map((c) => Buffer.from(c)));
      return Response.json({
        transcription_id: "tr_scribe_01",
        text: "Pe, ¿vai a mandar el link? Ya, yo lo mando.",
        words: [
          { type: "word", text: "Pe,", start: 0.1, end: 0.4, speaker_id: "speaker_0" },
          { type: "spacing", text: " ", start: 0.4, end: 0.45, speaker_id: "speaker_0" },
          { type: "word", text: "¿vai a mandar el link?", start: 0.5, end: 2.0, speaker_id: "speaker_0" },
          { type: "word", text: "Ya, yo lo mando.", start: 2.1, end: 3.4, speaker_id: "speaker_2" },
        ],
      });
    },
  });

  assert.equal(processed, 1);
  assert.equal(capturedUrl, "https://api.elevenlabs.io/v1/speech-to-text");
  assert.equal(capturedHeaders["xi-api-key"], "test-eleven-key");
  assert.match(capturedHeaders["Content-Type"], /^multipart\/form-data; boundary=hall-e-/);
  const bodyStr = capturedBody.toString("latin1");
  assert.match(bodyStr, /name="model_id"\r\n\r\nscribe_v2/);
  assert.match(bodyStr, /name="diarize"\r\n\r\ntrue/);
  assert.match(bodyStr, /name="timestamps_granularity"\r\n\r\nword/);

  const transcript = await recordingTranscript(env, ["u1", "m1", "rec-el"]);
  assert.match(transcript, /\[0:00:00\.100–0:00:02\.000 · S0\] Pe, ¿vai a mandar el link\?/);
  assert.match(transcript, /\[0:00:02\.100–0:00:03\.400 · S2\] Ya, yo lo mando\./);
});

test("ElevenLabs scribe_v2: keeps 401/429 failures recoverable on backoff instead of bricking recording", async (t) => {
  const { env, call } = await setupRecordingEnv(t);
  assert.equal((await call("PUT", "", sampleManifest)).status, 200);
  assert.equal((await call("PUT", "parts/0", sampleAudio)).status, 200);
  await call("POST", "complete");

  await processPending(env, {
    fetch: async () =>
      new Response(JSON.stringify({ detail: { status: "quota_exceeded" } }), {
        status: 429,
        headers: { "retry-after": "120" },
      }),
  });
  const state = await (await call("GET", "")).json();
  assert.equal(state.status, "queued");
  assert.equal(state.detail, "provider_busy");
});

test("selectFlaggedDecisionSpans flags Chilean self-corrections, AM/PM gaps, conditionals, overlaps, and skips clean spans", () => {
  const clean = [
    { id: "c1", startMs: 0, endMs: 4000, speaker: "S0", text: "Revisamos el tablero de métricas." },
    { id: "c2", startMs: 5000, endMs: 8000, speaker: "S1", text: "Listo, todo al día." },
  ];
  assert.deepEqual(selectFlaggedDecisionSpans(clean), []);

  const risky = [
    { id: "s13", startMs: 0, endMs: 3000, speaker: "S0", text: "Quedamos a las seis, no, a las siete y media. El jueves." },
    { id: "s14", startMs: 18000, endMs: 22000, speaker: "S1", text: "No, son 50 lucas en total, no lo multipliquís." },
    { id: "s15", startMs: 40000, endMs: 44000, speaker: "S0", text: "Si la Fran confirma el sandbox, lo subimos el viernes." },
    { id: "s16a", startMs: 60000, endMs: 62000, speaker: "S0", text: "Pe, ¿vai a mandar el link?" },
    { id: "s16b", startMs: 62050, endMs: 63500, speaker: "S1", text: "Espérate..." },
    { id: "s16c", startMs: 63600, endMs: 65000, speaker: "S2", text: "Ya, yo lo mando." },
  ];
  const spans = selectFlaggedDecisionSpans(risky);
  assert.equal(spans.length, 4);
  assert.ok(spans[0].reasons.includes("unresolved_meridiem"));
  assert.ok(spans[1].reasons.includes("self_correction_or_amount"));
  assert.ok(spans[2].reasons.includes("conditional_commitment"));
  assert.ok(spans[3].reasons.includes("overlap_or_multi_speaker"));
});

test("createGeminiDecisionsAdapter + buildPlannerDraft fail closed off-flag, skip clean meetings, and use x-goog-api-key header without leaking URL keys", async () => {
  const segments = [
    { id: "seg-1", startMs: 1000, endMs: 5000, speaker: "S0", text: "Si la Fran confirma el sandbox, lo subimos el viernes." },
  ];
  const rawCandidates = {
    tasks: [{ id: "t1", segmentId: "seg-1", speakerLabel: "S0", title: "Subir parche", dueDate: "viernes" }],
    decisions: [{ id: "d1", segmentId: "seg-1", decision: "Subir el viernes si confirma" }],
  };

  // 1. Flag OFF -> never executes
  const draftOff = await buildPlannerDraft({
    sessionId: "sess-1",
    transcriptSegments: segments,
    rawCandidates,
    authorizedAudioRef: { authorized: true, inlineBase64: "AAAA", mimeType: "audio/mp4" },
    geminiDecisionsAdapter: createGeminiDecisionsAdapter({ IMBA_GEMINI_DECISIONS_ENABLED: "off", GEMINI_API_KEY: "secret" }, {
      fetchImpl: () => assert.fail("fetch should not run when flag is off"),
    }),
    env: { IMBA_GEMINI_DECISIONS_ENABLED: "off" },
  });
  assert.equal(draftOff.geminiDecisions.executed, false);

  // 2. Flag ON without key -> soft skip without throwing
  const draftNoKey = await buildPlannerDraft({
    sessionId: "sess-2",
    transcriptSegments: segments,
    rawCandidates,
    authorizedAudioRef: { authorized: true },
    geminiDecisionsAdapter: createGeminiDecisionsAdapter({ IMBA_GEMINI_DECISIONS_ENABLED: "on" }, {
      fetchImpl: () => assert.fail("fetch should not run without key"),
    }),
    env: { IMBA_GEMINI_DECISIONS_ENABLED: "on" },
  });
  assert.equal(draftNoKey.geminiDecisions.executed, false);
  assert.equal(draftNoKey.geminiDecisions.skippedReason, "missing_gemini_api_key");

  // 3. Flag ON + authorized audio + flagged span -> calls Gemini cleanly with x-goog-api-key header
  let fetchedUrl = null;
  let fetchedHeaders = null;
  const draftOn = await buildPlannerDraft({
    sessionId: "sess-3",
    transcriptSegments: segments,
    rawCandidates,
    authorizedAudioRef: { authorized: true, inlineBase64: "AQID", mimeType: "audio/mp4" },
    geminiDecisionsAdapter: createGeminiDecisionsAdapter({
      IMBA_GEMINI_DECISIONS_ENABLED: "on",
      IMBA_GEMINI_API_KEY: "gem-test-key",
    }, {
      fetchImpl: async (url, init) => {
        fetchedUrl = String(url);
        fetchedHeaders = init.headers;
        return Response.json({
          candidates: [{
            content: {
              parts: [{
                text: JSON.stringify({
                  suggestions: ["Confirmar respuesta de Fran antes de agendar deploy el viernes."],
                  contradictions: ["Compromiso condicional: lunes es alternativa si no hay OK."],
                }),
              }],
            },
          }],
        });
      },
    }),
    env: { IMBA_GEMINI_DECISIONS_ENABLED: "on" },
  });

  assert.ok(!fetchedUrl.includes("gem-test-key"), "API key must never appear in URL");
  assert.equal(fetchedHeaders["x-goog-api-key"], "gem-test-key");
  assert.equal(draftOn.geminiDecisions.executed, true);
  assert.equal(draftOn.geminiDecisions.overwroteTranscript, false);
  assert.equal(draftOn.transcriptPreservedUntouched, true);
  assert.equal(draftOn.geminiDecisions.suggestions.length, 1);
  assert.equal(draftOn.geminiDecisions.contradictions.length, 1);
  assert.equal(draftOn.geminiDecisions.flaggedSpans.length, 1);

  // 4. Setting IMBA_GEMINI_API_KEY without an explicit flag defaults Gemini Decisions ON; explicit "off" disables it
  const defaultOnEnv = { IMBA_GEMINI_API_KEY: "gem-default-key" };
  const draftDefaultOn = await buildPlannerDraft({
    sessionId: "sess-4",
    transcriptSegments: segments,
    rawCandidates,
    authorizedAudioRef: { authorized: true, inlineBase64: "AQID", mimeType: "audio/mp4" },
    geminiDecisionsAdapter: createGeminiDecisionsAdapter(defaultOnEnv, {
      fetchImpl: async () => Response.json({
        candidates: [{ content: { parts: [{ text: JSON.stringify({ suggestions: ["Default ON suggestion"], contradictions: [] }) }] } }],
      }),
    }),
    env: defaultOnEnv,
  });
  assert.equal(draftDefaultOn.geminiDecisions.enabled, true);
  assert.equal(draftDefaultOn.geminiDecisions.executed, true);

  const explicitOffEnv = { IMBA_GEMINI_API_KEY: "gem-default-key", IMBA_GEMINI_DECISIONS_ENABLED: "off" };
  const draftExplicitOff = await buildPlannerDraft({
    sessionId: "sess-5",
    transcriptSegments: segments,
    rawCandidates,
    authorizedAudioRef: { authorized: true, inlineBase64: "AQID", mimeType: "audio/mp4" },
    geminiDecisionsAdapter: createGeminiDecisionsAdapter(explicitOffEnv, {
      fetchImpl: () => assert.fail("fetch must not run when explicitly off"),
    }),
    env: explicitOffEnv,
  });
  assert.equal(draftExplicitOff.geminiDecisions.enabled, false);
  assert.equal(draftExplicitOff.geminiDecisions.executed, false);

  // 5. Free-tier 429 rate limit degrades gracefully without failing planner draft
  const draftRateLimited = await buildPlannerDraft({
    sessionId: "sess-6",
    transcriptSegments: segments,
    rawCandidates,
    authorizedAudioRef: { authorized: true, inlineBase64: "AQID", mimeType: "audio/mp4" },
    geminiDecisionsAdapter: createGeminiDecisionsAdapter(defaultOnEnv, {
      fetchImpl: async () => new Response(JSON.stringify({ error: { code: 429 } }), { status: 429 }),
    }),
    env: defaultOnEnv,
  });
  assert.equal(draftRateLimited.geminiDecisions.enabled, true);
  assert.equal(draftRateLimited.geminiDecisions.executed, false);
  assert.equal(draftRateLimited.geminiDecisions.skippedReason, "gemini_free_tier_rate_limited");
  assert.equal(draftRateLimited.transcriptPreservedUntouched, true);
});
