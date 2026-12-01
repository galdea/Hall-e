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

    @Test func shouldTickOnlyWithReadersAndAVisibleWindow() {
        #expect(!SharedClock.shouldTick(readers: 0, visible: true))
        #expect(!SharedClock.shouldTick(readers: 2, visible: false))
        #expect(SharedClock.shouldTick(readers: 1, visible: true))
    }

    @Test func hidingEveryWindowStopsTheClockAndShowingOneResumesIt() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let (clock, source) = makeClock(start)
        clock.addReader()
        #expect(clock.isTicking)

        clock.setVisible(false)
        #expect(!clock.isTicking)

        source.now = start.addingTimeInterval(3600)
        clock.setVisible(true)
        #expect(clock.isTicking)
        #expect(clock.now == start.addingTimeInterval(3600), "resuming re-reads the time at once")
        clock.removeReader()
    }

    /// Visibility, not focus: another app being frontmost must not freeze the
    /// agenda. The clock starts out visible and only a change notification
    /// carrying an occluded state pauses it.
    @Test func onlyAFullyOccludedAppCountsAsHidden() {
        #expect(SharedClock.isVisible(.visible))
        #expect(!SharedClock.isVisible([]))
    }
}
