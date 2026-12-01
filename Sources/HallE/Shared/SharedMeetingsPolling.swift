import Foundation

/// How often the "Devices & shared meetings" pane asks the pairing coordinator
/// for new state while it is open.
///
/// It used to poll every 10 seconds for as long as the pane existed, whether or
/// not anyone was looking at the window — six coordinator requests a minute,
/// forever, for a pane people open to pair a device and then leave behind. The
/// rule below is kept pure so the back-off is testable without a window.
enum SharedMeetingsPolling {
    /// Long enough that an unattended pane is not a heartbeat, short enough that
    /// a meeting shared from another device appears while its owner is still
    /// looking at this one.
    static let interval: Duration = .seconds(45)

    enum Step: Equatable {
        /// Refresh now, then come back after `interval`.
        case refresh
        /// The pane's window is not key or active: stop until it is again.
        case paused
        /// The last refresh is still fresh; wait this long for the next one.
        case wait(Duration)
    }

    /// - Parameters:
    ///   - windowIsActive: whether the pane's window is key or active. A pane
    ///     behind another app learns nothing it cannot learn on return.
    ///   - sinceLastRefresh: age of the last completed refresh, or nil if the
    ///     pane has not refreshed yet (it always refreshes once on appear).
    static func next(windowIsActive: Bool, sinceLastRefresh: Duration?) -> Step {
        // The first refresh happens whatever the window is doing: a pane opened
        // from an invitation link may never have been the active window.
        guard let since = sinceLastRefresh else { return .refresh }
        guard windowIsActive else { return .paused }
        guard since < interval else { return .refresh }
        return .wait(interval - since)
    }
}
