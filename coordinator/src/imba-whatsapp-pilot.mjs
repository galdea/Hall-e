import { createHash, randomUUID } from "node:crypto";
import { sanitizeUntrustedEmailText } from "./account-context-engine.mjs";

export const WHATSAPP_PILOT_UNVERIFIED_GAP = "supported_access_route_unverified";

/**
 * WhatsApp Mac pilot contract (HAL-16):
 * - Disabled by default until a supported access route and terms are verified.
 * - Restricted to explicitly linked chats per project, read-only, with local filtering.
 * - Never persists raw chat history or personal text into DB, logs, or Markdown.
 */
export function whatsappPilotStatus(env = {}) {
  const enabled = env?.IMBA_WHATSAPP_PILOT_ENABLED === "on";
  if (!enabled) {
    return {
      enabled: false,
      status: "disabled",
      gap: WHATSAPP_PILOT_UNVERIFIED_GAP,
      readOnly: true,
      rawHistoryExportAllowed: false,
    };
  }
  return {
    enabled: true,
    status: "pilot_gated",
    gap: null,
    readOnly: true,
    rawHistoryExportAllowed: false,
  };
}

function defaultLocalWorkFilter(messages = []) {
  const workFindings = [];
  for (const msg of messages) {
    const clean = sanitizeUntrustedEmailText(msg.text ?? "", 500);
    if (!clean) continue;
    const isPersonal = Boolean(msg.personal) || /\b(cena|almuerzo|cumpleaños|familia|médico|cuenta personal|banco)\b/i.test(clean);
    const hasWorkSignal = Boolean(msg.workRelevant) || /\b(deploy|entrega|reunión|contrato|repo|sprint|cliente|proyecto|github|pr)\b/i.test(clean);
    if (!isPersonal && hasWorkSignal) {
      workFindings.push({
        finding: clean,
        observedAt: msg.observedAt,
        opaqueSourceRef: `wa-ref:${createHash("sha256").update(String(msg.id ?? clean)).digest("hex").slice(0, 12)}`,
        dedupFingerprint: createHash("sha256").update(`${msg.observedAt}|${clean}`).digest("hex").slice(0, 24),
      });
    }
  }
  return workFindings;
}

export async function syncLinkedWhatsAppChat(db, ownerUserId, {
  env = {},
  bindingId,
  projectId,
  linkedChatId,
  requestedChatId,
  observedWindow,
  messages = [],
  sessionState = "active", // "active" | "session_expired" | "dom_changed"
  localFilter = defaultLocalWorkFilter,
}) {
  const gate = whatsappPilotStatus(env);
  if (!gate.enabled) {
    return { ok: false, status: "disabled", gap: gate.gap, persistedFindings: 0 };
  }
  if (!linkedChatId || linkedChatId !== requestedChatId) {
    return { ok: false, error: "chat_not_explicitly_linked_to_project", persistedFindings: 0 };
  }
  if (sessionState !== "active") {
    return {
      ok: false,
      error: sessionState,
      partialCoverage: true,
      observedFrom: observedWindow?.from ?? null,
      observedTo: observedWindow?.to ?? null,
      persistedFindings: 0,
    };
  }

  const findings = localFilter(messages);
  const fromIso = String(observedWindow?.from ?? new Date().toISOString());
  const toIso = String(observedWindow?.to ?? fromIso);

  if (findings.length > 0) {
    await db.batch(
      findings.map(item =>
        db.prepare(`
          INSERT INTO imba_whatsapp_findings (
            user_id, id, project_id, chat_id, finding, observed_at,
            opaque_source_ref, dedup_fingerprint, observed_from, observed_to, revoked_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
          ON CONFLICT(user_id, project_id, chat_id, dedup_fingerprint) DO NOTHING
        `).bind(
          ownerUserId, randomUUID(), projectId, linkedChatId,
          item.finding, String(item.observedAt ?? toIso),
          item.opaqueSourceRef, item.dedupFingerprint, fromIso, toIso
        )
      )
    );
  }

  return {
    ok: true,
    bindingId,
    projectId,
    chatId: linkedChatId,
    readOnly: true,
    partialCoverage: true,
    observedFrom: fromIso,
    observedTo: toIso,
    persistedFindings: findings.length,
    rawHistoryPersisted: false,
  };
}

export async function renderWhatsAppFindingsMarkdown(db, ownerUserId, projectId, { authz = null } = {}) {
  const { results: rawResults } = await db.prepare(`
    SELECT id, finding, observed_at, opaque_source_ref, observed_from, observed_to
    FROM imba_whatsapp_findings
    WHERE user_id=? AND project_id=? AND revoked_at IS NULL
    ORDER BY observed_at ASC
  `).bind(ownerUserId, projectId).all();

  const results = authz
    ? authz.filterRecords(rawResults, { timestampField: "observed_at" })
    : rawResults;

  if (results.length === 0) {
    return "_No linked WhatsApp work findings recorded._";
  }
  let observedFrom = results[0].observed_from;
  if (authz?.historicalScope === "from_join" && authz.historyCutoffAt) {
    const fromMs = Date.parse(String(observedFrom || ""));
    const cutoffMs = Date.parse(String(authz.historyCutoffAt));
    if (Number.isFinite(fromMs) && Number.isFinite(cutoffMs) && fromMs < cutoffMs) {
      observedFrom = authz.historyCutoffAt;
    }
  }
  const lines = [
    `## WhatsApp Work Findings (${observedFrom} -> ${results[results.length - 1].observed_to})`,
    "",
  ];
  for (const row of results) {
    lines.push(`- [${row.observed_at}] (${row.opaque_source_ref}) ${row.finding}`);
  }
  return lines.join("\n");
}
