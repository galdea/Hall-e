package app.halle.companion

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

open class MeetingAlertReceiver : BroadcastReceiver() {
    internal open fun sessions(context: Context) = AccountSessions(context)
    internal open fun lookup(context: Context, intent: Intent, owner: ReminderOwner) = ReminderScheduler.occurrence(context, intent, owner)

    override fun onReceive(context: Context, intent: Intent) {
        val owner = ReminderScheduler.authorized(context, intent, sessions(context)) ?: return
        val meeting = lookup(context, intent, owner) ?: return
        val occurrence = meeting.occurrenceId
        val localMeetingId = meeting.localMeetingId
        val isSnooze = intent.getBooleanExtra(EXTRA_SNOOZE, false)
        if (isSnooze && localMeetingId != null) return
        val delivery = if (isSnooze) "$occurrence#snooze#${intent.getLongExtra(EXTRA_SNOOZE_FIRE_AT, 0)}" else occurrence
        val deliveryKey = "${owner.stamp}:$delivery"
        val store = LocalStore(context)
        createChannel(context)
        val notificationManager = NotificationManagerCompat.from(context)
        if (!notificationManager.areNotificationsEnabled()) return
        if (Build.VERSION.SDK_INT >= 26) {
            val channel = context.getSystemService(NotificationManager::class.java)?.getNotificationChannel(CHANNEL_ID)
            if (channel == null || channel.importance == NotificationManager.IMPORTANCE_NONE) return
        }
        fun route(action: String) = Uri.parse("halle://reminder/$action/${owner.stamp}/${owner.generation}/${Uri.encode(occurrence)}")
        fun open(action: String): PendingIntent = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java)
            .setAction(action).setData(route(action)).putExtras(intent), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val builder = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle("Próxima reunión · ${meeting.title}")
            .setContentText(if (localMeetingId == null) "Tu recordatorio de calendario está listo." else "Tu reunión local está por comenzar.")
            .setStyle(NotificationCompat.BigTextStyle().bigText(meeting.title))
            .setContentIntent(open(ReminderScheduler.ACTION_OPEN)).setAutoCancel(true).setPriority(NotificationCompat.PRIORITY_HIGH)
        if (localMeetingId == null) {
            val snooze = PendingIntent.getBroadcast(context, 0, Intent(context, SnoozeReceiver::class.java)
                .setData(route("snooze")).putExtras(intent), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            builder.addAction(android.R.drawable.ic_media_pause, "Posponer 5 min", snooze)
        }
        if (meeting.meetingUrl != null)
            builder.addAction(android.R.drawable.ic_menu_view, "Unirse", open(ReminderScheduler.ACTION_JOIN))
        ReminderScheduler.ifCurrent(context, owner) {
            if (store.claimDelivery(deliveryKey)) {
                try {
                    notificationManager.notify(owner.stamp, occurrence.hashCode(), builder.build())
                    if (!isSnooze) store.deliveredOccurrenceIds = store.deliveredOccurrenceIds + occurrence
                } catch (_: SecurityException) {
                    store.releaseDelivery(deliveryKey)
                }
            }
        }

    }

    private fun createChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= 26) context.getSystemService(NotificationManager::class.java)
            ?.createNotificationChannel(NotificationChannel(CHANNEL_ID, "Meeting reminders", NotificationManager.IMPORTANCE_HIGH)
                .apply { description = "Local reminders for selected calendar meetings" })
    }

    companion object {
        const val CHANNEL_ID = "meeting-reminders"
        const val EXTRA_OCCURRENCE = "occurrenceId"
        const val EXTRA_EVENT = "eventId"
        const val EXTRA_CALENDAR = "calendarId"
        const val EXTRA_BEGIN = "beginMillis"
        const val EXTRA_END = "endMillis"
        const val EXTRA_TITLE = "title"
        const val EXTRA_URL = "meetingUrl"
        const val EXTRA_SNOOZE = "snoozeDelivery"
        const val EXTRA_SNOOZE_FIRE_AT = "snoozeFireAt"
        const val EXTRA_LOCAL_MEETING_ID = "localMeetingId"
    }
}

class SnoozeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (ReminderScheduler.snooze(context, intent)) {
            val id = intent.getStringExtra(MeetingAlertReceiver.EXTRA_OCCURRENCE).orEmpty()
            ReminderScheduler.authorized(context, intent)?.let { owner ->
                NotificationManagerCompat.from(context).cancel(owner.stamp, id.hashCode())
            }
        }
    }
}

class CalendarRefreshReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        ReminderScheduler.refresh(context)
    }
}
