package app.halle.companion

import android.accounts.Account
import android.app.Activity
import android.app.AlertDialog
import android.app.DatePickerDialog
import android.app.TimePickerDialog
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.provider.CalendarContract
import android.text.InputType
import android.view.View
import android.widget.*
import com.google.android.gms.auth.api.identity.*
import com.google.android.gms.common.api.Scope
import org.json.JSONObject
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId

/** One acknowledged or unresolved operation per organizer. Never replayed by the offline outbox. */
internal class EventJournal(private val context: Context, owner: String? = null) {
    private val prefs = context.getSharedPreferences("google-event-submissions" + (owner?.let { "-" + it } ?: ""), Context.MODE_PRIVATE)
    fun pending(email: String): EventSubmission? = prefs.getString(email, null)?.let(EventSubmission::decode)
    fun confirmed(email: String, id: String) = prefs.getString("created:" + email, null) == id
    fun discard(request: EventSubmission) = synchronized(active) {
        check(request.email !in active && pending(request.email) == request) { context.getString(R.string.google_event_check_latest) }
        clear(request)
    }
    fun send(request: EventSubmission, retry: Boolean, send: () -> Unit) {
        synchronized(active) {
            val existing = pending(request.email)
            check(if (retry) existing == request else existing == null) { context.getString(R.string.google_event_check_pending) }
            check(request.email !in active) { context.getString(R.string.google_event_already_saving) }
            check(prefs.edit().putString(request.email, request.encode()).commit()) { context.getString(R.string.google_event_no_storage) }
            active += request.email
        }
        try {
            send()
            check(prefs.edit().remove(request.email).putString("created:" + request.email, request.id).commit()) {
                context.getString(R.string.google_event_confirmation_error)
            }
        } catch (e: GoogleRejected) {
            if (!retry) clear(request)
            throw e
        } finally {
            synchronized(active) { active -= request.email }
        }
    }
    private fun clear(request: EventSubmission) {
        check(prefs.edit().remove(request.email).commit()) { context.getString(R.string.google_event_clear_error) }
    }
    companion object { private val active = mutableSetOf<String>() }
}

open class GoogleEventActivity : Activity() {
    /** Every screen of this app is Spanish, whatever language the phone is in. See [spanishContext]. */
    override fun attachBaseContext(base: android.content.Context) { super.attachBaseContext(spanishContext(base)) }

    companion object {
        private const val CONSENT = 42
        internal fun intent(context: Context, day: LocalDate) =
            Intent(context, GoogleEventActivity::class.java).putExtra("day", day.toString())
    }

    private lateinit var form: LinearLayout
    private lateinit var titleField: EditText
    private lateinit var noteField: EditText
    private lateinit var guestField: EditText
    private lateinit var zoneField: AutoCompleteTextView
    internal open fun signedIn() = AccountSessions(this).current()
    private var owner = ""
    private val journal by lazy { EventJournal(this, owner) }
    private fun currentOwner(): AccountSession? = signedIn()?.takeIf { it.scope == owner }
    internal open fun booking(session: AccountSession): GoogleBooking = GoogleBooking(
        availability = { request -> LinkedSchedule(this, session).requireAvailable(request.bound("start"), request.bound("end"), request.email, request.calendar) },
        account = { path, body -> AccountTransport.request(session.origin, path, "PUT", session.token, body) },
        ensureOwner = { check(currentOwner() == session) { getString(R.string.schedule_sign_in) } },
        supportsOverride = { AccountTransport.request(session.origin, "/auth/session", token = session.token).optJSONObject("features")?.optBoolean("scheduleConflictOverride") == true },
    )
    private val grants by lazy { GoogleEventGrants(this) }
    private var authorizationVersion = 0L
    internal open val api = GoogleEventApi()
    private var email = ""
    private var token: String? = null
    private var targets = emptyList<GoogleTarget>()
    private var calendarID = ""
    private var firstDay = LocalDate.now()
    private var lastDay = firstDay
    private var start = LocalTime.of(9, 0)
    private var end = LocalTime.of(10, 0)
    private var addMeet = false
    private var allDay = false
    private var summary = ""
    private var notes = ""
    private var guests = ""
    private var zone = ZoneId.systemDefault().id
    private var busy = false
    private var awaitingConsent = false
    private var message = ""
    private var showInputs = false
    private var attemptID: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        owner = savedInstanceState?.getString("owner") ?: signedIn()?.scope.orEmpty()
        firstDay = LocalDate.parse(savedInstanceState?.getString("first") ?: intent.getStringExtra("day") ?: LocalDate.now().toString())
        lastDay = LocalDate.parse(savedInstanceState?.getString("last") ?: firstDay.toString())
        savedInstanceState?.let {
            email = it.getString("organizer").orEmpty()
            attemptID = it.getString("attemptID")
            calendarID = it.getString("calendar").orEmpty()
            summary = it.getString("summary").orEmpty()
            guests = it.getString("guests").orEmpty()
            notes = it.getString("notes").orEmpty()
            zone = it.getString("zone") ?: zone
            addMeet = it.getBoolean("addMeet")
            allDay = it.getBoolean("allDay")
            start = LocalTime.parse(it.getString("start"))
            end = LocalTime.parse(it.getString("end"))
            awaitingConsent = it.getBoolean("awaitingConsent")
            authorizationVersion = it.getLong("authorizationVersion")
        }
        render()
    }
    private fun remember() {
        if (showInputs) {
            summary = titleField.text.toString()
            guests = guestField.text.toString()
            notes = noteField.text.toString()
            zone = zoneField.text.toString().trim()
        }
    }
    override fun onSaveInstanceState(out: Bundle) {
        remember()
        super.onSaveInstanceState(out)
        out.putString("owner", owner)
        out.putString("organizer", email)
        out.putString("attemptID", attemptID)
        out.putString("calendar", calendarID)
        out.putString("first", firstDay.toString())
        out.putString("last", lastDay.toString())
        out.putString("start", start.toString())
        out.putString("end", end.toString())
        out.putString("summary", summary)
        out.putString("guests", guests)
        out.putString("notes", notes)
        out.putString("zone", zone)
        out.putBoolean("addMeet", addMeet)
        out.putBoolean("allDay", allDay)
        out.putBoolean("awaitingConsent", awaitingConsent)
        out.putLong("authorizationVersion", authorizationVersion)
    }

    private fun label(value: String) = TextView(this).apply { text = value; form.addView(this) }
    private fun button(value: String, enabled: Boolean = true, action: () -> Unit) = Button(this).apply {
        text = value
        isEnabled = !busy && !awaitingConsent && enabled
        setOnClickListener { action() }
        form.addView(this)
    }
    private fun field(caption: String, value: String, multiline: Boolean = false) = EditText(this).apply {
        val captionView = label(caption)
        id = View.generateViewId()
        captionView.labelFor = id
        isSaveEnabled = false
        inputType = InputType.TYPE_CLASS_TEXT or (if (multiline) InputType.TYPE_TEXT_FLAG_MULTI_LINE else 0)
        setText(value)
        isEnabled = !busy
        form.addView(this)
    }
    private fun render() {
        if (token != null && !grantStillCurrent()) {
            token = null
            targets = emptyList()
            message = getString(R.string.google_access_changed)
        }
        showInputs = false
        form = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            val pad = (16 * resources.displayMetrics.density).toInt()
            setPadding(pad, pad, pad, pad)
            isFocusableInTouchMode = true
        }
        val scroll = ScrollView(this).also { it.addView(form) }
        androidx.core.view.ViewCompat.setOnApplyWindowInsetsListener(scroll) { view, insets ->
            val bars = insets.getInsets(androidx.core.view.WindowInsetsCompat.Type.systemBars())
            view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            insets
        }
        setContentView(scroll)
        label(getString(R.string.google_event_heading)).textSize = 23f
        if (currentOwner() == null) {
            token = null
            label(getString(R.string.schedule_sign_in))
            button(getString(R.string.google_event_close)) { finish() }
            return
        }
        if (token == null) label(getString(R.string.google_event_selected_date, firstDay))
        button(if (email.isEmpty()) getString(R.string.google_event_choose_account) else getString(R.string.google_event_organizer, email)) { pickAccount() }
        val pending = if (email.isEmpty()) null else journal.pending(email)
        val previous = attemptID
        if (!busy && previous != null && pending == null) {
            label(if (journal.confirmed(email, previous)) getString(R.string.google_event_confirmed)
                else getString(R.string.google_event_interrupted))
            button(getString(R.string.google_event_close)) { finish() }
            return
        }
        if (email.isNotEmpty() && token == null) {
            label(getString(R.string.google_event_allow))
            if (grants.disconnectPending(email)) {
                label(getString(R.string.google_access_unconfirmed))
                button(getString(R.string.google_access_title)) {
                    startActivity(AccountCalendarActivity.accountsIntent(this))
                }
            } else button(getString(R.string.google_event_authorize, email)) {
                authorizationVersion = grants.version(email)
                authorizeOrganizer()
            }
        }
        if (pending == null && token != null) {
            // Before Hall-e sign-in was required, unresolved inserts belonged only to a Google organizer.
            // Do not adopt old payloads into whichever Hall-e account happens to open this editor.
            val oldJournal = EventJournal(this)
            val legacy = oldJournal.pending(email)
            if (legacy != null) {
                label(getString(R.string.schedule_legacy_pending))
                button(getString(R.string.schedule_legacy_checked)) {
                    runCatching { oldJournal.discard(legacy) }.onSuccess { render() }
                        .onFailure { message = it.message.orEmpty(); render() }
                }
                return
            }
        }
        if (pending != null) {
            val body = JSONObject(pending.body)
            label(getString(R.string.google_event_saved, pending.calendar))
            label(body.getString("summary"))
            val from = body.getJSONObject("start")
            label(from.optString("date").ifBlank { from.optString("dateTime") })
            label(getString(R.string.google_event_possible_save))
            button(getString(R.string.google_event_retry), token != null) { save(pending, true) }

        } else if (token != null) {
            val chosen = targets.firstOrNull { it.id == calendarID }
            button(chosen?.let { getString(R.string.google_event_calendar, it.name) } ?: getString(R.string.google_event_choose_calendar), targets.isNotEmpty()) {
                remember()
                AlertDialog.Builder(this).setTitle(getString(R.string.google_event_writable_for, email))
                    .setItems(targets.map { it.name + " · " + it.id }.toTypedArray()) { _, index ->
                        calendarID = targets[index].id; addMeet = false; render()
                    }.show()
            }
            if (targets.isEmpty()) label(getString(R.string.google_event_no_calendar))
            titleField = field(getString(R.string.google_event_title), summary).apply { filters = arrayOf(android.text.InputFilter.LengthFilter(512)) }
            val all = CheckBox(this).apply {
                text = getString(R.string.google_event_all_day)
                isChecked = allDay
                isEnabled = !busy
                setOnCheckedChangeListener { _, checked -> remember(); allDay = checked; render() }
            }
            form.addView(all)
            button(getString(R.string.google_event_start_date, firstDay)) { pickDate(true) }
            if (!allDay) button(getString(R.string.google_event_start_time, start)) { pickTime(true) }
            button(getString(if (allDay) R.string.google_event_last_date else R.string.google_event_end_date, lastDay)) { pickDate(false) }
            if (!allDay) button(getString(R.string.google_event_end_time, end)) { pickTime(false) }
            val zoneLabel = label(getString(R.string.google_event_zone))
            zoneField = AutoCompleteTextView(this).apply {
                id = View.generateViewId()
                zoneLabel.labelFor = id
                isSaveEnabled = false
                isEnabled = !busy
                setSingleLine()
                setText(zone)
                setAdapter(ArrayAdapter(this@GoogleEventActivity, android.R.layout.simple_dropdown_item_1line,
                    ZoneId.getAvailableZoneIds().sorted()))
                form.addView(this)
            }
            noteField = field(getString(R.string.google_event_description), notes, true)
            if (chosen?.supportsMeet == true) form.addView(CheckBox(this).apply {
                text = getString(R.string.schedule_add_meet)
                isChecked = addMeet
                setOnCheckedChangeListener { _, checked -> addMeet = checked }
            })
            guestField = field(getString(R.string.google_event_guest_emails), guests, true)
            showInputs = true
            button(getString(R.string.google_event_submit), chosen != null) {
                remember()
                try {
                    val fields = EventFields(summary, firstDay, lastDay, start, end, zone, allDay, notes, guests, addMeet && chosen?.supportsMeet == true)
                    save(EventSubmission.new(email, calendarID, fields), false)
                } catch (e: EventFieldError) { message = getString(e.textRes); render() }
            }
        }
        if (message.isNotBlank()) label(message).accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        if (busy) form.addView(ProgressBar(this))
    }

    private fun pickDate(first: Boolean) {
        val initial = if (first) firstDay else lastDay
        DatePickerDialog(this, { _, y, m, d ->
            remember()
            val date = LocalDate.of(y, m + 1, d)
            if (first) { if (lastDay == firstDay || lastDay < date) lastDay = date; firstDay = date }
            else lastDay = date
            render()
        }, initial.year, initial.monthValue - 1, initial.dayOfMonth).show()
    }
    private fun pickTime(first: Boolean) {
        val initial = if (first) start else end
        TimePickerDialog(this, { _, h, m ->
            remember()
            val time = LocalTime.of(h, m)
            if (first) start = time else end = time
            render()
            // The time this screen shows is 24-hour, so the picker that sets it is too.
        }, initial.hour, initial.minute, true).show()
    }

    internal open fun deviceAccounts(): List<String> {
        return currentOwner()?.let { LinkedGoogleCalendars(this, it.scope).emails() }.orEmpty()
    }
    private fun pickAccount() {

        val accounts = runCatching { deviceAccounts() }.getOrElse {
            message = getString(R.string.google_event_read_error); render(); return
        }
        if (accounts.isEmpty()) {
            startActivity(AccountCalendarActivity.accountsIntent(this)); message = getString(R.string.schedule_link_google); render(); return
        }
        AlertDialog.Builder(this).setTitle(getString(R.string.google_event_choose_account)).setItems(accounts.toTypedArray()) { _, i ->
            remember()
            val newEmail = accounts[i]
            if (newEmail != email) {
                email = newEmail; token = null; targets = emptyList(); calendarID = ""; attemptID = null
                summary = ""; notes = ""; guests = ""
            }
            message = ""; render()
        }.show()
    }
    private fun grantStillCurrent() = !grants.disconnectPending(email) && grants.version(email) == authorizationVersion

    override fun onRestart() {
        super.onRestart()
        remember()
        render()
    }

    internal open fun authorizeOrganizer() {
        busy = true; message = ""; render()
        val selected = email
        val request = AuthorizationRequest.builder().setAccount(Account(selected, "com.google"))
            .setRequestedScopes(GoogleEventGrants.scopes.map(::Scope)).build()
        Identity.getAuthorizationClient(this).authorize(request).addOnSuccessListener(this) { result ->
            if (email != selected) return@addOnSuccessListener
            if (result.hasResolution()) {
                try {
                    awaitingConsent = true
                    startIntentSenderForResult(requireNotNull(result.pendingIntent).intentSender, CONSENT, null, 0, 0, 0)
                } catch (_: Exception) { consentFailed() }
            } else accept(result)
        }.addOnFailureListener(this) { consentFailed() }
    }
    override fun onActivityResult(code: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(code, resultCode, data)
        if (code != CONSENT) return
        awaitingConsent = false
        if (resultCode != RESULT_OK || data == null) { consentFailed(); return }
        try { accept(Identity.getAuthorizationClient(this).getAuthorizationResultFromIntent(data)) }
        catch (_: Exception) { consentFailed() }
    }
    private fun consentFailed() {
        busy = false; awaitingConsent = false; token = null
        message = getString(R.string.google_event_consent_error)
        render()
    }
    private fun accept(result: AuthorizationResult) {
        val access = result.accessToken
        if (access == null || !grantStillCurrent() || !result.grantedScopes.containsAll(GoogleEventGrants.scopes)) { consentFailed(); return }
        loadTargets(access)
    }
    internal fun loadTargets(access: String) {
        val organizer = email
        busy = true; render()
        background {
            val result = runCatching { api.targets(organizer, access) }
            runOnUiThread {
                if (currentOwner() == null) { token = null; render(); return@runOnUiThread }
                if (isDestroyed || isFinishing || email != organizer) return@runOnUiThread
                busy = false
                if (!grantStillCurrent()) {
                    token = null; targets = emptyList(); message = getString(R.string.google_access_changed); render()
                    return@runOnUiThread
                }
                result.onSuccess { targets = it; token = access; message = "" }
                    .onFailure {
                        token = null
                        if (it is GoogleRejected && it.reconnect) {
                            Identity.getAuthorizationClient(this).clearToken(ClearTokenRequest.builder().setToken(access).build())
                        }
                        message = getString(if (it is GoogleRejected) it.textRes else R.string.google_event_load_error)
                    }
                render()
            }
        }
    }
    internal open fun background(work: () -> Unit) { Thread(work).start() }
    internal open fun refreshAccount(organizer: String) {
        AccountSync.run(applicationContext) {}
        ContentResolver.requestSync(Account(organizer, "com.google"), CalendarContract.AUTHORITY,
            Bundle().apply { putBoolean(ContentResolver.SYNC_EXTRAS_MANUAL, true) })
    }
    private fun save(request: EventSubmission, retry: Boolean) {
        remember()
        val formSnapshot = listOf(email, calendarID, firstDay, lastDay, start, end, zone, allDay, summary, notes, guests, addMeet)
        val access = token ?: return
        val session = currentOwner() ?: run { render(); return }
        if (busy || request.email != email) return
        if (!grantStillCurrent()) { render(); return }
        val expectedVersion = authorizationVersion
        attemptID = request.id
        busy = true; message = ""; render()
        background {
            val result = runCatching {
                check(!grants.disconnectPending(request.email) && grants.version(request.email) == expectedVersion) {
                    getString(R.string.google_access_changed)
                }
                journal.send(request, retry) { booking(session).send(api, request, access, retry) }
            }
            val refreshed = result.isSuccess && runCatching { refreshAccount(request.email) }.isSuccess
            runOnUiThread {
                if (isDestroyed || isFinishing) return@runOnUiThread
                busy = false
                result.onSuccess {
                    Toast.makeText(this, if (refreshed) getString(R.string.google_event_created, request.calendar)
                        else getString(R.string.google_event_created_no_sync, request.calendar),
                        Toast.LENGTH_LONG).show()
                    setResult(RESULT_OK); finish()
                }.onFailure {
                    if (journal.pending(email) == null) attemptID = null
                    if (it is GoogleRejected && it.textRes == R.string.schedule_overlap && !retry && journal.pending(email) == null && currentOwner() == session) {
                        android.app.AlertDialog.Builder(this)
                            .setTitle("Horario ocupado")
                            .setMessage("Ya tienes otra actividad en ese horario. ¿Quieres reservarlo de todos modos?")
                            .setNegativeButton("Revisar horario", null)
                            .setPositiveButton("Reservar de todos modos") { _, _ ->
                                remember()
                                val current = listOf(email, calendarID, firstDay, lastDay, start, end, zone, allDay, summary, notes, guests, addMeet)
                                if (currentOwner() == session && grantStillCurrent() && current == formSnapshot) save(request.confirmingConflict(), false)
                                else { message = "La reserva cambió. Revisa el horario e inténtalo de nuevo."; render() }
                            }.show()
                    }
                    if (it is GoogleRejected && it.reconnect) {
                        token = null
                        Identity.getAuthorizationClient(this).clearToken(ClearTokenRequest.builder().setToken(access).build())
                    }
                    message = when (it) {
                        is BookingConfirmationPending -> getString(R.string.schedule_sync_pending)
                        is GoogleRejected -> getString(it.textRes)
                        is IllegalStateException -> it.message.orEmpty()
                        else -> getString(R.string.google_event_unknown_save)
                    }
                    render()
                }
            }
        }
    }
}
