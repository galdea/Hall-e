package app.halle.companion

import android.content.Context
import android.content.res.Configuration
import android.os.LocaleList
import java.util.Locale

/**
 * Imba-Context's phone screens are written in Spanish, in code: Orbita's text, the account screens and
 * every dialog are Spanish literals. The string resources that carry an English translation are a
 * head start on translating the rest, not a second language the app can be read in today — on a
 * phone set to English they put English headings and buttons between Spanish sentences.
 *
 * Until all of the app's text is translated, every screen this app owns renders in Spanish whatever
 * language the phone is in: the same resources, the same formatters and the same system dialogs it
 * opens, the date and time pickers among them. The phone's own language is not touched, and the
 * `values-en` resources stay where they are for when the rest follows them.
 */
internal val UI_LOCALE: Locale = Locale.forLanguageTag("es-CL")

/**
 * The language the phone itself is set to, which the app's Spanish screens do not change. Anything
 * about the user's speech (the default transcription language) follows this, never [UI_LOCALE] and
 * never the process default that [spanishContext] pins.
 */
internal val deviceLocale: Locale
    // Plain JVM unit tests have no system resources; there the process default is still the phone's.
    get() = runCatching { android.content.res.Resources.getSystem().configuration.locales.get(0) }.getOrNull()
        ?: Locale.getDefault()

/** The base context of a screen, pinned to [UI_LOCALE]. Activities apply it in attachBaseContext. */
internal fun spanishContext(base: Context): Context {
    // System dialogs such as DatePickerDialog build their header and day descriptions from the
    // process default locale, not from the context's configuration.
    if (Locale.getDefault() != UI_LOCALE) Locale.setDefault(UI_LOCALE)
    val configuration = Configuration(base.resources.configuration)
    configuration.setLocales(LocaleList(UI_LOCALE))
    return base.createConfigurationContext(configuration)
}
