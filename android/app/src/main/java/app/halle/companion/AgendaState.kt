package app.halle.companion

import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset

/**
 * Why the agenda looks the way it does. Every state but [OK] has its own card and action in Órbita, so a schedule
 * Hall-e cannot read is never shown as a free day. [wire] is what the bridge snapshot carries to the page.
 */
internal enum class AgendaState(val wire: String) {
    NO_PERMISSION("no_permission"),
    PERMISSION_BLOCKED("permission_blocked"),
    NO_CALENDARS("no_calendars"),
    NONE_SELECTED("none_selected"),
    QUERY_FAILED("query_failed"),
    OK("ok"),
}

/** The agenda state plus the counts the page's copy and actions need. */
internal data class AgendaStatus(val state: AgendaState, val calendarCount: Int = 0, val selectedCount: Int = 0)

/**
 * Pure decision behind every agenda card. Permission comes first because nothing can be counted without it, then a
 * failed provider read (whose counts mean nothing), then the two empty-by-configuration cases.
 * [permissionBlocked] is the remembered outcome of a denied request: Android will no longer show its dialog.
 */
internal fun agendaStatus(
    hasPermission: Boolean,
    permissionBlocked: Boolean,
    queryFailed: Boolean,
    calendarCount: Int,
    selectedCount: Int,
): AgendaStatus = when {
    !hasPermission -> AgendaStatus(if (permissionBlocked) AgendaState.PERMISSION_BLOCKED else AgendaState.NO_PERMISSION)
    queryFailed -> AgendaStatus(AgendaState.QUERY_FAILED, calendarCount.coerceAtLeast(0), selectedCount.coerceAtLeast(0))
    calendarCount <= 0 -> AgendaStatus(AgendaState.NO_CALENDARS)
    selectedCount <= 0 -> AgendaStatus(AgendaState.NONE_SELECTED, calendarCount, 0)
    else -> AgendaStatus(AgendaState.OK, calendarCount, selectedCount)
}

/** The stored calendar choice after the phone's calendars were listed; [seen] is every id Hall-e has ever offered. */
internal data class CalendarSelection(val selected: Set<Long>, val seen: Set<Long>, val initialized: Boolean)

/**
 * Keeps the stored selection honest as the phone's calendars change. A calendar that appears for the first time is
 * selected (a Google account that finishes syncing after the first run is otherwise never shown), one the user
 * unchecked stays unchecked, and ids that no longer exist are dropped instead of silently emptying the agenda.
 *
 * An empty [available] changes nothing: the accounts may still be syncing, and a stored choice must survive that.
 * [storedSeen] empty on an initialized install is an upgrade from a build that remembered no ids, so today's
 * calendars count as already seen and the user's unchecked ones are not selected again.
 */
internal fun reconcileCalendarSelection(
    available: Set<Long>,
    storedSelected: Set<Long>,
    storedSeen: Set<Long>,
    initialized: Boolean,
): CalendarSelection {
    if (available.isEmpty()) return CalendarSelection(storedSelected, storedSeen, initialized)
    if (!initialized) return CalendarSelection(available, available, true)
    if (storedSeen.isEmpty()) return CalendarSelection(storedSelected.intersect(available), available, true)
    return CalendarSelection((storedSelected + (available - storedSeen)).intersect(available), storedSeen + available, true)
}

/**
 * The days a calendar occurrence covers. All-day entries are stored against UTC day boundaries; a timed one belongs
 * to the phone's zone. Both ends are inclusive, and an event that ends exactly at midnight stops on the day before,
 * so a two-day trip or a meeting running past midnight appears on every day it actually occupies.
 */
internal fun occurrenceDays(event: MeetingOccurrence, zone: ZoneId = ZoneId.systemDefault()): ClosedRange<LocalDate> {
    val days = if (event.allDay) ZoneOffset.UTC else zone
    fun day(millis: Long) = Instant.ofEpochMilli(millis).atZone(days).toLocalDate()
    val start = day(event.beginMillis)
    return start..maxOf(start, day(maxOf(event.beginMillis, event.endMillis - 1)))
}

/**
 * "Nombre · cuenta" for the calendar chooser, so two calendars with the same name are told apart. The account is
 * left out when it repeats the name or is missing.
 */
internal fun calendarChoiceLabel(choice: CalendarChoice): String {
    val account = choice.account.trim()
    val name = choice.name.trim().ifEmpty { account.ifEmpty { "Calendario" } }
    return if (account.isEmpty() || account.equals(name, ignoreCase = true)) name else "$name · $account"
}
