#!/usr/bin/env node
/**
 * ElevenLabs Chilean Spanish voice discovery & synthetic fixture builder.
 * Guardrails:
 * - Never triggers paid top-ups or plan upgrades.
 * - Never sends or clones real meeting voices.
 * - Refuses synthesis when estimated character cost exceeds remaining included credits.
 * - Pins audio SHA-256 checksums and skips regeneration if existing audio matches.
 */
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { calculateSynthesisBudget } from "./lib/scoring.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const MANIFEST_PATH = join(HERE, "manifests", "chilean-fixtures.json");
const INVENTORY_PATH = join(HERE, "manifests", "voice-inventory.json");
const CHECKSUMS_PATH = join(HERE, "manifests", "pinned-audio-checksums.json");
const AUDIO_DIR = join(HERE, "audio");

function parseArgs(argv) {
  const flags = {
    dryRun: argv.includes("--dry-run"),
    inventory: argv.includes("--inventory"),
    synthesize: argv.includes("--synthesize"),
    skipProbes: argv.includes("--skip-probes"),
    modelId: "eleven_multilingual_v2",
    maxCredits: null,
    maxProbeVoices: null,
  };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--model" && argv[i + 1]) flags.modelId = argv[++i];
    if (argv[i] === "--max-credits" && argv[i + 1]) flags.maxCredits = Number(argv[++i]);
    if (argv[i] === "--max-probe-voices" && argv[i + 1]) flags.maxProbeVoices = Number(argv[++i]);
  }
  return flags;
}

export function isStrictChileanVoice(v) {
  if ((v.accent || "").toLowerCase() === "chilean") return true;
  return (v.verified_languages || []).some(
    (l) => l.locale === "es-CL" || (l.accent || "").toLowerCase() === "chilean",
  );
}

function sha256File(path) {
  return createHash("sha256").update(readFileSync(path)).digest("hex");
}

function getAuthHeader() {
  if (process.env.ELEVENLABS_API_KEY) {
    return { "xi-api-key": process.env.ELEVENLABS_API_KEY.trim() };
  }
  if (process.env.ELEVENLABS_BEARER_TOKEN) {
    return { Authorization: `Bearer ${process.env.ELEVENLABS_BEARER_TOKEN.trim()}` };
  }
  return null;
}

async function fetchJson(url, headers) {
  const res = await fetch(url, { headers });
  if (!res.ok) {
    throw new Error(`ElevenLabs GET ${url} failed: HTTP ${res.status} ${(await res.text()).slice(0, 240)}`);
  }
  return res.json();
}

async function discoverChileanVoices(headers) {
  const sub = await fetchJson("https://api.elevenlabs.io/v1/user/subscription", headers);
  const myVoicesData = await fetchJson("https://api.elevenlabs.io/v1/voices", headers);
  const queries = [
    "language=es&accent=chilean&page_size=100",
    "language=es&search=chile&page_size=100",
    "language=es&search=chilean&page_size=100",
    "language=es&search=chileno&page_size=100",
    "language=es&search=chilena&page_size=100",
  ];
  const byId = new Map();
  for (const q of queries) {
    let page = 0;
    let hasMore = true;
    while (hasMore && page < 10) {
      const data = await fetchJson(`https://api.elevenlabs.io/v1/shared-voices?${q}&page=${page}`, headers);
      const voices = data.voices || [];
      for (const v of voices) {
        if (!byId.has(v.voice_id)) {
          byId.set(v.voice_id, {
            voice_id: v.voice_id,
            name: v.name,
            accent: v.accent,
            language: v.language,
            gender: v.gender,
            age: v.age,
            category: v.category,
            free_users_allowed: v.free_users_allowed,
            rate: v.rate,
            preview_url: v.preview_url,
            verified_languages: v.verified_languages || [],
            matched_queries: [q],
          });
        } else {
          byId.get(v.voice_id).matched_queries.push(q);
        }
      }
      hasMore = Boolean(data.has_more) && voices.length > 0;
      page++;
    }
  }
  const remaining = Math.max(0, (sub.character_limit || 0) - (sub.character_count || 0));
  const candidates = Array.from(byId.values());
  const eligible = [];
  const exclusions = [];
  for (const v of candidates) {
    if (!isStrictChileanVoice(v)) {
      exclusions.push({
        voice_id: v.voice_id,
        name: v.name,
        reason: `accent_not_chilean:${v.accent || "unknown"}`,
      });
    } else if (v.free_users_allowed === false) {
      exclusions.push({ voice_id: v.voice_id, name: v.name, reason: "not_free_tier_allowed" });
    } else if (v.rate !== undefined && v.rate > 1) {
      exclusions.push({ voice_id: v.voice_id, name: v.name, reason: `rate_${v.rate}_excluded` });
    } else {
      eligible.push(v);
    }
  }

  return {
    schema_version: "1.0.0",
    checked_at: new Date().toISOString(),
    plan: {
      tier: sub.tier,
      credits_used: sub.character_count,
      credits_limit: sub.character_limit,
      credits_remaining: remaining,
      voice_slots_used: sub.voice_slots_used,
      voice_slots_limit: sub.voice_limit,
    },
    inventory_status: "completed",
    workspace_voices: (myVoicesData.voices || []).map((v) => ({
      voice_id: v.voice_id,
      name: v.name,
      category: v.category,
      labels: v.labels,
    })),
    eligible_chilean_voices: eligible,
    exclusions,
  };
}

function selectModelForVoice(voice, defaultModelId) {
  const verified = voice?.verified_languages || [];
  if (verified.some((l) => l.language === "es" && l.model_id === defaultModelId)) return defaultModelId;
  if (verified.some((l) => l.language === "es" && l.model_id === "eleven_v4")) return "eleven_v4";
  return defaultModelId;
}

async function synthesizeSpeech(voiceId, text, modelId, headers, outMp3Path) {
  const res = await fetch(`https://api.elevenlabs.io/v1/text-to-speech/${encodeURIComponent(voiceId)}`, {
    method: "POST",
    headers: { ...headers, "Content-Type": "application/json", Accept: "audio/mpeg" },
    body: JSON.stringify({
      text,
      model_id: modelId,
      voice_settings: { stability: 0.45, similarity_boost: 0.75, style: 0.2 },
    }),
  });
  if (!res.ok) {
    throw new Error(`TTS failed for voice ${voiceId} (${modelId}): HTTP ${res.status} ${(await res.text()).slice(0, 240)}`);
  }
  const buf = Buffer.from(await res.arrayBuffer());
  writeFileSync(outMp3Path, buf);
  await new Promise((r) => setTimeout(r, 350));
}

function assembleTurnsToM4a(turnFiles, outM4aPath) {
  if (turnFiles.length === 1) {
    execFileSync("ffmpeg", ["-y", "-i", turnFiles[0].path, "-c:a", "aac", "-b:a", "128k", outM4aPath], { stdio: "pipe" });
    return;
  }
  // Probe each segment's duration so overlap_prev_ms can be applied accurately with adelay + amix
  const durations = turnFiles.map((tf) => {
    const out = execFileSync(
      "ffprobe",
      ["-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", tf.path],
      { encoding: "utf8" },
    ).trim();
    return Math.round(parseFloat(out || "0") * 1000);
  });

  const args = ["-y"];
  for (const tf of turnFiles) args.push("-i", tf.path);
  let cursorMs = 0;
  const filterParts = [];
  const labels = [];
  turnFiles.forEach((tf, idx) => {
    const startMs = Math.max(0, cursorMs - (tf.overlap_prev_ms || 0) + (idx > 0 && !tf.overlap_prev_ms ? 250 : 0));
    filterParts.push(`[${idx}:a]adelay=${startMs}|${startMs}[a${idx}]`);
    labels.push(`[a${idx}]`);
    cursorMs = startMs + durations[idx];
  });
  filterParts.push(`${labels.join("")}amix=inputs=${turnFiles.length}:duration=longest:normalize=0[out]`);
  args.push("-filter_complex", filterParts.join(";"), "-map", "[out]", "-c:a", "aac", "-b:a", "128k", outM4aPath);
  execFileSync("ffmpeg", args, { stdio: "pipe" });
}

async function main() {
  const flags = parseArgs(process.argv.slice(2));
  const manifest = JSON.parse(readFileSync(MANIFEST_PATH, "utf8"));
  const inventory = existsSync(INVENTORY_PATH) ? JSON.parse(readFileSync(INVENTORY_PATH, "utf8")) : null;
  const knownRemaining = inventory?.plan?.credits_remaining ?? 0;
  const budget = calculateSynthesisBudget(manifest, Math.max(3, inventory?.eligible_chilean_voices?.length || 4));

  if (flags.dryRun || (!flags.inventory && !flags.synthesize)) {
    console.log(JSON.stringify({
      mode: "dry_run",
      observed_credits_remaining: knownRemaining,
      estimated_budget: budget,
      fits_within_free_credits: budget.totalChars <= knownRemaining,
    }, null, 2));
    return;
  }

  const headers = getAuthHeader();
  if (!headers) {
    console.error("Missing ELEVENLABS_API_KEY or ELEVENLABS_BEARER_TOKEN env var. Refusing to fabricate audio.");
    process.exit(2);
  }

  let latestInventory = inventory;
  if (flags.inventory) {
    latestInventory = await discoverChileanVoices(headers);
    writeFileSync(INVENTORY_PATH, `${JSON.stringify(latestInventory, null, 2)}\n`);
    console.log(`Saved inventory with ${latestInventory.eligible_chilean_voices.length} eligible Chilean voices.`);
  }

  if (flags.synthesize) {
    const allVoices = latestInventory?.eligible_chilean_voices || [];
    if (allVoices.length === 0) {
      console.error("No eligible Chilean voices inventoried. Run --inventory first.");
      process.exit(3);
    }
    const probeVoices = flags.skipProbes
      ? []
      : flags.maxProbeVoices !== null
        ? allVoices.slice(0, flags.maxProbeVoices)
        : allVoices;
    const subNow = await fetchJson("https://api.elevenlabs.io/v1/user/subscription", headers);
    const remaining = Math.max(0, (subNow.character_limit || 0) - (subNow.character_count || 0));
    const cap = flags.maxCredits !== null ? Math.min(flags.maxCredits, remaining) : remaining;
    const realBudget = calculateSynthesisBudget(manifest, probeVoices.length);
    if (realBudget.totalChars > cap) {
      console.error(`Budget exceeded: need ${realBudget.totalChars} chars, cap/remaining is ${cap}. Aborting with 0 spend.`);
      process.exit(4);
    }

    mkdirSync(AUDIO_DIR, { recursive: true });
    const tmpDir = join(AUDIO_DIR, "_turns");
    mkdirSync(tmpDir, { recursive: true });

    const pinned = {
      generated_at: new Date().toISOString(),
      model_id: flags.modelId,
      credits_before: subNow.character_count,
      probes: [],
      fixtures: [],
    };

    for (const v of probeVoices) {
      const probeOut = join(AUDIO_DIR, `probe-${v.voice_id}.mp3`);
      const probeModel = selectModelForVoice(v, flags.modelId);
      if (!existsSync(probeOut)) {
        await synthesizeSpeech(v.voice_id, manifest.standardized_voice_probe.text, probeModel, headers, probeOut);
      }
      pinned.probes.push({ voice_id: v.voice_id, name: v.name, model_id: probeModel, path: `scripts/imba-e2e/audio/probe-${v.voice_id}.mp3`, sha256: sha256File(probeOut) });
    }

    // Select diverse verified Chilean voices for S12-S19B (male/female/neutral mix)
    const preferredRotationIds = [
      "jI9klWHZSZxaTmSVCMOH", // Lore - Natural, Warm (female/young)
      "EeB79JF6GSvSLvGTzOw6", // Andrés - Friendly (male/young)
      "GJid0jgRsqjUy21Avuex", // Emma - Authoritative, Assured and Clear (female/middle_aged)
      "NDx3GTwfaeouBvRv4NrB", // Ignacio - Natural Chilean, unhurried pace (neutral/young)
      "rydssQ600JSAmdsCmuQu", // Katty - Warm, Natural (female/young)
      "qwGqKD27pOM0ZnkGIYpY", // Nico - Chilean (male/young)
      "ClNifCEVq1smkl4M3aTk", // Cristian Cornejo - Spanish Chilean (male/middle_aged)
      "prblQcKOdF08ozhxP2mk", // Angela - Warm, Calm and Assured (female/middle_aged)
    ];
    const byIdMap = new Map(allVoices.map((v) => [v.voice_id, v]));
    const rotationVoices = preferredRotationIds.map((id) => byIdMap.get(id)).filter(Boolean);
    const pool = rotationVoices.length >= 4 ? rotationVoices : allVoices;
    const slotMap = new Map();
    const rotate = (slot) => {
      if (!slotMap.has(slot)) {
        slotMap.set(slot, pool[slotMap.size % pool.length]);
      }
      return slotMap.get(slot);
    };

    for (const fix of manifest.fixtures) {
      const outPath = resolve(HERE, "..", "..", fix.audio_path);
      mkdirSync(dirname(outPath), { recursive: true });
      if (!existsSync(outPath)) {
        const turnFiles = [];
        for (const turn of fix.turns) {
          const v = rotate(turn.speaker_slot);
          const turnModel = selectModelForVoice(v, flags.modelId);
          const turnMp3 = join(tmpDir, `${fix.id}-t${turn.turn_index}-${v.voice_id}.mp3`);
          if (!existsSync(turnMp3)) {
            await synthesizeSpeech(v.voice_id, turn.text, turnModel, headers, turnMp3);
          }
          turnFiles.push({ path: turnMp3, overlap_prev_ms: turn.overlap_prev_ms || 0 });
        }
        assembleTurnsToM4a(turnFiles, outPath);
      }
      const sha = sha256File(outPath);
      fix.audio_sha256 = sha;
      fix.synthesis_status = "synthesized_and_pinned";
      pinned.fixtures.push({
        id: fix.id,
        audio_path: fix.audio_path,
        sha256: sha,
        voices_used: fix.voice_slots.map((s) => ({ slot: s, voice_id: rotate(s).voice_id, name: rotate(s).name })),
      });
    }

    writeFileSync(MANIFEST_PATH, `${JSON.stringify(manifest, null, 2)}\n`);

    const subAfter = await fetchJson("https://api.elevenlabs.io/v1/user/subscription", headers);
    pinned.credits_after = subAfter.character_count;
    pinned.credits_spent = subAfter.character_count - subNow.character_count;
    pinned.credits_remaining = Math.max(0, (subAfter.character_limit || 0) - (subAfter.character_count || 0));

    writeFileSync(CHECKSUMS_PATH, `${JSON.stringify(pinned, null, 2)}\n`);
    console.log(`Pinned ${pinned.probes.length} voice probes and ${pinned.fixtures.length} fixture clips. Credits spent: ${pinned.credits_spent}, remaining: ${pinned.credits_remaining}.`);
  }
}

const isMain = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
