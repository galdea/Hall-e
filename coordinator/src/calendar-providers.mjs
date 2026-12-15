// Provider adapters never persist tokens, print calendar content, or call arbitrary URLs.
// Callers must serialize mutations per account and persist subscription state.
const GOOGLE = "https://www.googleapis.com/calendar/v3";
const GRAPH = "https://graph.microsoft.com/v1.0";
const MARKER = "String {dab9f0ea-b192-4d11-85fb-14588cecc528} Name ImbaBusy";
const MAX_PAGES = 100;
const enc = encodeURIComponent;

function provider(grant) {
  if (!grant || !["google", "outlook"].includes(grant.provider) ||
      typeof grant.accessToken !== "string" || !grant.accessToken ||
      typeof grant.email !== "string" || !grant.email.includes("@")) throw new Error("invalid_calendar_grant");
  return grant.provider;
}
function eventPath(grant, id) {
  return provider(grant) === "google"
    ? `${GOOGLE}/calendars/${enc(grant.calendarId || "primary")}/events${id ? "/" + enc(id) : ""}`
    : `${GRAPH}/me/events${id ? "/" + enc(id) : ""}`;
}
function canonical(value) {
  if (typeof value !== "string" || !/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)$/.test(value))
    throw new Error("invalid_calendar_time");
  const n = Date.parse(value);
  if (!Number.isFinite(n)) throw new Error("invalid_calendar_time");
  return new Date(n).toISOString();
}
function graphTime(value) {
  // The UTC preference is mandatory. Never interpret an unknown Windows timezone as UTC.
  if (!value || typeof value.dateTime !== "string" || !/^(utc|etc\/utc)$/i.test(value.timeZone || "")) throw new Error("calendar_timezone_unavailable");
  return canonical(value.dateTime.endsWith("Z") ? value.dateTime : value.dateTime + "Z");
}
function normal(grant, e) {
  const kind = provider(grant);
  if (!e || typeof e.id !== "string" || !e.id) throw new Error("invalid_calendar_response");
  if (kind === "google") {
    let marker = typeof e.extendedProperties?.private?.imbaBusy === "string" ? e.extendedProperties.private.imbaBusy : null;
    let status = (e.start?.date || e.end?.date) ? "excluded"
      : e.status === "cancelled" || e.transparency === "transparent" ? "free"
      : e.attendees?.find(a => a.self)?.responseStatus === "declined" ? "free"
      : e.attendees?.find(a => a.self)?.responseStatus === "needsAction" ? "pending" : "busy";
    const start = e.start?.dateTime ? canonical(e.start.dateTime) : null;
    const end = e.end?.dateTime ? canonical(e.end.dateTime) : null;
    // All-day events are deliberately excluded from automatic changes until their calendar timezone is resolved.
    if (status !== "excluded" && status !== "free" && (!start || !end || start >= end))
      throw new Error("invalid_calendar_response");
    return {id:e.id, uid:e.iCalUID || null, start, end, status,
      organizer:e.organizer?.email?.toLowerCase() || null, created:e.created || null, updated:e.updated || null,
      etag:e.etag || null, recurring:!!e.recurringEventId || !!e.recurrence,
      marker, safeBlock:!!marker && e.id.startsWith("1bba") && e.summary === "Ocupado" &&
      e.visibility === "private" && (e.transparency === "opaque" || e.transparency == null) && e.organizer?.self === true &&
      !e.description && !e.location && !e.recurringEventId && !e.recurrence && !e.attendees?.length};
  }
  const marker = e.singleValueExtendedProperties?.find(p => p.id === MARKER)?.value || null;
  const status = e.isAllDay ? "excluded"
    : e.isCancelled || e.showAs === "free" || e.responseStatus?.response === "declined" ? "free"
    : e.responseStatus?.response === "notResponded" && e.isOrganizer === false ? "pending" : "busy";
  const start = e.isAllDay || (status === "free" && !e.start) ? null : graphTime(e.start);
  const end = e.isAllDay || (status === "free" && !e.end) ? null : graphTime(e.end);
  if (status !== "excluded" && status !== "free" && (!start || !end || start >= end))
    throw new Error("invalid_calendar_response");
  return {id:e.id, uid:e.iCalUId || null, start, end, status,
    organizer:e.organizer?.emailAddress?.address?.toLowerCase() || null,
    created:e.createdDateTime || null, updated:e.lastModifiedDateTime || null, etag:e["@odata.etag"] || null,
    recurring:e.type === "occurrence" || e.type === "exception" || e.type === "seriesMaster" || !!e.recurrence,
    marker, safeBlock:!!marker && e.subject === "Ocupado" && e.sensitivity === "private" &&
    e.showAs === "busy" && e.isOrganizer === true && !e.attendees?.length &&
    !e.recurrence && e.type === "singleInstance" && !e.body?.content &&
    !e.location?.displayName && !e.locations?.length};
}
function sameOriginUrl(value, origin) {
  let u;
  try { u = new URL(value); } catch { throw new Error("invalid_calendar_page"); }
  if (u.origin !== origin || u.username || u.password || !u.pathname.startsWith("/v1.0/")) throw new Error("invalid_calendar_page");
  return u.toString();
}
async function call(grant, url, {method="GET", body, etag}={}) {
  const kind = provider(grant), allowed = kind === "google" ? "https://www.googleapis.com" : "https://graph.microsoft.com";
  if (new URL(url).origin !== allowed) throw new Error("invalid_calendar_endpoint");
  const headers = {authorization:`Bearer ${grant.accessToken}`, accept:"application/json"};
  if (kind === "outlook") headers.prefer = 'outlook.timezone="UTC", IdType="ImmutableId"' +
    (method==="GET" ? ', outlook.body-content-type="text"' : '');
  if (body !== undefined) headers["content-type"] = "application/json";
  if (etag) headers["if-match"] = etag;
  let response;
  try { response = await fetch(url, {method,headers,body:body === undefined ? undefined : JSON.stringify(body),redirect:"manual",signal:AbortSignal.timeout(20000)}); }
  catch { throw new Error("calendar_network_error"); }
  if (!response.ok) throw new Error(`calendar_provider_http_${response.status}`);
  if (response.status === 204 || response.status === 202 || url === GOOGLE+"/channels/stop") return null;
  try { return await response.json(); } catch { throw new Error("invalid_calendar_response"); }
}
export async function listEvents(grant, from, to) {
  const begin = canonical(from), end = canonical(to);
  if (begin >= end) throw new Error("invalid_calendar_range");
  const kind = provider(grant);
  let url;
  if (kind === "google") {
    url = new URL(eventPath(grant));
    for (const [key,value] of Object.entries({timeMin:begin,timeMax:end,singleEvents:"true",showDeleted:"false",maxResults:"250"})) url.searchParams.set(key,value);
  } else {
    const path = grant.calendarId ? `/me/calendars/${enc(grant.calendarId)}/calendarView` : "/me/calendarView";
    url = new URL(GRAPH + path);
    url.searchParams.set("startDateTime",begin);url.searchParams.set("endDateTime",end);
    url.searchParams.set("$top","100");
    url.searchParams.set("$expand",`singleValueExtendedProperties($filter=id eq '${MARKER}')`);
  }
  const rows = [];
  for (let n = 0; n < MAX_PAGES; n++) {
    const page = await call(grant, url.toString());
    const items = kind === "google" ? page?.items : page?.value;
    if (!Array.isArray(items)) throw new Error("invalid_calendar_response");
    for (const e of items) rows.push(normal(grant,e));
    const next = kind === "google" ? page.nextPageToken : page["@odata.nextLink"];
    if (!next) return rows;
    if (kind === "google") url.searchParams.set("pageToken",next);
    else url = new URL(sameOriginUrl(next, "https://graph.microsoft.com"));
  }
  throw new Error("calendar_page_limit");
}
export async function createBlock(grant,{start,end,marker,requestId}) {
  start = canonical(start);end = canonical(end);
  if (start >= end || typeof marker !== "string" || !/^[A-Za-z0-9-]{1,80}$/.test(marker) ||
      typeof requestId !== "string" || !/^[a-f0-9-]{16,80}$/i.test(requestId)) throw new Error("invalid_calendar_block");
  let url = eventPath(grant), body;
  if (grant.provider === "google") {
    const id = "1bba" + requestId.replaceAll("-","").toLowerCase();
    body = {id,summary:"Ocupado",visibility:"private",transparency:"opaque",start:{dateTime:start},end:{dateTime:end},reminders:{useDefault:false,overrides:[]},extendedProperties:{private:{imbaBusy:marker}}};
    url += "?sendUpdates=none";
  } else {
    const hex = requestId.replaceAll("-","").toLowerCase();
    if (!/^[a-f0-9]{32}$/.test(hex)) throw new Error("invalid_calendar_block");
    const transactionId = hex.replace(/^(........)(....)(....)(....)(............)$/, "$1-$2-$3-$4-$5");
    body = {subject:"Ocupado",sensitivity:"private",showAs:"busy",start:{dateTime:start,timeZone:"UTC"},end:{dateTime:end,timeZone:"UTC"},
      isReminderOn:false,transactionId,singleValueExtendedProperties:[{id:MARKER,value:marker}]};
    if (grant.calendarId) url = `${GRAPH}/me/calendars/${enc(grant.calendarId)}/events`;
  }
  let result;
  try { result = await call(grant,url,{method:"POST",body}); }
  catch (error) {
    if (grant.provider !== "google" || error.message !== "calendar_provider_http_409") throw error;
    result = {id:body.id};
  }
  // Graph's POST does not promise expanded extended properties. Read the created event
  // before returning ownership evidence. The deterministic ID permits Google retry after 409.
  const created = await current(grant,result?.id);
  if (!created.safeBlock || created.marker !== marker || created.start !== start || created.end !== end || !created.etag)
    throw new Error("unsafe_calendar_create");
  return created;
}
async function current(grant, id) {
  if (typeof id !== "string" || !id) throw new Error("invalid_calendar_response");
  let url = new URL(eventPath(grant,id));
  if (grant.provider === "outlook") url.searchParams.set("$expand",`singleValueExtendedProperties($filter=id eq '${MARKER}')`);
  return normal(grant,await call(grant,url.toString()));
}
export async function removeBlock(grant,event) {
  if (!event?.id || !event?.etag || !event?.marker || !event.safeBlock) throw new Error("unsafe_calendar_delete");
  const fresh = await current(grant,event.id);
  if (!fresh.safeBlock || fresh.marker !== event.marker || fresh.etag !== event.etag || fresh.start !== event.start || fresh.end !== event.end)
    throw new Error("calendar_event_changed");
  await call(grant,eventPath(grant,event.id)+(grant.provider === "google" ? "?sendUpdates=none" : ""),{method:"DELETE",etag:event.etag});
}
export async function declineInvite(grant,event) {
  if (!event?.id || !event?.etag || event.status !== "pending" || !event.uid || event.recurring) throw new Error("unsafe_calendar_decline");
  const fresh = await current(grant,event.id);
  if (fresh.etag !== event.etag || fresh.status !== "pending" || fresh.uid !== event.uid || fresh.start !== event.start || fresh.end !== event.end || fresh.organizer !== event.organizer)
    throw new Error("calendar_event_changed");
  if (grant.provider === "outlook") {
    // Graph documents decline but does not specify If-Match for this action.
    // The caller must explicitly opt in after assessing this race and provider behavior.
    if (grant.allowUnverifiedConditionalDecline !== true) throw new Error("calendar_conditional_decline_unsupported");
    await call(grant,eventPath(grant,event.id)+"/decline",{method:"POST",etag:event.etag,body:{sendResponse:true}});
    return;
  }
  await call(grant,eventPath(grant,event.id)+"?sendUpdates=all",{method:"PATCH",etag:event.etag,
    body:{attendeesOmitted:true,attendees:[{email:grant.email,responseStatus:"declined"}]}});
}
export async function watchCalendar(grant,{url,secret,id,expiresAt}) {
  const u = new URL(url);
  if (u.protocol !== "https:" || u.username || u.password || typeof secret !== "string" || secret.length < 24 || !id || canonical(expiresAt) <= new Date().toISOString())
    throw new Error("invalid_calendar_watch");
  if (provider(grant) === "google") {
    const value = await call(grant,eventPath(grant)+"/watch",{method:"POST",body:{id,type:"web_hook",address:url,token:secret,expiration:String(Date.parse(expiresAt))}});
    if (value?.id !== id || !value.resourceId || !value.expiration) throw new Error("invalid_calendar_response");
    return {id:value.id,resourceId:value.resourceId,expiresAt:new Date(Number(value.expiration)).toISOString()};
  }
  const value = await call(grant,GRAPH+"/subscriptions",{method:"POST",body:{changeType:"created,updated,deleted",notificationUrl:url,resource:"/me/events",expirationDateTime:expiresAt,clientState:secret}});
  if (!value?.id || !value.resource || !value.expirationDateTime) throw new Error("invalid_calendar_response");
  return {id:value.id,resourceId:value.resource,expiresAt:canonical(value.expirationDateTime)};
}
export async function stopWatch(grant,watch) {
  if (!watch?.id || !watch.resourceId) throw new Error("invalid_calendar_watch");
  if (provider(grant) === "google") return call(grant,GOOGLE+"/channels/stop",{method:"POST",body:{id:watch.id,resourceId:watch.resourceId}});
  return call(grant,GRAPH+"/subscriptions/"+enc(watch.id),{method:"DELETE"});
}

// Outlook rejects overlapping subscriptions, so renew its existing subscription in place.
// Google channels cannot be renewed in place and callers must create a replacement.
export async function renewWatch(grant,watch,expiresAt) {
  if (provider(grant) !== "outlook" || !watch?.id || !watch.resourceId ||
      canonical(expiresAt) <= new Date().toISOString()) throw new Error("invalid_calendar_watch");
  const value = await call(grant,GRAPH+"/subscriptions/"+enc(watch.id),{
    method:"PATCH",body:{expirationDateTime:expiresAt}
  });
  if (value?.id !== watch.id || !value.expirationDateTime ||
      (value.resource && value.resource !== watch.resourceId)) throw new Error("invalid_calendar_response");
  return {id:value.id,resourceId:watch.resourceId,expiresAt:canonical(value.expirationDateTime)};
}
