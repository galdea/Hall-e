import { randomUUID } from "node:crypto";
import { sanitizeUntrustedEmailText, shouldIngestEmailThread } from "./account-context-engine.mjs";
import { resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";
import { createContextItem } from "./imba-context-items.mjs";
import { revokeSourceBinding, upsertSourceBinding } from "./imba-memberships.mjs";

export const ADAPTER_CAPABILITIES = {
  github: { read: true, write: false, background: true, backfill: true, deviceLocal: false },
  gmail_selective: { read: true, write: false, background: true, backfill: true, deviceLocal: false },
  outlook_selective: { read: true, write: false, background: true, backfill: true, deviceLocal: false },
};

// A provider request can finish after another pull advances the cursor or the user disconnects.
// The evidence writes and cursor update all use the original revision in the same D1 transaction.
const activeBinding = "user_id=? AND id=? AND revision=? AND revoked_at IS NULL AND state IN ('ready','offline','partial_coverage')";
const stalePull = () => ({ ok: false, status: 409, error: "source_binding_changed" });

function pullState(binding) {
  if (binding.state === "revoked" || binding.revoked_at != null) return { ok: false, status: 403, error: "binding_revoked" };
  if (!["ready", "offline", "partial_coverage"].includes(binding.state)) return { ok: false, status: 403, error: "source_authorization_required" };
  return null;
}

export function createAdapterRegistry({ githubTransport = null, mailTransport = null } = {}) {
  return {
    capabilities(adapter) {
      return ADAPTER_CAPABILITIES[adapter] ?? null;
    },
    github: createGitHubRepoAdapter({ transport: githubTransport }),
    mail: createSelectiveMailAdapter({ transport: mailTransport }),
  };
}

export function createGitHubRepoAdapter({ transport = null } = {}) {
  return {
    adapter: "github",
    capabilities: ADAPTER_CAPABILITIES.github,

    discover(candidates = []) {
      return candidates.map(repo => ({
        adapter: "github",
        externalResourceId: String(repo.fullName),
        scope: "repo_read_only",
        state: repo.authorized ? "ready" : "requires_permission",
        capabilities: ADAPTER_CAPABILITIES.github,
      }));
    },

    async status(db, actorUserId, bindingId) {
      const row = await db.prepare("SELECT * FROM imba_source_bindings WHERE id=?").bind(bindingId).first();
      if (!row || row.user_id !== actorUserId) {
        // "Not yours" and "does not exist" answer alike, so a binding id is never an existence oracle.
        return { ok: false, status: 404, error: "binding_not_found" };
      }
      return {
        ok: true,
        id: row.id,
        adapter: row.adapter,
        projectId: row.project_id,
        externalResourceId: row.external_resource_id,
        state: row.state,
        cursor: row.cursor,
        lastSyncAt: row.last_sync_at,
        hasCredentialRef: Boolean(row.credential_ref),
        coverage: JSON.parse(row.coverage_json || "{}"),
      };
    },

    async getCredentialRef(db, actorUserId, bindingId) {
      const row = await db.prepare("SELECT user_id, project_id, credential_ref, state, revoked_at FROM imba_source_bindings WHERE id=?")
        .bind(bindingId).first();
      if (!row || row.user_id !== actorUserId) {
        // "Not yours" and "does not exist" answer alike, so a binding id is never an existence oracle.
        return { ok: false, status: 404, error: "binding_not_found" };
      }
      if (row.state === "revoked" || row.revoked_at != null) {
        return { ok: false, status: 403, error: "binding_revoked" };
      }
      return {
        ok: true,
        bindingId,
        userId: row.user_id,
        projectId: row.project_id,
        credentialRef: row.credential_ref ?? null,
      };
    },

    async authorize(db, actorUserId, { ownerUserId = null, projectId, repoFullName, credentialRef }) {
      if (!/^[^/\s]+\/[^/\s]+$/.test(String(repoFullName ?? ""))) {
        throw new Error("invalid_repo_full_name");
      }
      if (projectId) {
        const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
          ownerUserId,
          projectId,
          capability: "write",
        });
        if (!authz.allowed) {
          const err = new Error(authz.reason || "forbidden");
          err.status = authz.status;
          throw err;
        }
      }
      return upsertSourceBinding(db, actorUserId, {
        projectId,
        adapter: "github",
        externalResourceId: repoFullName,
        scope: "repo_read_only",
        credentialRef: credentialRef || `gh-user-install:${actorUserId}:${repoFullName}`,
        state: "ready",
      });
    },

    async pull(db, actorUserId, { bindingId, limit = 50, nowIso = new Date().toISOString() }) {
      const binding = await db.prepare("SELECT * FROM imba_source_bindings WHERE id=?").bind(bindingId).first();
      if (!binding || binding.user_id !== actorUserId) {
        // "Not yours" and "does not exist" answer alike, so a binding id is never an existence oracle.
        return { ok: false, status: 404, error: "binding_not_found" };
      }
      if (binding.adapter !== "github") return { ok: false, status: 404, error: "binding_not_found" };
      const unavailable = pullState(binding);
      if (unavailable) return unavailable;
      if (!binding.project_id) {
        return { ok: false, status: 400, error: "project_scope_required" };
      }
      const authz = await resolveAuthorizedProjectCorpus(db, actorUserId, {
        projectId: binding.project_id,
        capability: "write",
      });
      if (!authz.allowed) {
        return {
          ok: false,
          status: authz.status,
          error: authz.reason,
          ...(authz.reason === "membership_revoked" ? { purgeCaches: true, projectId: binding.project_id } : {}),
        };
      }
      if (typeof transport?.fetchPage !== "function") {
        return { ok: false, status: 503, error: "github_transport_unconfigured" };
      }

      const page = await transport.fetchPage({
        repo: binding.external_resource_id,
        cursor: binding.cursor,
        limit,
        credentialRef: binding.credential_ref,
      });

      if (page?.status === 429) {
        const retryAfterSeconds = Number(page.retryAfterSeconds ?? 60);
        return {
          ok: false,
          error: "rate_limited",
          status: 429,
          retryAfterSeconds,
        };
      }
      if (page?.status === 401 || page?.status === 403) {
        const result = await db.prepare(`UPDATE imba_source_bindings SET state='expired', revision=revision+1 WHERE ${activeBinding}`)
          .bind(actorUserId, bindingId, binding.revision).run();
        if (!result.meta.changes) return stalePull();
        return { ok: false, error: "session_expired", status: page.status };
      }

      if ((page?.status != null && page.status !== 200) || !Array.isArray(page?.items)) {
        return { ok: false, status: 502, error: "github_pull_failed" };
      }
      const items = page.items;
      const nextCursor = page?.nextCursor ?? binding.cursor ?? null;

      // Filter strictly to the bound repository scope so cross-repo items can never leak.
      const scopedItems = items.filter(item => !item.repo || item.repo === binding.external_resource_id);
      const outOfScopeCount = items.length - scopedItems.length;

      const statements = scopedItems.map(item => {
        const externalId = String(item.externalId);
        const contentRev = String(item.contentRev ?? "1");
        const title = sanitizeUntrustedEmailText(item.title ?? "", 200);
        const excerpt = sanitizeUntrustedEmailText(item.excerpt ?? "", 2000);
        const observedAt = String(item.observedAt ?? nowIso);
        const sourceRef = `github:${binding.external_resource_id}#${externalId}`;
        return db.prepare(`
          INSERT INTO imba_source_evidence (
            user_id, id, binding_id, project_id, external_id, content_rev,
            source_ref, title, excerpt, observed_at, visibility, untrusted_evidence
          ) SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'private', 1
          WHERE EXISTS (SELECT 1 FROM imba_source_bindings WHERE ${activeBinding})
          ON CONFLICT(user_id, binding_id, external_id, content_rev) DO NOTHING
        `).bind(actorUserId, randomUUID(), bindingId, binding.project_id, externalId, contentRev, sourceRef, title, excerpt, observedAt,
          actorUserId, bindingId, binding.revision);
      });

      statements.push(
        db.prepare(`
          UPDATE imba_source_bindings
          SET cursor=?, last_sync_at=?, coverage_json=?, revision=revision+1
          WHERE ${activeBinding}
        `).bind(nextCursor, nowIso, JSON.stringify({ syncedCount: scopedItems.length, outOfScopeFiltered: outOfScopeCount }), actorUserId, bindingId, binding.revision)
      );

      // Atomic batch: if any evidence insert or update fails, cursor does NOT advance.
      const applied = await db.batch(statements);
      if (!applied.at(-1).meta.changes) return stalePull();

      return {
        ok: true,
        bindingId,
        ingestedCount: scopedItems.length,
        outOfScopeFiltered: outOfScopeCount,
        nextCursor,
        untrustedEvidence: true,
      };
    },

    async shareEvidenceToProject(db, actorUserId, {
      bindingId,
      projectId = null,
      ownerUserId = null,
      evidenceId = null,
      sourceRef = null,
      title = null,
      bodyMd = null,
      excerptQuote = null,
      claimStatus = "implemented_verified",
      addressesItemId = null,
      supersedesItemId = null,
      occurredAt = null,
      nowIso = new Date().toISOString(),
    }) {
      const binding = await db.prepare("SELECT * FROM imba_source_bindings WHERE id=?").bind(bindingId).first();
      if (!binding || binding.user_id !== actorUserId) {
        // "Not yours" and "does not exist" answer alike, so a binding id is never an existence oracle.
        return { ok: false, status: 404, error: "binding_not_found" };
      }
      if (binding.adapter !== "github") return { ok: false, status: 400, error: "invalid_adapter_type" };
      if (binding.state === "revoked" || binding.revoked_at != null) {
        return { ok: false, status: 403, error: "binding_revoked" };
      }
      const targetProjectId = projectId || binding.project_id;
      if (!targetProjectId) return { ok: false, status: 400, error: "project_scope_required" };
      if (projectId && binding.project_id !== projectId) {
        return { ok: false, status: 403, error: "binding_project_mismatch" };
      }

      let resolvedSourceRef = String(sourceRef ?? "").trim();
      let resolvedTitle = String(title ?? "").trim();
      let resolvedQuote = String(excerptQuote ?? "").trim();
      let resolvedSourceId = resolvedSourceRef;
      let resolvedOccurredAt = occurredAt || nowIso;

      if (evidenceId) {
        const ev = await db.prepare(
          "SELECT * FROM imba_source_evidence WHERE user_id=? AND binding_id=? AND (id=? OR external_id=?) AND revoked_at IS NULL"
        ).bind(actorUserId, bindingId, evidenceId, evidenceId).first();
        if (!ev) return { ok: false, status: 404, error: "source_evidence_not_found" };
        resolvedSourceRef = resolvedSourceRef || ev.source_ref;
        resolvedTitle = resolvedTitle || ev.title;
        resolvedQuote = resolvedQuote || ev.excerpt;
        resolvedSourceId = ev.external_id || ev.id;
        resolvedOccurredAt = occurredAt || ev.observed_at || nowIso;
      }

      if (!resolvedSourceRef || !resolvedTitle || !resolvedQuote) {
        return { ok: false, status: 400, error: "source_ref_title_and_quote_required" };
      }

      const created = await createContextItem(db, actorUserId, {
        ownerUserId,
        projectId: targetProjectId,
        artifactKind: "technical_evidence",
        claimStatus: claimStatus || "implemented_verified",
        title: sanitizeUntrustedEmailText(resolvedTitle, 200),
        bodyMd: bodyMd != null ? sanitizeUntrustedEmailText(bodyMd, 4000) : sanitizeUntrustedEmailText(resolvedQuote, 2000),
        supersedesItemId,
        addressesItemId,
        sourceType: "github",
        sourceId: resolvedSourceId,
        sourceRef: resolvedSourceRef,
        repoFullName: binding.external_resource_id,
        excerptQuote: sanitizeUntrustedEmailText(resolvedQuote, 2000),
        untrustedEvidence: true,
        occurredAt: resolvedOccurredAt,
        visibility: "project_shared",
        nowIso,
      });
      if (!created.ok) return created;

      return {
        ok: true,
        bindingId,
        projectId: targetProjectId,
        repoFullName: binding.external_resource_id,
        sourceRef: resolvedSourceRef,
        item: created.item,
      };
    },

    async revoke(db, actorUserId, bindingId) {
      const binding = await db.prepare("SELECT user_id FROM imba_source_bindings WHERE id=?").bind(bindingId).first();
      if (!binding || binding.user_id !== actorUserId) {
        // "Not yours" and "does not exist" answer alike, so a binding id is never an existence oracle.
        return { ok: false, status: 404, error: "binding_not_found" };
      }
      return revokeSourceBinding(db, actorUserId, bindingId);
    },
  };
}

export function createSelectiveMailAdapter({ transport = null } = {}) {
  return {
    adapter: "selective_mail",

    async authorize(db, ownerUserId, { provider = "gmail", projectId, accountEmail, selectedThreadIds = [], credentialRef = null, env = {}, isFixture = false }) {
      if (!["gmail", "outlook"].includes(provider)) throw new Error("unsupported_mail_provider");
      if (!isFixture && env?.IMBA_LIVE_MAIL_OAUTH_ENABLED !== "on") {
        return {
          ok: false,
          status: "consent_required",
          error: "live_mail_oauth_tenant_consent_gate_closed",
        };
      }
      if (!Array.isArray(selectedThreadIds) || selectedThreadIds.length === 0) {
        return { ok: false, error: "selected_threads_required" };
      }
      if (projectId) {
        const authz = await resolveAuthorizedProjectCorpus(db, ownerUserId, { projectId, capability: "write" });
        if (!authz.allowed) return { ok: false, status: authz.status, error: authz.reason };
      }
      const binding = await upsertSourceBinding(db, ownerUserId, {
        projectId,
        adapter: `${provider}_selective`,
        externalResourceId: `${provider}:${String(accountEmail).toLowerCase()}`,
        scope: `threads:${selectedThreadIds.join(",")}`,
        credentialRef: credentialRef || `mail-oauth-ref:${provider}`,
        state: "ready",
        coverage: { selectedThreadIds },
      });
      return { ok: true, binding };
    },

    async pull(db, ownerUserId, { bindingId, env = {}, isFixture = false, nowIso = new Date().toISOString() }) {
      const binding = await db.prepare("SELECT * FROM imba_source_bindings WHERE user_id=? AND id=?").bind(ownerUserId, bindingId).first();
      if (!binding || !["gmail_selective", "outlook_selective"].includes(binding.adapter)) return { ok: false, error: "binding_not_found" };
      const unavailable = pullState(binding);
      if (unavailable) return unavailable;
      if (!isFixture && env?.IMBA_LIVE_MAIL_OAUTH_ENABLED !== "on") {
        return { ok: false, status: "consent_required", error: "live_mail_oauth_tenant_consent_gate_closed" };
      }
      if (binding.project_id) {
        const authz = await resolveAuthorizedProjectCorpus(db, ownerUserId, { projectId: binding.project_id, capability: "write" });
        if (!authz.allowed) return { ok: false, status: authz.status, error: authz.reason };
      }
      if (typeof transport?.fetchThreads !== "function") {
        return { ok: false, error: "mail_transport_unconfigured" };
      }

      const coverage = JSON.parse(binding.coverage_json || "{}");
      const allowedThreadSet = new Set(Array.isArray(coverage.selectedThreadIds) ? coverage.selectedThreadIds : []);
      const res = await transport.fetchThreads({
        account: binding.external_resource_id, credentialRef: binding.credential_ref,
        cursor: binding.cursor, selectedThreadIds: [...allowedThreadSet],
      });
      if (res?.status === 429) {
        return { ok: false, error: "rate_limited", status: 429, retryAfterSeconds: Number(res.retryAfterSeconds ?? 60) };
      }

      if (res?.status === 401 || res?.status === 403) {
        const result = await db.prepare(`UPDATE imba_source_bindings SET state='expired', revision=revision+1 WHERE ${activeBinding}`)
          .bind(ownerUserId, bindingId, binding.revision).run();
        if (!result.meta.changes) return stalePull();
        return { ok: false, status: res.status, error: "session_expired" };
      }
      if ((res?.status != null && res.status !== 200) || !Array.isArray(res?.threads)) {
        return { ok: false, status: 502, error: "mail_pull_failed" };
      }
      const threads = res.threads;
      const accepted = [];
      let blockedCount = 0;

      for (const th of threads) {
        if (!allowedThreadSet.has(th.threadId)) {
          blockedCount++;
          continue;
        }
        const gate = shouldIngestEmailThread({
          subject: th.subject,
          fromEmail: th.from,
          participantEmails: Array.isArray(th.participantEmails) ? th.participantEmails : [],
          labels: Array.isArray(th.labels) ? th.labels : ["selected-project"],
          allowedLabels: Array.isArray(th.allowedLabels) ? th.allowedLabels : ["selected-project"],
          projects: Array.isArray(th.projects) ? th.projects : [],
          people: Array.isArray(th.people) ? th.people : [],
          recentMeetingSubjects: Array.isArray(th.recentMeetingSubjects) ? th.recentMeetingSubjects : [],
        });
        if (!gate.allow) {
          blockedCount++;
          continue;
        }
        const cleanSubject = sanitizeUntrustedEmailText(th.subject, 200);
        const cleanBody = sanitizeUntrustedEmailText(th.bodyText || th.snippet, 2000);
        accepted.push({
          threadId: th.threadId,
          contentRev: String(th.contentRev ?? "1"),
          subject: cleanSubject,
          excerpt: cleanBody,
          observedAt: String(th.lastMessageAt ?? nowIso),
        });
      }

      const nextCursor = res?.nextCursor ?? binding.cursor ?? null;
      const statements = accepted.map(item =>
        db.prepare(`
          INSERT INTO imba_source_evidence (
            user_id, id, binding_id, project_id, external_id, content_rev,
            source_ref, title, excerpt, observed_at, visibility, untrusted_evidence
          ) SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'private', 1
          WHERE EXISTS (SELECT 1 FROM imba_source_bindings WHERE ${activeBinding})
          ON CONFLICT(user_id, binding_id, external_id, content_rev) DO NOTHING
        `).bind(
          ownerUserId, randomUUID(), bindingId, binding.project_id,
          item.threadId, item.contentRev, `mail:${item.threadId}`,
          item.subject, item.excerpt, item.observedAt, ownerUserId, bindingId, binding.revision
        )
      );
      statements.push(
        db.prepare(`UPDATE imba_source_bindings SET cursor=?, last_sync_at=?, revision=revision+1 WHERE ${activeBinding}`)
          .bind(nextCursor, nowIso, ownerUserId, bindingId, binding.revision)
      );
      const applied = await db.batch(statements);
      if (!applied.at(-1).meta.changes) return stalePull();

      return {
        ok: true,
        bindingId,
        ingestedCount: accepted.length,
        blockedOrOutOfScopeCount: blockedCount,
        nextCursor,
        untrustedEvidence: true,
      };
    },

    async revoke(db, ownerUserId, bindingId) {
      return revokeSourceBinding(db, ownerUserId, bindingId);
    },
  };
}
