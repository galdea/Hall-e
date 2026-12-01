import Testing
import Foundation
@testable import HallE

@Suite("Shared meetings polling")
struct SharedMeetingsPollingTests {
    @Test func pausesWhileTheWindowIsNotActive() {
        #expect(SharedMeetingsPolling.next(windowIsActive: false, sinceLastRefresh: nil) == .paused)
        #expect(SharedMeetingsPolling.next(windowIsActive: false,
                                           sinceLastRefresh: .seconds(600)) == .paused)
    }

    @Test func refreshesOnFirstStepAndWhenTheLastRefreshIsStale() {
        #expect(SharedMeetingsPolling.next(windowIsActive: true, sinceLastRefresh: nil) == .refresh)
        #expect(SharedMeetingsPolling.next(windowIsActive: true,
                                           sinceLastRefresh: SharedMeetingsPolling.interval) == .refresh)
        #expect(SharedMeetingsPolling.next(windowIsActive: true,
                                           sinceLastRefresh: .seconds(3600)) == .refresh)
    }

    /// Becoming key again must not re-poll a pane that refreshed a second ago —
    /// that would rebuild the old refresh-on-every-activation behaviour.
    @Test func waitsOutTheRemainderOfTheIntervalAfterARecentRefresh() {
        let step = SharedMeetingsPolling.next(windowIsActive: true, sinceLastRefresh: .seconds(5))
        #expect(step == .wait(SharedMeetingsPolling.interval - .seconds(5)))
    }

    @Test func intervalStaysInsideTheAgreedBackOffRange() {
        #expect(SharedMeetingsPolling.interval >= .seconds(30))
        #expect(SharedMeetingsPolling.interval <= .seconds(60))
    }
}
