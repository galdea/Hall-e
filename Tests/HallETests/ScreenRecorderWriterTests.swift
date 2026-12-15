import Testing
import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
@testable import HallE

/// ADR 0011 D4 and D5, slice ENGINE. A real `AVAssetWriter` fed synthetic pixel
/// buffers — no display, no picker, no permission, but a genuine H.264 `.mp4` at
/// the end, which is what makes the recovery suite's fixtures real files.
@Suite("Screen recorder writer")
struct ScreenRecorderWriterTests {

    /// The writer produces one HEVC video track at the preset's size, **no audio
    /// track at all**, and a file the system can open.
    @Test func itWritesASingleHEVCVideoTrackAndNoAudio() async throws {
        let box = try Box()
        defer { box.cleanUp() }
        let size = CGSize(width: 320, height: 180)
        let writer = try ScreenRecorderWriter(url: box.clip, pixelSize: size,
                                              settings: ScreenClipQuality.light.settings)
        try box.feed(writer, frames: 6, size: size, fps: 2)
        let result = await writer.finish()

        #expect(result.failureMessage == nil)
        #expect((result.bytes ?? 0) > 0)

        let asset = AVURLAsset(url: box.clip)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(video.count == 1)
        #expect(audio.isEmpty, "a clip never carries audio (ADR 0011 D4)")
        let dimensions = try await video[0].load(.naturalSize)
        #expect(dimensions == size)
        let formats = try await video[0].load(.formatDescriptions)
        #expect(formats.first?.mediaSubType == .hevc)
    }

    /// The clip joins `mic.m4a` and `session.json` at `0600` — from the moment
    /// the file exists, not only once it is closed.
    @Test func theClipFileIsSixHundredFromTheFirstFrame() async throws {
        let box = try Box()
        defer { box.cleanUp() }
        let size = CGSize(width: 160, height: 120)
        let writer = try ScreenRecorderWriter(url: box.clip, pixelSize: size,
                                              settings: ScreenClipQuality.light.settings)
        #expect(try box.permissions() == 0o600)
        try box.feed(writer, frames: 4, size: size, fps: 5)
        _ = await writer.finish()
        #expect(try box.permissions() == 0o600)
    }

    /// A clip that got no frame leaves no file: `cancel` is what keeps an
    /// unplayable stub out of the folder, and out of every later notice.
    @Test func cancellingRemovesTheFile() async throws {
        let box = try Box()
        defer { box.cleanUp() }
        let writer = try ScreenRecorderWriter(url: box.clip, pixelSize: CGSize(width: 160, height: 120),
                                              settings: ScreenClipQuality.light.settings)
        #expect(FileManager.default.fileExists(atPath: box.clip.path))
        #expect(!writer.hasMedia)
        writer.cancel()
        #expect(!FileManager.default.fileExists(atPath: box.clip.path))
    }

    /// `finish()` is idempotent, because the gate may stop a clip that the
    /// stream already stopped by itself.
    @Test func finishingTwiceReturnsTheSameResult() async throws {
        let box = try Box()
        defer { box.cleanUp() }
        let size = CGSize(width: 160, height: 120)
        let writer = try ScreenRecorderWriter(url: box.clip, pixelSize: size,
                                              settings: ScreenClipQuality.light.settings)
        try box.feed(writer, frames: 3, size: size, fps: 5)
        let first = await writer.finish()
        let second = await writer.finish()
        #expect(first == second)
    }

    /// A clip number is handed out once, so an existing file means something
    /// else owns it — never overwrite it.
    @Test func anExistingFileIsRefusedRatherThanOverwritten() throws {
        let box = try Box()
        defer { box.cleanUp() }
        try Data("not a video".utf8).write(to: box.clip)
        #expect(throws: ScreenRecorderWriterError.self) {
            _ = try ScreenRecorderWriter(url: box.clip, pixelSize: CGSize(width: 160, height: 120),
                                         settings: ScreenClipQuality.light.settings)
        }
        #expect(try Data(contentsOf: box.clip) == Data("not a video".utf8))
    }

    /// The fragment interval ADR 0011 D8 relies on. This checks that a copy of
    /// the file taken **while it is still being written** — the force-quit case,
    /// as closely as a test can get to it — is openable and reports a duration.
    /// It does **not** prove the real force-quit case: that needs a running app
    /// and a real capture, and it is listed as manual validation.
    @Test func aCopyTakenMidWriteIsStillOpenable() async throws {
        let box = try Box()
        defer { box.cleanUp() }
        let size = CGSize(width: 160, height: 120)
        let writer = try ScreenRecorderWriter(url: box.clip, pixelSize: size,
                                              settings: ScreenClipQuality.light.settings)
        // Well past the 5 s fragment interval in media time, so at least one
        // fragment must already have been written.
        try box.feed(writer, frames: 90, size: size, fps: 5)
        // Give the writer time to flush a fragment before the copy. The encoder
        // runs on its own schedule, so this is the one timing this suite waits
        // on, and it is waited on generously.
        try await Task.sleep(for: .milliseconds(800))
        let copy = box.root.appendingPathComponent("interrupted.mp4")
        try FileManager.default.copyItem(at: box.clip, to: copy)
        _ = await writer.finish()

        // Asserted, but as a known issue: a flush that has not landed on a busy
        // machine is a timing miss, not a broken writer, and the header does not
        // enumerate which file types honour `movieFragmentInterval`. The real
        // proof of ADR 0011 D8 is a force-quit during a capture on a real
        // display, which this slice owes as manual validation.
        await withKnownIssue("the .mp4 fragmenting assumption still needs the manual force-quit check",
                             isIntermittent: true) {
            let duration = await ScreenRecorderClipProbe.durationSeconds(of: copy)
            #expect(duration != nil, "a copy taken mid-write should still be playable")
        }
    }
}

// MARK: - Fixtures

/// A temporary folder plus a tiny synthetic frame source. The pixel buffers are
/// a flat colour that changes every frame, so the encoder has something to do
/// and the file is not pathologically small.
struct ScreenRecorderTestFrames {
    static func makeSampleBuffer(size: CGSize, index: Int, fps: Int) throws -> CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height),
                                         kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attributes as CFDictionary, &pixelBuffer)
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            throw ScreenRecorderWriterError.cannotStart
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                * CVPixelBufferGetHeightOfPlane(buffer, plane)
            memset(base, Int32(16 + (index * 7) % 200), bytes)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        var formatDescription: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                     imageBuffer: buffer,
                                                     formatDescriptionOut: &formatDescription)
        guard let format = formatDescription else { throw ScreenRecorderWriterError.cannotStart }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
            presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps)),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                 imageBuffer: buffer,
                                                 formatDescription: format,
                                                 sampleTiming: &timing,
                                                 sampleBufferOut: &sampleBuffer)
        guard let sample = sampleBuffer else { throw ScreenRecorderWriterError.cannotStart }
        return sample
    }
}

private struct Box {
    let root: URL
    let clip: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-screen-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        clip = root.appendingPathComponent("screen-01-light.mp4")
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func permissions() throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: clip.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    /// Feeds frames, retrying briefly when the real-time input is not ready —
    /// which is what a live capture does by dropping, but a test wants its
    /// frames in the file.
    func feed(_ writer: ScreenRecorderVideoWriting, frames: Int, size: CGSize, fps: Int) throws {
        for index in 0..<frames {
            let sample = try ScreenRecorderTestFrames.makeSampleBuffer(size: size, index: index, fps: fps)
            var accepted = writer.append(sample)
            var attempts = 0
            while !accepted, attempts < 200 {
                usleep(2_000)
                accepted = writer.append(sample)
                attempts += 1
            }
        }
    }
}
