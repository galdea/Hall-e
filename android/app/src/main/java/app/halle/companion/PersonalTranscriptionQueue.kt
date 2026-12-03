package app.halle.companion

import org.json.JSONObject
import java.time.Instant
import java.util.UUID

/** A consent is scoped to one service account and one opt-in. Re-enabling never opts older audio back in. */
internal data class PersonalTranscriptionConsent(val id: String, val provider: String)

internal class PersonalTranscriptionQueue(private val scope: String, private val storage: CalendarStorage) {
    private val providers = setOf("deepgram", "speechmatics")

    fun consent(): PersonalTranscriptionConsent? = storage.getString("personal-transcription-default")?.let {
        val value = JSONObject(it)
        val id = value.optString("id")
        val provider = value.optString("provider")
        if (id.startsWith(scope + "/") && provider in providers) PersonalTranscriptionConsent(id, provider) else null
    }

    fun setDefault(provider: String?) = synchronized(lock) {
        require(provider == null || provider in providers)
        val data = provider?.let { JSONObject().put("id", "$scope/${UUID.randomUUID()}").put("provider", it).toString() }
        check(storage.commit(mapOf("personal-transcription-default" to data))) { "No se pudo guardar la preferencia." }
    }

    fun selectedProject(recordingId: String): AccountProject? =
        storage.getString("personal-project-${UUID.fromString(recordingId)}")?.let { AccountProject.read(JSONObject(it)) }

    fun selectProject(recordingId: String, project: AccountProject?) = synchronized(lock) {
        val id = UUID.fromString(recordingId).toString()
        check(!previouslyAuthorized(id)) { "Esta grabación ya se envió. Cambia el proyecto desde la reunión de tu cuenta." }
        check(storage.commit(mapOf("personal-project-$id" to project?.json()?.toString()))) {
            "No se pudo guardar el proyecto de la cuenta."
        }
    }

    /**
     * Save the meeting mutation, audio outbox entry and consent receipt together before starting the network.
     * The permanent receipt makes restarting or pressing Send twice reuse the same meeting and recording.
     */
    fun enqueue(recording: MobileMeeting, provider: String, requiredConsent: String? = null): Boolean = synchronized(lock) {
        require(provider in providers)
        if (requiredConsent != null) {
            val current = consent()
            if (current == null || current.id != requiredConsent || current.provider != provider ||
                recording.transcriptionConsent != requiredConsent) return@synchronized false
        }
        require(recording.status in setOf(MobileMeetingStatus.RECORDED, MobileMeetingStatus.INTERRUPTED) &&
            recording.audioFileName == "${recording.id}.m4a" && recording.trashedAtMs == null && !recording.shortDecisionPending)
        val id = UUID.fromString(recording.id).toString()
        val meeting = personalMeetingID(id)
        val receipt = "personal-transcription-$id"
        if (storage.getString(receipt) != null) return@synchronized false
        val start = recording.recordingStartedAtMs ?: recording.scheduledStartAtMs ?: recording.createdAtMs
        val mutation = JSONObject().put("title", recording.title)
            .put("startAt", Instant.ofEpochMilli(start).toString()).put("endAt", Instant.ofEpochMilli(start + recording.durationMs.coerceAtLeast(1)).toString())
            .put("deleted", false).put("baseRevision", 0).put("mutationId", UUID.randomUUID().toString())
        // Snapshot the explicitly chosen account UUID in the same lock and commit as the upload receipt.
        stageProject(mutation, selectedProject(id)?.let { ProjectChange(it) }, null)
        val audio = JSONObject().put("meeting", meeting).put("provider", provider).put("nextPart", 0).put("personal", true)
        check(storage.commit(mapOf("edit-$meeting" to mutation.toString(), "audio-$id" to audio.toString(), receipt to provider))) {
            "No se pudo guardar el envío en este teléfono."
        }
        true
    }

    fun previouslyAuthorized(id: String): Boolean = storage.getString("personal-transcription-$id") != null

    companion object { private val lock = Any() }
}

internal fun personalMeetingID(recordingID: String): String =
    UUID.nameUUIDFromBytes("halle-personal-meeting/$recordingID".toByteArray(Charsets.UTF_8)).toString()
