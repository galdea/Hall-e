package app.halle.companion

import android.Manifest
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.database.Cursor
import android.provider.CalendarContract
import androidx.core.content.ContextCompat
import java.util.UUID

/** A deliberately local bridge between calendars already synced by Android. It never sends RSVPs. */
internal class LocalCalendarProtection(private val context: Context, private val scope: String) {
    data class CalendarChoice(val id: Long, val name: String, val account: String, val provider: String)
    private data class Event(val id: Long, val calendarId: Long, val start: Long, val end: Long,
        val title: String, val notes: String, val availability: Int, val status: Int, val allDay: Boolean,
        val timezone: String, val attendeeCount: Int, val selfDeclined: Boolean, val edited: Boolean = false)

    private val prefs get() = context.getSharedPreferences("local_calendar_protection", Context.MODE_PRIVATE)
    private val enabledKey get() = "enabled:$scope"
    private val calendarsKey get() = "calendars:$scope"
    private val cloudActiveKey get() = "cloud_active:$scope"
    private fun ownedEventKey(id: Long) = "owned:$installId:$id"
    private val installId: String get() = prefs.getString("install_id:$scope", null) ?: UUID.randomUUID().toString().also {
        prefs.edit().putString("install_id:$scope", it).apply()
    }
    private val marker get() = "Imba Context · local-protection:$installId"
    var enabled: Boolean
        get() = prefs.getBoolean(enabledKey, false)
        set(value) { prefs.edit().putBoolean(enabledKey, value).apply() }
    var cloudActive: Boolean
        get() = prefs.getBoolean(cloudActiveKey, true)
        set(value) { prefs.edit().putBoolean(cloudActiveKey, value).apply() }
    val selectedIds: Set<Long>
        get() = prefs.getStringSet(calendarsKey, emptySet()).orEmpty().mapNotNull { it.toLongOrNull() }.toSet()

    fun hasReadWritePermission(): Boolean = ContextCompat.checkSelfPermission(context, Manifest.permission.READ_CALENDAR) == PackageManager.PERMISSION_GRANTED &&
        ContextCompat.checkSelfPermission(context, Manifest.permission.WRITE_CALENDAR) == PackageManager.PERMISSION_GRANTED

    fun choices(): List<CalendarChoice> {
        if (!hasReadWritePermission()) return emptyList()
        val result = mutableListOf<CalendarChoice>()
        val projection = arrayOf(CalendarContract.Calendars._ID, CalendarContract.Calendars.CALENDAR_DISPLAY_NAME,
            CalendarContract.Calendars.ACCOUNT_NAME, CalendarContract.Calendars.ACCOUNT_TYPE, CalendarContract.Calendars.CALENDAR_ACCESS_LEVEL,
            CalendarContract.Calendars.VISIBLE, CalendarContract.Calendars.SYNC_EVENTS)
        context.contentResolver.query(CalendarContract.Calendars.CONTENT_URI, projection, null, null, null)?.use { c ->
            while (c.moveToNext()) {
                val access = c.getInt(4)
                val provider = c.getString(3)?.lowercase().orEmpty()
                val account = c.getString(2).orEmpty()
                val recognized = provider.contains("google") || provider.contains("microsoft") || provider.contains("exchange") ||
                    provider.contains("outlook") || account.contains("outlook", true) || account.contains("hotmail", true)
                if (access < CalendarContract.Calendars.CAL_ACCESS_CONTRIBUTOR || c.getInt(5) == 0 || c.getInt(6) == 0 || !recognized) continue
                result += CalendarChoice(c.getLong(0), c.getString(1).orEmpty().ifBlank { account }, account,
                    when { provider.contains("google") -> "Google"; provider.contains("microsoft") || provider.contains("outlook") || provider.contains("exchange") -> "Outlook"; else -> "Calendar" })
            }
        }
        return result
    }

    fun saveSelection(ids: Set<Long>) = synchronized(syncLock) {
        require(ids.size >= 2) { "Choose at least two writable calendars." }
        val allowed = choices().map { it.id }.toSet()
        require(ids.all { it in allowed }) { "One selected calendar is no longer writable." }
        val deselected = selectedIds - ids
        if (deselected.isNotEmpty() && hasReadWritePermission()) {
            readEvents(deselected, System.currentTimeMillis(), System.currentTimeMillis() + HORIZON).filter { it.notes == marker && it.title == BUSY_TITLE && safeOwned(it) }
                .forEach { event ->
                    val count = context.contentResolver.delete(CalendarContract.Events.CONTENT_URI,
                        "${CalendarContract.Events._ID}=? AND ${CalendarContract.Events.CALENDAR_ID}=? AND ${CalendarContract.Events.TITLE}=? AND ${CalendarContract.Events.DESCRIPTION}=? AND ${CalendarContract.Events.DTSTART}=? AND ${CalendarContract.Events.DTEND}=?",
                        arrayOf(event.id.toString(), event.calendarId.toString(), BUSY_TITLE, marker, event.start.toString(), event.end.toString()))
                    if (count > 0) prefs.edit().remove(ownedEventKey(event.id)).apply()
                }
        }
        prefs.edit().putStringSet(calendarsKey, ids.map(Long::toString).toSet()).apply()
    }

    /** Synchronize generic busy intervals for a bounded horizon. Call from a worker thread. */
    fun synchronize(): Int = synchronized(syncLock) {
        if (!enabled || cloudActive || !hasReadWritePermission()) return 0
        val selected = selectedIds
        val calendars = choices().map { it.id }.filter { it in selected }.toSet()
        if (calendars.size < 2 || calendars.size != selected.size) return 0
        val now = System.currentTimeMillis()
        // Match the desktop bridge's near-term window. Old and distant events are not copied.
        val from = now
        val until = now + HORIZON
        val all = readEvents(calendars, from, until)
        val sources = all.filter { !it.isImba() && it.status != CalendarContract.Events.STATUS_CANCELED && !it.selfDeclined && !it.allDay && it.end > now &&
            it.end > it.start && it.availability != CalendarContract.Events.AVAILABILITY_FREE }
        val own = all.filter { it.notes == marker && it.title == BUSY_TITLE && safeOwned(it) }
        var changes = 0

        // A private block is retained only while another calendar still has a real busy event for
        // exactly that interval. An edited block fails the ownership checks above and is untouched.
        for (block in own) {
            val sourceStillExists = sources.any { it.calendarId != block.calendarId && it.start == block.start && it.end == block.end }
            if (!sourceStillExists && block.calendarId in calendars && safeOwned(block)) {
                if (context.contentResolver.delete(CalendarContract.Events.CONTENT_URI,
                    "${CalendarContract.Events._ID}=? AND ${CalendarContract.Events.CALENDAR_ID}=? AND ${CalendarContract.Events.TITLE}=? AND ${CalendarContract.Events.DESCRIPTION}=? AND ${CalendarContract.Events.DTSTART}=? AND ${CalendarContract.Events.DTEND}=?",
                    arrayOf(block.id.toString(), block.calendarId.toString(), BUSY_TITLE, marker, block.start.toString(), block.end.toString())) > 0) {
                    prefs.edit().remove(ownedEventKey(block.id)).apply(); changes++
                }
            }
        }

        val live = readEvents(calendars, from, until)
        val validSources = live.filter { !it.isImba() && it.status != CalendarContract.Events.STATUS_CANCELED && !it.selfDeclined && !it.allDay && it.end > now &&
            it.end > it.start && it.availability != CalendarContract.Events.AVAILABILITY_FREE }
        val intervals = validSources.map { it.start to it.end }.distinct()
        val currentOwn = live.filter { it.notes == marker && it.title == BUSY_TITLE && safeOwned(it) }
        for ((start, end) in intervals) for (calendarId in calendars) {
            val blocked = live.any { it.calendarId == calendarId && it.status != CalendarContract.Events.STATUS_CANCELED &&
                !it.selfDeclined && !it.allDay && CalendarOccurrence(it.calendarId, it.id, it.start, it.end).covers(start, end) && it.availability != CalendarContract.Events.AVAILABILITY_FREE }
            if (blocked) continue
            if (currentOwn.any { it.calendarId == calendarId && it.start == start && it.end == end && safeOwned(it) }) continue
            val values = ContentValues().apply {
                put(CalendarContract.Events.CALENDAR_ID, calendarId)
                put(CalendarContract.Events.TITLE, BUSY_TITLE)
                put(CalendarContract.Events.DESCRIPTION, marker)
                put(CalendarContract.Events.DTSTART, start)
                put(CalendarContract.Events.DTEND, end)
                put(CalendarContract.Events.EVENT_TIMEZONE, java.util.TimeZone.getDefault().id)
                put(CalendarContract.Events.ALL_DAY, 0)
                put(CalendarContract.Events.AVAILABILITY, CalendarContract.Events.AVAILABILITY_BUSY)
                put(CalendarContract.Events.ACCESS_LEVEL, CalendarContract.Events.ACCESS_PRIVATE)
                put(CalendarContract.Events.HAS_ALARM, 0)
                put(CalendarContract.Events.HAS_ATTENDEE_DATA, 0)
                put(CalendarContract.Events.STATUS, CalendarContract.Events.STATUS_CONFIRMED)
            }
            val inserted = context.contentResolver.insert(CalendarContract.Events.CONTENT_URI, values)
            if (inserted != null) {
                val id = ContentUris.parseId(inserted)
                val event = Event(id, calendarId, start, end, BUSY_TITLE, marker, CalendarContract.Events.AVAILABILITY_BUSY,
                    CalendarContract.Events.STATUS_CONFIRMED, false, java.util.TimeZone.getDefault().id, 0, false)
                prefs.edit().putString(ownedEventKey(id), fingerprint(event)).apply()
                changes++
            }
        }
        return changes
    }

    /** Disable and remove only unchanged blocks bearing this install's private marker. */
    fun disableAndRemoveOwned(): Int = synchronized(syncLock) {
        enabled = false
        if (!hasReadWritePermission()) return 0
        val writable = choices().map { it.id }.toSet().intersect(selectedIds)
        var removed = 0
        readEvents(writable, System.currentTimeMillis(), System.currentTimeMillis() + HORIZON).filter { it.notes == marker && it.title == BUSY_TITLE }
            .forEach { event -> if (safeOwned(event)) {
                val count = context.contentResolver.delete(CalendarContract.Events.CONTENT_URI,
                    "${CalendarContract.Events._ID}=? AND ${CalendarContract.Events.CALENDAR_ID}=? AND ${CalendarContract.Events.TITLE}=? AND ${CalendarContract.Events.DESCRIPTION}=? AND ${CalendarContract.Events.DTSTART}=? AND ${CalendarContract.Events.DTEND}=?",
                    arrayOf(event.id.toString(), event.calendarId.toString(), BUSY_TITLE, marker, event.start.toString(), event.end.toString()))
                if (count > 0) { prefs.edit().remove(ownedEventKey(event.id)).apply(); removed += count }
            } }
        return removed
    }

    private fun safeOwned(event: Event): Boolean = !event.edited && event.notes == marker && event.title == BUSY_TITLE && event.attendeeCount == 0 && !event.allDay &&
        event.availability == CalendarContract.Events.AVAILABILITY_BUSY && event.status == CalendarContract.Events.STATUS_CONFIRMED && event.start < event.end &&
        prefs.getString(ownedEventKey(event.id), null) == fingerprint(event)

    private fun fingerprint(event: Event) = listOf(event.calendarId, event.title, event.notes, event.start, event.end,
        event.availability, event.status, event.allDay, event.attendeeCount).joinToString("|")

    private fun Event.isImba(): Boolean = notes.contains("Imba Context ·", true) || title.startsWith("Imba Context", true) ||
        (title == BUSY_TITLE && notes.contains("Imba", true))

    private fun readEvents(calendarIds: Set<Long>?, from: Long, until: Long): List<Event> {
        if (!hasReadWritePermission() || calendarIds.isNullOrEmpty()) return emptyList()
        val uri = CalendarContract.Instances.CONTENT_URI.buildUpon().appendPath(from.toString()).appendPath(until.toString()).build()
        val projection = arrayOf(CalendarContract.Instances.EVENT_ID, CalendarContract.Instances.CALENDAR_ID,
            CalendarContract.Instances.BEGIN, CalendarContract.Instances.END, CalendarContract.Events.TITLE,
            CalendarContract.Events.DESCRIPTION, CalendarContract.Events.AVAILABILITY, CalendarContract.Events.STATUS,
            CalendarContract.Events.ALL_DAY, CalendarContract.Events.EVENT_TIMEZONE)
        val extendedProjection = projection + arrayOf(CalendarContract.Events.SELF_ATTENDEE_STATUS,
            CalendarContract.Events.RRULE, CalendarContract.Events.RDATE, CalendarContract.Events.EVENT_LOCATION,
            CalendarContract.Events.HAS_ALARM, CalendarContract.Events.ACCESS_LEVEL)
        val selection = calendarIds.joinToString(" OR ") { "${CalendarContract.Instances.CALENDAR_ID}=?" }
        val args = calendarIds.map(Long::toString).toTypedArray()
        val rows = mutableListOf<Event>()
        checkNotNull(context.contentResolver.query(uri, extendedProjection, selection, args, null)).use { c ->
            while (c.moveToNext()) {
                val eventId = c.getLong(0)
                val attendees = if (c.getString(5) == marker) attendeeCount(eventId) else 0
                rows += Event(eventId, c.getLong(1), c.getLong(2), c.getLong(3), c.getString(4).orEmpty(),
                    c.getString(5).orEmpty(), c.getInt(6), c.getInt(7), c.getInt(8) != 0, c.getString(9).orEmpty(), attendees,
                    c.getInt(10) == CalendarContract.Attendees.ATTENDEE_STATUS_DECLINED,
                    (11..13).any { !c.getString(it).isNullOrEmpty() } || c.getInt(14) != 0 ||
                        c.getInt(15) != CalendarContract.Events.ACCESS_PRIVATE)
            }
        }
        return rows.distinctBy { CalendarOccurrence(it.calendarId, it.id, it.start, it.end) }
    }

    private fun attendeeCount(eventId: Long): Int {
        val uri = CalendarContract.Attendees.CONTENT_URI
        return context.contentResolver.query(uri, arrayOf(CalendarContract.Attendees._ID),
            "${CalendarContract.Attendees.EVENT_ID}=?", arrayOf(eventId.toString()), null)?.use(Cursor::getCount) ?: -1
    }

    companion object {
        const val BUSY_TITLE = "Ocupado"
        private const val HORIZON = 21L * 24 * 60 * 60 * 1000
        private val syncLock = Any()
    }
}

// Recurrences share an event ID. The provider expands them to different time ranges.
internal data class CalendarOccurrence(val calendar: Long, val event: Long, val start: Long, val end: Long) {
    fun covers(from: Long, until: Long) = start <= from && end >= until
}
