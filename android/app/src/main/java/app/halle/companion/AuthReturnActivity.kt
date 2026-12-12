package app.halle.companion

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import org.json.JSONObject
import java.net.URI
import java.net.URLDecoder
import java.security.MessageDigest
import java.util.Base64

/** Where the account service sends the browser back once a provider sign-in has finished. */
internal const val BROWSER_RETURN_PATH = "/account/v1/auth/browser/return"

/**
 * The link's `ref`: the first 16 characters of base64url (no padding) of `SHA-256(pollToken)`.
 *
 * It names the attempt without carrying it. The confirmation code still only means something to the
 * phone that started the attempt, so a link aimed at a phone that started no attempt is ignored.
 */
internal fun browserReturnRef(pollToken: String): String =
    Base64.getUrlEncoder().withoutPadding()
        .encodeToString(MessageDigest.getInstance("SHA-256").digest(pollToken.toByteArray(Charsets.UTF_8)))
        .take(16)

/**
 * The eight-digit confirmation code [link] carries for the attempt in [pending], or null.
 *
 * Null for everything else: no attempt pending, another service's host, a path the manifest's
 * `pathPrefix` also matches, a missing or repeated parameter, a code that is not eight digits, and a
 * `ref` that belongs to another attempt. Pure, so the whole matrix is a unit test.
 */
internal fun browserReturnCode(link: String?, pending: JSONObject?): String? {
    if (link == null || pending == null) return null
    val pollToken = pending.optNullableString("pollToken")?.takeIf { it.isNotEmpty() } ?: return null
    val origin = runCatching { URI(accountOrigin(pending.getString("origin"))) }.getOrNull() ?: return null
    val uri = runCatching { URI(link) }.getOrNull() ?: return null
    val host = uri.host ?: return null
    if (!"https".equals(uri.scheme, ignoreCase = true) || uri.userInfo != null || uri.rawFragment != null) return null
    if (!host.equals(origin.host, ignoreCase = true) || httpsPort(uri) != httpsPort(origin)) return null
    if (uri.rawPath != BROWSER_RETURN_PATH) return null
    val code = onlyParameter(uri.rawQuery, "code")?.takeIf { it.matches(Regex("[0-9]{8}")) } ?: return null
    val ref = onlyParameter(uri.rawQuery, "ref") ?: return null
    if (!MessageDigest.isEqual(ref.toByteArray(Charsets.UTF_8),
            browserReturnRef(pollToken).toByteArray(Charsets.UTF_8))) return null
    return code
}

/** The default port is written either way, so a URL with `:443` is the same service as one without. */
internal fun httpsPort(uri: URI) = if (uri.port == 443) -1 else uri.port

/** The single value of [name] in [rawQuery]; null when the query holds none or several. */
private fun onlyParameter(rawQuery: String?, name: String): String? =
    rawQuery.orEmpty().split('&').filter { it.isNotEmpty() }.mapNotNull { part ->
        val cut = part.indexOf('=')
        val key = decoded(if (cut < 0) part else part.substring(0, cut))
        if (key != name) null else decoded(if (cut < 0) "" else part.substring(cut + 1))
    }.singleOrNull()

private fun decoded(raw: String): String? = runCatching { URLDecoder.decode(raw, "UTF-8") }.getOrNull()

/**
 * The browser's way back into Imba-Context after a Google or Microsoft sign-in.
 *
 * The service returns to `https://<account origin>/account/v1/auth/browser/return?code=…&ref=…`, an
 * Android App Link verified against that service's own `assetlinks.json`: a custom scheme could be
 * claimed by any other app on the phone, and a confirmation code must only ever reach this one.
 *
 * This activity holds no state and shows nothing. It checks the link against the attempt this phone
 * started, leaves the code beside that attempt and hands the screen to [AccountCalendarActivity],
 * which finishes the sign-in. Nothing from the link is forwarded: the intent it starts carries no
 * data from outside, so being exported adds no reachable surface. With no attempt pending — the
 * link arrived from anywhere else — it does nothing at all.
 *
 * On a build whose account host is not the packaged one, Android never verifies the filter, the link
 * opens in the browser and the typed-code fallback finishes the sign-in instead.
 */
open class AuthReturnActivity : Activity() {
    /** Every screen of this app is Spanish, whatever language the phone is in. See [spanishContext]. */
    override fun attachBaseContext(base: android.content.Context) { super.attachBaseContext(spanishContext(base)) }

    internal open fun accountSessions() = AccountSessions(this)

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        handle(intent)
        finish()
    }

    override fun onNewIntent(next: Intent?) {
        super.onNewIntent(next)
        setIntent(next)
        handle(next)
        finish()
    }

    private fun handle(source: Intent?) {
        val sessions = runCatching { accountSessions() }.getOrNull() ?: return
        val pending = runCatching { sessions.browserPending() }.getOrNull() ?: return
        val link = source?.takeIf { it.action == Intent.ACTION_VIEW }?.dataString
        browserReturnCode(link, pending)?.let { code ->
            runCatching { sessions.browserPending(pending.put("returnedCode", code)) }
        }
        runCatching {
            startActivity(Intent(this, AccountCalendarActivity::class.java)
                .putExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, true)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP))
        }
    }
}
