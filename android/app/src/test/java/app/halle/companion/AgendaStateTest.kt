package app.halle.companion

import org.junit.Assert.*
import org.junit.Test
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset

class AgendaStateTest {
    private fun status(permission: Boolean = true, blocked: Boolean = false, failed: Boolean = false,
                       calendars: Int = 2, selected: Int = 2) =
        agendaStatus(permission, blocked, failed, calendars, selected)

    @Test fun eachSilentlyEmptyAgendaGetsItsOwnState() {
        assertEquals(AgendaState.NO_PERMISSION, status(permission = false).state)
        assertEquals(AgendaState.PERMISSION_BLOCKED, status(permission = false, blocked = true).state)
        assertEquals(AgendaState.QUERY_FAILED, status(failed = true).state)
        assertEquals(AgendaState.NO_CALENDARS, status(calendars = 0, selected = 0).state)
        assertEquals(AgendaState.NONE_SELECTED, status(calendars = 3, selected = 0).state)
        assertEquals(AgendaState.OK, status(calendars = 3, selected = 1).state)
    }

    @Test fun permissionIsDecidedBeforeAnythingThatNeedsIt() {
        // Without permission nothing can be counted, so a stale count never turns into "no calendars".
        assertEquals(AgendaState.NO_PERMISSION, status(permission = false, calendars = 4, selected = 4).state)
        assertEquals(AgendaState.PERMISSION_BLOCKED, status(permission = false, blocked = true, failed = true).state)
        // A failed read reports nothing about the calendars, so it never becomes "no calendars" either.
        assertEquals(AgendaState.QUERY_FAILED, status(failed = true, calendars = 0, selected = 0).state)
        // The blocked flag only matters while the permission is missing.
        assertEquals(AgendaState.OK, status(blocked = true).state)
    }

    @Test fun countsReachTheCardOnlyWhenTheyMeanSomething() {
        assertEquals(AgendaStatus(AgendaState.NONE_SELECTED, 3, 0), status(calendars = 3, selected = 0))
        assertEquals(AgendaStatus(AgendaState.OK, 3, 2), status(calendars = 3, selected = 2))
        assertEquals(AgendaStatus(AgendaState.NO_PERMISSION, 0, 0), status(permission = false, calendars = 9, selected = 9))
        assertEquals(AgendaStatus(AgendaState.QUERY_FAILED, 0, 0), status(failed = true, calendars = -1, selected = -1))
    }

    @Test fun everyStateHasADistinctWireName() {
        val wires = AgendaState.values().map { it.wire }
        assertEquals(wires.size, wires.toSet().size)
        assertEquals(listOf("no_permission", "permission_blocked", "no_calendars", "none_selected", "query_failed", "ok"), wires)
    }

    @Test fun firstRunShowsEveryCalendarOnThePhone() {
        val first = reconcileCalendarSelection(setOf(1L, 2L), emptySet(), emptySet(), initialized = false)
        assertEquals(CalendarSelection(setOf(1L, 2L), setOf(1L, 2L), true), first)
    }

    @Test fun aPhoneWithoutCalendarsYetKeepsTheStoredChoice() {
        // Accounts may still be syncing; an empty listing must not wipe the selection or claim a first run is done.
        assertEquals(CalendarSelection(setOf(7L), setOf(7L, 8L), true),
            reconcileCalendarSelection(emptySet(), setOf(7L), setOf(7L, 8L), initialized = true))
        assertEquals(CalendarSelection(emptySet(), emptySet(), false),
            reconcileCalendarSelection(emptySet(), emptySet(), emptySet(), initialized = false))
    }

    @Test fun replacingEveryProviderIdRestoresLegacySelectionsButHonorsShowNone() {
        val live = setOf(7L, 8L)
        assertEquals(live, reconcileCalendarSelection(live, setOf(1L, 2L), emptySet(), true).selected)
        assertEquals(emptySet<Long>(), reconcileCalendarSelection(live, emptySet(), emptySet(), true).selected)
        assertEquals(emptySet<Long>(), reconcileCalendarSelection(live, emptySet(), setOf(1L, 2L), true).selected)
        // An install with selection history can honor an explicitly unchecked surviving calendar.
        assertEquals(setOf(8L), reconcileCalendarSelection(live, setOf(1L), setOf(1L, 7L), true).selected)
    }

    @Test fun aCalendarThatSyncsLaterIsSelected() {
        // G9: a Google calendar that appears after the first run used to stay invisible forever.
        val next = reconcileCalendarSelection(setOf(1L, 2L, 3L), setOf(1L, 2L), setOf(1L, 2L), initialized = true)
        assertEquals(setOf(1L, 2L, 3L), next.selected)
        assertEquals(setOf(1L, 2L, 3L), next.seen)
    }

    @Test fun aCalendarTheUserUncheckedStaysUnchecked() {
        val next = reconcileCalendarSelection(setOf(1L, 2L), setOf(1L), setOf(1L, 2L), initialized = true)
        assertEquals(setOf(1L), next.selected)
        // Even across many refreshes.
        assertEquals(setOf(1L), reconcileCalendarSelection(setOf(1L, 2L), next.selected, next.seen, true).selected)
    }

    @Test fun idsThatNoLongerExistAreDroppedInsteadOfEmptyingTheAgenda() {
        val next = reconcileCalendarSelection(setOf(2L), setOf(1L), setOf(1L, 2L), initialized = true)
        assertEquals("a removed calendar leaves no stored id behind", emptySet<Long>(), next.selected)
        // 2 was already offered and left unchecked, so it is not selected to fill the gap.
        assertEquals(setOf(1L, 2L), next.seen)
    }

    @Test fun upgradingFromABuildWithoutSeenIdsKeepsTheUsersChoice() {
        val next = reconcileCalendarSelection(setOf(1L, 2L, 3L), setOf(1L), emptySet(), initialized = true)
        assertEquals("every calendar present at upgrade counts as already offered", setOf(1L), next.selected)
        assertEquals(setOf(1L, 2L, 3L), next.seen)
        // A calendar that appears after the upgrade is selected as usual.
        assertEquals(setOf(1L, 4L), reconcileCalendarSelection(setOf(1L, 2L, 3L, 4L), next.selected, next.seen, true).selected)
    }

    @Test fun anEventSpanningDaysCoversEveryDayItOccupies() {
        val zone = ZoneId.of("America/Santiago")
        fun timed(from: String, to: String) = occurrence(
            LocalDate.parse(from.take(10)).atTime(from.takeLast(5).let(java.time.LocalTime::parse)).atZone(zone).toInstant().toEpochMilli(),
            LocalDate.parse(to.take(10)).atTime(to.takeLast(5).let(java.time.LocalTime::parse)).atZone(zone).toInstant().toEpochMilli(),
            allDay = false)
        // A meeting crossing midnight belongs to both days.
        assertEquals(LocalDate.parse("2026-12-04")..LocalDate.parse("2026-12-05"),
            occurrenceDays(timed("2026-12-04T23:00", "2026-12-05T00:30"), zone))
        // One ending exactly at midnight stops on the day it was held.
        assertEquals(LocalDate.parse("2026-12-04")..LocalDate.parse("2026-12-04"),
            occurrenceDays(timed("2026-12-04T22:00", "2026-12-05T00:00"), zone))
        assertEquals(LocalDate.parse("2026-12-04")..LocalDate.parse("2026-12-04"),
            occurrenceDays(timed("2026-12-04T09:00", "2026-12-04T10:00"), zone))
    }

    @Test fun multiDayAllDayEntriesUseTheirUtcDayBoundaries() {
        fun utcDay(date: String) = LocalDate.parse(date).atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli()
        // CalendarContract stores an all-day end as the UTC midnight after the last day.
        assertEquals(LocalDate.parse("2026-12-03")..LocalDate.parse("2026-12-05"),
            occurrenceDays(occurrence(utcDay("2026-12-03"), utcDay("2026-12-06"), allDay = true), ZoneId.of("America/Santiago")))
        assertEquals(LocalDate.parse("2026-12-03")..LocalDate.parse("2026-12-03"),
            occurrenceDays(occurrence(utcDay("2026-12-03"), utcDay("2026-12-04"), allDay = true), ZoneId.of("Pacific/Auckland")))
        // A broken entry whose end precedes its start still covers its own day.
        assertEquals(LocalDate.parse("2026-12-03")..LocalDate.parse("2026-12-03"),
            occurrenceDays(occurrence(utcDay("2026-12-03"), 0, allDay = true), ZoneOffset.UTC))
    }

    private fun occurrence(begin: Long, end: Long, allDay: Boolean) = MeetingOccurrence(
        calendarId = 1, eventId = 2, beginMillis = begin, endMillis = end, title = "Evento", location = null,
        allDay = allDay, canceled = false, declined = false, meetingUrl = null, calendarName = "Calendario")

    @Test fun calendarLabelsNameTheirAccountWhenItAddsSomething() {
        fun choice(name: String, account: String) = CalendarChoice(1, name, account, account, 0)
        assertEquals("Trabajo · ana@example.com", calendarChoiceLabel(choice("Trabajo", "ana@example.com")))
        assertEquals("ana@example.com", calendarChoiceLabel(choice("ana@example.com", "ana@example.com")))
        assertEquals("Ana@Example.com", calendarChoiceLabel(choice("Ana@Example.com", "ana@example.com")))
        assertEquals("Cumpleaños", calendarChoiceLabel(choice("Cumpleaños", "")))
        assertEquals("ana@example.com", calendarChoiceLabel(choice("  ", "ana@example.com")))
        assertEquals("Calendario", calendarChoiceLabel(choice("", "")))
    }

    // --- Calendar chooser ---------------------------------------------------------------------------------------

    @Test fun aCalendarThatAppearsWhileTheChooserIsOpenStaysSelected() {
        // The dialog showed 1 and 2. Meanwhile a reminder refresh reconciled and auto-selected 3, marking it seen.
        val saved = mergeChosenCalendars(available = setOf(1L, 2L, 3L), shown = setOf(1L, 2L), checked = setOf(1L, 2L),
            storedSelected = setOf(1L, 2L, 3L), storedSeen = setOf(1L, 2L, 3L), initialized = true)
        assertEquals("the chooser does not overwrite a calendar it never showed", setOf(1L, 2L, 3L), saved.selected)
        assertEquals(setOf(1L, 2L, 3L), saved.seen)
        // Not reconciled yet: 3 is first listed at save time and is selected as any new calendar would be.
        val unseen = mergeChosenCalendars(setOf(1L, 2L, 3L), setOf(1L, 2L), setOf(2L), setOf(1L, 2L), setOf(1L, 2L), true)
        assertEquals(setOf(2L, 3L), unseen.selected)
        assertEquals(setOf(1L, 2L, 3L), unseen.seen)
    }

    @Test fun aCalendarTheUserUnchecksInTheChooserStaysUnchecked() {
        val saved = mergeChosenCalendars(setOf(1L, 2L), shown = setOf(1L, 2L), checked = setOf(1L),
            storedSelected = setOf(1L, 2L), storedSeen = setOf(1L, 2L), initialized = true)
        assertEquals(setOf(1L), saved.selected)
        assertEquals(setOf(1L), reconcileCalendarSelection(setOf(1L, 2L), saved.selected, saved.seen, saved.initialized).selected)
        // Checking a calendar that was unselected when the dialog opened selects it.
        assertEquals(setOf(1L, 2L), mergeChosenCalendars(setOf(1L, 2L), setOf(1L, 2L), setOf(1L, 2L), setOf(1L), setOf(1L, 2L), true).selected)
    }

    @Test fun aCalendarRemovedWhileTheChooserIsOpenIsDropped() {
        // The user kept 2 checked, but its account was removed before Guardar.
        val saved = mergeChosenCalendars(available = setOf(1L), shown = setOf(1L, 2L), checked = setOf(1L, 2L),
            storedSelected = setOf(1L, 2L), storedSeen = setOf(1L, 2L), initialized = true)
        assertEquals(setOf(1L), saved.selected)
        // A save-time listing that came back empty (failed or still syncing) keeps the user's decision instead.
        assertEquals(setOf(1L, 2L), mergeChosenCalendars(emptySet(), setOf(1L, 2L), setOf(1L, 2L), setOf(1L), setOf(1L, 2L), true).selected)
        // Ids the dialog never listed cannot be checked through it.
        assertEquals(setOf(1L), mergeChosenCalendars(setOf(1L, 9L), setOf(1L), setOf(1L, 9L), emptySet(), setOf(1L, 9L), true).selected)
    }

    @Test fun anEmptyChoiceStaysEmpty() {
        val saved = mergeChosenCalendars(setOf(1L, 2L), shown = setOf(1L, 2L), checked = emptySet(),
            storedSelected = setOf(1L, 2L), storedSeen = setOf(1L, 2L), initialized = true)
        assertEquals(CalendarSelection(emptySet(), setOf(1L, 2L), true), saved)
        // Later refreshes do not refill it, and the agenda says none are selected rather than "free day".
        assertEquals(emptySet<Long>(), reconcileCalendarSelection(setOf(1L, 2L), saved.selected, saved.seen, saved.initialized).selected)
        assertEquals(AgendaState.NONE_SELECTED, agendaStatus(true, false, false, 2, saved.selected.size).state)
        // Even an uninitialized store records the choice as made, so a first-run reconcile cannot select everything.
        assertEquals(CalendarSelection(emptySet(), setOf(1L, 2L), true),
            mergeChosenCalendars(setOf(1L, 2L), setOf(1L, 2L), emptySet(), emptySet(), emptySet(), initialized = false))
    }

    @Test fun aFailedCalendarReadIsNotAPhoneWithoutCalendars() {
        val choice = CalendarChoice(1, "Trabajo", "ana@example.com", "ana@example.com", 0)
        assertEquals(CalendarChooserView.READ_FAILED, calendarChooserView(null))
        assertEquals(CalendarChooserView.NO_CALENDARS, calendarChooserView(LoadedCalendars(emptyList(), emptySet())))
        assertEquals(CalendarChooserView.CHOOSE, calendarChooserView(LoadedCalendars(listOf(choice), emptySet())))
        assertEquals("No se pudieron leer los calendarios", MainActivity.CALENDARS_READ_FAILED)
    }

    @Test fun theMorningGateIsAReadOnlyDateCheck() {
        val today = LocalDate.parse("2026-12-01")
        assertTrue(morningSummaryPending(null, today))
        assertTrue(morningSummaryPending("2026-11-30", today))
        assertFalse(morningSummaryPending("2026-12-01", today))
    }
}
