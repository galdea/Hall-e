package app.halle.companion

import org.json.JSONObject
import java.text.Normalizer
import java.util.Locale

/** Metadata already present in this account's Hall-e meeting cache, never a mail query. */
internal object ProjectSetupCandidates {
    private val email = Regex("[A-Z0-9._%+\\-]+@[A-Z0-9.\\-]+\\.[A-Z]{2,}", RegexOption.IGNORE_CASE)
    private val marks = Regex("\\p{M}+")
    private fun normalize(value: String) = Normalizer.normalize(value, Normalizer.Form.NFKD)
        .replace(marks, "").lowercase(Locale.ROOT)
    private fun words(value: String) = normalize(value).split(Regex("[^a-z0-9]+"))
        .filter { it.length >= 3 }.toSet()

    fun people(meetings: List<JSONObject>, projectName: String, search: String = ""): List<String> {
        val projectTerms = words(projectName)
        val query = normalize(search.trim())
        val matches = linkedSetOf<String>()
        for (meeting in meetings) {
            val context = meeting.optString("title") + " " + (meeting.optJSONObject("project")?.optString("name") ?: "")
            val relevant = projectTerms.isNotEmpty() && projectTerms.any { it in words(context) }
            val participants = listOf("participants", "attendees").flatMap { key ->
                val array = meeting.optJSONArray(key) ?: return@flatMap emptyList()
                (0 until array.length()).mapNotNull { index ->
                    when (val value = array.opt(index)) {
                        is String -> value
                        is JSONObject -> value.optString("email")
                        else -> null
                    }
                }
            }
            for (raw in participants) for (match in email.findAll(raw)) {
                val address = match.value.lowercase(Locale.ROOT)
                if ((query.isEmpty() && relevant) || (query.isNotEmpty() && (address.contains(query) || normalize(context).contains(query)))) {
                    matches += address
                }
            }
        }
        return matches.sorted().take(100)
    }
}
