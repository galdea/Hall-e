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
    private var startedElapsedMs: Long? = null
    private var audioCallback: android.media.AudioManager.AudioRecordingCallback? = null
    private var leaseGuard: (() -> Boolean)? = null
    private var sharedLease: SharedRecordingLease? = null
    private var sharedLeaseClient: SharedSessionClient? = null
    private var sharedLeaseDeadline: LeaseDeadline? = null
    private var sharedLeaseRenewal: AutoCloseable? = null
    private var screenReminder: RecordingScreenReminder? = null
    private val handler = Handler(Looper.getMainLooper())
    private val sessions by lazy { AccountSessions(this) }
    private val ownerChanges = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == null || key == "active") handler.post {
            val owner = accountScope ?: captureStore?.personalOwnerScope
            if (meetingId != null && (owner == null || sessions.stored()?.scope != owner))
                finishRecording("La cuenta de Hall-e cambió. El audio quedó en la cuenta que inició la grabación.")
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
            ACTION_STOP -> {
                val requestedId = intent.getStringExtra(EXTRA_MEETING_ID)
                if (notificationStopTargetsActiveRecording(requestedId, meetingId)) {
                    val reason = intent.getStringExtra("stopReason")
                    finishRecording(when (reason) {
                        null, "user" -> null
                        "activity-backgrounded" -> "Hall-e left the foreground before recording startup was confirmed."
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
            audioTitle = store.find(id)?.title ?: "Reunión"
            startForeground(NOTIFICATION_ID, notification(audioTitle),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)

            val media = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) MediaRecorder(this) else MediaRecorder()
            recorder = media
            media.setAudioSource(MediaRecorder.AudioSource.MIC)
            media.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            media.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            media.setAudioEncodingBitRate(AUDIO_BIT_RATE)
            media.setAudioSamplingRate(AUDIO_SAMPLE_RATE)
            media.setOutputFile(output.absolutePath)
            media.prepare()
            val sameOwner = sessions.stored()?.scope == expectedOwner
            val startProblem = when {
                !sameOwner -> "La cuenta cambió antes de iniciar la grabación."
                assignedLease?.cancellationRequested?.get() == true -> "Shared recording was cancelled before capture began."
                leaseGuard?.let { !runCatching(it).getOrDefault(false) } == true -> "Shared-session recording permission expired before capture began."
                else -> null
            }
            if (startProblem != null) {
                releaseRecorder()
                store.returnUnstartedRecordingToDraft(id, output, startProblem)
                stopForeground(STOP_FOREGROUND_REMOVE)
                meetingId = null
                captureStore = null
                partialFile = null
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
                finishRecording("The recording could not be confirmed in local storage.")
                return false
            }
            startedElapsedMs = captureStartedElapsedMs
            activePersonalMeetingId = id.takeIf { accountScope == null }
            registerSilenceMonitor(media)
            screenReminder = runCatching { RecordingScreenReminder(this, handler).also { it.start() } }.getOrNull()
            if (assignedLease != null) {
                sharedLeaseRenewal = sharedLeaseClient?.renewWhileRecording(
                    assignedLease, sharedLeaseDeadline!!,
                ) {
                    handler.post {
                        if (meetingId == id) finishRecording("Shared recording lease expired or handoff was requested; recording stopped.")
                    }
                }
            }
            if (leaseGuard != null) handler.postDelayed(leasePoll, LEASE_POLL_MS)
            return true
        } catch (failure: Exception) {
            activePersonalMeetingId = null
            screenReminder?.stop()
            screenReminder = null
            releaseRecorder()
            store.failRecording(id, "Could not start microphone recording: ${failure.javaClass.simpleName}.")
            stopForeground(STOP_FOREGROUND_REMOVE)
            meetingId = null
            partialFile = null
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

    private fun registerSilenceMonitor(media: MediaRecorder) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        val callback = object : android.media.AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: MutableList<android.media.AudioRecordingConfiguration>?) {
                val current = media.activeRecordingConfiguration
                val oursSilenced = current != null && configs.orEmpty().any {
                    it.clientAudioSessionId == current.clientAudioSessionId && it.isClientSilenced
                }
                if (oursSilenced && meetingId != null) {
                    finishRecording("Android silenced the microphone while another audio session was active. The saved recording may be incomplete.")
                }
            }
        }
        audioCallback = callback
        media.registerAudioRecordingCallback(mainExecutor, callback)
    }

    private fun finishRecording(interruption: String?) {
        val id = meetingId ?: run { stopSelf(); return }
        activePersonalMeetingId = null
        endScreen(updateNotification = false)
        val output = partialFile
        val elapsed = startedElapsedMs?.let { (SystemClock.elapsedRealtime() - it).coerceAtLeast(0) } ?: 0L
        screenReminder?.stop()
        screenReminder = null
        handler.removeCallbacks(leasePoll)
        sharedLeaseRenewal?.close()
        sharedLeaseRenewal = null
        unregisterSilenceMonitor()
        val currentRecorder = recorder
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
        val store = requireNotNull(captureStore)
        val saved = if (output != null && finalized) {
            if (interruption == null) store.completeRecording(id, output, elapsed)
            else store.finalizeInterruptedRecording(id, output, interruption, elapsed)
        } else false
        if (!saved && (interruption != null || !finalized || output == null)) {
            store.interruptRecording(id, interruption ?: "Recording stopped before a complete audio file was created.",
                elapsed, stoppedByUser = interruption == null)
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
        startedElapsedMs = null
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
            screenMessage("Activa las notificaciones de grabación de Hall-e para grabar la pantalla.")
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
        runCatching { recorder?.unregisterAudioRecordingCallback(callback) }
        audioCallback = null
    }

    private fun finalizeUnstartedLease(lease: SharedRecordingLease) {
        val client = SharedSessionClient(this)
        sharedLeaseExecutor.execute { runCatching { client.finalizeSegmentAndRelease(lease, "interrupted") } }
    }

    private fun notification(title: String): Notification {
        val targetMeetingId = requireNotNull(meetingId) { "Cannot publish a recording notification without its meeting ID." }
        // A per-recording Stop intent, so a stale notification can never stop a later recording.
        val stopIntent = Intent(this, MeetingRecordingService::class.java).setAction(ACTION_STOP)
            .setData(Uri.parse("halle://recording/stop/${Uri.encode(targetMeetingId)}"))
            .putExtra(EXTRA_MEETING_ID, targetMeetingId)
        val stopAction = PendingIntent.getService(this, targetMeetingId.hashCode(), stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle("Grabando · $title")
            .setContentText(if (screen != null) "Grabando pantalla y micrófono. El video se guarda solo en este teléfono."
                else "La grabación está activa en este teléfono. Toca Terminar grabación para detenerla.")
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setColor(Color.RED)
            .setColorized(true)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .apply {
                screen?.let { capture ->
                    val stopScreen = screenStopIntent(this@MeetingRecordingService, targetMeetingId, capture.clipId)
                    addAction(android.R.drawable.ic_media_pause, "Detener pantalla", PendingIntent.getService(
                        this@MeetingRecordingService, 0, stopScreen, PendingIntent.FLAG_IMMUTABLE))
                }
            }
            .addAction(android.R.drawable.ic_media_pause, "Terminar grabación", stopAction)
            .build()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Grabación de reuniones", NotificationManager.IMPORTANCE_LOW)
                    .apply {
                        description = "Indica cuándo Hall-e está grabando audio en este teléfono."
                        setShowBadge(true)
                    },
            )
        }
    }

    override fun onDestroy() {
        sessions.unobserveActive(ownerChanges)
        if (meetingId != null) {
            finishRecording("Android stopped the recording service. The saved audio may be incomplete.")
        } else {
            handler.removeCallbacks(leasePoll)
            screenReminder?.stop()
            screenReminder = null
            unregisterSilenceMonitor()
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
        private const val ACTION_STOP = "app.halle.companion.action.STOP_RECORDING"
        private const val EXTRA_MEETING_ID = "meetingId"
        private const val EXTRA_ACCOUNT_SCOPE = "accountScope"
        private const val EXTRA_CAPTURE_OWNER = "captureOwner"
        private const val CHANNEL_ID = "meeting-recording"
        private const val NOTIFICATION_ID = 0x4842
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
    }
}

/** A notification Stop only stops the recording it was posted for; a missing or stale ID stops nothing. */
internal fun notificationStopTargetsActiveRecording(requestedId: String?, activeId: String?): Boolean =
    !requestedId.isNullOrBlank() && requestedId == activeId
