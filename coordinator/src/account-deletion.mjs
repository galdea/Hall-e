import { accountJSON } from "./account-meetings.mjs";
import { prepareAccountDeletionForSharedProjects } from "./imba-authz.mjs";

const fail = (error, status) => accountJSON({error}, status);
// Tables keyed by user_id, children before parents. account_calendar_versions follows the
// recording delete, whose trigger writes a new version for the same user.
const meetingTables = ["account_transcript_shares", "account_meeting_photos",
  "account_recording_tombstones", "account_transcript_imports", "imba_direct_transcription_usage",
  "imba_project_auto_share",
  "imba_whatsapp_findings", "imba_source_evidence", "imba_publications",
  "imba_context_revisions", "imba_sync_outbox", "imba_sync_tombstones",
  "imba_source_bindings", "imba_project_invitations", "imba_project_memberships",
  "project_insights", "project_repositories", "project_ideas", "project_email_digests",
  "context_correction_rules", "context_mutation_audit", "project_living_context",
  "project_decisions", "project_tasks", "meeting_findings", "meeting_topic_segments", "meeting_speaker_bindings",
  "account_person_project_roles", "account_people", "account_project_cards", "account_organizations",
  "account_meeting_projects", "account_project_state",
  "account_projects", "account_meeting_mutations", "account_meeting_details", "account_google_event_refs", "account_google_bookings", "account_meetings"];
const optionalBridgeTables = [
  "imba_console_execution_reports",
  "imba_console_work_orders",
  "imba_console_project_links",
];
const identityTables = ["account_display_names", "mcp_oauth_tokens", "mcp_oauth_codes", "mcp_oauth_grants", "account_agent_tokens", "account_sessions", "account_identities", "account_emails", "account_calendar_versions", "account_users"];
const blobs = "SELECT blob_id FROM account_recordings WHERE user_id=?";
const pending = `SELECT challenge_id FROM account_auth_challenges
  WHERE link_session IN (SELECT session_id FROM account_sessions WHERE user_id=?)
  OR email IN (SELECT email FROM account_emails WHERE user_id=?)`;

// `request` is already bounded by the router; null means the body was too large.
async function confirmed(request) {
  try { return (await request?.json())?.confirmation === "DELETE"; } catch { return false; }
}

// A short, one-way reference for the audit log. It never carries an email or the account ID itself.
async function auditReference(userId) {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(userId)));
  return Array.from(digest.subarray(0, 6), byte => byte.toString(16).padStart(2, "0")).join("");
}

// One D1 batch is one transaction: a failure before commit leaves everything, so the same session can retry.
export async function deleteAccount(request, env, userId) {
  if (env.ACCOUNT_DELETION_ENABLED !== "yes") return fail("deletion_disabled", 403);
  if (!await confirmed(request)) return fail("confirmation_required", 400);
  const db = env.ACCOUNT_DB;
  const prep = await prepareAccountDeletionForSharedProjects(db, userId);
  if (prep.blocked) {
    // The refusal names the project, the way out, and who can take it, so the client can offer a
    // transfer or a promotion instead of repeating a 409 it cannot act on.
    return accountJSON({
      error: prep.error,
      projectId: prep.projectId,
      requiredAction: prep.requiredAction,
      candidateMemberUserIds: prep.candidateMemberUserIds,
    }, prep.status ?? 409);
  }
  const sql = (text, ...values) => db.prepare(text).bind(...values);
  const existingBridgeRows = await db.prepare(
    `SELECT name FROM sqlite_master WHERE type='table' AND name IN (${optionalBridgeTables.map(() => "?").join(",")})`
  ).bind(...optionalBridgeTables).all();
  const existingBridgeSet = new Set((existingBridgeRows?.results ?? []).map(r => r.name));
  const activeBridgeTables = optionalBridgeTables.filter(t => existingBridgeSet.has(t));
  await db.batch([
    // Re-link any shared project with surviving co-admins BEFORE personal rows are deleted,
    // so creator departure never destroys team memberships, publications, revisions, or sync state.
    ...prep.relinkStatements,
    sql("DELETE FROM imba_shared_projects WHERE owner_user_id=?", userId),
    // The disposal queue keeps only opaque blob IDs, so R2 cleanup outlives the rows removed below.
    sql(`INSERT INTO account_disposals(blob_id,size,queued_at) SELECT blob_id,size,? FROM account_recordings
      WHERE user_id=? ON CONFLICT(blob_id) DO NOTHING`, Date.now(), userId),
    // ADR 0012 revision 3 P1: photo blobs join the queue in the same transaction, before the rows
    // that name them go. The queue runs whatever the meeting-photos switch says today.
    sql(`INSERT INTO account_disposals(blob_id,size,queued_at) SELECT blob_id,bytes,? FROM account_meeting_photos
      WHERE user_id=? AND deleted_at IS NULL ON CONFLICT(blob_id) DO NOTHING`, Date.now(), userId),
    // Keyed by blob_id, not user_id, so it is listed here rather than in meetingTables, and it has
    // no foreign key, so it would otherwise outlive the recording it describes (ADR 0009 section 8).
    sql(`DELETE FROM account_recording_delivery WHERE blob_id IN (${blobs})`, userId),
    sql(`DELETE FROM account_recording_transcripts WHERE blob_id IN (${blobs})`, userId),
    sql(`DELETE FROM account_recording_parts WHERE blob_id IN (${blobs})`, userId),
    sql("DELETE FROM account_recordings WHERE user_id=?", userId),
    sql("DELETE FROM imba_project_memberships WHERE member_user_id=?", userId),
    sql("DELETE FROM imba_context_items WHERE owner_user_id=?", userId),
    sql("DELETE FROM imba_meeting_visibility WHERE owner_user_id=?", userId),
    // ADR 0012 revision 4: what this person shared with their projects, summaries included.
    sql("DELETE FROM imba_shared_meetings WHERE owner_user_id=?", userId),
    ...activeBridgeTables.map(table => sql(`DELETE FROM ${table} WHERE user_id=?`, userId)),
    ...meetingTables.map(table => sql(`DELETE FROM ${table} WHERE user_id=?`, userId)),
    sql("UPDATE imba_project_invitations SET consumed_by_user_id=NULL WHERE consumed_by_user_id=?", userId),
    // ADR 0013 item 2: invitations other people addressed to this account's addresses hold those
    // addresses, so they go too. It must run before account_emails is emptied below.
    sql("DELETE FROM imba_project_invitations WHERE target_email IN (SELECT email FROM account_emails WHERE user_id=?)", userId),
    // Scrub the original authority as well. A deleted admin's grants cannot become owner grants.
    sql("UPDATE imba_project_invitations SET issued_by_user_id=NULL, issuer_grant_id=NULL, issuer_grant_revision=NULL, retry_key=NULL, revoked_at=COALESCE(revoked_at, ?) WHERE issued_by_user_id=?", Date.now(), userId),
    sql("UPDATE imba_project_invitations SET invited_by_user_id=NULL, invited_by_email=NULL WHERE invited_by_user_id=?", userId),
    sql("UPDATE imba_project_invitations SET invited_by_email=NULL WHERE invited_by_email IN (SELECT email FROM account_emails WHERE user_id=?)", userId),
    sql("UPDATE imba_publications SET published_by='deleted-user' WHERE published_by=?", userId),
    sql("UPDATE imba_sync_tombstones SET deleted_by='deleted-user' WHERE deleted_by=?", userId),
    sql("DELETE FROM mcp_oauth_requests WHERE user_id=?", userId),
    // Unfinished sign-ins or links of this account, including the address they were sent to.
    sql(`DELETE FROM account_browser_attempts WHERE challenge_id IN (${pending})`, userId, userId),
    sql(`DELETE FROM account_auth_challenges WHERE challenge_id IN (${pending})`, userId, userId),
    ...identityTables.map(table => sql(`DELETE FROM ${table} WHERE user_id=?`, userId)),
  ]);
  console.log("account_deleted", await auditReference(userId));
  return accountJSON({status: "deleting"}, 202);
}
