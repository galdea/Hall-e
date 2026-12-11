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
    reuseCache: argv.includes("--reuse-cache"),
    skipDeepgram: argv.includes("--skip-deepgram"),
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
  const elevenlabsKey = process.env.ELEVENLABS_API_KEY?.trim() || null;
  return { deepgramKey, deepgramFallbackKey, speechmaticsKey, speechmaticsRegion, elevenlabsKey };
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

  if (!creds.elevenlabsKey) {
    result.elevenlabs = { ok: false, error: "missing_elevenlabs_key" };
  } else {
    const r = await fetch("https://api.elevenlabs.io/v1/user/subscription", {
      headers: { "xi-api-key": creds.elevenlabsKey },
    });
    const body = await r.json().catch(() => ({}));
    result.elevenlabs = {
      ok: r.ok,
      status: r.status,
      scoped_key_note: r.status === 401 ? "key lacks user_read; speech-to-text permission tested on --run" : null,
      detail: r.ok ? { tier: body.tier, character_count: body.character_count, character_limit: body.character_limit } : body?.detail?.status || null,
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

async function transcribeDeepgram(audioBytes, mimeType, apiKey) {
  const url = new URL("https://api.deepgram.com/v1/listen");
  url.searchParams.set("model", "nova-3");
  url.searchParams.set("language", "es-419");
  url.searchParams.set("smart_format", "true");
  url.searchParams.set("utterances", "true");
  url.searchParams.set("diarize_model", "v2");
  url.searchParams.set("mip_opt_out", "true");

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

async function transcribeSpeechmatics(audioBytes, filename, region, apiKey) {
  const base = `https://${region}.asr.api.speechmatics.com/v2`;
  const config = {
    type: "transcription",
    transcription_config: {
      model: "melia-1",
      language: "es",
      diarization: "speaker",
      speaker_diarization_config: { prefer_current_speaker: true },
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

function normalizeElevenLabsResponse(data) {
  const words = Array.isArray(data?.words) ? data.words : [];
  const utterances = [];
  let current = null;
  let maxEnd = 0;
  for (const item of words) {
    if (typeof item.end === "number" && item.end > maxEnd) maxEnd = item.end;
    if (item.type === "spacing") {
      if (current && item.text) current.text += item.text;
      continue;
    }
    if (item.type === "audio_event") continue;
    const spk = item.speaker_id || "speaker_0";
    const text = item.text || "";
    if (!current || current.speaker !== spk) {
      if (current) {
        current.text = current.text.trim();
        if (current.text) utterances.push(current);
      }
      current = { speaker: spk, start: item.start ?? null, end: item.end ?? null, text };
    } else {
      current.end = item.end ?? current.end;
      current.text += text;
    }
  }
  if (current) {
    current.text = current.text.trim();
    if (current.text) utterances.push(current);
  }
  const transcript = String(data?.text || utterances.map((u) => u.text).join(" ")).trim();
  return {
    transcript,
    utterances,
    duration_seconds: maxEnd > 0 ? Number(maxEnd.toFixed(2)) : null,
    language_code: data?.language_code ?? null,
    language_probability: data?.language_probability ?? null,
    transcription_id: data?.transcription_id ?? null,
  };
}

async function transcribeElevenLabsScribe(audioBytes, filename, apiKey) {
  const modelsToTry = ["scribe_v2", "scribe_v1"];
  let lastError = null;
  for (const modelId of modelsToTry) {
    const form = new FormData();
    form.append("model_id", modelId);
    form.append("language_code", "spa");
    form.append("diarize", "true");
    form.append("timestamps_granularity", "word");
    form.append("file", new Blob([audioBytes], { type: "audio/mp4" }), filename);

    const t0 = Date.now();
    const res = await fetch("https://api.elevenlabs.io/v1/speech-to-text", {
      method: "POST",
      headers: { "xi-api-key": apiKey },
      body: form,
    });
    const latencyMs = Date.now() - t0;
    const json = await res.json().catch(() => ({}));
    if (res.ok) {
      return { raw: json, normalized: normalizeElevenLabsResponse(json), latencyMs, modelId };
    }
    lastError = new Error(`ElevenLabs Scribe (${modelId}) HTTP ${res.status}: ${JSON.stringify(json).slice(0, 240)}`);
    if (res.status !== 400 && res.status !== 422) {
      throw lastError;
    }
  }
  throw lastError;
}

export function evaluatePairedCorpus(manifest, providerOutputsById) {
  const clips = [];
  const scoreOne = (entry, groundTruth) =>
    entry
      ? {
          wer: computeWer(groundTruth.verbatim_reference, entry.transcript),
          entities: scoreTranscriptEntities(entry.transcript, groundTruth),
          diarization: scoreDiarization(entry.utterances, groundTruth.speaker_count),
          latency_ms: entry.latency_ms ?? null,
          duration_seconds: entry.duration_seconds ?? null,
          model_id: entry.model_id ?? entry.operating_point ?? null,
          transcript: entry.transcript,
          utterances: entry.utterances,
        }
      : null;

  for (const fix of manifest.fixtures) {
    const out = providerOutputsById[fix.id];
    if (!out) continue;
    clips.push({
      id: fix.id,
      pilot_category: fix.pilot_category,
      request_profile: out.request_profile ?? "unrecorded",
      deepgram: scoreOne(out.deepgram, fix.ground_truth),
      speechmatics: scoreOne(out.speechmatics, fix.ground_truth),
      elevenlabs_scribe: scoreOne(out.elevenlabs_scribe, fix.ground_truth),
    });
  }
  return clips;
}

function verifyFixtureDigest(fixture, digest) {
  if (!fixture.audio_sha256 || digest !== fixture.audio_sha256) {
    throw new Error(`Fixture checksum mismatch for ${fixture.id}`);
  }
}

async function main() {
  const flags = parseArgs(process.argv.slice(2));
  const manifest = JSON.parse(readFileSync(MANIFEST_PATH, "utf8"));
  if (flags.withKeywords) {
    throw new Error("Ground-truth keywords are excluded from the paired benchmark.");
  }

  if (flags.preflight) {
    const pf = await preflightProviders(resolveCredentials());
    console.log(JSON.stringify(pf, null, 2));
    return;
  }

  if (flags.fromCacheDir) {
    const outputs = {};
    for (const fix of manifest.fixtures) {
      const normalizedPath = join(flags.fromCacheDir, `${fix.id}.json`);
      const rawPath = join(flags.fromCacheDir, `${fix.id}.raw.json`);
      if (existsSync(rawPath)) {
        const raw = JSON.parse(readFileSync(rawPath, "utf8"));
        verifyFixtureDigest(fix, raw.audioSha);
        outputs[fix.id] = {
          request_profile: raw.requestProfile ?? "unrecorded",
          deepgram: raw.dg?.results && { ...normalizeDeepgramResponse(raw.dg), latency_ms: raw.dgLatencyMs },
          speechmatics: raw.sm?.results && { ...normalizeSpeechmaticsResponse(raw.sm), latency_ms: raw.smLatencyMs },
          elevenlabs_scribe: raw.el?.words && { ...normalizeElevenLabsResponse(raw.el), latency_ms: raw.elLatencyMs, model_id: raw.elModelId },
        };
      } else if (existsSync(normalizedPath)) {
        const normalized = JSON.parse(readFileSync(normalizedPath, "utf8"));
        verifyFixtureDigest(fix, normalized.audio_sha256);
        outputs[fix.id] = normalized;
      }
    }
    if (Object.keys(outputs).length === 0) throw new Error("No cached fixture responses found.");
    const clips = evaluatePairedCorpus(manifest, outputs);
    const outObj = {
      status: "scored_from_cache",
      synthetic_only: true,
      note: "Synthetic-only evaluation; real Chilean human speech conclusion remains pending until consented corpus runs.",
      clips,
    };
    if (flags.blindExport) {
      const { blindItems } = buildBlindReviewPairs(clips);
      console.log(JSON.stringify(blindItems, null, 2));
      return;
    }
    console.log(JSON.stringify(outObj, null, 2));
    return;
  }

  if (flags.run) {
    if (!flags.allowSpend) {
      console.error("Refusing live API spend without --allow-spend after --preflight credit verification.");
      process.exit(2);
    }
    const creds = resolveCredentials();
    if (!creds.deepgramKey && !creds.speechmaticsKey && !creds.elevenlabsKey) {
      console.error("Missing all ASR provider keys (Deepgram, Speechmatics, ElevenLabs); cannot run benchmark.");
      process.exit(3);
    }
    const targetFixtures = flags.pilotOnly
      ? manifest.fixtures.filter((f) => manifest.baseline_pilot_subset.includes(f.id))
      : manifest.fixtures;

    if (targetFixtures.length === 0) throw new Error("No fixtures selected for the live benchmark.");
    const rawDir = join(HERE, "raw-responses");
    mkdirSync(rawDir, { recursive: true, mode: 0o700 });

    const requestProfile = `es-cl-v1:no-keywords:sm-${creds.speechmaticsRegion}`;
    const outputs = {};
    const providerErrors = {};
    for (const fix of targetFixtures) {
      const audioAbs = resolve(HERE, "..", "..", fix.audio_path);
      if (!existsSync(audioAbs)) {
        throw new Error(`Missing synthesized audio for ${fix.id} at ${audioAbs}`);
      }
      const audioBytes = readFileSync(audioAbs);
      const audioSha = createHash("sha256").update(audioBytes).digest("hex");
      verifyFixtureDigest(fix, audioSha);
      const rawFilePath = join(rawDir, `${fix.id}.raw.json`);
      const cachedRaw = flags.reuseCache && existsSync(rawFilePath)
        ? JSON.parse(readFileSync(rawFilePath, "utf8"))
        : null;
      if (cachedRaw) {
        verifyFixtureDigest(fix, cachedRaw.audioSha);
        if (cachedRaw.requestProfile !== requestProfile) {
          throw new Error(`Incompatible request configuration in cache for ${fix.id}; use --score-dir for historical results.`);
        }
      }

      const [dgRes, smRes, elRes] = await Promise.allSettled([
        flags.skipDeepgram
          ? Promise.reject(new Error("skipped_deferred"))
          : cachedRaw?.dg?.results
            ? Promise.resolve({ raw: cachedRaw.dg, normalized: normalizeDeepgramResponse(cachedRaw.dg), latencyMs: cachedRaw.dgLatencyMs ?? null })
            : creds.deepgramKey
              ? transcribeDeepgram(audioBytes, "audio/mp4", creds.deepgramKey)
              : Promise.reject(new Error("missing_deepgram_key")),
        cachedRaw?.sm?.results
          ? Promise.resolve({ raw: cachedRaw.sm, normalized: normalizeSpeechmaticsResponse(cachedRaw.sm), latencyMs: cachedRaw.smLatencyMs ?? null })
          : creds.speechmaticsKey
            ? transcribeSpeechmatics(audioBytes, `${fix.id}.m4a`, creds.speechmaticsRegion, creds.speechmaticsKey)
            : Promise.reject(new Error("missing_speechmatics_key")),
        cachedRaw?.el?.words
          ? Promise.resolve({ raw: cachedRaw.el, normalized: normalizeElevenLabsResponse(cachedRaw.el), latencyMs: cachedRaw.elLatencyMs ?? null, modelId: cachedRaw.elModelId ?? "scribe_v2" })
          : creds.elevenlabsKey
            ? transcribeElevenLabsScribe(audioBytes, `${fix.id}.m4a`, creds.elevenlabsKey)
            : Promise.reject(new Error("missing_elevenlabs_key")),
      ]);
      const dg = dgRes.status === "fulfilled" ? dgRes.value : null;
      const sm = smRes.status === "fulfilled" ? smRes.value : null;
      const el = elRes.status === "fulfilled" ? elRes.value : null;
      providerErrors[fix.id] = {
        deepgram: dgRes.status === "rejected" ? String(dgRes.reason?.message || dgRes.reason) : null,
        speechmatics: smRes.status === "rejected" ? String(smRes.reason?.message || smRes.reason) : null,
        elevenlabs_scribe: elRes.status === "rejected" ? String(elRes.reason?.message || elRes.reason) : null,
      };
      writeFileSync(
        rawFilePath,
        JSON.stringify({
          audioSha,
          requestProfile,
          dgLatencyMs: dg?.latencyMs ?? null,
          dg: dg?.raw ?? providerErrors[fix.id].deepgram,
          sm: sm?.raw ?? providerErrors[fix.id].speechmatics,
          el: el?.raw ?? providerErrors[fix.id].elevenlabs_scribe,
          elModelId: el?.modelId ?? cachedRaw?.elModelId ?? null,
          elLatencyMs: el?.latencyMs ?? cachedRaw?.elLatencyMs ?? null,
          smLatencyMs: sm?.latencyMs ?? cachedRaw?.smLatencyMs ?? null,
        }, null, 2),
        { mode: 0o600 },
      );
      outputs[fix.id] = {
        audio_sha256: audioSha,
        request_profile: requestProfile,
        deepgram: dg ? { ...dg.normalized, latency_ms: dg.latencyMs } : null,
        speechmatics: sm ? { ...sm.normalized, latency_ms: sm.latencyMs } : null,
        elevenlabs_scribe: el ? { ...el.normalized, latency_ms: el.latencyMs, model_id: el.modelId } : null,
      };
    }

    const clips = evaluatePairedCorpus(manifest, outputs);
    const blind = buildBlindReviewPairs(clips);
    const hasDg = clips.every((c) => c.deepgram);
    const hasSm = clips.every((c) => c.speechmatics);
    const hasEl = clips.every((c) => c.elevenlabs_scribe);
    const status = hasDg && hasSm && hasEl
      ? "completed_3way_synthetic"
      : flags.skipDeepgram && hasSm && hasEl && !hasDg
        ? "completed_speechmatics_vs_elevenlabs_deepgram_deferred"
        : hasSm && hasEl && clips.every(c => !c.deepgram)
          ? "completed_speechmatics_vs_elevenlabs_deepgram_blocked"
          : hasDg && hasSm
            ? "completed_synthetic_paired"
            : "partial_provider_blocked";
    const report = {
      status,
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

  console.log("Usage: node benchmark-asr.mjs [--preflight | --run --allow-spend [--pilot-only] | --score-dir <dir> [--blind-export]]");
}

const isMain = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
