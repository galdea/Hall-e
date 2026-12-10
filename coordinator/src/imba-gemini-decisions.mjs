const DEFAULT_GEMINI_DECISIONS_MODEL = "gemini-2.5-flash";

/**
 * Selects high-uncertainty or ambiguous transcript spans (5-15s bounded windows)
 * so Gemini Decisions runs ONLY on turns that benefit from audio grounding:
 * - rapid speaker overlaps / >=3 speakers in a short window
 * - self-corrections and Chilean currency ("lucas", "mil pesos", dots)
 * - unresolved AM/PM time expressions without meridiem anchors
 * - conditional commitments ("si ...", "solo si ...", "filo", etc.)
 * - tasks whose owner is still unconfirmed/unresolved
 */
export function selectFlaggedDecisionSpans(
  transcriptSegments = [],
  tasks = [],
  decisions = [],
  { maxSpans = 5, maxWindowMs = 15_000 } = {},
) {
  if (!Array.isArray(transcriptSegments) || transcriptSegments.length === 0) {
    return [];
  }

  const flaggedSegmentReasons = new Map();
  const addReason = (segId, reason) => {
    if (!segId) return;
    if (!flaggedSegmentReasons.has(segId)) flaggedSegmentReasons.set(segId, new Set());
    flaggedSegmentReasons.get(segId).add(reason);
  };

  for (let i = 0; i < transcriptSegments.length; i++) {
    const seg = transcriptSegments[i];
    if (!seg || typeof seg !== "object") continue;
    const segId = String(seg.id || `seg-${i}`);
    const text = String(seg.text ?? "");

    // 1. Rapid handoff / overlap with previous segment or dense 3-speaker window.
    if (i > 0) {
      const prev = transcriptSegments[i - 1];
      const prevEnd = Number(prev?.endMs ?? (Number.isFinite(prev?.end) ? prev.end * 1000 : NaN));
      const curStart = Number(seg.startMs ?? (Number.isFinite(seg.start) ? seg.start * 1000 : NaN));
      if (Number.isFinite(prevEnd) && Number.isFinite(curStart) && curStart <= prevEnd + 250) {
        addReason(String(prev.id || `seg-${i - 1}`), "overlap_or_multi_speaker");
        addReason(segId, "overlap_or_multi_speaker");
      }
    }
    const curStart = Number(seg.startMs ?? (Number.isFinite(seg.start) ? seg.start * 1000 : NaN));
    if (Number.isFinite(curStart)) {
      const recentSpeakers = new Set();
      for (let j = i; j >= 0; j--) {
        const peer = transcriptSegments[j];
        const peerStart = Number(peer?.startMs ?? (Number.isFinite(peer?.start) ? peer.start * 1000 : NaN));
        if (Number.isFinite(peerStart) && curStart - peerStart > 15_000) break;
        const spk = peer?.speaker ?? peer?.speaker_id ?? peer?.speakerLabel;
        if (spk !== undefined && spk !== null && String(spk) !== "") {
          recentSpeakers.add(String(spk));
        }
      }
      if (recentSpeakers.size >= 3) {
        addReason(segId, "overlap_or_multi_speaker");
      }
    }

    // 2. Self-correction / Chilean CLP amount patterns.
    if (
      /\b(no,\s*son|ah,?\s*no|perd[oó]n|esp[eé]rate|lucas|mil\s+pesos)\b/i.test(text) ||
      /\b\d{1,3}(?:[.,]\d{3})+\b/.test(text) ||
      /(?:no|en\s+realidad|mejor\s+el)\b/i.test(text) && /\b(?:lunes|martes|mi[eé]rcoles|jueves|viernes|seis|siete|ocho|nueve|diez|\d+)\b/i.test(text)
    ) {
      addReason(segId, "self_correction_or_amount");
    }

    // 3. Unresolved meridiem ("a las seis", "a las siete y media" without am/pm/mañana/tarde/noche/mediodía).
    if (
      /\ba\s+las\s+(?:una|dos|tres|cuatro|cinco|seis|siete|ocho|nueve|diez|once|doce|\d{1,2})\b/i.test(text) &&
      !/\b(?:am|pm|a\.m\.|p\.m\.|de\s+la\s+ma[ñn]ana|de\s+la\s+tarde|de\s+la\s+noche|mediod[ií]a)\b/i.test(text)
    ) {
      addReason(segId, "unresolved_meridiem");
    }

    // 4. Conditional commitment markers.
    if (/\b(?:si\s+|solo\s+si|if\s+|only\s+if|filo|depende|pendiente|por\s+confirmar|hasta\s+que)\b/i.test(text)) {
      addReason(segId, "conditional_commitment");
    }
  }

  // 5. Unconfirmed task owners referencing a transcript segment.
  for (const task of tasks) {
    if (task && (task.ownerConfirmed === false || task.ownerDisplay == null)) {
      const ref = task.evidence?.sourceRef || task.segmentId;
      if (ref && !String(ref).startsWith("session:")) {
        addReason(String(ref), "unresolved_owner");
      }
    }
  }

  // Build bounded spans sorted in transcript order and coalesce nearby flagged segments within maxWindowMs.
  const spans = [];
  for (let i = 0; i < transcriptSegments.length; i++) {
    const seg = transcriptSegments[i];
    if (!seg || typeof seg !== "object") continue;
    const segId = String(seg.id || `seg-${i}`);
    const reasons = flaggedSegmentReasons.get(segId);
    if (!reasons || reasons.size === 0) continue;

    const startMs = Number(seg.startMs ?? (Number.isFinite(seg.start) ? Math.round(seg.start * 1000) : 0));
    const endMs = Number(seg.endMs ?? (Number.isFinite(seg.end) ? Math.round(seg.end * 1000) : startMs));
    const last = spans[spans.length - 1];
    if (last && endMs - last.startMs <= maxWindowMs) {
      last.endMs = Math.max(last.endMs, endMs);
      last.segmentIds.push(segId);
      for (const r of reasons) {
        if (!last.reasons.includes(r)) last.reasons.push(r);
      }
      last.excerpt = `${last.excerpt} ${String(seg.text ?? "").trim()}`.trim();
    } else {
      spans.push({
        startMs,
        endMs,
        segmentIds: [segId],
        reasons: [...reasons],
        excerpt: String(seg.text ?? "").trim(),
      });
    }
  }

  return spans.slice(0, maxSpans);
}

/**
 * Extracts valid JSON from Gemini generateContent responses cleanly.
 */
function parseGeminiJsonPayload(responseJson) {
  const parts = responseJson?.candidates?.[0]?.content?.parts;
  if (!Array.isArray(parts)) return null;
  const text = parts.map((p) => (typeof p?.text === "string" ? p.text : "")).join("").trim();
  if (!text) return null;
  const cleaned = text.replace(/^```(?:json)?\s*/i, "").replace(/```$/i, "").trim();
  try {
    const parsed = JSON.parse(cleaned);
    if (!parsed || typeof parsed !== "object") return null;
    return {
      suggestions: Array.isArray(parsed.suggestions) ? parsed.suggestions.map(String).filter(Boolean) : [],
      contradictions: Array.isArray(parsed.contradictions) ? parsed.contradictions.map(String).filter(Boolean) : [],
    };
  } catch {
    return null;
  }
}

/**
 * Optional Gemini Decisions adapter (IMBA_GEMINI_DECISIONS_ENABLED === "on").
 * Evaluates only flagged uncertain spans + authorized audio slice when provided,
 * and never mutates the raw transcript.
 */
export function createGeminiDecisionsAdapter(env, { fetchImpl = globalThis.fetch } = {}) {
  return {
    async evaluate({ sessionId, audioRef, transcriptSegments = [], tasks = [], decisions = [] }) {
      const apiKey = String(env?.IMBA_GEMINI_API_KEY || env?.GEMINI_API_KEY || "").trim();
      const geminiEnabled = env?.IMBA_GEMINI_DECISIONS_ENABLED === "on" || (
        env?.IMBA_GEMINI_DECISIONS_ENABLED !== "off" && Boolean(apiKey)
      );
      if (!geminiEnabled) {
        return { suggestions: [], contradictions: [], flaggedSpans: [], skippedReason: "flag_disabled" };
      }
      if (audioRef?.authorized !== true) {
        return { suggestions: [], contradictions: [], flaggedSpans: [], skippedReason: "audio_unauthorized" };
      }
      if (!apiKey) {
        return { suggestions: [], contradictions: [], flaggedSpans: [], skippedReason: "missing_gemini_api_key" };
      }

      const flaggedSpans = selectFlaggedDecisionSpans(transcriptSegments, tasks, decisions);
      if (flaggedSpans.length === 0) {
        return { suggestions: [], contradictions: [], flaggedSpans: [], skippedReason: "no_flagged_spans" };
      }

      const model = String(env?.IMBA_GEMINI_DECISIONS_MODEL || DEFAULT_GEMINI_DECISIONS_MODEL).trim();
      const endpoint = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(model)}:generateContent`;

      const prompt = [
        "Audita únicamente los fragmentos ambiguos de una reunión en español de Chile sin inventar identidades ni reescribir la transcripción original.",
        `Session: ${sessionId}`,
        `Flagged spans:\n${JSON.stringify(flaggedSpans)}`,
        `Candidate tasks:\n${JSON.stringify(tasks.map((t) => ({ id: t.id, title: t.title, status: t.status, ownerDisplay: t.ownerDisplay, ownerConfirmed: t.ownerConfirmed, dueDate: t.dueDate, sourceRef: t.evidence?.sourceRef })))}`,
        `Candidate decisions:\n${JSON.stringify(decisions.map((d) => ({ id: d.id, decision: d.decision, status: d.status, sourceRef: d.evidence?.sourceRef })))}`,
        "Responde JSON estricto con { \"suggestions\": string[], \"contradictions\": string[] } en español breve y accionable.",
      ].join("\n\n");

      const parts = [{ text: prompt }];
      if (typeof audioRef?.inlineBase64 === "string" && audioRef.inlineBase64.length > 0) {
        parts.push({
          inlineData: {
            mimeType: String(audioRef.mimeType || "audio/mp4"),
            data: audioRef.inlineBase64,
          },
        });
      }

      let response;
      try {
        response = await fetchImpl(endpoint, {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            "x-goog-api-key": apiKey,
          },
          body: JSON.stringify({
            contents: [{ role: "user", parts }],
            generationConfig: {
              temperature: 0.1,
              responseMimeType: "application/json",
            },
          }),
          signal: AbortSignal.timeout(25_000),
        });
      } catch {
        return { suggestions: [], contradictions: [], flaggedSpans, skippedReason: "gemini_network_error" };
      }

      if (response?.status === 429) {
        return { suggestions: [], contradictions: [], flaggedSpans, skippedReason: "gemini_free_tier_rate_limited" };
      }
      if (!response?.ok) {
        return { suggestions: [], contradictions: [], flaggedSpans, skippedReason: "gemini_http_error" };
      }

      const bodyJson = await response.json().catch(() => null);
      const parsed = parseGeminiJsonPayload(bodyJson);
      if (!parsed) {
        return { suggestions: [], contradictions: [], flaggedSpans, skippedReason: "gemini_invalid_json" };
      }

      return {
        suggestions: parsed.suggestions,
        contradictions: parsed.contradictions,
        flaggedSpans,
      };
    },
  };
}
