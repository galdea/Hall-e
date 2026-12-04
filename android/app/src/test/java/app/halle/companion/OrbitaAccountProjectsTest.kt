package app.halle.companion

import android.app.Activity
import android.os.Looper
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode

import java.util.ArrayDeque
import java.util.concurrent.Executor

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
@LooperMode(LooperMode.Mode.PAUSED)
class OrbitaAccountProjectsTest {
    @Test fun theRecordScreensProjectBelongsToTheAccountAndLeavesThePhoneLabelAlone() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val sessions = AccountSessions(activity, { it.toByteArray() }, { String(it) })
        val a = AccountSession("https://a.example.test", "account", "mock-a", System.currentTimeMillis() + 600_000)
        val b = a.copy(origin = "https://b.example.test", token = "mock-b")
        sessions.save(a)
        val calendar = AccountCalendar(activity, a)
        val id = calendar.createRegistryProject("Shared")
        val meetings = MobileMeetingStore(activity, personalOwnerScope = a.scope)
        val recording = meetings.createDraft("Practice", projectName = "Private label").let {
            it.copy(status = MobileMeetingStatus.RECORDED, audioFileName = "${it.id}.m4a", durationMs = 15_000L)
        }
        // The chips offer exactly the account's own live projects, which is what the record screen resolves against.
        assertEquals(listOf("Shared"), calendar.assignableProjects().map { it.name })
        val chosen = calendar.assignableProjects().single { it.id == id }
        calendar.personalTranscriptions.selectProject(recording.id, chosen)
        calendar.personalTranscriptions.noteRecentProject(chosen)
        assertEquals(id, calendar.personalTranscriptions.selectedProject(recording.id)?.id)
        assertEquals(listOf(id.toString()), calendar.personalTranscriptions.recentProjects())
        assertTrue(calendar.enqueuePersonalRecording(recording, "deepgram"))
        val mutation = calendar.pending(personalMeetingID(recording.id))!!
        assertEquals(id.toString(), meetingRequest(mutation).getJSONObject("project").getString("id"))
        // The phone-only label is a separate thing and the account project never rewrites it.
        assertEquals("Private label", meetings.find(recording.id)?.projectName)

        sessions.save(b)
        val other = AccountCalendar(activity, b)
        other.createRegistryProject("Private label")
        assertNull(other.personalTranscriptions.selectedProject(recording.id))
        assertEquals(emptyList<String>(), other.personalTranscriptions.recentProjects())
        assertFalse(other.enqueuePersonalRecording(recording, "deepgram"))
        assertNull(other.pending(personalMeetingID(recording.id)))
    }

    @Test fun rowsNavigationAndLateRefreshAreBoundToTheLoginThatProducedThem() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val sessions = AccountSessions(activity, { it.toByteArray() }, { String(it) })
        val expires = System.currentTimeMillis() + 3600_000
        val a = AccountSession("https://a.example.test", "same-user", "fixture", expires)
        val b = a.copy(origin = "https://b.example.test")
        sessions.save(a)
        val aId = AccountCalendar(activity, a).createRegistryProject("Project A")
        val bId = AccountCalendar(activity, b).createRegistryProject("Project B")
        LocalStore(activity, a.scope).addProject("On the phone")
        val work = ArrayDeque<Runnable>()
        val messages = mutableListOf<JSONObject>()
        val refreshes = mutableListOf<(Exception?) -> Unit>()
        val host = OrbitaAccountProjects(activity, Executor { work.add(it) },
            { messages.add(it.getJSONObject("accountProjects")) }, sessions,
            { _, _, done -> refreshes.add(done) })
        fun runWorker() { Thread(work.removeFirst()).apply { start(); join() } }
        fun drain() {
            shadowOf(Looper.getMainLooper()).idle()
            while (work.isNotEmpty()) { runWorker(); shadowOf(Looper.getMainLooper()).idle() }
        }
        fun tap(list: JSONObject, id: String) = JSONObject().put("view", list.getInt("view"))
            .put("handle", list.getString("handle")).put("mode", "edit").put("id", id)

        try {
            host.visibility(true)
            host.open(1)
            drain()
            val first = messages.last()
            assertEquals(listOf("Project A"), first.getJSONArray("rows").objects().map { it.getString("name") })
            assertFalse(first.toString().contains("fixture"))
            host.manage(tap(first, aId.toString()))
            val launch = shadowOf(activity).nextStartedActivity
            assertEquals(aId.toString(), launch.getStringExtra(AccountCalendarActivity.EXTRA_PROJECT_ID))
            assertEquals(sessions.activeStamp(), launch.getStringExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP))

            refreshes.single()(null)
            runWorker() // A's cached result has been read and is waiting for the main thread.
            messages.clear()
            sessions.save(b)
            host.manage(tap(first, aId.toString()))
            assertNull(shadowOf(activity).nextStartedActivity)
            drain()
            assertFalse(messages.any { it.toString().contains("Project A") })
            val second = messages.last()
            assertEquals(listOf("Project B"), second.getJSONArray("rows").objects().map { it.getString("name") })
            host.manage(tap(second, aId.toString()))
            assertNull(shadowOf(activity).nextStartedActivity)
            host.manage(tap(second, bId.toString()))
            assertEquals(b.scope, shadowOf(activity).nextStartedActivity.getStringExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE))

            sessions.logout(b, false)
            drain()
            assertEquals("signedOut", messages.last().getString("state"))
            assertFalse(messages.last().has("rows"))
        } finally { host.close() }
    }
}
