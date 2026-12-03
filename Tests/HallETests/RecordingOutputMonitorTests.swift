import Foundation
import Testing
@testable import HallE

@Suite("Meeting output across route changes")
struct RecordingOutputMonitorTests {
    let speakers = RecordingOutputRoute(device: 1, dataSource: 10, sampleRate: 48_000)
    let headset = RecordingOutputRoute(device: 2, dataSource: 20, sampleRate: 16_000)

    @Test func priorSoundCannotAuthorizeAutoStopOnANewSilentRoute() {
        var monitor = RecordingOutputMonitor(route: speakers, now: 0)
        var life = RecordingLifecycleState(startedAt: Date(timeIntervalSince1970: 0))
        var policy = RecordingLifecyclePolicy()
        policy.silenceDuration = 2
        policy.silencePromptTimeout = 2
        var actions: [RecordingLifecycleAction] = []
        for tick in 0...30 {
            let now = TimeInterval(tick)
            let observation = monitor.observe(route: tick < 4 ? speakers : headset, now: now,
                                               framesAreFresh: true, lastAudibleFrame: 0, writeFailed: false)
            if observation.resetSilence { life.resetSilenceObservation() }
            actions = life.observe(now: Date(timeIntervalSince1970: now),
                                   audioPowerDB: observation.confirmsOutput ? -80 : .nan,
                                   sourceActive: nil, policy: policy)
            if tick == 2 { #expect(actions.contains(.promptForSilence)) }
            if tick >= 4 {
                #expect(!observation.confirmsOutput && life.silencePromptedAt == nil)
                #expect(!actions.contains(.stop(.silencePrompt)))
                #expect(observation.notify == (tick == 19))
            }
        }
        #expect(monitor.observe(route: headset, now: 31, framesAreFresh: true, lastAudibleFrame: 30.8, writeFailed: false).confirmsOutput)
    }

    @Test func aJackProfileOrTemporarilyMissingDeviceStartsANewCheck() {
        let changes: [RecordingOutputRoute?] = [
            .init(device: 1, dataSource: 11, sampleRate: 48_000),
            .init(device: 1, dataSource: 11, sampleRate: 16_000), nil, speakers
        ]
        var monitor = RecordingOutputMonitor(route: speakers, now: 0)
        for (index, route) in changes.enumerated() {
            let now = TimeInterval(index * 3 + 2)
            let observed = monitor.observe(route: route, now: now, framesAreFresh: true,
                                           lastAudibleFrame: now - 1, writeFailed: false)
            #expect(observed.resetSilence && !observed.confirmsOutput)
            #expect(monitor.observe(route: route, now: now + 1, framesAreFresh: true,
                                    lastAudibleFrame: now + 0.2, writeFailed: false).confirmsOutput)
        }
        #expect(!monitor.confirmed(on: headset, lastAudibleFrame: 40))
    }

    @Test func resumedCallbacksMustCarryNewSoundAndCannotEraseAStorageFailure() {
        var monitor = RecordingOutputMonitor(route: speakers, now: 0)
        #expect(monitor.observe(route: speakers, now: 1, framesAreFresh: true, lastAudibleFrame: 0.5, writeFailed: false).confirmsOutput)
        let stalled = monitor.observe(route: speakers, now: 7, framesAreFresh: false, lastAudibleFrame: 0.5, writeFailed: false)
        #expect(stalled.resetSilence && stalled.warning == .stalled && stalled.notify)
        #expect(!monitor.observe(route: speakers, now: 8, framesAreFresh: false, lastAudibleFrame: 0.5, writeFailed: false).notify)
        #expect(!monitor.observe(route: speakers, now: 9, framesAreFresh: true, lastAudibleFrame: 0.5, writeFailed: false).confirmsOutput)
        let audible = monitor.observe(route: speakers, now: 10, framesAreFresh: true, lastAudibleFrame: 9.8, writeFailed: false)
        #expect(audible.confirmsOutput && audible.recovered)
        #expect(!monitor.observe(route: speakers, now: 11, framesAreFresh: true, lastAudibleFrame: 10.5, writeFailed: false).recovered)
        #expect(!monitor.observe(route: speakers, now: 12, framesAreFresh: true, lastAudibleFrame: 11.8, writeFailed: true).confirmsOutput)
    }

    @Test func aFailedWriterNotifiesOnceAcrossRouteChangesAndWake() {
        var monitor = RecordingOutputMonitor(route: speakers, now: 0)
        let failure = monitor.observe(route: speakers, now: 1, framesAreFresh: true,
                                      lastAudibleFrame: 0.5, writeFailed: true)
        #expect(failure.notify && failure.warning == .stalled)
        for (index, route) in [headset, speakers, headset].enumerated() {
            let now = TimeInterval(index + 2)
            let observation = monitor.observe(route: route, now: now, framesAreFresh: true,
                                               lastAudibleFrame: now, writeFailed: true)
            #expect(!observation.notify && !observation.recovered && !observation.confirmsOutput)
            #expect(observation.warning == .stalled)
        }
        monitor.recheck(route: headset, now: 5)
        let wake = monitor.observe(route: headset, now: 6, framesAreFresh: true,
                                   lastAudibleFrame: 5.9, writeFailed: false)
        #expect(!wake.notify && wake.warning == .stalled && !wake.confirmsOutput)
        var nextRecording = RecordingOutputMonitor(route: headset, now: 7)
        #expect(nextRecording.observe(route: headset, now: 8, framesAreFresh: true,
                                     lastAudibleFrame: 7.9, writeFailed: false).confirmsOutput)
    }

    @Test func routeChangePreservesScheduledEndWhileClearingOnlySilence() {
        let now = Date()
        var state = RecordingLifecycleState(startedAt: now, scheduledEndAt: now)
        _ = state.observe(now: now, audioPowerDB: -80, sourceActive: nil)
        state.resetSilenceObservation()
        #expect(state.scheduledEndPromptedAt == now)
        #expect(state.silencePromptedAt == nil)
    }
}
