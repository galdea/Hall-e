package app.halle.companion

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ReminderOwnerTest {
    private val app get() = RuntimeEnvironment.getApplication()

    @Test fun localDraftReminderRequiresItsActualOwnerTimesAndCurrentGeneration() {
        val session = FixtureSignedInMainActivity.seed(app)
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        val owner = ReminderScheduler.owner(app, sessions)!!
        val from = System.currentTimeMillis() + 1000
        val to = from + 60_000
        val local = MobileMeetingStore(app, personalOwnerScope = session.scope).createDraft("Fixture", scheduledStartAtMs=from, scheduledEndAtMs=to)
        val event = ReminderPlanner.localScheduledDrafts(listOf(local)).single()
        val request = Intent().putExtra(ReminderScheduler.EXTRA_OWNER, owner.key)
            .putExtra(MeetingAlertReceiver.EXTRA_LOCAL_MEETING_ID, local.id)
            .putExtra(MeetingAlertReceiver.EXTRA_OCCURRENCE, event.occurrenceId)
            .putExtra(MeetingAlertReceiver.EXTRA_BEGIN, from).putExtra(MeetingAlertReceiver.EXTRA_END, to)
        assertEquals(event, ReminderScheduler.occurrence(app, request, owner))
        assertNull(ReminderScheduler.occurrence(app, Intent(request).putExtra(MeetingAlertReceiver.EXTRA_END, to + 60_000), owner))
        LinkedGoogleCalendars(app, session.scope).recordRoster(listOf("reader@example.test"))
        assertNull(ReminderScheduler.authorized(app, request, sessions))
        assertNull(ReminderScheduler.occurrence(app, request, owner))
        sessions.save(session.copy(userId="other-owner",token="other-token"))
        assertNull(ReminderScheduler.authorized(app, request, sessions))
        assertNull(ReminderScheduler.occurrence(app, request, owner))
    }

    @Test fun joinUsesGuardedAppIntentAndLogoutRetractsOnlyCalendarNotifications() {
        val signed = FixtureSignedInMainActivity.seed(app)
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        val owner = ReminderScheduler.owner(app, sessions)!!
        val now = System.currentTimeMillis()
        val event = MeetingOccurrence(4, 8, now, now+300_000,"Fixture meeting",null,false,false,false,
            "https://meet.example.test/synthetic","Fixture calendar")
        val request = Intent().putExtra(ReminderScheduler.EXTRA_OWNER,owner.key)
            .putExtra(MeetingAlertReceiver.EXTRA_OCCURRENCE,event.occurrenceId)
            .putExtra(MeetingAlertReceiver.EXTRA_BEGIN,event.beginMillis).putExtra(MeetingAlertReceiver.EXTRA_END,event.endMillis)
        val receiver = object : MeetingAlertReceiver() {
            override fun sessions(context: Context) = FixtureSignedInMainActivity.testSessions(context)
            override fun lookup(context: Context, intent: Intent, owner: ReminderOwner) = event
        }
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = app.getSystemService(NotificationManager::class.java)
        shadowOf(manager).setNotificationsEnabled(true)
        val recordingChannel = "synthetic-recording"
        manager.createNotificationChannel(NotificationChannel(recordingChannel,"Grabación",NotificationManager.IMPORTANCE_LOW))
        manager.notify(17,Notification.Builder(app,recordingChannel).setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle("Grabación en curso").build())
        receiver.onReceive(app,request)
        val posted = manager.activeNotifications.single { it.notification.channelId == MeetingAlertReceiver.CHANNEL_ID }
        val join = posted.notification.actions.single { it.title == "Unirse" }.actionIntent
        val guarded = shadowOf(join).savedIntent
        assertEquals(MainActivity::class.java.name, guarded.component?.className)
        assertEquals(ReminderScheduler.ACTION_JOIN, guarded.action)
        assertFalse(guarded.hasExtra(MeetingAlertReceiver.EXTRA_URL))
        assertFalse(guarded.hasExtra(MeetingAlertReceiver.EXTRA_TITLE))
        assertEquals(owner, ReminderScheduler.authorized(app,guarded,sessions))
        assertTrue(sessions.logout(signed,false))
        assertNull(ReminderScheduler.authorized(app, guarded,sessions))
        assertEquals(listOf(recordingChannel),manager.activeNotifications.map { it.notification.channelId })
        receiver.onReceive(app, request)
        assertEquals(1,manager.activeNotifications.size)
    }
}
