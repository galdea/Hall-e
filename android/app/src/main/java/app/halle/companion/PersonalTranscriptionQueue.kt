package app.halle.companion

import org.json.JSONObject
import java.time.Instant
import java.util.UUID
import java.util.Locale

/** A consent is scoped to one service account and one opt-in. Re-enabling never opts older audio back in. */
internal data class PersonalTranscriptionConsent(val id: String, val provider: String)
internal const val PRIVATE_AUDIO = "hall-e"

internal class PersonalTranscriptionQueue(private val scope: String, private val storage: CalendarStorage) {
    private val providers = setOf("deepgram", "speechmatics", ON_DEVICE_TRANSCRIPTION)

    fun consent(): PersonalTranscriptionConsent? = storage.getString("personal-transcription-default")?.let {
        val value = JSONObject(it)
        val id = value.optString("id")
        val provider = value.optString("provider")
        if (id.startsWith(scope + "/") && provider in providers) PersonalTranscriptionConsent(id, provider) else null
    }

    fun recognitionLocale(): Locale = storage.getString("personal-speech-locale")
        ?.let(Locale::forLanguageTag) ?: Locale.getDefault()

    fun setDefault(provider: String?, locale: Locale? = null) = synchronized(lock) {
        require(provider == null || provider in providers)
        require(locale == null || (provider == ON_DEVICE_TRANSCRIPTION && locale.language in setOf("es", "en")))
        // Updating the language of an active consent keeps captures already bound to that consent eligible.
        val activeConsent = consent()?.takeIf { provider == ON_DEVICE_TRANSCRIPTION && it.provider == provider }
        val data = provider?.let {
            JSONObject().put("id", activeConsent?.id ?: "$scope/${UUID.randomUUID()}").put("provider", it).toString()
        }
        val edits = mutableMapOf("personal-transcription-default" to data)
        if (locale != null) edits["personal-speech-locale"] = locale.toLanguageTag()
        check(storage.commit(edits)) { "No se pudo guardar la preferencia." }
    }

    fun selectedProject(recordingId: String): AccountProject? =
        storage.getString("personal-project-${UUID.fromString(recordingId)}")?.let { AccountProject.read(JSONObject(it)) }

    fun selectProject(recordingId: String, project: AccountProject?) = synchronized(lock) {
        val id = UUID.fromString(recordingId).toString()
        check(!previouslyAuthorized(id) && !previouslyArchived(id)) { "Esta grabación ya se envió. Cambia el proyecto desde la reunión de tu cuenta." }
        check(storage.commit(mapOf("personal-project-$id" to project?.json()?.toString()))) {
            "No se pudo guardar el proyecto de la cuenta."
        }
    }

    /**
     * Save the meeting mutation, audio outbox entry and consent receipt together before starting the network.
     * The permanent receipt makes restarting or pressing Send twice reuse the same meeting and recording.
     */
    fun enqueue(recording: MobileMeeting, provider: String, requiredConsent: String? = null,
                privateBackupFirst: Boolean = false): Boolean = synchronized(lock) {
        require(provider in setOf("deepgram", "speechmatics", PRIVATE_AUDIO))
        val owner = recordingOwner(recording)
        if (owner != null && owner != scope) return@synchronized false
        if (provider == PRIVATE_AUDIO && recording.hallEAccountScope != scope) return@synchronized false
        if (requiredConsent != null) {
            val current = consent()
            if (current == null || current.id != requiredConsent || current.provider != provider ||
                recording.transcriptionConsent != requiredConsent) return@synchronized false
        }
        require(recording.status in setOf(MobileMeetingStatus.RECORDED, MobileMeetingStatus.INTERRUPTED) &&
            recording.audioFileName == "${recording.id}.m4a" && recording.trashedAtMs == null && !recording.shortDecisionPending)
        val id = UUID.fromString(recording.id).toString()
        val meeting = personalMeetingID(id)
        val receipt = if (provider == PRIVATE_AUDIO) "personal-archive-$id" else "personal-transcription-$id"
        if (storage.getString(receipt) != null || previouslyAuthorized(id)) return@synchronized false
        if (previouslyArchived(id)) {
            val promotion = JSONObject().put("meeting", meeting).put("provider", provider).put("nextPart", 0)
                .put("personal", true).put("transcribeStored", true)
            check(storage.commit(mapOf("promote-$id" to promotion.toString(), receipt to provider)))
            return@synchronized true
        }
        val start = recording.recordingStartedAtMs ?: recording.scheduledStartAtMs ?: recording.createdAtMs
        val mutation = JSONObject().put("title", recording.title).put("kind", "capture")
            .put("startAt", Instant.ofEpochMilli(start).toString()).put("endAt", Instant.ofEpochMilli(start + recording.durationMs.coerceAtLeast(1)).toString())
            .put("deleted", false).put("baseRevision", 0).put("mutationId", UUID.randomUUID().toString())
        val privateFirst = privateBackupFirst && recording.hallEAccountScope == scope && provider != PRIVATE_AUDIO
        if (privateFirst || provider == PRIVATE_AUDIO) mutation.put("needsAudioStorage", true)
        // Snapshot the explicitly chosen account UUID in the same lock and commit as the upload receipt.
        stageProject(mutation, selectedProject(id)?.let { ProjectChange(it) }, null)
        val audio = JSONObject().put("meeting", meeting).put("provider", provider).put("nextPart", 0).put("personal", true)
        val writes = mutableMapOf("edit-$meeting" to mutation.toString(), "audio-$id" to audio.toString(), receipt to provider)
        if (privateFirst) {
            writes["personal-archive-$id"] = PRIVATE_AUDIO
            writes["audio-$id"] = JSONObject(audio.toString()).put("provider", PRIVATE_AUDIO).toString()
            writes["promote-$id"] = audio.put("transcribeStored", true).toString()
        }
        check(storage.commit(writes)) {
            "No se pudo guardar el envío en este teléfono."
        }
        true
    }

    fun previouslyAuthorized(id: String): Boolean = storage.getString("personal-transcription-$id") != null
    fun previouslyArchived(id: String): Boolean = storage.getString("personal-archive-$id") != null

    /** Only promote verified, acknowledged private backups. A provider refusal leaves the private copy available. */
    fun prepareUpgrade(id: String): Boolean = synchronized(lock) {
        if (storage.getString("audio-$id") != null) return@synchronized false
        val request = storage.getString("promote-$id") ?: return@synchronized false
        check(storage.commit(mapOf("promote-$id" to null, "audio-$id" to request)))
        true
    }

    companion object { private val lock = Any() }
}

internal fun personalMeetingID(recordingID: String): String =
    UUID.nameUUIDFromBytes("halle-personal-meeting/$recordingID".toByteArray(Charsets.UTF_8)).toString()
