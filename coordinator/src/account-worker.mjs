import { setSharedProjectsMode } from "./imba-authz.mjs";
import { sharedProjectsEnabled as sharedProjectsSwitch } from "./account-features.mjs";
import {archiveUploadRoute, purgeArchiveUploads} from "./account-archive-upload.mjs";
import {archiveRecordingsFor, archiveTranscript, putArchive, removeArchive} from "./account-archive.mjs";
import {acceptsSignIn, authenticate, emailSignInConfigured, handleAuth, purgeAuthLimits, rosterUnconfigured} from "./account-auth.mjs";
import {assetLinks, googleBrowserCallback, handleBrowserAuth, microsoftBrowserCallback} from "./account-browser.mjs";
import {calendarAccounts} from "./account-calendar-accounts.mjs";
import {deleteAccount} from "./account-deletion.mjs";
import {importUploadRoute} from "./account-import-upload.mjs";
import {handleTranscriptImport, importedRecordingsFor} from "./account-import.mjs";
import {disposeRemoved, handleRecording, processPending, recordingsFor} from "./account-recording.mjs";
import {handleDirectTranscribe} from "./imba-direct-transcribe.mjs";
import {accountJSON, isAccountId, listMeetings, putMeeting} from "./account-meetings.mjs";
import {handleGoogleBooking} from "./account-scheduling.mjs";
import {handleProjects, rekeyProjects} from "./account-projects.mjs";
import {agentTokenRoutes} from "./account-agent-tokens.mjs";
import {MCP_PATH, mcpRoute} from "./account-mcp.mjs";
import {mcpClientRoutes, mcpConsentRoutes, mcpOAuthPublicRoute} from "./account-mcp-oauth.mjs";
import "./account-context-mcp.mjs";
import {contextRoutes} from "./account-context-routes.mjs";
import {photoRoutes, purgePendingPhotos} from "./account-photos.mjs";
import {SHARE_PREFIX, publicShareRoute, shareRoutes} from "./account-shares.mjs";
import {INVITATION_PREFIX, publicInvitationRoute, purgeInvitations} from "./account-invitations.mjs";
import {transcriptOf} from "./account-transcript.mjs";

const fail = (error, status) => accountJSON({error}, status);

async function boundedRequest(request, limit) {
  if (Number(request.headers.get("content-length")) > limit) return null;
  const reader = request.body?.getReader();
  if (!reader) return request;
  const chunks = [];
  let size = 0;
  try {
    while (true) {
      const {done, value} = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > limit) {
        await reader.cancel();
        return null;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new Request(request, {body: bytes});
}

// Start R2 cleanup once a removal is acknowledged; the cron retries. Logs carry only the error class.
function disposeSoon(env, ctx) {
  if (env.ACCOUNT_LIBRARY_ONLY) return;
  ctx?.waitUntil?.(disposeRemoved(env).catch(error => console.error("account_disposal_failed", error?.name ?? "Error")));
}

// Start cloud transcription as soon as audio is queued; the cron remains the fallback and polls
// asynchronous providers. Logs carry only the error class.
function processSoon(env, ctx) {
  if (env.ACCOUNT_LIBRARY_ONLY || env.ACCOUNT_ENABLE_TRANSCRIPTION !== "yes") return;
  ctx?.waitUntil?.(
    processPending(env, {maxJobs: 4}).catch(error => console.error("account_transcription_failed", error?.name ?? "Error")),
  );
}

async function route(request, env, ctx) {
  const url = new URL(request.url);
  if (url.protocol !== "https:" && !["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)) {
    return fail("https_required", 400);
  }
  // The one unauthenticated surface of the service, served outside the versioned API so a shared
  // link stays short enough to read aloud (ADR 0012 revision 3, "Contracts for S6a / S7a").
  if (url.pathname.startsWith(SHARE_PREFIX)) return publicShareRoute(request, env, url.pathname);
  // ADR 0013: the page an invitation link opens. Unauthenticated like a share link, and it grants
  // less: it shows who invites to what, and joining still needs a session with the invited address.
  if (url.pathname.startsWith(INVITATION_PREFIX)) return publicInvitationRoute(request, env, url.pathname);
  // The MCP endpoint is a single path outside the versioned API, because its clients are told one
  // URL and the protocol fixes the rest. It takes an agent token, never a session bearer.
  if (url.pathname === MCP_PATH || url.pathname === `${MCP_PATH}/`) return mcpRoute(request, env);
  const oauthPublic = await mcpOAuthPublicRoute(request, env, url.pathname);
  if (oauthPublic) return oauthPublic;
  // The Android App Link statement file. Android fetches it over HTTPS with no redirect, which is
  // why it is served from the root rather than the versioned API (ADR 0012 revision 3, I1).
  if (url.pathname === "/.well-known/assetlinks.json") {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    return assetLinks(env);
  }
  const prefix = "/account/v1/";
  if (!url.pathname.startsWith(prefix)) return fail("not_found", 404);
  const [area, meeting, resource, recording, ...tail] = url.pathname.slice(prefix.length).split("/");
  if (url.pathname === prefix + "auth/methods") {
    if (request.method !== "GET") return fail("method_not_allowed", 405);
    // Public, read-only discovery. It must never start an attempt, consult a user, or send a code.
    const ready = acceptsSignIn(env);
    return accountJSON({google: ready && Boolean(googleBrowserCallback(env)),
      microsoft: ready && Boolean(microsoftBrowserCallback(env)), email: ready && emailSignInConfigured(env)});
  }
  // ADR 0010: a deploy that dropped the roster is an outage, not an open door. Every sign-in
  // and authenticated area answers by its own code rather than through the blanket catch.
  if (["auth", "account", "meetings", "projects", "transcript-archive", "calendar-accounts", "agent-tokens", "mcp-consents", "mcp-clients", "context", "transcribe"].includes(area) && rosterUnconfigured(env)) {
    return fail("roster_unconfigured", 503);
  }
  if (area === "auth") {
    return meeting === "browser" ? handleBrowserAuth(request, env) : handleAuth(request, env);
  }
  if (area === "account") {
    if (meeting !== "delete" || resource !== undefined) return fail("not_found", 404);
    if (request.method !== "POST") return fail("method_not_allowed", 405);
    const session = await authenticate(request, env);
    if (!session) return fail("unauthorized", 401);
    const response = await deleteAccount(await boundedRequest(request, 1024), env, session.userId);
    if (response.status === 202) disposeSoon(env, ctx);
    return response;
  }
  if (!["meetings", "projects", "transcript-archive", "calendar-accounts", "agent-tokens", "mcp-consents", "mcp-clients", "context", "transcribe"].includes(area)) return fail("not_found", 404);
  const session = await authenticate(request, env);
  if (!session) return fail("unauthorized", 401);
  if (area === "mcp-consents") {
    if (resource !== undefined) return fail("not_found", 404);
    return mcpConsentRoutes(request, env, session, meeting);
  }
  if (area === "mcp-clients") {
    if (resource !== undefined) return fail("not_found", 404);
    return mcpClientRoutes(request, env, session, meeting);
  }
  if (area === "transcribe") {
    if (meeting !== "direct" || resource !== undefined) return fail("not_found", 404);
    return handleDirectTranscribe(request, env, session.userId);
  }
  if (area === "context") {
    const bounded = request.method === "GET" || request.method === "HEAD" ? request : await boundedRequest(request, 512 * 1024);
    return bounded ? contextRoutes(bounded, env, session.userId, [meeting, resource, recording, ...tail]) : fail("body_too_large", 413);
  }
  if (area === "agent-tokens") {
    if (resource !== undefined) return fail("not_found", 404);
    // A label is a short string; the route must not read whatever a client chooses to send.
    const bounded = await boundedRequest(request, 1024);
    return bounded ? agentTokenRoutes(bounded, env, session.userId, meeting) : fail("body_too_large", 413);
  }
  if (area === "transcript-archive") {
    if (!isAccountId(meeting)) return fail("not_found",404);
    if (resource === "uploads") return archiveUploadRoute(request,env,session.userId,meeting.toLowerCase(),recording,tail);
    if (resource !== undefined) return fail("not_found",404);
    if (request.method !== "PUT") return fail("method_not_allowed",405);
    return putArchive(request,env,session.userId,meeting.toLowerCase());
  }
  if (area === "calendar-accounts") {
    if (meeting !== undefined) return fail("not_found", 404);
    const bounded = await boundedRequest(request, 1024);
    return bounded ? calendarAccounts(bounded, env.ACCOUNT_DB, session.userId) : fail("body_too_large", 413);
  }
  if (area === "projects") {
    if (resource !== undefined) return fail("not_found", 404);
    if (request.method === "PUT") {
      const bounded = await boundedRequest(request, 8192);
      if (!bounded) return fail("body_too_large", 413);
      request = bounded;
    }
    return handleProjects(request, env, session.userId, meeting);
  }
  if (meeting === undefined && request.method === "GET") {
    // Opt-in only: without it the agenda keeps sending inline transcripts to older clients.
    const lazy = url.searchParams.get("transcripts") === "lazy";
    return listMeetings(env, session.userId, async (env, userId) => {
      const recordings = env.ACCOUNT_LIBRARY_ONLY ? [] : await recordingsFor(env, userId, {lazy});
      return [...recordings, ...await importedRecordingsFor(env, userId, {lazy}), ...await archiveRecordingsFor(env,userId)];
    }, url.searchParams.get("since"));
  }
  if (!isAccountId(meeting)) return fail("not_found", 404);
  const meetingId = meeting.toLowerCase();
  if ((resource === undefined || (resource === "google-booking" && recording === undefined)) && request.method === "PUT") {
    const bounded = await boundedRequest(request, 8192);
    if (!bounded) return fail("body_too_large", 413);
    let body;
    try { body = await bounded.json(); } catch { return fail("invalid_json", 400); }
    if (resource === "google-booking") return handleGoogleBooking(body, env, session.userId, meetingId);
    // A meeting write adopts a project by its normalised name key, so a provisional key left by the
    // backfill is repaired first. The call lives here rather than in account-meetings.mjs so the
    // registry keeps importing the meeting module and not the other way round.
    if (body?.project) await rekeyProjects(env, session.userId);
    const response = await putMeeting(body, env, session.userId, meetingId);
    if (response.ok && body?.deleted === true) disposeSoon(env, ctx);
    return response;
  }
  if (resource === "photos" && tail.length === 0) {
    const response = await photoRoutes(request, env, session.userId, meetingId, recording);
    if (response.status === 204 && request.method === "DELETE") disposeSoon(env, ctx);
    return response;
  }
  if (resource === "recordings" && isAccountId(recording)) {
    if (tail.length === 1 && tail[0] === "transcript-structure" && request.method === "GET") {
      return (await archiveTranscript(env,[session.userId,meetingId,recording.toLowerCase()],"structure")) ?? fail("not_found",404);
    }
    if (tail.join("/") === "transcript" && request.method === "GET") {
      return transcriptOf(env, [session.userId, meetingId, recording.toLowerCase()]);
    }
    // Before the audio gate: a share link carries text, so the library profile serves it too.
    if (tail[0] === "shares" && tail.length <= 2) {
      return shareRoutes(request, env, [session.userId, meetingId, recording.toLowerCase()], tail[1]);
    }
    if (env.ACCOUNT_LIBRARY_ONLY) return fail("audio_storage_unavailable", 403);
    const response = await handleRecording(request, env, session.userId, meetingId, recording.toLowerCase(), tail.join("/"), {
      onQueued: () => processSoon(env, ctx),
    });
    if (response.status === 204 && request.method === "DELETE") disposeSoon(env, ctx);
    return response;
  }
  if (resource === "imports" && isAccountId(recording)) {
    if (tail[0] === "uploads") return importUploadRoute(request,env,[session.userId,meetingId,recording.toLowerCase()],tail[1],tail.slice(2));
    if (tail.length) return fail("not_found",404);
    if (request.method === "PUT") {
      request = await boundedRequest(request, 6 * 512 * 1024 + 1024);
      if (!request) return fail("body_too_large", 413);
    }
    if (request.method === "DELETE") {
      const removed = await removeArchive(env.ACCOUNT_DB,session.userId,meetingId,recording.toLowerCase());
      if (removed) return removed;
    }
    return handleTranscriptImport(request, env, session.userId, meetingId, recording.toLowerCase());
  }
  return fail("not_found", 404);
}

import { calendarAccess } from './calendar-manage.mjs';
import { calendarMaintenance, enabled as calendarEnabled } from './calendar-sync.mjs';

export default {
  async fetch(request, env, ctx) {
    try {
      // Every authorization decision below reads this; see setSharedProjectsMode.
      setSharedProjectsMode(env?.ACCOUNT_DB, sharedProjectsSwitch(env));
      const requestUrl = new URL(request.url);
      const path = requestUrl.pathname;
      const response = path.startsWith('/calendar-sync/') || path==='/account/v1/calendar-sync' || path.startsWith('/account/v1/calendar-sync/')
        ? await calendarAccess(request, env, ctx) : await route(request, env, ctx);
      const headers = new Headers(response.headers);
      // A route that already said no-store keeps its own wording, so "private, no-store" survives
      // on the bytes a browser or an intermediary could otherwise keep. Anything else is replaced.
      if (!/\bno-store\b/.test(headers.get("Cache-Control") ?? "")) headers.set("Cache-Control", "no-store");
      headers.set("Referrer-Policy", "no-referrer");
      headers.set("X-Content-Type-Options", "nosniff");
      if (requestUrl.protocol === "https:") {
        headers.set("Strict-Transport-Security", "max-age=31536000; includeSubDomains");
      }
      return new Response(response.body, {status: response.status, headers});
    } catch {
      // Provider errors, object keys and user content must never reach a client or a log.
      return fail("service_unavailable", 503);
    }
  },
  async scheduled(_event, env) {
    await purgeArchiveUploads(env.ACCOUNT_DB);
    await purgeAuthLimits(env.ACCOUNT_DB);
    await purgePendingPhotos(env.ACCOUNT_DB);
    // Its own catch: a database without the shared-projects tables must not stop transcription below.
    await purgeInvitations(env.ACCOUNT_DB).catch(error => console.error("account_invitation_purge_failed", error?.name ?? "Error"));
    await processPending(env);
    if (calendarEnabled(env)) await calendarMaintenance(env);
  },
};
