import { resolveAuthorizedProjectCorpus } from "./imba-authz.mjs";

/**
 * Per-call MCP authorization helper (HAL-17):
 * - Read-only by default (`ACCOUNT_CONTEXT_MCP_WRITE` must equal `"on"` for writes).
 * - Delegates project/membership/tombstone/role enforcement to `resolveAuthorizedProjectCorpus`.
 */
export async function authorizeMcpProjectCall(db, {
  actorUserId,
  ownerUserId = null,
  projectId = null,
  projectRef = null,
  write = false,
  env = {},
}) {
  if (write && env?.ACCOUNT_CONTEXT_MCP_WRITE !== "on") {
    return { allowed: false, status: 403, reason: "mcp_read_only_by_default" };
  }
  return resolveAuthorizedProjectCorpus(db, actorUserId, {
    ownerUserId,
    projectId,
    projectRef,
    capability: write ? "write" : "read",
  });
}

/**
 * Generates a read-only preview snippet for registering Imba-Context's `/mcp` endpoint in
 * compatible agent clients without ever editing client configs silently or embedding tokens.
 */
function isValidMcpPreviewUrl(rawUrl) {
  let parsed;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return false;
  }
  if (parsed.username || parsed.password) return false;
  const proto = parsed.protocol.toLowerCase();
  const host = parsed.hostname.toLowerCase();
  if (!host) return false;
  if (proto === "https:") {
    return !host.endsWith(".invalid");
  }
  if (proto === "http:") {
    return host === "127.0.0.1" || host === "localhost" || host === "[::1]";
  }
  return false;
}

export function buildMcpClientConfigPreview({ client, endpointUrl }) {
  const cleanUrl = String(endpointUrl ?? "").trim();
  if (!isValidMcpPreviewUrl(cleanUrl)) {
    throw new Error("invalid_mcp_endpoint_url");
  }
  const normalized = String(client ?? "").trim().toLowerCase();
  if (!["claude-code", "codex", "antigravity"].includes(normalized)) {
    throw new Error("unsupported_mcp_client");
  }

  return {
    client: normalized,
    requiresExplicitUserConfirmation: true,
    editedClientConfigFiles: false,
    embedsRawToken: false,
    snippet: {
      mcpServers: {
        "Imba-Context": {
          type: "http",
          url: cleanUrl,
          headers: {
            Authorization: "Bearer ${HALLE_MCP_TOKEN}",
          },
        },
      },
    },
  };
}
