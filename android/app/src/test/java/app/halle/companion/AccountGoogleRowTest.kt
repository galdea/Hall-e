package app.halle.companion

import android.app.DatePickerDialog
import android.content.DialogInterface
import android.content.Intent
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowDialog
import java.time.LocalDate
import java.time.ZoneId

@Implements(className = "app.halle.companion.AccountSessions", isInAndroidSdk = false)
internal class PrivateAgendaSessionsShadow {
    @Implementation
    fun current() = AccountSession("https://fixture.invalid", "test-user", "test-token", Long.MAX_VALUE)

    // A pending browser flow prevents the real periodic network sync during this UI test.
    @Implementation
    fun browserPending() = JSONObject()
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [PrivateAgendaSessionsShadow::class])
class AccountGoogleRowTest {
    private fun views(root: View): List<View> = buildList {
        add(root)
        if (root is ViewGroup) for (index in 0 until root.childCount) addAll(views(root.getChildAt(index)))
    }

    private val row = "Nuevo evento de Google"
    private fun button(activity: AccountCalendarActivity, label: String) =
        views(activity.window.decorView).filterIsInstance<Button>().single { it.text == label }

    private fun choose(activity: AccountCalendarActivity, date: LocalDate) {
        button(activity, "Cambiar fecha").performClick()
        val dialog = ShadowDialog.getLatestDialog() as DatePickerDialog
        dialog.updateDate(date.year, date.monthValue - 1, date.dayOfMonth)
        dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(android.os.Looper.getMainLooper()).idle()
    }

    @Test fun datePickerRevealsTheEditorAmongMeetingsAndOnEmptyDays() {
        val app = RuntimeEnvironment.getApplication()
        val day = LocalDate.of(2027, 2, 5)
        val start = day.atTime(10, 0).atZone(ZoneId.systemDefault()).toInstant()
        AccountCalendar(app, PrivateAgendaSessionsShadow().current()).stage(
            "9cdec94e-a752-4e68-92be-e56e57cba777", "Reunión de prueba", start, start.plusSeconds(3600), 0, false)
        val initial = Intent(app, AccountCalendarActivity::class.java)
            .putExtra(AccountCalendarActivity.EXTRA_DAY, day.toString())
        val controller = Robolectric.buildActivity(AccountCalendarActivity::class.java, initial).setup()
        val activity = controller.get()
        assertFalse(views(activity.window.decorView).filterIsInstance<Button>().any { it.text == row })

        choose(activity, day)
        val texts = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
        assertTrue(texts.indexOf(row) > texts.indexOf("Ver todas las fechas"))
        assertTrue(texts.indexOf(row) < texts.indexOf("Reunión de prueba"))
        button(activity, row).performClick()
        val editor = shadowOf(activity).nextStartedActivity
        assertEquals(GoogleEventActivity::class.java.name, editor.component?.className)
        assertEquals(day.toString(), editor.getStringExtra("day"))

        val emptyDay = day.plusDays(1)
        choose(activity, emptyDay)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.startsWith("No hay reuniones") })
        button(activity, row).performClick()
        assertEquals(emptyDay.toString(), shadowOf(activity).nextStartedActivity.getStringExtra("day"))
        button(activity, "Ver todas las fechas").performClick()
        assertFalse(views(activity.window.decorView).filterIsInstance<Button>().any { it.text == row })
        controller.pause().stop().destroy()
    }

    @Test fun explicitlySelectedOrbitaDateOpensSameDayFromPrivateAgenda() {
        val app = RuntimeEnvironment.getApplication()
        val fromOrbita = Intent(app, AccountCalendarActivity::class.java)
            .putExtra(AccountCalendarActivity.EXTRA_DAY, "2027-02-14")
            .putExtra(AccountCalendarActivity.EXTRA_SELECTED_DAY, true)
        val controller = Robolectric.buildActivity(AccountCalendarActivity::class.java, fromOrbita).setup()
        val activity = controller.get()
        button(activity, row).performClick()
        assertEquals("2027-02-14", shadowOf(activity).nextStartedActivity.getStringExtra("day"))
        controller.pause().stop().destroy()
    }

    @Test fun createPrivateMeetingOnSelectedDayKeepsFieldsAndBlocksAnOccupiedSlot() {
        val app = RuntimeEnvironment.getApplication()
        val session = PrivateAgendaSessionsShadow().current()
        val day = LocalDate.parse("2027-02-14")
        val from = day.atTime(9, 0).atZone(ZoneId.systemDefault()).toInstant()
        val cal = AccountCalendar(app, session)
        cal.stage("8eb91ac1-2dcb-4e85-8ad4-c8161409eec8", "Reserved", from, from.plusSeconds(3600), 0, false)
        val target = Intent(app, AccountCalendarActivity::class.java)
            .putExtra(AccountCalendarActivity.EXTRA_NEW_MEETING, true).putExtra(AccountCalendarActivity.EXTRA_DAY, day.toString())
        val ctrl = Robolectric.buildActivity(AccountCalendarActivity::class.java, target).setup()
        shadowOf(android.os.Looper.getMainLooper()).idle()
        val editor = ShadowDialog.getLatestDialog() as android.app.AlertDialog
        val inputs = views(editor.window!!.decorView).filterIsInstance<android.widget.EditText>()
        inputs[0].setText("Keep this draft")
        assertTrue(inputs[1].text.startsWith(day.toString()))
        inputs[1].setText("2027-02-14 09:15"); inputs[2].setText("2027-02-14 09:30")
        inputs[3].setText("https://meet.example.test/private")
        editor.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        assertTrue(editor.isShowing)
        assertTrue(inputs[1].error.toString().contains("ocupado"))
        assertEquals("Keep this draft", inputs[0].text.toString())
        assertEquals(1, cal.mutationIds().size)
        editor.dismiss(); ctrl.pause().stop().destroy()
    }

    @Test
    @Config(qualifiers = "es-rCL")
    fun spanishEditorExplainsOrganizerAndInvalidGuests() {
        val app = RuntimeEnvironment.getApplication()
        val day = LocalDate.of(2027, 2, 14)
        val controller = Robolectric.buildActivity(GoogleEventActivity::class.java, GoogleEventActivity.intent(app, day)).setup()
        val editor = controller.get()
        val labels = views(editor.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
        assertTrue("Nuevo evento de Google" in labels && "Elegir cuenta de Google" in labels)
        val fields = EventFields("Reunión", day, day, java.time.LocalTime.of(9, 0), java.time.LocalTime.of(10, 0),
            "UTC", false, "", "correo sin dominio")
        val error = assertThrows(EventFieldError::class.java) { fields.payload() }
        assertEquals("Escribe una dirección de correo válida para cada invitado.", editor.getString(error.textRes))
        controller.pause().stop().destroy()
    }
}
