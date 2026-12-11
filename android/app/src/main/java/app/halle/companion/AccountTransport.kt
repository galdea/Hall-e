package app.halle.companion

import android.content.Context
import org.json.JSONObject
import java.io.IOException
import java.net.URI
import java.net.URL
import java.security.MessageDigest
import javax.net.ssl.HttpsURLConnection

internal fun ByteArray.hex() = joinToString("") { "%02x".format(it) }

internal data class AccountSession(val origin: String, val userId: String, val token: String, val expiresAt: Long, val email: String? = null) {
    // The same opaque subject on two different servers must never share files or an outbox.
    val scope: String get() = MessageDigest.getInstance("SHA-256").digest(("$origin\n$userId").toByteArray()).hex()
    fun json() = JSONObject().put("origin", origin).put("userId", userId).put("token", token).put("expiresAt", expiresAt).apply { email?.let { put("email", it) } }
    /**
     * Equality means "the same login": the expiry is left out, because the service renews it
     * ([AccountSessions.adoptExpiry]) and every `current() == held` guard must keep passing for a
     * screen or sync that captured the session before the renewal. Expiry is still checked where it
     * matters, through [AccountSessions.current] and explicit `expiresAt` comparisons.
     */
    override fun equals(other: Any?) = other is AccountSession && origin == other.origin &&
        userId == other.userId && token == other.token && email == other.email
    override fun hashCode() = java.util.Objects.hash(origin, userId, token, email)
    companion object {
        fun from(origin: String, data: JSONObject) = AccountSession(accountOrigin(origin), data.getString("userId"),
            data.getString("token"), data.getLong("expiresAt"), data.optNullableString("email")?.trim()?.lowercase(java.util.Locale.ROOT))
    }
}

internal fun accountOrigin(raw: String): String {
    val uri = URI(raw.trim())
    require(uri.scheme.equals("https", true) && uri.host != null && uri.userInfo == null &&
        uri.rawQuery == null && uri.rawFragment == null && uri.path.trimEnd('/') in listOf("", "/account/v1")) {
        "Enter an HTTPS server address without a user, query or fragment."
    }
    return URI("https", null, uri.host.lowercase(java.util.Locale.ROOT), if (uri.port == 443) -1 else uri.port,
        null, null, null).toASCIIString()
}

internal class AccountHttpError(
    val status: Int,
    val reason: String?,
    val project: JSONObject? = null,
    val meetings: Int? = null,
    val purgeCaches: Boolean = false,
    val projectId: String? = null,
    val revokedShareTokens: List<String> = emptyList(),
) : IOException("Account service returned HTTP $status")

/**
 * Is this failure the phone's own connectivity, rather than the service's?
 *
 * Only these may be reported as "no connection". A TLS failure, a captive portal, a proxy or a
 * service that is simply down all arrive as an [IOException] too, and telling someone with four
 * bars to check their connection sends them to look in the wrong place.
 */
internal fun isOfflineFailure(error: Throwable?): Boolean =
    generateSequence(error) { it.cause.takeIf { cause -> cause !== it } }.take(8).any {
        it is java.net.UnknownHostException || it is java.net.ConnectException ||
            it is java.net.SocketTimeoutException || it is java.net.NoRouteToHostException ||
            it is java.net.PortUnreachableException
    }

internal object AccountTransport {
    fun request(origin: String, path: String, method: String = "GET", token: String? = null,
                body: JSONObject? = null, bytes: ByteArray? = null): JSONObject =
        exchange(origin, path, method, token, body, bytes) { conn ->
            val raw = conn.inputStream.bufferedReader().use { it.readText() }
            if (raw.isBlank()) JSONObject() else JSONObject(raw)
        }

    /**
     * `PUT …/photos/{id}` with the picture's own bytes. The service checks the declared type
     * against the file's magic bytes, so the real media type is sent, not a generic one, and the
     * client's own measurements travel beside it in [headers].
     */
    fun sendPhoto(origin: String, path: String, token: String, bytes: ByteArray, contentType: String,
                  headers: Map<String, String>): JSONObject =
        exchange(origin, path, "PUT", token, null, bytes, contentType, headers) { conn ->
            val raw = conn.inputStream.bufferedReader().use { it.readText() }
            if (raw.isBlank()) JSONObject() else JSONObject(raw)
        }

    /**
     * `GET …/photos/{id}`: the bytes of one photo, for a thumbnail or the full-screen view. Refuses
     * anything that is not an image the service said it stored, and anything over [limit].
     */
    fun readPhoto(session: AccountSession, path: String, limit: Int, stillWanted: () -> Boolean): ByteArray {
        check(stillWanted())
        return exchange(session.origin, path, "GET", session.token, null, null, null, emptyMap()) { conn ->
            val media = conn.contentType?.substringBefore(';')?.trim()?.lowercase(java.util.Locale.ROOT)
            if (media !in setOf("image/jpeg", "image/png")) throw IOException("Unexpected photo media type")
            val out = java.io.ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            conn.inputStream.use { source ->
                while (true) {
                    val n = source.read(buffer)
                    if (n < 0) break
                    out.write(buffer, 0, n)
                    if (out.size() > limit) throw IOException("Photo is larger than expected")
                    check(stillWanted())
                }
            }
            out.toByteArray()
        }
    }

    /** A `GET` whose success reply is `text/plain` (a stored transcript). Errors are JSON, as with [request]. */
    fun requestText(origin: String, path: String, token: String): String =
        exchange(origin, path, "GET", token, null, null) { conn ->
            conn.inputStream.use { transcriptText(conn.contentType, it) }
        }

    fun verifyPhoneText(session: AccountSession, path: String, expected: ByteArray, requireOwner: () -> Unit) {
        requireOwner()
        exchange(session.origin, path, "GET", session.token, null, null) { conn ->
            conn.inputStream.use { verifyPhoneTextStream(conn.contentType, it, expected, requireOwner) }
        }
    }

    /** Authenticated full-file playback. Verify the receipt before handing a descriptor to the audio player. */
    fun readAudio(session: AccountSession, meetingId: String, id: String, expectedHash: String, target: java.io.OutputStream,
                  stillActive: () -> Boolean) {
        require(expectedHash.matches(Regex("[a-f0-9]{64}")) && java.util.UUID.fromString(id).toString() == id)
        check(stillActive())
        exchange(session.origin, meetingPath(meetingId) + "/recordings/$id/audio", "GET", session.token, null, null) { conn ->
            val size = conn.contentLengthLong
            check(size in 1..256L * 1024 * 1024 && conn.contentType?.substringBefore(';') in setOf("audio/mp4", "audio/wav"))
            val digest = MessageDigest.getInstance("SHA-256")
            var received = 0L
            val buffer = ByteArray(64 * 1024)
            conn.inputStream.use { source ->
                while (true) {
                    val n = source.read(buffer)
                    if (n < 0) break
                    received += n
                    check(received <= size && stillActive())
                    digest.update(buffer, 0, n)
                    target.write(buffer, 0, n)
                }
            }
            check(received == size && digest.digest().hex() == expectedHash && stillActive())
        }
    }

    private fun <T> exchange(origin: String, path: String, method: String, token: String?,
                             body: JSONObject?, bytes: ByteArray?, read: (HttpsURLConnection) -> T): T =
        exchange(origin, path, method, token, body, bytes, null, emptyMap(), read)

    private fun <T> exchange(origin: String, path: String, method: String, token: String?,
                             body: JSONObject?, bytes: ByteArray?, mediaType: String?,
                             headers: Map<String, String>, read: (HttpsURLConnection) -> T): T {
        val conn = URL(accountOrigin(origin) + "/account/v1" + path).openConnection() as HttpsURLConnection
        try {
            conn.instanceFollowRedirects = false
            conn.useCaches = false
            conn.connectTimeout = 12000
            conn.readTimeout = 45000
            conn.requestMethod = method
            token?.let { conn.setRequestProperty("Authorization", "Bearer $it") }
            // Only values this app composed: a header never carries anything a service or a file said.
            for ((name, value) in headers) {
                require(name.matches(Regex("[A-Za-z0-9-]{1,64}")) && value.matches(Regex("[A-Za-z0-9 ._:/-]{1,128}")))
                conn.setRequestProperty(name, value)
            }
            val payload = bytes ?: body?.toString()?.toByteArray()
            if (payload != null) {
                conn.doOutput = true
                conn.setRequestProperty("Content-Type",
                    mediaType ?: if (bytes == null) "application/json" else "application/octet-stream")
                conn.setFixedLengthStreamingMode(payload.size)
                conn.outputStream.use { it.write(payload) }
            }
            if (conn.responseCode !in 200..299) {
                val error = runCatching { conn.errorStream?.bufferedReader()?.use { JSONObject(it.readText()) } }.getOrNull()
                val tokens = error?.optJSONArray("revokedShareTokens")?.toNonBlankStringList().orEmpty()
                throw AccountHttpError(
                    status = conn.responseCode,
                    reason = error?.optNullableString("error"),
                    project = error?.optJSONObject("project"),
                    meetings = (error?.opt("meetings") as? Number)?.toInt()?.takeIf { it >= 0 },
                    purgeCaches = error?.optBoolean("purgeCaches") == true,
                    projectId = error?.optNullableString("projectId") ?: error?.optNullableString("revokedProjectId"),
                    revokedShareTokens = tokens,
                )
            }
            return read(conn)
        } finally { conn.disconnect() }
    }
}

internal class AccountSessions(
    context: Context,
    private val decrypt: (String) -> ByteArray = { AndroidVault.open(ALIAS, it) },
    private val encrypt: (ByteArray) -> String = { AndroidVault.seal(ALIAS, it) },
) {
    private val app = context.applicationContext
    private val prefs = context.getSharedPreferences("account-sessions-v1", Context.MODE_PRIVATE)
    var lastOrigin: String
        get() = prefs.getString("origin", null) ?: BuildConfig.ACCOUNT_ORIGIN
        set(value) { check(prefs.edit().putString("origin", accountOrigin(value)).commit()) }

    private fun read(key: String) = prefs.getString(key, null)?.let { encoded ->
        runCatching { JSONObject(String(decrypt(encoded), Charsets.UTF_8)) }.getOrNull()
    }
    /** Opaque local generation of the active login. No credentials or account identifier leave native code. */
    fun activeStamp(): String? = prefs.getString("active", null)?.let { value ->
        prefs.getString("activeStamp", null) ?: MessageDigest.getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8)).hex()
    }
    fun observeActive(listener: android.content.SharedPreferences.OnSharedPreferenceChangeListener) =
        prefs.registerOnSharedPreferenceChangeListener(listener)
    fun unobserveActive(listener: android.content.SharedPreferences.OnSharedPreferenceChangeListener) =
        prefs.unregisterOnSharedPreferenceChangeListener(listener)

    /** A prior successful login can retain its service when upgrading a build without a packaged endpoint. */
    fun loginOrigin(packaged: String = BuildConfig.ACCOUNT_ORIGIN): String? =
        (stored()?.origin ?: packaged.takeIf { it.isNotBlank() } ?: prefs.getString("authenticatedOrigin", null))
            ?.let { runCatching { accountOrigin(it) }.getOrNull() }

    private fun encrypted(data: JSONObject) = encrypt(data.toString().toByteArray())
    /** Access to the stored identity for local sign-out only; network callers use current(). */
    fun stored(): AccountSession? = synchronized(lock) {
        read("active")?.let { runCatching { AccountSession.from(it.getString("origin"), it) }.getOrNull() }
    }
    fun current(): AccountSession? = stored()?.takeIf { it.expiresAt > System.currentTimeMillis() }
    /** Apply a local account-scoped action only while the same login is still active. */
    internal fun withCurrent(stamp: String, session: AccountSession, action: () -> Boolean): Boolean = synchronized(lock) {
        if (activeStamp() != stamp || current() != session) false else action()
    }
    fun save(value: AccountSession) = synchronized(lock) {
        val switchingOwner = stored()?.scope != value.scope
        check(prefs.edit().putString("active", encrypted(value.json())).remove("activeStamp").putString("origin", value.origin).putString("authenticatedOrigin", value.origin).commit())
        if (switchingOwner) {
            ReminderScheduler.clearOwner(app)
            PhoneTranscriptReminder.cancel(app)
        }
    }

    /**
     * Adopts the later `expiresAt` that `GET auth/session` returns once the service has renewed [value], so a phone in
     * regular use is not signed out after the first 30 days. Only the same login (same token) is extended, never
     * shortened, and [activeStamp] is kept: renewal is the same login, so open screens and a running recording go on.
     */
    fun adoptExpiry(value: AccountSession, expiresAt: Long): Boolean = synchronized(lock) {
        val stored = stored() ?: return@synchronized false
        if (stored.token != value.token || stored.scope != value.scope || expiresAt <= stored.expiresAt ||
            stored.expiresAt <= System.currentTimeMillis()) return@synchronized false
        val stamp = activeStamp()
        check(prefs.edit().putString("activeStamp", stamp).putString("active", encrypted(stored.copy(expiresAt = expiresAt).json())).commit())
        true
    }
    private fun hasPendingRevocation(value: AccountSession): Boolean =
        prefs.all.keys.filter { it.startsWith("revoke-") }.any { key ->
            read(key)?.let { data ->
                runCatching { AccountSession.from(data.getString("origin"), data) }.getOrNull() == value
            } == true
        }

    fun logout(value: AccountSession, revoke: Boolean) = synchronized(lock) {
        // The stored copy carries the latest (possibly renewed) expiry; a held value may predate it.
        val current = stored()?.takeIf { it == value }
        if (current == null) {
            // A background 401 may have cleared `active` just before the user tapped "Cerrar sesión".
            // Still queue server-side revocation for an unexpired token without disturbing any newer login.
            if (revoke && value.expiresAt > System.currentTimeMillis() && !hasPendingRevocation(value)) {
                check(prefs.edit().putString("revoke-" + java.util.UUID.randomUUID(), encrypted(value.json())).commit())
            }
            return@synchronized false
        }
        val edit = prefs.edit().remove("active").remove("activeStamp").remove("browser").putString("authenticatedOrigin", current.origin)
        if (revoke && current.expiresAt > System.currentTimeMillis() && !hasPendingRevocation(current)) {
            edit.putString("revoke-" + java.util.UUID.randomUUID(), encrypted(current.json()))
        }
        check(edit.commit())
        ReminderScheduler.clearOwner(app)
        PhoneTranscriptReminder.cancel(app)
        true
    }
    fun revokePending(send: (AccountSession) -> Unit = { value ->
        AccountTransport.request(value.origin, "/auth/logout", "POST", value.token, JSONObject())
    }) {
        var firstError: Exception? = null
        prefs.all.keys.filter { it.startsWith("revoke-") }.sorted().forEach { key ->
            val data = read(key) ?: run { prefs.edit().remove(key).commit(); return@forEach }
            val value = runCatching { AccountSession.from(data.getString("origin"), data) }.getOrNull()
                ?: run { prefs.edit().remove(key).commit(); return@forEach }
            if (value.expiresAt > System.currentTimeMillis()) {
                try { send(value) }
                catch (e: AccountHttpError) {
                    if (e.status != 401) { if (firstError == null) firstError = e; return@forEach }
                } catch (e: Exception) {
                    if (firstError == null) firstError = e
                    return@forEach
                }
            }
            check(prefs.edit().remove(key).commit())
        }
        firstError?.let { throw it }
    }
    fun browserPending() = read("browser")
    fun browserPending(value: JSONObject?) {
        check(prefs.edit().putString("browser", value?.let(::encrypted)).commit())
    }
    companion object {
        private val lock = Any()
        private const val ALIAS = "halle.private.account.credentials.v1"
    }
}
