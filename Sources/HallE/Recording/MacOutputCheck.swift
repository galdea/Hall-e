import AVFoundation
import Observation

@MainActor @Observable
final class MacOutputCheck {
    static let shared = MacOutputCheck()
    enum Phase { case idle, running, passed, failed }
    private(set) var phase: Phase = .idle
    private var task: Task<Void, Never>?
    private var stopAudio: (() -> Void)?

    var message: String {
        switch phase {
        case .idle:
            PublicUICopy.text("Play and record a short test tone from Imba-Context. The microphone stays off.",
                              "Reproduce y graba un tono breve de Imba-Context. El micrófono permanece apagado.")
        case .running:
            PublicUICopy.text("Checking the test tone…", "Comprobando el tono de prueba…")
        case .passed:
            PublicUICopy.text("Imba-Context recorded the test tone on this audio output.",
                              "Imba-Context grabó el tono de prueba en esta salida de audio.")
        case .failed:
            PublicUICopy.text("Imba-Context could not verify the tone. Check the selected output and Mac audio recording permission, then try again.",
                              "Imba-Context no pudo verificar el tono. Revisa la salida seleccionada y el permiso de grabación de audio del Mac y vuelve a probar.")
        }
    }

    func cancel() {
        task?.cancel()
        stopAudio?()
        stopAudio = nil
        task = nil
        phase = .idle
    }

    @available(macOS 14.2, *)
    func start() {
        guard MeetingAudioPresentation.offersMacAudio, task == nil else { return }
        switch RecordingService.shared.state {
        case .idle, .failed: break
        default: return
        }
        phase = .running
        task = Task {
            do {
                try Task.checkCancellation()
                let passed = try await check()
                try Task.checkCancellation()
                phase = passed ? .passed : .failed
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed
            }
            task = nil
        }
    }

    @available(macOS 14.2, *)
    private func check() async throws -> Bool {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("Imba-Context-tone-" + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tone.m4a")
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let tap = SystemAudioRecorder()
        let tone = try MacCheckTone.buffer()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: tone.format)
        let stop = { player.stop(); engine.stop(); tap.stop() }
        stopAudio = stop
        defer {
            stop()
            if !Task.isCancelled { stopAudio = nil }
        }
        try engine.start()
        try tap.startOwnToneCheck(to: url)
        for _ in 0..<40 {
            try Task.checkCancellation()
            if tap.captureHealth.writeFailed { return false }
            if tap.captureHealth.wroteFrames { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard tap.captureHealth.wroteFrames else { return false }
        player.scheduleBuffer(tone, completionHandler: nil)
        player.play()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        let wrote = !tap.captureHealth.writeFailed
        stop()
        return wrote && (try? MacCheckTone.found(in: url)) == true
    }
}

/// Two successive frequencies distinguish the generated test from silence,
/// an unrelated sound, and either note on its own.
enum MacCheckTone {
    static let low = 665.0
    static let high = 1035.0

    static func buffer() throws -> AVAudioPCMBuffer {
        let rate = 48_000.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 28_800),
              let samples = pcm.floatChannelData?[0] else { throw CocoaError(.coderInvalidValue) }
        pcm.frameLength = pcm.frameCapacity
        for i in 0..<Int(pcm.frameLength) {
            let time = Double(i) / rate
            let second = time >= 0.32
            let t = second ? time - 0.32 : time
            let gain = 0.025 * max(0, min(1, t / 0.01, (0.26 - t) / 0.01))
            samples[i] = Float(gain * sin(2 * .pi * (second ? high : low) * t))
        }
        return pcm
    }

    static func found(in url: URL) throws -> Bool {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let rate = file.processingFormat.sampleRate
        guard rate >= 4_000, rate <= 192_000,
              let block = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate * 0.04))
        else { return false }
        var lowRun = 0, highRun = 0, blocksSinceLow = Int.max
        // Capture is bounded to the short diagnostic; ignore a malformed duration.
        for _ in 0..<150 {
            let remaining = file.length - file.framePosition
            guard remaining > 0 else { break }
            try file.read(into: block, frameCount: AVAudioFrameCount(min(remaining, Int64(block.frameCapacity))))
            let count = Int(block.frameLength)
            guard count >= Int(block.frameCapacity) / 2, let samples = block.floatChannelData?[0] else { break }
            func power(at frequency: Double) -> Double {
                let coefficient = 2 * cos(2 * .pi * frequency / rate)
                var a = 0.0, b = 0.0
                for i in 0..<count {
                    let next = Double(samples[i]) + coefficient * a - b
                    b = a; a = next
                }
                return max(0, (a*a + b*b - coefficient*a*b) / Double(count*count))
            }
            let first = power(at: low), second = power(at: high)
            lowRun = first > 1e-10 && first > 8 * second ? lowRun + 1 : 0
            if lowRun >= 3 { blocksSinceLow = 0 }
            else if blocksSinceLow < Int.max { blocksSinceLow += 1 }
            highRun = second > 1e-10 && second > 8 * first ? highRun + 1 : 0
            if blocksSinceLow <= 12 && highRun >= 3 { return true }
        }
        return false
    }
}
