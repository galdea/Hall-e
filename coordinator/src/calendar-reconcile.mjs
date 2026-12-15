// Reconcile privacy-preserving busy blocks on explicitly linked primary calendars.
// Provider operations must return complete snapshots or throw. Never infer deletion
// from a failed or partial read. The caller supplies a per-owner lease validator.
const HORIZON_MS = 21 * 86400_000;
const parse = value => typeof value === 'string' ? Date.parse(value) : NaN;
const interval = e => {
  const start = parse(e.start), end = parse(e.end);
  return Number.isFinite(start) && Number.isFinite(end) && start < end ? {start, end} : null;
};
const overlaps = (a,b) => a.start < b.end && a.end > b.start;
const key = (start,end) => `${start}/${end}`;
const canonical = millis => new Date(millis).toISOString();
const email = value => typeof value === 'string' ? value.trim().toLowerCase() : '';
const safeEvent = (e, marker) => e && e.marker === marker && e.safeBlock === true &&
  typeof e.id === 'string' && e.id && typeof e.etag === 'string' && e.etag && interval(e);


export async function reconcile(env, userId, config, grants, providers, validate) {
  if (!env?.ACCOUNT_DB || typeof userId !== 'string' || !userId ||
      !['notify','decline','remove'].includes(config?.mode) || !Number.isFinite(parse(config.since)) ||
      !/^[a-f0-9]{32,128}$/i.test(config.marker) || !Array.isArray(grants) || grants.length < 1 ||
      typeof validate !== 'function') throw new Error('calendar_invalid_configuration');
  if (new Set(grants.map(g => g.id)).size !== grants.length || grants.some(g =>
      !g.id || !['google','outlook'].includes(g.provider) || !email(g.email))) throw new Error('calendar_invalid_grants');
  const now = Date.now(), from = canonical(now), to = canonical(now + HORIZON_MS);
  const snapshots = new Map();
  // No writes until every connected account has returned a complete, validated snapshot.
  for (const grant of grants) {
    const events = await providers.listEvents(grant,from,to);
    if (!Array.isArray(events) || events.some(e => !e || typeof e.id !== 'string' || !e.id || ((e.status === 'busy' || e.status === 'pending') && !interval(e))))
      throw new Error('calendar_incomplete_snapshot');
    snapshots.set(grant.id, events);
  }
  await validate();
  const commitments = grants.flatMap(g => snapshots.get(g.id).filter(e => e.status === 'busy' &&
    !e.marker && interval(e) && interval(e).end > now).map(e => ({grant:g,event:e,times:interval(e)})));
  const desired = new Map();
  for (const target of grants) {
    const targetCommitments = commitments.filter(x => x.grant.id === target.id);
    const needed = new Map();
    if (config.mode !== 'remove') for (const item of commitments) {
      if (item.grant.id === target.id) continue;
      // A shared UID can have different durations while an update propagates.
      // Only skip the mirror if the destination covers the entire interval.
      if (targetCommitments.some(x => x.times.start <= item.times.start && x.times.end >= item.times.end)) continue;
      needed.set(key(item.times.start,item.times.end), item.times);
    }
    desired.set(target.id, needed);
  }

  const db = env.ACCOUNT_DB;
  // Expired blocks cannot affect availability. Keep no account history after the interval ends.
  await validate();
  for(const table of ['calendar_sync_blocks','calendar_sync_intents']){
    await db.prepare('DELETE FROM '+table+' WHERE user_id=? AND end_at<=?').bind(userId,from).run();
  }
  const stored = (await db.prepare('SELECT grant_id,event_id,start_at,end_at,etag FROM calendar_sync_blocks WHERE user_id=?').bind(userId).all()).results;
  const ledger = new Map(stored.map(row => [`${row.grant_id}\u001f${row.event_id}`,row]));
  const intentRows = (await db.prepare('SELECT grant_id,start_at,end_at,request_id,state FROM calendar_sync_intents WHERE user_id=?').bind(userId).all()).results;
  const intentKey = (grant, start, end) => `${grant}\u001f${start}\u001f${end}`;
  const intents = new Map(intentRows.map(row => [intentKey(row.grant_id,row.start_at,row.end_at),row]));
  async function saveIntent(grant,times,state) {
    const start=canonical(times.start),end=canonical(times.end),k=intentKey(grant.id,start,end);
    let intent=intents.get(k);
    if (!intent) intent={grant_id:grant.id,start_at:start,end_at:end,request_id:crypto.randomUUID().replaceAll('-',''),state};
    else intent={...intent,state};
    await validate();
    await db.prepare(`INSERT INTO calendar_sync_intents(user_id,grant_id,start_at,end_at,request_id,state) VALUES(?,?,?,?,?,?) ON CONFLICT(user_id,grant_id,start_at,end_at) DO UPDATE SET state=excluded.state`).bind(userId,grant.id,start,end,intent.request_id,state).run();
    intents.set(k,intent);
    return intent;
  }
  async function forgetIntent(grant,times) {
    const start=canonical(times.start),end=canonical(times.end),k=intentKey(grant.id,start,end);
    await validate();
    await db.prepare('DELETE FROM calendar_sync_intents WHERE user_id=? AND grant_id=? AND start_at=? AND end_at=?').bind(userId,grant.id,start,end).run();
    intents.delete(k);
  }
  let removed = 0, created = 0, declined = 0, attention = 0, failures = 0;
  const save = async (grant,event) => {
    const times = interval(event);
    await validate();
    await db.prepare(`INSERT INTO calendar_sync_blocks(user_id,grant_id,event_id,start_at,end_at,etag)
      VALUES(?,?,?,?,?,?) ON CONFLICT(user_id,grant_id,event_id)
      DO UPDATE SET start_at=excluded.start_at,end_at=excluded.end_at,etag=excluded.etag`)
      .bind(userId,grant.id,event.id,canonical(times.start),canonical(times.end),event.etag).run();
  };
  const forget = async (grant,event) => {
    await validate();
    await db.prepare('DELETE FROM calendar_sync_blocks WHERE user_id=? AND grant_id=? AND event_id=? AND etag=?')
      .bind(userId,grant.id,event.id,event.etag).run();
    ledger.delete(`${grant.id}\u001f${event.id}`);
  };
  // Recover after a DELETE reply was lost, only inside a complete snapshot.
  for (const grant of grants) for (const intent of [...intents.values()]) {
    const start=parse(intent.start_at),end=parse(intent.end_at);
    if (intent.grant_id !== grant.id || intent.state !== 'deleting' || start < now || end > now+HORIZON_MS) continue;
    if (snapshots.get(grant.id).some(e => safeEvent(e,config.marker) && interval(e).start===start && interval(e).end===end)) continue;
    await forgetIntent(grant,{start,end});
    for (const row of [...ledger.values()]) if (row.grant_id===grant.id && row.start_at===intent.start_at && row.end_at===intent.end_at) await forget(grant,{id:row.event_id,etag:row.etag});
  }
  // Free old time slots across all accounts before making new busy blocks or responding.
  for (const grant of grants) {
    const needed = desired.get(grant.id), seen = new Set();
    for (const event of snapshots.get(grant.id)) {
      if (!safeEvent(event,config.marker)) continue;
      const times = interval(event), timeKey = key(times.start,times.end), idKey = `${grant.id}\u001f${event.id}`;
      const old = ledger.get(idKey);
      if (old && old.etag !== event.etag) continue; // User or provider changed it.
      // A crash after provider creation but before saving the receipt may leave
      // an untouched block with our unguessable marker. Adopt its current ETag.
      if (!old) { await save(grant,event); ledger.set(idKey,{etag:event.etag}); }
      if (needed.has(timeKey) && !seen.has(timeKey)) { seen.add(timeKey); needed.delete(timeKey); continue; }
      try {
        const stillNeeded = needed.has(timeKey) || seen.has(timeKey);
        if (!stillNeeded) await saveIntent(grant,times,'deleting');
        await validate();
        await providers.removeBlock(grant,event);
        await forget(grant,event);
        if (!stillNeeded) await forgetIntent(grant,times);
        removed++;
      } catch (error) {
        await validate(); // A lost lease must abort rather than continue to write.
        failures++;
      }
    }
  }
  if (failures) throw new Error('calendar_release_incomplete');
  // A modified or out-of-range block needs review before credentials are revoked.
  if (config.mode === 'remove' && ledger.size) throw new Error('calendar_cleanup_needs_review');
  for (const grant of grants) {
    for (const times of desired.get(grant.id).values()) {
      const intent = await saveIntent(grant,times,'active');
      await validate();
      const event = await providers.createBlock(grant,{
        start:canonical(times.start),end:canonical(times.end),marker:config.marker,
        requestId:intent.request_id
      });
      if (!safeEvent(event,config.marker) || interval(event).start !== times.start || interval(event).end !== times.end)
        throw new Error('calendar_invalid_receipt');
      await save(grant,event);
      created++;
    }
  }
  // Never decline an event without sufficient evidence that a prior commitment
  // existed before the invitation and that the invitation is external/new.
  const targets = new Set(grants.map(g=>email(g.email)));
  for (const grant of grants) for (const event of snapshots.get(grant.id)) {
    if (event.status !== 'pending' || event.marker || !interval(event) || interval(event).start <= now) continue;
    const conflicts = commitments.filter(c => c.event.uid && event.uid && (c.event.uid !== event.uid || c.times.start !== interval(event).start) && overlaps(c.times,interval(event)));
    if (!conflicts.length) continue;
    attention++;
    if (config.mode !== 'decline' || event.recurring || !event.uid || !event.etag || !email(event.organizer) ||
        targets.has(email(event.organizer)) || !Number.isFinite(parse(event.created)) || parse(event.created) <= parse(config.since) ||
        parse(event.created) > now || !conflicts.some(c => Number.isFinite(parse(c.event.updated)) && parse(c.event.updated) < parse(event.created))) continue;
    await validate();
    await providers.declineInvite(grant,event);
    declined++;
    attention--;
  }
  return {created,removed,declined,attention};
}
