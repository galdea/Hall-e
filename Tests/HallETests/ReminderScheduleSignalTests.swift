import Testing
import Foundation
@testable import HallE

@Suite("Reminder schedule signal")
@MainActor
struct ReminderScheduleSignalTests {
    private struct PassFailed: Error {}

    @Test func aCompletedReconcilePassBumpsTheGenerationOnce() async {
        let signal = ReminderScheduleSignal()
        let before = signal.generation

        await signal.whileRescheduling { }
        #expect(signal.generation == before + 1)

        await signal.whileRescheduling { }
        #expect(signal.generation == before + 2, "every pass is a new generation")
    }

    /// A pass that cancels the pending requests and returns early — reminders
    /// turned off, or a superseded generation — has still changed the schedule.
    @Test func anEarlyReturnFromAPassStillBumps() async {
        let signal = ReminderScheduleSignal()
        let before = signal.generation

        let cancelled: Bool = await signal.whileRescheduling {
            true  // stands in for the `guard notificationsEnabled else { … }` exit
        }

        #expect(cancelled)
        #expect(signal.generation == before + 1)
    }

    @Test func aFailedPassStillBumps() async {
        let signal = ReminderScheduleSignal()
        let before = signal.generation

        await #expect(throws: PassFailed.self) {
            try await signal.whileRescheduling { throw PassFailed() }
        }
        #expect(signal.generation == before + 1, "a half-finished pass may already have cancelled requests")
    }

    /// The pane writes the preference and only then reconciles; the card must
    /// not keep the old lead time for the length of that round trip.
    @Test func aPreferenceChangeBumpsBeforeAnyReconcile() {
        let signal = ReminderScheduleSignal()
        let before = signal.generation

        signal.preferencesChanged()
        #expect(signal.generation == before + 1)
    }

    @Test func theGenerationOnlyEverIncreases() async {
        let signal = ReminderScheduleSignal()
        var seen = [signal.generation]
        for _ in 0..<5 {
            await signal.whileRescheduling { }
            signal.preferencesChanged()
            seen.append(signal.generation)
        }
        #expect(seen == seen.sorted())
        #expect(Set(seen).count == seen.count, "a repeated id would not restart the card's task")
    }

    // MARK: - The key the card hands to `.task(id:)`

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func theSameMeetingGenerationAndMinuteGiveTheSameKey() {
        let a = ReminderScheduleSignal.heroRefreshKey(identifier: "mtg|a|1", generation: 3, now: now)
        let b = ReminderScheduleSignal.heroRefreshKey(identifier: "mtg|a|1", generation: 3,
                                                      now: now.addingTimeInterval(60))
        #expect(a == b, "a tick inside the same five-minute bucket must not re-query the scheduler")
    }

    @Test func aScheduleChangeRefreshesTheCardWithoutWaitingForTheBucket() {
        let before = ReminderScheduleSignal.heroRefreshKey(identifier: "mtg|a|1", generation: 3, now: now)
        let after = ReminderScheduleSignal.heroRefreshKey(identifier: "mtg|a|1", generation: 4,
                                                          now: now.addingTimeInterval(1))
        #expect(before != after)
    }

    @Test func theFiveMinuteBucketStillCatchesUpOnItsOwn() {
        let before = ReminderScheduleSignal.heroRefreshKey(identifier: "mtg|a|1", generation: 3, now: now)
        let after = ReminderScheduleSignal.heroRefreshKey(identifier: "mtg|a|1", generation: 3,
                                                          now: now.addingTimeInterval(300))
        #expect(before != after)
    }

    @Test func anotherMeetingIsAnotherKey() {
        let a = ReminderScheduleSignal.heroRefreshKey(identifier: "mtg|a|1", generation: 3, now: now)
        let b = ReminderScheduleSignal.heroRefreshKey(identifier: "mtg|b|1", generation: 3, now: now)
        #expect(a != b)
    }
}
