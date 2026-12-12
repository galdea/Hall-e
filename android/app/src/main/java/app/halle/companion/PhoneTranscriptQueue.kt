package app.halle.companion

import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.time.Instant
import java.util.Locale
import java.util.UUID

internal const val ON_DEVICE_TRANSCRIPTION = "on-device"
private const val PHONE_IMPORT_LIMIT = 512 * 1024

/** One queue per verified Imba-Context origin/user. Audio is read only by the local recognizer. */
internal class PhoneTranscriptQueue(private val storage: CalendarStorage, private val files: AccountTranscriptCache?,
    private val canPublish: () -> Boolean = { true }, private val supportsParts: () -> Boolean = { false }) {
    fun state(id: String): JSONObject? = storage.getString("phone-text-$id")?.let(::JSONObject)
    fun localText(id: String): String? = files?.read(id)
    fun hasLocalText(id: String): Boolean = files?.contains(id) == true
    fun ids(): List<String> = storage.keys("phone-text-").map { it.removePrefix("phone-text-") }
    /** True when chunks were skipped, so the stored text has gaps and the source audio must be kept. */
    fun isIncomplete(id: String): Boolean = state(id)?.optBoolean("incomplete") == true
    fun canRetry(id: String): Boolean = state(id)?.let {
        it.optString("phase") == "failed" && it.optString("problem") !in setOf("too_large", "removed", "conflict", "missing_audio")
    } == true

    fun statusText(id: String): String? = state(id)?.let { job ->
        when (job.getString("phase")) {
            // One tap: nothing here asks for an action, so each phase says what Imba-Context is doing right now.
            "waiting" -> "Transcribiendo en este teléfono…"
            "ready" -> if (canPublish()) "Guardando en tu cuenta…"
                else "Tu servicio Imba-Context todavía no admite esta importación. El texto está guardado en el teléfono y puedes exportarlo."
            "synced" -> "Guardado en tu cuenta. Toca para leer la transcripción."
            else -> when (job.optString("problem")) {
                "too_large" -> {
                    val bytes = files?.byteCount(id) ?: 0L
                    when {
                        bytes > MAX_TRANSCRIPT_BYTES -> "El texto supera el máximo de 8 MiB por grabación. Puedes exportarlo completo desde este teléfono."
                        bytes > PHONE_IMPORT_LIMIT && !supportsParts() -> "El texto supera los 512 KiB de la carga directa. Puedes exportarlo completo desde este teléfono. Imba-Context reintentará la sincronización si el servicio admite transcripciones largas."
                        else -> "El servicio no aceptó el tamaño de esta transcripción. Puedes exportar el texto completo desde este teléfono."
                    }
                }
                "quota" -> "Falta espacio en tu cuenta Imba-Context para esta transcripción. Puedes liberar espacio y reintentar, o exportar el texto completo desde este teléfono."
                "removed" -> "Se eliminó la copia o la reunión en Imba-Context. El texto guardado sigue disponible para exportar."
                "conflict" -> "Imba-Context ya tiene otra versión. Conservamos ambas. Puedes exportar la de este teléfono."
                "integrity" -> "No pudimos verificar la copia de Imba-Context. Conservamos el texto completo aquí. Puedes reintentar o exportarlo."
                "missing_audio" -> "No se encontró el audio completo de esta grabación."
                "empty" -> "No se detectó voz. El audio sigue en este teléfono."
                "speech_permission" -> "Android requiere permiso de micrófono para transcribir el archivo en este teléfono. No se grabará audio nuevo. Toca Reintentar para permitirlo."
                "model" -> job.optNullableString("detail") ?: "No se pudo completar la transcripción en este teléfono. Revisa el modelo y el idioma y reintenta."
                else -> "No se pudo compartir esta transcripción. El original sigue en este teléfono. Puedes reintentar."
            }
        }
    }

    fun enqueue(id: String, meeting: String, personal: Boolean, locale: Locale = deviceLocale, capture: JSONObject? = null,
                onDeviceOnly: Boolean = false): Boolean = synchronized(lock) {
        require(UUID.fromString(id).toString() == id && UUID.fromString(meeting).toString() == meeting)
        if (state(id) != null) return@synchronized false
        val job = JSONObject().put("meeting",meeting).put("personal",personal).put("locale",locale.toLanguageTag())
            .put("phase","waiting").put("localId", id).put("onDeviceOnly", onDeviceOnly)
        if (capture != null) job.put("capture", capture)
        save(id,job)
        true
    }

    fun retry(id: String) = synchronized(lock) {
        val job = state(id) ?: return@synchronized
        if (!canRetry(id)) return@synchronized
        job.remove("problem")
        job.remove("detail")
        // Keep the chosen route and attempt history. Retrying local recognition
        // must not silently re-upload audio after the direct-cloud fallback.
        save(id,job.put("phase", if (localText(id) == null) "waiting" else "ready"))
    }

    /** Assign an identity to legacy failed jobs before constructing a retry notification. */
    fun notificationFailure(id: String): String? = synchronized(lock) {
        val job = state(id) ?: return@synchronized null
        if (!canRetry(id)) return@synchronized null
        val existing = job.optString("failureId")
        if (existing.isNotBlank()) existing else UUID.randomUUID().toString().also {
            save(id, job.put("failureId", it))
        }
    }

    fun retryFailure(id: String, failureId: String): Boolean = synchronized(lock) {
        if (failureId.isBlank() || state(id)?.optString("failureId") != failureId || !canRetry(id)) return@synchronized false
        retry(id)
        true
    }

    fun failureProblem(id: String, failureId: String): String? = synchronized(lock) {
        if (failureId.isBlank() || state(id)?.optString("failureId") != failureId || !canRetry(id)) null
        else state(id)?.optString("problem")
    }

    fun discard(id: String) = synchronized(lock) {
        check(storage.commit(mapOf("phone-text-$id" to null)))
        files?.remove(id)
        chunkCheckpointStore().clear(id)
    }

    fun forgetAccount(clearSettings: () -> Boolean): Boolean = synchronized(lock) {
        val cleared = clearSettings()
        val removed = files?.clear() ?: true
        chunkCheckpointStore().clearAll()
        cleared && removed
    }

    fun fail(id: String, reason: String, detail: String? = null) = synchronized(lock) {
        val job = state(id) ?: return@synchronized
        if (job.optString("phase") != "failed") job.put("failureId", UUID.randomUUID().toString())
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
            if (text.isBlank()) { chunkCheckpointStore().clear(id); fail(id,"empty"); return }
            // Recorded before the text is durable: a crash here must not leave a gap-ridden transcript looking whole.
            if (chunkCheckpointStore().load(id)?.skipped?.isNotEmpty() == true) save(id, job.put("incomplete", true))
            if (cached == null && files?.write(id,text) { active() && state(id)?.optString("phase") == "waiting" } != true) return
            chunkCheckpointStore().clear(id)
            val size = files?.byteCount(id) ?: return
            if (size > MAX_TRANSCRIPT_BYTES || (size > PHONE_IMPORT_LIMIT && !supportsParts())) { fail(id,"too_large"); return }
            job.remove("directAttempts")
            save(id,job.put("phase","ready"))
        }
    }

    fun markDirectFallback(id: String) = synchronized(lock) {
        val job = state(id) ?: return@synchronized
        if (job.optString("phase") != "waiting") return@synchronized
        save(id, job.put("directFallback", true))
    }

    fun recordDirectAttempt(id: String): Int = synchronized(lock) {
        val job = state(id) ?: return@synchronized 0
        val next = job.optInt("directAttempts", 0) + 1
        save(id, job.put("directAttempts", next))
        next
    }

    /** Stores a completed direct cloud transcript (e.g. fallback from provider_not_allowed) as ready to publish/export. */
    fun storeReadyDirect(
        id: String,
        meeting: String,
        personal: Boolean,
        locale: Locale,
        text: String,
        capture: JSONObject? = null
    ): Boolean = synchronized(lock) {
        require(UUID.fromString(id).toString() == id && UUID.fromString(meeting).toString() == meeting)
        val existing = state(id)
        if (existing?.optString("phase") == "synced") return@synchronized true
        // Text already recognized here is the one the owner was shown: a later direct result never replaces it.
        if (existing?.optString("phase") == "ready" && localText(id)?.isNotBlank() == true) return@synchronized true
        // The account dropped or duplicated this recording. Re-staging it would only queue the same refusal again.
        if (existing?.optString("phase") == "failed" && existing.optString("problem") in setOf("removed", "conflict")) {
            return@synchronized false
        }
        val job = existing ?: JSONObject().put("meeting", meeting).put("personal", personal)
            .put("locale", locale.toLanguageTag()).put("phase", "waiting").put("localId", id).also {
                if (capture != null) it.put("capture", capture)
            }
        if (text.isBlank()) {
            save(id, job)
            fail(id, "empty")
            return@synchronized false
        }
        val written = files?.write(id, text) { true } ?: false
        if (!written) return@synchronized false
        chunkCheckpointStore().clear(id)
        val size = files.byteCount(id) ?: return@synchronized false
        if (size > MAX_TRANSCRIPT_BYTES || (size > PHONE_IMPORT_LIMIT && !supportsParts())) {
            save(id, job)
            fail(id, "too_large")
            return@synchronized false
        }
        job.remove("problem")
        job.remove("detail")
        job.remove("directAttempts")
        save(id, job.put("phase", "ready"))
        true
    }

    fun chunkCheckpointStore(): ChunkCheckpointStore =
        files?.let { FileChunkCheckpointStore(it.checkpointDirectory) } ?: StorageChunkCheckpointStore(storage)

    /** An upgrade may now accept an earlier, explicitly opted-in recording whose local text was kept for export. */
    fun readyForService(id: String, canVerifyParts: Boolean = true): Boolean = synchronized(lock) {
        val job = state(id) ?: return@synchronized false
        if (job.optString("phase") == "failed" && job.optString("problem") == "too_large" && supportsParts() &&
            (files?.byteCount(id) ?: 0L) in (PHONE_IMPORT_LIMIT + 1L)..MAX_TRANSCRIPT_BYTES.toLong()) {
            job.remove("problem")
            save(id, job.put("phase", "ready"))
        }
        if (job.optString("phase") != "ready") return@synchronized false
        val size = files?.byteCount(id)
        size == null || size <= PHONE_IMPORT_LIMIT || (size <= MAX_TRANSCRIPT_BYTES && supportsParts() && canVerifyParts)
    }

    /** Send only text and accept only the matching target and complete representation. */
    fun publish(id: String, request: (String,String,JSONObject?,ByteArray?) -> JSONObject, verifyReadback: ((String, ByteArray) -> Unit)?,
                sourceAvailable: () -> Boolean = { true }): Boolean {
        val job = state(id) ?: return false
        if (job.getString("phase") != "ready" || !canPublish()) return false
        val meeting = job.getString("meeting")
        val importId = importID(id)
        val size = files?.byteCount(id) ?: run { fail(id,"local_storage"); return false }
        try {
            if (size > PHONE_IMPORT_LIMIT) {
                if (!supportsParts() || size > MAX_TRANSCRIPT_BYTES) { fail(id, "too_large"); return false }
                val verify = verifyReadback ?: return false
                val bytes = files.rawText(id) ?: throw IOException("La transcripción del teléfono no está disponible.")
                fun requireSource() {
                    if (state(id)?.optString("phase") != "ready" || !sourceAvailable()) {
                        throw IOException("La grabación ya no está disponible para sincronizar.")
                    }
                }
                val digest = publishPhoneTextParts(meeting, importId, bytes, { path, method, body, part ->
                    requireSource()
                    request(path, method, body, part)
                }, { path, expected ->
                    requireSource()
                    verify(path, expected)
                    requireSource()
                })
                job.put("sha256", digest).put("bytes", bytes.size)
            } else {
                val text = localText(id) ?: run { fail(id,"local_storage"); return false }
                val receipt = request(meetingPath(meeting) + "/imports/" + importId, "PUT", JSONObject().put("consent",true).put("transcript",text), null).getJSONObject("recording")
                if (receipt.optString("id") != importId || receipt.optString("meetingId") != meeting || receipt.optString("status") != "completed" ||
                    receipt.optString("source") != "local-import" || receipt.optNullableString("transcript") != text) {
                    throw IOException("Imba-Context did not confirm the saved transcript.")
                }
            }
            synchronized(lock) {
                if (state(id)?.optString("phase") == "ready") {
                    job.remove("capture")
                    save(id,job.put("phase","synced").put("importId",importId))
                }
            }
            return true
        } catch (_: PhoneTextIntegrityException) {
            fail(id, "integrity")
            return false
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
        /** The account-side id of a phone recording's imported transcript. Derived, so a replay addresses the same row. */
        fun importID(recordingId: String): String =
            UUID.nameUUIDFromBytes("halle-phone-transcript/$recordingId".toByteArray(Charsets.UTF_8)).toString()
        fun capture(recording: MobileMeeting, project: AccountProject?): JSONObject {
            val start = recording.recordingStartedAtMs ?: recording.scheduledStartAtMs ?: recording.createdAtMs
            return JSONObject().put("title",recording.title).put("kind","capture")
                .put("startAt",Instant.ofEpochMilli(start).toString())
                .put("endAt",Instant.ofEpochMilli(start + recording.durationMs.coerceAtLeast(1)).toString())
                .put("deleted",false).put("baseRevision",0)
                .put("mutationId", personalCaptureMutationId(recording.id))
                .put("localId", recording.id).also {
                    stageProject(it,project?.let(::ProjectChange),null)
                }
        }
    }
}

private class StorageChunkCheckpointStore(private val storage: CalendarStorage) : ChunkCheckpointStore {
    override fun load(key: String): ChunkTranscriptionCheckpoint? =
        storage.getString("phone-chunk-cp-$key")?.let {
            runCatching { ChunkTranscriptionCheckpoint.fromJson(JSONObject(it)) }.getOrNull()
        }

    override fun save(key: String, checkpoint: ChunkTranscriptionCheckpoint) {
        storage.commit(mapOf("phone-chunk-cp-$key" to checkpoint.json().toString()))
    }

    override fun clear(key: String) {
        storage.commit(mapOf("phone-chunk-cp-$key" to null))
    }

    override fun clearAll() {
        val keys = storage.keys("phone-chunk-cp-")
        if (keys.isNotEmpty()) storage.commit(keys.associateWith { null })
    }
}

internal fun personalCaptureMutationId(recordingId: String): String =
    UUID.nameUUIDFromBytes("halle-personal-capture-mutation/$recordingId".toByteArray(Charsets.UTF_8)).toString()
