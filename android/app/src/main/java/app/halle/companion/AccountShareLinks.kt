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
 * Is [raw] the public page of the service this account is signed in to? The URL arrives from the
 * network, and it is about to be copied and handed to another app, so it is checked like any other
 * link the phone did not write.
 */
internal fun isShareUrl(raw: String, origin: String): Boolean {
    val service = runCatching { URI(accountOrigin(origin)) }.getOrNull() ?: return false
    val uri = runCatching { URI(raw) }.getOrNull() ?: return false
    val host = uri.host ?: return false
    val path = uri.rawPath.orEmpty()
    return "https".equals(uri.scheme, ignoreCase = true) && uri.userInfo == null &&
        host.equals(service.host, ignoreCase = true) && httpsPort(uri) == httpsPort(service) &&
        path.startsWith("/s/") && path.length > "/s/".length
}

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
internal class AccountShareLinks(private val storage: CalendarStorage, private val origin: String) {
    private fun key(meetingId: String, recordingId: String) = "share-$meetingId/$recordingId"

    /** `{shareId, url, expiresAt?}` as the service returned it, or null when no link is active. */
    fun link(meetingId: String, recordingId: String): JSONObject? =
        storage.getString(key(meetingId, recordingId))?.let { runCatching { JSONObject(it) }.getOrNull() }

    /**
     * Creates the link and keeps what the service returned. [timeZone] is this phone's IANA zone, so
     * the page can state the expiry in the day the reader shares with whoever sent it.
     */
    fun create(meetingId: String, recordingId: String, timeZone: String, days: Int = DEFAULT_DAYS,
               request: (String, String, JSONObject?, ByteArray?) -> JSONObject): JSONObject {
        require(days in 1..365)
        val body = JSONObject().put("expiresInDays", days).put("timeZone", timeZone)
        val reply = request(sharesPath(meetingId, recordingId), "POST", body, null)
        val url = reply.optNullableString("url")?.takeIf { isShareUrl(it, origin) }
            ?: throw IOException("The share link did not come from this account service.")
        val shareId = reply.optNullableString("shareId")?.takeIf { it.matches(Regex("[A-Za-z0-9_-]{1,64}")) }
            ?: throw IOException("The share link carried no usable identifier.")
        val stored = JSONObject().put("shareId", shareId).put("url", url)
        reply.optNullableString("expiresAt")?.let { stored.put("expiresAt", it) }
        check(storage.commit(mapOf(key(meetingId, recordingId) to stored.toString()))) { "Phone storage is unavailable." }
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

    companion object {
        /** The default the contract names; the service applies it when no value is sent. */
        const val DEFAULT_DAYS = 30
    }
}
