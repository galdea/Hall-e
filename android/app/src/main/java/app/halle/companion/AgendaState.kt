package app.halle.companion

import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset

/**
 * Why the agenda looks the way it does. Every state but [OK] has its own card and action in Órbita, so a schedule
 * Imba-Context cannot read is never shown as a free day. [wire] is what the bridge snapshot carries to the page.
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

/** The stored calendar choice after the phone's calendars were listed; [seen] is every id Imba-Context has ever offered. */
internal data class CalendarSelection(val selected: Set<Long>, val seen: Set<Long>, val initialized: Boolean)

/**
 * Keeps the stored selection honest as the phone's calendars change. A calendar that appears for the first time is
 * selected (a Google account that finishes syncing after the first run is otherwise never shown), one the user
 * unchecked stays unchecked, and ids that no longer exist are dropped instead of silently emptying the agenda.
 *
 * An empty [available] changes nothing: the accounts may still be syncing, and a stored choice must survive that.
 * [storedSeen] empty on an initialized install is an upgrade from a build that remembered no ids, so today's
 * calendars count as already seen when any selected id still exists. If all selected ids were
 * replaced on such an upgrade, there is no prior list to distinguish them and we select the live
 * calendars again. A saved empty selection means the user chose to show none.
 */
internal fun reconcileCalendarSelection(
    available: Set<Long>,
    storedSelected: Set<Long>,
    storedSeen: Set<Long>,
    initialized: Boolean,
    explicitlyNone: Boolean = storedSelected.isEmpty(),
): CalendarSelection {
    if (available.isEmpty()) return CalendarSelection(storedSelected, storedSeen, initialized)
    if (!initialized) return CalendarSelection(available, available, true)
    if (storedSelected.isEmpty() && explicitlyNone) return CalendarSelection(emptySet(), storedSeen + available, true)
    if (storedSeen.isEmpty()) {
        val surviving = storedSelected.intersect(available)
        return CalendarSelection(surviving.ifEmpty { available }, available, true)
    }
    return CalendarSelection((storedSelected + (available - storedSeen)).intersect(available), storedSeen + available, true)
}

/**
 * The stored choice after the user pressed Guardar in the calendar chooser. The dialog only speaks for the calendars it
 * [shown]: checked ones ([checked]) are selected and the rest unchecked. Everything else comes from the store as it is
 * now, not as it was when the dialog opened, so a calendar that synced (and was auto-selected by another
 * reconciliation) while the dialog was open is kept, and one first listed at save time is selected as usual.
 * [available] is a fresh listing taken at save time: ids missing from it are dropped, except when it is empty (a failed
 * or still-syncing read must not lose the user's choice). The shown ids are recorded as seen, and the choice counts as
 * initialized, so an empty selection stays empty instead of being refilled by a first-run reconciliation.
 */
internal fun mergeChosenCalendars(
    available: Set<Long>,
    shown: Set<Long>,
    checked: Set<Long>,
    storedSelected: Set<Long>,
    storedSeen: Set<Long>,
    initialized: Boolean,
): CalendarSelection {
    val base = reconcileCalendarSelection(available, storedSelected, storedSeen, initialized)
    val selected = (base.selected - shown) + checked.intersect(shown)
    return CalendarSelection(if (available.isEmpty()) selected else selected.intersect(available), base.seen + shown, true)
}

/** What the calendar chooser opens with: a failed read is not a phone without calendars. */
internal enum class CalendarChooserView { READ_FAILED, NO_CALENDARS, CHOOSE }

internal fun calendarChooserView(loaded: LoadedCalendars?): CalendarChooserView = when {
    loaded == null -> CalendarChooserView.READ_FAILED
    loaded.choices.isEmpty() -> CalendarChooserView.NO_CALENDARS
    else -> CalendarChooserView.CHOOSE
}

/**
 * Whether the morning overview may still be shown on [today], given the date it was last shown. A cheap read of a
 * stored date, so a day already summarised never touches the calendar provider.
 */
internal fun morningSummaryPending(lastShown: String?, today: LocalDate): Boolean = lastShown != today.toString()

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
