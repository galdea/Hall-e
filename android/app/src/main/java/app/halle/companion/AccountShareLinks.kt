package app.halle.companion

import org.json.JSONObject
import java.io.IOException
import java.net.URI
import java.util.UUID

/** `…/meetings/{m}/recordings/{r}/shares`. Both identifiers are checked before they reach a path. */
internal fun sharesPath(meetingId: String, recordingId: String): String {
    require(UUID.fromString(recordingId).toString().equals(recordingId, true))
    return meetingPath(meetingId) + "/recordings/" + recordingId + "/shares"
}

/** A share identifier only ever goes back into a path of this service's own making. */
private fun shareSegment(shareId: String): String {
    require(shareId.matches(Regex("[A-Za-z0-9_-]{1,64}")))
    return shareId
}

/**
 * Is [raw] shaped like a share page this service mints — `https://…/s/<43-character token>`?
 *
 * The URL arrives from the network and is about to be copied and handed to another app, so it is
 * checked like any link the phone did not write: HTTPS, nobody's credentials in it, nothing but the
 * token in the path. The host is deliberately not pinned to the account service's API origin: the
 * share page is served from the operator's `ACCOUNT_PUBLIC_ORIGIN`, which may legitimately be a
 * custom domain while the app talks to another name.
 */
internal fun isShareUrl(raw: String): Boolean {
    val uri = runCatching { URI(raw) }.getOrNull() ?: return false
    if (!"https".equals(uri.scheme, ignoreCase = true) || uri.userInfo != null) return false
    if (uri.host.isNullOrBlank() || uri.rawQuery != null || uri.rawFragment != null) return false
    val path = uri.rawPath.orEmpty()
    if (!path.startsWith(SHARE_PREFIX)) return false
    return path.removePrefix(SHARE_PREFIX).matches(Regex("[A-Za-z0-9_-]{43}"))
}

/** The service's public page for one transcript, and the 256-bit token that opens it. */
private const val SHARE_PREFIX = "/s/"

/**
 * The public, read-only link for one recording's transcript (S6a).
 *
 * The service shows the URL once, when it is created, and keeps only its hash: so this phone keeps
 * the copy it was handed, which is the only way the link can be copied a second time. The store
 * belongs to one account and origin, like everything else in [CalendarStorage], and is wiped with it
 * on sign-out or account deletion.
 *
 * A link is a capability: turning it off is the only way to take it back, and an already-sent link
 * cannot be recalled. Every screen that offers one says so.
 */
internal sealed interface ShareLinkPlan {
    data class Reuse(val url: String) : ShareLinkPlan
    data class ReplaceRemote(val activeShareIds: List<String>) : ShareLinkPlan
    data object CreateNew : ShareLinkPlan
}

internal class AccountShareLinks(
    private val storage: CalendarStorage,
    private val encrypt: (ByteArray) -> String = { raw -> String(raw, Charsets.UTF_8) },
    private val decrypt: (String) -> ByteArray = { encoded -> encoded.toByteArray(Charsets.UTF_8) },
) {
    private fun key(meetingId: String, recordingId: String) = "share-$meetingId/$recordingId"

    private fun encodeRecord(value: JSONObject): String =
        ENCRYPTED_PREFIX + encrypt(value.toString().toByteArray(Charsets.UTF_8))

    private fun decodeRecord(raw: String): JSONObject? {
        val jsonText = if (raw.startsWith(ENCRYPTED_PREFIX)) {
            runCatching { String(decrypt(raw.removePrefix(ENCRYPTED_PREFIX)), Charsets.UTF_8) }.getOrNull()
                ?: return null
        } else {
            raw
        }
        return runCatching { JSONObject(jsonText) }.getOrNull()
    }

    /** `{shareId, url, expiresAt?}` (epoch ms) as the service returned it, or null when none is live. */
    fun link(meetingId: String, recordingId: String): JSONObject? =
        storage.getString(key(meetingId, recordingId))?.let(::decodeRecord)

    /** Live local copy that has not expired; drops stale expired copies so the caller re-checks remote state. */
    fun activeLink(meetingId: String, recordingId: String, nowMs: Long = System.currentTimeMillis()): JSONObject? {
        val stored = link(meetingId, recordingId) ?: return null
        val expiresAt = stored.optLong("expiresAt", 0L)
        if (expiresAt > 0L && expiresAt <= nowMs) {
            storage.commit(mapOf(key(meetingId, recordingId) to null))
            return null
        }
        return stored
    }

    /**
     * Queries the account service for active shares (`revokedAt == null` and not expired) so a device
     * without a local copy detects links created on another device instead of creating duplicates.
     */
    fun activeRemoteShareIds(
        meetingId: String,
        recordingId: String,
        nowMs: Long = System.currentTimeMillis(),
        request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
    ): List<String> {
        val reply = request(sharesPath(meetingId, recordingId), "GET", null, null)
        val rows = reply.optJSONArray("shares") ?: return emptyList()
        return buildList {
            for (i in 0 until rows.length()) {
                val item = rows.optJSONObject(i) ?: continue
                val shareId = item.optNullableString("shareId")?.takeIf { it.matches(Regex("[A-Za-z0-9_-]{1,64}")) } ?: continue
                val revokedAt = if (item.isNull("revokedAt")) 0L else item.optLong("revokedAt", 0L)
                val expiresAt = if (item.isNull("expiresAt")) 0L else item.optLong("expiresAt", 0L)
                if (revokedAt <= 0L && (expiresAt <= 0L || expiresAt > nowMs)) add(shareId)
            }
        }
    }

    /** Resolves whether to reuse the cached local URL, replace a remote link minted elsewhere, or create a new link. */
    fun resolvePlan(
        meetingId: String,
        recordingId: String,
        nowMs: Long = System.currentTimeMillis(),
        request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
    ): ShareLinkPlan {
        activeLink(meetingId, recordingId, nowMs)?.optNullableString("url")?.takeIf(::isShareUrl)?.let {
            return ShareLinkPlan.Reuse(it)
        }
        val remoteIds = activeRemoteShareIds(meetingId, recordingId, nowMs, request)
        return if (remoteIds.isNotEmpty()) ShareLinkPlan.ReplaceRemote(remoteIds) else ShareLinkPlan.CreateNew
    }

    /** Revokes remote share IDs (treating 404/410 as already gone) and creates one new share link. */
    fun replaceRemoteAndCreate(
        meetingId: String,
        recordingId: String,
        timeZone: String,
        remoteShareIds: List<String>,
        days: Int = DEFAULT_DAYS,
        request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
    ): JSONObject {
        for (shareId in remoteShareIds.distinct()) {
            try {
                request(sharesPath(meetingId, recordingId) + "/" + shareSegment(shareId), "DELETE", null, null)
            } catch (error: AccountHttpError) {
                if (error.status != 404 && error.status != 410) throw error
            }
        }
        check(storage.commit(mapOf(key(meetingId, recordingId) to null))) { "Phone storage is unavailable." }
        return create(meetingId, recordingId, timeZone, days, request)
    }

    /**
     * Creates the link and keeps what the service returned. [timeZone] is this phone's IANA zone, so
     * the page can state the expiry in the day the reader shares with whoever sent it.
     */
    fun create(meetingId: String, recordingId: String, timeZone: String, days: Int = DEFAULT_DAYS,
               request: (String, String, JSONObject?, ByteArray?) -> JSONObject): JSONObject {
        require(days in 1..365)
        val body = JSONObject().put("expiresInDays", days).put("timeZone", timeZone)
        val reply = request(sharesPath(meetingId, recordingId), "POST", body, null)
        val url = reply.optNullableString("url")?.takeIf(::isShareUrl)
            ?: throw IOException("The reply carried no share link this phone would hand on.")
        val shareId = reply.optNullableString("shareId")?.takeIf { it.matches(Regex("[A-Za-z0-9_-]{1,64}")) }
            ?: throw IOException("The share link carried no usable identifier.")
        val stored = JSONObject().put("shareId", shareId).put("url", url)
        // Epoch milliseconds, as the service sends them; a zero or missing value simply goes unsaid.
        reply.optLong("expiresAt", 0L).takeIf { it > 0 }?.let { stored.put("expiresAt", it) }
        check(storage.commit(mapOf(key(meetingId, recordingId) to encodeRecord(stored)))) { "Phone storage is unavailable." }
        return stored
    }

    /**
     * Turns the link off. A link the service no longer holds (404, or already gone) is off as far as
     * anyone with the URL is concerned, so the local copy goes with it rather than lingering as an
     * offer to copy a dead link.
     */
    fun revoke(meetingId: String, recordingId: String,
               request: (String, String, JSONObject?, ByteArray?) -> JSONObject): Boolean {
        val stored = link(meetingId, recordingId) ?: return false
        try {
            request(sharesPath(meetingId, recordingId) + "/" + shareSegment(stored.getString("shareId")), "DELETE", null, null)
        } catch (error: AccountHttpError) {
            if (error.status != 404 && error.status != 410) throw error
        }
        check(storage.commit(mapOf(key(meetingId, recordingId) to null))) { "Phone storage is unavailable." }
        return true
    }

    /**
     * Purges locally cached share links matching any revoked share ID / `/s/<token>` or any
     * purged shared-project meeting ID, without making network calls (the server already revoked them).
     */
    fun purgeRevoked(
        revokedShareTokens: Collection<String> = emptyList(),
        meetingIds: Collection<String> = emptyList(),
    ): Int {
        val tokens = revokedShareTokens.map { it.trim() }.filter { it.isNotEmpty() }.toSet()
        val meetings = meetingIds.map { it.trim().lowercase(java.util.Locale.ROOT) }.filter { it.isNotEmpty() }.toSet()
        if (tokens.isEmpty() && meetings.isEmpty()) return 0
        val edits = mutableMapOf<String, String?>()
        for (k in storage.keys("share-")) {
            val raw = storage.getString(k) ?: continue
            val obj = decodeRecord(raw)
            val shareId = obj?.optNullableString("shareId")
            val urlToken = obj?.optNullableString("url")?.let(::extractShareTokenFromUrl)
            val meetingId = k.removePrefix("share-").substringBefore('/').trim().lowercase(java.util.Locale.ROOT)
            if ((shareId != null && shareId in tokens) ||
                (urlToken != null && urlToken in tokens) ||
                meetingId in meetings
            ) {
                edits[k] = null
            }
        }
        if (edits.isEmpty()) return 0
        check(storage.commit(edits)) { "Phone storage is unavailable." }
        return edits.size
    }

    companion object {
        /** The default the contract names; the service applies it when no value is sent. */
        const val DEFAULT_DAYS = 30
        internal const val KEY_ALIAS = "halle.private.share.links.v1"
        private const val ENCRYPTED_PREFIX = "v1:"

        internal fun extractShareTokenFromUrl(url: String): String? {
            val uri = runCatching { URI(url) }.getOrNull() ?: return null
            val path = uri.rawPath.orEmpty()
            if (!path.startsWith(SHARE_PREFIX)) return null
            return path.removePrefix(SHARE_PREFIX).takeIf { it.isNotEmpty() }
        }
    }
}
