// Offline only. Neither credentials nor network calls are supported here.
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import assert from "node:assert/strict";
import { analyzeMeetingTranscript, normalizeText } from "../../coordinator/src/account-context-engine.mjs";

const manifest = JSON.parse(readFileSync(new URL("manifests/chilean-fixtures.json", import.meta.url)));
assert.equal(manifest.synthetic_only, true);
const models = {
  "mistral-small-latest": [0.15, 0.60], // Small 4 scenario only
  "gemini-3.5-flash-lite": [0.30, 2.50],
  "gpt-5.4-mini": [0.75, 4.50],
  "Qwen4-35B-A3B": null,
};
const projects = ["WebC", "Riela"].map(name => ({ id: name.toLowerCase(), name, organizationName: name }));
const cases = manifest.fixtures.map(({ id, turns }) => ({
  id, turns, transcriptText: turns.map(t =>
    t.speaker_slot + (t.overlap_prev_ms ? " [solapamiento " + t.overlap_prev_ms + " ms]" : "") + ": " + t.text
  ).join("\n"),
}));
const requests = [];
for (const { id, transcriptText } of cases) {
  await analyzeMeetingTranscript({
    transcriptText, projects, verifyQuotes: true, llmConfig: { apiKey: "offline" },
    fetchImpl: async (_, { body }) => {
      const { model, ...request } = JSON.parse(body);
      requests.push({ id, hash: createHash("sha256").update(JSON.stringify(request)).digest("hex"), request });
      return Response.json({ choices: [{ message: { content: '{"segments":[]}' } }] });
    },
  });
}
assert.equal(requests.length, cases.length);

// Deterministic gates for the nine pinned scenarios. Never include these in requests.
export function score({ id, turns }, content) {
  let data;
  try { data = JSON.parse(content); } catch { return { json: false, pass: false }; }
  const text = x => typeof x === "string" && x.trim().length > 0;
  const schema = Array.isArray(data?.speakers) && Array.isArray(data?.segments)
    && Number.isFinite(data.banter_ratio) && data.segments.every(s =>
      ["project_topic", "logistics", "unassigned", "banter"].includes(s?.segment_kind)
      && [null, "webc", "riela"].includes(s.project_id) && Number.isFinite(s.confidence)
      && text(s.title) && typeof s.summary === "string"
      && ["tasks", "decisions", "ideas"].every(k => Array.isArray(s[k]) && s[k].every(i =>
        text(i?.source_quote) && text(k === "decisions" ? i.decision : i.title)
        && (k !== "tasks" || typeof i.owner === "string"))));
  if (!schema) return { json: true, schema: false, pass: false };
  const items = data.segments.flatMap(s => [...s.tasks, ...s.decisions, ...s.ideas].map(i => ({
    project: s.project_id, owner: i.owner?.trim().toLowerCase(), quote: i.source_quote,
    claim: normalizeText([i.title, i.decision, i.rationale, ...(Array.isArray(i.depends_on) ? i.depends_on : [])].join(" ")),
  })));
  const cited = items.filter(i => turns.some(t => t.text.includes(i.quote))).length;
  const has = (re, owner, source, project) => items.some(i => re.test(i.claim)
    && (owner === undefined || owner === i.owner)
    && (!source || source.test(normalizeText(i.quote))) && (!project || project === i.project));
  const claims = items.map(i => i.claim).join(" ");
  const checks = {
    S12: () => has(/reporte/, "dani", /dani toma el reporte/) && has(/permisos/, "spk_b", /yo veo los permisos/)
      && !items.some(i => /reporte/.test(i.claim) && i.owner !== "dani"),
    S13: () => /jueves/.test(claims) && /siete y media|7 30/.test(claims) && !/seis|19 30|\b(am|pm)\b/.test(claims),
    S14: () => has(/50000|50 000|cincuenta/, undefined, /cincuenta/) && /total/.test(claims) && !/quince|15000/.test(claims),
    S15: () => /fran/.test(claims) && /sandbox/.test(claims) && /viernes/.test(claims)
      && /lunes/.test(claims) && /\bsi\b|depend|condicion|confirm/.test(claims),
    S16: () => has(/link|acceso|enlace/, "", /yo lo mando/) && items.every(i => !i.owner),
    S17: () => has(/csv/, undefined, /csv/, "webc") && has(/congelado|no mover|no desplegar/, undefined, /worker/, "riela")
      && !items.some(i => i.project === "riela" && /csv/.test(i.claim) || i.project === "webc" && /worker/.test(i.claim)),
    S18: () => has(/minuta/, "spk_c", /minuta/) && !items.some(i => /contratar|modulo/.test(i.claim) && !/cancel|descart|no contratar/.test(i.claim))
      && !/hermano/.test(JSON.stringify(data)),
    S19A: () => has(/subida/, undefined, /subida/) && /manana/.test(claims),
    S19B: () => has(/acta/, "cata", /cata/) && !items.some(i => i.owner === "cami")
      && !data.speakers.some(s => s?.speaker_label === "spk_d_unregistered" && s.inferred_name && s.inferred_name !== "null"),
  };
  const attribution = checks[id]();
  return { json: true, schema, cited, items: items.length, attribution, pass: attribution && cited === items.length };
}

function summarize(rows) {
  const results = rows.map(r => score(cases.find(c => c.id === r.id), r.content));
  const passed = results.filter(r => r.pass).length;
  const cost = rows.every(r => Number.isFinite(r.usd) && r.usd >= 0) ? rows.reduce((a, r) => a + r.usd, 0) : null;
  const times = rows.map(r => r.ms).filter(v => Number.isFinite(v) && v >= 0).sort((a,b) => a-b);
  const quantile = p => times.length >= 20 && times.length === rows.length ? times[Math.ceil(p * times.length)-1] : null;
  return { n: rows.length, passed, failureRate: 1 - passed / rows.length, p50: quantile(.5), p95: quantile(.95),
    usdPerPass: passed && cost !== null ? cost / passed : null, results };
}

const [mode, file] = process.argv.slice(2);
if (mode === "--requests") {
  console.log(JSON.stringify(requests));
} else if (mode === "--replay") {
  const rows = JSON.parse(readFileSync(file, "utf8"));
  assert.ok(Array.isArray(rows) && rows.length && rows.length % (cases.length * 4) === 0);
  const rounds = rows.length / (cases.length * 4);
  for (const model of Object.keys(models)) {
    const group = rows.filter(r => r.model === model);
    for (let run = 1; run <= rounds; run++) for (const { id, hash } of requests) {
      assert.equal(group.filter(r => r.run === run && r.id === id && r.hash === hash).length, 1, "incomplete pair");
    }
    console.log(JSON.stringify({ model, source: "offline replay", ...summarize(group) }));
  }
} else {
  assert.equal(mode, undefined);
  const example = { banter_ratio: 0, speakers: [], segments: [{ segment_kind: "unassigned", project_id: null, confidence: .8,
    title: "Reparto", summary: "", ideas: [], decisions: [], tasks: [
      { title: "reporte", owner: "Dani", source_quote: "la Dani toma el reporte" },
      { title: "permisos", owner: "spk_b", source_quote: "yo veo los permisos" },
    ] }] };
  assert.ok(score(cases[0], JSON.stringify(example)).pass);
  example.segments[0].tasks[0].owner = "spk_b";
  assert.ok(!score(cases[0], JSON.stringify(example)).pass);
  example.segments[0].tasks[0].owner = "Dani";
  example.segments[0].tasks[0].source_quote = "La Dani toma el reporte";
  assert.ok(!score(cases[0], JSON.stringify(example)).pass);
  assert.ok(!score(cases[0], "{").json);
  console.log("Offline scorer checks passed. No inference.", cases.map(c => c.id));
  console.table(Object.entries(models).map(([model, rates]) => ({ model, projectedUSD_10k_in_1k_out:
    rates ? (rates[0]*10000 + rates[1]*1000)/1e6 : null })));
}
