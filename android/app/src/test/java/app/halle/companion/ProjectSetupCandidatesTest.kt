package app.halle.companion

import android.app.AlertDialog
import android.content.Intent
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Robolectric
import org.robolectric.shadows.ShadowAlertDialog
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ProjectSetupCandidatesTest {
    @Test fun suggestionsUseCachedMeetingMetadataAndSearchCanFindOthers() {
        val meetings = listOf(
            JSONObject().put("title", "Reunión Arriela")
                .put("attendees", JSONArray().put(JSONObject().put("email", "Ana@arriela.cl"))),
            JSONObject().put("title", "Otro proyecto")
                .put("participants", JSONArray().put("Beto <beto@example.test>")),
        )
        assertEquals(listOf("ana@arriela.cl"), ProjectSetupCandidates.people(meetings, "Arriela"))
        assertTrue(ProjectSetupCandidates.people(meetings, "Riela").isEmpty())
        assertEquals(listOf("beto@example.test"), ProjectSetupCandidates.people(meetings, "Riela", "beto"))
        assertTrue(ProjectSetupCandidates.people(meetings, "").isEmpty())
    }

    @Test fun projectCreationShowsSelectableCachedPeopleWithoutInviting() {
        val app = RuntimeEnvironment.getApplication()
        val session = FixtureSignedInMainActivity.seed(app)
        val calendar = AccountCalendar(app, session)
        val meeting = JSONObject().put("id", java.util.UUID.randomUUID().toString())
            .put("title", "Arriela planificación")
            .put("startAt", "2026-12-11T10:00:00Z").put("endAt", "2026-12-11T11:00:00Z")
            .put("recordings", JSONArray()).put("attendees", JSONArray().put(JSONObject().put("email", "ana@arriela.cl")))
        assertTrue(calendar.calendarStorage.commit(mapOf("snapshot" to JSONArray().put(meeting).toString())))
        val intent = Intent(app, FixtureHallELoginActivity::class.java)
            .putExtra(AccountCalendarActivity.EXTRA_PROJECTS, true)
            .putExtra(AccountCalendarActivity.EXTRA_NEW_PROJECT, true)
        val controller = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
        fun views(view: View): List<View> = listOf(view) + if (view is ViewGroup) (0 until view.childCount).flatMap { views(view.getChildAt(it)) } else emptyList()
        try {
            val create = ShadowAlertDialog.getLatestAlertDialog()
            views(create.window!!.decorView).filterIsInstance<EditText>().first().setText("Arriela")
            views(create.window!!.decorView).filterIsInstance<Button>().single { it.text == "Elegir personas de mis reuniones…" }.performClick()
            val picker = ShadowAlertDialog.getLatestAlertDialog()
            val checkbox = views(picker.window!!.decorView).filterIsInstance<CheckBox>().single { it.text == "ana@arriela.cl" }
            assertFalse(checkbox.isChecked)
            checkbox.performClick()
            assertTrue(checkbox.isChecked)
            picker.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
            create.getButton(AlertDialog.BUTTON_NEGATIVE).performClick()
            assertTrue(calendar.projectSummary().objects().isEmpty())
        } finally { controller.pause().stop().destroy() }
    }

    @Test fun explicitChoicesAndInvitationReceiptsStayInTheirAccount() {
        val app = RuntimeEnvironment.getApplication()
        val a = LocalStore(app, "test-setup-a")
        val b = LocalStore(app, "test-setup-b")
        a.saveProjectSetupPeople("project", setOf("Ana@Example.test"))
        assertEquals(setOf("ana@example.test"), a.projectSetupPeople("project"))
        assertTrue(b.projectSetupPeople("project").isEmpty())
        assertTrue(a.projectSetupInvited("project").isEmpty())
        a.markProjectSetupInvited("project", "ANA@example.test")
        assertEquals(setOf("ana@example.test"), a.projectSetupInvited("project"))
        assertTrue(b.projectSetupInvited("project").isEmpty())
        assertTrue(a.projectSetupPeople("other").isEmpty())
    }
}
