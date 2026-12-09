package app.halle.companion

/** Normalized local source lifecycle states aligned with macOS and Coordinator contracts. */
enum class LocalSourceState(val wireName: String) {
    DETECTED("detected"),
    REQUIRES_PERMISSION("requires_permission"),
    READY("ready"),
    DENIED("denied"),
    EXPIRED("expired"),
    OFFLINE("offline"),
    PARTIAL_COVERAGE("partial_coverage"),
}

data class AndroidSourceCapabilities(
    val read: Boolean = true,
    val write: Boolean = false,
    val background: Boolean = false,
    val backfill: Boolean = false,
    val deviceLocal: Boolean = true,
)

data class CalendarDiscoveryStatus(
    val state: LocalSourceState,
    val exposedCalendarsCount: Int,
    val canStillRecordLocally: Boolean = true,
    val importsMacTokens: Boolean = false,
    val supportsDesktopCliDiscovery: Boolean = false,
    val recoveryAction: String? = null,
)

/** Contextual, nonblocking Android local discovery contract (READ_CALENDAR only when Agenda is opened). */
internal object LocalDiscoveryState {
    fun evaluateCalendarDiscovery(
        readCalendarGranted: Boolean,
        permissionPermanentlyDenied: Boolean = false,
        exposedCalendarsCount: Int = 0,
    ): CalendarDiscoveryStatus = when {
        readCalendarGranted && exposedCalendarsCount > 0 -> CalendarDiscoveryStatus(
            state = LocalSourceState.READY,
            exposedCalendarsCount = exposedCalendarsCount,
        )
        readCalendarGranted -> CalendarDiscoveryStatus(
            state = LocalSourceState.DETECTED,
            exposedCalendarsCount = 0,
            recoveryAction = "enable_device_calendar_sync",
        )
        permissionPermanentlyDenied -> CalendarDiscoveryStatus(
            state = LocalSourceState.DENIED,
            exposedCalendarsCount = 0,
            recoveryAction = "open_app_calendar_settings",
        )
        else -> CalendarDiscoveryStatus(
            state = LocalSourceState.REQUIRES_PERMISSION,
            exposedCalendarsCount = 0,
            recoveryAction = "request_read_calendar_in_agenda",
        )
    }

    fun evaluateRemoteProjectSync(signedIn: Boolean, remoteBindingsCount: Int, offline: Boolean = false): LocalSourceState =
        when {
            !signedIn -> LocalSourceState.REQUIRES_PERMISSION
            offline -> LocalSourceState.OFFLINE
            remoteBindingsCount > 0 -> LocalSourceState.READY
            else -> LocalSourceState.DETECTED
        }
}
