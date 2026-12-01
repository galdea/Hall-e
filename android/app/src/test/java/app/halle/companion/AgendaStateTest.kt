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
}
