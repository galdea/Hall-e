package app.halle.companion

import android.accounts.Account
import android.content.Context
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.tasks.Tasks
import java.util.concurrent.TimeUnit
import com.google.android.gms.common.api.Scope
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.text.Normalizer
import java.util.Locale

/** Consent and remembered choice are local to the signed-in owner; tokens are never stored here. */
internal class GmailProjectSuggestions(private val context: Context, private val owner: String) {
    data class Person(val email: String, val sender: Boolean)
    private val links = LinkedGoogleCalendars(context, owner)
    private val prefs = context.getSharedPreferences("linked-google-calendars-$owner", Context.MODE_PRIVATE)
    private fun key(email: String) = email.trim().lowercase(Locale.ROOT)
    fun emails(): List<String> = links.emails()
    fun generation(): Long = links.generation()
    fun remembered(email: String): Boolean = key(email) in emails() && prefs.getBoolean("suggestions:" + key(email), false)
    /** Forget locally; revoking a Google grant could also revoke the user's calendar grant. */
    fun forget(email: String) { check(prefs.edit().remove("suggestions:" + key(email)).commit()) }
    fun request(email: String): AuthorizationRequest {
        require(key(email) in emails())
        return AuthorizationRequest.builder().setAccount(Account(key(email), "com.google"))
            .setRequestedScopes(listOf(Scope(SCOPE))).build()
    }
    /** Call only after explicit consent and after checking the initiating owner/dialog is still active. */
    fun accept(email: String, result: AuthorizationResult, remember: Boolean): String? {
        if (key(email) !in emails() || result.hasResolution() || !result.grantedScopes.contains(SCOPE)) return null
        val token = result.accessToken?.takeIf { it.isNotBlank() } ?: return null
        check(prefs.edit().putBoolean("suggestions:" + key(email), remember).commit())
        return token
    }
    /** No resolution is launched by this worker-only lookup. */
    fun silentToken(email: String): String? {
        if (!remembered(email)) return null
        val result = Tasks.await(Identity.getAuthorizationClient(context).authorize(request(email)), 25, TimeUnit.SECONDS)
        return result.accessToken?.takeIf { !result.hasResolution() && result.grantedScopes.contains(SCOPE) && it.isNotBlank() }
    }
    /** Worker thread only. Call only following an explicit choice; stillValid must include owner, dialog and link generation. */
    fun search(email: String, token: String, projectName: String, stillValid: () -> Boolean): List<Person> {
        require(key(email) in emails() && token.isNotBlank())
        val terms = GmailMetadataPeople.terms(projectName)
        if (terms.isEmpty()) return emptyList()
        fun guard() { if (!stillValid() || key(email) !in emails()) throw IOException("Suggestion request cancelled") }
        fun get(path: String): JSONObject {
            guard()
            val connection = URL("https://gmail.googleapis.com/gmail/v1/users/me/$path").openConnection() as HttpURLConnection
            try {
                connection.instanceFollowRedirects = false
                connection.connectTimeout = 10000; connection.readTimeout = 10000
                connection.setRequestProperty("Authorization", "Bearer $token")
                if (connection.responseCode != 200) throw IOException("Gmail metadata unavailable")
                val text = connection.inputStream.bufferedReader().use { reader ->
                    val chars = CharArray(256_001)
                    var count = 0
                    while (count < chars.size) {
                        val read = reader.read(chars, count, chars.size - count)
                        if (read < 0) break
                        count += read
                    }
                    if (count == chars.size) throw IOException("Gmail metadata response too large")
                    String(chars, 0, count)
                }
                guard()
                return JSONObject(text)
            } finally { connection.disconnect() }
        }
        val profile = get("profile?fields=emailAddress")
        if (!profile.optString("emailAddress").trim().equals(key(email), ignoreCase = true)) throw IOException("Gmail account mismatch")
        // Gmail disallows q with gmail.metadata. Inspect at most 25 recent message headers locally.
        val listing = get("messages?maxResults=25&fields=messages(id)")
        val rows = listing.optJSONArray("messages")
        val people = linkedMapOf<String, Boolean>()
        for (index in 0 until minOf(rows?.length() ?: 0, 25)) {
            guard()
            val id = rows?.optJSONObject(index)?.optString("id").orEmpty()
            if (!id.matches(Regex("[A-Za-z0-9_-]{1,128}"))) continue
            val encoded = URLEncoder.encode(id, "UTF-8")
            val detail = get("messages/$encoded?format=metadata&metadataHeaders=Subject&metadataHeaders=From&metadataHeaders=To&metadataHeaders=Cc&fields=payload(headers)")
            for ((address, sender) in GmailMetadataPeople.fromMessage(detail, terms, key(email))) {
                people[address] = people[address] == true || sender
            }
        }
        guard()
        return people.entries.filterNot { it.key in emails() }.sortedBy { it.key }.take(100).map { Person(it.key, it.value) }
    }
    companion object { const val SCOPE = "https://www.googleapis.com/auth/gmail.metadata" }
}

/** Pure parsing: never return the owner's own address or people from unrelated subjects. */
internal object GmailMetadataPeople {
    private val address = Regex("[A-Z0-9._%+\\-]+@[A-Z0-9.\\-]+\\.[A-Z]{2,}", RegexOption.IGNORE_CASE)
    private fun normal(value: String) = Normalizer.normalize(value, Normalizer.Form.NFKD)
        .replace(Regex("\\p{M}+"), "").lowercase(Locale.ROOT)
    fun terms(project: String): Set<String> = normal(project).split(Regex("[^a-z0-9]+"))
        .filter { it.length >= 3 }.take(8).toSet()
    fun fromMessage(message: JSONObject, terms: Set<String>, ownerEmail: String): Map<String, Boolean> {
        if (terms.isEmpty()) return emptyMap()
        val headers = message.optJSONObject("payload")?.optJSONArray("headers") ?: return emptyMap()
        val subjects = mutableListOf<String>()
        val addresses = mutableListOf<Pair<String, Boolean>>()
        for (i in 0 until headers.length()) {
            val header = headers.optJSONObject(i) ?: continue
            when (header.optString("name").lowercase(Locale.ROOT)) {
                "subject" -> subjects += header.optString("value")
                "from" -> addresses += header.optString("value") to true
                "to", "cc" -> addresses += header.optString("value") to false
            }
        }
        val subjectTerms = terms(subjects.joinToString(" "))
        if (!terms.all(subjectTerms::contains)) return emptyMap()
        val result = linkedMapOf<String, Boolean>()
        for ((value, sender) in addresses) {
            val matches = address.findAll(value).toList()
            for (match in matches) {
                val email = match.value.lowercase(Locale.ROOT)
                if (email != ownerEmail.lowercase(Locale.ROOT)) {
                    result[email] = result[email] == true || (sender && matches.size == 1)
                }
            }
        }
        return result
    }
}
