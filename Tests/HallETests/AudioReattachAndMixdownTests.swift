import AVFoundation
import Foundation
import Testing
@testable import HallE

@Suite("Audio re-attach and multi-segment mixdown")
struct AudioReattachAndMixdownTests {
    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("halle-reattach-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeEvent(title: String = "Weekly Sync") -> UnifiedEvent {
        let now = Date()
        return UnifiedEvent(
            dedupKey: "test-\(UUID().uuidString)",
            title: title,
            startTs: now,
            endTs: now.addingTimeInterval(3600),
            isAllDay: false,
            status: "confirmed",
            meetingURL: nil,
            winnerAccountEmail: "test@example.com",
            projectId: nil,
            sourcesJSON: "[]"
        )
    }

    private func writeToneM4A(to url: URL, durationSeconds: Double = 0.5, frequency: Double = 440, channels: AVAudioChannelCount = 1) throws {
        let sampleRate = 48_000.0
        let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: sampleRate,
                                                channels: channels,
                                                interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let data = try #require(buffer.floatChannelData)
        for i in 0..<Int(frameCount) {
            let sample = Float(sin(Double(i) * 2.0 * .pi * frequency / sampleRate)) * 0.25
            for c in 0..<Int(channels) {
                data[c][i] = sample
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    @Test func sessionAllocatesSequentialSegmentsAndRoundTripsJSON() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var session = RecordingSession(event: makeEvent(), notePath: nil, sourceKind: .calendarMeeting, startedAt: t0)
        session.micStartedAt = t0
        session.systemAudioFileName = "system.m4a"
        session.systemAudioStartedAt = t0.addingTimeInterval(0.2)
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        #expect(session.nextMicSegmentFileName(in: root) == "mic-02.m4a")
        #expect(session.nextSystemAudioSegmentFileName(in: root) == "system-02.m4a")

        // Pre-existing file on disk is never overwritten.
        try Data().write(to: folder.appendingPathComponent("mic-02.m4a"))
        #expect(session.nextMicSegmentFileName(in: root) == "mic-03.m4a")

        session.additionalMicSegments = [AudioTrackSegment(fileName: "mic-03.m4a", startedAt: t0.addingTimeInterval(10))]
        session.additionalSystemAudioSegments = [AudioTrackSegment(fileName: "system-02.m4a", startedAt: t0.addingTimeInterval(12))]
        #expect(session.hasMultipleAudioSegments)
        try session.persist(in: root)

        let decoded = try JSONDecoder().decode(RecordingSession.self,
                                               from: Data(contentsOf: folder.appendingPathComponent("session.json")))
        #expect(decoded.additionalMicSegments == session.additionalMicSegments)
        #expect(decoded.additionalSystemAudioSegments == session.additionalSystemAudioSegments)
        #expect(decoded.allMicSegments(in: root).map(\.fileName) == ["mic.m4a", "mic-03.m4a"])
        #expect(decoded.allSystemAudioSegments(in: root).map(\.fileName) == ["system.m4a", "system-02.m4a"])
    }

    @Test func mixdownStitchesMultipleMicAndSystemSegmentsWithoutLosingAudio() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var session = RecordingSession(event: makeEvent(), notePath: nil, sourceKind: .calendarMeeting, startedAt: t0)
        session.micStartedAt = t0
        session.systemAudioFileName = "system.m4a"
        session.systemAudioStartedAt = t0
        session.additionalMicSegments = [
            AudioTrackSegment(fileName: "mic-02.m4a", startedAt: t0.addingTimeInterval(1.0)),
        ]
        session.additionalSystemAudioSegments = [
            AudioTrackSegment(fileName: "system-02.m4a", startedAt: t0.addingTimeInterval(1.2)),
        ]
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try writeToneM4A(to: folder.appendingPathComponent("mic.m4a"), durationSeconds: 0.5, frequency: 440, channels: 1)
        try writeToneM4A(to: folder.appendingPathComponent("mic-02.m4a"), durationSeconds: 0.6, frequency: 660, channels: 1)
        try writeToneM4A(to: folder.appendingPathComponent("system.m4a"), durationSeconds: 0.5, frequency: 330, channels: 2)
        try writeToneM4A(to: folder.appendingPathComponent("system-02.m4a"), durationSeconds: 0.7, frequency: 880, channels: 2)

        let outcome = await RecordingMixdownService.makePlaybackMix(for: session, in: root)
        #expect(outcome == .mixed("playback.m4a"))

        let playbackURL = folder.appendingPathComponent("playback.m4a")
        #expect(SystemAudioFileWriter.hasDecodableFrames(at: playbackURL))
        let asset = AVURLAsset(url: playbackURL)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        // system-02 starts at 1.2s and lasts 0.7s -> total duration ~1.9s.
        #expect(duration >= 1.7)
    }

    @Test func mixdownCombinesMultipleMicSegmentsEvenWithoutSystemAudio() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var session = RecordingSession(event: makeEvent(), notePath: nil, sourceKind: .manual, startedAt: t0)
        session.micStartedAt = t0
        session.systemAudioFileName = nil
        session.additionalMicSegments = [
            AudioTrackSegment(fileName: "mic-02.m4a", startedAt: t0.addingTimeInterval(1.0)),
        ]
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try writeToneM4A(to: folder.appendingPathComponent("mic.m4a"), durationSeconds: 0.5, frequency: 440, channels: 1)
        try writeToneM4A(to: folder.appendingPathComponent("mic-02.m4a"), durationSeconds: 0.6, frequency: 660, channels: 1)

        let outcome = await RecordingMixdownService.makePlaybackMix(for: session, in: root)
        #expect(outcome == .mixed("playback.m4a"))

        let playbackURL = folder.appendingPathComponent("playback.m4a")
        let asset = AVURLAsset(url: playbackURL)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        #expect(duration >= 1.4)
    }

    @Test func closedTrackCheckRecognizesSurvivingAdditionalSegment() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var session = RecordingSession(event: makeEvent(), notePath: nil, sourceKind: .calendarMeeting, startedAt: t0)
        session.micStartedAt = t0
        session.systemAudioFileName = "system.m4a"
        session.additionalMicSegments = [AudioTrackSegment(fileName: "mic-02.m4a", startedAt: t0.addingTimeInterval(2))]
        session.additionalSystemAudioSegments = [AudioTrackSegment(fileName: "system-02.m4a", startedAt: t0.addingTimeInterval(2))]
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // First segments are empty, re-attached segments hold valid audio.
        try Data().write(to: folder.appendingPathComponent("mic.m4a"))
        try Data().write(to: folder.appendingPathComponent("system.m4a"))
        try writeToneM4A(to: folder.appendingPathComponent("mic-02.m4a"), durationSeconds: 0.3, channels: 1)
        try writeToneM4A(to: folder.appendingPathComponent("system-02.m4a"), durationSeconds: 0.3, channels: 2)

        let (hasMic, hasOutput) = session.checkClosedAudioTracks(in: root)
        #expect(hasMic && hasOutput)
    }

    @Test func speechMeterAndEmptyRecordingGuardSurviveMidRecordingReattach() {
        var meter = SpeechActivityMeter()
        // 3s of speech before device switch.
        for _ in 0..<3 {
            meter.observe(micClassified: true, micPowerDB: -22, systemClassified: false, systemPowerDB: -65)
        }
        // 2s transition gap during device switch (classifiers nil / non-finite power).
        for _ in 0..<2 {
            meter.observe(micClassified: nil, micPowerDB: .nan, systemClassified: nil, systemPowerDB: nil)
        }
        // 4s of speech after re-attaching microphone + system tap.
        for _ in 0..<4 {
            meter.observe(micClassified: false, micPowerDB: -60, systemClassified: true, systemPowerDB: -25)
        }
        #expect(meter.detectedSpeechSeconds == 7)

        var session = RecordingSession(event: makeEvent(), notePath: nil, sourceKind: .calendarMeeting)
        session.transcriptStatus = .completed
        session.detectedSpeechSeconds = meter.detectedSpeechSeconds
        session.recordingDurationSeconds = 45
        let emptyTranscript = Transcript(sessionID: session.id, localeUsed: "es-ES", segments: [], status: .completed, source: "test")
        let verdict = EmptyRecordingGuard.evaluate(session: session, transcript: emptyTranscript,
                                                   hasUserNotes: false, hasScreenClips: false)
        if case .suspectedTranscriptionFailure = verdict {
            // Expected: safety lock preserved across re-attach.
        } else {
            Issue.record("Expected suspectedTranscriptionFailure after 7s speech across re-attach, got \(verdict)")
        }
    }

    @Test func mixdownCombinesMonoMicAndStereoSystemCleanlyAndSupportsFallbackPCM() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var session = RecordingSession(event: makeEvent(title: "WhatsApp call"), notePath: nil, sourceKind: .whatsAppCall, startedAt: t0)
        session.micStartedAt = t0
        session.systemAudioFileName = "system.m4a"
        session.systemAudioStartedAt = t0.addingTimeInterval(0.3)
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try writeToneM4A(to: folder.appendingPathComponent("mic.m4a"), durationSeconds: 1.0, frequency: 440, channels: 1)
        try writeToneM4A(to: folder.appendingPathComponent("system.m4a"), durationSeconds: 0.8, frequency: 330, channels: 2)

        // Ensure autoreleasepool cannot cause LoadedSegment's parent AVURLAsset to drop.
        let outcome = await RecordingMixdownService.makePlaybackMix(for: session, in: root)
        #expect(outcome == .mixed("playback.m4a"))
        #expect(SystemAudioFileWriter.hasDecodableFrames(at: folder.appendingPathComponent("playback.m4a")))

        let fallbackURL = folder.appendingPathComponent("fallback.m4a")
        let fallbackOK = await RecordingMixdownService.makeFallbackPlaybackMix(for: session, in: root, to: fallbackURL)
        #expect(fallbackOK)
        #expect(SystemAudioFileWriter.hasDecodableFrames(at: fallbackURL))
        let asset = AVURLAsset(url: fallbackURL)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        #expect(duration >= 0.9)
    }
}
