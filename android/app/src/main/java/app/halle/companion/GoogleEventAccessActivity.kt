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

/** Android consent results and account mutations for the single native Accounts screen. */
abstract class CalendarAccountAccessActivity : Activity() {
    /** Every screen of this app is Spanish, whatever language the phone is in. See [spanishContext]. */
    override fun attachBaseContext(base: android.content.Context) { super.attachBaseContext(spanishContext(base)) }

    internal abstract fun repaintCalendarAccounts()
    internal val changingCalendarAccess get() = working
    private var advanced = false
    private var chooserOwnerStamp: String? = null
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
        if ((key == null || key == "active") && owner != null && ownerStamp != sessions.activeStamp()) finish()
    }
    private val grantChanged = SharedPreferences.OnSharedPreferenceChangeListener { _, _ ->
        if (!working && attemptVersion != 0L && grants.version(selected) == attemptVersion && !grants.disconnectPending(selected)) {
            status = getString(R.string.google_access_success, selected)
            repaintCalendarAccounts()
        }
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        selected = state?.getString("accessEmail").orEmpty()
        status = state?.getString("accessStatus").orEmpty()
        attemptVersion = state?.getLong("attempt") ?: 0L
        advanced = state?.getBoolean("advancedGrants") == true
        ownerStamp = state?.getString("ownerStamp")
        if (ownerStamp != null) {
            owner = sessions.current()
            if (ownerStamp != sessions.activeStamp()) { finish(); return }
        }
        chooserOwnerStamp = state?.getString("chooserOwnerStamp")
        pendingEmail = state?.getString("pendingEmail").orEmpty()
        pendingGrantVersion = state?.getLong("pendingGrantVersion") ?: 0L
        waitingConsent = state?.getBoolean("waitingConsent") == true
        working = waitingConsent
    }

    internal fun bindCalendarAccounts(session: AccountSession) {
        if (session != sessions.current() || session == activeOwner()) return
        if (owner != null) { finish(); return }
        owner = session
        ownerStamp = sessions.activeStamp()
        refreshRoster()
    }

    internal fun detachCalendarAccounts() {
        owner = null
        ownerStamp = null
        chooserOwnerStamp = null
        selected = ""
        pendingEmail = ""
        waitingConsent = false
        working = false
        advanced = false
        attemptVersion = 0L
        rosterNotice = ""
        status = ""
    }

    override fun onStart() {
        super.onStart()
        sessions.observeActive(ownerChanged)
        if (owner != null && ownerStamp != sessions.activeStamp()) { finish(); return }
        grants.observe(grantChanged)
        refreshRoster()
        if (!working && attemptVersion != 0L && grants.version(selected) == attemptVersion && !grants.disconnectPending(selected)) {
            status = getString(R.string.google_access_success, selected); repaintCalendarAccounts()
        }
    }

    override fun onStop() { grants.stopObserving(grantChanged); sessions.unobserveActive(ownerChanged); super.onStop() }
    override fun onDestroy() { io.shutdown(); super.onDestroy() }

    override fun onSaveInstanceState(out: Bundle) {
        super.onSaveInstanceState(out)
        out.putString("accessEmail", selected)
        out.putString("chooserOwnerStamp", chooserOwnerStamp)
        out.putBoolean("advancedGrants", advanced)
        out.putString("accessStatus", if (working) "" else status)
        out.putLong("attempt", attemptVersion)
        out.putString("ownerStamp", ownerStamp)
        out.putString("pendingEmail", pendingEmail)
        out.putLong("pendingGrantVersion", pendingGrantVersion)
        out.putBoolean("waitingConsent", waitingConsent)
    }

    internal fun addCalendarAccounts(page: LinearLayout, onboarding: Boolean) {
        val session = activeOwner() ?: return
        val linked = links() ?: return
        val here = linked.emails()
        val accounts = linked.roster().orEmpty().union(here).sorted()
        page.apply {
            addView(ui.heading(getString(R.string.cal_link_heading)))
            addView(ui.muted(getString(R.string.cal_link_help)))
            for (email in accounts) {
                val card = ui.card()
                card.addView(ui.heading(email))
                if (email in here) {
                    val calendars = linked.calendars(email)
                    card.addView(ui.muted(resources.getQuantityString(R.plurals.cal_link_count, calendars.size, calendars.size)))
                    if (calendars.isNotEmpty()) card.addView(ui.muted(calendars.joinToString(" · ") { it.name }))
                } else card.addView(ui.muted(getString(R.string.cal_link_reconnect_phone)))
                card.addView(ui.button(OrbitaButton.TEXT, getString(R.string.cal_link_reconnect)) { beginLink(email) }
                    .apply { isEnabled = !working })
                card.addView(ui.button(OrbitaButton.DANGER_QUIET, getString(R.string.cal_link_remove)) { confirmUnlink(email) }
                    .apply { isEnabled = !working })
                addView(card)
            }
            session.email?.takeUnless { email -> accounts.any { it.equals(email, ignoreCase = true) } }?.let { matching ->
                addView(ui.button(OrbitaButton.SECONDARY, getString(R.string.cal_link_matching, matching)) { beginLink(matching) }
                    .apply { isEnabled = !working })
            }
            addView(ui.button(OrbitaButton.SECONDARY, getString(R.string.cal_link_add)) { chooseAccount(LINK) }
                .apply { isEnabled = !working })
            if (rosterNotice.isNotBlank()) addView(ui.muted(rosterNotice))
            if (status.isNotEmpty()) addView(ui.message(status))
            if (!onboarding) {
                addView(ui.button(OrbitaButton.TEXT, getString(R.string.cal_link_permissions)) {
                    advanced = !advanced
                    repaintCalendarAccounts()
                })
                if (advanced) {
                    addView(ui.muted(getString(R.string.google_access_detail)))
                    addView(ui.button(OrbitaButton.SECONDARY, getString(R.string.google_event_choose_account)) { chooseAccount(CHOOSE) }
                        .apply { isEnabled = !working })
                    if (selected.isNotEmpty()) {
                        addView(ui.heading(selected))
                        addView(ui.button(OrbitaButton.SECONDARY, getString(R.string.google_access_disconnect)) { confirm() }
                            .apply { isEnabled = !working })
                        if (!working && grants.disconnectPending(selected)) addView(ui.muted(getString(R.string.google_access_unconfirmed)))
                    }
                }
            }
        }
    }

    internal fun connectCalendarForProject(session: AccountSession) {
        bindCalendarAccounts(session)
        if (activeOwner() == session) chooseAccount(LINK)
    }

    internal open fun projectCalendarConnected() = Unit

    private fun chooseAccount(code: Int) {
        // Android's own chooser works even when Imba-Context lacks permission to read the device calendar.
        if (activeOwner() == null || working) return
        chooserOwnerStamp = ownerStamp
        val picker = AccountManager.newChooseAccountIntent(null, null, arrayOf("com.google"),
            getString(if (code == LINK) R.string.cal_link_choose else R.string.google_access_choose), null, null, null)
        runCatching { startActivityForResult(picker, code) }.onFailure {
            status = getString(R.string.google_access_picker_error); repaintCalendarAccounts()
        }
    }

    override fun onActivityResult(code: Int, result: Int, data: Intent?) {
        super.onActivityResult(code, result, data)
        if (activeOwner() == null) return
        if (code == CONSENT) {
            if (!waitingConsent) return
            waitingConsent = false
            if (result != RESULT_OK || data == null) { failedLink(); return }
            runCatching { Identity.getAuthorizationClient(this).getAuthorizationResultFromIntent(data) }
                .onSuccess(::acceptLink).onFailure { failedLink() }
            return
        }
        if (code != CHOOSE && code != LINK) return
        val requestedBy = chooserOwnerStamp
        chooserOwnerStamp = null
        if (result != RESULT_OK || requestedBy == null || requestedBy != ownerStamp) return
        attemptVersion = 0L
        val name = data?.getStringExtra(AccountManager.KEY_ACCOUNT_NAME).orEmpty()
        if (data?.getStringExtra(AccountManager.KEY_ACCOUNT_TYPE) != "com.google" || !Patterns.EMAIL_ADDRESS.matcher(name).matches()) {
            selected = ""; status = getString(R.string.google_access_picker_error)
        } else if (code == LINK) { beginLink(name); return }
        else { selected = name; status = "" }
        repaintCalendarAccounts()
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
                repaintCalendarAccounts()
            }
        }
    }

    private fun beginLink(email: String) {
        if (working || activeOwner() == null) return
        if (grants.disconnectPending(email)) {
            selected = email; advanced = true; status = getString(R.string.google_access_unconfirmed); repaintCalendarAccounts(); return
        }
        pendingEmail = email
        pendingGrantVersion = grants.version(email)
        status = ""; attemptVersion = 0
        working = true; repaintCalendarAccounts()
        authorizeLink(email)
    }

    internal open fun authorizeLink(email: String) {
        val session = activeOwner() ?: return
        val initiatingStamp = ownerStamp
        val operation = runCatching { Identity.getAuthorizationClient(this).authorize(LinkedGoogleCalendars.readRequest(email)) }
            .getOrElse { failedLink(); return }
        operation.addOnSuccessListener { result ->
            if (isDestroyed || isFinishing || pendingEmail != email || activeOwner() != session || ownerStamp != initiatingStamp) return@addOnSuccessListener
            if (result.hasResolution()) {
                runCatching {
                    waitingConsent = true
                    startIntentSenderForResult(requireNotNull(result.pendingIntent).intentSender, CONSENT, null, 0, 0, 0)
                }.onFailure { failedLink() }
            } else acceptLink(result)
        }.addOnFailureListener {
            if (!isDestroyed && !isFinishing && activeOwner() == session && ownerStamp == initiatingStamp && pendingEmail == email) failedLink()
        }
    }

    private fun failedLink() {
        pendingEmail = ""; working = false; waitingConsent = false
        status = getString(R.string.google_event_consent_error); repaintCalendarAccounts()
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
        working = true; repaintCalendarAccounts()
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
                repaintCalendarAccounts()
                if (problem == null) projectCalendarConnected()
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
                working = true; repaintCalendarAccounts()
                io.execute {
                    val outcome = runCatching {
                        check(activeOwner() == session)
                        val roster = accountCalendarRoster(requestRoster(session, "DELETE", email))
                        check(email.lowercase(Locale.ROOT) !in roster)
                        linked.recordRoster(roster)
                    }
                    runOnUiThread {
                        if (isDestroyed || isFinishing || activeOwner() != session) return@runOnUiThread
                        working = false
                        status = getString(if (outcome.isSuccess) R.string.cal_link_removed else R.string.cal_link_store_error)
                        repaintCalendarAccounts()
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
        if (working || activeOwner() == null || email != selected || email.isBlank()) return
        val attempt = runCatching { grants.beginDisconnect(email, includeRead) }.getOrElse {
            status = getString(R.string.google_event_no_storage); repaintCalendarAccounts(); return
        }
        attemptVersion = attempt
        working = true; status = getString(R.string.google_access_working); repaintCalendarAccounts()
        val request = RevokeAccessRequest.builder().setAccount(Account(email, "com.google"))
            .setScopes((GoogleEventGrants.scopes + if (grants.revokingRead(email)) LinkedGoogleCalendars.readScopes else emptyList()).distinct().map(::Scope)).build()
        revoke(request) { success ->
            val saved = success && runCatching { grants.confirmDisconnect(email, attempt) }.isSuccess
            if (!isDestroyed && !isFinishing && selected == email && grants.version(email) == attempt) {
                working = false
                status = if (saved) getString(R.string.google_access_success, email) else ""
                repaintCalendarAccounts()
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
        internal const val CHOOSE = 45
        private const val LINK = 46
        private const val CONSENT = 47
    }
}

/** Older in-app intents reopen the same account manager. */
open class GoogleEventAccessActivity : AccountCalendarActivity() {
    override fun onCreate(state: Bundle?) {
        intent.putExtra(EXTRA_MANAGE_ACCOUNT, true)
        super.onCreate(state)
    }
}
