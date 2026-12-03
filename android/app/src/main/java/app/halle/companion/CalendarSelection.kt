package app.halle.companion

/**
 * Which device calendars the agenda reads, and what the agenda says when it has
 * nothing to list. The repository and the activity apply these; the decisions
 * stay pure and unit-tested.
 */

/**
 * The selection to store, or null when the stored one still applies.
 *
 * Android's Calendar Provider hands out fresh row ids when a sync account is
 * removed and re-added, so a stored selection can stop matching every live
 * calendar — which used to leave the agenda empty forever, because the
 * auto-selection ran once and never again. Reconciling instead of gating on a
 * flag re-selects the live calendars in exactly that case. An empty stored
 * selection is a deliberate "show none" from the picker, and an empty device
 * list says nothing about the stored ids; neither is touched.
 */
internal fun reconcileCalendarSelection(stored: Set<Long>, initialized: Boolean, live: List<Long>): Set<Long>? = when {
    live.isEmpty() -> null
    !initialized -> live.toSet()
    stored.isEmpty() -> null
    stored.any { it in live } -> null
    else -> live.toSet()
}

/** The card shown when the agenda lists no meetings. */
internal data class EmptyAgendaCopy(val title: String, val body: String, val actionLabel: String?)

/**
 * A free day and a calendar query that failed both produce zero meetings, and
 * reassuring the user about an empty day when the read actually broke leaves
 * them with no reason to look at "Choose calendars". They are separate cards,
 * and the broken one offers a retry.
 */
internal fun emptyAgendaCopy(queryFailed: Boolean): EmptyAgendaCopy =
    if (queryFailed) EmptyAgendaCopy(
        "Hall-e could not read this calendar",
        "The calendar on this phone did not answer. Try again, or open Settings → Choose calendars if the calendars on this device changed.",
        "Try again",
    ) else EmptyAgendaCopy(
        "Nothing on the calendar",
        "Your day has room to breathe. Add a calendar in Settings if something is missing.",
        null,
    )
