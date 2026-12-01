import Testing
import Foundation
import SwiftUI
@testable import HallE

@Suite("Shared clock")
@MainActor
struct SharedClockTests {
    /// A controllable stand-in for `Date()`; the clock never reads the wall
    /// clock in these tests, so nothing here sleeps.
    private final class TimeSource {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func makeClock(_ start: Date) -> (SharedClock, TimeSource) {
        let source = TimeSource(start)
        return (SharedClock(interval: .seconds(30), source: { source.now }), source)
    }

    @Test func readsTheInjectedSourceOnInitAndOnEveryTick() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let (clock, source) = makeClock(start)
        #expect(clock.now == start)

        source.now = start.addingTimeInterval(45)
        #expect(clock.now == start, "the clock only moves when it ticks")
        clock.tick()
        #expect(clock.now == start.addingTimeInterval(45))
    }

    @Test func tickingFollowsTheNumberOfOnScreenReaders() {
        let (clock, _) = makeClock(Date(timeIntervalSince1970: 1_800_000_000))
        #expect(!clock.isTicking)

        clock.addReader()
        clock.addReader()
        #expect(clock.isTicking)

        clock.removeReader()
        #expect(clock.isTicking, "one row leaving does not stop the clock for the rest")
        clock.removeReader()
        #expect(!clock.isTicking)
    }

    /// Resuming must re-read the time immediately: a window that comes back
    /// after an hour would otherwise show a meeting as still upcoming, and the
    /// Record button with it, until the next tick.
    @Test func resumingReadsTheTimeAtOnce() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let (clock, source) = makeClock(start)
        clock.addReader()
        clock.removeReader()

        source.now = start.addingTimeInterval(3600)
        clock.addReader()
        #expect(clock.now == start.addingTimeInterval(3600))
        clock.removeReader()
    }

    @Test func releasingMoreThanWasHeldNeverGoesNegative() {
        let (clock, _) = makeClock(Date(timeIntervalSince1970: 1_800_000_000))
        clock.removeReader()
        clock.removeReader()
        clock.addReader()
        #expect(clock.isTicking)
        clock.removeReader()
        #expect(!clock.isTicking)
    }

    @Test func shouldTickOnlyWithReaders() {
        #expect(!SharedClock.shouldTick(readers: 0))
        #expect(SharedClock.shouldTick(readers: 1))
    }

    /// Anything but a plainly inactive window counts as watching: a clock frozen
    /// by an activation state we did not anticipate hides a started meeting.
    @Test func onlyAnInactiveWindowStopsCountingAsAWatcher() {
        #expect(SharedClock.isWatching(.key))
        #expect(SharedClock.isWatching(.active))
        #expect(!SharedClock.isWatching(.inactive))
    }
}
