package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import java.text.Normalizer
import java.util.Locale
import java.util.UUID

/** One [CalendarStorage] per origin and account. No phone-only names enter this registry unless the user copies one. */
internal class AccountProjectRegistry(private val store: CalendarStorage) {
    companion object {
        private const val SNAPSHOT = "registry-projects"
        private const val VERSION = "registry-version"
        private const val PREFIX = "registry-change-"
        private val lock = Any()
        private val versionFormat = Regex("[0-9a-f]{32}")
        private val marks = Regex("\\p{M}+")
        private val whitespace = Regex("[\\s\\p{Z}\\uFEFF]+")
        fun nameKey(name: String): String = Normalizer.normalize(name, Normalizer.Form.NFKD).replace(marks, "")
            .lowercase(Locale.ROOT).replace(whitespace, " ").trim()

        fun validName(raw: String): String {
            val name = raw.trim()
            require(name.isNotEmpty() && name.length <= 120 && name.none { it.code < 32 || it.code == 127 } &&
                nameKey(name).isNotEmpty()) { "Usa un nombre de 1 a 120 caracteres, sin caracteres de control." }
            return name
        }

        private fun validateRecord(row: JSONObject): JSONObject {
            val raw = row.getString("id")
            require(UUID.fromString(raw).toString() == raw && row.getInt("revision") >= 1)
            require(row.get("archived") is Boolean && row.get("deleted") is Boolean && row.has("name"))
            if (!row.isNull("name")) validName(row.getString("name"))
            return row
        }
    }

    private fun records() = JSONArray(store.getString(SNAPSHOT) ?: "[]").objects()
    private fun changes() = store.keys(PREFIX).mapNotNull { key -> store.getString(key)?.let { key.removePrefix(PREFIX) to JSONObject(it) } }
    private fun save(edits: Map<String, String?>) = check(store.commit(edits)) { "Phone storage is unavailable." }

    fun summary(): JSONArray = synchronized(lock) {
        val rows = records().filter { !it.optBoolean("deleted") && !it.isNull("name") }.associateBy { it.getString("id") }.toMutableMap()
        for ((id, change) in changes()) {
            val row = rows[id] ?: JSONObject().put("id", id).put("archived", false).put("revision", 0)
            if (change.has("name") && (!change.has("problem") || !row.has("name"))) row.put("name", change.getString("name"))
            if (change.has("archived") && !change.has("problem")) row.put("archived", change.getBoolean("archived"))
            if (!row.has("name")) row.put("name", change.optString("previousName", id))
            row.put("pending", true)
            if (change.has("problem")) row.put("problem", change.getString("problem"))
            if (change.has("meetings")) row.put("meetings", change.getInt("meetings"))
            if (change.optBoolean("deleted")) row.put("pendingDelete", true)
            rows[id] = row
        }
        JSONArray(rows.values.sortedBy { nameKey(it.getString("name")) }.map { it.put("pending", it.optBoolean("pending")) })
    }

    /** The confirmed IDs on the registry supersede meeting-derived labels, including archives and tombstones. */
    fun selectable(legacy: List<AccountProject>): List<AccountProject> = synchronized(lock) {
        val records = records()
        val ids = records.map { it.getString("id") }.toSet()
        (records.filter { !it.getBoolean("archived") && !it.getBoolean("deleted") }.mapNotNull(AccountProject::read) +
            legacy.filter { it.id.toString() !in ids }).distinctBy { it.id }.sortedBy { nameKey(it.name) }
    }

    fun create(raw: String): UUID = synchronized(lock) {
        val name = validName(raw)
        val key = nameKey(name)
        val existing = summary().objects().firstOrNull { nameKey(it.getString("name")) == key }
        if (existing != null) {
            check(!existing.optBoolean("archived") && !existing.has("problem") && !existing.optBoolean("pendingDelete")) {
                "Ese nombre ya pertenece a otro proyecto."
            }
            return UUID.fromString(existing.getString("id"))
        }
        val id = UUID.randomUUID()
        save(mapOf(PREFIX + id to JSONObject().put("baseRevision", 0).put("name", name).toString()))
        id
    }

    /** First-save invitations must never adopt a different project's UUID by name. */
    fun createDistinct(raw: String): UUID = synchronized(lock) {
        val name = validName(raw)
        check(summary().objects().none { nameKey(it.getString("name")) == nameKey(name) }) {
            "Ya existe un proyecto con ese nombre. Elige otro antes de invitar."
        }
        val id = UUID.randomUUID()
        save(mapOf(PREFIX + id to JSONObject().put("baseRevision", 0).put("name", name).put("strictCreate", true).toString()))
        id
    }

    /** Confirm only this new ID. A duplicate-name adoption is never permission to invite. */
    fun confirmDistinctCreate(id: UUID, rawName: String, request: (String, String, JSONObject?, ByteArray?) -> JSONObject) {
        val name = validName(rawName)
        val key = id.toString()
        val change = synchronized(lock) { store.getString(PREFIX + key)?.let(::JSONObject) }
        if (change == null) {
            val confirmed = synchronized(lock) { records().firstOrNull { it.optString("id") == key } }
            check(confirmed != null && !confirmed.optBoolean("deleted") && !confirmed.optBoolean("archived") &&
                confirmed.optInt("revision") > 0 && nameKey(confirmed.optString("name")) == nameKey(name)) {
                "No se pudo confirmar el proyecto original. No se enviaron invitaciones."
            }
            return
        }
        check(!change.has("problem") && change.optInt("baseRevision", -1) == 0 && nameKey(change.optString("name")) == nameKey(name))
        val body = JSONObject(change.toString()).apply { remove("previousName"); remove("strictCreate") }
        val row = try {
            validateRecord(request("/projects/$key", "PUT", body, null).getJSONObject("project"))
        } catch (error: AccountHttpError) {
            val current = error.project?.let(::validateRecord)
            if (error.reason == "revision_conflict" && current != null && current.optString("id") == key &&
                current.optInt("revision") > 0 && satisfied(current, body)) current else throw error
        }
        check(row.getString("id") == key && row.getInt("revision") > 0 && satisfied(row, body)) {
            "El servidor devolvió otro proyecto. No se enviaron invitaciones."
        }
        receipt(key, row)
    }

    fun edit(id: UUID, revision: Int, name: String? = null, archived: Boolean? = null, delete: Boolean = false) = synchronized(lock) {
        require(if (delete) name == null && archived == null else name != null || archived != null)
        val row = records().firstOrNull { it.getString("id") == id.toString() }
        check(row != null && !row.getBoolean("deleted") && row.getInt("revision") == revision && !row.isNull("name")) {
            "El proyecto cambió. Ábrelo de nuevo."
        }
        check(store.getString(PREFIX + id) == null) { "Resuelve el cambio pendiente primero." }
        val body = JSONObject().put("baseRevision", revision).put("previousName", row.getString("name"))
        name?.let { body.put("name", validName(it)) }
        archived?.let { body.put("archived", it) }
        if (delete) body.put("deleted", true)
        save(mapOf(PREFIX + id to body.toString()))
    }

    fun discardConflict(id: UUID) = synchronized(lock) {
        val existing = store.getString(PREFIX + id)?.let(::JSONObject)
        check(existing?.has("problem") == true)
        save(mapOf(PREFIX + id to null))
    }

    /** Removes a revoked/offboarded shared project from the local registry cache immediately. */
    fun purgeProject(projectId: String): Boolean = synchronized(lock) {
        val cleanId = projectId.trim()
        if (cleanId.isEmpty()) return@synchronized false
        val current = records()
        val kept = current.filterNot { it.optString("id").equals(cleanId, ignoreCase = true) }
        val removed = kept.size != current.size
        val changeKeys = store.keys(PREFIX).filter { it.removePrefix(PREFIX).equals(cleanId, ignoreCase = true) }
        if (!removed && changeKeys.isEmpty()) return@synchronized false
        val edits = mutableMapOf<String, String?>()
        if (removed) {
            edits[SNAPSHOT] = JSONArray(kept).toString()
            edits[VERSION] = null
        }
        for (key in changeKeys) edits[key] = null
        save(edits)
        removed
    }

    private fun satisfied(row: JSONObject, body: JSONObject): Boolean {
        if (body.optBoolean("deleted")) return row.getBoolean("deleted")
        return !row.getBoolean("deleted") && (!body.has("name") || row.optNullableString("name") == body.getString("name")) &&
            (!body.has("archived") || row.getBoolean("archived") == body.getBoolean("archived"))
    }

    private fun receipt(id: String, row: JSONObject) = synchronized(lock) {
        val records = records().filter { it.getString("id") != row.getString("id") } + row
        save(mapOf(SNAPSHOT to JSONArray(records).toString(), PREFIX + id to null, VERSION to null))
    }

    fun sync(request: (String, String, JSONObject?, ByteArray?) -> JSONObject) {
        val pending = synchronized(lock) { changes().filter { !it.second.has("problem") } }
        for ((id, change) in pending) {
            val body = JSONObject(change.toString()).apply { remove("previousName"); remove("strictCreate") }
            try {
                val row = validateRecord(request("/projects/$id", "PUT", body, null).getJSONObject("project"))
                check(row.getString("id") == id && satisfied(row, body) && row.getInt("revision") > body.getInt("baseRevision"))
                receipt(id, row)
            } catch (error: AccountHttpError) {
                if (error.status !in listOf(400, 404, 409, 422)) throw error
                val current = error.project?.let(::validateRecord)
                // A create by the other client can adopt that client's canonical spelling and UUID.
                val adoption = !change.optBoolean("strictCreate") && error.reason == "name_taken" && body.getInt("baseRevision") == 0 && current != null &&
                    !current.getBoolean("archived") && !current.getBoolean("deleted") && current.optNullableString("name")?.let(::nameKey) == nameKey(body.getString("name"))
                val replay = error.reason == "revision_conflict" && current != null && current.getString("id") == id &&
                    current.getInt("revision") > body.getInt("baseRevision") && satisfied(current, body)
                if (current != null && (adoption || replay)) { receipt(id, current); continue }
                val archivedMatch = error.reason == "name_taken" && body.getInt("baseRevision") == 0 && current?.optBoolean("archived") == true
                change.put("problem", if (archivedMatch) "archived_project" else error.reason ?: "rejected")
                error.meetings?.let { change.put("meetings", it) }
                synchronized(lock) { save(mapOf(PREFIX + id to change.toString(), VERSION to null)) }
            }
        }
        val version = synchronized(lock) { store.getString(VERSION)?.takeIf { versionFormat.matches(it) } }
        val result = request(if (version == null) "/projects" else "/projects?since=$version", "GET", null, null)
        val returned = result.getString("version")
        require(versionFormat.matches(returned))
        if (result.opt("unchanged") == true) { check(version == returned); return }
        val rows = result.getJSONArray("projects").objects().map(::validateRecord)
        require(rows.map { it.getString("id") }.distinct().size == rows.size)
        synchronized(lock) {
            val edits = mutableMapOf<String, String?>(SNAPSHOT to JSONArray(rows).toString(), VERSION to returned)
            // A 404 on its own could be an unsupported route. An authenticated full list proves the ID is gone.
            val live = rows.filterNot { it.getBoolean("deleted") }.map { it.getString("id") }.toSet()
            for ((id, change) in changes()) {
                if (change.optString("problem") == "not_found" && change.optBoolean("deleted") && id !in live) edits[PREFIX + id] = null
            }
            save(edits)
        }
    }
}
