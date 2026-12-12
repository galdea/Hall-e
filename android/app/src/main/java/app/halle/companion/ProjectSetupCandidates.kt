package app.halle.companion

import org.json.JSONObject
import java.text.Normalizer
import java.util.Locale

/** Metadata already present in this account's Imba-Context meeting cache, never a mail query. */
internal object ProjectSetupCandidates {
    data class Suggestion(val address: String, val meetings: Int)
    private val email = Regex("[A-Z0-9._%+\\-]+@[A-Z0-9.\\-]+\\.[A-Z]{2,}", RegexOption.IGNORE_CASE)
    private val marks = Regex("\\p{M}+")
    private fun normalize(value: String) = Normalizer.normalize(value, Normalizer.Form.NFKD)
        .replace(marks, "").lowercase(Locale.ROOT)
    private fun phrase(value: String) = normalize(value).split(Regex("[^a-z0-9]+"))
        .filter { it.isNotEmpty() }.joinToString(" ")

    fun address(raw: String): String? = email.matchEntire(raw.trim())?.value?.lowercase(Locale.ROOT)

    fun suggestions(meetings: List<JSONObject>, projectName: String, search: String = "", excluded: Set<String> = emptySet()): List<Suggestion> {
        val project = phrase(projectName)
        val query = normalize(search.trim())
        val blocked = excluded.map { it.trim().lowercase(Locale.ROOT) }.toSet()
        val counts = linkedMapOf<String, Int>()
        val seen = mutableSetOf<String>()
        for ((index, meeting) in meetings.withIndex()) {
            if (meeting.optString("status").equals("cancelled", true) || meeting.optString("responseStatus").equals("declined", true)) continue
            val title = phrase(meeting.optString("title"))
            val assigned = phrase(meeting.optJSONObject("project")?.optString("name") ?: "")
            val relevant = project.length >= 3 && if (assigned.isNotEmpty()) assigned == project
                else (" $title ").contains(" $project ")
            val context = meeting.optString("title") + " " + (meeting.optJSONObject("project")?.optString("name") ?: "")
            val id = meeting.optString("id").ifBlank { "index:$index" }
            if (!seen.add(id)) continue
            val participants = listOf("participants", "attendees").flatMap { key ->
                val array = meeting.optJSONArray(key) ?: return@flatMap emptyList()
                (0 until array.length()).mapNotNull { i ->
                    when (val value = array.opt(i)) {
                        is String -> value
                        is JSONObject -> if (value.optBoolean("isSelf") || value.optString("responseStatus").equals("declined", true)) null else value.optString("email")
                        else -> null
                    }
                }
            }
            val found = mutableSetOf<String>()
            for (raw in participants) for (match in email.findAll(raw)) {
                val address = match.value.lowercase(Locale.ROOT)
                val local = address.substringBefore('@')
                if (address in blocked || address.endsWith(".calendar.google.com") || local in setOf("noreply", "no-reply", "mailer-daemon", "notifications")) continue
                if ((query.isEmpty() && relevant) || (query.isNotEmpty() && (address.contains(query) || normalize(context).contains(query)))) found += address
            }
            for (address in found) counts[address] = (counts[address] ?: 0) + 1
        }
        return counts.map { Suggestion(it.key, it.value) }.sortedWith(compareByDescending<Suggestion> { it.meetings }.thenBy { it.address }).take(100)
    }

    fun people(meetings: List<JSONObject>, projectName: String, search: String = ""): List<String> =
        suggestions(meetings, projectName, search).map { it.address }
}
