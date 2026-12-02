import Testing
import Foundation
@testable import HallE

/// `NotificationScheduler.reconcile`'s drain loop, which cannot be exercised
/// through the scheduler itself: its `center` is a stored
/// `UNUserNotificationCenter.current()`, which traps outside an app bundle, so
/// no `NotificationScheduler` can be built here. The loop therefore lives in a
/// static seam and is tested with plain values; that `reconcile` hands it
/// `ReminderScheduleSignal.shared` and the real pass is wiring the running app
/// alone exercises.
@Suite("Reconcile drain loop")
@MainActor
struct NotificationReconcileLoopTests {
    /// Each queued pass is its own generation, and each bump lands after the
    /// pass it belongs to: one bump around the whole loop, or a bump before the
    /// pass, both read differently here.
    @Test func everyQueuedPassRunsInsideItsOwnRescheduleWindow() async {
        let signal = ReminderScheduleSignal()
        let before = signal.generation
        var queue = ["first", "second"]
        var ran: [String] = []
        var generationDuring: [Int] = []

        await NotificationScheduler.drainReconciles(signal: signal, next: {
            queue.isEmpty ? nil : queue.removeFirst()
        }, pass: { request in
            ran.append(request)
            await Task.yield()
            generationDuring.append(signal.generation)
        })

        #expect(ran == ["first", "second"])
        #expect(generationDuring == [before, before + 1],
                "a pass must see only the bumps of the passes that finished before it")
        #expect(signal.generation == before + 2, "one bump per pass, after the pass")
    }

    /// No trailing bump once the queue is empty: the loop ending is not itself
    /// a schedule change, and a spurious generation would re-query the
    /// scheduler from every card showing a reminder.
    @Test func anEmptyQueueChangesNothing() async {
        let signal = ReminderScheduleSignal()
        let before = signal.generation
        var ran = 0

        await NotificationScheduler.drainReconciles(signal: signal, next: { Int?.none }, pass: { _ in ran += 1 })

        #expect(ran == 0)
        #expect(signal.generation == before)
    }

    /// What the seam owes the take-and-clear at the call site: `next` is asked
    /// again *after* each pass, never collected up front, so a request that
    /// arrives while a pass is in flight is seen and runs after it. That the
    /// scheduler's own `next` closure takes and clears `queuedReconcile` — the
    /// other half of that property — is app-only wiring; this test stands in
    /// for it with a closure of its own.
    @Test func aRequestArrivingDuringAPassIsDrainedAfterIt() async {
        let signal = ReminderScheduleSignal()
        var queued: String? = "first"
        var ran: [String] = []

        await NotificationScheduler.drainReconciles(signal: signal, next: {
            defer { queued = nil }
            return queued
        }, pass: { request in
            ran.append(request)
            if request == "first" { queued = "second" }
            await Task.yield()
        })

        #expect(ran == ["first", "second"])
        #expect(queued == nil)
    }
}
