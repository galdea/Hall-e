package app.halle.companion

import android.Manifest
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.database.Cursor
import android.provider.CalendarContract
import android.util.Log
import androidx.core.content.ContextCompat
import java.net.URI

/** The phone's calendars and the ids currently shown, as one successful read of the provider saw them. */
internal class LoadedCalendars(val choices: List<CalendarChoice>, val selected: Set<Long>)

/** The agenda for a set of ranges plus why it looks that way; [events] is null when the provider could not be read. */
internal class AgendaResult(val status: AgendaStatus, val events: List<MeetingOccurrence>?)

internal data class DeviceCalendarOwner(val scope: String, val google: Set<String>) {
    fun includes(choice: CalendarChoice) = !choice.isGoogle || choice.account.lowercase(java.util.Locale.ROOT) in google
    fun includes(row: MeetingOccurrence) = row.deviceGoogleAccount?.lowercase(java.util.Locale.ROOT)?.let(google::contains) != false
}

class CalendarRepository internal constructor(private val context: Context, private val store: LocalStore, private val login: OrbitaLogin) {
    constructor(context: Context, store: LocalStore) : this(context, store, OrbitaLogin(context, AccountSessions(context)))

    private fun owner(): DeviceCalendarOwner? {
        val session = login.state().identity ?: return null
        val links = LinkedGoogleCalendars(context, session.scope)
        return DeviceCalendarOwner(session.scope, links.emails().intersect(links.roster().orEmpty().toSet()))
    }

    /** A picked Google calendar on the phone is visible only while its sign-in is linked to the current Imba-Context owner. */
    internal fun authorizedRows(rows: List<MeetingOccurrence>): List<MeetingOccurrence> {
        if (rows.isEmpty() || !hasPermission()) return emptyList()
        val current = owner() ?: return emptyList()
        return rows.filter(current::includes)
    }

    fun hasPermission(): Boolean = ContextCompat.checkSelfPermission(context, Manifest.permission.READ_CALENDAR) == PackageManager.PERMISSION_GRANTED

    /** Contextual, nonblocking discovery status for CalendarContract without triggering prompts on launch. */
    internal fun discoveryStatus(
        permissionBlocked: Boolean,
        exposedCalendarsCount: Int = 0,
    ): CalendarDiscoveryStatus = LocalDiscoveryState.evaluateCalendarDiscovery(
        readCalendarGranted = hasPermission(),
        permissionPermanentlyDenied = permissionBlocked,
        exposedCalendarsCount = exposedCalendarsCount,
    )

    fun calendars(): List<CalendarChoice> = load()?.choices.orEmpty()

    /**
     * For the calendar chooser: the phone's calendars and the ids currently selected, from one reconciled read, or
     * null when the provider could not be read (a failure is never shown as a phone without calendars).
     */
    internal fun chooserCalendars(): LoadedCalendars? =
        runCatching { load() }.getOrElse { reportFailure("calendars", it) }

    /**
     * Saves the chooser's answer under the same lock as every reconciliation. [shown] are the ids the dialog listed and
     * [checked] those left ticked; the rest of the choice is re-read from the store now (see [mergeChosenCalendars]),
     * so a calendar auto-selected while the dialog was open is not overwritten away.
     */
    internal fun saveSelection(shown: Set<Long>, checked: Set<Long>): Set<Long> {
        val current = owner() ?: return emptySet()
        if (!hasPermission()) return emptySet()
        val choices = runCatching { queryCalendars() }.getOrElse { reportFailure("calendars", it) } ?: return emptySet()
        val available = choices.map { it.id }.toSet()
        val displayed = choices.filter(current::includes).map { it.id }.toSet().intersect(shown)
        return synchronized(selectionLock) {
            val merged = mergeChosenCalendars(available, displayed, checked.intersect(displayed), store.selectedCalendarIds,
                store.seenCalendarIds, store.calendarsInitialized)
            store.calendarsExplicitlyNone = merged.selected.isEmpty()
            writeSelection(merged)
        }
    }

    /**
     * The events in [ranges], and the state behind them. A failed provider read returns null events so the caller can
     * keep the agenda it already showed; every other state returns an empty list, because it really is empty.
     */
    internal fun agenda(permissionBlocked: Boolean, ranges: List<Pair<Long, Long>>): AgendaResult {
        fun failed(calendars: Int = 0, selected: Int = 0) =
            AgendaResult(agendaStatus(true, permissionBlocked, queryFailed = true, calendars, selected), null)
        if (!hasPermission())
            return AgendaResult(agendaStatus(false, permissionBlocked, queryFailed = false, 0, 0), emptyList())
        val loaded = runCatching { load() }.getOrElse { reportFailure<LoadedCalendars>("calendars", it) } ?: return failed()
        val status = agendaStatus(true, permissionBlocked, queryFailed = false, loaded.choices.size, loaded.selected.size)
        if (status.state != AgendaState.OK) return AgendaResult(status, emptyList())
        val collected = mutableListOf<MeetingOccurrence>()
        for ((from, to) in ranges) {
            val part = runCatching { instances(loaded, from, to) }.getOrElse { reportFailure<List<MeetingOccurrence>>("instances", it) }
            collected += part ?: return failed(loaded.choices.size, loaded.selected.size)
        }
        return AgendaResult(status, authorizedRows(collected.distinctBy { it.occurrenceId }))
    }

    /**
     * Unchanged for the reminder paths: a failed provider read throws, as it did before the agenda states, so a
     * refresh aborts instead of cancelling every scheduled alarm. Only [agenda] turns a failure into a state.
     */
    fun events(fromMillis: Long, toMillis: Long): List<MeetingOccurrence> {
        val loaded = load() ?: return emptyList()
        if (loaded.selected.isEmpty()) return emptyList()
        return authorizedRows(instances(loaded, fromMillis, toMillis).orEmpty())
    }

    internal fun deviceBusy(start: java.time.Instant, end: java.time.Instant): Boolean {
        if (!hasPermission()) {
            val current = checkNotNull(owner())
            // Google availability is verified directly. Remember whether any selected device-only calendar also needs checking.
            check(!devicePreferences(current.scope).getBoolean("selected-device", false))
            return false
        }
        val loaded = checkNotNull(load())
        if (loaded.selected.isEmpty()) return false
        val zone = java.time.ZoneId.systemDefault()
        return checkNotNull(instances(loaded, start.toEpochMilli(), end.toEpochMilli(), busyOnly = true)).any { event ->
            val begin = java.time.Instant.ofEpochMilli(event.beginMillis)
            val until = java.time.Instant.ofEpochMilli(event.endMillis)
            fun dayBoundary(value: java.time.Instant) = value.atZone(java.time.ZoneOffset.UTC).toLocalDate().atStartOfDay(zone).toInstant()
            if (event.allDay) dayBoundary(begin) < end && dayBoundary(until) > start else begin < end && until > start
        }
    }

    /** Lists the phone's calendars and keeps the stored choice in step with them. Null means the read failed. */
    private fun load(): LoadedCalendars? {
        if (!hasPermission()) return null
        val current = owner() ?: return LoadedCalendars(emptyList(), emptySet())
        val choices = queryCalendars() ?: return null
        val selected = synchronized(selectionLock) {
            writeSelection(reconcileCalendarSelection(choices.map { it.id }.toSet(), store.selectedCalendarIds,
                store.seenCalendarIds, store.calendarsInitialized, explicitlyNone = store.calendarsExplicitlyNone))
        }
        val allowed = choices.filter(current::includes)
        val visible = selected.intersect(allowed.map { it.id }.toSet())
        val prefs = devicePreferences(current.scope)
        val local = allowed.any { !it.isGoogle && it.id in visible }
        if (prefs.getBoolean("selected-device", false) != local) prefs.edit().putBoolean("selected-device", local).apply()
        return LoadedCalendars(allowed, visible)
    }

    private fun devicePreferences(scope: String) = context.getSharedPreferences("orbita-device-calendars-$scope", Context.MODE_PRIVATE)

    /** Stores [next] (only what changed) and returns its selection. Callers hold [selectionLock]. */
    private fun writeSelection(next: CalendarSelection): Set<Long> {
        if (next.selected != store.selectedCalendarIds) store.selectedCalendarIds = next.selected
        if (next.seen != store.seenCalendarIds) store.seenCalendarIds = next.seen
        if (next.initialized != store.calendarsInitialized) store.calendarsInitialized = next.initialized
        if (next.selected.isNotEmpty() && store.calendarsExplicitlyNone) store.calendarsExplicitlyNone = false
        return next.selected
    }

    /**
     * Null when the provider returned no cursor; an empty list means the phone really has no calendars. A query that
     * throws still throws, so [events] behaves exactly as it did for the reminder paths.
     */
    private fun queryCalendars(): List<CalendarChoice>? {
        val projection = arrayOf(CalendarContract.Calendars._ID, CalendarContract.Calendars.CALENDAR_DISPLAY_NAME,
            CalendarContract.Calendars.ACCOUNT_NAME, CalendarContract.Calendars.OWNER_ACCOUNT,
            CalendarContract.Calendars.CALENDAR_COLOR, CalendarContract.Calendars.ACCOUNT_TYPE)
        val cursor = context.contentResolver.query(CalendarContract.Calendars.CONTENT_URI, projection, null, null,
            "${CalendarContract.Calendars.CALENDAR_DISPLAY_NAME} COLLATE NOCASE") ?: return reportFailure("calendars", null)
        val result = mutableListOf<CalendarChoice>()
        cursor.use {
            while (it.moveToNext()) result += CalendarChoice(it.long(0), it.string(1), it.string(2), it.string(3), it.getInt(4), it.string(5))
        }
        return result.toList()
    }

    /** Null when the provider returned no cursor, so an unreadable agenda is never mistaken for a free day. */
    private fun instances(loaded: LoadedCalendars, fromMillis: Long, toMillis: Long, busyOnly: Boolean = false): List<MeetingOccurrence>? {
        val choices = loaded.choices.associateBy { it.id }
        val selected = loaded.selected
        // Calendar all-day events are stored against UTC day boundaries. Pad the query so
        // dates on either side of the device's UTC offset can still be filtered correctly.
        val padding = 24L * 60 * 60 * 1000
        val uri = CalendarContract.Instances.CONTENT_URI.buildUpon()
            .appendPath((fromMillis - padding).toString()).appendPath((toMillis + padding).toString()).build()
        val ids = selected.joinToString(",") { "?" }
        val args = selected.map(Long::toString).toTypedArray()
        val projection = arrayOf(CalendarContract.Instances.EVENT_ID, CalendarContract.Instances.CALENDAR_ID,
            CalendarContract.Instances.BEGIN, CalendarContract.Instances.END, CalendarContract.Instances.TITLE,
            CalendarContract.Instances.EVENT_LOCATION, CalendarContract.Instances.ALL_DAY) +
            (if (busyOnly) arrayOf(CalendarContract.Events.AVAILABILITY) else emptyArray<String>())
        val cursor = context.contentResolver.query(uri, projection, "${CalendarContract.Instances.CALENDAR_ID} IN ($ids)",
            args, "${CalendarContract.Instances.BEGIN} ASC") ?: return reportFailure("instances", null)
        val base = mutableListOf<MeetingOccurrence>()
        cursor.use {
            while (it.moveToNext()) {
                if (busyOnly && !it.isNull(7) && it.getInt(7) == CalendarContract.Events.AVAILABILITY_FREE) continue
                val eventId = it.long(0)
                val calendarId = it.long(1)
                val choice = choices[calendarId] ?: continue
                if (calendarId !in selected) continue
                val details = eventDetails(eventId)
                base += MeetingOccurrence(calendarId, eventId, it.long(2), it.long(3),
                    it.string(4).ifBlank { "Untitled event" }, it.stringOrNull(5), it.getInt(6) != 0,
                    details.canceled, declined(eventId, choice.account), safeMeetingLink(details.customUri, details.description),
                    choice.name, iCalUid = details.uid, organizer = details.organizer,
                    deviceGoogleAccount = choice.account.takeIf { choice.isGoogle })
            }
        }
        return base.filterNot { it.canceled || it.declined }.distinctBy { it.occurrenceId }
    }

    /** Logs why a calendar read failed. Only the query and the failure type: never an event title or any other content. */
    private fun <T> reportFailure(query: String, error: Throwable?): T? {
        Log.w(TAG, "calendar $query query failed: " + (error?.javaClass?.simpleName ?: "no cursor"))
        return null
    }

    private data class EventDetails(val canceled: Boolean, val description: String?, val customUri: String?, val uid: String? = null, val organizer: String? = null)

    private fun eventDetails(eventId: Long): EventDetails {
        val uri = ContentUris.withAppendedId(CalendarContract.Events.CONTENT_URI, eventId)
        val projection = arrayOf(CalendarContract.Events.STATUS, CalendarContract.Events.DESCRIPTION,
            CalendarContract.Events.CUSTOM_APP_URI)
        // Some OEM providers omit UID_2445. Keep their calendar readable without guessing event identity.
        val extended = projection + arrayOf(CalendarContract.Events.UID_2445, CalendarContract.Events.ORGANIZER)
        val result = try { context.contentResolver.query(uri, extended, null, null, null) }
            catch (_: IllegalArgumentException) { context.contentResolver.query(uri, projection, null, null, null) }
        result?.use { cursor ->
            if (cursor.moveToFirst()) return EventDetails(cursor.getInt(0) == CalendarContract.Events.STATUS_CANCELED,
                cursor.stringOrNull(1), cursor.stringOrNull(2),
                cursor.getColumnIndex(CalendarContract.Events.UID_2445).takeIf { it >= 0 }?.let { cursor.stringOrNull(it) },
                cursor.getColumnIndex(CalendarContract.Events.ORGANIZER).takeIf { it >= 0 }?.let { cursor.stringOrNull(it) })
        }
        return EventDetails(false, null, null)
    }

    private fun declined(eventId: Long, accountName: String?): Boolean {
        if (accountName.isNullOrBlank()) return false
        val uri = CalendarContract.Attendees.CONTENT_URI
        val projection = arrayOf(CalendarContract.Attendees.ATTENDEE_EMAIL, CalendarContract.Attendees.ATTENDEE_STATUS)
        context.contentResolver.query(uri, projection, "${CalendarContract.Attendees.EVENT_ID} = ?",
            arrayOf(eventId.toString()), null)?.use { cursor ->
            while (cursor.moveToNext()) if (cursor.getString(0).equals(accountName, ignoreCase = true)
                && cursor.getInt(1) == CalendarContract.Attendees.ATTENDEE_STATUS_DECLINED) return true
        }
        return false
    }

    private fun safeMeetingLink(custom: String?, description: String?): String? {
        val candidates = listOfNotNull(custom) + Regex("https?://[^\\s<>\\\"]+").findAll(description.orEmpty()).map { it.value.trimEnd('.', ',', ')', ']') }.toList()
        return candidates.firstNotNullOfOrNull { raw ->
            runCatching {
                val uri = URI(raw)
                val host = uri.host?.lowercase() ?: return@runCatching null
                val allowed = host == "meet.google.com" || host.endsWith(".zoom.us") || host == "zoom.us"
                    || host == "teams.microsoft.com" || host == "teams.live.com" || host == "webex.com" || host.endsWith(".webex.com")
                if (uri.scheme == "https" && allowed) uri.toASCIIString() else null
            }.getOrNull()
        }
    }

    private fun Cursor.long(index: Int): Long = if (isNull(index)) 0 else getLong(index)
    private fun Cursor.string(index: Int): String = if (isNull(index)) "" else getString(index).orEmpty()
    private fun Cursor.stringOrNull(index: Int): String? = if (isNull(index)) null else getString(index)

    companion object {
        private const val TAG = "HalleCalendar"
        // The reminder paths build their own repository, so the stored choice is read and written under one lock.
        private val selectionLock = Any()
    }
}
