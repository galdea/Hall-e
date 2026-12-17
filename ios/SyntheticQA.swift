#if IMBA_SYNTHETIC_QA
import AVFoundation
import Foundation

@MainActor
enum SyntheticQA {
    private static let projectName = "QA-Synthetic"
    private static var hasRun = false

    static func runIfRequested(recorder: Recorder) async {
        guard !hasRun else { return }
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--qa-synthetic-5s") {
            hasRun = true
            await runPhase1(recorder: recorder)
        } else if args.contains("--qa-verify-relaunch") {
            hasRun = true
            await runPhase2(recorder: recorder)
        }
    }

    private static func synthesizeFiveSecondM4A(at url: URL) throws {
        let sampleRate: Double = 44100
        let totalFrames = AVAudioFrameCount(sampleRate * 5.0)
        guard let pcmFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: totalFrames),
              let channel = buffer.floatChannelData?[0] else {
            throw CocoaError(.fileWriteUnknown)
        }
        buffer.frameLength = totalFrames
        let freq = 440.0
        for i in 0..<Int(totalFrames) {
            channel[i] = Float(sin(2.0 * Double.pi * freq * Double(i) / sampleRate) * 0.15)
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 96000
        ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
        }
    }

    private static func documentsURL(filename: String) throws -> URL {
        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return docs.appendingPathComponent(filename)
    }

    private static func runPhase1(recorder: Recorder) async {
        var payload: [String: Any] = [
            "phase": 1,
            "fileExists": false,
            "fileSizeBytes": 0,
            "recordCount": 0,
            "isPlaying": false,
            "playbackDuration": 0.0,
            "playbackTime": 0.0,
            "playbackError": NSNull()
        ]
        do {
            let root = URL.applicationSupportDirectory.appendingPathComponent("Reuniones")
            let library = Library(root: root)
            let url = try library.destination(project: projectName)
            try synthesizeFiveSecondM4A(at: url)

            recorder.refresh()
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            let exists = FileManager.default.fileExists(atPath: url.path)
            let inRecords = recorder.records.contains { $0.id == url }

            recorder.togglePlayback(url)
            try? await Task.sleep(for: .milliseconds(1200))

            payload = [
                "phase": 1,
                "fileExists": exists,
                "inRecords": inRecords,
                "fileSizeBytes": size,
                "recordCount": recorder.records.count,
                "isPlaying": recorder.isPlaying,
                "playbackDuration": recorder.playbackDuration,
                "playbackTime": recorder.playbackTime,
                "playbackError": recorder.playbackError as Any? ?? NSNull()
            ]
            recorder.listen(nil)
        } catch {
            payload["error"] = error.localizedDescription
        }
        if let dest = try? documentsURL(filename: "qa-synthetic-phase1.json"),
           let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dest, options: .atomic)
        }
    }

    private static func runPhase2(recorder: Recorder) async {
        var payload: [String: Any] = [
            "phase": 2,
            "persistedAcrossRelaunch": false,
            "isPlaying": false,
            "playbackDuration": 0.0,
            "playbackTime": 0.0,
            "playbackError": NSNull(),
            "cleanedUp": false
        ]
        recorder.refresh()
        if let meeting = recorder.records.first(where: { $0.project == projectName }) {
            recorder.togglePlayback(meeting.id)
            try? await Task.sleep(for: .milliseconds(1200))

            let playing = recorder.isPlaying
            let duration = recorder.playbackDuration
            let pTime = recorder.playbackTime
            let pErr = recorder.playbackError

            recorder.listen(nil)
            let deleted = recorder.delete(meeting)

            payload = [
                "phase": 2,
                "persistedAcrossRelaunch": true,
                "isPlaying": playing,
                "playbackDuration": duration,
                "playbackTime": pTime,
                "playbackError": pErr as Any? ?? NSNull(),
                "cleanedUp": deleted
            ]
        }
        if let dest = try? documentsURL(filename: "qa-synthetic-phase2.json"),
           let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dest, options: .atomic)
        }
    }
}
#endif
