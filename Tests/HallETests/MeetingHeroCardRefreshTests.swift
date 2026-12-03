import Testing
import Foundation
@testable import HallE

/// The hero card's reminder re-read. The `.task(id:)` that drives it — the
/// schedule generation in the id, `Task.isCancelled`, the live scheduler — is
/// SwiftUI wiring and is not exercised here; what it feeds is.
@Suite("Hero card reminder refresh")
@MainActor
struct MeetingHeroCardRefreshTests {
    private let identifier = "halle-meeting|abc|1800000000"

    private func diagnostic(id: String) -> NotificationPlanner.ReminderDiagnostic {
        .init(id: id, title: "Standup", startTs: Date(timeIntervalSince1970: 1_800_000_000),
              state: .scheduled, detail: "Scheduled for 9:55 AM.",
              fireAt: Date(timeIntervalSince1970: 1_799_999_700))
    }

    private func snapshot(_ occurrences: [NotificationPlanner.ReminderDiagnostic])
        -> NotificationPlanner.ReminderDiagnosticsSnapshot {
        .init(notificationsEnabled: true, authorization: "authorized", alertsEnabled: true,
              soundsEnabled: true, pendingCount: occurrences.count, nextFireAt: nil,
              occurrences: occurrences)
    }

    @Test func theCardTakesTheDiagnosticForTheMeetingItIsShowing() async {
        var applied: [NotificationPlanner.ReminderDiagnostic?] = []

        await MeetingHeroCard.applyRefreshedReminder(
            identifier: identifier,
            diagnostics: { self.snapshot([self.diagnostic(id: "halle-meeting|other|1"),
                                          self.diagnostic(id: self.identifier)]) },
            isCancelled: { false },
            apply: { applied.append($0) })

        #expect(applied.count == 1)
        #expect(applied.first??.id == identifier)
    }

    /// A snapshot without this meeting clears the line rather than leaving the
    /// old one up: "no reminder" is an answer, not a missing answer.
    @Test func aSnapshotWithoutThisMeetingClearsTheLine() async {
        var applied: [NotificationPlanner.ReminderDiagnostic?] = []

        await MeetingHeroCard.applyRefreshedReminder(
            identifier: identifier,
            diagnostics: { self.snapshot([self.diagnostic(id: "halle-meeting|other|1")]) },
            isCancelled: { false },
            apply: { applied.append($0) })

        #expect(applied.count == 1)
        #expect(applied.first ?? nil == nil)
    }

    /// The read is superseded while it is in flight — the schedule moved, or the
    /// card changed meeting. `reminderDiagnostics` does not check cancellation,
    /// so this older answer can land last and must be dropped.
    @Test func aSupersededReadIsNotApplied() async {
        var applied: [NotificationPlanner.ReminderDiagnostic?] = []
        var cancelled = false

        await MeetingHeroCard.applyRefreshedReminder(
            identifier: identifier,
            diagnostics: {
                // The newer task replaces this one while the scheduler answers.
                cancelled = true
                await Task.yield()
                return self.snapshot([self.diagnostic(id: self.identifier)])
            },
            isCancelled: { cancelled },
            apply: { applied.append($0) })

        #expect(applied.isEmpty, "the stale answer must not overwrite the newer one")
    }

    /// Cancellation is asked after the read, not before it: a card whose task is
    /// still current when it asks must still be updated.
    @Test func aReadThatWasNeverSupersededIsApplied() async {
        var applied: [NotificationPlanner.ReminderDiagnostic?] = []
        var asked = 0

        await MeetingHeroCard.applyRefreshedReminder(
            identifier: identifier,
            diagnostics: {
                await Task.yield()
                return self.snapshot([self.diagnostic(id: self.identifier)])
            },
            isCancelled: { asked += 1; return false },
            apply: { applied.append($0) })

        #expect(asked == 1)
        #expect(applied.first??.id == identifier)
    }
}
