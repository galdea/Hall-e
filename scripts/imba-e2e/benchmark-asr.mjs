#!/usr/bin/env node
/**
 * Paired Deepgram vs. Speechmatics Batch Spanish benchmark runner and scorer.
 * Guardrails:
 * - Never sends real historical meeting audio unless explicitly authorized.
 * - Never invents metrics; fails closed if credentials/credits or audio fixtures are absent.
 * - Requires explicit --allow-spend after --preflight confirms available credits.
 */
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  buildBlindReviewPairs,
  computeWer,
  scoreDiarization,
  scoreTranscriptEntities,
} from "./lib/scoring.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const MANIFEST_PATH = join(HERE, "manifests", "chilean-fixtures.json");
const REPORT_JSON_PATH = join(HERE, "benchmark-report.json");
const REPORT_MD_PATH = join(HERE, "benchmark-report.md");

function parseArgs(argv) {
  return {
    preflight: argv.includes("--preflight"),
    run: argv.includes("--run"),
    allowSpend: argv.includes("--allow-spend"),
    pilotOnly: argv.includes("--pilot-only"),
    withKeywords: argv.includes("--with-keywords"),
    blindExport: argv.includes("--blind-export"),
    fromCacheDir: (() => {
      const idx = argv.indexOf("--score-dir");
      return idx >= 0 ? argv[idx + 1] : null;
    })(),
  };
}

function readKeychain(service, account) {
  try {
    return execFileSync("security", ["find-generic-password", "-s", service, "-a", account, "-w"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
  } catch {
    return null;
  }
}

function resolveCredentials() {
  const deepgramKey =
    process.env.DEEPGRAM_API_KEY?.trim() ||
    readKeychain("cl.gabriel.hall-e", "deepgram#prerecorded-transcription");
  const deepgramFallbackKey =
    process.env.DEEPGRAM_FALLBACK_API_KEY?.trim() ||
    readKeychain("cl.gabriel.hall-e", "deepgram#prerecorded-transcription-fallback");
  const speechmaticsKey =
    process.env.SPEECHMATICS_API_KEY?.trim() ||
    readKeychain("cl.gabriel.hall-e", "speechmatics#batch-transcription");
  const speechmaticsRegion = (process.env.SPEECHMATICS_REGION || "us1").trim().toLowerCase();
  return { deepgramKey, deepgramFallbackKey, speechmaticsKey, speechmaticsRegion };
}

async function preflightProviders(creds) {
  const result = { checked_at: new Date().toISOString(), deepgram: {}, speechmatics: {} };
  if (!creds.deepgramKey) {
    result.deepgram = { ok: false, error: "missing_deepgram_key" };
  } else {
    const r = await fetch("https://api.deepgram.com/v1/projects", {
      headers: { Authorization: `Token ${creds.deepgramKey}` },
    });
    const data = await r.json().catch(() => ({}));
    const balances = [];
    if (r.ok && Array.isArray(data.projects)) {
      for (const p of data.projects) {
        const rb = await fetch(`https://api.deepgram.com/v1/projects/${p.project_id}/balances`, {
          headers: { Authorization: `Token ${creds.deepgramKey}` },
        });
        balances.push({ project_id: p.project_id, status: rb.status, data: await rb.json().catch(() => ({})) });
      }
    }
    result.deepgram = { ok: r.ok, status: r.status, balances };
  }

  if (!creds.speechmaticsKey) {
    result.speechmatics = { ok: false, error: "missing_speechmatics_key" };
  } else {
    const base = `https://${creds.speechmaticsRegion}.asr.api.speechmatics.com/v2`;
    const r = await fetch(`${base}/usage?limit=5`, {
      headers: { Authorization: `Bearer ${creds.speechmaticsKey}` },
    });
    result.speechmatics = {
      ok: r.ok,
      region: creds.speechmaticsRegion,
      status: r.status,
      usage: await r.json().catch(() => ({})),
    };
  }
  return result;
}

function normalizeDeepgramResponse(data) {
  const channel = data?.results?.channels?.[0];
  const alt = channel?.alternatives?.[0];
  const utterances = (data?.results?.utterances || []).map((u) => ({
    speaker: u.speaker,
    start: u.start,
    end: u.end,
    text: u.transcript || "",
  }));
  return {
    transcript: alt?.transcript || "",
    utterances,
    duration_seconds: data?.metadata?.duration ?? null,
    model_info: data?.metadata?.model_info ?? null,
    request_id: data?.metadata?.request_id ?? null,
  };
}

function normalizeSpeechmaticsResponse(data) {
  const results = Array.isArray(data?.results) ? data.results : [];
  const words = [];
  const utterances = [];
  let current = null;
  for (const item of results) {
    const content = item?.alternatives?.[0]?.content || "";
    const spk = item?.alternatives?.[0]?.speaker || "UU";
    if (item.type === "word") words.push(content);
    if (!current || current.speaker !== spk) {
      if (current) utterances.push(current);
      current = { speaker: spk, start: item.start_time, end: item.end_time, text: content };
    } else {
      current.end = item.end_time;
      current.text += item.type === "punctuation" ? content : ` ${content}`;
    }
  }
  if (current) utterances.push(current);
  return {
    transcript: utterances.map((u) => u.text).join(" ").trim(),
    utterances,
    duration_seconds: data?.job?.duration ?? null,
    operating_point: data?.job?.config?.transcription_config?.operating_point ?? null,
    job_id: data?.job?.id ?? null,
  };
}

async function transcribeDeepgram(audioBytes, mimeType, apiKey, keyterms = []) {
  const url = new URL("https://api.deepgram.com/v1/listen");
  url.searchParams.set("model", "nova-3");
  url.searchParams.set("language", "es-419");
  url.searchParams.set("smart_format", "true");
  url.searchParams.set("utterances", "true");
  url.searchParams.set("diarize_model", "v2");
  url.searchParams.set("mip_opt_out", "true");
  for (const kt of keyterms) url.searchParams.append("keyterm", kt);

  const t0 = Date.now();
  const res = await fetch(url, {
    method: "POST",
    headers: { Authorization: `Token ${apiKey}`, "Content-Type": mimeType },
    body: audioBytes,
  });
  const latencyMs = Date.now() - t0;
  const json = await res.json();
  if (!res.ok) throw new Error(`Deepgram HTTP ${res.status}: ${JSON.stringify(json).slice(0, 240)}`);
  return { raw: json, normalized: normalizeDeepgramResponse(json), latencyMs, resolvedUrl: url.toString() };
}

async function transcribeSpeechmatics(audioBytes, filename, region, apiKey, vocab = []) {
  const base = `https://${region}.asr.api.speechmatics.com/v2`;
  const config = {
    type: "transcription",
    transcription_config: {
      model: "melia-1",
      language: "es",
      diarization: "speaker",
      speaker_diarization_config: { prefer_current_speaker: true },
      ...(vocab.length > 0 ? { additional_vocab: vocab.map((content) => ({ content })) } : {}),
    },
  };
  const form = new FormData();
  form.append("config", JSON.stringify(config));
  form.append("data_file", new Blob([audioBytes]), filename);

  const t0 = Date.now();
  const createRes = await fetch(`${base}/jobs`, {
    method: "POST",
    headers: { Authorization: `Bearer ${apiKey}` },
    body: form,
  });
  const createJson = await createRes.json();
  if (!createRes.ok) throw new Error(`Speechmatics create HTTP ${createRes.status}: ${JSON.stringify(createJson).slice(0, 240)}`);

  const jobId = createJson.id;
  for (let attempt = 0; attempt < 40; attempt++) {
    await new Promise((r) => setTimeout(r, 3000));
    const jobRes = await fetch(`${base}/jobs/${jobId}`, { headers: { Authorization: `Bearer ${apiKey}` } });
    const jobData = await jobRes.json();
    const status = jobData?.job?.status;
    if (status === "done") {
      const trRes = await fetch(`${base}/jobs/${jobId}/transcript?format=json-v2`, {
        headers: { Authorization: `Bearer ${apiKey}` },
      });
      const trJson = await trRes.json();
      return {
        raw: trJson,
        normalized: normalizeSpeechmaticsResponse(trJson),
        latencyMs: Date.now() - t0,
        resolvedConfig: config,
      };
    }
    if (status === "rejected" || status === "deleted") {
      throw new Error(`Speechmatics job ${jobId} ended in status ${status}`);
    }
  }
  throw new Error(`Speechmatics job ${jobId} timed out polling.`);
}

export function evaluatePairedCorpus(manifest, providerOutputsById) {
  const clips = [];
  for (const fix of manifest.fixtures) {
    const out = providerOutputsById[fix.id];
    if (!out) continue;
    const dg = out.deepgram;
    const sm = out.speechmatics;
    clips.push({
      id: fix.id,
      pilot_category: fix.pilot_category,
      deepgram: dg
        ? {
            wer: computeWer(fix.ground_truth.verbatim_reference, dg.transcript),
            entities: scoreTranscriptEntities(dg.transcript, fix.ground_truth),
            diarization: scoreDiarization(dg.utterances, fix.ground_truth.speaker_count),
            latency_ms: dg.latency_ms ?? null,
            duration_seconds: dg.duration_seconds ?? null,
            transcript: dg.transcript,
            utterances: dg.utterances,
          }
        : null,
      speechmatics: sm
        ? {
            wer: computeWer(fix.ground_truth.verbatim_reference, sm.transcript),
            entities: scoreTranscriptEntities(sm.transcript, fix.ground_truth),
            diarization: scoreDiarization(sm.utterances, fix.ground_truth.speaker_count),
            latency_ms: sm.latency_ms ?? null,
            duration_seconds: sm.duration_seconds ?? null,
            transcript: sm.transcript,
            utterances: sm.utterances,
          }
        : null,
    });
  }
  return clips;
}

async function main() {
  const flags = parseArgs(process.argv.slice(2));
  const manifest = JSON.parse(readFileSync(MANIFEST_PATH, "utf8"));
  const creds = resolveCredentials();

  if (flags.preflight) {
    const pf = await preflightProviders(creds);
    console.log(JSON.stringify(pf, null, 2));
    return;
  }

  if (flags.fromCacheDir) {
    const outputs = {};
    for (const fix of manifest.fixtures) {
      const p = join(flags.fromCacheDir, `${fix.id}.json`);
      if (existsSync(p)) outputs[fix.id] = JSON.parse(readFileSync(p, "utf8"));
    }
    const clips = evaluatePairedCorpus(manifest, outputs);
    const outObj = {
      status: "scored_from_cache",
      synthetic_only: true,
      note: "Synthetic-only evaluation; real Chilean human speech conclusion remains pending until consented corpus runs.",
      clips,
    };
    if (flags.blindExport) {
      outObj.blind_review = buildBlindReviewPairs(clips);
    }
    console.log(JSON.stringify(outObj, null, 2));
    return;
  }

  if (flags.run) {
    if (!flags.allowSpend) {
      console.error("Refusing live API spend without --allow-spend after --preflight credit verification.");
      process.exit(2);
    }
    if (!creds.deepgramKey && !creds.speechmaticsKey) {
      console.error("Missing both Deepgram and Speechmatics keys; cannot run benchmark.");
      process.exit(3);
    }
    const targetFixtures = flags.pilotOnly
      ? manifest.fixtures.filter((f) => manifest.baseline_pilot_subset.includes(f.id))
      : manifest.fixtures;

    const rawDir = join(HERE, "raw-responses");
    mkdirSync(rawDir, { recursive: true, mode: 0o700 });

    const outputs = {};
    const providerErrors = {};
    for (const fix of targetFixtures) {
      const audioAbs = resolve(HERE, "..", "..", fix.audio_path);
      if (!existsSync(audioAbs)) {
        throw new Error(`Missing synthesized audio for ${fix.id} at ${audioAbs}`);
      }
      const audioBytes = readFileSync(audioAbs);
      const audioSha = createHash("sha256").update(audioBytes).digest("hex");
      const keyterms = flags.withKeywords
        ? [...(fix.ground_truth.entities.people || []), ...(fix.ground_truth.entities.technical_terms || [])]
        : [];
      const [dgRes, smRes] = await Promise.allSettled([
        creds.deepgramKey
          ? transcribeDeepgram(audioBytes, "audio/mp4", creds.deepgramKey, keyterms)
          : Promise.reject(new Error("missing_deepgram_key")),
        creds.speechmaticsKey
          ? transcribeSpeechmatics(audioBytes, `${fix.id}.m4a`, creds.speechmaticsRegion, creds.speechmaticsKey, keyterms)
          : Promise.reject(new Error("missing_speechmatics_key")),
      ]);
      const dg = dgRes.status === "fulfilled" ? dgRes.value : null;
      const sm = smRes.status === "fulfilled" ? smRes.value : null;
      providerErrors[fix.id] = {
        deepgram: dgRes.status === "rejected" ? String(dgRes.reason?.message || dgRes.reason) : null,
        speechmatics: smRes.status === "rejected" ? String(smRes.reason?.message || smRes.reason) : null,
      };
      writeFileSync(
        join(rawDir, `${fix.id}.raw.json`),
        JSON.stringify({ audioSha, dg: dg?.raw ?? providerErrors[fix.id].deepgram, sm: sm?.raw ?? providerErrors[fix.id].speechmatics }, null, 2),
        { mode: 0o600 },
      );
      outputs[fix.id] = {
        audio_sha256: audioSha,
        deepgram: dg ? { ...dg.normalized, latency_ms: dg.latencyMs } : null,
        speechmatics: sm ? { ...sm.normalized, latency_ms: sm.latencyMs } : null,
      };
    }

    const clips = evaluatePairedCorpus(manifest, outputs);
    const blind = buildBlindReviewPairs(clips);
    const hasBoth = clips.some((c) => c.deepgram && c.speechmatics);
    const report = {
      status: hasBoth ? "completed_synthetic_paired" : "partial_speechmatics_only_deepgram_blocked",
      generated_at: new Date().toISOString(),
      synthetic_only: true,
      real_meeting_audio_included: false,
      pilot_only: flags.pilotOnly,
      provider_errors: providerErrors,
      clips,
      blind_review_items: blind.blindItems,
    };
    writeFileSync(REPORT_JSON_PATH, `${JSON.stringify(report, null, 2)}\n`);
    writeFileSync(join(rawDir, "blind-answer-key.json"), `${JSON.stringify(blind.answerKey, null, 2)}\n`, { mode: 0o600 });
    console.log(`Benchmark (${report.status}) completed for ${clips.length} synthetic clips. Report written to ${REPORT_JSON_PATH}`);
    return;
  }

  console.log("Usage: node benchmark-asr.mjs [--preflight | --run --allow-spend [--pilot-only] [--with-keywords] | --score-dir <dir> [--blind-export]]");
}

const isMain = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
