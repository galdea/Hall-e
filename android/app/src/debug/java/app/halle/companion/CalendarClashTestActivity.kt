package app.halle.companion

import android.app.Activity
import android.os.Bundle
import android.widget.TextView

/** Debug-only host, with no account, calendar, network, or clipboard initialization. */
class CalendarClashTestActivity : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        check(BuildConfig.STAGING) { "Calendar fixture requires a staging build" }
        setContentView(TextView(this).apply { text = "Prueba sintética de calendario" })
    }
}
