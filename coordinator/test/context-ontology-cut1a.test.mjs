import assert from "node:assert/strict";
import test from "node:test";

import {
  analyzeMeetingTranscript,
  applyOntologyPostChecks,
  applyUserCorrection,
  buildCatalogPromptContext,
  classifyChileanCommitment,
  detectSupersedesCandidate,
  ensureContextOntologySchema,
  listMeetingFindings,
  mergeChunkAnalyses,
  persistMeetingAnalysis,
  resolveMeetingFinding,
  verifyQuoteInTranscript,
} from "../src/account-context-engine.mjs";
import "../src/account-context-mcp.mjs";
import { mcpRoute } from "../src/account-mcp.mjs";
import { openAccountDatabase } from "../test-support/account.mjs";

const NOW = "2026-12-15T10:00:00.000Z";
const USER = "user-cut1a";

const CONDITIONAL_PHRASES = [
  "Veámoslo la próxima semana, no te prometo nada",
  "Quedamos en conversar el tema cuando vuelva Pedro",
  "Si sale el presupuesto del cliente, contratamos al diseñador",
  "Ahí te aviso si podemos hacerlo",
  "Depende de lo que diga el cliente",
  "No me comprometo con esa fecha",
  "La fecha está por confirmar con el cliente",
  "Habría que revisar los contratos antes",
  "Ojalá alcancemos a entregar el viernes",
  "Si nos da el tiempo, hacemos la migración",
  "Cuando tengamos los accesos lo montamos",
  "En una de esas lo hacemos el mes que viene",
  "Capaz que lo cerremos con Accurate en enero",
  "No puedo asegurarte que esté listo para el lunes",
  "Eso queda pendiente hasta que responda el banco",
  "Lo hacemos solo si el cliente paga el anticipo",
];
const FIRM_PHRASES = [
  "Ya, dale, cerramos en 500 lucas",
  "Listo, queda zanjado",
  "Hecho, yo mando la propuesta hoy",
  "Ok, quedamos así: el viernes entregamos la demo",
  "Dale, yo me encargo del deploy mañana",
  "Acordado, partimos el lunes con el sprint",
  "Perfecto, te lo mando mañana a primera hora",
  "Ya po, cerramos con el plan anual entonces",
  "No queda nada pendiente, quedó todo cerrado y listo",
];
const REJECTION_PHRASES = [
  "Filo, esa feature no la hacemos",
  "Ni cagando firmamos ese contrato",
  "No me comprometo a nada hasta ver la cotización",
];

const TRANSCRIPT = [
  "Speaker 1: Bueno, hablemos del piloto de Accurate.",
  "Speaker 2: Ya, dale, cerramos en 500 lucas el piloto de Accurate.",
  "Speaker 1: Hecho, yo mando la propuesta hoy.",
  "Speaker 2: Si sale el presupuesto del cliente, contratamos al diseñador.",
  "Speaker 1: Cambiamos el lanzamiento del piloto para el 30 de enero.",
  "Speaker 2: Veámoslo la próxima semana, no te prometo nada.",
].join("\n");

const seg = (over = {}) => ({
  segment_kind: "project_topic",
  project_id: "accurate",
  confidence: 0.92,
  title: "Piloto Accurate",
  summary: "Cierre de piloto",
  clean_excerpt: "- piloto",
  tasks: [],
  decisions: [],
  ideas: [],
  ...over,
});
const analysisOf = (...segments) => mergeChunkAnalyses([{ banter_ratio: 0, speakers: [], segments }], {
  knownProjectIds: new Set(["accurate", "imba"]),
});

async function freshDb(t) {
  const db = openAccountDatabase();
  t.after(() => db.close());
  await db.batch([
    db.prepare("INSERT INTO account_projects(user_id, id, name) VALUES (?, 'accurate', 'Accurate')").bind(USER),
    db.prepare("INSERT INTO account_projects(user_id, id, name) VALUES (?, 'imba', 'Imba')").bind(USER),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'm1', 'Sync', ?, ?, 1, 0, 'x')").bind(USER, NOW, NOW),
  ]);
  return db;
}
const count = async (db, sql, ...args) => (await db.prepare(sql).bind(...args).first()).n;

test("1. condicionales y largas chilenas se clasifican como conditional", () => {
  for (const phrase of CONDITIONAL_PHRASES) {
    assert.equal(classifyChileanCommitment(phrase, phrase).claim_status, "conditional", phrase);
  }
});

test("2. acuerdos firmes con modismos NO se marcan como condicionales", () => {
  for (const phrase of FIRM_PHRASES) {
    const r = classifyChileanCommitment(phrase, phrase);
    assert.equal(r.claim_status, "confirmed", `${phrase} -> ${r.reasons}`);
  }
  assert.equal(classifyChileanCommitment("Ya, dale, cerramos en 500 lucas", "").firm, true);
});

test("3. rechazos e ironía chilena no son compromisos", () => {
  for (const phrase of REJECTION_PHRASES) {
    assert.equal(classifyChileanCommitment(phrase, phrase).claim_status, "conditional", phrase);
  }
});

test("4. el clasificador prefiere la cita literal sobre el título parafraseado", () => {
  assert.equal(classifyChileanCommitment("Revisar pendiente de facturas", "Ya, dale, yo lo reviso mañana").claim_status, "confirmed");
  assert.equal(classifyChileanCommitment("Cerrar contrato", "Depende de legal").claim_status, "conditional");
});

test("5. verificador de cita: exacto, normalizado y fuzzy", () => {
  assert.deepEqual(
    { v: verifyQuoteInTranscript("Hecho, yo mando la propuesta hoy.", TRANSCRIPT).verified, m: verifyQuoteInTranscript("Hecho, yo mando la propuesta hoy.", TRANSCRIPT).method },
    { v: true, m: "exact" },
  );
  assert.equal(verifyQuoteInTranscript("HECHO yo mando la PROPUESTA hoy", TRANSCRIPT).verified, false);
  assert.equal(verifyQuoteInTranscript("Veamoslo la proxima semana no te prometo nada", TRANSCRIPT).verified, false);
  assert.equal(verifyQuoteInTranscript("hecho yo mando la propuesta hoy mismo", TRANSCRIPT).verified, false);
});

test("6. citas alucinadas o vacías no verifican", () => {
  assert.equal(verifyQuoteInTranscript("", TRANSCRIPT).verified, false);
  assert.equal(verifyQuoteInTranscript("Aprobamos el presupuesto de dos millones para Tamango", TRANSCRIPT).verified, false);
  assert.equal(verifyQuoteInTranscript("algo", "").verified, false);
});

test("7. contradicción contra decisión vigente -> supersedes_candidate con id", () => {
  const active = [
    { id: "d-launch", decision: "Lanzamiento del piloto el 15 de enero" },
    { id: "d-stripe", decision: "Usar Stripe para los cobros" },
    { id: "d-budget", decision: "Presupuesto del piloto de 500 lucas" },
  ];
  const a = detectSupersedesCandidate({ decision: "Cambiamos el lanzamiento del piloto para el 30 de enero" }, active);
  assert.equal(a.claim_status, "supersedes_candidate");
  assert.equal(a.supersedes_decision_id, "d-launch");
  const b = detectSupersedesCandidate({ decision: "Ya no usaremos Stripe, vamos con Flow para los cobros" }, active);
  assert.equal(b.supersedes_decision_id, "d-stripe");
  const c = detectSupersedesCandidate({ decision: "El presupuesto del piloto será de 700 lucas" }, active);
  assert.equal(c.supersedes_decision_id, "d-budget");
  assert.equal(detectSupersedesCandidate({ decision: "Contratar un diseñador freelance" }, active).supersedes, false);
});

test("8. persistir contradicción: queda en meeting_findings y NUNCA reemplaza la decisión vigente", async (t) => {
  const db = await freshDb(t);
  await db.prepare("INSERT INTO project_decisions(user_id, id, project_id, decision, decided_at, updated_by) VALUES (?, 'd-launch', 'accurate', 'Lanzamiento del piloto el 15 de enero', ?, 'user:gabriel')").bind(USER, NOW).run();
  const analysis = analysisOf(seg({
    decisions: [{ decision: "Cambiamos el lanzamiento del piloto para el 30 de enero", rationale: "", decided_by: "Equipo", source_quote: "Cambiamos el lanzamiento del piloto para el 30 de enero" }],
  }));
  const saved = await persistMeetingAnalysis(db, USER, "m1", analysis, { now: NOW, transcriptText: TRANSCRIPT });
  assert.equal(saved.decisions_created, 0);
  const row = await db.prepare("SELECT * FROM meeting_findings WHERE user_id=? AND kind='decision'").bind(USER).first();
  assert.equal(row.claim_status, "supersedes_candidate");
  assert.equal(row.supersedes_decision_id, "d-launch");
  assert.equal(row.promoted_entity_id, null);
  assert.equal(await count(db, "SELECT COUNT(*) n FROM project_decisions WHERE user_id=?", USER), 1);
  const dec = await db.prepare("SELECT decision FROM project_decisions WHERE id='d-launch'").first();
  assert.equal(dec.decision, "Lanzamiento del piloto el 15 de enero");
});

test("9. citas alucinadas -> held_unverified, retenidas en capa Reunión", async (t) => {
  const db = await freshDb(t);
  const analysis = analysisOf(seg({
    tasks: [
      { title: "Enviar contrato a Tamango", owner: "JP", source_quote: "Mandemos el contrato firmado a Tamango el martes" },
      { title: "Mandar propuesta Accurate", owner: "JP", source_quote: "Hecho, yo mando la propuesta hoy" },
      { title: "Sin cita alguna para esta tarea", owner: "JP", source_quote: "" },
    ],
  }));
  const saved = await persistMeetingAnalysis(db, USER, "m1", analysis, { now: NOW, transcriptText: TRANSCRIPT });
  assert.equal(saved.tasks_created, 1);
  const held = await db.prepare("SELECT title FROM meeting_findings WHERE claim_status='held_unverified' ORDER BY title").all();
  assert.deepEqual(held.results.map(r => r.title), ["Enviar contrato a Tamango", "Sin cita alguna para esta tarea"]);
  assert.equal(await count(db, "SELECT COUNT(*) n FROM project_tasks WHERE title LIKE '%Tamango%'"), 0);
  assert.equal(await count(db, "SELECT COUNT(*) n FROM meeting_findings WHERE user_id=?", USER), 3);
});

test("10. condicionales se retienen; confirmados verificados se promueven", async (t) => {
  const db = await freshDb(t);
  const analysis = analysisOf(seg({
    tasks: [
      { title: "Contratar diseñador", owner: "JP", source_quote: "Si sale el presupuesto del cliente, contratamos al diseñador" },
      { title: "Mandar propuesta Accurate", owner: "JP", source_quote: "Hecho, yo mando la propuesta hoy" },
    ],
  }));
  const saved = await persistMeetingAnalysis(db, USER, "m1", analysis, { now: NOW, transcriptText: TRANSCRIPT });
  assert.equal(saved.tasks_created, 1);
  const cond = await db.prepare("SELECT claim_status, quote_verified FROM meeting_findings WHERE title='Contratar diseñador'").first();
  assert.deepEqual({ ...cond }, { claim_status: "conditional", quote_verified: 1 });
  const promoted = await db.prepare("SELECT promoted_entity_id FROM meeting_findings WHERE title='Mandar propuesta Accurate'").first();
  assert.ok(promoted.promoted_entity_id);
});

test("11. enrutamiento de baja confianza: findings sí, proyecto no", async (t) => {
  const db = await freshDb(t);
  const analysis = analysisOf(seg({
    confidence: 0.5,
    tasks: [{ title: "Mandar propuesta Accurate", owner: "JP", source_quote: "Hecho, yo mando la propuesta hoy" }],
  }));
  const saved = await persistMeetingAnalysis(db, USER, "m1", analysis, { now: NOW, transcriptText: TRANSCRIPT });
  assert.equal(saved.tasks_created, 0);
  assert.equal(await count(db, "SELECT COUNT(*) n FROM meeting_findings WHERE user_id=?", USER), 1);
});

test("12. reanálisis tras edición humana preserva segmento, tarea, decisión e idea al 100%", async (t) => {
  const db = await freshDb(t);
  const first = analysisOf(seg({
    tasks: [{ title: "Mandar propuesta Accurate", owner: "JP", source_quote: "Hecho, yo mando la propuesta hoy" }],
    decisions: [{ decision: "Cerrar el piloto en 500 lucas", rationale: "", decided_by: "Equipo", source_quote: "Ya, dale, cerramos en 500 lucas el piloto" }],
    ideas: [{ title: "Dashboard de métricas piloto", notes: "n", source_quote: "Hecho, yo mando la propuesta hoy" }],
  }));
  await persistMeetingAnalysis(db, USER, "m1", first, { now: NOW, transcriptText: TRANSCRIPT });
  assert.equal(await count(db, "SELECT COUNT(*) n FROM project_tasks"), 1);
  assert.equal(await count(db, "SELECT COUNT(*) n FROM project_decisions"), 1);
  assert.equal(await count(db, "SELECT COUNT(*) n FROM project_ideas"), 1);

  await db.batch([
    db.prepare("UPDATE meeting_topic_segments SET routing_status='user_confirmed', project_id='imba', title='Título humano' WHERE user_id=? AND id='seg_m1_0'").bind(USER),
    db.prepare("UPDATE project_tasks SET title='Tarea editada por Gabriel', updated_by='user:gabriel' WHERE user_id=?").bind(USER),
    db.prepare("UPDATE project_decisions SET decision='Decisión editada a mano', updated_by='mcp:claude-code' WHERE user_id=?").bind(USER),
    db.prepare("UPDATE project_ideas SET title='Idea editada a mano', updated_by='user:gabriel' WHERE user_id=?").bind(USER),
  ]);

  const second = analysisOf(seg({
    title: "Otro título del LLM",
    tasks: [{ title: "Preparar documento distinto del piloto", owner: "JP", source_quote: "Hecho, yo mando la propuesta hoy" }],
    decisions: [{ decision: "Cerrar el piloto en 900 lucas", rationale: "", decided_by: "Equipo", source_quote: "Ya, dale, cerramos en 500 lucas el piloto" }],
    ideas: [{ title: "Un asistente conversacional", notes: "n", source_quote: "Hecho, yo mando la propuesta hoy" }],
  }));
  await persistMeetingAnalysis(db, USER, "m1", second, { now: "2026-12-16T10:00:00.000Z", transcriptText: TRANSCRIPT });

  const segRow = await db.prepare("SELECT title, project_id, routing_status FROM meeting_topic_segments WHERE user_id=? AND meeting_id='m1'").bind(USER).all();
  assert.equal(segRow.results.length, 1);
  assert.deepEqual({ ...segRow.results[0] }, { title: "Título humano", project_id: "imba", routing_status: "user_confirmed" });
  assert.equal((await db.prepare("SELECT title FROM project_tasks").first()).title, "Tarea editada por Gabriel");
  assert.equal((await db.prepare("SELECT decision FROM project_decisions").first()).decision, "Decisión editada a mano");
  assert.equal((await db.prepare("SELECT title FROM project_ideas").first()).title, "Idea editada a mano");
  const findingProjects = (await db.prepare("SELECT DISTINCT project_id FROM meeting_findings WHERE user_id=? AND meeting_id='m1'").bind(USER).all()).results.map(r => r.project_id);
  assert.deepEqual(findingProjects, ["imba"]);
});

test("13. el motor sí puede refrescar sus propias filas (updated_by del motor)", async (t) => {
  const db = await freshDb(t);
  const mk = title => analysisOf(seg({ tasks: [{ title, owner: "JP", source_quote: "Hecho, yo mando la propuesta hoy" }] }));
  await persistMeetingAnalysis(db, USER, "m1", mk("Mandar propuesta Accurate"), { now: NOW, transcriptText: TRANSCRIPT });
  await persistMeetingAnalysis(db, USER, "m1", mk("Armar presentación final del piloto"), { now: NOW, transcriptText: TRANSCRIPT });
  assert.equal((await db.prepare("SELECT title FROM project_tasks").first()).title, "Armar presentación final del piloto");
});

test("14. grounding multi-proyecto: estado vigente compacto de todos los proyectos", () => {
  const projects = [
    { id: "accurate", name: "Accurate" },
    { id: "imba", name: "Imba" },
    { id: "tamango", name: "Tamango" },
  ];
  const decisions = Array.from({ length: 12 }, (_, i) => ({ id: `d${i + 1}`, decision: `Decisión vigente número ${i + 1} ${"x".repeat(120)}` }));
  const tasks = Array.from({ length: 12 }, (_, i) => ({ id: `t${i + 1}`, title: `Tarea abierta ${i + 1} ${"y".repeat(90)}`, status: "open" }));
  const ctx = buildCatalogPromptContext(projects, [], {
    accurate: { decisions, tasks },
    imba: { decisions: [{ id: "i1", decision: "Facturar por horas" }], tasks: [] },
    tamango: { decisions: [], tasks: [{ id: "tm1", title: "Cotizar ecommerce", status: "open" }] },
  });
  assert.match(ctx, /<catalog>/);
  assert.match(ctx, /<active_state>/);
  assert.match(ctx, /\[DEC:i1\] Facturar por horas/);
  assert.match(ctx, /\[TASK:tm1\] Cotizar ecommerce \[open\]/);
  const line = ctx.split("\n").find(l => l.startsWith('- id="accurate" | [DEC:'));
  assert.ok(line.length <= 800 + 40, `cap por proyecto: ${line.length}`);
  assert.doesNotMatch(ctx, /número 9 /);
});

test("15. buildCatalogPromptContext es retrocompatible sin activeProjectStates", () => {
  const ctx = buildCatalogPromptContext([{ id: "imba", name: "Imba" }], []);
  assert.doesNotMatch(ctx, /<active_state>/);
  assert.match(ctx, /<catalog>/);
  assert.match(ctx, /Proyectos conocidos/);
});

test("16. analyzeMeetingTranscript inyecta el estado vigente en una sola pasada (1 llamada LLM)", async () => {
  const prompts = [];
  const fetchImpl = async (_url, init) => {
    prompts.push(JSON.parse(init.body).messages[1].content);
    return new Response(JSON.stringify({
      choices: [{ message: { content: JSON.stringify({ banter_ratio: 0, speakers: [], segments: [] }) } }],
    }), { status: 200 });
  };
  await analyzeMeetingTranscript({
    meeting: { title: "x" },
    transcriptText: TRANSCRIPT,
    projects: [{ id: "accurate", name: "Accurate" }, { id: "imba", name: "Imba" }],
    activeProjectStates: { accurate: { decisions: [{ id: "d1", decision: "Piloto en enero" }] }, imba: { tasks: [{ title: "Cerrar horas", status: "open" }] } },
    llmConfig: { apiKey: "k" },
    fetchImpl,
  });
  assert.equal(prompts.length, 1);
  assert.match(prompts[0], /Piloto en enero/);
  assert.match(prompts[0], /Cerrar horas/);
});

test("17. ensureContextOntologySchema migra DDL antiguo de forma idempotente", async (t) => {
  const { DatabaseSync } = await import("node:sqlite");
  const raw = new DatabaseSync(":memory:");
  raw.exec("CREATE TABLE project_tasks(user_id TEXT, id TEXT, title TEXT, updated_by TEXT DEFAULT 'halle_ai'); CREATE TABLE project_decisions(user_id TEXT, id TEXT, decision TEXT)");
  const db = {
    prepare: (sql) => ({ bind: () => ({}), all: async () => ({ results: raw.prepare(sql).all() }), run: async () => raw.prepare(sql).run() }),
  };
  t.after(() => raw.close());
  const caps = await ensureContextOntologySchema(db);
  assert.equal(caps.ok, true);
  const cols = raw.prepare("PRAGMA table_info(project_tasks)").all().map(c => c.name);
  for (const c of ["claim_status", "promoted_for_console", "task_revision", "execution_state", "provider_state", "execution_evidence_json", "origin_kind"]) assert.ok(cols.includes(c), c);
  assert.ok(raw.prepare("SELECT name FROM sqlite_master WHERE name='meeting_findings'").get());
  assert.equal((await ensureContextOntologySchema(db)).ok, true);
});

test("18. el esquema completo expone meeting_findings y columnas nuevas", async (t) => {
  const db = openAccountDatabase();
  t.after(() => db.close());
  const names = async table => (await db.prepare(`PRAGMA table_info(${table})`).all()).results.map(c => c.name);
  for (const c of ["id", "user_id", "meeting_id", "segment_id", "project_id", "kind", "title", "detail_text", "source_quote", "quote_verified", "claim_status", "routing_confidence", "supersedes_decision_id", "promoted_entity_id", "payload_json", "created_at", "updated_at"]) {
    assert.ok((await names("meeting_findings")).includes(c), c);
  }
  for (const c of ["source_quote", "claim_status", "supersedes_decision_id", "updated_by", "updated_at"]) assert.ok((await names("project_decisions")).includes(c), c);
});

test("19. sin transcriptText ni claim_status el comportamiento legado se mantiene", async (t) => {
  const db = await freshDb(t);
  const analysis = analysisOf(seg({ tasks: [{ title: "Tarea legado sin cita", owner: "JP", source_quote: "" }] }));
  const saved = await persistMeetingAnalysis(db, USER, "m1", analysis, { now: NOW });
  assert.equal(saved.tasks_created, 1);
  assert.equal(await count(db, "SELECT COUNT(*) n FROM meeting_findings"), 1);
});

test("20. métricas sintéticas: latencia CPU, falsos compromisos, confirmed sin cita, falsos negativos", () => {
  const cases = [
    ...CONDITIONAL_PHRASES.map(p => ({ q: p, want: "conditional" })),
    ...REJECTION_PHRASES.map(p => ({ q: p, want: "conditional" })),
    ...FIRM_PHRASES.map(p => ({ q: p, want: "confirmed" })),
  ];
  const t0 = performance.now();
  let falseCommit = 0; let falseNeg = 0; let firmTotal = 0; let condTotal = 0;
  for (const c of cases) {
    const got = classifyChileanCommitment(c.q, c.q).claim_status;
    if (c.want === "conditional") { condTotal++; if (got !== "conditional") falseCommit++; }
    else { firmTotal++; if (got !== "confirmed") falseNeg++; }
  }
  const perCase = (performance.now() - t0) / cases.length;
  const falseCommitRate = falseCommit / condTotal; // conditional treated as firm
  const falseNegRate = falseNeg / firmTotal; // firm flagged as conditional
  // Quote-less / hallucinated candidates must never end up confirmed.
  const analysis = analysisOf(seg({
    tasks: [
      { title: "Tarea sin cita uno", source_quote: "" },
      { title: "Tarea con cita inventada", source_quote: "Frase que jamás se dijo en la reunión de hoy" },
      { title: "Tarea con cita real", source_quote: "Hecho, yo mando la propuesta hoy" },
    ],
  }));
  const tc0 = performance.now();
  applyOntologyPostChecks(analysis, { transcriptText: TRANSCRIPT });
  const checkMs = performance.now() - tc0;
  const confirmedWithoutQuote = analysis.segments[0].tasks.filter(x => x.claim_status === "confirmed" && !x.quote_verified).length;
  console.log(`# metrics: cases=${cases.length} per_case_ms=${perCase.toFixed(4)} postcheck_ms=${checkMs.toFixed(3)} false_commitment=${(falseCommitRate * 100).toFixed(1)}% false_negative=${(falseNegRate * 100).toFixed(1)}% confirmed_without_verified_quote=${confirmedWithoutQuote}`);
  assert.ok(perCase < 10);
  assert.ok(checkMs < 10);
  assert.ok(falseCommitRate < 0.10, `falsos compromisos ${falseCommitRate}`);
  assert.equal(confirmedWithoutQuote, 0);
  assert.ok(falseNegRate < 0.15, `falsos negativos ${falseNegRate}`);
});

// ---------------------------------------------------------------------------
// Adversarial Chilean cases (not used to tune the lists above).
// ---------------------------------------------------------------------------

test("21. adversarial: acuerdo con condición al final sigue siendo condicional", () => {
  assert.equal(classifyChileanCommitment("", "Ya, dale, lo cerramos el viernes, pero solo si el cliente manda el anticipo").claim_status, "conditional");
  assert.equal(classifyChileanCommitment("", "Listo, lo entregamos el lunes, depende de que llegue el diseño").claim_status, "conditional");
});

test("22. adversarial: ironía informal / negativa seca no es compromiso", () => {
  assert.equal(classifyChileanCommitment("", "Ya po, filo, hazlo tú si quieres").claim_status, "conditional");
  assert.equal(classifyChileanCommitment("", "Sí, claro, ni cagando lo vamos a tener listo para el lunes").claim_status, "conditional");
});

test("23. adversarial: doble negación firme no se marca condicional", () => {
  const r = classifyChileanCommitment("", "No es que no lo vayamos a hacer, lo hacemos el lunes, quedamos así");
  assert.equal(r.claim_status, "confirmed", String(r.reasons));
  assert.equal(classifyChileanCommitment("", "No hay nada pendiente, quedó listo").claim_status, "confirmed");
});

test("24. adversarial: cita parcialmente parafraseada no verifica; una distinta no", () => {
  assert.equal(verifyQuoteInTranscript("cerramos en 500 lucas el piloto de Accurate, dale", TRANSCRIPT).verified, false);
  assert.equal(verifyQuoteInTranscript("cerramos en 900 lucas el piloto de Tamango con descuento", TRANSCRIPT).verified, false);
});

// ---------------------------------------------------------------------------
// MCP list_meeting_segments authorization hygiene.
// ---------------------------------------------------------------------------

async function mcpFixture(t) {
  const { createHash } = await import("node:crypto");
  const db = openAccountDatabase();
  t.after(() => db.close());
  const tokens = {};
  const mkToken = async (userId, letter) => {
    const secret = `halle_at_${letter.repeat(43)}`;
    tokens[userId] = secret;
    await db.prepare("INSERT INTO account_agent_tokens(token_id, token_digest, user_id, label, created_at) VALUES (?, ?, ?, 'claude-code', ?)")
      .bind(`tok-${userId}`, createHash("sha256").update(secret).digest("base64url"), userId, Date.now()).run();
  };
  await mkToken("owner", "P"); await mkToken("outsider", "Q"); await mkToken("revoked", "R"); await mkToken("member", "S");
  await db.batch([
    db.prepare("INSERT INTO account_projects(user_id, id, name) VALUES ('owner', 'secret', 'Secret')"),
    db.prepare("INSERT INTO account_projects(user_id, id, name) VALUES ('owner', 'other', 'Other')"),
    db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES ('owner', 'mo', 'M', ?, ?, 1, 0, 'x')").bind(NOW, NOW),
    ...[["secret", 0], ["other", 1]].map(([pid, ord]) =>
      db.prepare("INSERT INTO meeting_topic_segments(user_id, id, meeting_id, ordinal, segment_kind, project_id, confidence, routing_status, title, updated_at) VALUES ('owner', ?, 'mo', ?, 'project_topic', ?, 0.9, 'auto_assigned', ?, ?)").bind(`s-${pid}`, ord, pid, `Seg ${pid}`, NOW)),
    ...["revoked", "member"].map(u => db.prepare("INSERT INTO account_meetings(user_id, id, title, start_at, end_at, revision, deleted, last_mutation) VALUES (?, 'mo', 'M', ?, ?, 1, 0, 'x')").bind(u, NOW, NOW)),
    db.prepare("INSERT INTO imba_project_memberships(user_id, project_id, member_user_id, member_email, role, status, updated_at, revoked_at) VALUES ('owner', 'secret', 'revoked', 'r@x.cl', 'member', 'revoked', ?, ?)").bind(NOW, NOW),
    db.prepare("INSERT INTO imba_project_memberships(user_id, project_id, member_user_id, member_email, role, status, updated_at) VALUES ('owner', 'secret', 'member', 'm@x.cl', 'member', 'active', ?)").bind(NOW),
    db.prepare("INSERT INTO imba_shared_meetings(owner_user_id, project_id, meeting_id, recording_id, summary_md, shared_at, updated_at) VALUES ('owner', 'secret', 'mo', 'rec-mo', 'Shared summary', ?, ?)").bind(NOW, NOW),
  ]);
  const call = async (userId, args) => {
    const env = {
      ACCOUNT_DB: db, ACCOUNT_AUTH_SECRET: "synthetic-secret-long-enough-for-auth-check", ACCOUNT_RELAXED_LIMITS: "yes",
      ACCOUNT_PUBLIC_ORIGIN: "https://halle.test", ACCOUNT_MCP: "on", ACCOUNT_CONTEXT_MCP: "on",
    };
    const res = await mcpRoute(new Request("https://halle.test/mcp", {
      method: "POST",
      headers: { Authorization: `Bearer ${tokens[userId]}`, "Content-Type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "list_meeting_segments", arguments: args } }),
    }), env);
    assert.equal(res.status, 200);
    const body = await res.json();
    if (!body.result) throw new Error(JSON.stringify(body));
    return body.result;
  };
  return { db, call };
}

test("25. MCP: outsider con project_id ajeno -> denegado sin filtrar segmentos", async (t) => {
  const { call } = await mcpFixture(t);
  const r = await call("outsider", { meetingId: "mo", project_id: "secret" });
  assert.equal(r.isError, true);
  assert.doesNotMatch(r.content[0].text, /Seg secret/);
});

test("26. MCP: miembro revocado -> denegado", async (t) => {
  const { call } = await mcpFixture(t);
  const r = await call("revoked", { meetingId: "mo", project_id: "secret" });
  assert.equal(r.isError, true);
  assert.match(r.content[0].text, /Forbidden|not found/i);
});

test("27. MCP: miembro activo autorizado y dueño solo ven segmentos de proyectos autorizados", async (t) => {
  const { call } = await mcpFixture(t);
  const member = await call("member", { meetingId: "mo", project_id: "secret" });
  assert.notEqual(member.isError, true);
  assert.deepEqual(JSON.parse(member.content[0].text).segments.map(x => x.project_id), ["secret"]);
  const memberDenied = await call("member", { meetingId: "mo", project_id: "other" });
  assert.equal(memberDenied.isError, true);
  assert.doesNotMatch(memberDenied.content[0].text, /Seg other/);
  const owner = await call("owner", { meetingId: "mo", project_id: "secret" });
  assert.deepEqual(JSON.parse(owner.content[0].text).segments.map(x => x.project_id), ["secret"]);
  const all = await call("owner", { meetingId: "mo" });
  assert.equal(JSON.parse(all.content[0].text).segments.length, 2);
});

// ---------------------------------------------------------------------------
// Meeting findings review loop: listMeetingFindings & resolveMeetingFinding
// ---------------------------------------------------------------------------

test("28. listMeetingFindings devuelve solo pendientes ordenados y segmentos needs_review", async (t) => {
  const db = await freshDb(t);
  const analysis = analysisOf(
    seg({
      tasks: [
        { title: "Mandar propuesta Accurate", owner: "JP", source_quote: "Hecho, yo mando la propuesta hoy" },
        { title: "Contratar diseñador", owner: "JP", source_quote: "Si sale el presupuesto del cliente, contratamos al diseñador" },
        { title: "Sin cita verificada", owner: "JP", source_quote: "Frase inventada que no existe" },
      ],
    }),
    seg({
      project_id: "imba",
      confidence: 0.5,
      title: "Tema ambiguo",
      tasks: [],
      decisions: [],
      ideas: [],
    }),
  );
  await persistMeetingAnalysis(db, USER, "m1", analysis, { now: NOW, transcriptText: TRANSCRIPT });

  const pending = await listMeetingFindings(db, USER, "m1");
  assert.equal(pending.meetingId, "m1");
  assert.equal(pending.pendingCount, 2);
  assert.deepEqual(pending.findings.map(f => f.claim_status).sort(), ["conditional", "held_unverified"]);
  assert.equal(pending.segmentsNeedingReview.length, 1);
  assert.equal(pending.segmentsNeedingReview[0].title, "Tema ambiguo");

  const all = await listMeetingFindings(db, USER, "m1", { includeResolved: true });
  assert.equal(all.findings.length, 3);
  assert.equal(all.pendingCount, 2);
});

test("29. resolveMeetingFinding: confirm decisión, supersedes_candidate atómico, tarea, idea y dismiss", async (t) => {
  const db = await freshDb(t);
  await db.prepare(
    "INSERT INTO project_decisions(user_id, id, project_id, decision, decided_at, claim_status, updated_by) VALUES (?, 'd-launch', 'accurate', 'Lanzamiento del piloto el 15 de enero', ?, 'confirmed', 'user:gabriel')"
  ).bind(USER, NOW).run();

  const analysis = analysisOf(seg({
    decisions: [
      { decision: "Cambiamos el lanzamiento del piloto para el 30 de enero", rationale: "Ajuste cliente", decided_by: "Equipo", source_quote: "Cambiamos el lanzamiento del piloto para el 30 de enero" },
      { decision: "Evaluar contrato anual", rationale: "Opcional", decided_by: "Equipo", source_quote: "Veámoslo la próxima semana, no te prometo nada" },
    ],
    tasks: [
      { title: "Contratar diseñador", owner: "JP", priority: "high", source_quote: "Si sale el presupuesto del cliente, contratamos al diseñador" },
      { title: "Tarea alucinada", owner: "JP", source_quote: "No está en la transcripción" },
    ],
    ideas: [
      { title: "Idea no verificada", notes: "Explorar más adelante", source_quote: "Cita inventada para idea" },
    ],
  }));
  await persistMeetingAnalysis(db, USER, "m1", analysis, { now: NOW, transcriptText: TRANSCRIPT });

  const listed = await listMeetingFindings(db, USER, "m1");
  assert.equal(listed.pendingCount, 5);
  const byTitle = new Map(listed.findings.map(f => [f.title, f]));

  // 1. Confirm supersedes_candidate -> creates new confirmed decision AND atomically marks old as superseded
  const supFinding = byTitle.get("Cambiamos el lanzamiento del piloto para el 30 de enero");
  assert.equal(supFinding.claim_status, "supersedes_candidate");
  const supRes = await resolveMeetingFinding(db, USER, "m1", supFinding.id, { action: "confirm", actorName: "gabriel", now: "2026-12-16T10:00:00.000Z" });
  assert.equal(supRes.ok, true);
  assert.ok(supRes.promotedEntityId);
  assert.equal(supRes.finding.claim_status, "confirmed");
  const oldDec = await db.prepare("SELECT claim_status, updated_by FROM project_decisions WHERE user_id=? AND id='d-launch'").bind(USER).first();
  assert.equal(oldDec.claim_status, "superseded");
  assert.equal(oldDec.updated_by, "user:gabriel");
  const newDec = await db.prepare("SELECT claim_status, supersedes_decision_id, source_quote, updated_by FROM project_decisions WHERE user_id=? AND id=?").bind(USER, supRes.promotedEntityId).first();
  assert.equal(newDec.claim_status, "confirmed");
  assert.equal(newDec.supersedes_decision_id, "d-launch");
  assert.equal(newDec.source_quote, "Cambiamos el lanzamiento del piloto para el 30 de enero");
  assert.equal(newDec.updated_by, "user:gabriel");

  // 2. Confirm normal decision
  const normDecFinding = byTitle.get("Evaluar contrato anual");
  const normDecRes = await resolveMeetingFinding(db, USER, "m1", normDecFinding.id, { action: "confirm", actorName: "gabriel" });
  assert.equal(normDecRes.ok, true);
  const normDecRow = await db.prepare("SELECT claim_status, updated_by FROM project_decisions WHERE user_id=? AND id=?").bind(USER, normDecRes.promotedEntityId).first();
  assert.equal(normDecRow.claim_status, "confirmed");
  assert.equal(normDecRow.updated_by, "user:gabriel");

  // 3. Confirm task -> promoted with origin_kind='meeting', claim_status='confirmed', updated_by='user:gabriel'
  const taskFinding = byTitle.get("Contratar diseñador");
  const taskRes = await resolveMeetingFinding(db, USER, "m1", taskFinding.id, { action: "confirm", actorName: "gabriel" });
  assert.equal(taskRes.ok, true);
  const taskRow = await db.prepare("SELECT claim_status, origin_kind, source_quote, updated_by, priority FROM project_tasks WHERE user_id=? AND id=?").bind(USER, taskRes.promotedEntityId).first();
  assert.equal(taskRow.claim_status, "confirmed");
  assert.equal(taskRow.origin_kind, "meeting");
  assert.equal(taskRow.updated_by, "user:gabriel");
  assert.equal(taskRow.priority, "high");
  assert.match(taskRow.source_quote, /presupuesto del cliente/);

  // 4. Confirm idea -> promoted to project_ideas
  const ideaFinding = byTitle.get("Idea no verificada");
  const ideaRes = await resolveMeetingFinding(db, USER, "m1", ideaFinding.id, { action: "confirm", actorName: "gabriel" });
  assert.equal(ideaRes.ok, true);
  const ideaRow = await db.prepare("SELECT title, updated_by FROM project_ideas WHERE user_id=? AND id=?").bind(USER, ideaRes.promotedEntityId).first();
  assert.equal(ideaRow.title, "Idea no verificada");
  assert.equal(ideaRow.updated_by, "user:gabriel");

  // 5. Dismiss hallucinated task
  const dismissFinding = byTitle.get("Tarea alucinada");
  const dismissRes = await resolveMeetingFinding(db, USER, "m1", dismissFinding.id, { action: "dismiss", actorName: "gabriel" });
  assert.equal(dismissRes.ok, true);
  assert.equal(dismissRes.promotedEntityId, null);
  assert.equal(dismissRes.finding.claim_status, "dismissed");

  const afterList = await listMeetingFindings(db, USER, "m1");
  assert.equal(afterList.pendingCount, 0);
  const auditCount = await count(db, "SELECT COUNT(*) n FROM context_mutation_audit WHERE user_id=? AND entity_type='meeting_finding'", USER);
  assert.equal(auditCount, 5);
});

test("30. resolveMeetingFinding valida 404 y 400 project_required", async (t) => {
  const db = await freshDb(t);
  await ensureContextOntologySchema(db);
  await db.prepare(
    "INSERT INTO meeting_findings(id, user_id, meeting_id, project_id, kind, title, claim_status, created_at, updated_at) VALUES ('f-noproj', ?, 'm1', NULL, 'task', 'Sin proyecto', 'conditional', ?, ?)"
  ).bind(USER, NOW, NOW).run();

  const missing = await resolveMeetingFinding(db, USER, "m1", "does-not-exist", { action: "confirm" });
  assert.equal(missing.ok, false);
  assert.equal(missing.status, 404);

  const wrongUser = await resolveMeetingFinding(db, "other-user", "m1", "f-noproj", { action: "dismiss" });
  assert.equal(wrongUser.ok, false);
  assert.equal(wrongUser.status, 404);

  const noProj = await resolveMeetingFinding(db, USER, "m1", "f-noproj", { action: "confirm" });
  assert.equal(noProj.ok, false);
  assert.equal(noProj.status, 400);
  assert.equal(noProj.error, "project_required");

  // Providing projectId succeeds
  const withProj = await resolveMeetingFinding(db, USER, "m1", "f-noproj", { action: "confirm", projectId: "imba", actorName: "gabriel" });
  assert.equal(withProj.ok, true);
  assert.equal(withProj.finding.project_id, "imba");
});

test("31. producción D1: ensureContextOntologySchema reconstruye atómicamente CHECK sin 'dismissed' preservando filas e índices", async (t) => {
  const db = openAccountDatabase(":memory:");
  t.after(() => db.close());

  // Simulate production D1 where upgrades/context-ontology-console-bridge.sql ran BEFORE 'dismissed' was added to CHECK.
  await db.exec(`
    DROP TABLE IF EXISTS meeting_findings;
    CREATE TABLE meeting_findings (
      id TEXT NOT NULL, user_id TEXT NOT NULL, meeting_id TEXT NOT NULL, segment_id TEXT, project_id TEXT,
      kind TEXT NOT NULL CHECK (kind IN ('decision', 'task', 'idea')),
      title TEXT NOT NULL DEFAULT '', detail_text TEXT NOT NULL DEFAULT '', source_quote TEXT NOT NULL DEFAULT '',
      quote_verified INTEGER NOT NULL DEFAULT 0,
      claim_status TEXT NOT NULL DEFAULT 'confirmed'
        CHECK (claim_status IN ('confirmed', 'conditional', 'held_unverified', 'supersedes_candidate')),
      routing_confidence REAL, supersedes_decision_id TEXT, promoted_entity_id TEXT, payload_json TEXT,
      created_at TEXT NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY (user_id, id)
    );
    CREATE INDEX idx_meeting_findings_meeting ON meeting_findings(user_id, meeting_id);
    CREATE INDEX idx_meeting_findings_project_claim ON meeting_findings(user_id, project_id, claim_status);
  `);
  await db.batch([
    db.prepare("INSERT INTO meeting_findings(id, user_id, meeting_id, project_id, kind, title, source_quote, quote_verified, claim_status, created_at, updated_at) VALUES ('f-keep', ?, 'm1', 'accurate', 'task', 'Existente confirmada', 'cita 1', 1, 'confirmed', ?, ?)").bind(USER, NOW, NOW),
    db.prepare("INSERT INTO meeting_findings(id, user_id, meeting_id, project_id, kind, title, source_quote, quote_verified, claim_status, created_at, updated_at) VALUES ('f-dismiss', ?, 'm1', 'accurate', 'task', 'Hallazgo a descartar', '', 0, 'held_unverified', ?, ?)").bind(USER, NOW, NOW),
  ]);

  // Sanity check: before migration, 'dismissed' violates the legacy CHECK constraint.
  await assert.rejects(
    db.prepare("UPDATE meeting_findings SET claim_status='dismissed' WHERE user_id=? AND id='f-dismiss'").bind(USER).run(),
    /CHECK constraint failed/i,
  );

  // Calling resolveMeetingFinding triggers ensureContextOntologySchema -> atomic rebuild + dismiss succeeds!
  const dis = await resolveMeetingFinding(db, USER, "m1", "f-dismiss", { action: "dismiss", actorName: "gabriel", now: NOW });
  assert.equal(dis.ok, true);
  assert.equal(dis.finding.claim_status, "dismissed");

  // All pre-existing rows preserved, indexes intact, sqlite_master now includes 'dismissed', no leftover __v2 table.
  const rows = (await db.prepare("SELECT id, claim_status FROM meeting_findings WHERE user_id=? ORDER BY id").bind(USER).all()).results;
  assert.deepEqual(rows.map(r => ({ id: r.id, claim_status: r.claim_status })), [
    { id: "f-dismiss", claim_status: "dismissed" },
    { id: "f-keep", claim_status: "confirmed" },
  ]);
  const mfSql = (await db.prepare("SELECT sql FROM sqlite_master WHERE type='table' AND name='meeting_findings'").first()).sql;
  assert.match(mfSql, /'dismissed'/);
  const leftover = await db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name='meeting_findings__v2'").first();
  assert.equal(leftover, null);
  const indexes = new Set((await db.prepare("SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='meeting_findings'").all()).results.map(r => r.name));
  assert.ok(indexes.has("idx_meeting_findings_meeting"));
  assert.ok(indexes.has("idx_meeting_findings_project_claim"));

  // Also verify real D1-style lazy-prepare db.batch atomic transaction path!
  const { DatabaseSync } = await import("node:sqlite");
  const raw = new DatabaseSync(":memory:");
  t.after(() => raw.close());
  raw.exec(`
    CREATE TABLE project_tasks(user_id TEXT, id TEXT, title TEXT, updated_by TEXT DEFAULT 'halle_ai');
    CREATE TABLE project_decisions(user_id TEXT, id TEXT, decision TEXT);
    CREATE TABLE meeting_findings (
      id TEXT NOT NULL, user_id TEXT NOT NULL, meeting_id TEXT NOT NULL, segment_id TEXT, project_id TEXT,
      kind TEXT NOT NULL CHECK (kind IN ('decision', 'task', 'idea')),
      title TEXT NOT NULL DEFAULT '', detail_text TEXT NOT NULL DEFAULT '', source_quote TEXT NOT NULL DEFAULT '',
      quote_verified INTEGER NOT NULL DEFAULT 0,
      claim_status TEXT NOT NULL DEFAULT 'confirmed'
        CHECK (claim_status IN ('confirmed', 'conditional', 'held_unverified', 'supersedes_candidate')),
      routing_confidence REAL, supersedes_decision_id TEXT, promoted_entity_id TEXT, payload_json TEXT,
      created_at TEXT NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY (user_id, id)
    );
    INSERT INTO meeting_findings(id, user_id, meeting_id, project_id, kind, title, created_at, updated_at)
      VALUES ('f-d1', 'u1', 'm1', 'p1', 'task', 'Preserved row', '${NOW}', '${NOW}');
  `);
  let batchCalled = false;
  const lazyD1 = {
    prepare: (sql) => ({
      sql,
      run: async () => raw.prepare(sql).run(),
      all: async () => ({ results: raw.prepare(sql).all() }),
    }),
    batch: async (stmts) => {
      batchCalled = true;
      raw.exec("BEGIN");
      try {
        for (const s of stmts) raw.prepare(s.sql).run();
        raw.exec("COMMIT");
      } catch (e) {
        raw.exec("ROLLBACK");
        throw e;
      }
    },
  };
  const caps = await ensureContextOntologySchema(lazyD1);
  assert.deepEqual(caps, { ok: true, findings: true });
  assert.equal(batchCalled, true);
  raw.prepare("UPDATE meeting_findings SET claim_status='dismissed' WHERE id='f-d1'").run();
  assert.equal(raw.prepare("SELECT claim_status FROM meeting_findings WHERE id='f-d1'").get().claim_status, "dismissed");
});

test("32. Unclassified (project_id NULL) cuenta held_back y applyUserCorrection propaga project_id a meeting_findings", async (t) => {
  const db = await freshDb(t);
  const analysis = analysisOf(seg({
    project_id: null,
    confidence: 0.55,
    title: "Llamada SIMUC sin clasificar",
    tasks: [
      { title: "Contratar diseñador", owner: "JP", source_quote: "Si sale el presupuesto del cliente, contratamos al diseñador" },
    ],
  }));
  const saved = await persistMeetingAnalysis(db, USER, "m1", analysis, { now: NOW, transcriptText: TRANSCRIPT });
  assert.equal(saved.held_back, 1);
  assert.equal(saved.findings_saved, 1);

  const before = await listMeetingFindings(db, USER, "m1");
  assert.equal(before.pendingCount, 1);
  assert.equal(before.findings[0].project_id, null);
  assert.equal(before.segmentsNeedingReview.length, 1);

  await applyUserCorrection(db, USER, {
    meetingId: "m1",
    segmentIds: [before.segmentsNeedingReview[0].id],
    targetProjectId: "imba",
    now: NOW,
  });

  const after = await listMeetingFindings(db, USER, "m1");
  assert.equal(after.segmentsNeedingReview.length, 0);
  assert.equal(after.findings.length, 1);
  assert.equal(after.findings[0].project_id, "imba");

  // Now 1-click confirm works without passing an explicit projectId override.
  const confirmed = await resolveMeetingFinding(db, USER, "m1", after.findings[0].id, { action: "confirm", actorName: "gabriel", now: NOW });
  assert.equal(confirmed.ok, true);
  assert.equal(confirmed.finding.project_id, "imba");
});

test("literal evidence must originate in its own chunk and cannot skip negation or invent an owner", async () => {
  const transcriptText = "No enviar la minuta.\nDani manda el enlace.\nLa Cata revisa el acta.";
  const tasks = [
    { title: "Enviar la minuta", owner: "Dani", source_quote: "enviar la minuta" },
    { title: "Mandar el enlace", owner: "", source_quote: "Dani manda el enlace" },
    { title: "Revisar el acta", owner: "Cata", source_quote: "La Cata revisa el acta" },
  ];
  let call = 0;
  const result = await analyzeMeetingTranscript({
    transcriptText, projects: [{ id: "accurate", name: "Accurate" }], verifyQuotes: true,
    llmConfig: { apiKey: "test", maxChunkChars: 42, overlapChars: 0 },
    fetchImpl: async () => Response.json({ choices: [{ message: { content: JSON.stringify({
      segments: [seg({ tasks: call++ === 0 ? tasks : [] })],
    }) } }] }),
  });
  const [negated, unknown, wrongChunk] = result.segments[0].tasks;
  assert.equal(negated.claim_status, "conditional");
  assert.equal(unknown.claim_status, "held_unverified");
  assert.equal(wrongChunk.quote_verified, false);
  assert.equal(wrongChunk.source_offset, -1);
});
