package app.halle.companion

import android.app.AlertDialog
import android.content.Intent
import android.view.View
import android.view.ViewGroup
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
        assertTrue(ProjectSetupCandidates.people(meetings, "Iela").isEmpty())
        assertTrue(ProjectSetupCandidates.people(meetings, "Cordillera").isEmpty())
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
            val checkbox = views(create.window!!.decorView).filterIsInstance<CheckBox>().single { it.text.startsWith("ana@arriela.cl") }
            assertFalse(checkbox.isChecked)
            checkbox.performClick()
            assertTrue(checkbox.isChecked)
            create.getButton(AlertDialog.BUTTON_NEGATIVE).performClick()
            assertTrue(calendar.projectSummary().objects().isEmpty())
        } finally { controller.pause().stop().destroy() }
    }

    @Test fun strongEvidencePreselectsUntilPersonReviewBegins() {
        val app = RuntimeEnvironment.getApplication()
        FixtureSignedInMainActivity.seed(app)
        val controller = Robolectric.buildActivity(FixtureHallELoginActivity::class.java).setup()
        val meetings = (1..2).map { JSONObject().put("id", "$it").put("title", "Riela reunión")
            .put("attendees", JSONArray().put("ana@example.test")) }
        val selected = linkedSetOf<String>()
        var deliver: ((List<GmailProjectSuggestions.Person>) -> Unit)? = null
        val dialog = projectNameForm(controller.get(), OrbitaKit(controller.get()), null, "Riela", meetings, selected, true,
            isCurrent = { true }, save = { _, _ -> }, invite = { _, _ -> },
            gmailSearch = { _, callback -> deliver = callback }).show()
        fun views(view: View): List<View> = listOf(view) + if (view is ViewGroup) (0 until view.childCount).flatMap { views(view.getChildAt(it)) } else emptyList()
        try {
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
            assertFalse(dialog.getButton(AlertDialog.BUTTON_NEUTRAL).isEnabled)
            views(dialog.window!!.decorView).filterIsInstance<android.widget.Button>().single { it.text == "Buscar en Gmail" }.performClick()
            deliver!!(listOf(GmailProjectSuggestions.Person("ana@example.test", true)))
            assertEquals(setOf("ana@example.test"), selected)
            assertTrue(dialog.getButton(AlertDialog.BUTTON_NEUTRAL).isEnabled)
            views(dialog.window!!.decorView).filterIsInstance<CheckBox>().single().performClick()
            assertTrue(selected.isEmpty())
            deliver!!(listOf(GmailProjectSuggestions.Person("ana@example.test", true)))
            assertTrue(selected.isEmpty())
        } finally { dialog.dismiss(); controller.pause().stop().destroy() }
    }

    @Test fun suggestionsExcludeOwnerDeclinedAndUnrelatedAssignedMeetings() {
        val meeting = JSONObject().put("id", "one").put("title", "Plan Riela")
            .put("attendees", JSONArray().put(JSONObject().put("email", "owner@example.test"))
                .put(JSONObject().put("email", "ana@example.test"))
                .put(JSONObject().put("email", "declined@example.test").put("responseStatus", "declined")))
        val unrelated = JSONObject().put("id", "two").put("title", "Riela")
            .put("project", JSONObject().put("name", "Otro"))
            .put("attendees", JSONArray().put("other@example.test"))
        val rows = ProjectSetupCandidates.suggestions(listOf(meeting, meeting, unrelated), "Riela", excluded = setOf("OWNER@example.test"))
        assertEquals(listOf(ProjectSetupCandidates.Suggestion("ana@example.test", 1)), rows)
        assertTrue(ProjectSetupCandidates.people(listOf(meeting), "plan distinto").isEmpty())
    }

    @Test fun disconnectingGoogleForgetsProjectSuggestions() {
        val app = RuntimeEnvironment.getApplication()
        val owner = java.util.UUID.randomUUID().toString()
        val links = LinkedGoogleCalendars(app, owner)
        val gmail = GmailProjectSuggestions(app, owner)
        val email = "ana@example.test"
        links.link(email, emptyList(), listOf(email))
        app.getSharedPreferences("linked-google-calendars-$owner", 0).edit().putBoolean("suggestions:$email", true).commit()
        assertTrue(gmail.remembered(email))
        links.recordRoster(emptyList())
        links.link(email, emptyList(), listOf(email))
        assertFalse(gmail.remembered(email))
        links.clearOnDeletion()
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
