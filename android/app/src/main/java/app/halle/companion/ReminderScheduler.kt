package app.halle.companion

import android.app.AlarmManager
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.core.app.NotificationManagerCompat

internal data class ReminderOwner(val scope: String, val stamp: String, val generation: Long) {
    val key get() = "$scope:$stamp:$generation"
    fun current(context: Context) = AccountSessions(context).activeStamp() == stamp &&
        LinkedGoogleCalendars(context, scope).generation() == generation
}

object ReminderScheduler {
    const val ACTION_OPEN = "app.halle.companion.reminder.OPEN"
    const val ACTION_JOIN = "app.halle.companion.reminder.JOIN"
    internal const val EXTRA_OWNER = "reminderOwner"
    private val deliveryLock = Any()
    private fun prefs(context: Context) = context.getSharedPreferences("reminder-owner", Context.MODE_PRIVATE)

    internal fun owner(context: Context, sessions: AccountSessions = AccountSessions(context)): ReminderOwner? {
        val stamp = sessions.activeStamp() ?: return null
        val session = OrbitaLogin(context, sessions).state().identity ?: return null
        return ReminderOwner(session.scope, stamp, LinkedGoogleCalendars(context, session.scope).generation())
            .takeIf { it.current(context) }
    }

    internal fun authorized(context: Context, intent: Intent, sessions: AccountSessions = AccountSessions(context)): ReminderOwner? =
        owner(context, sessions)?.takeIf { it.key == intent.getStringExtra(EXTRA_OWNER) }

    /** Atomic with logout's cleanup, without holding the session lock during notification or alarm operations. */
    internal fun ifCurrent(context: Context, owner: ReminderOwner, action: () -> Unit) = synchronized(deliveryLock) {
        if (owner.current(context)) action()
    }

    internal fun clearLinkedOwner(context: Context, scope: String) = synchronized(deliveryLock) {
        if (prefs(context).getString("owner", null)?.startsWith("$scope:") == true) clearOwner(context)
    }

    fun clearOwner(context: Context) = synchronized(deliveryLock) {
        val store = LocalStore(context, ownerScope = null)
        val state = prefs(context)
        val scheduled = store.scheduledOccurrenceIds + state.getStringSet("snoozed", emptySet()).orEmpty()
        scheduled.forEach { cancel(context, it) }
        val manager = context.getSystemService(NotificationManager::class.java)
        // Older releases posted raw URL PendingIntents. Cancel those tokens along with their notifications.
        manager?.activeNotifications?.filter { it.notification.channelId == MeetingAlertReceiver.CHANNEL_ID }?.forEach { old ->
            old.notification.contentIntent?.cancel()
            old.notification.actions?.forEach { it.actionIntent?.cancel() }
            manager.cancel(old.tag, old.id)
        }
        store.scheduledOccurrenceIds = emptySet()
        store.deliveredOccurrenceIds = emptySet()
        state.edit().clear().apply()
    }

    fun refresh(context: Context) {
        val store = LocalStore(context)
        val owner = owner(context)
        if (owner == null || BuildConfig.DEBUG && store.previewActive) { clearOwner(context); return }
        ifCurrent(context, owner) {
            if (prefs(context).getString("owner", null) != owner.key) {
                clearOwner(context)
                prefs(context).edit().putString("owner", owner.key).apply()
            }
        }
        val notifications = NotificationManagerCompat.from(context)
        val manager = context.getSystemService(NotificationManager::class.java)
        if (!notifications.areNotificationsEnabled() ||
            manager?.getNotificationChannel(MeetingAlertReceiver.CHANNEL_ID)?.importance == NotificationManager.IMPORTANCE_NONE) {
            ifCurrent(context, owner) { clearOwner(context) }
            return
        }
        val repository = CalendarRepository(context, store)
        val now = System.currentTimeMillis()
        val calendarEvents = if (repository.hasPermission()) {
            repository.events(now, now + 30L * 24 * 60 * 60 * 1000).filterNot { store.occurrenceHidden(it.occurrenceId) }
        } else emptyList()
        val localEvents = ReminderPlanner.excludeCalendarDuplicates(
            ReminderPlanner.localScheduledDrafts(MobileMeetingStore(context, personalOwnerScope = owner.scope).list()), calendarEvents,
        )
        val planned = ReminderPlanner.eligible(calendarEvents + localEvents, store.alertMinutes, now, store.deliveredOccurrenceIds)
        ifCurrent(context, owner) {
            val nextIds = planned.map { it.first.occurrenceId }.toSet()
            (store.scheduledOccurrenceIds - nextIds).forEach { cancel(context, it) }
            planned.forEach { (event, fireAt) -> schedule(context, event, owner, fireAt, snooze = false) }
            store.scheduledOccurrenceIds = nextIds
        }
    }

    private fun alarmIntent(context: Context, id: String, snooze: Boolean): Intent {
        val path = if (snooze) "snooze-alarm" else "meeting"
        return Intent(context, MeetingAlertReceiver::class.java).setData(Uri.parse("halle://$path/${Uri.encode(id)}"))
    }

    private fun schedule(context: Context, event: MeetingOccurrence, owner: ReminderOwner, fireAt: Long, snooze: Boolean) {
        val manager = context.getSystemService(AlarmManager::class.java) ?: return
        val intent = alarmIntent(context, event.occurrenceId, snooze)
            .putExtra(EXTRA_OWNER, owner.key)
            .putExtra(MeetingAlertReceiver.EXTRA_OCCURRENCE, event.occurrenceId)
            .putExtra(MeetingAlertReceiver.EXTRA_LOCAL_MEETING_ID, event.localMeetingId)
            .putExtra(MeetingAlertReceiver.EXTRA_BEGIN, event.beginMillis)
            .putExtra(MeetingAlertReceiver.EXTRA_END, event.endMillis)
            .putExtra(MeetingAlertReceiver.EXTRA_SNOOZE, snooze)
        if (snooze) intent.putExtra(MeetingAlertReceiver.EXTRA_SNOOZE_FIRE_AT, fireAt)
        val pending = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        if (manager.canScheduleExactAlarms()) manager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, fireAt, pending)
        else manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, fireAt, pending)
    }

    private fun cancel(context: Context, id: String) {
        for (snooze in listOf(false, true)) {
            val pending = PendingIntent.getBroadcast(context, 0, alarmIntent(context, id, snooze),
                PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE) ?: continue
            context.getSystemService(AlarmManager::class.java)?.cancel(pending)
            pending.cancel()
        }
    }

    /** Reread the occurrence for every delivery or tap. Its title and URL never travel in alarm/action intents. */
    internal fun occurrence(context: Context, intent: Intent, owner: ReminderOwner): MeetingOccurrence? {
        if (intent.getStringExtra(EXTRA_OWNER) != owner.key || !owner.current(context)) return null
        val id = intent.getStringExtra(MeetingAlertReceiver.EXTRA_OCCURRENCE) ?: return null
        val begin = intent.getLongExtra(MeetingAlertReceiver.EXTRA_BEGIN, 0)
        val end = intent.getLongExtra(MeetingAlertReceiver.EXTRA_END, 0)
        val now = System.currentTimeMillis()
        if (end <= begin || end <= now) return null
        val store = LocalStore(context)
        if (BuildConfig.DEBUG && store.previewActive || store.occurrenceHidden(id)) return null
        val localId = intent.getStringExtra(MeetingAlertReceiver.EXTRA_LOCAL_MEETING_ID)
        val row = if (localId != null) {
            val local = MobileMeetingStore(context, personalOwnerScope = owner.scope).find(localId)
            ReminderPlanner.localScheduledDrafts(listOfNotNull(local)).firstOrNull()
        } else {
            val repository = CalendarRepository(context, store)
            if (!repository.hasPermission()) return null
            runCatching { repository.events(begin, end).firstOrNull { it.occurrenceId == id } }.getOrNull()
        }
        return row?.takeIf { it.beginMillis == begin && it.endMillis == end && ReminderPlanner.shouldDeliver(it, id, now) && owner.current(context) }
    }

    fun snooze(context: Context, intent: Intent): Boolean {
        val owner = authorized(context, intent) ?: return false
        val event = occurrence(context, intent, owner)?.takeIf { it.localMeetingId == null } ?: return false
        val fireAt = ReminderPlanner.snoozeAt(System.currentTimeMillis(), event.endMillis) ?: return false
        return synchronized(deliveryLock) {
            if (!owner.current(context)) return@synchronized false
            val state = prefs(context)
            state.edit().putStringSet("snoozed", state.getStringSet("snoozed", emptySet()).orEmpty() + event.occurrenceId).apply()
            schedule(context, event, owner, fireAt, snooze = true)
            true
        }
    }
}
