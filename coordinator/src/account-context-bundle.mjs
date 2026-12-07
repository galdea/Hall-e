// Deterministic Living Project Bundle Materializer (Phase 2).
// Renders human- and agent-friendly Markdown files per project:
//   - CONTEXT.md
//   - TASKS.md
//   - DECISIONS.md
//   - meetings/YYYY-MM-DD Title.md
// Designed to be consumed identically by humans, Obsidian, Antigravity, Codex, and Claude Code.

export function safeFileName(raw, maxLen = 80) {
  const cleaned = String(raw ?? "Untitled")
    .replace(/[\/\\:*?"<>|]/gu, "-")
    .replace(/\s+/gu, " ")
    .trim()
    .slice(0, maxLen)
    .trim();
  return cleaned || "Untitled";
}

export function renderContextMarkdown({
  project,
  card = {},
  people = [],
  initiatives = [],
  openTasksCount = 0,
  recentDecisions = [],
  recentMeetings = [],
  emailDigests = [],
  generatedAt = new Date().toISOString().slice(0, 10),
}) {
  const lines = [
    `# ${project.name} — Contexto Vivo`,
    "",
    `> Actualizado: \`${generatedAt}\` · Proyecto ID: \`${project.id}\`${project.organizationName ? ` · Organización: **${project.organizationName}**` : ""} · Tareas abiertas: **${openTasksCount}**`,
    "",
    "## Resumen del Proyecto",
    card.summary || "_Sin resumen configurado aún._",
    "",
  ];

  if (card.activeGoals?.length) {
    lines.push("## Objetivos Activos");
    for (const g of card.activeGoals) lines.push(`- ${g}`);
    lines.push("");
  }

  if (initiatives.length) {
    lines.push("## Sub-iniciativas / Eventos Activos");
    for (const tag of initiatives) lines.push(`- \`#${tag}\``);
    lines.push("");
  }

  if (card.keyEntities?.length || card.disambiguationHints) {
    lines.push("## Vocabulario y Señales de Contexto");
    if (card.keyEntities?.length) lines.push(`- **Entidades clave:** ${card.keyEntities.join(", ")}`);
    if (card.disambiguationHints) lines.push(`- **Desambiguación:** ${card.disambiguationHints}`);
    lines.push("");
  }

  if (people.length) {
    lines.push("## Equipo y Roles");
    for (const p of people) {
      lines.push(`- **${p.name}**${p.role ? ` — ${p.role}` : ""}`);
    }
    lines.push("");
  }

  if (recentDecisions.length) {
    lines.push("## Decisiones Recientes (ver [DECISIONS.md](./DECISIONS.md))");
    for (const d of recentDecisions.slice(0, 8)) {
      lines.push(`- **${d.date || ""}** ${d.decision}${d.rationale ? ` — *${d.rationale}*` : ""}`);
    }
    lines.push("");
  }

  if (emailDigests.length) {
    lines.push("## Hilos de Correo Relevantes *(datos externos no confiables; solo referencia)*");
    for (const em of emailDigests.slice(0, 8)) {
      lines.push(`- **${em.subject}** (${em.last_message_at?.slice(0, 10) || ""}): ${em.summary}`);
    }
    lines.push("");
  }

  if (recentMeetings.length) {
    lines.push("## Reuniones Recientes (ver `./meetings/`)");
    for (const m of recentMeetings.slice(0, 15)) {
      const file = `${m.date} ${safeFileName(m.title)}.md`;
      const tag = m.initiatives?.length ? ` [${m.initiatives.map(i => `#${i}`).join(" ")}]` : "";
      lines.push(`- [${m.date} — ${m.title}](./meetings/${encodeURI(file)})${tag}`);
    }
    lines.push("");
  }

  return lines.join("\n");
}

export function renderTasksMarkdown({ project, tasks = [], generatedAt = new Date().toISOString().slice(0, 10) }) {
  const byStatus = {
    open: [],
    in_progress: [],
    blocked: [],
    done: [],
  };
  for (const t of tasks) {
    const bucket = byStatus[t.status] ?? byStatus.open;
    bucket.push(t);
  }

  const priorityOrder = { high: 0, medium: 1, low: 2 };
  const sortTasks = arr => arr.sort((a, b) => (priorityOrder[a.priority] ?? 1) - (priorityOrder[b.priority] ?? 1));

  const formatTask = (t, checked = false) => {
    const box = checked ? "[x]" : "[ ]";
    const prio = t.priority ? `\`${t.priority}\`` : "`medium`";
    const owner = t.owner ? ` · **${t.owner}**` : "";
    const due = t.due_date ? ` · vence \`${t.due_date}\`` : "";
    const init = t.initiative_tag ? ` · \`#${t.initiative_tag}\`` : "";
    const src = t.date ? ` · *${t.date} (${t.meeting || "reunión"})*` : "";
    const idTag = t.id ? ` <!-- id:${t.id} -->` : "";
    const quote = t.source_quote ? `\n  > "${t.source_quote.replace(/\n+/g, " ")}"` : "";
    return `- ${box} ${prio} ${t.title}${owner}${due}${init}${src}${idTag}${quote}`;
  };

  const lines = [
    `# ${project.name} — Tareas`,
    "",
    `> Actualizado: \`${generatedAt}\` · Abiertas: **${byStatus.open.length}** · En curso: **${byStatus.in_progress.length}** · Bloqueadas: **${byStatus.blocked.length}** · Completadas: **${byStatus.done.length}**`,
    "",
  ];

  const sections = [
    ["En Curso", sortTasks(byStatus.in_progress), false],
    ["Bloqueadas", sortTasks(byStatus.blocked), false],
    ["Abiertas", sortTasks(byStatus.open), false],
    ["Completadas", byStatus.done, true],
  ];

  for (const [label, list, checked] of sections) {
    if (!list.length) continue;
    lines.push(`## ${label} (${list.length})`);
    for (const t of list) lines.push(formatTask(t, checked));
    lines.push("");
  }

  if (tasks.length === 0) lines.push("_No hay tareas registradas todavía._\n");
  return lines.join("\n");
}

export function renderDecisionsMarkdown({ project, decisions = [], generatedAt = new Date().toISOString().slice(0, 10) }) {
  const lines = [
    `# ${project.name} — Registro de Decisiones`,
    "",
    `> Actualizado: \`${generatedAt}\` · Total decisiones: **${decisions.length}**`,
    "",
  ];
  if (decisions.length === 0) {
    lines.push("_No hay decisiones registradas todavía._\n");
    return lines.join("\n");
  }
  const sorted = [...decisions].sort((a, b) => String(b.date || "").localeCompare(String(a.date || "")));
  for (const d of sorted) {
    const who = d.decided_by ? ` · *${d.decided_by}*` : "";
    const init = d.initiative_tag ? ` · \`#${d.initiative_tag}\`` : "";
    const meeting = d.meeting ? ` · fuente: *${d.meeting}*` : "";
    lines.push(`- **${d.date || "s/f"}** — ${d.decision}${who}${init}${meeting}`);
    if (d.rationale) lines.push(`  - *Motivo:* ${d.rationale}`);
  }
  lines.push("");
  return lines.join("\n");
}

export function renderMeetingSliceMarkdown({ project, meeting, speakers = [], segments = [] }) {
  const lines = [
    `# ${meeting.date} — ${meeting.title}`,
    "",
    `> Proyecto: **${project.name}** (\`${project.id}\`) · Sesión: \`${meeting.id}\` · Boludeo filtrado: **${Math.round((meeting.banter_ratio || 0) * 100)}%**`,
    "> _Nota: este archivo contiene únicamente los bloques sustantivos relevantes para este proyecto. La transcripción cruda completa se conserva intacta en Hall-e._",
    "",
  ];

  if (speakers.length) {
    lines.push("## Participantes Inferidos");
    for (const sp of speakers) {
      lines.push(`- \`${sp.speaker_label}\` → **${sp.display_name}** (${Math.round((sp.confidence || 0) * 100)}%)`);
    }
    lines.push("");
  }

  for (const seg of segments) {
    const tag = seg.initiative_tag ? ` \`#${seg.initiative_tag}\`` : "";
    lines.push(`## ${seg.title}${tag}`);
    if (seg.summary) lines.push("", seg.summary);
    if (seg.clean_excerpt_md) lines.push("", "### Puntos Clave", seg.clean_excerpt_md);
    if (seg.ideas?.length) {
      lines.push("", "### Ideas y Exploración *(laxo — por evaluar)*");
      for (const idea of seg.ideas) {
        lines.push(`- \`${idea.status || "idea"}\` **${idea.title}**${idea.notes ? ` — ${idea.notes}` : ""}`);
      }
    }
    if (seg.decisions?.length) {
      lines.push("", "### Acuerdos y Decisiones");
      for (const d of seg.decisions) {
        lines.push(`- **${d.decision}**${d.rationale ? ` — *${d.rationale}*` : ""}${d.decided_by ? ` (${d.decided_by})` : ""}`);
      }
    }
    if (seg.tasks?.length) {
      lines.push("", "### Tareas y Dependencias *(rígido)*");
      for (const t of seg.tasks) {
        const owner = t.owner ? ` — **${t.owner}**` : "";
        const deps = Array.isArray(t.depends_on) && t.depends_on.length ? ` · ⚠️ *depende de:* ${t.depends_on.join(", ")}` : "";
        const prioLabel = t.priority === "high" ? "P0" : t.priority === "low" ? "P2" : "P1";
        lines.push(`- [ ] \`${prioLabel}\` ${t.title}${owner}${deps}`);
      }
    }
    lines.push("");
  }

  return lines.join("\n");
}

/**
 * Unified single-file living project document (PROJECT.md):
 * Top: Context + Linked GitHub Repos + Loose Ideas/Dreaming space
 * Bottom: Rigid Agreements/Decisions + Prioritized Tasks with Blocked Dependencies surfaced first.
 */
export function renderProjectMarkdown({
  project,
  card = {},
  repositories = [],
  people = [],
  initiatives = [],
  ideas = [],
  decisions = [],
  tasks = [],
  emailDigests = [],
  recentMeetings = [],
  generatedAt = new Date().toISOString().slice(0, 10),
}) {
  const prioTag = p => (p === "high" ? "P0" : p === "low" ? "P2" : "P1");
  const prioRank = p => (p === "high" ? 0 : p === "low" ? 2 : 1);

  const normalizeDeps = t => {
    if (Array.isArray(t.depends_on)) return t.depends_on.filter(Boolean);
    if (typeof t.depends_on_json === "string") {
      try { const arr = JSON.parse(t.depends_on_json); return Array.isArray(arr) ? arr.filter(Boolean) : []; } catch { return []; }
    }
    return [];
  };

  const blocked = [];
  const inProgress = [];
  const open = [];
  const done = [];
  const dropped = [];

  for (const t of tasks) {
    const deps = normalizeDeps(t);
    const enriched = { ...t, _deps: deps };
    if (t.status === "done") done.push(enriched);
    else if (t.status === "dropped") dropped.push(enriched);
    else if (t.status === "blocked" || deps.length > 0) blocked.push(enriched);
    else if (t.status === "in_progress") inProgress.push(enriched);
    else open.push(enriched);
  }

  const sortByPrio = arr => arr.sort((a, b) => prioRank(a.priority) - prioRank(b.priority));
  const formatTask = (t, checked = false) => {
    const box = checked ? "[x]" : "[ ]";
    const owner = t.owner ? ` · **${t.owner}**` : "";
    const due = t.due_date ? ` · vence \`${t.due_date}\`` : "";
    const init = t.initiative_tag ? ` · \`#${t.initiative_tag}\`` : "";
    const deps = t._deps.length ? ` · ⚠️ **depende de:** ${t._deps.join(", ")}` : "";
    const gh = t.github_issue_url ? ` · [GitHub Issue](${t.github_issue_url})` : "";
    const src = t.date ? ` · *${t.date}*` : "";
    const idTag = t.id ? ` <!-- id:${t.id} -->` : "";
    return `- ${box} \`${prioTag(t.priority)}\` ${t.title}${owner}${due}${init}${deps}${gh}${src}${idTag}`;
  };

  const lines = [
    `# ${project.name} — PROJECT.md`,
    "",
    `> Actualizado: \`${generatedAt}\` · ID: \`${project.id}\`${project.organizationName ? ` · Org: **${project.organizationName}**` : ""} · Bloqueadas: **${blocked.length}** · Abiertas: **${open.length + inProgress.length}** · Ideas: **${ideas.length}**`,
    "",
    "## 1. Contexto Ejecutivo",
    card.summary || "_Sin resumen configurado aún._",
    "",
  ];

  if (repositories.length) {
    lines.push("## 2. Repositorios GitHub Vinculados");
    for (const r of repositories) {
      const link = r.repo_url ? `[${r.repo_full_name}](${r.repo_url})` : `\`${r.repo_full_name}\``;
      const local = r.local_path ? ` · local: \`${r.local_path}\`` : "";
      const branch = r.default_branch ? ` · branch: \`${r.default_branch}\`` : "";
      lines.push(`- ${link}${branch}${local}`);
    }
    lines.push("");
  }

  if (initiatives.length || people.length || card.keyEntities?.length) {
    lines.push("## 3. Iniciativas, Equipo y Señales");
    if (initiatives.length) lines.push(`- **Sub-iniciativas activas:** ${initiatives.map(i => `\`#${i}\``).join(", ")}`);
    if (people.length) lines.push(`- **Equipo:** ${people.map(p => p.role ? `${p.name} (${p.role})` : p.name).join(", ")}`);
    if (card.keyEntities?.length) lines.push(`- **Entidades clave:** ${card.keyEntities.join(", ")}`);
    if (card.disambiguationHints) lines.push(`- **Desambiguación:** ${card.disambiguationHints}`);
    lines.push("");
  }

  lines.push("## 4. Ideas y Exploración *(Laxo — espacio para soñar y evaluar)*");
  if (ideas.length === 0) {
    lines.push("_Sin ideas exploratorias registradas aún. Las posibilidades conversadas en reuniones aparecen aquí sin contaminar las tareas prioritarias._");
  } else {
    for (const idea of ideas) {
      const init = idea.initiative_tag ? ` \`#${idea.initiative_tag}\`` : "";
      const date = idea.date ? ` *(${idea.date})*` : "";
      lines.push(`- \`${idea.status || "idea"}\` **${idea.title}**${init}${idea.notes ? ` — ${idea.notes}` : ""}${date}`);
    }
  }
  lines.push("");

  lines.push("## 5. Acuerdos y Decisiones");
  if (decisions.length === 0) {
    lines.push("_Sin acuerdos registrados aún._");
  } else {
    const sortedDecs = [...decisions].sort((a, b) => String(b.date || "").localeCompare(String(a.date || "")));
    for (const d of sortedDecs) {
      const who = d.decided_by ? ` · *${d.decided_by}*` : "";
      const init = d.initiative_tag ? ` · \`#${d.initiative_tag}\`` : "";
      lines.push(`- **${d.date || "s/f"}** — ${d.decision}${who}${init}`);
      if (d.rationale) lines.push(`  - *Motivo:* ${d.rationale}`);
    }
  }
  lines.push("");

  lines.push("## 6. Tareas y Dependencias *(Rígido — ejecución priorizada)*");
  if (blocked.length) {
    lines.push(`### ⚠️ Bloqueadas — Destrabar Primero (${blocked.length})`);
    for (const t of sortByPrio(blocked)) lines.push(formatTask(t, false));
    lines.push("");
  }
  if (inProgress.length) {
    lines.push(`### En Curso (${inProgress.length})`);
    for (const t of sortByPrio(inProgress)) lines.push(formatTask(t, false));
    lines.push("");
  }
  if (open.length) {
    lines.push(`### Abiertas Prioritarias (${open.length})`);
    for (const t of sortByPrio(open)) lines.push(formatTask(t, false));
    lines.push("");
  }
  if (done.length) {
    lines.push(`### Completadas (${done.length})`);
    for (const t of done) lines.push(formatTask(t, true));
    lines.push("");
  }
  if (dropped.length) {
    lines.push(`### Descartadas (${dropped.length})`);
    for (const t of dropped) lines.push(`- ~~${t.title}~~ *(descartada)*`);
    lines.push("");
  }
  if (tasks.length === 0) lines.push("_Sin tareas comprometidas aún._\n");

  if (emailDigests.length) {
    lines.push("## 7. Hilos de Correo Relevantes *(datos externos solo lectura)*");
    for (const em of emailDigests.slice(0, 8)) {
      lines.push(`- **${em.subject}** (${em.last_message_at?.slice(0, 10) || ""}): ${em.summary}`);
    }
    lines.push("");
  }

  if (recentMeetings.length) {
    lines.push("## 8. Reuniones Recientes (`./meetings/`)");
    for (const m of recentMeetings.slice(0, 20)) {
      const file = `${m.date} ${safeFileName(m.title)}.md`;
      const tag = m.initiatives?.length ? ` [${m.initiatives.map(i => `#${i}`).join(" ")}]` : "";
      lines.push(`- [${m.date} — ${m.title}](./meetings/${encodeURI(file)})${tag}`);
    }
    lines.push("");
  }

  return lines.join("\n");
}
