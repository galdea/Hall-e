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

    /**
     * The language the phone recognizer runs in. Only the two packs Hall-e ships with are stored, so a
     * phone set to any other language still transcribes instead of failing on an unsupported model.
     */
    fun recognitionLocale(): Locale = storage.getString("personal-speech-locale")
        ?.let(Locale::forLanguageTag)?.takeIf { it.language in SPEECH_LANGUAGES } ?: defaultSpeechLocale(deviceLocale)

    /** Changes only the language. The transcription destination, and any consent already bound, stay as they are. */
    fun setRecognitionLocale(locale: Locale) = synchronized(lock) {
        require(locale.language in SPEECH_LANGUAGES)
        check(storage.commit(mapOf("personal-speech-locale" to locale.toLanguageTag()))) {
            "No se pudo guardar el idioma."
        }
    }

    /**
     * True once the owner has answered for themselves, "Desactivada" included. A stored `null` alone cannot say
     * that: it is also what a phone that has never been asked holds, and those two must not auto-enable alike.
     *
     * Builds before this one stored only the result of the answer, so a phone upgrading into it is read once
     * for the marks a previous choice left behind, and that reading is written down the first time, before
     * anything this build saves can be mistaken for one. Transcription turned off by hand stays off.
     */
    fun defaultChosen(): Boolean = synchronized(lock) {
        if (storage.getString("personal-transcription-chosen") != null) return@synchronized true
        if (consent() != null || storage.getString("personal-transcription-read") != null) return@synchronized false
        val answered = answeredBefore()
        val edits = mutableMapOf<String, String?>("personal-transcription-read" to "1")
        if (answered) edits["personal-transcription-chosen"] = "off"
        check(storage.commit(edits)) { "No se pudo guardar la preferencia." }
        answered
    }

    /**
     * Marks a phone that once transcribed on this device (only that choice stores a language) or sent a
     * recording to a provider, and now holds no consent: transcription was turned off deliberately.
     */
    private fun answeredBefore(): Boolean = storage.getString("personal-speech-locale") != null ||
        storage.keys("personal-transcription-").any { it.substringAfter("personal-transcription-").length == 36 }

    /**
     * Turns on phone transcription for a phone that has never been asked. Returns the consent to bind to the
     * capture about to start, or null when the owner has already decided (a cloud provider, or explicitly off).
     */
    fun adoptOnDeviceDefault(): PersonalTranscriptionConsent? = synchronized(lock) {
        val current = consent()
        if (current != null || defaultChosen()) return@synchronized current
        setDefault(ON_DEVICE_TRANSCRIPTION, explicit = false)
        consent()
    }

    fun setDefault(provider: String?, locale: Locale? = null, explicit: Boolean = true) = synchronized(lock) {
        require(provider == null || provider in providers)
        require(locale == null || (provider == ON_DEVICE_TRANSCRIPTION && locale.language in SPEECH_LANGUAGES))
        // Updating the language of an active consent keeps captures already bound to that consent eligible.
        val activeConsent = consent()?.takeIf { provider == ON_DEVICE_TRANSCRIPTION && it.provider == provider }
        val data = provider?.let {
            JSONObject().put("id", activeConsent?.id ?: "$scope/${UUID.randomUUID()}").put("provider", it).toString()
        }
        val edits = mutableMapOf("personal-transcription-default" to data)
        if (locale != null) edits["personal-speech-locale"] = locale.toLanguageTag()
        if (explicit) edits["personal-transcription-chosen"] = provider ?: "off"
        check(storage.commit(edits)) { "No se pudo guardar la preferencia." }
    }

    /** The projects this account used most recently, newest first, so the record screen can lead with them. */
    fun recentProjects(): List<String> = storage.getString("personal-project-recent")
        ?.let { runCatching { org.json.JSONArray(it) }.getOrNull() }
        ?.let { array -> (0 until array.length()).mapNotNull { array.optString(it).takeIf(String::isNotEmpty) } }
        .orEmpty()

    fun noteRecentProject(project: AccountProject?) = synchronized(lock) {
        val id = project?.id?.toString() ?: return@synchronized
        val kept = (listOf(id) + recentProjects().filterNot { it == id }).take(RECENT_PROJECTS)
        storage.commit(mapOf("personal-project-recent" to org.json.JSONArray(kept).toString()))
        Unit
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

/** The two Basic speech packs Hall-e ships with ([recognizePhoneFile] has no model for anything else). */
internal val SPEECH_LANGUAGES = setOf("es", "en")

/** Spanish unless the phone itself is in English, so a Chilean phone never opens on the wrong language. */
internal fun defaultSpeechLocale(phone: Locale): Locale =
    if (phone.language == "en") Locale.US else Locale.forLanguageTag("es-ES")

private const val RECENT_PROJECTS = 12

internal fun personalMeetingID(recordingID: String): String =
    UUID.nameUUIDFromBytes("halle-personal-meeting/$recordingID".toByteArray(Charsets.UTF_8)).toString()
