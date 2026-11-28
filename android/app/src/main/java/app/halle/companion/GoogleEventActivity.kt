package app.halle.companion

import android.Manifest
import android.accounts.Account
import android.app.Activity
import android.app.AlertDialog
import android.app.DatePickerDialog
import android.app.TimePickerDialog
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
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
internal class EventJournal(context: Context) {
    private val prefs = context.getSharedPreferences("google-event-submissions", Context.MODE_PRIVATE)
    fun pending(email: String): EventSubmission? = prefs.getString(email, null)?.let(EventSubmission::decode)
    fun confirmed(email: String, id: String) = prefs.getString("created:" + email, null) == id
    fun discard(request: EventSubmission) = synchronized(active) {
        check(request.email !in active && pending(request.email) == request) { "Reopen the organizer and check its latest save." }
        clear(request)
    }
    fun send(request: EventSubmission, retry: Boolean, send: () -> Unit) {
        synchronized(active) {
            val existing = pending(request.email)
            check(if (retry) existing == request else existing == null) { "Reopen the organizer to see its pending event." }
            check(request.email !in active) { "This organizer already has a save in progress." }
            check(prefs.edit().putString(request.email, request.encode()).commit()) { "Phone storage is unavailable." }
            active += request.email
        }
        try {
            send()
            check(prefs.edit().remove(request.email).putString("created:" + request.email, request.id).commit()) {
                "Could not store confirmation. Check the saved request."
            }
        } catch (e: GoogleRejected) {
            if (!retry) clear(request)
            throw e
        } finally {
            synchronized(active) { active -= request.email }
        }
    }
    private fun clear(request: EventSubmission) {
        check(prefs.edit().remove(request.email).commit()) { "Could not clear the saved request. Reopen it to check Google's result." }
    }
    companion object { private val active = mutableSetOf<String>() }
}

open class GoogleEventActivity : Activity() {
    companion object {
        private const val READ = 41
        private const val CONSENT = 42
        private val scopes = listOf("https://www.googleapis.com/auth/calendar.calendarlist.readonly",
            "https://www.googleapis.com/auth/calendar.events")
        internal fun intent(context: Context, day: LocalDate) =
            Intent(context, GoogleEventActivity::class.java).putExtra("day", day.toString())
    }

    private lateinit var form: LinearLayout
    private lateinit var titleField: EditText
    private lateinit var noteField: EditText
    private lateinit var guestField: EditText
    private lateinit var zoneField: AutoCompleteTextView
    private val journal by lazy { EventJournal(this) }
    internal open val api = GoogleEventApi()
    private var email = ""
    private var token: String? = null
    private var targets = emptyList<GoogleTarget>()
    private var calendarID = ""
    private var firstDay = LocalDate.now()
    private var lastDay = firstDay
    private var start = LocalTime.of(9, 0)
    private var end = LocalTime.of(10, 0)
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
            allDay = it.getBoolean("allDay")
            start = LocalTime.parse(it.getString("start"))
            end = LocalTime.parse(it.getString("end"))
            awaitingConsent = it.getBoolean("awaitingConsent")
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
        out.putBoolean("allDay", allDay)
        out.putBoolean("awaitingConsent", awaitingConsent)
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
        label("New Google Calendar event").textSize = 23f
        button(if (email.isEmpty()) "Choose Google organizer" else "Organizer · " + email) { pickAccount() }
        val pending = if (email.isEmpty()) null else journal.pending(email)
        val previous = attemptID
        if (!busy && previous != null && pending == null) {
            label(if (journal.confirmed(email, previous)) "Google confirmed this event was created."
                else "This form was interrupted. Check the selected calendar before starting another event.")
            button("Close") { finish() }
            return
        }
        if (email.isNotEmpty() && token == null) {
            label("Allow Hall-e to list this account’s calendars and create events with guests.")
            button("Authorize " + email) { authorizeOrganizer() }
        }
        if (pending != null) {
            val body = JSONObject(pending.body)
            label("Saved request · " + pending.calendar)
            label(body.getString("summary"))
            val from = body.getJSONObject("start")
            label(from.optString("date").ifBlank { from.optString("dateTime") })
            label("Google may already have created this event. Checking uses the same event ID and guest list.")
            button("Check and retry same event", token != null) { save(pending, true) }
            button("Forget saved request…") {
                AlertDialog.Builder(this).setTitle("Have you checked this calendar?")
                    .setMessage("Forgetting only clears this phone’s retry record. An event or invitation already created by Google stays in place.")
                    .setNegativeButton("Keep request", null).setPositiveButton("Forget request") { _, _ ->
                        runCatching { journal.discard(pending) }.onSuccess { finish() }
                            .onFailure { message = it.message.orEmpty(); render() }
                    }.show()
            }
        } else if (token != null) {
            val chosen = targets.firstOrNull { it.id == calendarID }
            button(chosen?.let { "Calendar · " + it.name } ?: "Choose writable calendar", targets.isNotEmpty()) {
                remember()
                AlertDialog.Builder(this).setTitle("Writable calendars for " + email)
                    .setItems(targets.map { it.name + " · " + it.id }.toTypedArray()) { _, index ->
                        calendarID = targets[index].id; render()
                    }.show()
            }
            if (targets.isEmpty()) label("This account has no writable calendars.")
            titleField = field("Title", summary)
            val all = CheckBox(this).apply {
                text = "All day"
                isChecked = allDay
                isEnabled = !busy
                setOnCheckedChangeListener { _, checked -> remember(); allDay = checked; render() }
            }
            form.addView(all)
            button("Start date · " + firstDay) { pickDate(true) }
            if (!allDay) button("Start time · " + start) { pickTime(true) }
            button((if (allDay) "Last day · " else "End date · ") + lastDay) { pickDate(false) }
            if (!allDay) button("End time · " + end) { pickTime(false) }
            val zoneLabel = label("Time zone")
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
            noteField = field("Description (optional)", notes, true)
            guestField = field("Guest emails (comma separated, optional)", guests, true)
            showInputs = true
            button("Create event and invite guests", chosen != null) {
                remember()
                try {
                    val fields = EventFields(summary, firstDay, lastDay, start, end, zone, allDay, notes, guests)
                    save(EventSubmission.new(email, calendarID, fields), false)
                } catch (e: IllegalArgumentException) { message = e.message.orEmpty(); render() }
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
        }, initial.hour, initial.minute, android.text.format.DateFormat.is24HourFormat(this)).show()
    }

    internal open fun deviceAccounts(): List<String> {
        val column = CalendarContract.Calendars.ACCOUNT_NAME
        return contentResolver.query(CalendarContract.Calendars.CONTENT_URI, arrayOf(column),
            CalendarContract.Calendars.ACCOUNT_TYPE + " = ?", arrayOf("com.google"), null)?.use { cursor ->
            buildSet { while (cursor.moveToNext()) cursor.getString(0)?.takeIf(String::isNotBlank)?.let(::add) }.sorted()
        }.orEmpty()
    }
    private fun pickAccount() {
        if (checkSelfPermission(Manifest.permission.READ_CALENDAR) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.READ_CALENDAR), READ); return
        }
        val accounts = runCatching { deviceAccounts() }.getOrElse {
            message = "Could not read connected Google calendars. Check calendar access in Settings."; render(); return
        }
        if (accounts.isEmpty()) {
            message = "Connect a Google account with calendar sync enabled on this phone."; render(); return
        }
        AlertDialog.Builder(this).setTitle("Choose Google organizer").setItems(accounts.toTypedArray()) { _, i ->
            remember()
            val newEmail = accounts[i]
            if (newEmail != email) {
                email = newEmail; token = null; targets = emptyList(); calendarID = ""; attemptID = null
                summary = ""; notes = ""; guests = ""
            }
            message = ""; render()
        }.show()
    }
    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, permissions, results)
        if (code == READ && results.firstOrNull() == PackageManager.PERMISSION_GRANTED) pickAccount()
        else { message = "Allow calendar access to choose a Google account on this phone."; render() }
    }

    internal open fun authorizeOrganizer() {
        busy = true; message = ""; render()
        val selected = email
        val request = AuthorizationRequest.builder().setAccount(Account(selected, "com.google"))
            .setRequestedScopes(scopes.map(::Scope)).build()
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
        message = "Google access was unavailable or declined. Check Google Play services and authorize this account to continue."
        render()
    }
    private fun accept(result: AuthorizationResult) {
        val access = result.accessToken
        if (access == null || !result.grantedScopes.containsAll(scopes)) { consentFailed(); return }
        loadTargets(access)
    }
    internal fun loadTargets(access: String) {
        val organizer = email
        busy = true; render()
        background {
            val result = runCatching { api.targets(organizer, access) }
            runOnUiThread {
                if (isDestroyed || isFinishing || email != organizer) return@runOnUiThread
                busy = false
                result.onSuccess { targets = it; token = access; message = "" }
                    .onFailure {
                        token = null
                        if (it is GoogleRejected && it.reconnect) {
                            Identity.getAuthorizationClient(this).clearToken(ClearTokenRequest.builder().setToken(access).build())
                        }
                        message = it.message ?: "Could not load Google's calendars. Try again."
                    }
                render()
            }
        }
    }
    internal open fun background(work: () -> Unit) { Thread(work).start() }
    internal open fun refreshAccount(organizer: String) {
        ContentResolver.requestSync(Account(organizer, "com.google"), CalendarContract.AUTHORITY,
            Bundle().apply { putBoolean(ContentResolver.SYNC_EXTRAS_MANUAL, true) })
    }
    private fun save(request: EventSubmission, retry: Boolean) {
        val access = token ?: return
        if (busy || request.email != email) return
        attemptID = request.id
        busy = true; message = ""; render()
        background {
            val result = runCatching {
                journal.send(request, retry) { api.submit(request, access, retry) }
            }
            val refreshed = result.isSuccess && runCatching { refreshAccount(request.email) }.isSuccess
            runOnUiThread {
                if (isDestroyed || isFinishing) return@runOnUiThread
                busy = false
                result.onSuccess {
                    Toast.makeText(this, if (refreshed) "Created in " + request.calendar + ". Calendar sync requested."
                        else "Created in " + request.calendar + ". Refresh Google Calendar to sync this phone.",
                        Toast.LENGTH_LONG).show()
                    setResult(RESULT_OK); finish()
                }.onFailure {
                    if (journal.pending(email) == null) attemptID = null
                    if (it is GoogleRejected && it.reconnect) {
                        token = null
                        Identity.getAuthorizationClient(this).clearToken(ClearTokenRequest.builder().setToken(access).build())
                    }
                    message = when (it) {
                        is GoogleRejected, is IllegalStateException -> it.message.orEmpty()
                        else -> "Google could not confirm the save. Check and retry the same event when connected."
                    }
                    render()
                }
            }
        }
    }
}
