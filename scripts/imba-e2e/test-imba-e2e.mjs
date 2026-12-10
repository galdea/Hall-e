import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { evaluatePairedCorpus } from "./benchmark-asr.mjs";
import {
  buildBlindReviewPairs,
  calculateSynthesisBudget,
  computeWer,
  normalizeSpanishText,
  scoreDiarization,
  scorePlannerDecisions,
  scoreTranscriptEntities,
} from "./lib/scoring.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const manifest = JSON.parse(readFileSync(join(HERE, "manifests", "chilean-fixtures.json"), "utf8"));
const inventory = JSON.parse(readFileSync(join(HERE, "manifests", "voice-inventory.json"), "utf8"));

test("chilean-fixtures manifest covers S12-S19 with isolated ground truth and synthetic-only guardrails", () => {
  assert.equal(manifest.synthetic_only, true);
  assert.equal(manifest.real_meeting_audio_included, false);
  assert.equal(manifest.standardized_voice_probe.char_count, manifest.standardized_voice_probe.text.length);

  const ids = manifest.fixtures.map((f) => f.id);
  for (const required of ["S12", "S13", "S14", "S15", "S16", "S17", "S18", "S19A", "S19B"]) {
    assert.ok(ids.includes(required), `Missing fixture ${required}`);
  }

  for (const fix of manifest.fixtures) {
    assert.ok(fix.turns.length >= 2, `${fix.id} must have >= 2 turns`);
    assert.ok(fix.ground_truth?.verbatim_reference, `${fix.id} missing verbatim_reference`);
    assert.ok(Array.isArray(fix.ground_truth?.expected_decisions), `${fix.id} missing expected_decisions`);
    assert.ok(Array.isArray(fix.ground_truth?.forbidden_outcomes) && fix.ground_truth.forbidden_outcomes.length > 0);
    assert.ok(!fix.audio_path.includes("Sources/") && !fix.audio_path.includes("Tests/"));
  }
});

test("synthesis character budget fits inside observed 8,547 remaining free ElevenLabs credits", () => {
  const remaining = inventory.plan.credits_remaining;
  assert.ok(remaining > 0 && remaining <= 8547);
  const budget4 = calculateSynthesisBudget(manifest, 4);
  assert.equal(budget4.totalChars, 2047);
  assert.ok(budget4.totalChars <= 8547);
  const budget50 = calculateSynthesisBudget(manifest, 50);
  assert.ok(budget50.totalChars <= 8547);
});

test("Spanish normalization and WER compute exact word errors", () => {
  assert.equal(normalizeSpanishText("¿Pe, vai a mandar el link? ¡Sí!"), "pe vai a mandar el link si");
  const exact = computeWer("Ya, yo lo veo el viernes.", "ya yo lo veo el viernes");
  assert.equal(exact.wer, 0);
  const oneSub = computeWer("son cincuenta lucas en total", "son quince lucas en total");
  assert.equal(oneSub.distance, 1);
  assert.equal(oneSub.wer, 0.2);
});

test("entity, diarization, and planner decision scorers distinguish S14/S15/S16 nuances", () => {
  const s14 = manifest.fixtures.find((f) => f.id === "S14");
  const entPass = scoreTranscriptEntities("No, son 50.000 en total", s14.ground_truth);
  assert.equal(entPass.accuracy, 1);
  const entMil = scoreTranscriptEntities("No, son 50 mil pesos en total", s14.ground_truth);
  assert.equal(entMil.accuracy, 1);
  const entLucas = scoreTranscriptEntities("Son 50 lucas en total", s14.ground_truth);
  assert.equal(entLucas.accuracy, 1);
  const entMiss = scoreTranscriptEntities("Son 15.000 por local", s14.ground_truth);
  assert.equal(entMiss.accuracy, 0);

  const diar = scoreDiarization(
    [
      { speaker: 0, text: "hola" },
      { speaker: 1, text: "chao" },
    ],
    2,
  );
  assert.equal(diar.speakerCountDelta, 0);
  assert.equal(diar.hasAllSpeakersLabeled, true);

  const s15 = manifest.fixtures.find((f) => f.id === "S15");
  const decPass = scorePlannerDecisions([{ task: "subir parche", certainty: "conditional" }], s15.ground_truth);
  assert.equal(decPass.accuracy, 1);
  const decFail = scorePlannerDecisions([{ task: "subir parche", certainty: "confirmed" }], s15.ground_truth);
  assert.equal(decFail.accuracy, 0);
});

test("paired evaluator and blind review generator hide provider identities", () => {
  const clips = evaluatePairedCorpus(manifest, {
    S12: {
      deepgram: {
        transcript: "Esta la tomo yo po. Ah no, la Dani toma el reporte; yo veo los permisos.",
        utterances: [{ speaker: 0, text: "a" }, { speaker: 1, text: "b" }],
        latency_ms: 420,
      },
      speechmatics: {
        transcript: "Esta la tomo yo, po. Ah, no, la Dani toma el reporte; yo veo los permisos.",
        utterances: [{ speaker: "S1", text: "a" }, { speaker: "S2", text: "b" }],
        latency_ms: 1900,
      },
    },
  });
  assert.equal(clips.length, 1);
  const { blindItems, answerKey } = buildBlindReviewPairs(clips);
  assert.equal(blindItems.length, 1);
  assert.equal(answerKey.length, 1);
  assert.ok(!JSON.stringify(blindItems).includes("deepgram"));
  assert.ok(!JSON.stringify(blindItems).includes("speechmatics"));

  const smElClips = evaluatePairedCorpus(manifest, {
    S12: {
      speechmatics: {
        transcript: "Esta la tomo yo, po. Ah, no, la Dani toma el reporte.",
        utterances: [{ speaker: "S1", text: "a" }, { speaker: "S2", text: "b" }],
        latency_ms: 1900,
      },
      elevenlabs_scribe: {
        transcript: "Esta la tomo yo po. Ah no, la Dani toma el reporte.",
        utterances: [{ speaker: "speaker_0", text: "a" }, { speaker: "speaker_1", text: "b" }],
        latency_ms: 1100,
      },
    },
  });
  const smElBlind = buildBlindReviewPairs(smElClips);
  assert.equal(smElBlind.blindItems.length, 1);
  assert.ok(smElBlind.blindItems[0].transcript_A.length > 0);
  assert.ok(smElBlind.blindItems[0].transcript_B.length > 0);
  assert.ok(!JSON.stringify(smElBlind.blindItems).includes("speechmatics"));
  assert.ok(!JSON.stringify(smElBlind.blindItems).includes("elevenlabs"));
});

test("CLIs fail closed when synthesis credentials or --allow-spend are missing", () => {
  assert.throws(
    () => execFileSync("node", [join(HERE, "elevenlabs-synthesize.mjs"), "--inventory"], { env: { PATH: process.env.PATH }, stdio: "pipe" }),
    (err) => err.status === 2,
  );
  assert.throws(
    () => execFileSync("node", [join(HERE, "benchmark-asr.mjs"), "--run"], { env: { PATH: process.env.PATH }, stdio: "pipe" }),
    (err) => err.status === 2,
  );
});

test("offline scoring reads pinned raw responses and exports only blinded, complete pairs", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "imba-score-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const file = join(dir, "S12.raw.json");
  const digest = manifest.fixtures.find(f => f.id === "S12").audio_sha256;
  const cache = {
    audioSha: digest,
    sm: { results: [{ type: "word", alternatives: [{ content: "hola", speaker: "S1" }] }] },
    el: { text: "hola", words: [{ type: "word", text: "hola", speaker_id: "speaker_0" }] },
  };
  const run = (...extra) => JSON.parse(execFileSync(process.execPath,
    [join(HERE, "benchmark-asr.mjs"), "--score-dir", dir, ...extra], { encoding: "utf8", stdio: "pipe" }));
  writeFileSync(file, JSON.stringify(cache));
  assert.equal(run().clips.length, 1);
  assert.equal(run().clips[0].request_profile, "unrecorded");
  const blind = run("--blind-export");
  assert.deepEqual(Object.keys(blind[0]).sort(), ["clip_id", "transcript_A", "transcript_B", "utterances_A", "utterances_B"]);
  assert.equal(blind[0].utterances_A[0].speaker, "Voz 1");
  assert.equal(blind[0].utterances_B[0].speaker, "Voz 1");
  writeFileSync(file, JSON.stringify({ ...cache, el: null }));
  assert.equal(run("--blind-export").length, 0);
  writeFileSync(file, JSON.stringify({ ...cache, audioSha: "wrong" }));
  assert.throws(() => run(), /Fixture checksum mismatch/);
  assert.throws(() => run("--with-keywords"), /Ground-truth keywords/);
});

test("WER preserves insertion and deletion costs for either row orientation", () => {
  assert.equal(computeWer("uno dos tres", "uno").distance, 2);
  assert.equal(computeWer("uno", "uno dos tres").distance, 2);
  assert.equal(computeWer("uno dos", "").distance, 2);
});
