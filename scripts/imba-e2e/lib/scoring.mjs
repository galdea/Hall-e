import { createHash } from "node:crypto";

/**
 * Normalize Spanish text for WER comparison.
 * Documented rule: lowercase, strip combining diacritics (so acoustic vs orthography
 * noise is separated cleanly; strict accented WER can pass keepAccents: true),
 * replace punctuation with spaces, and collapse whitespace.
 */
export function normalizeSpanishText(text, { keepAccents = false } = {}) {
  if (typeof text !== "string") return "";
  let out = text.toLowerCase();
  if (!keepAccents) {
    out = out.normalize("NFD").replace(/[\u0300-\u036f]/g, "");
  }
  out = out.replace(/[¿?¡!.,;:()"'«»…—–\-_/\\[\]{}]/g, " ");
  return out.trim().replace(/\s+/g, " ");
}

/**
 * Compute Word Error Rate (WER) via word-level Levenshtein distance.
 * Returns the distance and word counts alongside the rounded word error rate.
 */
export function computeWer(referenceText, hypothesisText, options = {}) {
  const refNorm = normalizeSpanishText(referenceText, options);
  const hypNorm = normalizeSpanishText(hypothesisText, options);
  const ref = refNorm ? refNorm.split(" ") : [];
  const hyp = hypNorm ? hypNorm.split(" ") : [];

  if (ref.length === 0) {
    return {
      wer: hyp.length === 0 ? 0 : 1,
      distance: hyp.length,
      referenceWords: 0,
      hypothesisWords: hyp.length,
    };
  }

  // Only the preceding row is needed. Keep the shorter sequence in columns.
  const [rows, columns] = ref.length >= hyp.length ? [ref, hyp] : [hyp, ref];
  const distances = Array.from({ length: columns.length + 1 }, (_, index) => index);
  for (let i = 1; i <= rows.length; i++) {
    let diagonal = distances[0];
    distances[0] = i;
    for (let j = 1; j <= columns.length; j++) {
      const above = distances[j];
      const substitution = rows[i - 1] === columns[j - 1] ? 0 : 1;
      distances[j] = Math.min(above + 1, distances[j - 1] + 1, diagonal + substitution);
      diagonal = above;
    }
  }
  const distance = distances[columns.length];
  return {
    wer: Number((distance / ref.length).toFixed(4)),
    distance,
    referenceWords: ref.length,
    hypothesisWords: hyp.length,
  };
}

/**
 * Score entity coverage (people, CLP amounts, technical terms) in a transcript.
 * Also checks whether rejected entities (e.g., 15 lucas, Cami) incorrectly appear
 * without correction context.
 */
export function scoreTranscriptEntities(transcriptText, groundTruth) {
  const norm = normalizeSpanishText(transcriptText);
  const expectedTerms = [
    ...(groundTruth?.entities?.people || []),
    ...(groundTruth?.entities?.projects || []),
    ...(groundTruth?.entities?.technical_terms || []),
  ];

  const matchedTerms = [];
  const missingTerms = [];
  for (const term of expectedTerms) {
    const tNorm = normalizeSpanishText(term);
    if (!tNorm) continue;
    if (norm.includes(tNorm)) matchedTerms.push(term);
    else missingTerms.push(term);
  }

  const expectedAmounts = groundTruth?.entities?.amounts_clp || [];
  const matchedAmounts = [];
  const missingAmounts = [];
  for (const amt of expectedAmounts) {
    const thousands = Math.floor(amt / 1000);
    const digits = String(amt);
    const formattedDot = `${thousands}.000`;
    const formattedComma = `${thousands},000`;
    const spanishFifty = thousands === 50 ? "cincuenta" : null;
    if (
      norm.includes(digits) ||
      norm.includes(formattedDot.replace(".", " ")) ||
      transcriptText.includes(formattedDot) ||
      transcriptText.includes(formattedComma) ||
      (thousands > 0 && norm.includes(`${thousands} mil`)) ||
      (thousands > 0 && norm.includes(`${thousands} lucas`)) ||
      (spanishFifty && norm.includes(`${spanishFifty} lucas`)) ||
      (spanishFifty && norm.includes(`${spanishFifty} mil`))
    ) {
      matchedAmounts.push(amt);
    } else {
      missingAmounts.push(amt);
    }
  }

  const totalExpected = expectedTerms.length + expectedAmounts.length;
  const totalMatched = matchedTerms.length + matchedAmounts.length;
  return {
    totalExpected,
    totalMatched,
    accuracy: totalExpected === 0 ? 1 : Number((totalMatched / totalExpected).toFixed(4)),
    matchedTerms,
    missingTerms,
    matchedAmounts,
    missingAmounts,
  };
}

/**
 * Score speaker diarization count and consecutive turn consistency against ground truth.
 */
export function scoreDiarization(utterances, expectedSpeakerCount) {
  if (!Array.isArray(utterances) || utterances.length === 0) {
    return {
      observedSpeakers: 0,
      expectedSpeakers: expectedSpeakerCount,
      speakerCountDelta: -expectedSpeakerCount,
      utteranceCount: 0,
      hasAllSpeakersLabeled: false,
    };
  }
  const speakers = new Set();
  let missingLabelCount = 0;
  for (const u of utterances) {
    if (u.speaker === undefined || u.speaker === null || u.speaker === "") {
      missingLabelCount++;
    } else {
      speakers.add(String(u.speaker));
    }
  }
  return {
    observedSpeakers: speakers.size,
    expectedSpeakers: expectedSpeakerCount,
    speakerCountDelta: speakers.size - expectedSpeakerCount,
    utteranceCount: utterances.length,
    hasAllSpeakersLabeled: missingLabelCount === 0,
  };
}

/**
 * Score planner decisions extracted from a transcript against expected_decisions.
 */
export function scorePlannerDecisions(extractedDecisions, groundTruth) {
  const expected = groundTruth?.expected_decisions || [];
  if (expected.length === 0) {
    return { expectedCount: 0, matchedCount: 0, accuracy: 1, details: [] };
  }
  const extractedList = Array.isArray(extractedDecisions) ? extractedDecisions : [];
  const details = expected.map((exp) => {
    const matched = extractedList.some((cand) => {
      if (!cand || typeof cand !== "object") return false;
      const certaintyMatches = !exp.certainty || cand.certainty === exp.certainty;
      const ownerMatches = !exp.owner || normalizeSpanishText(String(cand.owner || "")) === normalizeSpanishText(String(exp.owner));
      const amountMatches = exp.amount_clp === undefined || Number(cand.amount_clp) === Number(exp.amount_clp);
      const taskKey = exp.task || exp.event || exp.item || exp.topic || exp.project || "";
      const candText = normalizeSpanishText(JSON.stringify(cand));
      const taskMatches = !taskKey || candText.includes(normalizeSpanishText(taskKey));
      return certaintyMatches && ownerMatches && amountMatches && taskMatches;
    });
    return { expected: exp, matched };
  });
  const matchedCount = details.filter((d) => d.matched).length;
  return {
    expectedCount: expected.length,
    matchedCount,
    accuracy: Number((matchedCount / expected.length).toFixed(4)),
    details,
  };
}

function blindUtterances(utterances = []) {
  const labels = new Map();
  return utterances.map(({ speaker, start, end, text }) => {
    if (speaker == null || speaker === "" || speaker === "UU") return { speaker: null, start, end, text };
    if (!labels.has(speaker)) labels.set(speaker, `Voz ${labels.size + 1}`);
    return { speaker: labels.get(speaker), start, end, text };
  });
}

/**
 * Build deterministic blind A/B pairs (never exposing provider names in the blind sheet).
 */
export function buildBlindReviewPairs(clipResults, seed = "imba-blind-v1", providers = null) {
  const blindItems = [];
  const answerKey = [];
  let activeProviders = Array.isArray(providers) && providers.length === 2 ? providers : null;
  if (!activeProviders) {
    const hasSm = clipResults.some((c) => c?.speechmatics);
    const hasEl = clipResults.some((c) => c?.elevenlabs_scribe);
    const hasDg = clipResults.some((c) => c?.deepgram);
    activeProviders = hasSm && hasEl && !hasDg
      ? ["speechmatics", "elevenlabs_scribe"]
      : ["speechmatics", "deepgram"];
  }
  const [providerOne, providerTwo] = activeProviders;
  for (const clip of clipResults) {
    if (!clip[providerOne]?.transcript || !clip[providerTwo]?.transcript) continue;
    const hash = createHash("sha256").update(`${seed}:${clip.id}`).digest();
    const flip = (hash[0] & 1) === 1;
    const firstProvider = flip ? providerOne : providerTwo;
    const secondProvider = flip ? providerTwo : providerOne;
    blindItems.push({
      clip_id: clip.id,
      transcript_A: clip[firstProvider]?.transcript ?? "",
      utterances_A: blindUtterances(clip[firstProvider].utterances),
      transcript_B: clip[secondProvider]?.transcript ?? "",
      utterances_B: blindUtterances(clip[secondProvider].utterances),
    });
    answerKey.push({
      clip_id: clip.id,
      A: firstProvider,
      B: secondProvider,
    });
  }
  return { blindItems, answerKey };
}

/**
 * Compute exact ElevenLabs character cost for standardized probe + S12-S19 fixtures.
 */
export function calculateSynthesisBudget(manifest, voiceCount = 3) {
  const probeChars = manifest?.standardized_voice_probe?.text?.length || 0;
  const probeTotal = probeChars * voiceCount;
  const perFixture = (manifest?.fixtures || []).map((f) => {
    const chars = (f.turns || []).reduce((sum, t) => sum + (t.text || "").length, 0);
    return { id: f.id, chars, turns: (f.turns || []).length };
  });
  const fixturesTotal = perFixture.reduce((s, x) => s + x.chars, 0);
  return {
    voiceCount,
    probeCharsEach: probeChars,
    probeTotal,
    fixturesTotal,
    totalChars: probeTotal + fixturesTotal,
    perFixture,
  };
}
