export function archiveStorageLimit(env) {
  const configured = Number(env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER ?? 128 * 1024 * 1024);
  return Number.isSafeInteger(configured) && configured >= 0 ? configured : 0;
}

// A capture can have a published copy and several alternative pending versions.
// Reserve at least its current size or the sum of its live drafts, whichever is larger.
// Project the proposed write inside the same SQL statement that admits it. All lookups
// use owner/entry keys and only the owner's (at most four) live draft headers are grouped.
// The counter row is maintained by triggers that no-op while it is absent, so an owner the
// backfill has not reached yet falls back to counting their published bytes directly, rather
// than reading as NULL (a permanent 507) or as zero (an unmetered account). The fallback adds
// the document rows that account-usage.sql cannot see: a multipart import stores an empty
// transcript there and carries its real size in account_import_documents.
export function libraryCapacity(env, owner, {entry = null, importBytes = 0, published = null,
    reserved = 0, committing = null} = {}) {
  const sql = `(WITH quota(owner,entry,import_bytes,published,reserved,committing,now_ms,ceiling) AS (VALUES(?,?,?,?,?,?,?,?)),
    changes(id,published,reserved) AS (
      SELECT d.id,NULL,d.reserved_bytes FROM quota q JOIN account_archive_uploads d ON d.user_id=q.owner
      WHERE d.expires_at>q.now_ms AND (d.id IS NOT q.entry OR d.generation IS NOT q.committing)
      UNION ALL SELECT entry,published,reserved FROM quota WHERE entry IS NOT NULL
    ), per_entry AS (
      SELECT id,MAX(published) AS published,SUM(reserved) AS reserved FROM changes GROUP BY id
    ), projected AS (
      SELECT p.published,p.reserved,CASE WHEN a.sha256 IS NULL THEN 0 ELSE a.bytes+a.structured_bytes END AS current
      FROM per_entry p CROSS JOIN quota q LEFT JOIN account_transcript_archives a ON a.user_id=q.owner AND a.id=p.id
    )
    SELECT COALESCE(usage.bytes,(
        COALESCE((SELECT SUM(length(CAST(i.transcript AS BLOB))) FROM account_transcript_imports i
          WHERE i.user_id=q.owner AND i.transcript IS NOT NULL),0) +
        COALESCE((SELECT SUM(d.bytes) FROM account_import_documents d WHERE d.user_id=q.owner),0) +
        COALESCE((SELECT SUM(a.bytes+a.structured_bytes) FROM account_transcript_archives a
          WHERE a.user_id=q.owner AND a.sha256 IS NOT NULL),0))) + q.import_bytes +
      COALESCE((SELECT SUM(MAX(COALESCE(published,current),reserved)-current) FROM projected),0) <= q.ceiling
    FROM quota q LEFT JOIN account_transcript_usage usage ON usage.user_id=q.owner)`;
  return { sql, args:[owner,entry,importBytes,published,reserved,committing,Date.now(),archiveStorageLimit(env)] };
}
