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

    @Test fun transcriptLibraryReadsHistoricalMacAndPhoneTextOfflineAndClosesOnOwnerChange() {
        val app = RuntimeEnvironment.getApplication()
        val owner = PrivateAgendaSessionsShadow().current()
        val active = app.getSharedPreferences("account-sessions-v1", android.content.Context.MODE_PRIVATE)
        active.edit().putString("active", "fake generation 1").commit()
        val stamp = AccountSessions(app).activeStamp()!!
        val macId = "16240e60-11fa-4aa2-8227-100000000001"
        val phoneId = "16240e60-11fa-4aa2-8227-100000000002"
        val emptyId = "16240e60-11fa-4aa2-8227-100000000003"
        val macText = "a".repeat(15_999) + "🌱 fin de la reunión del Mac"
        fun digest(value: String) = java.security.MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).hex()
        fun item(id: String, title: String, start: String, recording: JSONObject) = JSONObject().put("id", id)
            .put("title", title).put("startAt", start).put("recordings", org.json.JSONArray().put(recording.put("id", id)))
        val snapshot = org.json.JSONArray()
            .put(item(macId, "Archivo histórico", "2018-03-04T12:00:00Z", JSONObject().put("source", "mac-archive")
                .put("sha256", digest(macText)).put("transcriptAvailable", true).put("transcriptBytes", macText.toByteArray().size)))
            .put(item(phoneId, "Grabación del teléfono", "2026-06-04T13:00:00Z", JSONObject().put("transcript", "Texto del teléfono")))
            .put(item(emptyId, "Solo audio", "2025-01-01T12:00:00Z", JSONObject()))
        app.getSharedPreferences("private-calendar-${owner.scope}", android.content.Context.MODE_PRIVATE)
            .edit().putString("snapshot", snapshot.toString()).commit()
        AccountCalendar(app, owner).loadTranscript(macId, macId) { path ->
            assertEquals("/meetings/$macId/recordings/$macId/transcript", path)
            macText
        }
        val intent = Intent(app, AccountCalendarActivity::class.java).putExtra(AccountCalendarActivity.EXTRA_TRANSCRIPTS, true)
            .putExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE, owner.scope).putExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP, stamp)
        val controller = Robolectric.buildActivity(AccountCalendarActivity::class.java, intent).setup()
        val screen = controller.get()
        fun texts() = views(screen.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
        fun open(title: String) = views(screen.window.decorView).single { it.contentDescription?.startsWith("$title,") == true }.performClick()
        assertTrue("Solo audio" !in texts())
        assertTrue("Texto del teléfono" !in texts())
        open("Archivo histórico")
        assertTrue("a".repeat(15_999) in texts())
        button(screen, "Página siguiente").performClick()
        assertTrue("🌱 fin de la reunión del Mac" in texts())
        val revised = macText.replace("del Mac", "del Sur")
        snapshot.getJSONObject(0).getJSONArray("recordings").getJSONObject(0).put("sha256", digest(revised))
        app.getSharedPreferences("private-calendar-${owner.scope}", android.content.Context.MODE_PRIVATE)
            .edit().putString("snapshot", snapshot.toString()).commit()
        assertEquals(revised, AccountCalendar(app, owner).loadTranscript(macId, macId) { revised })
        controller.pause().resume()
        assertTrue("🌱 fin de la reunión del Sur" in texts())
        assertTrue("🌱 fin de la reunión del Mac" !in texts())
        button(screen, "← Transcripciones").performClick()
        open("Grabación del teléfono")
        assertTrue("Texto del teléfono" in texts())
        active.edit().putString("active", "fake generation 2").commit()
        shadowOf(android.os.Looper.getMainLooper()).idle()
        assertTrue(screen.isFinishing)
        assertTrue("Texto del teléfono" !in texts())
        controller.pause().stop().destroy()
    }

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

    @Test fun createPrivateMeetingKeepsDraftAndRequiresExplicitAcceptanceOfAnOccupiedSlot() {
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
        val warning = ShadowDialog.getLatestDialog() as android.app.AlertDialog
        assertNotSame(editor, warning)
        assertEquals("Reservar de todos modos", warning.getButton(DialogInterface.BUTTON_POSITIVE).text.toString())
        assertEquals(1, cal.mutationIds().size)
        warning.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        shadowOf(android.os.Looper.getMainLooper()).idle()
        assertTrue(editor.isShowing)
        assertEquals("Keep this draft", inputs[0].text.toString())
        assertEquals(1, cal.mutationIds().size)
        editor.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        val confirmation = ShadowDialog.getLatestDialog() as android.app.AlertDialog
        confirmation.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(android.os.Looper.getMainLooper()).idle()
        assertEquals(2, cal.mutationIds().size)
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
