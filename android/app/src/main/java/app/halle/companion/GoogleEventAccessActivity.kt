package app.halle.companion

import android.accounts.Account
import android.accounts.AccountManager
import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Bundle
import android.util.Patterns
import android.widget.LinearLayout
import android.widget.ScrollView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.auth.api.identity.RevokeAccessRequest
import com.google.android.gms.common.api.Scope
import java.util.Locale

/** Invalidate an editor's grant when this phone disconnects the same organizer. Tokens stay in memory. */
internal class GoogleEventGrants(context: Context) {
    private val prefs = context.getSharedPreferences("google-event-access", Context.MODE_PRIVATE)

    fun observe(listener: SharedPreferences.OnSharedPreferenceChangeListener) =
        prefs.registerOnSharedPreferenceChangeListener(listener)
    fun stopObserving(listener: SharedPreferences.OnSharedPreferenceChangeListener) =
        prefs.unregisterOnSharedPreferenceChangeListener(listener)

    fun version(email: String) = prefs.getLong("version-" + email.lowercase(Locale.ROOT), 0L)
    fun disconnectPending(email: String) = prefs.getBoolean("revoking-" + email.lowercase(Locale.ROOT), false)

    fun beginDisconnect(email: String): Long = synchronized(lock) {
        val key = email.lowercase(Locale.ROOT)
        val version = version(key) + 1
        check(prefs.edit().putLong("version-" + key, version).putBoolean("revoking-" + key, true).commit())
        version
    }

    fun confirmDisconnect(email: String, attempt: Long) = synchronized(lock) {
        if (version(email) == attempt) {
            check(prefs.edit().remove("revoking-" + email.lowercase(Locale.ROOT)).commit())
        }
    }

    companion object {
        private val lock = Any()
        val scopes = listOf("https://www.googleapis.com/auth/calendar.calendarlist.readonly",
            "https://www.googleapis.com/auth/calendar.events")
    }
}

open class GoogleEventAccessActivity : Activity() {
    private val ui by lazy { OrbitaKit(this) }
    private val grants by lazy { GoogleEventGrants(this) }
    private var selected = ""
    private var working = false
    private var status = ""
    private var attemptVersion = 0L
    private val grantChanged = SharedPreferences.OnSharedPreferenceChangeListener { _, _ ->
        if (!working && attemptVersion != 0L && grants.version(selected) == attemptVersion && !grants.disconnectPending(selected)) {
            status = getString(R.string.google_access_success, selected)
            render()
        }
    }

    override fun onCreate(state: Bundle?) {
        setTheme(android.R.style.Theme_Material_NoActionBar)
        super.onCreate(state)
        selected = state?.getString("account").orEmpty()
        status = state?.getString("status").orEmpty()
        attemptVersion = state?.getLong("attempt") ?: 0L
        render()
        applyOrbitaWindow()
    }

    override fun onStart() {
        super.onStart()
        grants.observe(grantChanged)
        if (!working && attemptVersion != 0L && grants.version(selected) == attemptVersion && !grants.disconnectPending(selected)) {
            status = getString(R.string.google_access_success, selected); render()
        }
    }

    override fun onStop() { grants.stopObserving(grantChanged); super.onStop() }

    override fun onSaveInstanceState(out: Bundle) {
        super.onSaveInstanceState(out)
        out.putString("account", selected)
        out.putString("status", if (working) "" else status)
        out.putLong("attempt", attemptVersion)
    }

    private fun render() {
        val page = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(OrbitaColors.BG)
            val pad = ui.dp(20)
            setPadding(pad, pad, pad, pad)
            addView(ui.button(OrbitaButton.TEXT, getString(R.string.google_access_back)) { finish() })
            addView(ui.title(getString(R.string.google_access_title)))
            addView(ui.muted(getString(R.string.google_access_detail)))
            addView(ui.button(OrbitaButton.PRIMARY, getString(R.string.google_event_choose_account)) { chooseAccount() }
                .apply { isEnabled = !working })
            if (selected.isNotEmpty()) {
                addView(ui.heading(selected))
                addView(ui.button(OrbitaButton.SECONDARY, getString(R.string.google_access_disconnect)) { confirm() }
                    .apply { isEnabled = !working })
                if (!working && grants.disconnectPending(selected)) addView(ui.muted(getString(R.string.google_access_unconfirmed)))
            }
            if (status.isNotEmpty()) addView(ui.message(status))
        }
        val scroll = ScrollView(this).apply { isFillViewport = true; addView(page) }
        ViewCompat.setOnApplyWindowInsetsListener(scroll) { view, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars())
            view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            insets
        }
        setContentView(scroll)
    }

    private fun chooseAccount() {
        // Android's own chooser works even when Hall-e lacks permission to read the device calendar.
        val picker = AccountManager.newChooseAccountIntent(null, null, arrayOf("com.google"),
            getString(R.string.google_access_choose), null, null, null)
        runCatching { startActivityForResult(picker, CHOOSE) }.onFailure {
            status = getString(R.string.google_access_picker_error); render()
        }
    }

    override fun onActivityResult(code: Int, result: Int, data: Intent?) {
        super.onActivityResult(code, result, data)
        if (code != CHOOSE || result != RESULT_OK) return
        attemptVersion = 0L
        val name = data?.getStringExtra(AccountManager.KEY_ACCOUNT_NAME).orEmpty()
        if (data?.getStringExtra(AccountManager.KEY_ACCOUNT_TYPE) != "com.google" || !Patterns.EMAIL_ADDRESS.matcher(name).matches()) {
            selected = ""; status = getString(R.string.google_access_picker_error)
        } else { selected = name; status = "" }
        render()
    }

    private fun confirm() {
        val email = selected
        AlertDialog.Builder(this).setTitle(getString(R.string.google_access_confirm, email))
            .setMessage(getString(R.string.google_access_confirm_detail))
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(getString(R.string.google_access_disconnect)) { _, _ -> disconnect(email) }
            .create().apply { setOnShowListener { ui.styleDialog(this, danger = true) } }.show()
    }

    private fun disconnect(email: String) {
        if (working || email != selected || email.isBlank()) return
        val attempt = runCatching { grants.beginDisconnect(email) }.getOrElse {
            status = getString(R.string.google_event_no_storage); render(); return
        }
        attemptVersion = attempt
        working = true; status = getString(R.string.google_access_working); render()
        val request = RevokeAccessRequest.builder().setAccount(Account(email, "com.google"))
            .setScopes(GoogleEventGrants.scopes.map(::Scope)).build()
        revoke(request) { success ->
            val saved = success && runCatching { grants.confirmDisconnect(email, attempt) }.isSuccess
            if (!isDestroyed && !isFinishing) {
                working = false
                status = if (saved) getString(R.string.google_access_success, email) else ""
                render()
            }
        }
    }

    internal open fun revoke(request: RevokeAccessRequest, done: (Boolean) -> Unit) {
        // Finish the durable local marker even if Android recreates the settings screen.
        runCatching { Identity.getAuthorizationClient(this).revokeAccess(request) }
            .onSuccess { it.addOnCompleteListener { result -> done(result.isSuccessful) } }
            .onFailure { done(false) }
    }

    companion object { internal const val CHOOSE = 45 }
}
