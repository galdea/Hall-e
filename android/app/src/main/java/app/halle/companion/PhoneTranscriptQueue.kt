package app.halle.companion

import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.time.Instant
import java.util.Locale
import java.util.UUID

internal const val ON_DEVICE_TRANSCRIPTION = "on-device"
private const val PHONE_IMPORT_LIMIT = 512 * 1024

/** One queue per verified Hall-e origin/user. Audio is read only by the local recognizer. */
internal class PhoneTranscriptQueue(private val storage: CalendarStorage, private val files: AccountTranscriptCache?,
    private val canPublish: () -> Boolean = { true }) {
    fun state(id: String): JSONObject? = storage.getString("phone-text-$id")?.let(::JSONObject)
    fun localText(id: String): String? = files?.read(id)
    fun hasLocalText(id: String): Boolean = files?.contains(id) == true
    fun ids(): List<String> = storage.keys("phone-text-").map { it.removePrefix("phone-text-") }
    fun canRetry(id: String): Boolean = state(id)?.let {
        it.optString("phase") == "failed" && it.optString("problem") !in setOf("too_large", "removed", "conflict", "missing_audio")
    } == true

    fun statusText(id: String): String? = state(id)?.let { job ->
        when (job.getString("phase")) {
            "waiting" -> "Abre y mantén Hall-e visible para transcribir en este teléfono."
            "ready" -> if (canPublish()) "Texto guardado en el teléfono. Pendiente de sincronizar con Hall-e."
                else "Texto guardado en el teléfono. Se compartirá cuando tu servicio Hall-e admita esta importación."
            "synced" -> "Transcripción disponible en tu cuenta Hall-e. El audio se conserva en este teléfono."
            else -> when (job.optString("problem")) {
                "too_large" -> "El texto supera los 512 KiB que admite esta importación. Puedes exportarlo desde este teléfono."
                "quota" -> "Tu cuenta Hall-e está llena. Conservamos el texto y el audio aquí. Libera espacio y reintenta."
                "removed" -> "Se eliminó la copia o la reunión en Hall-e. El texto guardado sigue disponible para exportar."
                "conflict" -> "Hall-e ya tiene otra versión. Conservamos ambas. Puedes exportar la de este teléfono."
                "missing_audio" -> "No se encontró el audio completo de esta grabación."
                "empty" -> "No se detectó voz. El audio sigue en este teléfono."
                "model" -> job.optNullableString("detail") ?: "No se pudo completar la transcripción en este teléfono. Revisa el modelo y el idioma y reintenta."
                else -> "No se pudo compartir esta transcripción. El original sigue en este teléfono. Puedes reintentar."
            }
        }
    }

    fun enqueue(id: String, meeting: String, personal: Boolean, locale: Locale = Locale.getDefault(), capture: JSONObject? = null): Boolean = synchronized(lock) {
        require(UUID.fromString(id).toString() == id && UUID.fromString(meeting).toString() == meeting)
        if (state(id) != null) return@synchronized false
        val job = JSONObject().put("meeting",meeting).put("personal",personal).put("locale",locale.toLanguageTag()).put("phase","waiting")
        if (capture != null) job.put("capture", capture)
        save(id,job)
        true
    }

    fun retry(id: String) = synchronized(lock) {
        val job = state(id) ?: return@synchronized
        if (!canRetry(id)) return@synchronized
        job.remove("problem")
        job.remove("detail")
        save(id,job.put("phase", if (localText(id) == null) "waiting" else "ready"))
    }

    fun discard(id: String) = synchronized(lock) {
        check(storage.commit(mapOf("phone-text-$id" to null)))
        files?.remove(id)
    }

    fun forgetAccount(clearSettings: () -> Boolean): Boolean = synchronized(lock) {
        val cleared = clearSettings()
        val removed = files?.clear() ?: true
        cleared && removed
    }

    fun fail(id: String, reason: String, detail: String? = null) = synchronized(lock) {
        val job = state(id) ?: return@synchronized
        if (detail != null) job.put("detail", detail)
        save(id,job.put("phase","failed").put("problem",reason))
    }

    /** Checkpoint the final text first. A lost upload acknowledgment never starts recognition again. */
    fun recognize(id: String, file: File, active: () -> Boolean, recognizer: (File, Locale) -> String) {
        val job = state(id) ?: return
        if (job.optString("phase") != "waiting" || !active()) return
        val cached = localText(id)
        val text = cached ?: recognizer(file, Locale.forLanguageTag(job.getString("locale")))
        synchronized(lock) {
            if (!active() || state(id)?.optString("phase") != "waiting") return
            if (text.isBlank()) { fail(id,"empty"); return }
            if (cached == null && files?.write(id,text) { active() && state(id)?.optString("phase") == "waiting" } != true) return
            if (text.toByteArray(Charsets.UTF_8).size > PHONE_IMPORT_LIMIT) { fail(id,"too_large"); return }
            save(id,job.put("phase","ready"))
        }
    }

    /** Send text alone and accept only a receipt identifying the expected owner-scoped meeting, ID and exact bytes. */
    fun publish(id: String, request: (String,String,JSONObject?,ByteArray?) -> JSONObject): Boolean {
        val job = state(id) ?: return false
        if (job.getString("phase") != "ready" || !canPublish()) return false
        val text = localText(id) ?: run { fail(id,"local_storage"); return false }
        val meeting = job.getString("meeting")
        val importId = UUID.nameUUIDFromBytes("halle-phone-transcript/$id".toByteArray(Charsets.UTF_8)).toString()
        try {
            val receipt = request(meetingPath(meeting) + "/imports/" + importId, "PUT", JSONObject().put("consent",true).put("transcript",text), null).getJSONObject("recording")
            if (receipt.optString("id") != importId || receipt.optString("meetingId") != meeting || receipt.optString("status") != "completed" ||
                receipt.optString("source") != "local-import" || receipt.optNullableString("transcript") != text) {
                throw IOException("Hall-e did not confirm the saved transcript.")
            }
            synchronized(lock) {
                if (state(id)?.optString("phase") == "ready") {
                    job.remove("capture")
                    save(id,job.put("phase","synced").put("importId",importId))
                }
            }
            return true
        } catch (error: AccountHttpError) {
            val reason = when (error.status) {
                404,410 -> "removed"
                409 -> "conflict"
                413 -> "too_large"
                507 -> "quota"
                400,403,422 -> "rejected"
                else -> throw error
            }
            fail(id,reason)
            return false
        }
    }

    private fun save(id: String, job: JSONObject) {
        check(storage.commit(mapOf("phone-text-$id" to job.toString()))) { "No se pudo guardar el estado de la transcripción." }
    }

    companion object {
        private val lock = Any()
        fun capture(recording: MobileMeeting, project: AccountProject?): JSONObject {
            val start = recording.recordingStartedAtMs ?: recording.scheduledStartAtMs ?: recording.createdAtMs
            return JSONObject().put("title",recording.title).put("kind","capture")
                .put("startAt",Instant.ofEpochMilli(start).toString())
                .put("endAt",Instant.ofEpochMilli(start + recording.durationMs.coerceAtLeast(1)).toString())
                .put("deleted",false).put("baseRevision",0).put("mutationId",UUID.randomUUID().toString()).also {
                    stageProject(it,project?.let(::ProjectChange),null)
                }
        }
    }
}
