import AVFoundation
import Testing
@testable import HallE

struct MacOutputCheckTests {
    enum Marker: CaseIterable { case ordered, reversed, oneNote, silence }

    @Test(arguments: Marker.allCases)
    func detectsOnlyTheOrderedTestToneAfterAACEncoding(marker: Marker) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-tone-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let audio = try MacCheckTone.buffer()
        let channel = try #require(audio.floatChannelData?[0])
        let frames = Int(audio.frameLength)
        switch marker {
        case .ordered: break
        case .reversed:
            let reverse = Array(UnsafeBufferPointer(start: channel, count: frames).reversed())
            channel.update(from: reverse, count: frames)
        case .oneNote:
            for i in frames/2..<frames { channel[i] = 0 }
        case .silence:
            channel.update(repeating: 0, count: frames)
        }
        do {
            let writer = try SystemAudioFileWriter(format: audio.format, url: url)
            _ = try writer.consume(audio.audioBufferList)
        }
        #expect(try MacCheckTone.found(in: url) == (marker == .ordered))
    }
}
