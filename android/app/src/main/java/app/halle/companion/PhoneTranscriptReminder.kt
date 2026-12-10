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
 * One quiet notification for the single thing a phone transcription can still need from its owner: AICore will
 * not run the recognizer while Hall-e is in the background, so a capture stopped with the phone locked waits.
 *
 * Nothing here works around that rule. The job stays `waiting`, [PhoneRecognition] resumes it on the next
 * `onResume`, and this notification is only how the owner learns that reopening the app is what finishes it.
 */
internal object PhoneTranscriptReminder {
    private const val CHANNEL_ID = "phone-transcription"
    private const val NOTIFICATION_ID = 0x48414c45

    /** The whole decision, so it is testable without a notification manager: one reminder, never while on screen. */
    fun needed(phases: List<String>, visible: Boolean): Boolean = !visible && phases.any { it == "waiting" }

    /** Posts or withdraws the reminder from what the queue currently holds. Reads storage: never the main thread. */
    fun refresh(context: Context, visible: Boolean) {
        val app = context.applicationContext
        val phases = runCatching {
            val session = AccountSessions(app).current() ?: return@runCatching emptyList<String>()
            val cal = AccountCalendar(app, session)
            val jobs = cal.phoneTranscripts
            jobs.ids().mapNotNull { id ->
                val phase = jobs.state(id)?.optString("phase") ?: return@mapNotNull null
                if (phase == "waiting" && !cal.requiresForegroundRecognition(id)) null else phase
            }
        }.getOrDefault(emptyList())
        if (needed(phases, visible)) post(app) else cancel(app)
    }

    fun cancel(context: Context) =
        NotificationManagerCompat.from(context.applicationContext).cancel(NOTIFICATION_ID)

    private fun post(context: Context) {
        val notifications = NotificationManagerCompat.from(context)
        if (!notifications.areNotificationsEnabled()) return
        if (Build.VERSION.SDK_INT >= 26) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            manager.createNotificationChannel(NotificationChannel(CHANNEL_ID, "Transcripción en el teléfono",
                NotificationManager.IMPORTANCE_LOW).apply {
                description = "Avisa cuando hay que abrir Hall-e para terminar una transcripción"
            })
            if (manager.getNotificationChannel(CHANNEL_ID)?.importance == NotificationManager.IMPORTANCE_NONE) return
        }
        val open = PendingIntent.getActivity(context, 0,
            Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle("Abre Hall-e para terminar la transcripción")
            .setContentText("Tu grabación está guardada. El teléfono termina el texto con la app en pantalla.")
            .setStyle(NotificationCompat.BigTextStyle()
                .bigText("Tu grabación está guardada. El teléfono termina el texto con la app en pantalla."))
            .setContentIntent(open).setAutoCancel(true).setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW).build()
        runCatching { notifications.notify(NOTIFICATION_ID, notification) }
    }
}
