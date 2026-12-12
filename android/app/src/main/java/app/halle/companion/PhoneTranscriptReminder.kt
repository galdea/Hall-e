package app.halle.companion

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

/**
 * One quiet, account-scoped notification for a phone transcription that needs the owner: reopen Imba-Context
 * when recognition requires the foreground, or tap to retry a failed job that permits retry.
 */
internal object PhoneTranscriptReminder {
    private const val CHANNEL_ID = "phone-transcription"
    internal const val NOTIFICATION_ID = 0x48414c45
    internal const val ACTION_RETRY = "app.halle.companion.RETRY_PHONE_TRANSCRIPT"
    private const val EXTRA_ID = "phoneTranscriptId"
    private const val EXTRA_STAMP = "phoneTranscriptStamp"
    private const val EXTRA_FAILURE = "phoneTranscriptFailure"

    internal data class Target(val id: String, val retry: Boolean, val failureId: String = "", val speechPermission: Boolean = false)

    internal fun failureKey(target: Target, stamp: String): String? =
        if (target.retry) "$stamp/${target.id}/${target.failureId}" else null

    /** One notification for the account: a failed job takes precedence over a foreground wait. */
    internal fun target(jobs: List<Target>, visible: Boolean): Target? =
        if (visible) null else jobs.sortedWith(compareByDescending<Target> { it.retry }.thenBy { it.id }).firstOrNull()

    internal fun retryIntent(context: Context, target: Target, stamp: String): Intent =
        Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP).apply {
            if (target.retry) {
                action = ACTION_RETRY
                putExtra(EXTRA_ID, target.id)
                putExtra(EXTRA_STAMP, stamp)
                putExtra(EXTRA_FAILURE, target.failureId)
            }
        }

    /** Reject stale account, stale notification and jobs that no longer permit retry. */
    internal fun retryProblem(intent: Intent, sessions: AccountSessions, cal: AccountCalendar): String? {
        val stamp = intent.getStringExtra(EXTRA_STAMP) ?: return null
        val id = intent.getStringExtra(EXTRA_ID) ?: return null
        val failureId = intent.getStringExtra(EXTRA_FAILURE) ?: return null
        if (intent.action != ACTION_RETRY) return null
        var problem: String? = null
        val valid = sessions.withCurrent(stamp, cal.session) {
            problem = cal.phoneTranscripts.failureProblem(id, failureId)
            problem != null
        }
        return problem.takeIf { valid }
    }

    internal fun retryFromIntent(intent: Intent, sessions: AccountSessions, cal: AccountCalendar,
                                 speechPermissionGranted: Boolean = false, kick: () -> Unit): Boolean {
        val stamp = intent.getStringExtra(EXTRA_STAMP) ?: return false
        val id = intent.getStringExtra(EXTRA_ID) ?: return false
        val failureId = intent.getStringExtra(EXTRA_FAILURE) ?: return false
        if (intent.action != ACTION_RETRY) return false
        val retried = sessions.withCurrent(stamp, cal.session) {
            val problem = cal.phoneTranscripts.failureProblem(id, failureId)
            problem != null && (problem != "speech_permission" || speechPermissionGranted) &&
                cal.phoneTranscripts.retryFailure(id, failureId)
        }
        if (!retried) return false
        if (sessions.activeStamp() != stamp || sessions.current() != cal.session) return false
        kick()
        return true
    }

    /** The whole decision, so it is testable without a notification manager: one reminder, never while on screen. */
    fun needed(phases: List<String>, visible: Boolean): Boolean = !visible && phases.any { it == "waiting" }

    /** Posts or withdraws the reminder from what the queue currently holds. Reads storage: never the main thread. */
    @Synchronized fun refresh(context: Context, visible: Boolean) {
        val app = context.applicationContext
        val selection = runCatching {
            val sessions = AccountSessions(app)
            val stamp = sessions.activeStamp() ?: return@runCatching null
            val session = sessions.current() ?: return@runCatching null
            val cal = AccountCalendar(app, session)
            val jobs = cal.phoneTranscripts
            val candidates = jobs.ids().mapNotNull { id ->
                when {
                    jobs.canRetry(id) -> jobs.notificationFailure(id)?.let { Target(id, true, it, jobs.failureProblem(id, it) == "speech_permission") }
                    jobs.state(id)?.optString("phase") == "waiting" && cal.requiresForegroundRecognition(id) -> Target(id, false)
                    else -> null
                }
            }
            if (sessions.activeStamp() != stamp || sessions.current() != session) null
            else target(candidates, false)?.let { it to stamp }
        }.getOrNull()
        if (visible) {
            // Keep an already-delivered failure alert until it is acted on or resolved.
            if (selection?.first?.retry != true) cancel(app)
            return
        }
        if (selection != null) {
            val (target, stamp) = selection
            val key = failureKey(target, stamp)
            val prefs = app.getSharedPreferences("phone-transcript-reminders", Context.MODE_PRIVATE)
            // A repeated sync of the same failure must not resurrect a dismissed alert.
            if (key != null && prefs.getString("last-failure", null) == key) return
            if (post(app, target, stamp) && key != null) prefs.edit().putString("last-failure", key).apply()
        } else cancel(app)
    }

    fun cancel(context: Context) {
        val app = context.applicationContext
        NotificationManagerCompat.from(app).cancel(NOTIFICATION_ID)
        app.getSharedPreferences("phone-transcript-reminders", Context.MODE_PRIVATE).edit().putBoolean("retry-alert", false).apply()
    }

    fun cancelForegroundWait(context: Context) {
        val app = context.applicationContext
        if (!app.getSharedPreferences("phone-transcript-reminders", Context.MODE_PRIVATE).getBoolean("retry-alert", false)) cancel(app)
    }

    private fun post(context: Context, target: Target, stamp: String): Boolean {
        val notifications = NotificationManagerCompat.from(context)
        if (!notifications.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= 26) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return false
            manager.createNotificationChannel(NotificationChannel(CHANNEL_ID, "Transcripción en el teléfono",
                NotificationManager.IMPORTANCE_LOW).apply {
                description = "Avisa cuando hay que abrir Imba-Context para terminar una transcripción"
            })
            if (manager.getNotificationChannel(CHANNEL_ID)?.importance == NotificationManager.IMPORTANCE_NONE) return false
        }
        val open = PendingIntent.getActivity(context, 0,
            retryIntent(context, target, stamp),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val retryText = if (target.speechPermission) "Para transcribir el archivo, permite el micrófono. No se grabará audio nuevo."
            else "Tu grabación está guardada. Toca para reintentar."
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle(if (target.retry) "Reintentar transcripción" else "Abre Imba-Context para terminar la transcripción")
            .setContentText(if (target.retry) retryText else "Tu grabación está guardada. El teléfono termina el texto con la app en pantalla.")
            .setStyle(NotificationCompat.BigTextStyle()
                .bigText(if (target.retry) retryText else "Tu grabación está guardada. El teléfono termina el texto con la app en pantalla."))
            .setContentIntent(open).setAutoCancel(true).setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW).build()
        return runCatching {
            notifications.notify(NOTIFICATION_ID, notification)
            context.getSharedPreferences("phone-transcript-reminders", Context.MODE_PRIVATE)
                .edit().putBoolean("retry-alert", target.retry).apply()
            true
        }.getOrDefault(false)
    }
}
