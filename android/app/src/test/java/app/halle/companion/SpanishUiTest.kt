package app.halle.companion

import org.robolectric.RuntimeEnvironment
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.Locale

/** The screens are Spanish on any phone; the user's speech still follows the phone's own language. */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "en-rUS")
class SpanishUiTest {
    private val original = Locale.getDefault()
    @After fun restore() = Locale.setDefault(original)

    @Test fun systemDialogsFollowSpanishButSpeechKeepsThePhoneLanguage() {
        Locale.setDefault(Locale.US)
        val context = spanishContext(RuntimeEnvironment.getApplication())
        assertEquals("es", context.resources.configuration.locales.get(0).language)
        // DatePickerDialog's header and day descriptions read the process default.
        assertEquals(UI_LOCALE, Locale.getDefault())
        // The default transcription language is the phone's, not the pinned screen language.
        assertEquals("en", deviceLocale.language)
    }

    @Test fun anUnverifiedMeetingTimeIsNotACommunicationFailure() {
        assertFalse(isOfflineFailure(ScheduleCheckUnavailable()))
    }
}
