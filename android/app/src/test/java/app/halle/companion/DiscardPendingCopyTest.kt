package app.halle.companion

import org.junit.Assert.*
import org.junit.Test

/** Discarding a queued change does three different things; the wording has to say which. */
class DiscardPendingCopyTest {
    @Test fun aMeetingTheAccountHasNeverSeenSaysItWillDisappearAndTheRecordingsWillNot() {
        val copy = discardPendingCopy(known = false, deleting = false)
        assertEquals("Descartar reunión…", copy.action)
        assertTrue(copy.detail, "no está en tu cuenta" in copy.detail)
        assertTrue(copy.detail, "grabaciones" in copy.detail && "conservan" in copy.detail)
        // The same meeting carrying a queued deletion is still a meeting that was never sent.
        assertEquals(copy, discardPendingCopy(known = false, deleting = true))
    }

    @Test fun aQueuedEditSaysTheMeetingGoesBackToTheAccountsVersion() {
        val copy = discardPendingCopy(known = true, deleting = false)
        assertEquals("Descartar cambio pendiente…", copy.action)
        assertTrue(copy.detail, "en tu cuenta" in copy.detail)
        assertFalse(copy.detail, "se quita de este teléfono" in copy.detail)
    }

    @Test fun aQueuedDeletionSaysTheMeetingStays() {
        val copy = discardPendingCopy(known = true, deleting = true)
        assertEquals("Descartar eliminación pendiente…", copy.action)
        assertTrue(copy.detail, "se conserva" in copy.detail)
    }

    @Test fun eachOneAsksBeforeItActs() {
        for (copy in listOf(discardPendingCopy(false, false), discardPendingCopy(true, false),
                discardPendingCopy(true, true))) {
            assertTrue(copy.title, copy.title.startsWith("¿") && copy.title.endsWith("?"))
            assertTrue(copy.action, copy.action.endsWith("…"))
            assertTrue(copy.detail, copy.detail.isNotBlank())
        }
    }
}
