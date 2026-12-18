package app.halle.companion

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.URI
import java.net.URLEncoder
import java.security.MessageDigest
import java.time.Instant
import java.util.Locale
import java.util.UUID

internal class ScheduleConflict : IllegalStateException("Ese horario ya está ocupado.")

internal fun JSONArray.objects(): List<JSONObject> = (0 until length()).map { getJSONObject(it) }
internal fun meetingPath(id: String): String {
    require(UUID.fromString(id).toString().equals(id, true))
    return "/meetings/$id"
}

internal interface CalendarStorage {
    fun getString(key: String, default: String? = null): String?
    fun keys(prefix: String): List<String>
    fun commit(edits: Map<String, String?>): Boolean
}

private class PrefsCalendarStorage(context: Context, scope: String) : CalendarStorage {
    private val prefs = context.getSharedPreferences("private-calendar-$scope", Context.MODE_PRIVATE)
    override fun getString(key: String, default: String?): String? = prefs.getString(key, default)
    override fun keys(prefix: String): List<String> = prefs.all.keys.filter { it.startsWith(prefix) }.sorted()
    override fun commit(edits: Map<String, String?>): Boolean {
        val editor = prefs.edit()
        for ((k, v) in edits) {
            if (v == null) editor.remove(k) else editor.putString(k, v)
        }
        return editor.commit()
    }
}

private val accountScopeFormat = Regex("[0-9a-f]{64}")
/**
 * Longest a signed-in session may go on its cached capabilities before `GET /auth/session` is read again. An hour,
 * so a feature the service switches on (photos, share links) reaches signed-in phones the same day, at one small
 * request per hour of use.
 */
private const val FEATURES_MAX_AGE_MS = 60L * 60 * 1000
/** A service that reports no chunked transcript imports is asked again much sooner. */
private const val FEATURES_RETRY_MS = 900_000L
/** Marks a phone capture whose name or project this phone changed and the account has not been told yet. */
private const val CAPTURE_EDIT = "capture-edit-"
/** The mutation key last put on the wire for a meeting. Its body may be on the service; it is never rewritten. */
private const val SENT_MUTATION = "sent-mutation-"

/**
 * Clears what a phone recording left in its owner account's calendar storage: the transcript text kept in
 * `phone-final-text/<scope>`, its `phone-text-` queue row and any upload receipt. The scope alone names the owning
 * account, so this also works after that account signed out. A recording with no Imba-Context owner leaves nothing here.
 */
internal fun forgetPhoneRecordingState(context: Context, scope: String, recordingId: String) {
    if (!scope.matches(accountScopeFormat)) return
    val storage = PrefsCalendarStorage(context, scope)
    PhoneTranscriptQueue(storage, AccountTranscriptCache(File(context.noBackupFilesDir, "phone-final-text/$scope")))
        .discard(recordingId)
    val cleanMeetingId = normalizeMeetingId(personalMeetingID(recordingId))
    val edits = mutableMapOf<String, String?>(
        "audio-$recordingId" to null,
        "promote-$recordingId" to null,
    )
    if (cleanMeetingId.isNotEmpty()) {
        edits["context-segments-$cleanMeetingId"] = null
        edits["context-segments-meta-$cleanMeetingId"] = null
    }
    check(storage.commit(edits)) {
        "No se pudo limpiar lo que esta grabación dejó pendiente con tu cuenta Imba Context."
    }
}

internal class AccountCalendar internal constructor(
    val session: AccountSession,
    private val storage: CalendarStorage,
    private val mediaStore: MobileMeetingStore?,
    private val recoverAudio: () -> Unit = { mediaStore?.recoverInterrupted() },
    private val completedAudioFile: (String) -> File? = { mediaStore?.completedAudio(it) },
    private val transcripts: AccountTranscriptCache? = null,
    private val personalMedia: MobileMeetingStore? = null,
    private val checkAvailability: ((Instant, Instant) -> Unit)? = null,
    private val previouslyUnscopedMedia: MobileMeetingStore? = null,
    private val phoneRecordings: () -> List<MobileMeeting> = { personalMedia?.list().orEmpty() },
    private val phoneAudio: (String) -> File? = { personalMedia?.completedAudio(it) },
    phoneTextFiles: AccountTranscriptCache? = null,
    photoFiles: AccountPhotoFiles = AccountPhotoFiles(null),
    private val linkedRecording: (String) -> MobileMeeting? = { mediaStore?.find(it) },
    private val pruneAccountAudio: (String) -> Boolean = { mediaStore?.pruneTranscribedAudio(it) == true },
    private val prunePersonalAudio: (String) -> Boolean = { personalMedia?.pruneTranscribedAudio(it) == true },
    shareLinkEncrypt: (ByteArray) -> String = { raw -> String(raw, Charsets.UTF_8) },
    shareLinkDecrypt: (String) -> ByteArray = { encoded -> encoded.toByteArray(Charsets.UTF_8) },
) {
    constructor(context: Context, session: AccountSession) : this(
        session = session,
        storage = PrefsCalendarStorage(context, session.scope),
        mediaStore = MobileMeetingStore(context, session.scope),
        transcripts = AccountTranscriptCache(context, session.scope),
        personalMedia = MobileMeetingStore(context, personalOwnerScope = session.scope),
        checkAvailability = { from, until -> LinkedSchedule(context, session).requireAvailable(from, until) },
        previouslyUnscopedMedia = MobileMeetingStore(context, personalOwnerScope = null),
        phoneTextFiles = AccountTranscriptCache(File(context.noBackupFilesDir, "phone-final-text/" + session.scope)),
        photoFiles = AccountPhotoFiles(context, session.scope),
        shareLinkEncrypt = { raw -> AndroidVault.seal(AccountShareLinks.KEY_ALIAS, raw) },
        shareLinkDecrypt = { encoded -> AndroidVault.open(AccountShareLinks.KEY_ALIAS, encoded) },
    )

    val media: MobileMeetingStore get() = requireNotNull(mediaStore)
    internal val calendarStorage: CalendarStorage get() = storage
    internal val transcriptCache: AccountTranscriptCache? get() = transcripts
    private fun objectFor(key: String) = storage.getString(key, null)?.let(::JSONObject)
    private fun save(key: String, value: JSONObject?) {
        check(storage.commit(mapOf(key to value?.toString()))) { "Phone storage is unavailable." }
    }
    private fun keys(prefix: String) = storage.keys(prefix)
    fun pendingGoogleBookings() = JSONArray(storage.getString("google-bookings", "[]") ?: "[]").objects()
    fun cached() = JSONArray(storage.getString("snapshot", "[]") ?: "[]").objects()
    fun pending(id: String) = objectFor("edit-$id")
    fun recordings(id: String) = media.list().filter { it.sourceEventKey == id }
    // A recording is orphaned only when the account confirms its meeting is gone. A meeting with any
    // pending change (including an unresolved conflict) or a calendar that has never been pulled is not.
    internal fun isOrphanedMeeting(meetingId: String): Boolean {
        if (pending(meetingId) != null || storage.getString("snapshot", null) == null) return false
        return cached().none { it.getString("id") == meetingId && !it.optBoolean("deleted") }
    }
    fun orphanedRecordings(): List<MobileMeeting> =
        media.list().filter { recording -> recording.sourceEventKey?.let(::isOrphanedMeeting) == true }
    fun deleteOrphanedRecording(recordingId: String) { deleteLocalRecording(recordingId) }
    /** Deletes a phone recording, then its upload-queue entry. False, changing nothing, while it is still recording. */
    fun deleteLocalRecording(recordingId: String): Boolean {
        val meetingId = media.find(recordingId)?.sourceEventKey ?: personalMeetingID(recordingId)
        if (!media.deleteRecording(recordingId)) return false
        discardUpload(recordingId)
        phoneTranscripts.discard(recordingId)
        evictContextSegments(meetingId)
        return true
    }
    fun upload(id: String) = objectFor("audio-$id")
    fun phoneAudioStates(phone: List<MobileMeeting>): Map<String, String> {
        val remote = cached().filterNot { it.optBoolean("deleted") }.flatMap {
            it.optJSONArray("recordings")?.objects().orEmpty()
        }.associateBy { it.optString("id") }
        val supported = features().audioStorage
        return phone.filter {
            it.hallEAccountScope == session.scope && (it.audioFileName == "${it.id}.m4a" || it.audioAutoDeletedAtMs != null)
        }.associate { capture ->
            val audio = remote[capture.id]
            val remoteStatus = audio?.optString("status")
            val hasTranscript = phoneTranscripts.hasLocalText(capture.id) ||
                (audio != null && (inlineTranscript(audio) != null || hasRemoteTranscript(audio)))
            val state = when {
                capture.audioAutoDeletedAtMs != null && hasTranscript -> AUDIO_AUTO_DELETED_COPY_ES
                phoneTranscripts.state(capture.id) != null -> requireNotNull(phoneTranscripts.statusText(capture.id))
                capture.shortDecisionPending -> "Elige conservarla para sincronizarla con tu cuenta."
                audio != null && (inlineTranscript(audio) != null || hasRemoteTranscript(audio)) -> "Transcripción lista en tu cuenta."
                remoteStatus in setOf("queued", "submitting", "processing") -> "Transcribiendo en tu cuenta…"
                remoteStatus in setOf("review", "failed") -> AgendaCopy.recordingDetail(audio?.optNullableString("detail")) ?: "La transcripción necesita atención en tu cuenta."
                audio?.optBoolean("audioAvailable") == true -> "Audio disponible en los dispositivos de tu cuenta Imba Context."
                audio?.optNullableString("audioDeletedAt") != null -> "El audio en línea caducó. La copia sigue en este teléfono."
                upload(capture.id)?.optString("problemReason") == "provider_not_allowed" ->
                    "El proveedor no está permitido en tu cuenta. Reintenta o cambia de proveedor."
                upload(capture.id)?.has("problem") == true -> "El audio sigue en este teléfono. Revisa la subida en tu cuenta Imba Context."
                !supported -> "Audio guardado en este teléfono."
                else -> "Subiendo para transcribir en tu cuenta…"
            }
            capture.id to state
        }
    }

    /** True while any recording is actively uploading or awaiting cloud transcription, so UI can poll briskly. */
    fun hasPendingCloudTranscription(): Boolean {
        if (keys("audio-").any { upload(it.removePrefix("audio-"))?.has("problem") != true }) return true
        if (keys("promote-").isNotEmpty()) return true
        return cached().any { meeting ->
            !meeting.optBoolean("deleted") && (meeting.optJSONArray("recordings") ?: JSONArray()).objects().any { rec ->
                rec.optString("status") in setOf("uploading", "queued", "submitting", "processing")
            }
        }
    }
    fun discard(id: String) {
        storage.commit(mapOf("edit-$id" to null, SENT_MUTATION + id to null))
        // A meeting the account never had takes its queued photos with it: nothing will ever accept them.
        if (cached().none { it.getString("id") == id }) photos.forgetMeeting(id)
    }
    fun retryUpload(recordingId: String) {
        val state = upload(recordingId) ?: return
        state.remove("problem")
        state.remove("problemReason")
        state.remove("attempts")
        state.remove("parkedAt")
        state.remove("directFallbackAttempts")
        state.remove("directFallbackExhausted")
        state.remove("directFallbackPending")
        save("audio-$recordingId", state)
    }
    fun discardUpload(recordingId: String) {
        check(storage.commit(mapOf("audio-$recordingId" to null, "promote-$recordingId" to null)))
    }
    val recordingDeletes = AccountRecordingDeletes(storage)
    val shareLinks = AccountShareLinks(storage, encrypt = shareLinkEncrypt, decrypt = shareLinkDecrypt)
    /** Photographed paper notes waiting for the account (ADR 0012 revision 3, P1). */
    val photos = AccountMeetingPhotos(storage, photoFiles)
    /** How many more photos this meeting takes: the service's limit, less what it holds and what is queued. */
    fun photoRoom(meetingId: String): Int {
        val stored = cached().firstOrNull { it.getString("id") == meetingId }?.optJSONArray("photos")?.length() ?: 0
        return (PHOTOS_PER_MEETING - stored - photos.pendingCount(meetingId)).coerceAtLeast(0)
    }

    private fun removeScopedAudio(meetingId: String, id: String): Boolean {
        val account = mediaStore
        if (account?.find(id)?.sourceEventKey == meetingId && !account.deleteRecording(id)) return false
        val original = personalMedia?.find(id)
        if (original != null && recordingOwner(original) == session.scope &&
            (personalTranscriptions.previouslyAuthorized(id) || personalTranscriptions.previouslyArchived(id)) && personalMeetingID(id) == meetingId &&
            personalMedia?.deleteRecording(id) == false) return false
        return true
    }

    private fun applyDeletedRecordings() {
        if (!features().recordingDelete) return
        val rows = cached().associateBy { it.getString("id") }
        fun removed(meetingId: String, id: String): Boolean {
            val row = rows[meetingId] ?: return false
            return row.optBoolean("deleted") || row.optJSONArray("deletedRecordings")?.objects()?.any { it.optString("id") == id } == true
        }
        // Only known, account-bound local IDs may address files; remote text is never a file name.
        for (recording in mediaStore?.list(includeTrashed = true).orEmpty()) {
            val meetingId = recording.sourceEventKey ?: continue
            if (removed(meetingId, recording.id) && removeScopedAudio(meetingId, recording.id)) discardUpload(recording.id)
        }
        for (recording in personalMedia?.list(includeTrashed = true).orEmpty()) {
            if (recordingOwner(recording) != session.scope ||
                !(personalTranscriptions.previouslyAuthorized(recording.id) || personalTranscriptions.previouslyArchived(recording.id))) continue
            val meetingId = personalMeetingID(recording.id)
            if (removed(meetingId, recording.id) && removeScopedAudio(meetingId, recording.id)) discardUpload(recording.id)
        }
    }

    val projectRegistry = AccountProjectRegistry(storage)
    fun projectSummary() = projectRegistry.summary()
    fun createRegistryProject(name: String) = projectRegistry.create(name)
    fun projects() = projectRegistry.selectable(accountProjects(cached(), mutationIds().mapNotNull(::pending)))
    fun retryProject(id: String) {
        val change = pending(id) ?: return
        check(change.optString("problem") == "unsupported_project")
        change.remove("problem")
        save("edit-$id", change)
    }
    fun reapply(id: String) {
        val local = pending(id) ?: throw IllegalStateException("No pending change.")
        check(local.has("problem")) { "Change is not in conflict." }
        val current = cached().firstOrNull { it.getString("id") == id && !it.optBoolean("deleted") }
            ?: throw IllegalStateException("Meeting no longer exists.")
        val revised = JSONObject(local.toString())
            .put("baseRevision", current.getInt("revision"))
            .put("mutationId", UUID.randomUUID().toString())
        revised.remove("problem")
        save("edit-$id", revised)
    }
    fun stage(id: String, title: String, start: Instant, end: Instant, base: Int, deleting: Boolean,
              project: ProjectChange? = null, meetingUrl: String? = null, replacingConflict: String? = null,
              acceptScheduleConflict: Boolean = false) {
        meetingPath(id)
        require(title.isNotBlank() && title.trim().length <= 512 && end > start)
        val existing = pending(id)
        check(if (replacingConflict == null) existing == null else
            existing?.optString("problem") == "schedule_conflict" && existing.optString("mutationId") == replacingConflict) {
            "Revisa el cambio pendiente antes de editar esta reunión."
        }
        if (!deleting) {
            val previous = cached().firstOrNull { it.optString("id") == id }
            if (previous?.optString("kind") != "capture" && (previous == null || Instant.parse(previous.getString("startAt")) != start ||
                    Instant.parse(previous.getString("endAt")) != end)) {
                if (!acceptScheduleConflict && (visible() + pendingGoogleBookings()).any { row -> !row.optBoolean("deleted") && row.optString("kind") != "capture" &&
                    row.optJSONObject("googleBooking")?.optBoolean("busy", true) != false &&
                    row.optJSONObject("googleBooking")?.optString("status") != "cancelled" &&
                    row.getString("id") != id && Instant.parse(row.getString("startAt")) < end && Instant.parse(row.getString("endAt")) > start
                }) throw ScheduleConflict()
            }
        }
        val change = JSONObject().put("title", title.trim()).put("startAt", start.toString()).put("endAt", end.toString())
            .put("deleted", deleting).put("baseRevision", base).put("mutationId", UUID.randomUUID().toString())
        if (!deleting && acceptScheduleConflict) change.put("acceptScheduleConflict", true)
        if (!deleting) {
            if (meetingUrl != null) {
                val raw = meetingUrl.trim()
                require(raw.isEmpty() || (raw.length <= 2048 && safeMeetingUrl(raw) != null))
                change.put("meetingUrl", raw.takeIf(String::isNotEmpty) ?: JSONObject.NULL)
            }
            val previous = cached().firstOrNull { it.getString("id") == id }
            stageProject(change, project, AccountProject.read(previous?.optJSONObject("project")))
        }
        save("edit-$id", change)
    }
    fun acceptScheduleConflict(id: String, mutationId: String) {
        val pending = pending(id) ?: error("La reunión ya no está pendiente.")
        check(pending.optString("problem") == "schedule_conflict" && pending.optString("mutationId") == mutationId) { "El cambio pendiente ya no coincide." }
        pending.remove("problem")
        pending.put("mutationId", UUID.randomUUID().toString()).put("acceptScheduleConflict", true)
        save("edit-$id", pending)
    }
    fun visible(): List<JSONObject> {
        val meetings = cached().associateBy { it.getString("id") }.toMutableMap()
        for (key in keys("edit-")) {
            val id = key.removePrefix("edit-")
            val local = pending(id) ?: continue
            if (local.has("problem")) continue
            val old = meetings[id]
            meetings[id] = JSONObject(local.toString()).put("id", id).put("revision", local.getInt("baseRevision"))
                .put("recordings", old?.optJSONArray("recordings") ?: JSONArray())
                .put("project", pendingProject(local, old)?.json() ?: JSONObject.NULL)
        }
        // Keep pending deletes and conflicts accessible until reconciled.
        return meetings.values.filter { !it.optBoolean("deleted") || pending(it.getString("id")) != null }
            .sortedBy { Instant.parse(it.getString("startAt")) }
    }
    fun mutationIds() = keys("edit-").map { it.removePrefix("edit-") }
    fun enqueueAudio(meeting: String, recording: String, provider: String, locale: Locale = personalTranscriptions.recognitionLocale()) {
        if (provider == ON_DEVICE_TRANSCRIPTION) {
            val source = linkedRecording(recording)
            require(source != null && source.sourceEventKey == meeting && source.trashedAtMs == null)
            check(features().transcriptArchive) { "La cuenta aún no admite compartir transcripciones." }
            // The provider here may be the account's automatic fallback, so only a stored answer binds it.
            phoneTranscripts.enqueue(recording, meeting, personal = false, locale = locale,
                onDeviceOnly = features().recordingProviders != null || onDeviceChosenExplicitly())
            return
        }
        require(provider in setOf(PRIVATE_AUDIO, "elevenlabs", "deepgram", "speechmatics"))
        val prior = upload(recording)
        val existingPromote = objectFor("promote-$recording")
        if (prior != null && prior.optString("meeting") == meeting) {
            if (prior.optString("provider") == provider) {
                if (prior.has("problem") || prior.optBoolean("directFallbackExhausted")) {
                    retryUpload(recording)
                } else if (!prior.has("localId")) {
                    save("audio-$recording", prior.put("localId", recording))
                }
                return
            }
            if (provider != PRIVATE_AUDIO && features().audioStorage && prior.optString("provider") == PRIVATE_AUDIO) {
                if (existingPromote?.optString("provider") == provider) return
                val paid = JSONObject().put("meeting", meeting).put("provider", provider).put("nextPart", 0)
                    .put("localId", recording).put("transcribeStored", true)
                save("promote-$recording", paid)
                return
            }
        }
        val audio = JSONObject().put("meeting", meeting).put("provider", provider).put("nextPart", 0).put("localId", recording)
        if (provider != PRIVATE_AUDIO && features().audioStorage) {
            val paid = JSONObject(audio.toString()).put("transcribeStored", true).toString()
            val backup = prior ?: JSONObject().put("meeting", meeting).put("provider", PRIVATE_AUDIO).put("nextPart", 0).put("localId", recording)
            check(storage.commit(mapOf("audio-$recording" to backup.toString(), "promote-$recording" to paid)))
        } else save("audio-$recording", audio)
    }

    val personalTranscriptions = PersonalTranscriptionQueue(session.scope, storage)
    val phoneTranscripts = PhoneTranscriptQueue(storage, phoneTextFiles, { features().canPublishPhoneText }, { features().transcriptImportChunks })

    /**
     * True when the owner answered "En este teléfono" in Ajustes themselves. A default Imba Context adopted on its
     * own was never shown a promise about where the audio is processed, so it binds nothing. A stored speech
     * language is counted too: that is the only trace an explicit choice left under older builds.
     */
    private fun onDeviceChosenExplicitly(): Boolean =
        (personalTranscriptions.defaultChosen() || personalTranscriptions.speechLanguageChosen()) &&
            personalTranscriptions.consent()?.provider == ON_DEVICE_TRANSCRIPTION

    /**
     * [onDeviceOnly] records that the owner was told the audio stays on this phone, which the per-recording
     * dialogs say in so many words. Such a recording is never uploaded for background cloud transcription.
     */
    fun enqueuePersonalRecording(recording: MobileMeeting, provider: String, consent: String? = null,
                                 locale: Locale = personalTranscriptions.recognitionLocale(),
                                 onDeviceOnly: Boolean = onDeviceChosenExplicitly()): Boolean {
        if (provider == ON_DEVICE_TRANSCRIPTION) {
            if (UnclaimedCapturePolicy.ownershipState(recording, session.scope) != CaptureOwnershipState.OWNED_BY_ACTIVE_ACCOUNT ||
                recording.trashedAtMs != null ||
                recording.shortDecisionPending || recording.audioFileName != recording.id + ".m4a" ||
                recording.status !in setOf(MobileMeetingStatus.RECORDED, MobileMeetingStatus.INTERRUPTED)) return false
            if (consent != null && (consent != recording.transcriptionConsent ||
                personalTranscriptions.consent() != PersonalTranscriptionConsent(consent, provider))) return false
            check(features().transcriptArchive) { "La cuenta aún no admite compartir transcripciones." }
            return phoneTranscripts.enqueue(recording.id, personalMeetingID(recording.id), personal = true, locale = locale,
                capture = PhoneTranscriptQueue.capture(recording, personalTranscriptions.selectedProject(recording.id)),
                onDeviceOnly = onDeviceOnly)
        }
        return personalTranscriptions.enqueue(recording, provider, requiredConsent = consent, privateBackupFirst = features().audioStorage)
    }

    fun offerAutomaticPersonalRecordings(localOnly: Boolean = false) {
        val consent = personalTranscriptions.consent()
        val chosen = personalTranscriptions.defaultChosen()
        val capabilities = features()
        val cloudSupported = capabilities.audioStorage && capabilities.recordingProviders == null
        val available = capabilities.transcriptionProviders(false)
        for (recording in phoneRecordings()) {
            if (!UnclaimedCapturePolicy.canAutoSync(recording, session.scope) &&
                !UnclaimedCapturePolicy.canAutoTranscribe(recording, session.scope)) continue
            if (recording.shortDecisionPending || recording.status !in setOf(MobileMeetingStatus.RECORDED, MobileMeetingStatus.INTERRUPTED) ||
                phoneTranscripts.state(recording.id) != null ||
                phoneAudio(recording.id) == null) continue
            if (consent?.provider == ON_DEVICE_TRANSCRIPTION && recording.transcriptionConsent == consent.id && (!cloudSupported || chosen)) {
                if (capabilities.transcriptArchive) enqueuePersonalRecording(recording, consent.provider, consent.id,
                    onDeviceOnly = capabilities.recordingProviders != null || onDeviceChosenExplicitly())
                continue
            }
            if (localOnly || personalTranscriptions.previouslyAuthorized(recording.id) || personalTranscriptions.previouslyArchived(recording.id) ||
                (capabilities.transcriptArchive && !capabilities.audioStorage)) continue
            if (consent != null && consent.provider != ON_DEVICE_TRANSCRIPTION && recording.transcriptionConsent == consent.id &&
                (capabilities.recordingProviders == null || (chosen && consent.provider in available))) {
                enqueuePersonalRecording(recording, consent.provider, consent.id)
            } else if (recording.hallEAccountScope == session.scope && cloudSupported && !chosen) {
                // Signed-in Imba-Context account with cloud audio storage: automatically queue cloud transcription with zero per-recording clicks.
                enqueuePersonalRecording(recording, DEFAULT_CLOUD_TRANSCRIPTION_PROVIDER)
            } else if (capabilities.recordingProviders == null && recording.hallEAccountScope == session.scope && (!chosen || consent != null)) {
                enqueuePersonalRecording(recording, PRIVATE_AUDIO)
            }
        }
    }

    /** Projects this account can be given right now: no archives, no tombstones, no change still in doubt. */
    fun assignableProjects(): List<AccountProject> = projectSummary().objects()
        .filterNot { it.optBoolean("archived") || it.optBoolean("pendingDelete") || it.has("problem") }
        .mapNotNull(AccountProject::read)

    /** The meeting details a phone capture carries right now, read from the recording as it currently stands. */
    private fun currentCapture(id: String, job: JSONObject): JSONObject? {
        if (!job.optBoolean("personal")) return null
        val recording = phoneTranscriptSource(id, job) ?: return null
        return PhoneTranscriptQueue.capture(recording, personalTranscriptions.selectedProject(id))
    }

    /**
     * A creation this phone staged that the account has not accepted yet and that has never been sent. A body
     * that was already put on the wire keeps its mutation key and its contents together: changing one under the
     * other is what the service refuses as `mutation_key_reused`, so those changes travel as ordinary edits.
     */
    private fun refreshableCapture(existing: JSONObject, meeting: String): Boolean =
        !existing.has("problem") && !existing.optBoolean("deleted") && !existing.optBoolean("needsAudioStorage") &&
            existing.optString("kind") == "capture" && existing.optInt("baseRevision") == 0 &&
            existing.has("mutationId") && cached().none { it.optString("id") == meeting } &&
            storage.getString(SENT_MUTATION + meeting) != existing.optString("mutationId")

    /** The account meeting a capture of this account belongs to, whichever queue is carrying it. */
    private fun captureMeeting(id: String): String? {
        phoneTranscripts.state(id)?.takeIf { it.optBoolean("personal") }?.let { return it.getString("meeting") }
        val queued = personalTranscriptions.previouslyAuthorized(id) || personalTranscriptions.previouslyArchived(id) ||
            upload(id)?.optBoolean("personal") == true
        return if (queued) personalMeetingID(id) else null
    }

    private fun personalRecording(id: String): MobileMeeting? =
        phoneRecordings().find { it.id == id && recordingOwner(it) == session.scope }

    /**
     * Notes that a capture's name or project changed here, so the account hears about it after it syncs. Every
     * queue counts: audio sent to a provider carries the same meeting, and a rename after it left must follow it.
     */
    fun notePhoneCaptureEdit(recordingId: String) {
        val id = runCatching { UUID.fromString(recordingId).toString() }.getOrNull() ?: return
        if (captureMeeting(id) == null) return
        storage.commit(mapOf(CAPTURE_EDIT + id to "1"))
    }

    /**
     * Sends a rename or a project change made here after the capture already reached the account, so the Mac
     * and the account calendar see it. Only a capture this phone owns, only while nothing else is queued for that
     * meeting, and only when the account really differs: a name pulled from the account leaves nothing to send.
     */
    private fun refreshPhoneCaptureDetails() {
        for (key in keys(CAPTURE_EDIT)) {
            val id = key.removePrefix(CAPTURE_EDIT)
            val meeting = captureMeeting(id)
            val recording = personalRecording(id)
            if (meeting == null || recording == null || recording.trashedAtMs != null) { save(key, null); continue }
            // Not in the account yet: the staged creation still carries these fields, or will once it lands.
            val row = cached().firstOrNull { it.getString("id") == meeting && !it.optBoolean("deleted") } ?: continue
            if (pending(meeting) != null) continue
            val project = personalTranscriptions.selectedProject(id)
            if (row.optString("title") == recording.title &&
                AccountProject.read(row.optJSONObject("project"))?.id == project?.id) { save(key, null); continue }
            val start = recording.recordingStartedAtMs ?: recording.scheduledStartAtMs ?: recording.createdAtMs
            val end = start + recording.durationMs.coerceAtLeast(1)
            runCatching {
                stage(meeting, recording.title, Instant.ofEpochMilli(start), Instant.ofEpochMilli(end),
                    row.getInt("revision"), deleting = false, project = ProjectChange(project))
            }.onSuccess { save(key, null) }
        }
    }

    private fun phoneTranscriptSource(id: String, job: JSONObject): MobileMeeting? =
        if (job.optBoolean("personal")) phoneRecordings().find { it.id == id && recordingOwner(it) == session.scope }
        else linkedRecording(id)?.takeIf { it.sourceEventKey == job.getString("meeting") }

    /**
     * Set by [preparePhoneTranscripts] when recognition stopped only because AICore refuses to run with Imba-Context in
     * the background. The job stays `waiting`, so reopening the app finishes it; the caller posts the one reminder.
     */
    var foregroundRequired: Boolean = false
        private set

    /**
     * True when the owner asked for this recording to be transcribed on the phone itself, rather than Imba-Context
     * falling back to the phone because the account offers nothing else. Such a recording is never uploaded.
     * Jobs queued before the choice was written down fall back to the stored, explicitly answered default.
     */
    private fun onDeviceOnly(job: JSONObject): Boolean =
        if (job.has("onDeviceOnly")) job.optBoolean("onDeviceOnly") else onDeviceChosenExplicitly()

    /** True when a waiting job can run `POST /account/v1/transcribe/direct` in the background without an open Activity. */
    /**
     * True when a default Imba Context adopted on its own (no explicit "En este teléfono") sends new phone
     * recordings to the account's cloud transcription. Settings must say so rather than "En este teléfono".
     */
    fun silentDefaultUsesCloud(): Boolean {
        val current = features()
        return current.recordingProviders == null && current.directCloudTranscription && !current.audioStorage && !onDeviceChosenExplicitly()
    }

    private fun directCloudEligible(audio: File, job: JSONObject): Boolean {
        val current = features()
        return current.recordingProviders == null && current.directCloudTranscription && !current.audioStorage &&
            !job.optBoolean("directFallback") && !onDeviceOnly(job) &&
            audio.isFile && audio.length() in 1L..DIRECT_TRANSCRIBE_MAX_BYTES
    }

    /**
     * True when [id] is a waiting phone transcript that genuinely requires foreground ML Kit/AICore recognition
     * (i.e. not eligible for background direct cloud transcription).
     */
    fun requiresForegroundRecognition(id: String): Boolean {
        val job = phoneTranscripts.state(id) ?: return false
        if (job.optString("phase") != "waiting") return false
        val recording = phoneTranscriptSource(id, job) ?: return false
        if (recording.trashedAtMs != null || recording.shortDecisionPending ||
            recording.status == MobileMeetingStatus.DRAFT || isRecordingInProgress(recording.status)
        ) return false
        val audio = (if (job.optBoolean("personal")) phoneAudio(id) else completedAudioFile(id)) ?: return false
        return !directCloudEligible(audio, job)
    }

    /**
     * Runs `POST /account/v1/transcribe/direct` from background sync without requiring a visible Activity
     * or cancelling when the user leaves the screen. Falls back to on-device recognition when ineligible,
     * over 25 MiB, or after bounded transient retries.
     */
    fun prepareDirectPhoneTranscripts(
        active: () -> Boolean,
        onDeferred: (Exception) -> Unit = {},
        maxRecordings: Int = DIRECT_MAX_RECORDINGS_PER_PASS,
        transcribe: (File, Locale) -> DirectTranscriptionResult = { file, locale -> transcribeDirectDetailed(file, locale) }
    ): Boolean {
        if (!active()) return false
        offerAutomaticPersonalRecordings(localOnly = true)
        val current = features()
        if (current.recordingProviders != null || !current.directCloudTranscription || current.audioStorage) return false
        var newlyReady = false
        // One upload a pass: a queue of 25 MiB recordings must never hold the rest of the sync hostage.
        var transcribed = 0
        for (id in phoneTranscripts.ids()) {
            if (!active()) return false
            val job = phoneTranscripts.state(id) ?: continue
            if (job.optString("phase") != "waiting" || job.optBoolean("directFallback")) continue
            val recording = phoneTranscriptSource(id, job)
            if (recording != null && (recording.trashedAtMs != null || recording.shortDecisionPending ||
                    recording.status == MobileMeetingStatus.DRAFT || isRecordingInProgress(recording.status))) continue
            val audio = if (job.optBoolean("personal")) phoneAudio(id) else completedAudioFile(id)
            if (recording == null || audio == null) {
                phoneTranscripts.fail(id, "missing_audio")
                continue
            }
            // The owner chose this phone. Uploading the audio behind that choice is not ours to make.
            if (onDeviceOnly(job)) continue
            if (audio.length() !in 1L..DIRECT_TRANSCRIBE_MAX_BYTES) {
                phoneTranscripts.markDirectFallback(id)
                continue
            }
            if (transcribed >= maxRecordings) continue
            val flightKey = session.scope + "/" + id
            if (!directInFlight.add(flightKey)) continue
            try {
                transcribed++
                val result = transcribe(audio, Locale.forLanguageTag(job.getString("locale")))
                when (result) {
                    is DirectTranscriptionResult.Success -> {
                        phoneTranscripts.recognize(id, audio, {
                            active() && phoneTranscriptSource(id, job)?.let {
                                it.trashedAtMs == null && it.audioFileName == recording.audioFileName
                            } == true
                        }) { _, _ -> result.text }
                        if (phoneTranscripts.state(id)?.optString("phase") == "ready") newlyReady = true
                    }
                    DirectTranscriptionResult.Unauthorized -> throw AccountHttpError(401, "unauthorized")
                    is DirectTranscriptionResult.PermanentFailure -> phoneTranscripts.markDirectFallback(id)
                    is DirectTranscriptionResult.TransientFailure -> {
                        val attempts = phoneTranscripts.recordDirectAttempt(id)
                        if (attempts >= DIRECT_MAX_TRANSIENT_ATTEMPTS) phoneTranscripts.markDirectFallback(id)
                        else onDeferred(result.error)
                    }
                }
            } finally {
                directInFlight.remove(flightKey)
            }
        }
        return newlyReady && active() && features().canPublishPhoneText
    }

    /** Recognition is local and can complete offline. The source and exact login are rechecked on completion. */
    fun preparePhoneTranscripts(active: () -> Boolean, recognize: (File, java.util.Locale) -> String): Boolean =
        preparePhoneTranscripts(active, skipDirectEligible = false) { _, audio, locale -> recognize(audio, locale) }

    internal fun preparePhoneTranscripts(
        active: () -> Boolean,
        skipDirectEligible: Boolean = false,
        stillVisible: () -> Boolean = { true },
        recognize: (String, File, java.util.Locale) -> String
    ): Boolean {
        foregroundRequired = false
        if (!active()) return false
        offerAutomaticPersonalRecordings(localOnly = true)
        var newlyReady = false
        for (id in phoneTranscripts.ids()) {
            if (!active()) return false
            val job = phoneTranscripts.state(id) ?: continue
            if (job.optString("phase") != "waiting") continue
            val recording = phoneTranscriptSource(id, job)
            if (recording != null && (recording.trashedAtMs != null || recording.shortDecisionPending ||
                recording.status == MobileMeetingStatus.DRAFT || isRecordingInProgress(recording.status))) continue
            val audio = if (job.optBoolean("personal")) phoneAudio(id) else completedAudioFile(id)
            if (recording == null || audio == null) {
                phoneTranscripts.fail(id, "missing_audio")
                continue
            }
            if (skipDirectEligible && (directCloudEligible(audio, job) || directInFlight.contains(session.scope + "/" + id))) {
                continue
            }
            try {
                phoneTranscripts.recognize(id, audio, {
                    active() && phoneTranscriptSource(id, job)?.let { it.trashedAtMs == null && it.audioFileName == recording.audioFileName } == true
                }) { file, locale -> recognize(id, file, locale) }
                if (phoneTranscripts.state(id)?.optString("phase") == "ready") newlyReady = true
            } catch (error: InterruptedException) {
                throw error
            } catch (error: java.util.concurrent.CancellationException) {
                throw error
            } catch (error: PhoneRecognitionException) {
                // The phone went to the background or locked mid-recognition. Nothing is wrong with the
                // recording, so the job waits where it is and the next time Imba-Context is on screen it finishes.
                // Off screen, AICore refuses for its own reasons and does not always say which: blaming the
                // recording there would fail a job that only needed Imba-Context back in front of the owner.
                if (error.reason == PhoneRecognitionFailure.SPEECH_PERMISSION_REQUIRED && active())
                    phoneTranscripts.fail(id, "speech_permission", error.message)
                else if (error.reason == PhoneRecognitionFailure.FOREGROUND_REQUIRED || !stillVisible()) foregroundRequired = true
                else if (active()) phoneTranscripts.fail(id, "model", error.message)
            } catch (error: Exception) {
                if (active()) phoneTranscripts.fail(id, "local_storage")
            }
        }
        return newlyReady && active() && features().canPublishPhoneText
    }

    /**
     * Zero-config beta cloud transcription via `POST /account/v1/transcribe/direct`.
     * Returns formatted diarized text with timestamps when successful, or `null` to allow fallback to on-device speech.
     */
    fun transcribeDirect(audio: File, locale: Locale): String? =
        (transcribeDirectDetailed(audio, locale, allowWhenAudioStorage = false) as? DirectTranscriptionResult.Success)?.text

    internal fun transcribeDirectDetailed(
        audio: File,
        locale: Locale,
        allowWhenAudioStorage: Boolean = false
    ): DirectTranscriptionResult {
        val current = features()
        if (current.recordingProviders != null || !current.directCloudTranscription || (!allowWhenAudioStorage && current.audioStorage)) {
            return DirectTranscriptionResult.PermanentFailure(0, "direct_transcription_disabled")
        }
        val size = audio.length()
        if (size <= 0L || size > DIRECT_TRANSCRIBE_MAX_BYTES) {
            return DirectTranscriptionResult.PermanentFailure(413, "body_too_large")
        }
        val lang = when (locale.language.lowercase(Locale.US)) {
            "es" -> "spa"
            "en" -> "eng"
            "pt" -> "por"
            "fr" -> "fra"
            "de" -> "deu"
            "it" -> "ita"
            else -> ""
        }
        val query = buildString {
            append("?filename=").append(URLEncoder.encode(audio.name, "UTF-8"))
            if (lang.isNotEmpty()) append("&language=").append(lang)
        }
        val origin = session.origin.trimEnd('/')
        val url = URI("$origin/account/v1/transcribe/direct$query").toURL()
        return try {
            val conn = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                doOutput = true
                connectTimeout = 20_000
                readTimeout = 180_000
                instanceFollowRedirects = false
                setFixedLengthStreamingMode(size)
                setRequestProperty("Authorization", "Bearer ${session.token}")
                setRequestProperty("Content-Type", if (audio.extension.equals("wav", true)) "audio/wav" else "audio/mp4")
            }
            try {
                conn.outputStream.use { out ->
                    audio.inputStream().buffered().use { input -> input.copyTo(out) }
                }
                val code = conn.responseCode
                if (code !in 200..299) {
                    if (code == 401) return DirectTranscriptionResult.Unauthorized
                    val errReason = runCatching {
                        conn.errorStream?.bufferedReader(Charsets.UTF_8)?.use { JSONObject(it.readText()).optNullableString("error") }
                    }.getOrNull()
                    return if (code == 429 && errReason == "beta_monthly_quota_exceeded") {
                        DirectTranscriptionResult.PermanentFailure(code, errReason)
                    } else if (permanentAccountFailure(code)) {
                        DirectTranscriptionResult.PermanentFailure(code, errReason)
                    } else {
                        DirectTranscriptionResult.TransientFailure(AccountHttpError(code, errReason))
                    }
                }
                val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                val formatted = formatDirectTranscript(JSONObject(raw))
                if (formatted != null) DirectTranscriptionResult.Success(formatted)
                else DirectTranscriptionResult.PermanentFailure(code, "empty_transcript")
            } finally {
                conn.disconnect()
            }
        } catch (error: IOException) {
            DirectTranscriptionResult.TransientFailure(error)
        } catch (error: Exception) {
            DirectTranscriptionResult.PermanentFailure(0, error.message)
        }
    }

    private fun pullSnapshot(request: (String, String, JSONObject?, ByteArray?) -> JSONObject, force: Boolean) {
        val prior = (if (force) null else storage.getString("version", null))?.takeIf { it.matches(versionFormat) }
        val reply = request(snapshotPath(prior), "GET", null, null)
        if (reply.optBoolean("unchanged") && prior != null && reply.optString("version") == prior) return
        val list = reply.getJSONArray("meetings")
        val version = reply.optNullableString("version")?.takeIf { it.matches(versionFormat) }
        check(storage.commit(mapOf("snapshot" to list.toString(), "version" to version,
            "google-bookings" to (reply.optJSONArray("pendingGoogleBookings") ?: JSONArray()).toString())))
        for (row in list.objects()) {
            val id = row.optString("id").trim()
            if (id.isEmpty()) continue
            if (row.optBoolean("deleted")) {
                evictContextSegments(id)
            } else if (row.has("contextSegments")) {
                val rowOwner = row.optNullableString("ownerUserId")
                val rowProject = AccountProject.read(row.optJSONObject("project"))?.id?.toString()
                    ?: row.optNullableString("projectId")
                cacheContextSegments(id, row.optJSONArray("contextSegments"), ownerUserId = rowOwner, projectId = rowProject)
            }
        }
        evictTranscripts()
        evictStaleContextSegments()
        applyDeletedRecordings()
    }

    private fun remoteRecording(meetingId: String, recordingId: String): JSONObject? = cached()
        .firstOrNull { it.getString("id") == meetingId }?.optJSONArray("recordings")?.objects()
        ?.firstOrNull { it.optString("id").equals(recordingId, true) }

    private fun keepsTranscript(recording: JSONObject?) = recording != null && recording.opt("transcriptAvailable") != false

    // Cached transcripts follow the snapshot: a recording that left it, or reports no transcript, loses its copy.
    private fun evictTranscripts() {
        val listed = cached().flatMap { (it.optJSONArray("recordings") ?: JSONArray()).objects() }
            .filter(::keepsTranscript).map { it.optString("id") }.toSet()
        transcripts?.retain(listed)
    }

    private fun archiveDigest(recording: JSONObject?) = recording?.takeIf { it.optString("source") == "mac-archive" }
        ?.optNullableString("sha256")

    private fun matchesDigest(text: String, expected: String?) = expected == null ||
        MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8)).hex() == expected

    /** Check the advertised digest too: retranscribing an archive can change the words without changing its size. */
    fun cachedTranscript(recording: JSONObject): String? {
        if (!hasRemoteTranscript(recording)) return null
        val id = recording.optString("id")
        if (runCatching { UUID.fromString(id) }.isFailure) return null
        return transcripts?.read(id, transcriptBytes(recording))?.takeIf { matchesDigest(it, archiveDigest(recording)) }
    }

    /**
     * Returns a recording's transcript from the phone cache or `GET meetings/:id/recordings/:rid/transcript`, and null
     * when the service has none (404). The copy is kept only while the snapshot still lists the recording.
     */
    fun loadTranscript(meetingId: String, recordingId: String, fetch: (String) -> String): String? {
        val recording = UUID.fromString(recordingId).toString()
        val path = meetingPath(meetingId) + "/recordings/" + recording + "/transcript"
        val metadata = remoteRecording(meetingId, recording)
        val digest = archiveDigest(metadata)
        metadata?.let(::cachedTranscript)?.let { return it }
        val text = try { fetch(path) } catch (error: AccountHttpError) {
            if (error.status == 404) return null
            throw error
        }
        if (!matchesDigest(text, digest) || (digest != null && digest != archiveDigest(remoteRecording(meetingId, recording)))) {
            throw IOException("Transcript changed while loading")
        }
        transcripts?.write(recording, text) {
            val current = remoteRecording(meetingId, recording)
            keepsTranscript(current) && digest == archiveDigest(current)
        }
        if (text.isNotBlank()) runCatching { pruneConfirmedAudio(fetchTranscript = null) }
        return text
    }

    private val featureSession: String get() =
        MessageDigest.getInstance("SHA-256").digest(("features\n" + session.token).toByteArray()).hex()

    /** Capabilities cached for this signed-in session; none until [refreshFeatures] has succeeded once. */
    fun features(): AccountFeatures = objectFor("features")?.takeIf { it.optString("session") == featureSession }
        ?.let(AccountFeatures::from) ?: AccountFeatures.NONE

    /**
     * Reads `features` from `GET /auth/session`, at most once per [FEATURES_MAX_AGE_MS] for a signed-in session, so a
     * capability the service gains reaches a long-lived sign-in instead of waiting for the next one. A service that
     * still lacks chunked imports is asked again after [FEATURES_RETRY_MS].
     */
    /** A later session expiry the last [refreshFeatures] read from the service, or 0; see [AccountSessions.adoptExpiry]. */
    @Volatile var renewedUntil = 0L
        private set

    fun refreshFeatures(request: (String, String, JSONObject?, ByteArray?) -> JSONObject): AccountFeatures {
        objectFor("features")?.takeIf { it.optString("session") == featureSession &&
            it.optJSONObject("features")?.has("transcriptImportChunks") == true &&
            System.currentTimeMillis() - it.optLong("checkedAt") in 0L..(
                if (it.optJSONObject("features")?.optBoolean("transcriptImportChunks") == true) FEATURES_MAX_AGE_MS
                else FEATURES_RETRY_MS) }?.let { return AccountFeatures.from(it) }
        val reply = request("/auth/session", "GET", null, null)
        check(reply.optNullableString("userId")?.let { it == session.userId } != false) { "Session belongs to another account." }
        reply.optLong("expiresAt", 0L).takeIf { it > session.expiresAt }?.let { renewedUntil = it }
        val features = AccountFeatures.from(reply)
        save("features", JSONObject().put("session", featureSession).put("features", features.json()).put("checkedAt", System.currentTimeMillis()))
        return features
    }

    /**
     * Deletes the account on the service (`POST account/delete`). Only after `202 {"status": "deleting"}` does it
     * [keepRecordings] (hand the phone recordings to the personal library), remove this account's snapshot, version,
     * outbox, capabilities and cached transcripts, and [forgetSession]. Any error before that changes nothing on the phone.
     */
    fun deleteAccount(request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
                      keepRecordings: () -> Unit = {}, forgetSession: () -> Unit) {
        val reply = request("/account/delete", "POST", JSONObject().put("confirmation", ACCOUNT_DELETION_CONFIRMATION), null)
        check(reply.optString("status") == "deleting") { "Unexpected account deletion reply." }
        var failure: Exception? = null
        try {
            try { keepRecordings() } catch (error: Exception) { failure = error }
            try { forgetAccount() } catch (error: Exception) { failure = failure ?: error }
        } finally { forgetSession() }
        failure?.let { throw LocalWipeIncomplete(it) }
    }

    /** Removes everything this class stores for the account. Recordings in [MobileMeetingStore] are not touched. */
    internal fun forgetAccount() {
        val stored = phoneTranscripts.forgetAccount { storage.commit(keys("").associateWith { null }) }
        val cleared = transcripts?.clear() ?: true
        // The rows are gone, so this deletes every photo file they referred to.
        photos.sweep()
        check(stored && cleared) { "Phone storage is unavailable." }
    }

    /**
     * Purges locally cached shared-project data, third-party meetings/transcripts, and registry
     * entries for [projectId] upon `membership_revoked` / `purgeCaches: true`, while preserving own
     * local captures and [MobileMeetingStore] recordings completely intact.
     */
    internal fun purgeSharedProjectCaches(
        projectId: String,
        revokedMeetingIds: Collection<String> = emptyList(),
    ): SharedProjectCalendarPurge {
        val cleanId = projectId.trim()
        if (cleanId.isEmpty()) {
            return SharedProjectCalendarPurge(emptySet(), emptySet(), 0, false)
        }
        val lowerProjectId = cleanId.lowercase(Locale.ROOT)
        val explicitMeetingIds = revokedMeetingIds.map { it.trim().lowercase(Locale.ROOT) }.filter { it.isNotEmpty() }.toSet()

        val currentSnapshot = cached()
        val keptSnapshot = mutableListOf<JSONObject>()
        val purgedMeetingIds = mutableSetOf<String>()
        val purgedTranscriptIds = mutableSetOf<String>()

        for (row in currentSnapshot) {
            val rowId = row.optString("id")
            val rowProjectId = AccountProject.read(row.optJSONObject("project"))?.id?.toString()
                ?: row.optNullableString("projectId")
            val matchesProject = rowProjectId?.equals(cleanId, ignoreCase = true) == true
            val isOwnCapture = row.optString("kind") == "capture"
            val rowOwner = row.optNullableString("ownerUserId")
            val isThirdPartyOrShared = !isOwnCapture && rowOwner != session.userId && (
                (rowOwner != null && rowOwner != session.userId) ||
                row.optBoolean("thirdParty") ||
                rowId.lowercase(Locale.ROOT) in explicitMeetingIds
            )
            if ((matchesProject && isThirdPartyOrShared) || (!isOwnCapture && rowId.lowercase(Locale.ROOT) in explicitMeetingIds && rowOwner != session.userId)) {
                if (rowId.isNotEmpty()) {
                    purgedMeetingIds += rowId
                    photos.forgetMeeting(rowId)
                }
                val recs = row.optJSONArray("recordings")?.objects().orEmpty()
                for (rec in recs) {
                    val recId = rec.optString("id")
                    if (recId.isNotEmpty() && runCatching { UUID.fromString(recId) }.isSuccess) {
                        transcripts?.remove(recId)
                        purgedTranscriptIds += recId
                    }
                }
            } else {
                keptSnapshot += row
            }
        }

        val edits = mutableMapOf<String, String?>()
        if (purgedMeetingIds.isNotEmpty()) {
            edits["snapshot"] = JSONArray(keptSnapshot).toString()
            edits["version"] = null
            for (mid in purgedMeetingIds) {
                if (storage.getString("edit-$mid")?.let { runCatching { JSONObject(it).optString("kind") != "capture" }.getOrDefault(true) } == true) {
                    edits["edit-$mid"] = null
                    edits[SENT_MUTATION + mid] = null
                }
            }
        }
        val ownMeetingIds = (
            phoneRecordings().filter { recordingOwner(it) == session.scope }.map { normalizeMeetingId(personalMeetingID(it.id)) } +
                mediaStore?.list(includeTrashed = true).orEmpty().mapNotNull { it.sourceEventKey?.let(::normalizeMeetingId) }
            ).toSet()
        val purgedLowerMeetings = (purgedMeetingIds + explicitMeetingIds).map(::normalizeMeetingId).filter { it.isNotEmpty() }.toSet()
        var purgedCacheKeys = 0
        for (key in storage.keys("context-segments-")) {
            if (key.startsWith("context-segments-meta-")) continue
            val mid = normalizeMeetingId(key.removePrefix("context-segments-"))
            val meta = runCatching { storage.getString("context-segments-meta-$mid")?.let(::JSONObject) }.getOrNull()
            val owner = meta?.optNullableString("ownerUserId")
            val isOwnCapture = owner == session.userId || (owner == null && mid in ownMeetingIds && mid !in purgedLowerMeetings)
            if (isOwnCapture) continue
            val metaProjects = meta?.optJSONArray("projectIds")?.toNonBlankStringList().orEmpty().map { it.lowercase(Locale.ROOT) }.toSet()
            val segmentProjects = runCatching { storage.getString(key)?.let(::JSONArray)?.objects() }.getOrNull().orEmpty()
                .mapNotNull { it.optNullableString("project_id")?.lowercase(Locale.ROOT) }.toSet()
            val matchesProject = lowerProjectId in metaProjects || lowerProjectId in segmentProjects
            if (mid in purgedLowerMeetings || matchesProject) {
                edits[key] = null
                edits["context-segments-meta-$mid"] = null
                purgedCacheKeys++
            }
        }

        val sharedPrefixes = listOf(
            "shared-bundle-",
            "shared-memberships-",
            "shared-context-",
            "shared-autoshare-",
            "shared-project-",
            "shared-visibility-",
            "shared-outbox-",
            "shared-reconcile-",
        )
        for (prefix in sharedPrefixes) {
            for (key in storage.keys(prefix)) {
                val suffix = key.removePrefix(prefix).lowercase(Locale.ROOT)
                if (suffix == lowerProjectId || suffix.startsWith("$lowerProjectId-") || suffix.startsWith("$lowerProjectId:")) {
                    edits[key] = null
                    purgedCacheKeys++
                }
            }
        }
        if (edits.isNotEmpty()) {
            check(storage.commit(edits)) { "Phone storage is unavailable." }
        }
        personalTranscriptions.removeRecentProject(cleanId)
        val removedFromRegistry = projectRegistry.purgeProject(cleanId)
        return SharedProjectCalendarPurge(
            purgedMeetingIds = purgedMeetingIds,
            purgedTranscriptIds = purgedTranscriptIds,
            purgedCalendarCacheKeys = purgedCacheKeys,
            removedRegistryProject = removedFromRegistry,
        )
    }

    private fun isRemotelyDeleted(meetingId: String): Boolean =
        pending(meetingId) == null && cached().any { it.getString("id") == meetingId && it.optBoolean("deleted") }

    // One sync runs per process. The caller supplies the live-session check for every outbound request.
    fun sync(request: (String, String, JSONObject?, ByteArray?) -> JSONObject) = sync(request, null, null, null)

    fun sync(request: (String, String, JSONObject?, ByteArray?) -> JSONObject, verifyReadback: ((String, ByteArray) -> Unit)? = null,
             sendPhoto: ((String, ByteArray, Map<String, String>) -> JSONObject)? = null,
             fetchTranscript: ((String) -> String)? = null) =
        sync(request, verifyReadback, sendPhoto, fetchTranscript, null)

    internal fun sync(
        request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
        verifyReadback: ((String, ByteArray) -> Unit)? = null,
        sendPhoto: ((String, ByteArray, Map<String, String>) -> JSONObject)? = null,
        fetchTranscript: ((String) -> String)? = null,
        directTranscribe: ((File, Locale) -> DirectTranscriptionResult)? = null
    ) {
        recoverAudio()
        personalMedia?.recoverInterrupted()
        applyDeletedRecordings()
        // One item the service will not accept must not keep the outbox, the audio uploads and the pull from running.
        // The first deferred failure is remembered and rethrown at the end, so the job still retries the whole cycle.
        var deferred: Exception? = null
        fun noteDeferred(stage: String, error: Exception) {
            val detail = if (error is AccountHttpError) "HTTP ${error.status}${error.reason?.let { " ($it)" } ?: ""}"
            else "${error::class.java.simpleName}: ${error.message ?: "unknown"}"
            logSyncWarn("sync stage=$stage deferred: $detail")
            if (deferred == null) deferred = error
        }
        val deletedRecording = features().recordingDelete && recordingDeletes.flush(removeLocal = ::removeScopedAudio,
            request = request, defer = { noteDeferred("recordingDeletes", it) })
        offerAutomaticPersonalRecordings()
        refreshPhoneCaptureDetails()
        val f = features()
        val phoneRecs = phoneRecordings()
        val phoneTxSummary = phoneTranscripts.ids().groupBy { id ->
            val st = phoneTranscripts.state(id)
            val phase = st?.optString("phase") ?: "none"
            val prob = st?.optString("problem")?.takeIf { it.isNotEmpty() }
            if (prob != null) "$phase/$prob" else phase
        }.entries.joinToString(",") { "${it.key}=${it.value.size}" }
        val mutIds = mutationIds()
        val mutSummary = mutIds.groupBy { id ->
            pending(id)?.optString("problem")?.takeIf { it.isNotEmpty() } ?: "pending"
        }.entries.joinToString(",") { "${it.key}=${it.value.size}" }
        val audioKeyCount = keys("audio-").size
        logSyncInfo(
            "sync start: phoneRecs=${phoneRecs.size} phoneTx=[$phoneTxSummary] mutations=[$mutSummary] audioKeys=$audioKeyCount " +
                "features=(archive=${f.transcriptArchive},audio=${f.audioStorage},publishText=${f.canPublishPhoneText},chunks=${f.transcriptImportChunks})"
        )
        for (rec in phoneRecs) {
            val st = phoneTranscripts.state(rec.id)
            val txPhase = st?.optString("phase") ?: "none"
            val txProb = st?.optString("problem")?.takeIf { it.isNotEmpty() } ?: "-"
            val txDetail = st?.optString("detail")?.takeIf { it.isNotEmpty() } ?: "-"
            val audioBytes = phoneAudio(rec.id)?.length() ?: -1L
            logSyncInfo(
                "phoneRec id=${rec.id.take(8)} status=${rec.status} created=${rec.createdAtMs} durMs=${rec.durationMs} " +
                    "audioBytes=$audioBytes trashed=${rec.trashedAtMs != null} autoDel=${rec.audioAutoDeletedAtMs != null} " +
                    "tx=$txPhase/$txProb detail=$txDetail"
            )
        }
        for (k in keys("audio-")) {
            val rid = k.removePrefix("audio-")
            val st = upload(rid)
            logSyncInfo(
                "audioKey id=${rid.take(8)} provider=${st?.optString("provider")} nextPart=${st?.optInt("nextPart", -1)} " +
                    "problem=${st?.optString("problem")?.takeIf { it.isNotEmpty() } ?: "-"}"
            )
        }
        val ready = if (!features().canPublishPhoneText) emptyList() else phoneTranscripts.ids().filter { id ->
            val job = phoneTranscripts.state(id)
            job != null && phoneTranscripts.readyForService(id, verifyReadback != null) &&
                phoneTranscriptSource(id, job)?.let { it.trashedAtMs == null } == true
        }
        for (id in ready) {
            val job = phoneTranscripts.state(id) ?: continue
            val meeting = job.getString("meeting")
            val capture = currentCapture(id, job) ?: job.optJSONObject("capture") ?: continue
            val existing = pending(meeting)
            if (existing?.optBoolean("needsAudioStorage") == true) {
                existing.remove("needsAudioStorage")
                save("edit-" + meeting, existing)
            } else if (existing == null && cached().none { it.optString("id") == meeting }) {
                val spent = storage.getString(SENT_MUTATION + meeting)
                val initial = if (spent != null) JSONObject(capture.toString()).put("mutationId", spent) else capture
                save("edit-" + meeting, initial)
            } else if (existing != null && refreshableCapture(existing, meeting)) {
                // Never sent and not in the account, so the name and project the owner has since typed still
                // belong in the creation itself. Its mutation key has carried no other body, so it is kept.
                val revised = JSONObject(capture.toString()).put("mutationId", existing.getString("mutationId"))
                if (revised.toString() != existing.toString()) save("edit-" + meeting, revised)
            } else if (existing != null && !existing.optBoolean("deleted") &&
                (capture.optString("title") != existing.optString("title") ||
                    pendingProject(capture, null)?.id != pendingProject(existing, null)?.id)) {
                // The staged body is spoken for: whatever changed here goes out as an edit of the meeting once
                // the account holds it, with a revision of its own rather than a mutation key already used.
                notePhoneCaptureEdit(id)
            }
        }
        keys("promote-").forEach { personalTranscriptions.prepareUpgrade(it.removePrefix("promote-")) }
        var scheduleUnavailable = false
        var sent = deletedRecording
        for (id in mutationIds()) {
            val pending = pending(id) ?: continue
            if (pending.has("problem")) continue
            if (pending.optBoolean("needsAudioStorage") && !features().audioStorage) continue
            // The exact entry being sent. Every request below takes as long as the network does, and
            // "Descartar" runs on the main thread meanwhile: a reply must never write back over an
            // entry the owner has since discarded, nor put its change into the snapshot.
            val outbound = storage.getString("edit-$id", null)
            fun stillOutbound() = storage.getString("edit-$id", null) == outbound
            fun keepOutbound(value: JSONObject?): Boolean {
                if (!stillOutbound()) return false
                save("edit-$id", value)
                return true
            }
            sending.add(session.scope + "/" + id)
            try {
                val oldRow = cached().firstOrNull { it.getString("id") == id }
                if (checkAvailability != null && !pending.optBoolean("deleted") && pending.optString("kind") != "capture" &&
                    oldRow?.optString("kind") != "capture" && (oldRow == null || Instant.parse(oldRow.getString("startAt")) != Instant.parse(pending.getString("startAt")) ||
                        Instant.parse(oldRow.getString("endAt")) != Instant.parse(pending.getString("endAt")))) {
                    val schedulingFeatures = request("/auth/session", "GET", null, null).optJSONObject("features")
                    val protected = schedulingFeatures?.optBoolean("scheduleProtection") == true
                    if (!protected || pending.optBoolean("acceptScheduleConflict") && schedulingFeatures?.optBoolean("scheduleConflictOverride") != true) {
                        if (keepOutbound(pending.put("scheduleBlocked", true))) scheduleUnavailable = true
                        continue
                    }
                    try { checkAvailability.invoke(Instant.parse(pending.getString("startAt")), Instant.parse(pending.getString("endAt"))) }
                    catch (e: GoogleRejected) {
                        if (e.textRes == R.string.schedule_overlap && pending.optBoolean("acceptScheduleConflict")) { /* confirmed for this exact mutation */ }
                        else if (e.textRes == R.string.schedule_overlap) { keepOutbound(pending.put("problem", "schedule_conflict")); continue }
                        else if (keepOutbound(pending.put("scheduleBlocked", true))) scheduleUnavailable = true
                        if (e.textRes != R.string.schedule_overlap) continue
                    }
                }
                // Written before the wire, not after: a mutation key whose answer never arrived has still been
                // spent, and nothing may put a different body behind it.
                storage.commit(mapOf(SENT_MUTATION + id to pending.optString("mutationId")))
                val accepted = request(meetingPath(id), "PUT", meetingRequest(pending), null).getJSONObject("meeting")
                // Discarded (or re-staged) while this was in flight. The account has the change and
                // the forced pull below will report whatever it really holds; adopting it here would
                // put the discarded edit back into the snapshot as if it had been kept.
                if (!stillOutbound()) { sent = true; continue }
                val previous = cached()
                if (!accepted.optBoolean("deleted")) {
                    val old = previous.firstOrNull { it.getString("id") == id }
                    old?.optJSONArray("recordings")?.let { accepted.put("recordings", it) }
                    // The meeting PUT answers with the meeting alone; its photos are still the ones
                    // the last pull reported, and dropping them would blank the gallery until then.
                    old?.optJSONArray("photos")?.let { accepted.put("photos", it) }
                }
                val cached = previous.filter { it.getString("id") != id } + accepted
                // Persist the accepted revision and clear its outbox entry in one transaction.
                val edits = mutableMapOf<String, String?>("snapshot" to JSONArray(cached).toString(), "version" to null)
                val canAdopt = features().projectSync && accepted.optInt("revision") == pending.optInt("baseRevision") + 1
                if (projectSelectionAccepted(pending, accepted, allowNameAdoption = canAdopt)) {
                    edits["edit-$id"] = null
                    edits[SENT_MUTATION + id] = null
                }
                else {
                    // Older servers can acknowledge the meeting while ignoring an explicit assignment.
                    if (accepted.optBoolean("deleted") || accepted.getInt("revision") != pending.getInt("baseRevision") + 1) {
                        // A replay can return a newer revision already changed on the other device.
                        pending.put("problem", 409)
                    } else {
                        pending.put("title", accepted.getString("title")).put("startAt", accepted.getString("startAt"))
                            .put("endAt", accepted.getString("endAt")).put("baseRevision", accepted.getInt("revision"))
                            .put("mutationId", UUID.randomUUID().toString()).put("problem", "unsupported_project")
                    }
                    edits["edit-$id"] = pending.toString()
                }
                // The snapshot and the outbox entry move together, and only while the entry is still
                // the one that was sent. This check and the commit are two steps, not one: what
                // closes the gap between them is the screen refusing "Descartar" while [isSending].
                if (stillOutbound()) check(storage.commit(edits))
                sent = true
            } catch (error: AccountHttpError) {
                if (error.status == 401) throw error
                if (!permanent(error.status)) {
                    noteDeferred("mutationPut", error)
                    continue
                }
                if (error.reason == "mutation_key_reused") {
                    // The first attempt landed and its answer was lost. Nothing here is the owner's to resolve:
                    // once the pull brings the meeting in, this goes out as an ordinary edit of it, at the
                    // revision the account reports. Until then the entry waits instead of asking anything.
                    val row = cached().firstOrNull { it.getString("id") == id && !it.optBoolean("deleted") }
                    if (row != null) keepOutbound(pending.put("baseRevision", row.getInt("revision"))
                        .put("mutationId", UUID.randomUUID().toString()))
                    continue
                }
                keepOutbound(pending.put("problem", if (error.reason in setOf("schedule_conflict", "google_managed")) error.reason else error.status))
            } catch (error: IOException) {
                // Isolate transient network errors per meeting so other mutations, transcripts, photos, audio and pull continue.
                noteDeferred("mutationPut", error)
            } finally {
                sending.remove(session.scope + "/" + id)
            }
        }
        if (features().transcriptArchive) for (id in ready) {
            val meeting = phoneTranscripts.state(id)?.optString("meeting") ?: continue
            if (pending(meeting) != null) continue
            val job = phoneTranscripts.state(id) ?: continue
            try {
                if (phoneTranscripts.publish(id, request, verifyReadback) { phoneTranscriptSource(id, job)?.let { it.trashedAtMs == null } == true }) sent = true
            } catch (error: AccountHttpError) {
                if (error.status == 401) throw error
                // A status the queue does not classify: refused for good, or worth another cycle.
                if (permanent(error.status)) phoneTranscripts.fail(id, "rejected") else noteDeferred("phoneTranscriptPublish", error)
            } catch (error: IOException) {
                // A part transfer that must resume, or an unconfirmed read-back. The queue keeps its text and cursor.
                noteDeferred("phoneTranscriptPublish", error)
            }
        }
        // Before the audio loop: a photo is small and its upload must not wait behind a recording
        // whose failure ends this cycle. A meeting still in the outbox has no id on the service yet.
        if (sendPhoto != null && features().meetingPhotos) {
            // A meeting the account says is gone will never take a photo again.
            photos.meetings().filter(::isRemotelyDeleted).forEach(photos::forgetMeeting)
            val flushed = photos.flush(sendable = { meeting ->
                pending(meeting) == null && !isRemotelyDeleted(meeting) &&
                    cached().any { it.getString("id") == meeting && !it.optBoolean("deleted") }
            }, send = sendPhoto, defer = { noteDeferred("photosFlush", it) })
            if (flushed) sent = true
        }
        val audioKeys = if (features().transcriptArchive && !features().audioStorage) emptyList() else keys("audio-")
        var pulled = false
        if (audioKeys.any { upload(it.removePrefix("audio-"))?.has("problem") != true }) {
            pullSnapshot(request, force = sent)
            pulled = true
        }
        var uploadedAudio = false
        fun handleProviderNotAllowedFallback(id: String, key: String, state: JSONObject, file: File) {
            val meetingId = state.getString("meeting")
            val canTryDirect = features().recordingProviders == null && features().directCloudTranscription &&
                file.isFile && file.length() in 1L..DIRECT_TRANSCRIBE_MAX_BYTES &&
                state.optString("provider") != PRIVATE_AUDIO &&
                !state.optBoolean("directFallbackExhausted")
            if (!canTryDirect) {
                state.remove("directFallbackPending")
                save(key, state.put("problem", 400).put("problemReason", "provider_not_allowed"))
                return
            }
            val locale = phoneTranscripts.state(id)?.optNullableString("locale")?.let(Locale::forLanguageTag)
                ?: personalTranscriptions.recognitionLocale()
            val result = (directTranscribe ?: { audio, loc -> transcribeDirectDetailed(audio, loc, allowWhenAudioStorage = true) })(file, locale)
            when (result) {
                is DirectTranscriptionResult.Success -> {
                    val personal = state.optBoolean("personal")
                    val capture = if (personal) phoneTranscriptSource(id, state)?.let {
                        PhoneTranscriptQueue.capture(it, personalTranscriptions.selectedProject(id))
                    } else null
                    val staged = phoneTranscripts.storeReadyDirect(id, meetingId, personal, locale, result.text, capture)
                    if (!staged && phoneTranscripts.state(id) == null) {
                        state.remove("directFallbackPending")
                        save(key, state.put("problem", 400).put("problemReason", "provider_not_allowed").put("directFallbackExhausted", true))
                        return
                    }
                    check(storage.commit(mapOf(key to null, "promote-$id" to null, "version" to null)))
                    uploadedAudio = true
                    val job = phoneTranscripts.state(id)
                    if (features().canPublishPhoneText && job != null && pending(meetingId) == null &&
                        phoneTranscripts.readyForService(id, verifyReadback != null)
                    ) {
                        try {
                            if (phoneTranscripts.publish(id, request, verifyReadback) {
                                    phoneTranscriptSource(id, job)?.let { it.trashedAtMs == null } == true
                                }) sent = true
                        } catch (error: AccountHttpError) {
                            if (error.status == 401) throw error
                            if (permanent(error.status)) phoneTranscripts.fail(id, "rejected")
                            else noteDeferred("phoneTranscriptPublish", error)
                        } catch (error: IOException) {
                            noteDeferred("phoneTranscriptPublish", error)
                        }
                    }
                }
                DirectTranscriptionResult.Unauthorized -> throw AccountHttpError(401, "unauthorized")
                is DirectTranscriptionResult.PermanentFailure -> {
                    state.remove("directFallbackPending")
                    save(key, state.put("problem", 400).put("problemReason", "provider_not_allowed").put("directFallbackExhausted", true))
                }
                is DirectTranscriptionResult.TransientFailure -> {
                    val attempts = state.optInt("directFallbackAttempts", 0) + 1
                    if (attempts >= DIRECT_MAX_TRANSIENT_ATTEMPTS) {
                        state.remove("directFallbackPending")
                        save(key, state.put("problem", 400).put("problemReason", "provider_not_allowed")
                            .put("directFallbackAttempts", attempts).put("directFallbackExhausted", true))
                    } else {
                        save(key, state.put("directFallbackPending", true).put("directFallbackAttempts", attempts))
                        noteDeferred("transcribeDirectFallback", result.error)
                    }
                }
            }
        }
        val remaining = java.util.ArrayDeque(audioKeys)
        while (remaining.isNotEmpty()) {
            val key = remaining.removeFirst()
            val id = key.removePrefix("audio-")
            val state = upload(id) ?: continue
            if ((state.optString("provider") == PRIVATE_AUDIO || state.optBoolean("transcribeStored") && state.optBoolean("personal")) &&
                !features().audioStorage) continue
            val meetingId = state.getString("meeting")
            val edit = pending(meetingId)
            if (recordingDeletes.deadline(meetingId, id) != null) continue
            if (state.has("problem") && !unparkIfCooledDown(key, state)) continue
            if (edit != null && edit.optString("problem") != "unsupported_project") continue
            if (isRemotelyDeleted(meetingId)) {
                discardUpload(id)
                continue
            }
            // Older one-off authorizations queued an unscoped phone file. Only the persisted account receipt can resume it.
            val file = if (state.optBoolean("personal")) phoneAudio(id)
                ?: previouslyUnscopedMedia?.takeIf { personalTranscriptions.previouslyAuthorized(id) }?.completedAudio(id)
                else completedAudioFile(id)
            if (file == null) {
                if (state.optBoolean("personal")) save(key, state.put("problem", "missing_local_audio"))
                continue
            }
            if (state.optBoolean("directFallbackPending")) {
                handleProviderNotAllowedFallback(id, key, state, file)
                continue
            }
            try {
                sendAccountRecording(id, state, file, request) { save(key, state) }
                check(storage.commit(mapOf(key to null, "version" to null)))
                uploadedAudio = true
                if (personalTranscriptions.prepareUpgrade(id)) remaining.addLast(key)
            } catch (error: AccountHttpError) {
                if (error.status == 401) throw error
                if (error.status == 410 && error.reason in setOf("meeting_deleted", "recording_deleted")) {
                    if (removeScopedAudio(meetingId, id)) discardUpload(id)
                    pullSnapshot(request, force = true)
                    pulled = true
                    continue
                }
                if (error.status == 404) {
                    pullSnapshot(request, force = true)
                    pulled = true
                    if (isRemotelyDeleted(meetingId)) {
                        discardUpload(id)
                        continue
                    }
                }
                if (!permanent(error.status)) {
                    if (error.status == 503 && state.optString("provider") == PRIVATE_AUDIO && features().transcriptArchive) {
                        val attempts = state.optInt("attempts", 0) + 1
                        if (attempts >= 3) {
                            // Parked, not abandoned: unparkIfCooledDown resumes it without asking for a tap.
                            save(key, state.put("attempts", attempts).put("problem", 503).put("parkedAt", System.currentTimeMillis()))
                            continue
                        }
                        save(key, state.put("attempts", attempts))
                    }
                    noteDeferred("sendAccountRecording", error)
                    continue
                }
                if (error.reason == "provider_not_allowed" && state.optString("provider") != PRIVATE_AUDIO) {
                    handleProviderNotAllowedFallback(id, key, state, file)
                    continue
                }
                save(key, state.put("problem", error.status))
            } catch (error: IOException) {
                // Isolate per-recording transfer errors so other queued uploads and snapshot pulls still proceed.
                noteDeferred("sendAccountRecording", error)
            }
        }
        if (!pulled || uploadedAudio) {
            try {
                pullSnapshot(request, force = sent || uploadedAudio)
            } catch (error: AccountHttpError) {
                if (error.status == 401) throw error
                noteDeferred("pullSnapshot", error)
            } catch (error: IOException) {
                noteDeferred("pullSnapshot", error)
            }
        }
        // Automatically delete local `.m4a` audio ONLY once its transcript is confirmed durably saved & synced.
        pruneConfirmedAudio(fetchTranscript)
        if (scheduleUnavailable) throw ScheduleCheckUnavailable()
        deferred?.let { throw it }
    }

    /**
     * A 503 means the service was busy, not that this upload is wrong, so Imba-Context stops asking for a tap and
     * tries again once the cooldown passes. An entry parked by an older build has no stamp: give it one now
     * and let the same cooldown run from here. Any other problem still waits for the owner.
     */
    private fun unparkIfCooledDown(key: String, state: JSONObject): Boolean {
        if (state.optInt("problem") != 503) return false
        val parkedAt = state.optLong("parkedAt", 0L)
        val now = System.currentTimeMillis()
        if (parkedAt <= 0L || parkedAt > now) {
            save(key, state.put("parkedAt", now))
            return false
        }
        if (now - parkedAt < PARKED_UPLOAD_COOLDOWN_MS) return false
        state.remove("problem")
        state.remove("attempts")
        state.remove("parkedAt")
        save(key, state)
        return true
    }

    private fun isSafeToPruneAudio(recording: MobileMeeting, meetingId: String): Boolean {
        if (recording.audioAutoDeletedAtMs != null) return false
        // A transcript with skipped chunks is not a replacement for the recording, whatever confirmed it.
        if (phoneTranscripts.isIncomplete(recording.id)) return false
        if (recording.status !in setOf(MobileMeetingStatus.RECORDED, MobileMeetingStatus.INTERRUPTED)) return false
        if (recording.shortDecisionPending) return false
        if (recording.audioFileName != "${recording.id}.m4a") return false
        if (upload(recording.id) != null || storage.getString("promote-${recording.id}") != null) return false
        if (recordingDeletes.deadline(meetingId, recording.id) != null) return false
        return true
    }

    /**
     * On-device recognition can report success with almost no text (observed: 46 characters for eight
     * minutes of a real meeting). Such a transcript is not a replacement for the recording, so the audio
     * stays unless the text holds at least [MIN_TRANSCRIPT_CHARS_PER_MINUTE] per minute of recording.
     */
    private fun plausiblePhoneTranscript(recording: MobileMeeting): Boolean {
        val chars = phoneTranscripts.localText(recording.id)?.trim()?.length ?: return false
        val minutes = recording.durationMs.coerceAtLeast(0) / 60_000.0
        return chars >= minutes * MIN_TRANSCRIPT_CHARS_PER_MINUTE
    }

    private fun hasConfirmedSyncedPhoneTranscript(recordingId: String, personal: Boolean): Boolean {
        val job = phoneTranscripts.state(recordingId) ?: return false
        if (job.optBoolean("personal") != personal) return false
        if (job.optString("phase") != "synced") return false
        if (job.optBoolean("incomplete")) return false
        return phoneTranscripts.localText(recordingId)?.isNotBlank() == true
    }

    private fun hasConfirmedDownloadedCloudTranscript(
        meetingId: String,
        recordingId: String,
        fetchTranscript: ((String) -> String)?,
    ): Boolean {
        val row = cached().firstOrNull { !it.optBoolean("deleted") && it.optString("id") == meetingId } ?: return false
        val rec = row.optJSONArray("recordings")?.objects()
            ?.firstOrNull { it.optString("id").equals(recordingId, true) } ?: return false
        if (rec.optString("status") != "completed") return false
        val inline = inlineTranscript(rec)?.takeIf { it.isNotBlank() }
        if (inline != null) {
            val cache = transcripts ?: return true
            if (cache.read(recordingId)?.isNotBlank() == true) return true
            val written = runCatching {
                cache.write(recordingId, inline) { keepsTranscript(remoteRecording(meetingId, recordingId)) }
            }.getOrDefault(false)
            return written && cache.read(recordingId)?.isNotBlank() == true
        }
        if (!hasRemoteTranscript(rec)) return false
        if (cachedTranscript(rec)?.isNotBlank() == true) return true
        if (fetchTranscript == null || transcripts == null) return false
        val downloaded = runCatching { loadTranscript(meetingId, recordingId, fetchTranscript) }.getOrNull()
        if (downloaded.isNullOrBlank()) return false
        return cachedTranscript(rec)?.isNotBlank() == true
    }

    /**
     * Deletes local `.m4a` audio files ONLY for recordings whose transcript is confirmed durably saved locally
     * (downloaded & cached cloud transcript, or synced on-device phone transcript). Never deletes audio while
     * recording, queued, uploading, processing, failed, or without a confirmed non-blank local transcript.
     */
    internal fun pruneConfirmedAudio(fetchTranscript: ((String) -> String)? = null): Int {
        var pruned = 0
        for (recording in phoneRecordings()) {
            if (recordingOwner(recording) != session.scope) continue
            val meetingId = personalMeetingID(recording.id)
            if (!isSafeToPruneAudio(recording, meetingId) || phoneAudio(recording.id) == null) continue
            val confirmed = (hasConfirmedSyncedPhoneTranscript(recording.id, personal = true) &&
                plausiblePhoneTranscript(recording)) ||
                hasConfirmedDownloadedCloudTranscript(meetingId, recording.id, fetchTranscript)
            if (confirmed && prunePersonalAudio(recording.id)) pruned++
        }
        for (recording in mediaStore?.list().orEmpty()) {
            val meetingId = recording.sourceEventKey ?: continue
            if (!isSafeToPruneAudio(recording, meetingId) || completedAudioFile(recording.id) == null) continue
            val confirmed = (hasConfirmedSyncedPhoneTranscript(recording.id, personal = false) &&
                plausiblePhoneTranscript(recording)) ||
                hasConfirmedDownloadedCloudTranscript(meetingId, recording.id, fetchTranscript)
            if (confirmed && pruneAccountAudio(recording.id)) pruned++
        }
        return pruned
    }

    /**
     * Owner-safe re-queue for a cloud recording in `failed`/`review`/`queued`/`processing` without deleting its
     * R2 audio (M21). Returns the updated recording JSON or null if the recording is not requeueable (409).
     */
    fun requeueRemoteRecording(meetingId: String, recordingId: String,
                               request: (String, String, JSONObject?, ByteArray?) -> JSONObject): JSONObject? {
        val recording = UUID.fromString(recordingId).toString()
        val updated = try {
            request(meetingPath(meetingId) + "/recordings/" + recording + "/requeue", "POST", JSONObject(), null)
        } catch (error: AccountHttpError) {
            if (error.status == 409 && error.reason == "recording_not_requeueable") return null
            throw error
        }
        val rowView = updated.optJSONObject("recording") ?: updated
        val snapshot = cached().map { row ->
            if (row.getString("id") != meetingId) row
            else row.put("recordings", JSONArray((row.optJSONArray("recordings") ?: JSONArray()).objects().map { existing ->
                if (existing.optString("id").equals(recording, true)) rowView else existing
            }))
        }
        check(storage.commit(mapOf("snapshot" to JSONArray(snapshot).toString(), "version" to null)))
        return rowView
    }

    /**
     * Ends an account recording the service stopped on (`review` or `failed`). The server answers 204, also on a
     * retry, and `409 recording_active` when the recording is not in a discardable state; that returns false.
     */
    fun discardRemoteRecording(meetingId: String, recordingId: String,
                               request: (String, String, JSONObject?, ByteArray?) -> JSONObject): Boolean {
        val recording = UUID.fromString(recordingId).toString()
        try {
            request(meetingPath(meetingId) + "/recordings/" + recording, "DELETE", null, null)
        } catch (error: AccountHttpError) {
            if (error.status == 409 && error.reason == "recording_active") return false
            throw error
        }
        // Hide it until the next full pull confirms the disposal.
        val snapshot = cached().map { row ->
            if (row.getString("id") != meetingId) row
            else row.put("recordings", JSONArray((row.optJSONArray("recordings") ?: JSONArray()).objects()
                .filter { !it.optString("id").equals(recording, true) }))
        }
        check(storage.commit(mapOf("snapshot" to JSONArray(snapshot).toString(), "version" to null)))
        evictTranscripts()
        return true
    }

    fun cachedContextSegments(meetingId: String): JSONArray? {
        val clean = normalizeMeetingId(meetingId)
        if (clean.isEmpty()) return null
        val raw = storage.getString("context-segments-$clean", null) ?: return null
        return runCatching { JSONArray(raw) }.getOrNull()?.takeIf { it.length() > 0 }
    }

    fun cacheContextSegments(
        meetingId: String,
        segments: JSONArray?,
        ownerUserId: String? = null,
        projectId: String? = null,
    ) {
        val clean = normalizeMeetingId(meetingId)
        if (clean.isEmpty()) return
        val nonEmpty = segments?.takeIf { it.length() > 0 }
        if (nonEmpty == null) {
            evictContextSegments(clean)
            return
        }
        val matchingRow = cached().firstOrNull { normalizeMeetingId(it.optString("id")) == clean }
        val resolvedOwner = ownerUserId?.trim()?.takeIf { it.isNotEmpty() }
            ?: matchingRow?.optNullableString("ownerUserId")
            ?: session.userId
        val projectIds = linkedSetOf<String>()
        projectId?.trim()?.takeIf { it.isNotEmpty() }?.let(projectIds::add)
        matchingRow?.let { row ->
            (AccountProject.read(row.optJSONObject("project"))?.id?.toString() ?: row.optNullableString("projectId"))
                ?.trim()?.takeIf { it.isNotEmpty() }?.let(projectIds::add)
        }
        nonEmpty.objects().forEach { seg ->
            seg.optNullableString("project_id")?.trim()?.takeIf { it.isNotEmpty() }?.let(projectIds::add)
        }
        val meta = JSONObject()
            .put("ownerUserId", resolvedOwner)
            .put("projectIds", JSONArray(projectIds.toList()))
        check(storage.commit(mapOf(
            "context-segments-$clean" to nonEmpty.toString(),
            "context-segments-meta-$clean" to meta.toString(),
        ))) { "Phone storage is unavailable." }
    }

    fun evictContextSegments(meetingId: String) {
        val clean = normalizeMeetingId(meetingId)
        if (clean.isEmpty()) return
        check(storage.commit(mapOf(
            "context-segments-$clean" to null,
            "context-segments-meta-$clean" to null,
        ))) { "Phone storage is unavailable." }
    }

    internal fun evictStaleContextSegments() {
        val hasSnapshot = storage.getString("snapshot", null) != null
        val rows = cached()
        val deletedIds = rows.filter { it.optBoolean("deleted") }.map { normalizeMeetingId(it.optString("id")) }.toSet()
        val activeIds = rows.filterNot { it.optBoolean("deleted") }.map { normalizeMeetingId(it.optString("id")) }.toSet()
        val localActiveIds = (
            phoneRecordings().filter { it.trashedAtMs == null }.map { normalizeMeetingId(personalMeetingID(it.id)) } +
                mediaStore?.list()?.filter { it.trashedAtMs == null }.orEmpty().mapNotNull { it.sourceEventKey?.let(::normalizeMeetingId) }
            ).toSet()
        val edits = mutableMapOf<String, String?>()
        for (key in storage.keys("context-segments-")) {
            val mid = normalizeMeetingId(
                if (key.startsWith("context-segments-meta-")) key.removePrefix("context-segments-meta-")
                else key.removePrefix("context-segments-")
            )
            val isDeleted = mid in deletedIds
            val isMissingFromAuthoritativeSnapshot = hasSnapshot && mid !in activeIds && mid !in localActiveIds && pending(mid) == null
            if (isDeleted || isMissingFromAuthoritativeSnapshot) {
                edits["context-segments-$mid"] = null
                edits["context-segments-meta-$mid"] = null
            }
        }
        if (edits.isNotEmpty()) {
            check(storage.commit(edits)) { "Phone storage is unavailable." }
        }
    }

    fun refreshMeetingContextSegments(
        meetingId: String,
        request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
    ): JSONArray {
        val clean = normalizeMeetingId(meetingId)
        require(clean.isNotEmpty()) { "meeting_id_required" }
        val encoded = URLEncoder.encode(clean, "UTF-8").replace("+", "%20")
        val reply = request("/context/meetings/$encoded", "GET", null, null)
        val segments = reply.optJSONArray("segments") ?: JSONArray()
        cacheContextSegments(clean, segments, ownerUserId = reply.optNullableString("ownerUserId"))
        return segments
    }

    /** Best-effort pull of post-meeting context segments for recent meetings with transcripts. */
    fun refreshRecentContextSegments(
        request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
        maxMeetings: Int = 8,
    ) {
        val candidates = cached()
            .filter { row ->
                !row.optBoolean("deleted") &&
                    (row.optJSONArray("recordings")?.objects()?.any {
                        inlineTranscript(it) != null || hasRemoteTranscript(it)
                    } == true)
            }
            .sortedByDescending { it.optString("startAt") }
            .take(maxMeetings)
        for (row in candidates) {
            val id = row.optString("id").trim()
            if (id.isEmpty()) continue
            try {
                refreshMeetingContextSegments(id, request)
            } catch (error: AccountHttpError) {
                if (error.status == 401) throw error
            } catch (_: Exception) {
            }
        }
    }

    fun confirmContextSegment(
        meetingId: String,
        targetProjectId: String,
        segmentIds: List<String>,
        initiativeTag: String? = null,
        matchPhrases: List<String> = emptyList(),
        notes: String = "",
        ownerUserId: String? = null,
        request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
    ): JSONObject {
        val cleanTarget = targetProjectId.trim()
        require(cleanTarget.isNotEmpty()) { "Selecciona un proyecto válido." }
        val cleanMeetingId = normalizeMeetingId(meetingId)
        val cleanSegments = segmentIds.map { it.trim() }.filter { it.isNotEmpty() }
        val cleanPhrases = matchPhrases.map { it.trim() }.filter { it.isNotEmpty() }
        val body = JSONObject()
            .put("targetProjectId", cleanTarget)
            .apply {
                if (cleanMeetingId.isNotEmpty()) put("meetingId", cleanMeetingId)
                if (cleanSegments.isNotEmpty()) put("segmentIds", JSONArray(cleanSegments))
                initiativeTag?.trim()?.takeIf { it.isNotEmpty() }?.let { put("initiativeTag", it) }
                if (cleanPhrases.isNotEmpty()) put("matchPhrases", JSONArray(cleanPhrases))
                if (notes.isNotBlank()) put("notes", notes.trim())
                ownerUserId?.trim()?.takeIf { it.isNotEmpty() }?.let { put("ownerUserId", it) }
            }
        val reply = request("/context/corrections", "POST", body, null)
        if (cleanMeetingId.isNotEmpty() && cleanSegments.isNotEmpty()) {
            val segSet = cleanSegments.toSet()
            val updated = JSONArray()
            cachedContextSegments(cleanMeetingId)?.objects()?.forEach { seg ->
                val copy = JSONObject(seg.toString())
                if (copy.optString("id") in segSet) {
                    copy.put("segment_kind", "project_topic")
                    copy.put("project_id", cleanTarget)
                    copy.put("routing_status", "user_confirmed")
                    copy.put("confidence", 1.0)
                    copy.put("suggested_new_project_name", JSONObject.NULL)
                    initiativeTag?.trim()?.takeIf { it.isNotEmpty() }?.let { copy.put("initiative_tag", it) }
                }
                updated.put(copy)
            }
            if (updated.length() > 0) cacheContextSegments(cleanMeetingId, updated, ownerUserId = ownerUserId, projectId = cleanTarget)
        }
        return reply
    }

    private fun permanent(status: Int) = permanentAccountFailure(status)

    /**
     * Is this meeting's queued change being sent right now?
     *
     * Discarding it at this instant would leave the change on the account with nothing on the phone
     * saying so, so the screen asks the owner to wait the moment it takes instead.
     */
    fun isSending(meetingId: String) = sending.contains(session.scope + "/" + meetingId)

    internal companion object {
        /** Spoken Spanish runs at roughly 700-900 characters a minute; under 60 is a near-empty result. */
        internal const val MIN_TRANSCRIPT_CHARS_PER_MINUTE = 60.0

        /** Outbox entries with a request in the air, across every calendar in this process. */
        private val sending = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
        /** Waiting phone transcripts currently running `POST /account/v1/transcribe/direct`. */
        private val directInFlight = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    }
}

internal const val DIRECT_TRANSCRIBE_MAX_BYTES = 25L * 1024 * 1024
private const val DIRECT_MAX_TRANSIENT_ATTEMPTS = 3
/** Direct transcription uploads whole recordings, so one a pass keeps the calendar sync moving. */
internal const val DIRECT_MAX_RECORDINGS_PER_PASS = 1
/** How long an upload parked on repeated 503s waits before Imba-Context retries it without the owner's help. */
internal const val PARKED_UPLOAD_COOLDOWN_MS = 6L * 60 * 60 * 1000

internal sealed class DirectTranscriptionResult {
    data class Success(val text: String) : DirectTranscriptionResult()
    data class TransientFailure(val error: Exception) : DirectTranscriptionResult()
    data class PermanentFailure(val status: Int, val reason: String?) : DirectTranscriptionResult()
    data object Unauthorized : DirectTranscriptionResult()
}

private fun formatDirectTimeLabel(seconds: Double): String {
    val ms = kotlin.math.round(seconds * 1000.0).toLong().coerceAtLeast(0L)
    val hours = ms / 3_600_000L
    val minutes = (ms / 60_000L) % 60L
    val secs = (ms / 1_000L) % 60L
    val millis = ms % 1_000L
    return String.format(Locale.ROOT, "%d:%02d:%02d.%03d", hours, minutes, secs, millis)
}

private fun formatDirectSpeaker(raw: Any?): String? = when (raw) {
    is Number -> raw.toInt().takeIf { it >= 0 }?.let { "S$it" }
    is String -> {
        val trimmed = raw.trim()
        when {
            trimmed.isEmpty() -> null
            trimmed.matches(Regex("speaker_\\d+", RegexOption.IGNORE_CASE)) -> "S" + trimmed.substringAfter('_')
            trimmed.matches(Regex("\\d+")) -> "S$trimmed"
            trimmed.matches(Regex("S\\d+", RegexOption.IGNORE_CASE)) -> "S" + trimmed.drop(1)
            else -> trimmed
        }
    }
    else -> null
}

/**
 * Formats a Worker `POST /account/v1/transcribe/direct` JSON payload into canonical timestamped speaker lines
 * matching server/Mac parity (`[H:MM:SS.mmm–H:MM:SS.mmm · S0] text`), deduplicating repeated segments.
 */
internal fun formatDirectTranscript(json: JSONObject): String? {
    val segments = json.optJSONArray("segments")
    if (segments != null && segments.length() > 0) {
        val lines = mutableListOf<String>()
        val seenTimed = HashSet<String>()
        for (idx in 0 until segments.length()) {
            val seg = segments.optJSONObject(idx) ?: continue
            val text = seg.optString("text").trim()
            if (text.isEmpty()) continue
            val speakerLabel = formatDirectSpeaker(seg.opt("speaker"))
                ?: formatDirectSpeaker(seg.opt("speaker_id"))
            val start = (seg.opt("start") as? Number)?.toDouble()?.takeIf { it.isFinite() && it >= 0.0 }
            val rawEnd = (seg.opt("end") as? Number)?.toDouble()?.takeIf { it.isFinite() && it >= 0.0 }
            val end = rawEnd?.let { if (start != null) maxOf(start, it) else it }
            val range = listOfNotNull(start?.let(::formatDirectTimeLabel), end?.let(::formatDirectTimeLabel))
                .joinToString("\u2013")
            val label = listOfNotNull(range.takeIf { it.isNotEmpty() }, speakerLabel)
                .joinToString(" \u00b7 ")
            val line = if (label.isNotEmpty()) "[$label] $text" else text
            if (range.isNotEmpty()) {
                if (!seenTimed.add(line)) continue
            } else if (lines.lastOrNull() == line) {
                continue
            }
            lines.add(line)
        }
        if (lines.isNotEmpty()) return lines.joinToString("\n")
    }
    return json.optString("text").trim().takeIf { it.isNotEmpty() }
}

/** A 4xx that will not change on a retry, so the item that caused it is marked instead of retried forever. */
internal fun permanentAccountFailure(status: Int) = status in 400..499 && status !in listOf(401, 408, 425, 429)

internal fun isDiscardableRecording(recording: JSONObject) = recording.optString("status") in setOf("review", "failed")

private val versionFormat = Regex("[0-9a-f]{32}")
// Recordings carry metadata only; servers that predate lazy transcripts ignore the parameter and send them inline.
internal fun snapshotPath(version: String?) = if (version != null && version.matches(versionFormat))
    "/meetings?transcripts=lazy&since=$version" else "/meetings?transcripts=lazy"

internal fun sendAccountRecording(id: String, state: JSONObject, file: File,
                                 request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
                                 checkpoint: () -> Unit) {
    val path = meetingPath(state.getString("meeting")) + "/recordings/" + UUID.fromString(id)
    val size = file.length()
    if (size !in 1..256L*1024*1024) throw AccountHttpError(413, null)
    val hash = state.optNullableString("sha256") ?: file.inputStream().buffered().use { stream ->
        val digest = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64*1024)
        while (true) {
            val n = stream.read(buf)
            if (n < 0) break
            digest.update(buf, 0, n)
        }
        digest.digest().hex()
    }.also { state.put("sha256", it); checkpoint() }
    val provider = state.getString("provider")
    val manifest = JSONObject().put("size", size).put("sha256", hash).put("mimeType", "audio/mp4")
        .put("consent", true).put("provider", provider)
    if (state.optBoolean("transcribeStored")) manifest.put("transcribeStored", true)
    if (provider == "speechmatics") manifest.put("region", "eu1")
    val remote = try {
        request(path, "PUT", manifest, null)
    } catch (e: Exception) {
        logSyncWarn("sendAccountRecording id=${id.take(8)} step=manifest provider=$provider failed=${e::class.java.simpleName}")
        throw e
    }
    if (remote.getString("status") != "uploading") return
    val partSize = remote.getInt("partSize")
    require(partSize in 1..8*1024*1024)
    val partCount = ((size + partSize - 1) / partSize).toInt()
    fun transfer(from: Int, until: Int, sent: (Int) -> Unit) {
        RandomAccessFile(file, "r").use { input ->
            for (index in from until until) {
                input.seek(index.toLong() * partSize)
                val bytes = ByteArray(minOf(size - input.filePointer, partSize.toLong()).toInt())
                input.readFully(bytes)
                try {
                    request("$path/parts/$index", "PUT", null, bytes)
                } catch (e: Exception) {
                    logSyncWarn("sendAccountRecording id=${id.take(8)} step=part#$index/$partCount failed=${e::class.java.simpleName}")
                    throw e
                }
                sent(index + 1)
            }
        }
    }
    fun complete() {
        try {
            request("$path/complete", "POST", JSONObject(), null)
        } catch (e: Exception) {
            logSyncWarn("sendAccountRecording id=${id.take(8)} step=complete failed=${e::class.java.simpleName}")
            throw e
        }
    }
    val resumeFrom = state.getInt("nextPart").coerceIn(0, partCount)
    transfer(resumeFrom, partCount) { state.put("nextPart", it); checkpoint() }
    try { complete() } catch (e: AccountHttpError) {
        if (e.status != 409 || e.reason != "missing_parts") throw e
        // The server reports only that parts are missing, and marks them unstored, so re-send once:
        // - resumed upload: it may have expired while the phone was offline, and the parts at or above resumeFrom
        //   were just sent to the recreated upload, so only the earlier parts are replayed;
        // - fresh upload (or nothing earlier to replay): storage lost a part just sent, so every part is re-sent.
        // nextPart stays at partCount: an interrupted replay restarts from part 0 in the next cycle.
        transfer(0, if (resumeFrom == 0) partCount else resumeFrom) {}
        complete()
    }
}

/**
 * Everything else synced (the pull above ran), but at least one meeting's new time could not be
 * checked against the connected calendars, so it waits on this phone. It is not a failure to reach
 * the service: the agenda says so instead of blaming the connection or Imba-Context.
 */
internal class ScheduleCheckUnavailable : java.io.IOException("No se pudo verificar la disponibilidad. El horario queda pendiente.")

private fun logSyncInfo(msg: String) {
    runCatching { android.util.Log.i("HallESync", msg) }
}

private fun logSyncWarn(msg: String) {
    runCatching { android.util.Log.w("HallESync", msg) }
}
