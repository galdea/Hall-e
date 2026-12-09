package app.halle.companion

import org.junit.Assert.*
import org.junit.Test

class LocalDiscoveryStateTest {
    @Test
    fun deniedCalendarLeavesLocalRecordingAvailableAndNeverImportsMacAccess() {
        val status = LocalDiscoveryState.evaluateCalendarDiscovery(
            readCalendarGranted = false,
            permissionPermanentlyDenied = true,
            exposedCalendarsCount = 0,
        )
        assertEquals(LocalSourceState.DENIED, status.state)
        assertTrue(status.canStillRecordLocally)
        assertFalse(status.importsMacTokens)
        assertFalse(status.supportsDesktopCliDiscovery)
        assertEquals("open_app_calendar_settings", status.recoveryAction)
    }

    @Test
    fun unpromptedLaunchMapsToRequiresPermissionAndGrantedMapsToReady() {
        val unprompted = LocalDiscoveryState.evaluateCalendarDiscovery(readCalendarGranted = false)
        assertEquals(LocalSourceState.REQUIRES_PERMISSION, unprompted.state)
        assertEquals("request_read_calendar_in_agenda", unprompted.recoveryAction)

        val ready = LocalDiscoveryState.evaluateCalendarDiscovery(readCalendarGranted = true, exposedCalendarsCount = 2)
        assertEquals(LocalSourceState.READY, ready.state)
        assertEquals(2, ready.exposedCalendarsCount)
        assertNull(ready.recoveryAction)
    }

    @Test
    fun remoteProjectBindingsRequireSignInAndRespectOffline() {
        assertEquals(LocalSourceState.REQUIRES_PERMISSION, LocalDiscoveryState.evaluateRemoteProjectSync(signedIn = false, remoteBindingsCount = 0))
        assertEquals(LocalSourceState.OFFLINE, LocalDiscoveryState.evaluateRemoteProjectSync(signedIn = true, remoteBindingsCount = 1, offline = true))
        assertEquals(LocalSourceState.READY, LocalDiscoveryState.evaluateRemoteProjectSync(signedIn = true, remoteBindingsCount = 1, offline = false))
    }
}
