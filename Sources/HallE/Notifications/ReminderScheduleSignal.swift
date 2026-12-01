import Foundation
import Observation

/// "The pending reminders may have changed" — one counter, read by the views
/// that show a reminder time.
///
/// The agenda's hero card re-reads `reminderDiagnostics` at most every five
/// minutes, which is right for a card that sits on screen all day but wrong for
/// the moment someone changes the lead time or turns reminders off: the line
/// would advertise a reminder the scheduler has already moved. The card folds
/// this generation into its `.task(id:)`, so a change refreshes it at once while
/// the five-minute bucket keeps the idle case quiet. Nothing polls.
///
/// The counter only ever increases, so a bump always yields a new task id.
/// Reading diagnostics never bumps it — that would loop.
///
/// Snooze requests (`NotificationDelegate`) are deliberately not signalled: the
/// card shows only an ordinary pending reminder, never a snooze.
@Observable @MainActor final class ReminderScheduleSignal {
    static let shared = ReminderScheduleSignal()

    private(set) var generation = 0

    init() {}

    /// Runs one reconcile pass and records the change on every exit — including
    /// an early return, because a pass that stops half way (superseded, or
    /// reminders turned off) may already have cancelled pending requests.
    ///
    /// The bump lands *after* the pass, not when the change was requested: a
    /// card that re-read first would cache the schedule it is trying to leave.
    @discardableResult
    func whileRescheduling<T>(_ pass: () async throws -> T) async rethrows -> T {
        defer { noteChanged() }
        return try await pass()
    }

    /// A notification preference the scheduler reads was written. The reconcile
    /// it triggers bumps again when it settles; this one is so that turning
    /// reminders off clears the card without waiting for that round trip.
    func preferencesChanged() { noteChanged() }

    /// What Settings → Notifications does after writing a preference: tell the
    /// card *before* reconciling, so the card cannot keep advertising the lead
    /// time it is leaving for the length of the round trip, then re-read the
    /// per-meeting states the pane itself lists.
    ///
    /// The order lives here rather than in the view so it can be tested without
    /// launching the app; that each control's `onChange` reaches this function
    /// is wiring only SwiftUI can exercise.
    func afterPreferenceChange(reconcile: () async -> Void, thenRefresh: () async -> Void) async {
        preferencesChanged()
        await reconcile()
        await thenRefresh()
    }

    private func noteChanged() { generation += 1 }

    /// The hero card's `.task(id:)`: the meeting it is showing, the schedule
    /// generation, and a five-minute bucket so a card shown before the scheduler
    /// reconciled still catches up on its own.
    nonisolated static func heroRefreshKey(identifier: String, generation: Int, now: Date) -> String {
        "\(identifier)|\(generation)|\(Int(now.timeIntervalSince1970 / 300))"
    }
}
