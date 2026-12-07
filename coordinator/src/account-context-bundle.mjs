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
    if (seg.tasks?.length) {
      lines.push("", "### Tareas");
      for (const t of seg.tasks) {
        const owner = t.owner ? ` — **${t.owner}**` : "";
        lines.push(`- [ ] \`${t.priority || "medium"}\` ${t.title}${owner}`);
      }
    }
    if (seg.decisions?.length) {
      lines.push("", "### Decisiones");
      for (const d of seg.decisions) {
        lines.push(`- **${d.decision}**${d.rationale ? ` — *${d.rationale}*` : ""}`);
      }
    }
    lines.push("");
  }

  return lines.join("\n");
}
