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
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.auth.api.identity.RevokeAccessRequest
import com.google.android.gms.common.api.Scope
import org.json.JSONObject
import java.util.Locale
import java.util.concurrent.Executors

/** Invalidate an editor's grant when this phone disconnects the same organizer. Tokens stay in memory. */
internal class GoogleEventGrants(context: Context) {
    private val prefs = context.getSharedPreferences("google-event-access", Context.MODE_PRIVATE)

    fun observe(listener: SharedPreferences.OnSharedPreferenceChangeListener) =
        prefs.registerOnSharedPreferenceChangeListener(listener)
    fun stopObserving(listener: SharedPreferences.OnSharedPreferenceChangeListener) =
        prefs.unregisterOnSharedPreferenceChangeListener(listener)

    fun version(email: String) = prefs.getLong("version-" + email.lowercase(Locale.ROOT), 0L)
    fun disconnectPending(email: String) = prefs.getBoolean("revoking-" + email.lowercase(Locale.ROOT), false)

    fun beginDisconnect(email: String, includeRead: Boolean = false): Long = synchronized(lock) {
        val key = email.lowercase(Locale.ROOT)
        val version = version(key) + 1
        check(prefs.edit().putLong("version-" + key, version).putBoolean("revoking-" + key, true)
            .putBoolean("revoke-read-" + key, includeRead || revokingRead(key)).commit())
        version
    }

    fun revokingRead(email: String) = prefs.getBoolean("revoke-read-" + email.lowercase(Locale.ROOT), false)

    fun confirmDisconnect(email: String, attempt: Long) = synchronized(lock) {
        if (version(email) == attempt) {
            check(prefs.edit().remove("revoking-" + email.lowercase(Locale.ROOT)).remove("revoke-read-" + email.lowercase(Locale.ROOT)).commit())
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
    internal open fun accountSessions() = AccountSessions(this)
    private val sessions by lazy { accountSessions() }
    private val io = Executors.newSingleThreadExecutor()
    private var ownerStamp: String? = null
    private var owner: AccountSession? = null
    private var pendingEmail = ""
    private var pendingGrantVersion = 0L
    private var waitingConsent = false
    private var rosterNotice = ""
    private var attemptVersion = 0L
    private fun links() = owner?.let { LinkedGoogleCalendars(this, it.scope) }
    private fun activeOwner() = owner?.takeIf { ownerStamp == sessions.activeStamp() && it == sessions.current() }
    private val ownerChanged = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if ((key == null || key == "active") && ownerStamp != sessions.activeStamp()) finish()
    }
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
        ownerStamp = state?.getString("ownerStamp") ?: sessions.activeStamp()
        owner = sessions.current()
        if (ownerStamp != sessions.activeStamp()) { finish(); return }
        pendingEmail = state?.getString("pendingEmail").orEmpty()
        pendingGrantVersion = state?.getLong("pendingGrantVersion") ?: 0L
        waitingConsent = state?.getBoolean("waitingConsent") == true
        working = waitingConsent
        render()
        applyOrbitaWindow()
        if (state == null) {
            val matching = activeOwner()?.email
            if (matching != null && intent.getStringExtra(EXTRA_MATCHING_OWNER) == ownerStamp) beginLink(matching)
        }
    }

    override fun onStart() {
        super.onStart()
        sessions.observeActive(ownerChanged)
        if (ownerStamp != sessions.activeStamp()) { finish(); return }
        grants.observe(grantChanged)
        refreshRoster()
        if (!working && attemptVersion != 0L && grants.version(selected) == attemptVersion && !grants.disconnectPending(selected)) {
            status = getString(R.string.google_access_success, selected); render()
        }
    }

    override fun onStop() { grants.stopObserving(grantChanged); sessions.unobserveActive(ownerChanged); super.onStop() }
    override fun onDestroy() { io.shutdown(); super.onDestroy() }

    override fun onSaveInstanceState(out: Bundle) {
        super.onSaveInstanceState(out)
        out.putString("account", selected)
        out.putString("status", if (working) "" else status)
        out.putLong("attempt", attemptVersion)
        out.putString("ownerStamp", ownerStamp)
        out.putString("pendingEmail", pendingEmail)
        out.putLong("pendingGrantVersion", pendingGrantVersion)
        out.putBoolean("waitingConsent", waitingConsent)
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
            val linked = links()
            if (activeOwner() != null && linked != null) {
                addView(ui.button(OrbitaButton.PRIMARY, getString(R.string.cal_link_add)) {
                    chooseAccount(LINK)
                }.apply { isEnabled = !working })
                val here = linked.emails()
                owner?.email?.takeUnless { it in here || it in linked.roster().orEmpty() }?.let { matching ->
                    addView(ui.button(OrbitaButton.SECONDARY, getString(R.string.cal_link_matching, matching)) { beginLink(matching) }
                        .apply { isEnabled = !working })
                }
                linked.roster().orEmpty().union(here).sorted().forEach { email ->
                    addView(ui.heading(email))
                    if (email in here) {
                        addView(ui.muted(resources.getQuantityString(R.plurals.cal_link_count, linked.calendars(email).size, linked.calendars(email).size)))
                    } else addView(ui.muted(getString(R.string.cal_link_reconnect_phone)))
                    addView(ui.button(OrbitaButton.TEXT, getString(R.string.cal_link_reconnect)) { beginLink(email) }.apply { isEnabled = !working })
                    addView(ui.button(OrbitaButton.DANGER_QUIET, getString(R.string.cal_link_remove)) { confirmUnlink(email) }.apply { isEnabled = !working })
                }
                if (rosterNotice.isNotBlank()) addView(ui.muted(rosterNotice))
            }
            addView(ui.button(OrbitaButton.SECONDARY, getString(R.string.google_event_choose_account)) { chooseAccount(CHOOSE) }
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

    private fun chooseAccount(code: Int) {
        // Android's own chooser works even when Hall-e lacks permission to read the device calendar.
        val picker = AccountManager.newChooseAccountIntent(null, null, arrayOf("com.google"),
            getString(if (code == LINK) R.string.cal_link_choose else R.string.google_access_choose), null, null, null)
        runCatching { startActivityForResult(picker, code) }.onFailure {
            status = getString(R.string.google_access_picker_error); render()
        }
    }

    override fun onActivityResult(code: Int, result: Int, data: Intent?) {
        super.onActivityResult(code, result, data)
        if (code == CONSENT) {
            waitingConsent = false
            if (result != RESULT_OK || data == null) { failedLink(); return }
            runCatching { Identity.getAuthorizationClient(this).getAuthorizationResultFromIntent(data) }
                .onSuccess(::acceptLink).onFailure { failedLink() }
            return
        }
        if ((code != CHOOSE && code != LINK) || result != RESULT_OK) return
        attemptVersion = 0L
        val name = data?.getStringExtra(AccountManager.KEY_ACCOUNT_NAME).orEmpty()
        if (data?.getStringExtra(AccountManager.KEY_ACCOUNT_TYPE) != "com.google" || !Patterns.EMAIL_ADDRESS.matcher(name).matches()) {
            selected = ""; status = getString(R.string.google_access_picker_error)
        } else if (code == LINK) { beginLink(name); return }
        else { selected = name; status = "" }
        render()
    }

    internal open fun requestRoster(session: AccountSession, method: String, email: String? = null): JSONObject =
        AccountTransport.request(session.origin, "/calendar-accounts", method, session.token,
            email?.let { JSONObject().put("email", it) })

    private fun refreshRoster() {
        val session = activeOwner() ?: return
        val linked = links() ?: return
        val generation = linked.generation()
        io.execute {
            val result = runCatching { accountCalendarRoster(requestRoster(session, "GET")) }
            runOnUiThread {
                if (isDestroyed || isFinishing || activeOwner() != session || linked.generation() != generation) return@runOnUiThread
                rosterNotice = if (result.mapCatching { linked.recordRoster(it) }.isSuccess) ""
                    else getString(R.string.cal_link_roster_error)
                render()
            }
        }
    }

    private fun beginLink(email: String) {
        if (working || activeOwner() == null) return
        if (grants.disconnectPending(email)) {
            selected = email; status = getString(R.string.google_access_unconfirmed); render(); return
        }
        pendingEmail = email
        pendingGrantVersion = grants.version(email)
        status = ""; attemptVersion = 0
        working = true; render()
        authorizeLink(email)
    }

    internal open fun authorizeLink(email: String) {
        val operation = runCatching { Identity.getAuthorizationClient(this).authorize(LinkedGoogleCalendars.readRequest(email)) }
            .getOrElse { failedLink(); return }
        operation.addOnSuccessListener { result ->
            if (isDestroyed || isFinishing || pendingEmail != email || activeOwner() == null) return@addOnSuccessListener
            if (result.hasResolution()) {
                runCatching {
                    waitingConsent = true
                    startIntentSenderForResult(requireNotNull(result.pendingIntent).intentSender, CONSENT, null, 0, 0, 0)
                }.onFailure { failedLink() }
            } else acceptLink(result)
        }.addOnFailureListener { if (!isDestroyed && !isFinishing) failedLink() }
    }

    private fun failedLink() {
        pendingEmail = ""; working = false; waitingConsent = false
        status = getString(R.string.google_event_consent_error); render()
    }

    private fun acceptLink(result: AuthorizationResult) {
        val token = result.accessToken
        if (token == null || !result.grantedScopes.containsAll(LinkedGoogleCalendars.readScopes)) { failedLink(); return }
        finishLink(pendingEmail, token, pendingGrantVersion)
    }

    internal open fun readable(email: String, token: String) = GoogleEventApi().readableCalendars(email, token)
    internal fun finishLink(email: String, token: String, version: Long) {
        val session = activeOwner() ?: return
        val linked = links() ?: return
        if (email.isBlank() || grants.version(email) != version || grants.disconnectPending(email)) { failedLink(); return }
        working = true; render()
        io.execute {
            val outcome = runCatching {
                val calendars = readable(email, token)
                check(activeOwner() == session && grants.version(email) == version && !grants.disconnectPending(email))
                val roster = accountCalendarRoster(requestRoster(session, "PUT", email))
                check(email.lowercase(Locale.ROOT) in roster && grants.version(email) == version && activeOwner() == session)
                linked.link(email, calendars, roster)
            }
            runOnUiThread {
                if (isDestroyed || isFinishing || activeOwner() != session) return@runOnUiThread
                pendingEmail = ""; working = false
                val problem = outcome.exceptionOrNull()
                status = when (problem) {
                    null -> getString(R.string.cal_link_done, email)
                    is GoogleRejected -> getString(problem.textRes)
                    else -> getString(R.string.cal_link_store_error)
                }
                render()
            }
        }
    }

    private fun confirmUnlink(email: String) {
        val session = activeOwner() ?: return
        val linked = links() ?: return
        AlertDialog.Builder(this).setTitle(getString(R.string.cal_link_remove_title, email))
            .setMessage(R.string.cal_link_remove_detail)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.cal_link_remove) { _, _ ->
                if (working || activeOwner() != session) return@setPositiveButton
                working = true; render()
                io.execute {
                    val local = email in linked.emails()
                    val outcome = runCatching {
                        check(activeOwner() == session)
                        val roster = accountCalendarRoster(requestRoster(session, "DELETE", email))
                        check(email.lowercase(Locale.ROOT) !in roster)
                        linked.recordRoster(roster)
                    }
                    runOnUiThread {
                        if (isDestroyed || isFinishing || activeOwner() != session) return@runOnUiThread
                        working = false
                        if (outcome.isSuccess && local) { selected = email; disconnect(email, true) }
                        else { status = getString(if (outcome.isSuccess) R.string.cal_link_removed else R.string.cal_link_store_error); render() }
                    }
                }
            }.show()
    }

    private fun confirm() {
        val email = selected
        AlertDialog.Builder(this).setTitle(getString(R.string.google_access_confirm, email))
            .setMessage(getString(R.string.google_access_confirm_detail))
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(getString(R.string.google_access_disconnect)) { _, _ -> disconnect(email) }
            .create().apply { setOnShowListener { ui.styleDialog(this, danger = true) } }.show()
    }

    private fun disconnect(email: String, includeRead: Boolean = false) {
        if (working || email != selected || email.isBlank()) return
        val attempt = runCatching { grants.beginDisconnect(email, includeRead) }.getOrElse {
            status = getString(R.string.google_event_no_storage); render(); return
        }
        attemptVersion = attempt
        working = true; status = getString(R.string.google_access_working); render()
        val request = RevokeAccessRequest.builder().setAccount(Account(email, "com.google"))
            .setScopes((GoogleEventGrants.scopes + if (grants.revokingRead(email)) LinkedGoogleCalendars.readScopes else emptyList()).distinct().map(::Scope)).build()
        revoke(request) { success ->
            val saved = success && runCatching { grants.confirmDisconnect(email, attempt) }.isSuccess
            if (!isDestroyed && !isFinishing && selected == email && grants.version(email) == attempt) {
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

    companion object {
        internal const val EXTRA_MATCHING_OWNER = "connectVerifiedLoginCalendar"
        internal const val CHOOSE = 45
        private const val LINK = 46
        private const val CONSENT = 47
    }
}
