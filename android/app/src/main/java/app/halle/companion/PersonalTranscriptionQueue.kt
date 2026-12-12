package app.halle.companion

import org.json.JSONObject
import java.time.Instant
import java.util.UUID
import java.util.Locale

/** A consent is scoped to one service account and one opt-in. Re-enabling never opts older audio back in. */
internal data class PersonalTranscriptionConsent(val id: String, val provider: String)
internal const val PRIVATE_AUDIO = "hall-e"
internal const val DEFAULT_CLOUD_TRANSCRIPTION_PROVIDER = "elevenlabs"

internal class PersonalTranscriptionQueue(private val scope: String, private val storage: CalendarStorage) {
    private val providers = setOf("elevenlabs", "deepgram", "speechmatics", ON_DEVICE_TRANSCRIPTION)

    fun consent(): PersonalTranscriptionConsent? = storage.getString("personal-transcription-default")?.let {
        val value = JSONObject(it)
        val id = value.optString("id")
        val provider = value.optString("provider")
        if (id.startsWith(scope + "/") && provider in providers) PersonalTranscriptionConsent(id, provider) else null
    }

    /**
     * The language the phone recognizer runs in. Only the two packs Imba-Context ships with are stored, so a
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

    /** True once the owner answered in Ajustes under this build, "Desactivada" included. */
    fun defaultChosen(): Boolean = storage.getString("personal-transcription-chosen") != null

    /**
     * True once a speech language was stored, which only ever happens when the owner picked on-device
     * transcription themselves. Builds before this one recorded that choice this way and no other, so this
     * is how an explicit "En este teléfono" from an older build is still recognisable.
     */
    fun speechLanguageChosen(): Boolean = storage.getString("personal-speech-locale") != null

    /**
     * Marks a phone that was used before this build: it transcribed on the device (only that choice stored a
     * language), or sent a recording to a provider. Builds before this one stored no answer, only its result,
     * so these cannot say whether transcription was turned off by hand or never turned on.
     */
    private fun usedBefore(): Boolean = storage.getString("personal-speech-locale") != null ||
        storage.keys("personal-transcription-").any { it.substringAfter("personal-transcription-").length == 36 }

    /**
     * True when this phone may have been told "Desactivada" under a build that did not write the answer down.
     * Nothing is adopted for it: the record screen offers one line the owner can tap instead, because turning
     * transcription on behind the back of someone who turned it off is the one mistake worth asking about.
     *
     * [usedPhone] says the library already holds recordings made before now, which a fresh install never does.
     */
    fun defaultUnknown(usedPhone: Boolean): Boolean =
        consent() == null && !defaultChosen() && (usedPhone || usedBefore())

    /**
     * Turns on phone transcription for a phone that can only be a fresh install: no stored default, no answer,
     * nothing recorded yet and no trace of an older build. Returns the consent to bind to the capture about to
     * start, or null when the owner has decided (a cloud provider, or "Desactivada") or the answer is unknown.
     */
    fun adoptOnDeviceDefault(usedPhone: Boolean): PersonalTranscriptionConsent? = synchronized(lock) {
        val current = consent()
        if (current != null || defaultChosen() || defaultUnknown(usedPhone)) return@synchronized current
        setDefault(ON_DEVICE_TRANSCRIPTION, explicit = false)
        consent()
    }

    /**
     * Adopts automatic cloud transcription whenever the signed-in account supports cloud audio storage,
     * with one-time consent on sign-in or first capture, falling back to on-device transcription when
     * only transcript archiving is advertised. Explicit settings choices (including "Desactivada") win.
     */
    fun adoptAutomaticDefault(
        audioStorage: Boolean,
        transcriptArchive: Boolean,
        usedPhone: Boolean,
        requireProviderChoice: Boolean = false,
    ): PersonalTranscriptionConsent? = synchronized(lock) {
        val current = consent()
        if (current != null) {
            if (requireProviderChoice && !defaultChosen() && current.provider != ON_DEVICE_TRANSCRIPTION) {
                if (!transcriptArchive) return@synchronized null
                setDefault(ON_DEVICE_TRANSCRIPTION, explicit = false)
                return@synchronized consent()
            }
            if (!requireProviderChoice && audioStorage && !defaultChosen() && current.provider == ON_DEVICE_TRANSCRIPTION) {
                setDefault(DEFAULT_CLOUD_TRANSCRIPTION_PROVIDER, explicit = false)
                return@synchronized consent()
            }
            return@synchronized current
        }
        if (defaultChosen()) return@synchronized null
        return@synchronized when {
            audioStorage && !requireProviderChoice -> {
                setDefault(DEFAULT_CLOUD_TRANSCRIPTION_PROVIDER, explicit = false)
                consent()
            }
            transcriptArchive && !defaultUnknown(usedPhone) -> {
                setDefault(ON_DEVICE_TRANSCRIPTION, explicit = false)
                consent()
            }
            else -> null
        }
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

    fun removeRecentProject(projectId: String) = synchronized(lock) {
        val clean = projectId.trim()
        if (clean.isEmpty()) return@synchronized
        val current = recentProjects()
        val kept = current.filterNot { it.equals(clean, ignoreCase = true) }
        if (kept.size != current.size) {
            storage.commit(mapOf("personal-project-recent" to org.json.JSONArray(kept).toString()))
        }
    }

    fun selectedProject(recordingId: String): AccountProject? =
        storage.getString("personal-project-${UUID.fromString(recordingId)}")?.let { AccountProject.read(JSONObject(it)) }

    /**
     * The account project a capture belongs to. A recording already on its way out may still be moved: the
     * body that left is never rewritten, and the change follows it as an edit of the meeting it created.
     */
    fun selectProject(recordingId: String, project: AccountProject?) = synchronized(lock) {
        val id = UUID.fromString(recordingId).toString()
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
        require(provider in setOf("elevenlabs", "deepgram", "speechmatics", PRIVATE_AUDIO))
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
            if (storage.getString("promote-$id") != null) return@synchronized false
            val existingAudio = storage.getString("audio-$id")?.let { runCatching { JSONObject(it) }.getOrNull() }
            if (existingAudio?.optString("provider") == provider) return@synchronized false
            val promotion = JSONObject().put("meeting", meeting).put("provider", provider).put("nextPart", 0)
                .put("personal", true).put("transcribeStored", true).put("localId", id)
            check(storage.commit(mapOf("promote-$id" to promotion.toString(), receipt to provider)))
            return@synchronized true
        }
        val existingAudio = storage.getString("audio-$id")?.let { runCatching { JSONObject(it) }.getOrNull() }
        if (existingAudio != null && existingAudio.optString("provider") == provider) {
            check(storage.commit(mapOf(receipt to provider)))
            return@synchronized false
        }
        val start = recording.recordingStartedAtMs ?: recording.scheduledStartAtMs ?: recording.createdAtMs
        val privateFirst = privateBackupFirst && recording.hallEAccountScope == scope && provider != PRIVATE_AUDIO
        val writes = mutableMapOf<String, String?>()
        val existingEdit = storage.getString("edit-$meeting")
        if (existingEdit == null) {
            val spentMutationId = storage.getString("sent-mutation-$meeting")
            val mutationId = spentMutationId ?: personalCaptureMutationId(id)
            val mutation = JSONObject().put("title", recording.title).put("kind", "capture")
                .put("startAt", Instant.ofEpochMilli(start).toString()).put("endAt", Instant.ofEpochMilli(start + recording.durationMs.coerceAtLeast(1)).toString())
                .put("deleted", false).put("baseRevision", 0).put("mutationId", mutationId)
                .put("localId", id)
            if (privateFirst || provider == PRIVATE_AUDIO) mutation.put("needsAudioStorage", true)
            // Snapshot the explicitly chosen account UUID in the same lock and commit as the upload receipt.
            stageProject(mutation, selectedProject(id)?.let { ProjectChange(it) }, null)
            writes["edit-$meeting"] = mutation.toString()
        }
        val audio = JSONObject().put("meeting", meeting).put("provider", provider).put("nextPart", 0)
            .put("personal", true).put("localId", id)
        writes["audio-$id"] = audio.toString()
        writes[receipt] = provider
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

/** The two Basic speech packs Imba-Context ships with ([recognizePhoneFile] has no model for anything else). */
internal val SPEECH_LANGUAGES = setOf("es", "en")

/** Default to Spanish (es-ES) for Imba-Context's Spanish-first app unless explicitly switched to English. */
internal fun defaultSpeechLocale(phone: Locale, appLanguage: String = "es"): Locale =
    if (appLanguage == "en") Locale.US else Locale.forLanguageTag("es-ES")

private const val RECENT_PROJECTS = 12

internal fun personalMeetingID(recordingID: String): String =
    UUID.nameUUIDFromBytes("halle-personal-meeting/$recordingID".toByteArray(Charsets.UTF_8)).toString()
