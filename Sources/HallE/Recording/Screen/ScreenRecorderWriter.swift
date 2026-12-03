import Foundation
import AVFoundation
import CoreMedia

// Public API of this file — the `AVAssetWriter` half of ADR 0011 D2/D4.
//
//   protocol ScreenRecorderVideoWriting: AnyObject      the seam the session uses
//       var outputURL: URL { get }
//       func append(_ sampleBuffer: CMSampleBuffer) -> Bool
//       func finish() async -> ScreenRecorderWriterResult
//       func cancel()
//   struct ScreenRecorderWriterResult                   bytes, failure
//   protocol ScreenRecorderWriterMaking                 the factory seam
//   final class ScreenRecorderWriter                    the real one
//   struct ScreenRecorderLiveWriterFactory
//
// Single pass, one configuration, no second encode: the file is final when
// `finish()` returns. Nothing is transcoded, re-muxed, sampled or analysed after
// stop — "solo guardar" (ADR 0011 D1).
//
// Not a `@MainActor` type: ScreenCaptureKit delivers frames on its own queue and
// this is appended to from there. Its mutable state is guarded by one lock.

struct ScreenRecorderWriterResult: Equatable, Sendable {
    /// Size of the finished file, when it could be read.
    var bytes: Int64?
    /// Set when the writer ended in `.failed`, for the in-app banner. Never a
    /// file name and never surface text.
    var failureMessage: String?
}

protocol ScreenRecorderVideoWriting: AnyObject {
    var outputURL: URL { get }
    /// At least one frame was accepted, so the file is worth keeping. A clip
    /// that never got a frame is discarded rather than left as an unplayable
    /// stub that every later notice would name.
    var hasMedia: Bool { get }
    /// Stamped on the capture queue when the first frame is accepted.
    var firstFrameUptime: TimeInterval? { get }
    /// `false` when the frame was dropped — the writer was not ready, or it has
    /// already finished. Dropping a frame is never fatal.
    @discardableResult
    func append(_ sampleBuffer: CMSampleBuffer) -> Bool
    /// Closes the file. Safe to call twice; the second call returns the first
    /// call's result.
    func finish() async -> ScreenRecorderWriterResult
    /// Abandons the file without finalizing it. Used only when the clip never
    /// got a frame, so there is nothing to keep.
    func cancel()
}

protocol ScreenRecorderWriterMaking {
    func makeWriter(url: URL, pixelSize: CGSize,
                    settings: ScreenClipSettings) throws -> ScreenRecorderVideoWriting
}

enum ScreenRecorderWriterError: LocalizedError {
    case fileExists
    case cannotStart

    var errorDescription: String? {
        switch self {
        case .fileExists:
            PublicUICopy.text("A screen recording with that name already exists.",
                              "Ya existe una grabación de pantalla con ese nombre.")
        case .cannotStart:
            PublicUICopy.text("The screen recording could not be started.",
                              "No se pudo iniciar la grabación de pantalla.")
        }
    }
}

/// One clip's file. Video only — ADR 0011 D4 is explicit that a clip carries no
/// audio, so no audio input is ever added and `capturesAudio` stays off upstream.
final class ScreenRecorderWriter: ScreenRecorderVideoWriting {
    let outputURL: URL

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let lock = NSLock()
    private var sessionStarted = false
    private var lastPresentationTime: CMTime = .invalid
    private var finished = false
    private var acceptedFirstFrameUptime: TimeInterval?
    private var result: ScreenRecorderWriterResult?
    private let fileManager: FileManager

    var hasMedia: Bool {
        lock.lock()
        defer { lock.unlock() }
        return acceptedFirstFrameUptime != nil
    }

    var firstFrameUptime: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return acceptedFirstFrameUptime
    }

    init(url: URL, pixelSize: CGSize, settings: ScreenClipSettings,
         fileManager: FileManager = .default) throws {
        // `AVAssetWriter` refuses an existing file, and a clip number is only
        // handed out once, so an existing file means something else owns it.
        guard !fileManager.fileExists(atPath: url.path) else {
            throw ScreenRecorderWriterError.fileExists
        }
        outputURL = url
        self.fileManager = fileManager
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // ADR 0011 D8: written periodically so a clip interrupted by a crash or
        // a force-quit is still a playable file. Must be set before
        // `startWriting()`. Whether `.mp4` honours this is the ADR's named
        // assumption; it is validated by force-quitting during a real capture.
        writer.movieFragmentInterval = CMTime(seconds: settings.movieFragmentIntervalSeconds,
                                              preferredTimescale: 600)
        input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: ScreenRecorderPresets.videoOutputSettings(pixelSize: pixelSize,
                                                                      settings: settings))
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw ScreenRecorderWriterError.cannotStart }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? ScreenRecorderWriterError.cannotStart
        }
        // The session folder is already 0700; the clip joins `mic.m4a` and
        // `session.json` at 0600 as soon as the file exists.
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    @discardableResult
    func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, writer.status == .writing else { return false }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard time.isValid else { return false }
        if !sessionStarted {
            writer.startSession(atSourceTime: time)
            sessionStarted = true
        }
        guard input.isReadyForMoreMediaData else { return false }
        guard input.append(sampleBuffer) else { return false }
        lastPresentationTime = time
        if acceptedFirstFrameUptime == nil { acceptedFirstFrameUptime = ScreenClipTimeline.currentUptime }
        return true
    }

    func finish() async -> ScreenRecorderWriterResult {
        lock.lock()
        if finished {
            let existing = result ?? ScreenRecorderWriterResult()
            lock.unlock()
            return existing
        }
        finished = true
        let started = sessionStarted
        let end = lastPresentationTime
        lock.unlock()

        // Only a writer still in `.writing` may be ended. `AVAssetWriter` raises
        // an exception for `endSession`/`markAsFinished`/`finishWriting` in any
        // other state, and a stream that died on us can have failed the writer
        // already — the clip's bytes are still read below either way.
        if writer.status == .writing {
            if started, end.isValid { writer.endSession(atSourceTime: end) }
            input.markAsFinished()
            await writer.finishWriting()
        }

        var outcome = ScreenRecorderWriterResult()
        if writer.status == .failed {
            outcome.failureMessage = writer.error?.localizedDescription
                ?? ScreenRecorderWriterError.cannotStart.localizedDescription
        }
        outcome.bytes = ScreenClipStore.fileSize(of: outputURL, fileManager: fileManager)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.path)
        lock.lock()
        result = outcome
        lock.unlock()
        return outcome
    }

    func cancel() {
        lock.lock()
        let alreadyFinished = finished
        finished = true
        result = ScreenRecorderWriterResult()
        lock.unlock()
        guard !alreadyFinished else { return }
        writer.cancelWriting()
        try? fileManager.removeItem(at: outputURL)
    }
}

struct ScreenRecorderLiveWriterFactory: ScreenRecorderWriterMaking {
    func makeWriter(url: URL, pixelSize: CGSize,
                    settings: ScreenClipSettings) throws -> ScreenRecorderVideoWriting {
        try ScreenRecorderWriter(url: url, pixelSize: pixelSize, settings: settings)
    }
}
