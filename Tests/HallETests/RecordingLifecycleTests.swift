import Testing
import Foundation
@testable import HallE

@Suite("Recording lifecycle")
struct RecordingLifecycleTests {
    @Test func classifierFailureStillStopsFreshSilentCapture() {
        var state = RecordingLifecycleState(startedAt: start)
        for second in 0...40 {
            let voice = RecordingAudioActivity.voice(classified: nil, powerDB: -80)
            #expect(voice == false)
            let actions = state.observe(now: start.addingTimeInterval(Double(second)),
                                        audioPowerDB: voice == false ? -80 : .nan, sourceActive: nil)
            if second == 20 { #expect(actions == [.promptForSilence]) }
            if second == 40 { #expect(actions == [.stop(.silencePrompt)]) }
        }
    }

    @Test func fallbackProtectsAudibleAndMissingTracks() {
        #expect(RecordingAudioActivity.voice(classified: nil, powerDB: -20) == true)
        #expect(RecordingAudioActivity.voice(classified: true, powerDB: -80) == true)
        #expect(RecordingAudioActivity.voice(classified: false, powerDB: .nan) == nil)
        #expect(RecordingAudioActivity.combined(microphone: false, system: nil) == nil)
        #expect(RecordingAudioActivity.combined(microphone: false, system: true) == true)
        #expect(RecordingAudioActivity.combined(microphone: false, system: false) == false)
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor @Test func existingAutoStopPreferenceCannotStopOnSilence() {
        let old = AppPreferences.silenceAutoStopEnabled
        defer { AppPreferences.silenceAutoStopEnabled = old }
        AppPreferences.silenceAutoStopEnabled = true
        var state = RecordingLifecycleState(startedAt: start)
        var policy = RecordingService.shared.lifecyclePolicy
        policy.silenceEnabled = true
        policy.silenceDuration = 20
        policy.scheduledEndEnabled = false
        #expect(!policy.silenceAutoStop)
        for second in 0...80 {
            let actions = state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70,
                                        sourceActive: nil, policy: policy)
            if second == 20 { #expect(actions == [.promptForSilence]) }
            if second > 20 { #expect(actions.isEmpty) }
        }
    }

    @MainActor @Test func delayedProcessingDoesNotRecreateDeletedRecordings() async {
        let event = Self.event(start: start, duration: 60)
        var session = RecordingSession(event: event, notePath: nil)
        session.folderPath = "deleted-regression-\(UUID().uuidString)"
        #expect(!FileManager.default.fileExists(atPath: session.folderURL.path))
        await RecordingCoordinator.transcribeAndMerge(session: session, event: event)
        await RecordingCoordinator.finishCall(session: session, event: event)
        #expect(!FileManager.default.fileExists(atPath: session.folderURL.path))
        #expect(!RecordingCoordinator.isProcessing(sessionID: session.id))
    }

    @Test func recordingStoreDeletesOnlyRecordingFolders() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-recording-delete-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: session.appendingPathComponent("mic.m4a"))

        // A folder holding audio but no session.json is not a recording Imba-Context
        // wrote, and is left alone rather than removed.
        #expect(throws: RecordingStore.DeletionError.self) {
            try RecordingStore.deleteSessionFolder(relativePath: "session", recordingsDirectory: root)
        }
        try Data("{}".utf8).write(to: session.appendingPathComponent("session.json"))

        try RecordingStore.deleteSessionFolder(relativePath: "session", recordingsDirectory: root)
        #expect(!FileManager.default.fileExists(atPath: session.path))

        #expect(throws: RecordingStore.DeletionError.self) {
            try RecordingStore.deleteSessionFolder(relativePath: "../outside", recordingsDirectory: root)
        }
    }

    @Test func scheduledEndPromptsThenStopsAfterTimeout() {
        var state = RecordingLifecycleState(startedAt: start,
                                            scheduledEndAt: start.addingTimeInterval(60))
        let prompt = state.observe(now: start.addingTimeInterval(60), audioPowerDB: -20,
                                   sourceActive: nil)
        #expect(prompt == [.promptForScheduledEnd])
        let stop = state.observe(now: start.addingTimeInterval(121), audioPowerDB: -20,
                                 sourceActive: nil)
        #expect(stop == [.stop(.scheduledEnd)])
    }

    /// The wiring, not the policy. `RecordingLifecycleTests` already covered
    /// the state machine with a non-nil end, which is exactly why nothing
    /// caught `start` handing it `nil`: the question and its *Extend 5 min*
    /// answer could never be raised, while a separate timer check cut the
    /// capture at the exact second (M7).
    @MainActor @Test func theCaptureCarriesItsScheduledEndAndThePreferenceAsks() throws {
        let oldPreference = AppPreferences.stopRecordingAtScheduledEnd
        defer { AppPreferences.stopRecordingAtScheduledEnd = oldPreference }

        // A meeting that is running right now. RecordingSession keeps a
        // scheduled end only while it is still ahead (`event.endTs > Date()`),
        // so a fixed calendar date would leave this test checking nothing the
        // day it goes past.
        let began = Date().addingTimeInterval(-600)
        let event = Self.event(start: began, duration: 3600)
        let session = RecordingSession(event: event, notePath: nil)
        let end = try #require(session.scheduledEndAt)
        #expect(RecordingService.lifecycleState(for: session, startedAt: began).scheduledEndAt == end)

        AppPreferences.stopRecordingAtScheduledEnd = true
        let asking = RecordingService.shared.lifecyclePolicy
        #expect(asking.scheduledEndEnabled)
        // The preference asks; it never cuts the capture at the exact second.
        #expect(asking.endPromptTimeout > 0)

        var state = RecordingService.lifecycleState(for: session, startedAt: began)
        #expect(state.observe(now: end, audioPowerDB: -20, sourceActive: nil,
                              policy: asking) == [.promptForScheduledEnd])
        // Unanswered, it stops once the grace runs out.
        var unanswered = state
        #expect(unanswered.observe(now: end.addingTimeInterval(asking.endPromptTimeout),
                                   audioPowerDB: -20, sourceActive: nil,
                                   policy: asking) == [.stop(.scheduledEnd)])
        // Answered with *Extend 5 min*, the capture runs on past that grace.
        state.extend(by: 300, now: end)
        #expect(state.observe(now: end.addingTimeInterval(asking.endPromptTimeout + 1),
                              audioPowerDB: -20, sourceActive: nil, policy: asking).isEmpty)

        AppPreferences.stopRecordingAtScheduledEnd = false
        let keepGoing = RecordingService.shared.lifecyclePolicy
        #expect(!keepGoing.scheduledEndEnabled)
        var past = RecordingService.lifecycleState(for: session, startedAt: began)
        #expect(past.observe(now: end.addingTimeInterval(1800), audioPowerDB: -20,
                             sourceActive: nil, policy: keepGoing).isEmpty)
    }

    /// Both questions share one prompt identity, so a silence prompt raised in
    /// the same tick would steal the banner's *Extend 5 min* button, and a
    /// silence cancellation would take the scheduled-end question off screen
    /// while the state machine kept counting down to its stop.
    @Test func theScheduledEndQuestionKeepsTheBanner() {
        #expect(RecordingPromptArbiter.resolve([.promptForSilence, .promptForScheduledEnd],
                                               scheduledEndVisible: false) == [.promptForScheduledEnd])
        #expect(RecordingPromptArbiter.resolve([.promptForSilence], scheduledEndVisible: true) == [])
        #expect(RecordingPromptArbiter.resolve([.promptForSilence], scheduledEndVisible: false) == [.promptForSilence])
        #expect(RecordingPromptArbiter.resolve([.stop(.scheduledEnd)],
                                               scheduledEndVisible: true) == [.stop(.scheduledEnd)])
        #expect(!RecordingPromptArbiter.silenceCancelClearsBanner(scheduledEndVisible: true))
        #expect(RecordingPromptArbiter.silenceCancelClearsBanner(scheduledEndVisible: false))
    }

    /// A recorder clock that stops advancing is a microphone that went away,
    /// not silence. One frozen tick is jitter; three are a fault (M2).
    @Test func aFrozenRecorderClockIsAStallNotSilence() {
        var monitor = RecordingInputStallMonitor()
        monitor.observe(recorderTime: 1)
        #expect(monitor.isAdvancing)
        #expect(!monitor.isStalled)
        for frozen in 1...2 {
            monitor.observe(recorderTime: 1)
            #expect(!monitor.isAdvancing)
            #expect(!monitor.isStalled, "\(frozen) frozen tick(s) is still jitter")
        }
        monitor.observe(recorderTime: 1)
        #expect(monitor.isStalled)
        // The device came back.
        monitor.observe(recorderTime: 2)
        #expect(monitor.isAdvancing)
        #expect(!monitor.isStalled)
    }

    /// The old banner asserted the opposite of what had been detected:
    /// "Automatic silence stopping is paused; recording continues."
    @Test func theStallBannerNeverClaimsRecordingContinues() {
        for language in ["en", "es"] {
            let live = PublicUICopy.$languageOverride.withValue(language) { RecordingService.inputStallNotice }
            let kept = PublicUICopy.$languageOverride.withValue(language) { RecordingService.inputStallRecordNotice }
            #expect(!live.isEmpty)
            // The banner speaks in the present; what the finished recording
            // keeps speaks in the past.
            #expect(live != kept)
            #expect(!live.lowercased().contains("recording continues"))
            #expect(!live.lowercased().contains("sigue grabando"))
        }
        #expect(PublicUICopy.$languageOverride.withValue("en") { RecordingService.inputStallNotice }
                != PublicUICopy.$languageOverride.withValue("es") { RecordingService.inputStallNotice })
        #expect(PublicUICopy.$languageOverride.withValue("en") { RecordingService.scheduledEndNotice }
                != PublicUICopy.$languageOverride.withValue("es") { RecordingService.scheduledEndNotice })
    }

    /// Record must open the microphone before the vault is touched: finding
    /// the meeting note reads an index, a file and — on a miss — walks the
    /// whole Imba-Context folder, which on an iCloud vault costs the opening
    /// seconds of the meeting (M10).
    @MainActor @Test func recordOpensTheMicrophoneBeforeTouchingTheVault() async {
        let order = StepLog()
        await RecordingCoordinator.startCapturingThenAttachNote {
            order.append("capture")
        } attachNote: {
            order.append("note")
        }
        #expect(order.steps == ["capture", "note"])
    }

    @Test func exactEndPolicyStopsWithoutPrompt() {
        var state = RecordingLifecycleState(startedAt: start,
                                            scheduledEndAt: start.addingTimeInterval(60))
        var policy = RecordingLifecyclePolicy()
        policy.endPromptTimeout = 0
        #expect(state.observe(now: start.addingTimeInterval(60), audioPowerDB: -20,
                              sourceActive: nil, policy: policy) == [.stop(.scheduledEnd)])
    }

    @Test func meetingLaunchPolicyRequiresARealJoinLink() {
        let oldPreference = AppPreferences.autoRecordCalendarMeetings
        defer { AppPreferences.autoRecordCalendarMeetings = oldPreference }
        AppPreferences.autoRecordCalendarMeetings = true
        var event = UnifiedEvent(dedupKey: "meeting", title: "Meeting",
                                 startTs: start.addingTimeInterval(-60),
                                 endTs: start.addingTimeInterval(600), isAllDay: false,
                                 status: "confirmed", effectiveResponse: "accepted",
                                 meetingURL: nil, location: nil, descriptionText: nil,
                                 htmlLink: nil, organizerEmail: nil, attendeesJSON: nil,
                                 iCalUID: nil, winnerAccountEmail: "a@example.com",
                                 projectId: nil, projectConfidence: nil, sourcesJSON: "[]")
        #expect(!MeetingLaunchPolicy.shouldAutoRecord(event, now: start))
        event.meetingURL = "https://meet.google.com/abc-defg-hij"
        #expect(MeetingLaunchPolicy.shouldAutoRecord(event, now: start))
        event.effectiveResponse = "declined"
        #expect(!MeetingLaunchPolicy.shouldAutoRecord(event, now: start))
    }

    @Test func extensionCreatesANewDeadline() {
        var state = RecordingLifecycleState(startedAt: start,
                                            scheduledEndAt: start.addingTimeInterval(60))
        _ = state.observe(now: start.addingTimeInterval(60), audioPowerDB: -20,
                          sourceActive: nil)
        state.extend(by: 300, now: start.addingTimeInterval(65))
        #expect(state.scheduledEndAt == start.addingTimeInterval(365))
        #expect(state.scheduledEndPromptedAt == nil)
        #expect(state.observe(now: start.addingTimeInterval(300), audioPowerDB: -20,
                              sourceActive: nil).isEmpty)
    }

    @Test func silencePromptsAtTwentyAndStopsAtForty() {
        var state = RecordingLifecycleState(startedAt: start, scheduledEndAt: nil)
        for second in 0..<20 {
            #expect(state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil).isEmpty)
        }
        #expect(state.observe(now: start.addingTimeInterval(20), audioPowerDB: -70, sourceActive: nil) == [.promptForSilence])
        for second in 21..<40 {
            #expect(state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil).isEmpty)
        }
        #expect(state.observe(now: start.addingTimeInterval(40), audioPowerDB: -70, sourceActive: nil) == [.stop(.silencePrompt)])
    }

    @Test func voiceAtDeadlineCancelsAutomaticStop() {
        var state = RecordingLifecycleState(startedAt: start, scheduledEndAt: nil)
        for second in 0..<40 { _ = state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil) }
        #expect(state.observe(now: start.addingTimeInterval(40), audioPowerDB: -20, sourceActive: nil) == [.cancelSilencePrompt])
        #expect(state.silencePromptedAt == nil)
    }

    @Test func keepSuppressesUntilVoiceResumes() {
        var state = RecordingLifecycleState(startedAt: start, scheduledEndAt: nil)
        for second in 0...20 { _ = state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil) }
        state.keepAfterSilence()
        for second in 21...80 { #expect(state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil).isEmpty) }
        _ = state.observe(now: start.addingTimeInterval(81), audioPowerDB: -20, sourceActive: nil)
        for second in 82..<102 { _ = state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil) }
        #expect(state.observe(now: start.addingTimeInterval(102), audioPowerDB: -70, sourceActive: nil) == [.promptForSilence])
    }

    @Test func missingAudioOrObservationGapCancelsCountdown() {
        for missingAudio in [true, false] {
            var state = RecordingLifecycleState(startedAt: start, scheduledEndAt: nil)
            for second in 0...20 { _ = state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil) }
            let actions = state.observe(now: start.addingTimeInterval(missingAudio ? 21 : 60), audioPowerDB: missingAudio ? .nan : -70, sourceActive: nil)
            #expect(actions == [.cancelSilencePrompt])
            #expect(state.silencePromptedAt == nil)
        }
    }

    @Test func wakeRequiresANewObservedSilenceWindow() {
        var state = RecordingLifecycleState(startedAt: start, scheduledEndAt: nil)
        for second in 0...20 { _ = state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil) }
        state.resetSilenceObservation()
        #expect(state.silencePromptedAt == nil)
        for second in 21..<41 { #expect(state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil).isEmpty) }
        #expect(state.observe(now: start.addingTimeInterval(41), audioPowerDB: -70, sourceActive: nil) == [.promptForSilence])
    }

    @Test func customIntervalsAndPromptOnlyMode() {
        var policy = RecordingLifecyclePolicy()
        policy.silenceDuration = 5; policy.silencePromptTimeout = 7
        var state = RecordingLifecycleState(startedAt: start, scheduledEndAt: nil)
        for second in 0..<5 { _ = state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil, policy: policy) }
        #expect(state.observe(now: start.addingTimeInterval(5), audioPowerDB: -70, sourceActive: nil, policy: policy) == [.promptForSilence])
        policy.silenceAutoStop = false
        for second in 6...30 { #expect(state.observe(now: start.addingTimeInterval(Double(second)), audioPowerDB: -70, sourceActive: nil, policy: policy).isEmpty) }
        policy.silenceEnabled = false
        #expect(state.observe(now: start.addingTimeInterval(31), audioPowerDB: -70, sourceActive: nil, policy: policy) == [.cancelSilencePrompt])
    }

    @Test func endedAudioSourceUsesStableConfirmation() {
        var state = RecordingLifecycleState(startedAt: start, scheduledEndAt: nil)
        #expect(state.observe(now: start, audioPowerDB: -20, sourceActive: false).isEmpty)
        #expect(state.observe(now: start.addingTimeInterval(5), audioPowerDB: -20,
                              sourceActive: false).isEmpty)
        #expect(state.observe(now: start.addingTimeInterval(6), audioPowerDB: -20,
                              sourceActive: false) == [.stop(.sourceEnded)])
    }

    /// Stopping a recording before the meeting's booked end used to leave the
    /// agenda row unchanged, which is indistinguishable from the recording
    /// having been deleted.
    @Test func manuallyStoppedRecordingExposesArtifactsBeforeScheduledEnd() {
        let event = Self.event(start: start, duration: 2 * 3600)
        var session = RecordingSession(event: event, notePath: nil)
        let stoppedAt = start.addingTimeInterval(68 * 60)
        let stillInsideTheSlot = start.addingTimeInterval(70 * 60)

        #expect(!session.isFinished)
        #expect(!MeetingArtifactAvailability.showsArtifacts(session: session, eventEnd: event.endTs,
                                                            now: stillInsideTheSlot))

        session.stopReason = .manual
        session.endedAt = stoppedAt
        session.state = .completed

        #expect(session.isFinished)
        #expect(MeetingArtifactAvailability.showsArtifacts(session: session, eventEnd: event.endTs,
                                                           now: stillInsideTheSlot))
    }

    /// A session interrupted before `endedAt` was stamped must still surface
    /// once the meeting is over, as it did before finish-based gating.
    @Test func interruptedRecordingStillAppearsAfterTheMeetingEnds() {
        let event = Self.event(start: start, duration: 3600)
        let session = RecordingSession(event: event, notePath: nil)
        #expect(!session.isFinished)
        #expect(!MeetingArtifactAvailability.showsArtifacts(session: session, eventEnd: event.endTs,
                                                            now: start.addingTimeInterval(600)))
        #expect(MeetingArtifactAvailability.showsArtifacts(session: session, eventEnd: event.endTs,
                                                           now: event.endTs))
    }

    @Test func interruptedCaptureRetainsIdentityAndRequiresReview() throws {
        var original = RecordingSession(event: Self.event(start: start, duration: 600), notePath: nil)
        original.state = .recording
        original.startedAt = start
        original.micStartedAt = start
        let recovered = try #require(RecordingRecovery.interrupted(original, audioDuration: 42, now: start.addingTimeInterval(100)))
        #expect(recovered.id == original.id)
        #expect(recovered.folderPath == original.folderPath)
        #expect(recovered.micFileName == original.micFileName)
        #expect(recovered.endedAt == start.addingTimeInterval(42))
        #expect(recovered.transcriptionJob?.status == .retryableFailed)
        #expect(RecordingRecovery.interrupted(recovered, audioDuration: 42, now: start) == nil)
        original.state = .completed
        #expect(RecordingRecovery.interrupted(original, audioDuration: 42, now: start) == nil)
    }

    @Test func delayedMeetingAudioKeepsTranscriptAndPlaybackAlignedAfterRelaunch() throws {
        var session = RecordingSession(event: Self.event(start: start, duration: 600), notePath: nil,
                                       sourceKind: .manual)
        session.startedAt = start
        session.micStartedAt = start.addingTimeInterval(30)
        session.systemAudioStartedAt = start.addingTimeInterval(75)
        session.capturedAppBundleID = "us.zoom.xos"
        let restored = try JSONDecoder().decode(RecordingSession.self, from: JSONEncoder().encode(session))
        // Permission/setup time is absent from playback. Meeting audio starts
        // 45 seconds into the saved audio, including after a retry/relaunch.
        #expect(restored.timelineOffset(for: "mic") == 0)
        #expect(restored.timelineOffset(for: "system") == 45)
        #expect(restored.capturedAppBundleID == "us.zoom.xos")

        session.systemAudioStartedAt = start
        #expect(session.timelineOffset(for: "system") == 0)
        session.micStartedAt = nil
        session.systemAudioStartedAt = start.addingTimeInterval(12)
        #expect(session.timelineOffset(for: "system") == 12)
        session.systemAudioStartedAt = nil
        #expect(session.timelineOffset(for: "system") == 0)
    }

    private static func event(start: Date, duration: TimeInterval) -> UnifiedEvent {
        UnifiedEvent(dedupKey: "event", title: "Get Accurate", startTs: start,
                     endTs: start.addingTimeInterval(duration), isAllDay: false,
                     status: "confirmed", effectiveResponse: nil, meetingURL: nil,
                     location: nil, descriptionText: nil, htmlLink: nil,
                     organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                     winnerAccountEmail: "a@example.com", projectId: nil,
                     projectConfidence: nil, sourcesJSON: "[]")
    }

    @Test func oldRecordingJSONDecodesWithoutNewMetadata() throws {
        let event = UnifiedEvent(dedupKey: "event", title: "Past meeting", startTs: start,
                                 endTs: start.addingTimeInterval(60), isAllDay: false,
                                 status: "confirmed", effectiveResponse: nil, meetingURL: nil,
                                 location: nil, descriptionText: nil, htmlLink: nil,
                                 organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                                 winnerAccountEmail: "a@example.com", projectId: nil,
                                 projectConfidence: nil, sourcesJSON: "[]")
        let session = RecordingSession(event: event, notePath: nil)
        let encoded = try JSONEncoder().encode(session)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["eventStartAt", "scheduledEndAt", "sourceKind", "stopReason",
                    "playbackFileName", "systemAudioStartedAt"] { object.removeValue(forKey: key) }
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(RecordingSession.self, from: legacy)
        #expect(decoded.eventDedupKey == "event")
        #expect(decoded.sourceKind == nil)
        #expect(decoded.playbackURL == decoded.micURL)
    }
}

/// Records the order two async steps ran in.
@MainActor private final class StepLog {
    private(set) var steps: [String] = []
    func append(_ step: String) { steps.append(step) }
}
