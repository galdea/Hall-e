package app.halle.companion

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.graphics.Color
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import androidx.core.content.ContextCompat
import androidx.core.app.NotificationCompat
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap

/** User-started, local-only microphone recording. This service never restores a recording on its own. */
class MeetingRecordingService : Service() {
    private var screen: MeetingScreenCapture? = null
    private var audioTitle = "Reunión"
    private var recorder: MediaRecorder? = null
    private var meetingId: String? = null
    private var accountScope: String? = null
    private var captureStore: MobileMeetingStore? = null
    private var partialFile: File? = null
    private var activeSegmentFile: File? = null
    private val completedSegments = mutableListOf<File>()
    private var pausedViaSegmentFallback = false
    private var startedElapsedMs: Long? = null
    private var micConflict: MicConflictController? = null
    private var ownAudioSessionId: Int? = null
    private var audioCallback: AudioManager.AudioRecordingCallback? = null
    private var audioDeviceCallback: AudioDeviceCallback? = null
    private var bluetoothRouter: RecordingBluetoothAudioRouter? = null
    private var pendingResumeRunnable: Runnable? = null
    private var leaseGuard: (() -> Boolean)? = null
    private var sharedLease: SharedRecordingLease? = null
    private var sharedLeaseClient: SharedSessionClient? = null
    private var sharedLeaseDeadline: LeaseDeadline? = null
    private var sharedLeaseRenewal: AutoCloseable? = null
    private var screenReminder: RecordingScreenReminder? = null
    private val handler = Handler(Looper.getMainLooper())
    private val quietReminder = QuietRecordingReminder()
    private val quietPoll = object : Runnable {
        override fun run() {
            val id = meetingId ?: return
            val media = recorder
            val usable = media != null && micConflict?.state == MicRecordingState.RECORDING
            val amplitude = if (usable) runCatching { media!!.maxAmplitude }.getOrNull() else null
            if (amplitude == null || amplitude > 120) dismissQuietAlert()
            if (quietReminder.sample(SystemClock.elapsedRealtime(), amplitude)) showQuietAlert(id)
            handler.postDelayed(this, 1_000L)
        }
    }
    private val sessions by lazy { AccountSessions(this) }
    private val ownerChanges = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == null || key == "active") handler.post {
            val owner = accountScope ?: captureStore?.personalOwnerScope
            if (meetingId != null && (owner == null || sessions.stored()?.scope != owner))
                finishRecording("La cuenta de Imba Context cambió. El audio quedó en la cuenta que inició la grabación.")
        }
    }

    override fun onCreate() { super.onCreate(); sessions.observeActive(ownerChanges) }

    private val leasePoll = object : Runnable {
        override fun run() {
            if (meetingId == null) return
            val guard = leaseGuard
            if (sharedLease?.cancellationRequested?.get() == true) {
                finishRecording("Shared recording was cancelled; recording stopped.")
            } else if (guard != null && !runCatching(guard).getOrDefault(false)) {
                finishRecording("Shared-session permission expired; recording stopped.")
            } else handler.postDelayed(this, LEASE_POLL_MS)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_SCREEN_START -> {
                val requested = intent.getStringExtra(EXTRA_MEETING_ID)
                @Suppress("DEPRECATION")
                val grant = intent.getParcelableExtra<Intent>(EXTRA_SCREEN_GRANT)
                if (meetingId == null) stopSelf(startId)
                else if (requested != null && requested == activePersonalMeetingId && grant != null) beginScreen(requested, grant)
            }
            ACTION_SCREEN_STOP -> {
                val target = intent.getStringExtra(EXTRA_MEETING_ID)
                val clip = intent.getStringExtra(EXTRA_SCREEN_CLIP)
                if (meetingId == null) stopSelf(startId)
                else if (target == meetingId && clip != null && clip == screen?.clipId) endScreen()
            }
            ACTION_KEEP_RECORDING -> {
                val requestedId = intent.getStringExtra(EXTRA_MEETING_ID)
                if (notificationStopTargetsActiveRecording(requestedId, meetingId)) {
                    micConflict?.onUserKeepRecording(SystemClock.elapsedRealtime())?.let(::applyMicConflictEffects)
                        ?: dismissConflictAlert()
                }
            }
            ACTION_QUIET_KEEP -> {
                val requestedId = intent.getStringExtra(EXTRA_MEETING_ID)
                if (notificationStopTargetsActiveRecording(requestedId, meetingId)) dismissQuietAlert()
            }
            ACTION_RESUME -> {
                val requestedId = intent.getStringExtra(EXTRA_MEETING_ID)
                if (notificationStopTargetsActiveRecording(requestedId, meetingId)) {
                    micConflict?.onUserResume(SystemClock.elapsedRealtime())?.let(::applyMicConflictEffects)
                }
            }
            ACTION_STOP -> {
                val requestedId = intent.getStringExtra(EXTRA_MEETING_ID)
                if (notificationStopTargetsActiveRecording(requestedId, meetingId)) {
                    val reason = intent.getStringExtra("stopReason")
                    dismissConflictAlert()
                    cancelScheduledResume()
                    finishRecording(when (reason) {
                        null, "user" -> null
                        "activity-backgrounded" -> "Imba Context left the foreground before recording startup was confirmed."
                        else -> "Android could not confirm recording startup."
                    })
                }
            }
            ACTION_START -> {
                val id = intent.getStringExtra(EXTRA_MEETING_ID)
                if (id == null || !startRecording(id, intent.getStringExtra(EXTRA_ACCOUNT_SCOPE),
                        intent.getStringExtra(EXTRA_CAPTURE_OWNER))) stopSelf(startId)
            }
        }
        return START_NOT_STICKY
    }

    private fun startRecording(id: String, scope: String?, expectedOwner: String?): Boolean {
        if (recorder != null || meetingId != null) {
            pendingLeaseGuards.remove(id)
            pendingSharedLeases.remove(id)?.takeIf { expectedOwner != null && sessions.stored()?.scope == expectedOwner }
                ?.let(::finalizeUnstartedLease)
            return true // Ignore double taps and competing starts without stopping the active session.
        }
        if (expectedOwner == null || sessions.stored()?.scope != expectedOwner ||
            (scope != null && (scope != expectedOwner || sessions.current()?.scope != scope))) {
            pendingLeaseGuards.remove(id)
            pendingSharedLeases.remove(id) // A stale workspace lease expires with its original owner.
            return false
        }
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            pendingLeaseGuards.remove(id)
            pendingSharedLeases.remove(id)?.let(::finalizeUnstartedLease)
            return false
        }
        val store = MobileMeetingStore(this, scope, personalOwnerScope = expectedOwner.takeIf { scope == null })
        store.recoverInterrupted()
        val suppliedGuard = pendingLeaseGuards.remove(id)
        val assignedLease = pendingSharedLeases.remove(id)
        if (suppliedGuard != null && !runCatching(suppliedGuard).getOrDefault(false)) {
            assignedLease?.let(::finalizeUnstartedLease)
            return false
        }
        if (assignedLease != null && SystemClock.elapsedRealtime() >= assignedLease.localDeadlineElapsedMs) {
            finalizeUnstartedLease(assignedLease)
            return false
        }
        val output = store.claimRecording(id) ?: run {
            pendingLeaseGuards.remove(id)
            assignedLease?.let(::finalizeUnstartedLease)
            return false
        }
        accountScope = scope
        captureStore = store
        meetingId = id
        partialFile = output
        // Set once the microphone has actually started; a capture that never started has no duration.
        startedElapsedMs = null
        sharedLease = assignedLease
        leaseGuard = suppliedGuard
        if (assignedLease != null) {
            sharedLeaseClient = SharedSessionClient(this)
            sharedLeaseDeadline = LeaseDeadline(assignedLease.localDeadlineElapsedMs)
            leaseGuard = { sharedLeaseDeadline?.isValid() == true }
        }

        try {
            createNotificationChannel()
            createConflictNotificationChannel()
            audioTitle = store.find(id)?.title ?: "Reunión"
            startForeground(NOTIFICATION_ID, notification(audioTitle),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)

            completedSegments.clear()
            pausedViaSegmentFallback = false
            activeSegmentFile = output
            activateBluetoothRouting()
            registerAudioDeviceMonitor()
            val media = prepareRecorder(output)
            recorder = media
            val sameOwner = sessions.stored()?.scope == expectedOwner
            val startProblem = when {
                !sameOwner -> "La cuenta cambió antes de iniciar la grabación."
                assignedLease?.cancellationRequested?.get() == true -> "La grabación compartida se canceló antes de comenzar."
                leaseGuard?.let { !runCatching(it).getOrDefault(false) } == true -> "El permiso para grabar esta reunión compartida venció."
                else -> null
            }
            if (startProblem != null) {
                unregisterAudioDeviceMonitor()
                deactivateBluetoothRouting()
                releaseRecorder()
                store.returnUnstartedRecordingToDraft(id, output, startProblem)
                stopForeground(STOP_FOREGROUND_REMOVE)
                meetingId = null
                captureStore = null
                partialFile = null
                activeSegmentFile = null
                if (sameOwner) assignedLease?.let(::finalizeUnstartedLease)
                sharedLease = null
                sharedLeaseClient = null
                sharedLeaseDeadline = null
                sharedLeaseRenewal = null
                leaseGuard = null
                stopSelf()
                return false
            }
            media.start()
            val captureStartedElapsedMs = SystemClock.elapsedRealtime()
            val captureStartedAtMs = System.currentTimeMillis()
            if (!store.markRecordingStarted(id, captureStartedAtMs, captureStartedElapsedMs)) {
                finishRecording("No se pudo confirmar la grabación en este teléfono.")
                return false
            }
            startedElapsedMs = captureStartedElapsedMs
            micConflict = MicConflictController(captureStartedElapsedMs)
            activePersonalMeetingId = id.takeIf { accountScope == null }
            registerSilenceMonitor(media)
            quietReminder.reset()
            handler.postDelayed(quietPoll, 1_000L)
            screenReminder = runCatching { RecordingScreenReminder(this, handler).also { it.start() } }.getOrNull()
            if (assignedLease != null) {
                sharedLeaseRenewal = sharedLeaseClient?.renewWhileRecording(
                    assignedLease, sharedLeaseDeadline!!,
                ) {
                    handler.post {
                        if (meetingId == id) finishRecording("Otro dispositivo tomó la grabación compartida y esta se detuvo.")
                    }
                }
            }
            if (leaseGuard != null) handler.postDelayed(leasePoll, LEASE_POLL_MS)
            return true
        } catch (failure: Exception) {
            activePersonalMeetingId = null
            screenReminder?.stop()
            screenReminder = null
            unregisterAudioDeviceMonitor()
            deactivateBluetoothRouting()
            releaseRecorder()
            store.failRecording(id, "Could not start microphone recording: ${failure.javaClass.simpleName}.")
            stopForeground(STOP_FOREGROUND_REMOVE)
            meetingId = null
            partialFile = null
            activeSegmentFile = null
            micConflict = null
            ownAudioSessionId = null
            completedSegments.clear()
            pausedViaSegmentFallback = false
            assignedLease?.let(::finalizeUnstartedLease)
            sharedLease = null
            sharedLeaseClient = null
            sharedLeaseDeadline = null
            sharedLeaseRenewal = null
            leaseGuard = null
            stopSelf()
            return false
        }
    }

    private fun prepareRecorder(output: File): MediaRecorder = MediaRecorder(this).apply {
        setAudioSource(MediaRecorder.AudioSource.MIC)
        setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
        setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
        setAudioEncodingBitRate(AUDIO_BIT_RATE)
        setAudioSamplingRate(AUDIO_SAMPLE_RATE)
        setOutputFile(output.absolutePath)
        prepare()
    }

    private fun registerSilenceMonitor(media: MediaRecorder) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        ownAudioSessionId = runCatching { media.activeRecordingConfiguration?.clientAudioSessionId }.getOrNull()
        val manager = getSystemService(AudioManager::class.java) ?: return
        val callback = object : AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: MutableList<android.media.AudioRecordingConfiguration>?) {
                if (meetingId == null) return
                val controller = micConflict ?: return
                val currentSession = runCatching { recorder?.activeRecordingConfiguration?.clientAudioSessionId }.getOrNull()
                if (currentSession != null) ownAudioSessionId = currentSession
                val snapshots = configs.orEmpty().map {
                    MicConfigSnapshot(it.clientAudioSessionId, it.isClientSilenced)
                }
                val silenced = isMicSilencedByOtherApp(
                    configs = snapshots,
                    ownSessionId = ownAudioSessionId,
                    isCurrentlyPaused = controller.state == MicRecordingState.PAUSED_BY_SILENCE,
                )
                applyMicConflictEffects(controller.onSilenceChanged(silenced, SystemClock.elapsedRealtime()))
            }
        }
        audioCallback = callback
        manager.registerAudioRecordingCallback(callback, handler)
    }

    private fun applyMicConflictEffects(effects: List<MicConflictEffect>) {
        val now = SystemClock.elapsedRealtime()
        for (effect in effects) {
            when (effect) {
                MicConflictEffect.CancelScheduledResume -> cancelScheduledResume()
                MicConflictEffect.PauseRecorder -> pauseRecorderForConflict(now)
                MicConflictEffect.ResumeRecorder -> resumeRecorderAfterConflict(now)
                MicConflictEffect.ShowConflictAlert -> showConflictAlert()
                MicConflictEffect.DismissConflictAlert -> dismissConflictAlert()
                MicConflictEffect.UpdateOngoingNotification -> updateOngoingNotification()
                is MicConflictEffect.ScheduleAutoResume -> scheduleAutoResume(effect.delayMs, effect.generation)
                MicConflictEffect.StopAndSave -> finishRecording(null)
            }
        }
    }

    private fun cancelScheduledResume() {
        pendingResumeRunnable?.let(handler::removeCallbacks)
        pendingResumeRunnable = null
    }

    private fun scheduleAutoResume(delayMs: Long, generation: Long) {
        cancelScheduledResume()
        val task = Runnable {
            pendingResumeRunnable = null
            micConflict?.onAutoResumeTimer(generation, SystemClock.elapsedRealtime())?.let(::applyMicConflictEffects)
        }
        pendingResumeRunnable = task
        handler.postDelayed(task, delayMs)
    }

    private fun pauseRecorderForConflict(nowElapsedMs: Long) {
        val id = meetingId ?: return
        val store = captureStore ?: return
        val controller = micConflict ?: return
        val current = recorder
        if (current != null) {
            try {
                current.pause()
                pausedViaSegmentFallback = false
            } catch (_: RuntimeException) {
                // Safe fallback when MediaRecorder.pause() is unsupported or fails: finalize current segment cleanly.
                stopCurrentSegmentForFallback()
            }
        }
        deactivateBluetoothRouting()
        store.markRecordingPaused(
            id = id,
            pausedAtElapsedMs = nowElapsedMs,
            activeDurationMs = controller.activeRecordedMs(nowElapsedMs),
            pausedDurationMs = controller.totalPausedMs(nowElapsedMs),
        )
    }

    private fun resumeRecorderAfterConflict(nowElapsedMs: Long) {
        val id = meetingId ?: return
        val store = captureStore ?: return
        val controller = micConflict ?: return
        activateBluetoothRouting()
        var resumed = false
        if (!pausedViaSegmentFallback && recorder != null) {
            try {
                recorder?.resume()
                resumed = true
            } catch (_: RuntimeException) {
                stopCurrentSegmentForFallback()
            }
        }
        if (!resumed) {
            resumed = startContinuationSegment()
        }
        if (resumed) {
            store.markRecordingResumed(id, controller.totalPausedMs(nowElapsedMs))
        } else {
            deactivateBluetoothRouting()
            // Mic still refused to reopen; stay paused and keep waiting for next config change.
            applyMicConflictEffects(controller.onSilenceChanged(true, SystemClock.elapsedRealtime()))
        }
    }

    private fun stopCurrentSegmentForFallback() {
        pausedViaSegmentFallback = true
        val current = recorder
        val currentFile = activeSegmentFile
        var stopped = false
        if (current != null) {
            try {
                current.stop()
                stopped = true
            } catch (_: RuntimeException) {
                // Segment was too short to finalize; keep earlier segments intact.
            } finally {
                releaseRecorder()
            }
        }
        if (stopped && currentFile != null && currentFile.isFile && currentFile.length() > 0L) {
            val id = meetingId
            val dir = currentFile.parentFile
            if (id != null && dir != null) {
                val segFile = File(dir, "$id.seg${completedSegments.size}.m4a")
                if (segFile.exists()) segFile.delete()
                if (currentFile.renameTo(segFile)) completedSegments.add(segFile)
            }
        }
        activeSegmentFile = null
    }

    private fun startContinuationSegment(): Boolean {
        val id = meetingId ?: return false
        val dir = partialFile?.parentFile ?: return false
        val nextFile = File(dir, "$id.seg${completedSegments.size}.m4a.partial")
        if (nextFile.exists()) nextFile.delete()
        return try {
            val fresh = prepareRecorder(nextFile)
            fresh.start()
            recorder = fresh
            activeSegmentFile = nextFile
            pausedViaSegmentFallback = false
            ownAudioSessionId = runCatching { fresh.activeRecordingConfiguration?.clientAudioSessionId }.getOrNull()
            true
        } catch (_: Exception) {
            releaseRecorder()
            nextFile.delete()
            pausedViaSegmentFallback = true
            false
        }
    }

    private fun updateOngoingNotification() {
        if (meetingId == null) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        runCatching { manager.notify(NOTIFICATION_ID, notification(audioTitle)) }
    }

    private fun showConflictAlert() {
        val targetId = meetingId ?: return
        createConflictNotificationChannel()
        val manager = getSystemService(NotificationManager::class.java) ?: return
        runCatching { manager.notify(CONFLICT_NOTIFICATION_ID, buildConflictAlertNotification(this, targetId, audioTitle)) }
    }

    private fun dismissConflictAlert() {
        runCatching { getSystemService(NotificationManager::class.java)?.cancel(CONFLICT_NOTIFICATION_ID) }
    }

    private fun showQuietAlert(id: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                NotificationChannel(QUIET_CHANNEL_ID, "Recordatorios de grabación", NotificationManager.IMPORTANCE_HIGH)
                    .apply { description = "Pregunta si la reunión continúa cuando no se escucha sonido." },
            )
        }
        val stop = Intent(this, MeetingRecordingService::class.java).setAction(ACTION_STOP)
            .setData(Uri.parse("halle://recording/quiet-stop/${Uri.encode(id)}"))
            .putExtra(EXTRA_MEETING_ID, id)
        val keep = Intent(this, MeetingRecordingService::class.java).setAction(ACTION_QUIET_KEEP)
            .setData(Uri.parse("halle://recording/quiet-keep/${Uri.encode(id)}"))
            .putExtra(EXTRA_MEETING_ID, id)
        val note = NotificationCompat.Builder(this, QUIET_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle("¿Sigues en la reunión?")
            .setContentText("No se escucha sonido. La grabación continúa.")
            .setStyle(NotificationCompat.BigTextStyle().bigText("No se escucha sonido. La grabación continúa. ¿Quieres detenerla?"))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setAutoCancel(false)
            .addAction(android.R.drawable.ic_media_pause, "Detener grabación", PendingIntent.getService(
                this, id.hashCode() xor 0x67, stop, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
            .addAction(android.R.drawable.ic_media_play, "Seguir grabando", PendingIntent.getService(
                this, id.hashCode() xor 0x68, keep, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
            .build()
        runCatching { getSystemService(NotificationManager::class.java)?.notify(QUIET_NOTIFICATION_ID, note) }
    }

    private fun dismissQuietAlert() {
        runCatching { getSystemService(NotificationManager::class.java)?.cancel(QUIET_NOTIFICATION_ID) }
    }

    private fun finishRecording(interruption: String?) {
        val id = meetingId ?: run { stopSelf(); return }
        activePersonalMeetingId = null
        handler.removeCallbacks(quietPoll)
        quietReminder.reset()
        dismissQuietAlert()
        endScreen(updateNotification = false)
        cancelScheduledResume()
        dismissConflictAlert()
        val output = partialFile
        val nowElapsedMs = SystemClock.elapsedRealtime()
        val elapsed = micConflict?.activeRecordedMs(nowElapsedMs)
            ?: startedElapsedMs?.let { (nowElapsedMs - it).coerceAtLeast(0) } ?: 0L
        screenReminder?.stop()
        screenReminder = null
        handler.removeCallbacks(leasePoll)
        sharedLeaseRenewal?.close()
        sharedLeaseRenewal = null
        unregisterSilenceMonitor()
        unregisterAudioDeviceMonitor()
        deactivateBluetoothRouting()
        val currentRecorder = recorder
        val currentSegment = activeSegmentFile
        var finalized = false
        if (currentRecorder != null) {
            try {
                currentRecorder.stop()
                finalized = true
            } catch (_: RuntimeException) {
                // MediaRecorder intentionally fails stop() if too little valid input was captured.
            } finally {
                releaseRecorder()
            }
        }
        val combinedReady = if (completedSegments.isNotEmpty() && output != null) {
            val allSegments = buildList {
                addAll(completedSegments.filter { it.isFile && it.length() > 0L })
                if (finalized && currentSegment != null && currentSegment.isFile && currentSegment.length() > 0L && currentSegment != output) {
                    add(currentSegment)
                }
            }
            val merged = mergeAudioSegments(allSegments, output)
            allSegments.forEach { if (it != output) it.delete() }
            completedSegments.clear()
            merged
        } else {
            completedSegments.forEach { it.delete() }
            completedSegments.clear()
            finalized
        }
        val store = requireNotNull(captureStore)
        val saved = if (output != null && combinedReady) {
            if (interruption == null) store.completeRecording(id, output, elapsed)
            else store.finalizeInterruptedRecording(id, output, interruption, elapsed)
        } else false
        if (!saved && (interruption != null || !combinedReady || output == null)) {
            store.interruptRecording(id, interruption ?: "Recording stopped before a complete audio file was created.", elapsed)
        } else if (!saved) {
            store.interruptRecording(id, "The audio file could not be finalized. The saved file may be incomplete.", elapsed)
        }
        val personal = if (accountScope == null && saved) store.find(id) else null
        if (personal != null && !personal.shortDecisionPending &&
            (personal.hallEAccountScope != null || personal.transcriptionConsent != null)) AccountSyncJob.kick(this)
        if (accountScope != null) {
            AccountSyncJob.kick(this)
        }
        // If the account was deleted during capture, retain the just-finalized original as an unassigned phone file.
        AccountRecordingMoves.resumeAsync(this)
        accountScope = null
        captureStore = null
        sharedLease?.let { lease ->
            val client = sharedLeaseClient
            if (client != null) sharedLeaseExecutor.execute {
                runCatching {
                    client.finalizeSegmentAndRelease(lease, if (saved && interruption == null) "complete" else "interrupted")
                }
            }
        }
        meetingId = null
        partialFile = null
        activeSegmentFile = null
        pausedViaSegmentFallback = false
        startedElapsedMs = null
        micConflict = null
        ownAudioSessionId = null
        sharedLease = null
        sharedLeaseClient = null
        sharedLeaseDeadline = null
        leaseGuard = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private val checkScreenNotification = object : Runnable {
        override fun run() {
            if (screen == null) return
            when {
                !canShowScreenNotification(this@MeetingRecordingService) -> endScreen()
                !hasScreenCaptureSpace(noBackupFilesDir.usableSpace, starting = false) -> {
                    endScreen(announce = false)
                    screenMessage("La pantalla se detuvo por poco espacio. El micrófono sigue grabando.")
                }
                else -> handler.postDelayed(this, LEASE_POLL_MS)
            }
        }
    }

    private fun beginScreen(id: String, grant: Intent) {
        val owner = captureStore?.personalOwnerScope ?: return
        if (meetingId != id || activePersonalMeetingId != id || screen != null || accountScope != null || sessions.stored()?.scope != owner) return
        if (!canShowScreenNotification(this)) {
            screenMessage("Activa las notificaciones de grabación de Imba Context para grabar la pantalla.")
            return
        }
        if (!hasScreenCaptureSpace(noBackupFilesDir.usableSpace, starting = true)) {
            screenMessage("Se necesitan 2 GB libres para grabar la pantalla. El micrófono sigue grabando.")
            return
        }
        val microphoneStart = startedElapsedMs ?: return
        val capture = MeetingScreenCapture(this, id, microphoneStart, handler) { ended ->
            if (screen === ended) endScreen()
        }
        screen = capture
        try {
            startForeground(NOTIFICATION_ID, notification(audioTitle),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            capture.start(grant)
            activeClip = capture.clipId
            screenRecordingMeetingId = id
            handler.postDelayed(checkScreenNotification, LEASE_POLL_MS)
        } catch (_: Exception) {
            endScreen(announce = false)
            screenMessage("No se pudo iniciar el video. La grabación de audio continúa.")
        }
    }

    private fun endScreen(updateNotification: Boolean = true, announce: Boolean = true) {
        val capture = screen ?: return
        screen = null
        screenRecordingMeetingId = null
        activeClip = null
        handler.removeCallbacks(checkScreenNotification)
        val saved = capture.finish()
        if (updateNotification && meetingId != null) {
            runCatching { startForeground(NOTIFICATION_ID, notification(audioTitle), ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE) }
        }
        if (announce) screenMessage(if (saved) "Video guardado en esta reunión, solo en el teléfono."
            else "No se pudo guardar un video reproducible.")
    }

    private fun screenMessage(message: String) {
        android.widget.Toast.makeText(this, message, android.widget.Toast.LENGTH_LONG).show()
    }

    private fun releaseRecorder() {
        runCatching { recorder?.reset() }
        runCatching { recorder?.release() }
        recorder = null
    }

    private fun unregisterSilenceMonitor() {
        val callback = audioCallback ?: return
        runCatching { getSystemService(AudioManager::class.java)?.unregisterAudioRecordingCallback(callback) }
        audioCallback = null
    }

    private fun ensureBluetoothRouter(): RecordingBluetoothAudioRouter? {
        bluetoothRouter?.let { return it }
        val manager = getSystemService(AudioManager::class.java) ?: return null
        return RecordingBluetoothAudioRouter(
            audioManager = manager,
            hasBluetoothConnectPermission = { hasBluetoothConnectPermission(this) },
        ).also { bluetoothRouter = it }
    }

    private fun activateBluetoothRouting() {
        ensureBluetoothRouter()?.syncRoute()
    }

    private fun deactivateBluetoothRouting() {
        bluetoothRouter?.deactivate()
    }

    private fun registerAudioDeviceMonitor() {
        if (audioDeviceCallback != null) return
        val manager = getSystemService(AudioManager::class.java) ?: return
        val callback = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
                if (meetingId == null || micConflict?.state == MicRecordingState.PAUSED_BY_SILENCE) return
                activateBluetoothRouting()
            }

            override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
                if (meetingId == null || micConflict?.state == MicRecordingState.PAUSED_BY_SILENCE) return
                activateBluetoothRouting()
            }
        }
        audioDeviceCallback = callback
        runCatching { manager.registerAudioDeviceCallback(callback, handler) }
    }

    private fun unregisterAudioDeviceMonitor() {
        val callback = audioDeviceCallback ?: return
        runCatching { getSystemService(AudioManager::class.java)?.unregisterAudioDeviceCallback(callback) }
        audioDeviceCallback = null
    }

    private fun finalizeUnstartedLease(lease: SharedRecordingLease) {
        val client = SharedSessionClient(this)
        sharedLeaseExecutor.execute { runCatching { client.finalizeSegmentAndRelease(lease, "interrupted") } }
    }

    private fun notification(title: String): Notification {
        val targetMeetingId = requireNotNull(meetingId) { "Cannot publish a recording notification without its meeting ID." }
        val isPaused = micConflict?.state == MicRecordingState.PAUSED_BY_SILENCE
        val openIntent = Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        val openApp = PendingIntent.getActivity(this, 0, openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        // A per-recording Stop intent, so a stale notification can never stop a later recording.
        val stopIntent = Intent(this, MeetingRecordingService::class.java).setAction(ACTION_STOP)
            .setData(Uri.parse("halle://recording/stop/${Uri.encode(targetMeetingId)}"))
            .putExtra(EXTRA_MEETING_ID, targetMeetingId)
        val stopAction = PendingIntent.getService(this, targetMeetingId.hashCode(), stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentIntent(openApp)
            .setContentTitle(if (isPaused) "En pausa · $title" else "Grabando · $title")
            .setContentText(when {
                isPaused -> "En pausa mientras otra app usa el micrófono. Se reanudará al liberarlo."
                screen != null -> "Grabando pantalla y micrófono. El video se guarda solo en este teléfono."
                else -> "La grabación está activa en este teléfono. Toca Terminar grabación para detenerla."
            })
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setColor(if (isPaused) Color.rgb(217, 119, 6) else Color.RED)
            .setColorized(true)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .apply {
                if (isPaused) {
                    val resumeIntent = Intent(this@MeetingRecordingService, MeetingRecordingService::class.java)
                        .setAction(ACTION_RESUME)
                        .setData(Uri.parse("halle://recording/resume/${Uri.encode(targetMeetingId)}"))
                        .putExtra(EXTRA_MEETING_ID, targetMeetingId)
                    val resumeAction = PendingIntent.getService(
                        this@MeetingRecordingService, targetMeetingId.hashCode() xor 0x22, resumeIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
                    addAction(android.R.drawable.ic_media_play, "Reanudar", resumeAction)
                }
                screen?.let { capture ->
                    val stopScreen = screenStopIntent(this@MeetingRecordingService, targetMeetingId, capture.clipId)
                    addAction(android.R.drawable.ic_media_pause, "Detener pantalla", PendingIntent.getService(
                        this@MeetingRecordingService, 0, stopScreen, PendingIntent.FLAG_IMMUTABLE))
                }
            }
            .addAction(android.R.drawable.ic_media_pause, if (isPaused) "Detener reunión" else "Terminar grabación", stopAction)
            .build()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Grabación de reuniones", NotificationManager.IMPORTANCE_LOW)
                    .apply {
                        description = "Indica cuándo Imba Context está grabando audio en este teléfono."
                        setShowBadge(true)
                    },
            )
        }
    }

    private fun createConflictNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                NotificationChannel(CONFLICT_CHANNEL_ID, "Interrupciones del micrófono", NotificationManager.IMPORTANCE_HIGH)
                    .apply {
                        description = "Avisa si otra app toma el micrófono mientras Imba Context graba una reunión."
                        enableVibration(true)
                        lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                        setShowBadge(true)
                    },
            )
        }
    }

    override fun onDestroy() {
        sessions.unobserveActive(ownerChanges)
        cancelScheduledResume()
        dismissConflictAlert()
        handler.removeCallbacks(quietPoll)
        dismissQuietAlert()
        if (meetingId != null) {
            finishRecording("Android stopped the recording service. The saved audio may be incomplete.")
        } else {
            handler.removeCallbacks(leasePoll)
            screenReminder?.stop()
            screenReminder = null
            unregisterSilenceMonitor()
            unregisterAudioDeviceMonitor()
            deactivateBluetoothRouting()
            releaseRecorder()
        }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        @Volatile var activePersonalMeetingId: String? = null
            private set
        @Volatile var screenRecordingMeetingId: String? = null
            private set
        @Volatile private var activeClip: String? = null
        private const val ACTION_SCREEN_START = "app.halle.companion.action.START_SCREEN"
        private const val ACTION_SCREEN_STOP = "app.halle.companion.action.STOP_SCREEN"
        private const val EXTRA_SCREEN_GRANT = "screenGrant"
        private const val EXTRA_SCREEN_CLIP = "screenClip"
        private const val ACTION_START = "app.halle.companion.action.START_RECORDING"
        internal const val ACTION_STOP = "app.halle.companion.action.STOP_RECORDING"
        internal const val ACTION_KEEP_RECORDING = "app.halle.companion.action.KEEP_RECORDING"
        private const val ACTION_QUIET_KEEP = "app.halle.companion.action.QUIET_KEEP"
        internal const val ACTION_RESUME = "app.halle.companion.action.RESUME_RECORDING"
        internal const val EXTRA_MEETING_ID = "meetingId"
        private const val EXTRA_ACCOUNT_SCOPE = "accountScope"
        private const val EXTRA_CAPTURE_OWNER = "captureOwner"
        private const val CHANNEL_ID = "meeting-recording"
        internal const val CONFLICT_CHANNEL_ID = "meeting-mic-conflict"
        private const val QUIET_CHANNEL_ID = "meeting-quiet-reminder"
        private const val NOTIFICATION_ID = 0x4842
        internal const val CONFLICT_NOTIFICATION_ID = 0x4843
        private const val QUIET_NOTIFICATION_ID = 0x4844
        internal const val CONFLICT_ALERT_TITLE = "Imba Context está grabando una reunión"
        internal const val CONFLICT_ALERT_TEXT = "Imba Context está grabando una reunión — en pausa mientras otra app usa el micrófono"
        internal const val ACTION_LABEL_STOP = "Detener reunión"
        internal const val ACTION_LABEL_KEEP = "Seguir grabando"
        private const val AUDIO_BIT_RATE = 128_000
        private const val AUDIO_SAMPLE_RATE = 44_100
        private const val LEASE_POLL_MS = 2_000L
        private val pendingLeaseGuards = ConcurrentHashMap<String, () -> Boolean>()
        private val pendingSharedLeases = ConcurrentHashMap<String, SharedRecordingLease>()
        private val sharedLeaseExecutor = java.util.concurrent.Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "halle-shared-finalize").apply { isDaemon = true }
        }

        fun canShowScreenNotification(context: Context): Boolean {
            val notifications = context.getSystemService(NotificationManager::class.java) ?: return false
            val channel = notifications.getNotificationChannel(CHANNEL_ID) ?: return false
            return notifications.areNotificationsEnabled() && channel.importance > NotificationManager.IMPORTANCE_NONE &&
                (channel.group == null || notifications.getNotificationChannelGroup(channel.group)?.isBlocked != true)
        }

        /** The visible activity passes a fresh Android chooser result. Neither consent nor the token is persisted. */
        fun startScreen(context: Context, meetingId: String, resultCode: Int, data: Intent): Boolean {
            if (resultCode != android.app.Activity.RESULT_OK || activePersonalMeetingId != meetingId ||
                screenRecordingMeetingId != null || !canShowScreenNotification(context)) return false
            return runCatching {
                context.startService(Intent(context, MeetingRecordingService::class.java).setAction(ACTION_SCREEN_START)
                    .putExtra(EXTRA_MEETING_ID, meetingId).putExtra(EXTRA_SCREEN_GRANT, data)) != null
            }.getOrDefault(false)
        }

        private fun screenStopIntent(context: Context, meetingId: String, clip: String) =
            Intent(context, MeetingRecordingService::class.java).setAction(ACTION_SCREEN_STOP)
                .setData(Uri.parse("halle://recording/screen-stop/$clip"))
                .putExtra(EXTRA_MEETING_ID, meetingId).putExtra(EXTRA_SCREEN_CLIP, clip)

        fun stopScreen(context: Context, meetingId: String) {
            if (screenRecordingMeetingId != meetingId) return
            val clip = activeClip ?: return
            runCatching { context.startService(screenStopIntent(context, meetingId, clip)) }
        }

        /** Call only from a visible activity after RECORD_AUDIO is granted. */
        fun start(
            context: Context,
            meetingId: String,
            leaseGuard: (() -> Boolean)? = null,
            sharedLease: SharedRecordingLease? = null,
            accountScope: String? = null,
        ): Boolean {
            if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) return false
            val sessions = AccountSessions(context)
            val owner = OrbitaLogin(context, sessions).state().identity?.scope ?: return false
            if (accountScope != null && accountScope != owner) return false
            val store = MobileMeetingStore(context, accountScope, personalOwnerScope = owner.takeIf { accountScope == null })
            store.recoverInterrupted()
            val draft = store.find(meetingId) ?: return false
            if (draft.status != MobileMeetingStatus.DRAFT) return false
            if (leaseGuard != null) pendingLeaseGuards[meetingId] = leaseGuard
            if (sharedLease != null) pendingSharedLeases[meetingId] = sharedLease
            val intent = Intent(context, MeetingRecordingService::class.java)
                .setAction(ACTION_START).putExtra(EXTRA_MEETING_ID, meetingId).putExtra(EXTRA_ACCOUNT_SCOPE, accountScope)
                .putExtra(EXTRA_CAPTURE_OWNER, owner)
            return try {
                ContextCompat.startForegroundService(context, intent)
                true
            } catch (_: Exception) {
                pendingLeaseGuards.remove(meetingId)
                pendingSharedLeases.remove(meetingId)
                false
            }
        }

        /** Call for an explicit user stop; the ongoing notification has the same action. */
        fun stop(context: Context) {
            val id = MobileMeetingStore(context).activeRecording()?.id ?: return
            requestStop(context, id, "user")
        }

        /** Stop only the named meeting so a stale timeout cannot stop a later recording. */
        fun requestStop(context: Context, meetingId: String, reason: String) {
            runCatching {
                context.startService(Intent(context, MeetingRecordingService::class.java)
                    .setAction(ACTION_STOP).putExtra(EXTRA_MEETING_ID, meetingId).putExtra("stopReason", reason))
            }
        }

        /** Resume a recording paused during a microphone conflict. */
        fun resume(context: Context, meetingId: String) {
            runCatching {
                context.startService(Intent(context, MeetingRecordingService::class.java)
                    .setAction(ACTION_RESUME).putExtra(EXTRA_MEETING_ID, meetingId))
            }
        }

        /** Acknowledge the mic-conflict heads-up notification while keeping auto-resume armed. */
        fun keepRecording(context: Context, meetingId: String) {
            runCatching {
                context.startService(Intent(context, MeetingRecordingService::class.java)
                    .setAction(ACTION_KEEP_RECORDING).putExtra(EXTRA_MEETING_ID, meetingId))
            }
        }

        /** High-priority heads-up notification that pops over competing apps (e.g. WhatsApp) on mic silence. */
        internal fun buildConflictAlertNotification(context: Context, meetingId: String, meetingTitle: String): Notification {
            val openIntent = Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            val openApp = PendingIntent.getActivity(context, 0, openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            val stopIntent = Intent(context, MeetingRecordingService::class.java).setAction(ACTION_STOP)
                .setData(Uri.parse("halle://recording/conflict-stop/${Uri.encode(meetingId)}"))
                .putExtra(EXTRA_MEETING_ID, meetingId)
            val stopPending = PendingIntent.getService(context, meetingId.hashCode() xor 0x33, stopIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            val keepIntent = Intent(context, MeetingRecordingService::class.java).setAction(ACTION_KEEP_RECORDING)
                .setData(Uri.parse("halle://recording/conflict-keep/${Uri.encode(meetingId)}"))
                .putExtra(EXTRA_MEETING_ID, meetingId)
            val keepPending = PendingIntent.getService(context, meetingId.hashCode() xor 0x44, keepIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            return NotificationCompat.Builder(context, CONFLICT_CHANNEL_ID)
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentIntent(openApp)
                .setContentTitle(CONFLICT_ALERT_TITLE)
                .setContentText(CONFLICT_ALERT_TEXT)
                .setSubText(meetingTitle)
                .setStyle(NotificationCompat.BigTextStyle().bigText(CONFLICT_ALERT_TEXT))
                .setCategory(NotificationCompat.CATEGORY_ALARM)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setDefaults(NotificationCompat.DEFAULT_ALL)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .setOngoing(true)
                .setAutoCancel(false)
                .setOnlyAlertOnce(false)
                .addAction(android.R.drawable.ic_media_pause, ACTION_LABEL_STOP, stopPending)
                .addAction(android.R.drawable.ic_media_play, ACTION_LABEL_KEEP, keepPending)
                .build()
        }
    }
}

/**
 * Merges fallback AAC/MP4 segments into a single `.m4a` file when `MediaRecorder.pause()`/`resume()` fails on
 * a device. Falls back to keeping the largest valid segment if muxing fails so audio is never lost.
 */
internal fun mergeAudioSegments(segments: List<File>, destination: File): Boolean {
    val valid = segments.filter { it.isFile && it.length() > 0L }
    if (valid.isEmpty()) return false
    if (valid.size == 1) {
        val single = valid.single()
        if (single == destination) return true
        if (destination.exists()) destination.delete()
        return single.renameTo(destination) || runCatching { single.copyTo(destination, overwrite = true); true }.getOrDefault(false)
    }
    val temp = File(destination.parentFile, destination.name + ".mux")
    if (temp.exists()) temp.delete()
    val muxed = runCatching {
        val muxer = MediaMuxer(temp.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        var muxerTrack = -1
        var muxerStarted = false
        var timeOffsetUs = 0L
        val buffer = ByteBuffer.allocate(256 * 1024)
        val info = MediaCodec.BufferInfo()
        try {
            for (seg in valid) {
                val extractor = MediaExtractor()
                try {
                    extractor.setDataSource(seg.absolutePath)
                    val trackIndex = (0 until extractor.trackCount).firstOrNull { i ->
                        extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
                    } ?: continue
                    val format = extractor.getTrackFormat(trackIndex)
                    extractor.selectTrack(trackIndex)
                    if (!muxerStarted) {
                        muxerTrack = muxer.addTrack(format)
                        muxer.start()
                        muxerStarted = true
                    }
                    var lastSampleUs = 0L
                    while (true) {
                        val size = extractor.readSampleData(buffer, 0)
                        if (size < 0) break
                        val sampleTime = extractor.sampleTime.coerceAtLeast(0L)
                        info.offset = 0
                        info.size = size
                        info.presentationTimeUs = timeOffsetUs + sampleTime
                        info.flags = extractor.sampleFlags
                        muxer.writeSampleData(muxerTrack, buffer, info)
                        lastSampleUs = maxOf(lastSampleUs, sampleTime)
                        extractor.advance()
                    }
                    val trackDuration = if (format.containsKey(MediaFormat.KEY_DURATION)) {
                        format.getLong(MediaFormat.KEY_DURATION)
                    } else 0L
                    timeOffsetUs += maxOf(lastSampleUs + 23_220L, trackDuration)
                } finally {
                    extractor.release()
                }
            }
        } finally {
            if (muxerStarted) runCatching { muxer.stop() }
            runCatching { muxer.release() }
        }
        muxerStarted && temp.isFile && temp.length() > 0L
    }.getOrDefault(false)
    if (muxed) {
        if (destination.exists()) destination.delete()
        if (temp.renameTo(destination)) return true
    }
    temp.delete()
    // Fallback: keep the largest valid segment rather than losing the recording.
    val best = valid.maxByOrNull { it.length() } ?: return false
    if (destination.exists()) destination.delete()
    return best.renameTo(destination) || runCatching { best.copyTo(destination, overwrite = true); true }.getOrDefault(false)
}

/** A notification Stop only stops the recording it was posted for; a missing or stale ID stops nothing. */
internal fun notificationStopTargetsActiveRecording(requestedId: String?, activeId: String?): Boolean =
    !requestedId.isNullOrBlank() && requestedId == activeId

internal fun hasBluetoothConnectPermission(context: Context, sdkInt: Int = Build.VERSION.SDK_INT): Boolean =
    if (sdkInt >= Build.VERSION_CODES.S) {
        ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED
    } else {
        true
    }

internal fun selectPreferredBluetoothDevice(devices: List<AudioDeviceInfo>): AudioDeviceInfo? =
    devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLE_HEADSET }
        ?: devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }

/**
 * Routes microphone capture to a connected Bluetooth headset when permitted, and cleanly restores
 * system audio routing on pause, disconnect, or stop. Never throws if permission is denied.
 */
internal class RecordingBluetoothAudioRouter(
    private val audioManager: AudioManager,
    private val hasBluetoothConnectPermission: () -> Boolean,
    private val sdkInt: Int = Build.VERSION.SDK_INT,
) {
    var isBluetoothRouteActive: Boolean = false
        private set
    var routedDeviceId: Int? = null
        private set
    var routedDeviceType: Int? = null
        private set

    fun syncRoute(): Boolean {
        if (sdkInt >= Build.VERSION_CODES.S) {
            if (!hasBluetoothConnectPermission()) {
                if (isBluetoothRouteActive || routedDeviceId != null) deactivate()
                return false
            }
            val devices = runCatching { audioManager.availableCommunicationDevices }.getOrNull().orEmpty()
            val btDevice = selectPreferredBluetoothDevice(devices)
            if (btDevice != null) {
                val current = runCatching { audioManager.communicationDevice }.getOrNull()
                if (!isBluetoothRouteActive || routedDeviceId != btDevice.id || routedDeviceType != btDevice.type || current?.id != btDevice.id || current.type != btDevice.type) {
                    val applied = runCatching { audioManager.setCommunicationDevice(btDevice) }.getOrDefault(false)
                    isBluetoothRouteActive = applied
                    routedDeviceId = if (applied) btDevice.id else null
                    routedDeviceType = if (applied) btDevice.type else null
                }
                return isBluetoothRouteActive
            }
            if (isBluetoothRouteActive || routedDeviceId != null) deactivate()
            return false
        }

        val hasSco = runCatching {
            audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
                .any { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }
        }.getOrDefault(false)
        if (hasSco) {
            if (!isBluetoothRouteActive) {
                @Suppress("DEPRECATION")
                val started = runCatching {
                    audioManager.startBluetoothSco()
                    audioManager.isBluetoothScoOn = true
                    true
                }.getOrDefault(false)
                isBluetoothRouteActive = started
            }
            return isBluetoothRouteActive
        }
        if (isBluetoothRouteActive) deactivate()
        return false
    }

    fun deactivate() {
        if (!isBluetoothRouteActive && routedDeviceId == null) return
        if (sdkInt >= Build.VERSION_CODES.S) {
            runCatching { audioManager.clearCommunicationDevice() }
        } else {
            @Suppress("DEPRECATION")
            runCatching {
                audioManager.isBluetoothScoOn = false
                audioManager.stopBluetoothSco()
            }
        }
        isBluetoothRouteActive = false
        routedDeviceId = null
        routedDeviceType = null
    }
}
