package app.halle.companion

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.SystemClock
import androidx.core.content.FileProvider
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

enum class MobileMeetingStatus { DRAFT, STARTING, RECORDING, PAUSED, RECORDED, INTERRUPTED, FAILED }

data class MobileMeeting(
    val id: String,
    val title: String,
    val projectName: String?,
    val createdAtMs: Long,
    val scheduledStartAtMs: Long?,
    val scheduledEndAtMs: Long?,
    val sourceEventKey: String?,
    val sharedSessionId: String?,
    val status: MobileMeetingStatus,
    val audioFileName: String?,
    val recordingStartedAtMs: Long?,
    val recordingStartedElapsedMs: Long?,
    val durationMs: Long,
    val error: String?,
    /** Órbita trash: hidden from lists and reminders, files kept, restorable. */
    val trashedAtMs: Long? = null,
    val adHoc: Boolean = false,
    /**
     * Legacy: a short instant recording used to wait for "¿Guardar esta grabación breve?" before it could sync.
     * One tap now keeps every clip, so nothing sets this any more and a stored `true` is read as kept. The field
     * and the guards that read it stay: they still describe audio that must not leave the phone.
     */
    val shortDecisionPending: Boolean = false,
    val transcriptionConsent: String? = null,
    val hallEAccountScope: String? = null,
    val pausedDurationMs: Long = 0L,
    val pausedAtElapsedMs: Long? = null,
    /** Timestamp when the local `.m4a` audio was automatically removed after confirmed transcript persistence. */
    val audioAutoDeletedAtMs: Long? = null,
)

/** Legacy capture-time transcription opt-ins also identify their original owner. Other legacy files stay local. */
internal fun recordingOwner(recording: MobileMeeting): String? =
    recording.hallEAccountScope ?: recording.transcriptionConsent?.substringBefore('/')

/** Local-only meeting metadata and app-private recording files. */
class MobileMeetingStore(private val context: Context, private val accountScope: String? = null,
    internal val personalOwnerScope: String? = if (accountScope == null) AccountSessions(context).stored()?.scope else null) {
    init { require(accountScope == null || accountScope.matches(Regex("[0-9a-f]{64}"))) }
    private val preferencesName = accountScope?.let { "account-meetings-$it" } ?: PREFERENCES
    private var writableMetadata = true
    // Shared phone media predates Imba-Context accounts. Preserve other owners' entries when updating the same document.
    private var otherOwners: List<StoredMeeting> = emptyList()
    var loadError: String? = null
        private set
    fun list(includeTrashed: Boolean = false): List<MobileMeeting> = synchronized(lock) {
        readAll().map { it.meeting }.filter { includeTrashed || it.trashedAtMs == null }
    }

    /**
     * True when this phone has recorded before, recordings in the bin included. Only a library that holds
     * no recording but [except], the capture about to start, can belong to a phone running Imba-Context for the
     * first time, which is the one case a transcription default may be adopted for without asking.
     */
    fun recordedBefore(except: String? = null): Boolean = synchronized(lock) {
        val mine = readAll()
        // Reads past the owner partition on purpose: a recording made before signing in, or by another
        // Imba-Context account on this phone, is still this phone having been used. A meeting only scheduled is not.
        (mine + otherOwners).map { it.meeting }
            .any { it.id != except && (it.audioFileName != null || it.status != MobileMeetingStatus.DRAFT) }
    }

    /** Hides a meeting and keeps its files. A recording in progress must be stopped first. */
    fun trash(id: String): Boolean = synchronized(lock) {
        val values = readAll().toMutableList()
        val index = values.indexOfFirst { it.meeting.id == id }
        if (index < 0) return@synchronized false
        val stored = values[index]
        if (isRecordingInProgress(stored.meeting.status)) return@synchronized false
        if (stored.meeting.trashedAtMs != null) return@synchronized true
        values[index] = stored.copy(meeting = stored.meeting.copy(trashedAtMs = System.currentTimeMillis()))
        writeAll(values)
    }

    fun restore(id: String): Boolean = synchronized(lock) {
        val values = readAll().toMutableList()
        val index = values.indexOfFirst { it.meeting.id == id }
        if (index < 0) return@synchronized false
        if (values[index].meeting.trashedAtMs == null) return@synchronized true
        values[index] = values[index].copy(meeting = values[index].meeting.copy(trashedAtMs = null))
        writeAll(values)
    }

    fun updateTitle(id: String, title: String): Boolean {
        val cleanTitle = title.trim().take(MAX_TITLE_LENGTH)
        if (cleanTitle.isEmpty()) return false
        return update(id) { it.copy(meeting = it.meeting.copy(title = cleanTitle)) }
    }

    /**
     * Keeps a clip that an older build stopped and asked about. New recordings are never left waiting for an
     * answer, so this only ever finishes a question already on screen when this build arrived.
     */
    fun keepShortRecording(id: String): Boolean = update(id) { stored ->
        if (!stored.meeting.shortDecisionPending || isRecordingInProgress(stored.meeting.status)) stored
        else stored.copy(meeting = stored.meeting.copy(shortDecisionPending = false))
    }

    fun bindPersonalTranscription(id: String, consent: String?) {
        if (accountScope != null) return
        update(id) { stored ->
            if (stored.meeting.status != MobileMeetingStatus.DRAFT) stored
            else stored.copy(meeting = stored.meeting.copy(transcriptionConsent = consent))
        }
    }

    /** Claims one explicitly selected, completed pre-login capture. Never reads another Imba-Context owner's library. */
    internal fun importUnownedRecording(
        id: String,
        destination: AccountSession,
        activeSession: () -> AccountSession? = { AccountSessions(context).current() },
    ): Boolean = synchronized(lock) {
        require(personalOwnerScope == null && accountScope == null)
        if (activeSession() != destination || completedAudio(id) == null) return@synchronized false
        updateLocked(id) { record ->
            if (record.meeting.trashedAtMs != null || recordingOwner(record.meeting) != null) record
            else record.copy(meeting = record.meeting.copy(hallEAccountScope = destination.scope,
                transcriptionConsent = null, shortDecisionPending = false))
        }
    }

    fun createDraft(
        title: String,
        projectName: String? = null,
        sourceEventKey: String? = null,
        scheduledStartAtMs: Long? = null,
        scheduledEndAtMs: Long? = null,
        sharedSessionId: String? = null,
        adHoc: Boolean = false,
    ): MobileMeeting {
        require(!adHoc || (accountScope == null && sourceEventKey == null && sharedSessionId == null))
        val cleanTitle = title.trim().take(if (accountScope == null) MAX_TITLE_LENGTH else 512)
        require(cleanTitle.isNotEmpty()) { "A meeting title is required." }
        require(scheduledStartAtMs == null || scheduledEndAtMs == null || scheduledEndAtMs >= scheduledStartAtMs) {
            "The meeting end must be after its start."
        }
        val meeting = MobileMeeting(
            id = UUID.randomUUID().toString(), title = cleanTitle,
            projectName = cleanProject(projectName), createdAtMs = System.currentTimeMillis(),
            scheduledStartAtMs = scheduledStartAtMs, scheduledEndAtMs = scheduledEndAtMs,
            sourceEventKey = sourceEventKey, sharedSessionId = sharedSessionId,
            status = MobileMeetingStatus.DRAFT,
            audioFileName = null, recordingStartedAtMs = null, recordingStartedElapsedMs = null,
            durationMs = 0, error = null, adHoc = adHoc, hallEAccountScope = personalOwnerScope,
        )
        synchronized(lock) {
            val values = readAll().toMutableList()
            values.add(0, StoredMeeting(meeting, null))
            check(writeAll(values)) { "Could not save the meeting on this device." }
        }
        return meeting
    }

    fun find(id: String): MobileMeeting? = synchronized(lock) { readAll().firstOrNull { it.meeting.id == id }?.meeting }

    /** Looks up a meeting ID across owner partitions for explicit claim/refusal classification. */
    internal fun findAcrossOwners(id: String): MobileMeeting? = synchronized(lock) {
        readAll().firstOrNull { it.meeting.id == id }?.meeting
            ?: otherOwners.firstOrNull { it.meeting.id == id }?.meeting
    }

    fun draftForSharedSession(sharedSessionId: String): MobileMeeting? = synchronized(lock) {
        readAll().firstOrNull {
            it.meeting.sharedSessionId == sharedSessionId && it.meeting.status == MobileMeetingStatus.DRAFT
        }?.meeting
    }

    /** Applies decrypted coordinator project values without touching meeting or recording state. */
    fun reconcileSharedProjects(projectsBySessionId: Map<String, String?>): Boolean = synchronized(lock) {
        if (projectsBySessionId.isEmpty()) return@synchronized true
        val values = readAll().toMutableList()
        var changed = false
        for (index in values.indices) {
            val stored = values[index]
            val sessionId = stored.meeting.sharedSessionId ?: continue
            if (!projectsBySessionId.containsKey(sessionId)) continue
            val projectName = cleanProject(projectsBySessionId[sessionId])
            if (stored.meeting.projectName != projectName) {
                values[index] = stored.copy(meeting = stored.meeting.copy(projectName = projectName))
                changed = true
            }
        }
        !changed || writeAll(values)
    }

    fun updateProject(id: String, projectName: String?): Boolean = update(id) { stored ->
        stored.copy(meeting = stored.meeting.copy(projectName = cleanProject(projectName)))
    }

    /** Binds one immutable coordinator session ID to a local meeting before publishing it. */
    fun setSharedSessionId(id: String, sharedSessionId: String): Boolean = synchronized(lock) {
        val values = readAll().toMutableList()
        val index = values.indexOfFirst { it.meeting.id == id }
        if (index < 0) return@synchronized false
        val current = values[index]
        val existing = current.meeting.sharedSessionId
        if (existing != null) return@synchronized existing == sharedSessionId
        values[index] = current.copy(meeting = current.meeting.copy(sharedSessionId = sharedSessionId))
        writeAll(values)
    }

    fun activeRecording(): MobileMeeting? = synchronized(lock) {
        readAll().firstOrNull { isRecordingInProgress(it.meeting.status) }?.meeting
    }

    /** Marks stale recording metadata after a process restart, keeping its partial file for recovery. */
    fun recoverInterrupted(): Int = synchronized(lock) {
        var changed = 0
        val values = readAll().map { stored ->
            recoverRecording(stored.meeting, stored.ownerToken, processToken, recordingDirectory())?.let { recovered ->
                changed++
                stored.copy(meeting = recovered, ownerToken = null)
            } ?: stored
        }
        if (changed > 0) writeAll(values)
        changed
    }

    fun recordingElapsedMs(id: String): Long? = synchronized(lock) {
        val meeting = readAll().firstOrNull { it.meeting.id == id }?.meeting ?: return@synchronized null
        if (meeting.status == MobileMeetingStatus.PAUSED) return@synchronized meeting.durationMs.coerceAtLeast(0)
        val began = meeting.recordingStartedElapsedMs ?: return@synchronized null
        if (meeting.status != MobileMeetingStatus.RECORDING) return@synchronized null
        (SystemClock.elapsedRealtime() - began - meeting.pausedDurationMs).coerceAtLeast(0)
    }

    /** Completed recordings only; callers should invoke this after a user playback action. */
    fun playbackUri(id: String): Uri? = mediaUri(id)

    /** Completed recordings only; callers should invoke this after a user playback action. */
    fun playIntent(id: String): Intent? = playbackUri(id)?.let { uri ->
        Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, AUDIO_MIME)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            clipData = android.content.ClipData.newUri(context.contentResolver, find(id)?.title, uri)
        }
    }

    /** Completed recordings only; callers should invoke this after a user share action. */
    fun shareIntent(id: String): Intent? = playbackUri(id)?.let { uri ->
        Intent(Intent.ACTION_SEND).apply {
            type = AUDIO_MIME
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            clipData = android.content.ClipData.newUri(context.contentResolver, find(id)?.title, uri)
        }
    }

    /** Shares an interrupted recorder's raw partial file without claiming it is playable audio. */
    fun sharePartialFileIntent(id: String): Intent? {
        val meeting = find(id) ?: return null
        if (meeting.status != MobileMeetingStatus.INTERRUPTED || meeting.audioFileName != "$id.m4a.partial") return null
        val file = File(recordingDirectory(), "$id.m4a.partial")
        if (!file.isFile || file.length() <= 0L) return null
        val uri = runCatching {
            FileProvider.getUriForFile(context, "${context.packageName}.recordings", file)
        }.getOrNull() ?: return null
        return Intent(Intent.ACTION_SEND).apply {
            type = "application/octet-stream"
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            clipData = android.content.ClipData.newUri(context.contentResolver, "${meeting.title} · partial recording file", uri)
        }
    }

    internal fun claimRecording(id: String): File? {
        // Holds off a QR workspace replacement while this recording is being claimed.
        val sessionClient = SharedSessionClient(context)
        if (!sessionClient.beginWorkspaceOperation()) return null
        try {
            return synchronized(lock) {
                val values = readAll().toMutableList()
                val index = values.indexOfFirst { it.meeting.id == id }
                if (index < 0) return@synchronized null
                val current = values[index]
                if (current.meeting.status != MobileMeetingStatus.DRAFT || current.meeting.trashedAtMs != null) return@synchronized null
                if (values.any { isRecordingInProgress(it.meeting.status) }) return@synchronized null
                val directory = recordingDirectory()
                if (!directory.exists() && !directory.mkdirs()) return@synchronized null
                val partialName = "$id.m4a.partial"
                val partial = File(directory, partialName)
                if (partial.exists() && !partial.delete()) return@synchronized null
                values[index] = current.copy(meeting = current.meeting.copy(
                    status = MobileMeetingStatus.STARTING,
                    audioFileName = partialName,
                    recordingStartedAtMs = System.currentTimeMillis(),
                    recordingStartedElapsedMs = SystemClock.elapsedRealtime(),
                    durationMs = 0,
                    error = null,
                    pausedDurationMs = 0L,
                    pausedAtElapsedMs = null,
                ), ownerToken = processToken)
                if (!writeAll(values)) {
                    partial.delete()
                    return@synchronized null
                }
                partial
            }
        } finally {
            sessionClient.finishWorkspaceOperation()
        }
    }

    /** Records when the microphone actually started, so the displayed timer matches the captured audio. */
    internal fun markRecordingStarted(
        id: String,
        captureStartedAtMs: Long = System.currentTimeMillis(),
        captureStartedElapsedMs: Long = SystemClock.elapsedRealtime(),
    ): Boolean = update(id) { stored ->
        if (stored.meeting.status != MobileMeetingStatus.STARTING || stored.ownerToken != processToken) stored
        else stored.copy(meeting = stored.meeting.copy(
            status = MobileMeetingStatus.RECORDING,
            recordingStartedAtMs = captureStartedAtMs,
            recordingStartedElapsedMs = captureStartedElapsedMs,
            pausedDurationMs = 0L,
            pausedAtElapsedMs = null,
        ))
    }

    /** Marks the active capture paused during a microphone conflict (e.g. WhatsApp voice note). */
    internal fun markRecordingPaused(
        id: String,
        pausedAtElapsedMs: Long,
        activeDurationMs: Long,
        pausedDurationMs: Long,
    ): Boolean = update(id) { stored ->
        if (stored.meeting.status != MobileMeetingStatus.RECORDING || stored.ownerToken != processToken) stored
        else stored.copy(meeting = stored.meeting.copy(
            status = MobileMeetingStatus.PAUSED,
            durationMs = activeDurationMs.coerceAtLeast(0),
            pausedDurationMs = pausedDurationMs.coerceAtLeast(0),
            pausedAtElapsedMs = pausedAtElapsedMs,
        ))
    }

    /** Resumes a paused capture once the microphone is free again, excluding the paused span from elapsed time. */
    internal fun markRecordingResumed(
        id: String,
        pausedDurationMs: Long,
    ): Boolean = update(id) { stored ->
        if (stored.meeting.status != MobileMeetingStatus.PAUSED || stored.ownerToken != processToken) stored
        else stored.copy(meeting = stored.meeting.copy(
            status = MobileMeetingStatus.RECORDING,
            pausedDurationMs = pausedDurationMs.coerceAtLeast(0),
            pausedAtElapsedMs = null,
        ))
    }

    internal fun completeRecording(id: String, partial: File, durationMs: Long): Boolean = synchronized(lock) {
        val finalName = "$id.m4a"
        val finalFile = File(recordingDirectory(), finalName)
        if (!partial.isFile || partial.length() <= 0L || !partial.renameTo(finalFile)) return@synchronized false
        val updated = updateLocked(id) { stored ->
            if (!isRecordingInProgress(stored.meeting.status)
                || stored.ownerToken != processToken) stored
            else stored.copy(meeting = stored.meeting.copy(
                status = MobileMeetingStatus.RECORDED,
                // One tap: every clip is kept, however short. "Eliminar" is how one is discarded.
                shortDecisionPending = false,
                scheduledEndAtMs = stored.meeting.captureEnd(durationMs),
                audioFileName = finalName,
                durationMs = durationMs.coerceAtLeast(0),
                recordingStartedElapsedMs = null,
                pausedAtElapsedMs = null,
                error = null,
            ), ownerToken = null)
        }
        if (!updated) finalFile.renameTo(partial)
        updated
    }

    internal fun interruptRecording(id: String, error: String, durationMs: Long = 0): Boolean = update(id) { stored ->
        if (!isRecordingInProgress(stored.meeting.status)
            || stored.ownerToken != processToken) stored
        else stored.copy(meeting = stored.meeting.copy(
            status = MobileMeetingStatus.INTERRUPTED,
            shortDecisionPending = false,
            scheduledEndAtMs = stored.meeting.captureEnd(durationMs),
            durationMs = durationMs.coerceAtLeast(0),
            pausedAtElapsedMs = null,
            error = error.take(MAX_ERROR_LENGTH),
        ), ownerToken = null)
    }

    internal fun finalizeInterruptedRecording(id: String, partial: File, error: String, durationMs: Long): Boolean = synchronized(lock) {
        val finalName = "$id.m4a"
        val finalFile = File(recordingDirectory(), finalName)
        if (!partial.isFile || partial.length() <= 0L || !partial.renameTo(finalFile)) return@synchronized false
        val updated = updateLocked(id) { stored ->
            if (!isRecordingInProgress(stored.meeting.status)
                || stored.ownerToken != processToken) stored
            else stored.copy(meeting = stored.meeting.copy(
                status = MobileMeetingStatus.INTERRUPTED,
                audioFileName = finalName,
                durationMs = durationMs.coerceAtLeast(0),
                pausedAtElapsedMs = null,
                error = error.take(MAX_ERROR_LENGTH),
            ), ownerToken = null)
        }
        if (!updated) finalFile.renameTo(partial)
        updated
    }

    internal fun failRecording(id: String, error: String): Boolean = update(id) { stored ->
        if (!isRecordingInProgress(stored.meeting.status)
            || stored.ownerToken != processToken) stored
        else stored.copy(meeting = stored.meeting.copy(
            status = MobileMeetingStatus.FAILED,
            pausedAtElapsedMs = null,
            error = error.take(MAX_ERROR_LENGTH),
        ), ownerToken = null)
    }

    internal fun returnUnstartedRecordingToDraft(id: String, output: File, error: String): Boolean = synchronized(lock) {
        val updated = updateLocked(id) { stored ->
            if (!isRecordingInProgress(stored.meeting.status)
                || stored.ownerToken != processToken) stored
            else stored.copy(meeting = stored.meeting.copy(
                status = MobileMeetingStatus.DRAFT,
                audioFileName = null,
                recordingStartedAtMs = null,
                recordingStartedElapsedMs = null,
                pausedDurationMs = 0L,
                pausedAtElapsedMs = null,
                error = error.take(MAX_ERROR_LENGTH),
            ), ownerToken = null)
        }
        if (updated) output.delete()
        updated
    }

    private fun mediaUri(id: String): Uri? {
        val meeting = find(id) ?: return null
        if (meeting.status != MobileMeetingStatus.RECORDED && meeting.status != MobileMeetingStatus.INTERRUPTED) return null
        val name = meeting.audioFileName ?: return null
        if (name != "$id.m4a") return null
        val file = File(recordingDirectory(), name)
        if (!file.isFile) return null
        val uri = runCatching { FileProvider.getUriForFile(context, "${context.packageName}.recordings", file) }.getOrNull() ?: return null
        return uri
    }

    /** Keep a single recoverable staging sample per account meeting and use the normal upload outbox. */
    internal fun installStagingTone(event: String, bytes: ByteArray): String = synchronized(lock) {
        check(BuildConfig.STAGING && accountScope != null)
        val id = UUID.nameUUIDFromBytes(("staging-test-tone:" + UUID.fromString(event)).toByteArray()).toString()
        val values = readAll().toMutableList()
        val directory = recordingDirectory()
        check(directory.isDirectory || directory.mkdirs())
        val name = "$id.m4a"
        val output = android.util.AtomicFile(File(directory, name))
        val written = output.startWrite()
        try {
            written.write(bytes)
            output.finishWrite(written)
        } catch (error: java.io.IOException) {
            output.failWrite(written)
            throw error
        }
        if (values.none { it.meeting.id == id }) {
            val meeting = MobileMeeting(
                id = id, title = "440 Hz test tone", projectName = null, createdAtMs = System.currentTimeMillis(),
                scheduledStartAtMs = null, scheduledEndAtMs = null, sourceEventKey = event, sharedSessionId = null,
                status = MobileMeetingStatus.RECORDED, audioFileName = name, recordingStartedAtMs = null,
                recordingStartedElapsedMs = null, durationMs = 200, error = null,
            )
            values.add(0, StoredMeeting(meeting, null))
            check(writeAll(values)) { "Could not save the staging sample." }
        }
        id
    }

    internal fun completedAudio(id: String): File? {
        val meeting = find(id) ?: return null
        if (meeting.status !in setOf(MobileMeetingStatus.RECORDED, MobileMeetingStatus.INTERRUPTED) ||
            meeting.audioFileName != "$id.m4a") return null
        return File(recordingDirectory(), "$id.m4a").takeIf { it.isFile && it.length() > 0 }
    }

    /**
     * Deletes ONLY the local finalized `.m4a` audio file once a transcript has been confirmed durably saved,
     * while preserving the meeting metadata, title, project, notes, screen clips, and transcript permanently.
     *
     * Safety invariant: refuses to delete audio for any in-progress, draft, failed, or raw `.m4a.partial` recording.
     */
    internal fun pruneTranscribedAudio(id: String, deletedAtMs: Long = System.currentTimeMillis()): Boolean = synchronized(lock) {
        if (runCatching { UUID.fromString(id).toString() }.getOrNull() != id) return@synchronized false
        val values = readAll().toMutableList()
        if (!writableMetadata || otherOwners.any { it.meeting.id == id }) return@synchronized false
        val index = values.indexOfFirst { it.meeting.id == id }
        if (index < 0) return@synchronized false
        val stored = values[index]
        val meeting = stored.meeting
        if (isRecordingInProgress(meeting.status)) return@synchronized false
        if (meeting.status !in setOf(MobileMeetingStatus.RECORDED, MobileMeetingStatus.INTERRUPTED)) return@synchronized false
        val dir = recordingDirectory()
        val finalFile = File(dir, "$id.m4a")
        if (meeting.audioAutoDeletedAtMs != null && meeting.audioFileName == null) {
            if (finalFile.exists() && !finalFile.delete()) return@synchronized false
            return@synchronized true
        }
        if (meeting.audioFileName != "$id.m4a") return@synchronized false
        if (finalFile.exists() && !finalFile.delete()) return@synchronized false
        values[index] = stored.copy(meeting = meeting.copy(
            audioFileName = null,
            audioAutoDeletedAtMs = deletedAtMs,
        ))
        writeAll(values)
    }

    /** Removes the metadata and audio files. Refuses a recording in progress: the recorder must be stopped first. */
    internal fun deleteRecording(id: String): Boolean = synchronized(lock) {
        if (runCatching { UUID.fromString(id).toString() }.getOrNull() != id) return@synchronized false
        val values = readAll().toMutableList()
        if (!writableMetadata || otherOwners.any { it.meeting.id == id } ||
            values.any { it.meeting.id == id && !canDeleteRecording(it.meeting.status) }) return@synchronized false
        if (accountScope == null && !MeetingScreenClips.delete(context, id)) return@synchronized false
        // Keep the meeting-to-account link until all bytes are gone. A failed unlink or an
        // interruption between files can then be retried by the same scoped deletion.
        val dir = recordingDirectory()
        for (name in listOf("$id.m4a", "$id.m4a.partial")) {
            val file = File(dir, name)
            if (file.exists() && !file.delete()) return@synchronized false
        }
        val removed = values.removeAll { it.meeting.id == id }
        !removed || writeAll(values)
    }

    private fun recordingDirectory() = accountScope?.let { File(context.noBackupFilesDir, "account-audio/$it") }
        ?: File(context.filesDir, RECORDINGS_DIRECTORY)

    private fun update(id: String, transform: (StoredMeeting) -> StoredMeeting): Boolean = synchronized(lock) {
        updateLocked(id, transform)
    }

    private fun updateLocked(id: String, transform: (StoredMeeting) -> StoredMeeting): Boolean {
        val values = readAll().toMutableList()
        val index = values.indexOfFirst { it.meeting.id == id }
        if (index < 0) return false
        val updated = transform(values[index])
        if (updated == values[index]) return false
        values[index] = updated
        return writeAll(values)
    }

    private fun readAll(): List<StoredMeeting> {
        writableMetadata = true
        otherOwners = emptyList()
        loadError = null
        val raw = context.getSharedPreferences(preferencesName, Context.MODE_PRIVATE).getString(KEY_MEETINGS, null) ?: return emptyList()
        return runCatching {
            val array = JSONArray(raw)
            val records = buildList {
                for (index in 0 until array.length()) {
                    val json = array.optJSONObject(index)
                    if (json == null) { markMetadataUnreadable(); continue }
                    val status = runCatching { MobileMeetingStatus.valueOf(json.getString("status")) }.getOrNull()
                    val id = json.optString("id").takeIf { value ->
                        runCatching { UUID.fromString(value).toString() == value.lowercase() }.getOrDefault(false)
                    }
                    if (status == null || id == null) { markMetadataUnreadable(); continue }
                    add(StoredMeeting(MobileMeeting(
                        id = id, title = json.optString("title"), projectName = json.optNullableString("projectName"),
                        createdAtMs = json.optLong("createdAtMs"), scheduledStartAtMs = json.optNullableLong("scheduledStartAtMs"),
                        scheduledEndAtMs = json.optNullableLong("scheduledEndAtMs"), sourceEventKey = json.optNullableString("sourceEventKey"),
                        sharedSessionId = json.optNullableString("sharedSessionId"),
                        status = status, audioFileName = json.optNullableString("audioFileName"),
                        recordingStartedAtMs = json.optNullableLong("recordingStartedAtMs"),
                        recordingStartedElapsedMs = json.optNullableLong("recordingStartedElapsedMs"),
                        durationMs = json.optLong("durationMs").coerceAtLeast(0), error = json.optNullableString("error"),
                        trashedAtMs = json.optNullableLong("trashedAtMs"),
                        // A clip an older build stopped and asked about stays unanswered until the owner says:
                        // reading it as kept would sync a recording they may have meant to discard.
                        adHoc = json.optBoolean("adHoc"), shortDecisionPending = json.optBoolean("shortDecisionPending"),
                        transcriptionConsent = json.optNullableString("transcriptionConsent"),
                        hallEAccountScope = json.optNullableString("hallEAccountScope"),
                        pausedDurationMs = json.optLong("pausedDurationMs").coerceAtLeast(0L),
                        pausedAtElapsedMs = json.optNullableLong("pausedAtElapsedMs"),
                        audioAutoDeletedAtMs = json.optNullableLong("audioAutoDeletedAtMs"),
                    ), json.optNullableString("ownerToken"), preservedMeetingFields(json)))
                }
            }
            if (accountScope != null) records else {
                val (mine, others) = records.partition { recordingOwner(it.meeting) == personalOwnerScope }
                otherOwners = others
                mine
            }
        }.getOrElse { markMetadataUnreadable(); emptyList() }
    }

    private fun markMetadataUnreadable() {
        writableMetadata = false
        loadError = "Some saved meeting metadata could not be read. It has been preserved; new changes are paused to protect your recordings."
    }

    private fun writeAll(values: List<StoredMeeting>): Boolean {
        if (!writableMetadata) return false
        val array = JSONArray()
        (values + otherOwners).forEach { stored ->
            val m = stored.meeting
            array.put(JSONObject(stored.preserved.toString()).apply {
                put("id", m.id); put("title", m.title); putNullable("projectName", m.projectName)
                put("createdAtMs", m.createdAtMs); putNullable("scheduledStartAtMs", m.scheduledStartAtMs)
                putNullable("scheduledEndAtMs", m.scheduledEndAtMs); putNullable("sourceEventKey", m.sourceEventKey)
                putNullable("sharedSessionId", m.sharedSessionId)
                put("status", m.status.name); putNullable("audioFileName", m.audioFileName)
                putNullable("recordingStartedAtMs", m.recordingStartedAtMs)
                putNullable("recordingStartedElapsedMs", m.recordingStartedElapsedMs)
                put("durationMs", m.durationMs); putNullable("error", m.error)
                putNullable("trashedAtMs", m.trashedAtMs)
                put("adHoc", m.adHoc); put("shortDecisionPending", m.shortDecisionPending)
                putNullable("transcriptionConsent", m.transcriptionConsent)
                putNullable("hallEAccountScope", m.hallEAccountScope)
                put("pausedDurationMs", m.pausedDurationMs)
                putNullable("pausedAtElapsedMs", m.pausedAtElapsedMs)
                putNullable("audioAutoDeletedAtMs", m.audioAutoDeletedAtMs)
                putNullable("ownerToken", stored.ownerToken)
            })
        }
        return context.getSharedPreferences(preferencesName, Context.MODE_PRIVATE).edit()
            .putString(KEY_MEETINGS, array.toString()).commit()
    }

    // Fields written by other builds (for example Órbita's phone-to-Mac transfer state) are kept verbatim,
    // so installing this build over one of them never drops data it does not understand.
    private data class StoredMeeting(val meeting: MobileMeeting, val ownerToken: String?, val preserved: JSONObject = JSONObject())


    private fun JSONObject.optNullableString(key: String): String? = if (isNull(key) || !has(key)) null else optString(key).takeIf(String::isNotBlank)
    private fun JSONObject.optNullableLong(key: String): Long? = if (isNull(key) || !has(key)) null else optLong(key)
    private fun JSONObject.putNullable(key: String, value: Any?) { put(key, value ?: JSONObject.NULL) }
    private fun cleanProject(value: String?): String? = value?.trim()?.take(MAX_PROJECT_LENGTH)?.takeIf(String::isNotEmpty)

    companion object {
        const val RECORDINGS_DIRECTORY = "recordings"
        const val AUDIO_MIME = "audio/mp4"
        private const val PREFERENCES = "mobile-meetings"
        private const val KEY_MEETINGS = "meetings"
        private const val MAX_TITLE_LENGTH = 160
        private const val MAX_PROJECT_LENGTH = 80
        private const val MAX_ERROR_LENGTH = 240
        private val lock = Any()
        internal val processToken: String = UUID.randomUUID().toString()

        /**
         * After account deletion: moves the scope's recordings into this phone's personal library (see
         * [moveScopedRecordings]) and removes the scoped store once it is empty.
         */
        internal fun moveAccountRecordings(context: Context, scope: String): RecordingMoveOutcome {
            require(scope.matches(Regex("[0-9a-f]{64}")))
            // A recorder from a process that died is no longer active; one in this process is deferred.
            MobileMeetingStore(context, scope).recoverInterrupted()
            fun metadata(name: String) = object : RecordingMetadata {
                private val prefs = context.getSharedPreferences(name, Context.MODE_PRIVATE)
                override fun read(): String? = prefs.getString(KEY_MEETINGS, null)
                override fun write(value: String?): Boolean =
                    (if (value == null) prefs.edit().remove(KEY_MEETINGS) else prefs.edit().putString(KEY_MEETINGS, value)).commit()
            }
            val scopedName = "account-meetings-$scope"
            val outcome = moveScopedRecordings(scope, metadata(scopedName), metadata(PREFERENCES),
                File(context.noBackupFilesDir, "account-audio/$scope"), File(context.filesDir, RECORDINGS_DIRECTORY),
                locked = { block -> synchronized(lock) { block() } })
            if (outcome.complete) synchronized(lock) { context.deleteSharedPreferences(scopedName) }
            val phone = MobileMeetingStore(context, personalOwnerScope = scope)
            phone.recoverInterrupted()
            return synchronized(lock) {
                val owned = phone.readAll()
                val deferred = owned.count { isRecordingInProgress(it.meeting.status) }
                val released = owned.map { stored -> if (isRecordingInProgress(stored.meeting.status)) stored
                    else stored.copy(meeting = stored.meeting.copy(hallEAccountScope = null, transcriptionConsent = null)) }
                val changed = owned.size - deferred
                val saved = phone.writableMetadata && (changed == 0 || phone.writeAll(released))
                RecordingMoveOutcome(outcome.moved + (if (saved) changed else 0), outcome.deferred + deferred,
                    outcome.complete && saved && deferred == 0)
            }
        }
    }
}


// A crash may happen after the AAC file has been finalized but before its metadata is committed.
internal fun recoverRecording(meeting: MobileMeeting, owner: String?, currentProcess: String, directory: File): MobileMeeting? {
    if (owner == currentProcess || !isRecordingInProgress(meeting.status)) return null
    val finalName = meeting.id + ".m4a"
    val finalized = File(directory, finalName).let { it.isFile && it.length() > 0 }
    return meeting.copy(status = MobileMeetingStatus.INTERRUPTED,
        audioFileName = if (finalized) finalName else meeting.audioFileName,
        error = "Recording was interrupted. The audio file may be incomplete.")
}


private fun MobileMeeting.captureEnd(durationMs: Long): Long? =
    if (adHoc) (recordingStartedAtMs ?: createdAtMs) + durationMs.coerceAtLeast(0) else scheduledEndAtMs

private val KNOWN_MEETING_FIELDS = setOf(
    "id", "title", "projectName", "createdAtMs", "scheduledStartAtMs", "scheduledEndAtMs", "sourceEventKey",
    "sharedSessionId", "status", "audioFileName", "recordingStartedAtMs", "recordingStartedElapsedMs", "durationMs",
    "error", "trashedAtMs", "ownerToken", "adHoc", "shortDecisionPending", "transcriptionConsent", "hallEAccountScope",
    "pausedDurationMs", "pausedAtElapsedMs", "audioAutoDeletedAtMs",
)

/** The stored fields this build does not interpret, kept verbatim so an upgrade never drops another build's data. */
internal fun preservedMeetingFields(json: JSONObject): JSONObject = JSONObject().also { kept ->
    json.keys().forEach { key -> if (key !in KNOWN_MEETING_FIELDS) kept.put(key, json.get(key)) }
}
