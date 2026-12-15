package app.halle.companion

import org.junit.Assert.*
import org.junit.Test

class CalendarOccurrenceTest {
    @Test fun recurringAppointmentsRetainEachOccurrence() {
        val first = CalendarOccurrence(1, 8, 10, 20)
        val next = first.copy(start = 110, end = 120)
        assertEquals(listOf(first, next), listOf(first, first, next).distinct())
    }

    @Test fun partialOverlapDoesNotCoverAnotherMeeting() {
        val slot = CalendarOccurrence(1, 8, 10, 20)
        assertTrue(slot.covers(10, 20))
        assertTrue(slot.covers(11, 18))
        assertFalse(slot.covers(15, 25))
        assertFalse(slot.covers(5, 15))
        assertFalse(slot.covers(20, 30))
    }
}
