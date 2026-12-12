import {accountJSON, instant, isAccountId, scheduleAvailable, validatedMeetingUrl} from "./account-meetings.mjs";
import {normalizedEmail} from "./account-auth.mjs";

const fail = (error, status) => accountJSON({error}, status);

function providerRef(body) {
  let email;
  try { email = normalizedEmail(body.googleAccount); } catch { return null; }
  const calendar = body.googleCalendarId, event = body.googleEventId, marker = body.googleMarker;
  if (typeof calendar !== "string" || !calendar.trim() || calendar.trim() !== calendar ||
      calendar.length>1024 || /[\u0000-\u001f\u007f]/u.test(calendar) ||
      typeof event !== "string" || !/^[0-9a-v]{5,1024}$/.test(event) || !isAccountId(marker)) return null;
  return [email,calendar,event,marker.toLowerCase()];
}

async function reserve(env, owner, id, body) {
  const title = typeof body.title === "string" ? body.title.trim() : "";
  const start = instant(body.startAt), end = instant(body.endAt);
  if (!title || title.length > 512 || !start || !end || start >= end) return fail("invalid_meeting",400);
  if (body.acceptScheduleConflict !== undefined && typeof body.acceptScheduleConflict !== "boolean") return fail("invalid_meeting",400);
  const tagged = ["googleAccount","googleCalendarId","googleEventId","googleMarker"].some(key => key in body);
  const ref = tagged ? providerRef(body) : null;
  if (tagged && !ref) return fail("invalid_booking_reference",400);
  const intent = [title, start, end, ...(ref ?? [])];
  if (body.acceptScheduleConflict === true) intent.push({acceptScheduleConflict:true});
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(intent)));
  const fingerprint = Array.from(new Uint8Array(digest), byte => byte.toString(16).padStart(2,"0")).join("");
  const db = env.ACCOUNT_DB;
  const slot = [owner, id, end, start];
  const writes = [
    db.prepare(`INSERT INTO account_google_bookings(user_id,meeting_id,fingerprint,state,title,start_at,end_at)
      SELECT ?,?,?,'reserved',?,?,?
      WHERE NOT EXISTS (SELECT 1 FROM account_meetings WHERE user_id=? AND id=?)
      AND NOT EXISTS (SELECT 1 FROM account_google_event_refs WHERE user_id=? AND calendar_id=? AND event_id=? AND meeting_id<>?)
      AND (?=1 OR (${scheduleAvailable}))
      ON CONFLICT(user_id,meeting_id) DO NOTHING`)
      .bind(owner, id, fingerprint, title, start, end, owner, id, owner, ref?.[1] ?? null, ref?.[2] ?? null, id, Number(body.acceptScheduleConflict === true), ...slot, ...slot),
  ];
  if (ref) {
    writes.push(db.prepare(`INSERT INTO account_google_event_refs(user_id,meeting_id,google_account,calendar_id,event_id,marker)
      SELECT ?,?,?,?,?,? WHERE EXISTS (SELECT 1 FROM account_google_bookings
        WHERE user_id=? AND meeting_id=? AND fingerprint=? AND state='reserved')
      ON CONFLICT(user_id,meeting_id) DO NOTHING`).bind(owner,id,...ref,owner,id,fingerprint));
  }
  const result = await db.batch([...writes,
    db.prepare("SELECT state,fingerprint FROM account_google_bookings WHERE user_id=? AND meeting_id=?").bind(owner,id),
  ]);
  const row = result.at(-1).results[0];
  if (!row) return fail("schedule_conflict",409);
  if (row.fingerprint !== fingerprint) return fail("booking_key_reused",409);
  return accountJSON({state:row.state});
}

export async function handleGoogleBooking(body, env, owner, id) {
  if (body?.action === "reserve") return reserve(env, owner, id, body);
  if (body?.action === "observe") return observe(body, env.ACCOUNT_DB, owner, id);
  if (body?.action !== "commit" && body?.action !== "cancel") return fail("invalid_booking",400);
  const link = body.meetingUrl == null ? null : validatedMeetingUrl(body.meetingUrl);
  if (body.meetingUrl != null && (!link || body.action !== "commit")) return fail("invalid_meeting_url",400);
  const db = env.ACCOUNT_DB;
  const reserved = "FROM account_google_bookings WHERE user_id=? AND meeting_id=? AND state='reserved'";
  const writes = [];
  if (body.action === "commit") {
    // Only reserves allocate this id. No normal meeting mutation can occupy it in the meantime.
    writes.push(db.prepare(`INSERT INTO account_meetings(user_id,id,title,start_at,end_at,revision,deleted,last_mutation)
      SELECT user_id,meeting_id,title,start_at,end_at,1,0,'google-booking' ${reserved}`).bind(owner,id));
    if (link) writes.push(db.prepare(`INSERT INTO account_meeting_details(user_id,meeting_id,kind,meeting_url)
      SELECT user_id,meeting_id,'meeting',? ${reserved}`).bind(link,owner,id));
  } else {
    writes.push(db.prepare(`DELETE FROM account_google_event_refs WHERE user_id=? AND meeting_id=?
      AND EXISTS (SELECT 1 ${reserved})`).bind(owner,id,owner,id));
  }
  const nextState = body.action === "commit" ? "committed" : "cancelled";
  const results = await db.batch([...writes,
    db.prepare(`UPDATE account_google_bookings SET state=?,title=NULL,start_at=NULL,end_at=NULL
      WHERE user_id=? AND meeting_id=? AND state='reserved'`).bind(nextState,owner,id),
    db.prepare("SELECT state FROM account_google_bookings WHERE user_id=? AND meeting_id=?").bind(owner,id),
  ]);
  const row = results.at(-1).results[0];
  return row ? accountJSON({state:row.state}) : fail("not_found",404);
}

// A device sends a positively identified Google event from the original account and calendar.
// A missing event in a date window, a revoked grant and a 404 cannot cancel an existing booking.
async function observe(body, db, owner, id) {
  const ref = providerRef(body), updated = instant(body.updatedAt), cancelled = body.status === "cancelled";
  if (!ref || !updated || !["confirmed","tentative","cancelled"].includes(body.status) ||
      (body.busy !== undefined && typeof body.busy !== "boolean")) return fail("invalid_observation",400);
  const title = typeof body.title === "string" ? body.title.trim() : "";
  const start = instant(body.startAt), end = instant(body.endAt);
  const link = body.meetingUrl == null ? null : validatedMeetingUrl(body.meetingUrl);
  if (!cancelled && (!start || !end || start>=end || !title || title.length>512 || (body.meetingUrl != null && !link))) {
    return fail("invalid_observation",400);
  }
  const exact = "user_id=? AND meeting_id=? AND google_account=? AND calendar_id=? AND event_id=? AND marker=?";
  const matches = [owner,id,...ref];
  // Ignore stale responses, including a delayed successful read delivered after a positive cancellation.
  const fresh = `EXISTS (SELECT 1 FROM account_google_event_refs WHERE ${exact} AND
    (updated_at IS NULL OR updated_at<? OR (updated_at=? AND status<>'cancelled' AND ?='cancelled')))`;
  const guard = [...matches, updated, updated, body.status];
  const live = "EXISTS (SELECT 1 FROM account_meetings WHERE user_id=? AND id=? AND deleted=0)";
  const writes = [
    // A different device can finish a positively identified insert whose origin lost the
    // provider response. Its private reference was bound before the first external write.
    db.prepare(`INSERT INTO account_meetings(user_id,id,title,start_at,end_at,revision,deleted,last_mutation)
      SELECT user_id,meeting_id,title,start_at,end_at,1,0,'google-booking' FROM account_google_bookings
      WHERE user_id=? AND meeting_id=? AND state='reserved' AND ${fresh}`).bind(owner,id,...guard),
    db.prepare(`UPDATE account_google_bookings SET state='committed',title=NULL,start_at=NULL,end_at=NULL
      WHERE user_id=? AND meeting_id=? AND state='reserved' AND ${live} AND ${fresh}`)
      .bind(owner,id,owner,id,...guard),
    db.prepare(`UPDATE account_meetings SET title=COALESCE(?,title), start_at=COALESCE(?,start_at),
      end_at=COALESCE(?,end_at), revision=revision+1, last_mutation='google-observation'
      WHERE user_id=? AND id=? AND deleted=0 AND ${fresh}`)
      .bind(cancelled ? null:title, cancelled ? null:start, cancelled ? null:end, owner, id, ...guard),
  ];
  // An omission is an older reader without link information. An explicit null clears the old link.
  if (cancelled || body.meetingUrl !== undefined) {
    writes.push(db.prepare(`INSERT INTO account_meeting_details(user_id,meeting_id,kind,meeting_url)
      SELECT ?,?,'meeting',? WHERE ${live} AND ${fresh}
      ON CONFLICT(user_id,meeting_id) DO UPDATE SET meeting_url=excluded.meeting_url`)
      .bind(owner,id,cancelled ? null:link, owner,id, ...guard));
  }
  const results = await db.batch([...writes,
    db.prepare(`UPDATE account_google_event_refs SET updated_at=?,status=?,busy=?
      WHERE user_id=? AND meeting_id=? AND ${live} AND ${fresh}`)
      .bind(updated,body.status,Number(!cancelled && body.busy!==false),owner,id,owner,id,...guard),
    db.prepare(`SELECT state FROM account_google_bookings WHERE user_id=? AND meeting_id=?
      AND EXISTS (SELECT 1 FROM account_google_event_refs WHERE ${exact})`).bind(owner,id,...matches),
  ]);
  const booking = results.at(-1).results[0];
  return booking ? accountJSON({state:booking.state}) : fail("booking_reference_mismatch",409);
}
