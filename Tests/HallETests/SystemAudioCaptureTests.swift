import AVFoundation
import Testing
@testable import HallE

@Suite("Meeting audio capture")
struct SystemAudioCaptureTests {
    @Test func explicitSourceDoesNotBroaden() {
        #expect(!MeetingAudioSource.microphoneOnly.includesOutput)
        #expect(MeetingAudioSource.computer.includesOutput)
        #expect(MeetingAudioSource.application("example.call").includesOutput)
        #expect(MeetingAudioSource.application("example.call") != .computer)
    }

    @Test(arguments: [false, true])
    func tapBuffersAreWrittenAsDecodableAAC(interleaved: Bool) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("halle-tap-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                               channels: 2, interleaved: interleaved))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        buffer.frameLength = 4096
        let channels = try #require(buffer.floatChannelData)
        for i in 0..<4096 {
            let value = Float(sin(Double(i) * 2 * .pi * 880 / 48_000)) * 0.25
            for c in 0..<2 { channels[interleaved ? 0 : c][interleaved ? 2 * i + c : i] = value }
        }
        do {
            let writer = try SystemAudioFileWriter(format: format, url: url)
            for _ in 0..<6 { _ = try writer.consume(buffer.audioBufferList) }
        }
        #expect(SystemAudioFileWriter.hasDecodableFrames(at: url))
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
        #expect(file.length == 4096 * 6)
        let decoded = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096))
        try file.read(into: decoded)
        let samples = try #require(decoded.floatChannelData)
        #expect((0..<Int(decoded.frameLength)).contains { abs(samples[0][$0]) > 0.1 })
    }

    @Test func aDuplexMicrophoneBufferIsNeverTreatedAsMeetingOutput() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("halle-tap-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                               channels: 2, interleaved: true))
        let writer = try SystemAudioFileWriter(format: format, url: url)
        var mic = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil))
        #expect(throws: SystemAudioFileWriter.CaptureError.self) { _ = try writer.consume(&mic) }
    }

    @Test func missingOrEmptyFileIsNotSuccessfulCapture() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("halle-empty-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(!SystemAudioFileWriter.hasDecodableFrames(at: url))
        try Data().write(to: url)
        #expect(!SystemAudioFileWriter.hasDecodableFrames(at: url))
    }

    @Test func outputClockUIDPrefersBuiltInAndFallsBackToDefaultOutput() {
        guard #available(macOS 14.2, *) else { return }
        #expect(SystemAudioRecorder.resolveOutputClockUID(builtInUID: "BuiltInSpeakerDevice",
                                                          defaultOutputUID: "ExternalDAC") == "BuiltInSpeakerDevice")
        #expect(SystemAudioRecorder.resolveOutputClockUID(builtInUID: nil,
                                                          defaultOutputUID: "ExternalDAC") == "ExternalDAC")
        #expect(SystemAudioRecorder.resolveOutputClockUID(builtInUID: "",
                                                          defaultOutputUID: "HDMIOutput") == "HDMIOutput")
        #expect(SystemAudioRecorder.resolveOutputClockUID(builtInUID: nil,
                                                          defaultOutputUID: nil) == nil)
    }
}
