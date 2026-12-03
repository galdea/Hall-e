package app.halle.companion

import org.junit.Assert.*
import org.junit.Test

class CalendarSelectionTest {
    @Test fun firstRunSelectsEveryCalendarOnTheDevice() {
        assertEquals(setOf(1L, 2L), reconcileCalendarSelection(emptySet(), initialized = false, live = listOf(1L, 2L)))
    }

    @Test fun aStoredSelectionThatStillMatchesIsLeftAlone() {
        assertNull(reconcileCalendarSelection(setOf(2L), initialized = true, live = listOf(1L, 2L)))
        // A calendar that disappeared does not invalidate the rest of the selection.
        assertNull(reconcileCalendarSelection(setOf(2L, 9L), initialized = true, live = listOf(1L, 2L)))
    }

    @Test fun selectionWhoseIdsNoLongerExistIsRebuiltFromTheLiveCalendars() {
        // Removing and re-adding a sync account gives every calendar a new row id,
        // which left the agenda permanently empty with no way to notice.
        assertEquals(setOf(7L, 8L), reconcileCalendarSelection(setOf(1L, 2L), initialized = true, live = listOf(7L, 8L)))
    }

    @Test fun anEmptySelectionAndAnEmptyDeviceAreBothLeftAlone() {
        // "Show none" is a choice the picker can save; it must not be undone.
        assertNull(reconcileCalendarSelection(emptySet(), initialized = true, live = listOf(1L, 2L)))
        // Nothing live says nothing about the stored ids, and must not wipe them.
        assertNull(reconcileCalendarSelection(setOf(1L), initialized = true, live = emptyList()))
        assertNull(reconcileCalendarSelection(emptySet(), initialized = false, live = emptyList()))
    }

    @Test fun aFailedCalendarQueryIsNeverReportedAsAFreeDay() {
        val free = emptyAgendaCopy(queryFailed = false)
        val failed = emptyAgendaCopy(queryFailed = true)
        assertNotEquals(free, failed)
        assertTrue(free.body.contains("room to breathe"))
        assertFalse(failed.title.contains("Nothing"))
        assertFalse(failed.body.contains("room to breathe"))
        // The broken case has to offer a way out; the free day needs none.
        assertNotNull(failed.actionLabel)
        assertNull(free.actionLabel)
    }
}
