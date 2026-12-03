import Foundation
import CoreGraphics

// Public API of this file — the capture orchestration, with the picker, the
// stream and the writer all behind seams so the whole state machine runs on
// fakes without a display (ADR 0011 D2, D4, D8).
//
//   protocol ScreenRecorderPickedSurface              carries the opaque filter
//       var surface: ScreenRecorderSurface { get }
//   protocol ScreenRecorderSurfacePicking             the system picker
//   struct ScreenRecorderStreamConfiguration          what the stream is asked for
//   protocol ScreenRecorderStreaming                  SCStream behind a seam
//   enum ScreenRecorderSessionError
//   final class ScreenRecorderSession: ScreenCaptureBackend
//       var onStreamFailure / onClipSelfFinished / onClipAbandoned
//       var isBusy: Bool
//       func cancelPicking()
//
// Why `onClipSelfFinished` exists, since it is the one addition to CORE's seam:
// `ScreenRecordingController.handleStreamFailure` only clears its own state — it
// calls neither `backend.stop()` nor `onClipFinished`. So when the engine itself
// ends a clip (the shared window closed, the disk floor was reached), the engine
// has to close the file and publish the finished clip, or a perfectly good file
// would be reported as interrupted at the next launch. It is a property on this
// class, **not** on `ScreenCaptureBackend`: CORE's protocol is unchanged.

/// The picker's answer. The concrete type carries whatever the capture API needs
/// (an `SCContentFilter`); everything this file reads about it is the plain
/// `ScreenRecorderSurface`, which holds no window title (ADR 0011 D5).
@MainActor
protocol ScreenRecorderPickedSurface: AnyObject {
    var surface: ScreenRecorderSurface { get }
}

@MainActor
protocol ScreenRecorderSurfacePicking: AnyObject {
    /// Presents the system picker, window mode first, display allowed.
    /// `nil` means the user dismissed it without choosing — not an error.
    func pick(excludedBundleIDs: [String],
              excludedWindowIDs: [UInt32]) async throws -> ScreenRecorderPickedSurface?
    /// Takes a presented picker down and resolves a pending `pick` with `nil`.
    /// Called when the meeting ends or the app quits while the picker is up.
    func cancelPicking()
}

struct ScreenRecorderStreamConfiguration: Equatable, Sendable {
    var pixelSize: CGSize
    var framesPerSecond: Int
    /// ADR 0011 D4: the owner's own pointer is kept, because the owner points
    /// while talking. The client's pointer is not a cursor here at all — it
    /// arrives as pixels inside the call app's video.
    var showsCursor = true
    /// Always false. The meeting's audio recording is the transcript's source;
    /// a second copy of recorded voice inside the video buys nothing and would
    /// have to be disclosed separately.
    var capturesAudio = false
}

@MainActor
protocol ScreenRecorderStreaming: AnyObject {
    /// The monotonic uptime at which the first frame was actually captured —
    /// not when the request was made, because the picker was up in between.
    var onFirstFrame: ((TimeInterval) -> Void)? { get set }
    /// The stream ended on its own. The message is already user-facing and
    /// never names a file or a surface.
    var onStopped: ((String?) -> Void)? { get set }
    func start(surface: ScreenRecorderPickedSurface,
               writer: ScreenRecorderVideoWriting,
               configuration: ScreenRecorderStreamConfiguration) async throws
    func stop() async throws
}

enum ScreenRecorderSessionError: LocalizedError {
    case alreadyRecording
    case notEnoughDiskSpace
    case sessionFolderMissing
    case unusableSurface

    var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            PublicUICopy.text("A screen recording is already running.",
                              "Ya hay una grabación de pantalla en curso.")
        case .notEnoughDiskSpace:
            ScreenRecorderDisk.refuseToStartMessage
        case .sessionFolderMissing:
            PublicUICopy.text("This meeting's recording folder is not there any more.",
                              "La carpeta de grabación de esta reunión ya no está.")
        case .unusableSurface:
            PublicUICopy.text("That surface cannot be recorded.",
                              "Esa superficie no se puede grabar.")
        }
    }
}

@MainActor
final class ScreenRecorderSession: ScreenCaptureBackend {
    /// CORE's seam: a stream that died on its own. Reaches the in-app banner
    /// only — never a notification (ADR 0011 D7).
    var onStreamFailure: ((String) -> Void)?
    /// Engine-owned: a clip this object closed by itself. Fired **before**
    /// `onStreamFailure`, so the finished metadata is written before the
    /// controller forgets the clip.
    var onClipSelfFinished: ((ScreenClip) -> Void)?
    /// A clip that never received a frame. Its file was removed, so its index
    /// entry has to go too or every later notice names a file that is not there.
    var onClipAbandoned: ((String) -> Void)?

    private let picker: ScreenRecorderSurfacePicking
    private let streamer: ScreenRecorderStreaming
    private let writerFactory: ScreenRecorderWriterMaking
    private let excludedBundleIDs: [String]
    private let excludedWindowIDs: @MainActor () -> [UInt32]
    private let availableBytes: (URL) -> Int64?
    private let now: () -> TimeInterval
    private let fileManager: FileManager
    /// How long `start` waits for the first frame before giving up on a precise
    /// offset. A clip is still recorded; the offset is simply stamped late.
    private let firstFrameTimeout: Duration
    private let diskPollInterval: Duration

    private var active: Active?
    private var isPicking = false
    /// The clip has been taken off `active` but its file is **not closed yet**.
    /// Without this the gate would go idle the instant `closeActiveClip` began,
    /// which is precisely the window in which the folder must not be renamed and
    /// the app must not quit (ADR 0011 D8).
    private var closingCount = 0
    private var isClosing: Bool { closingCount > 0 }
    /// The folder of the clip being closed, so `activeFolder` keeps naming it
    /// until the file is really shut.
    private var closingFolder: URL?
    private var diskWatchdog: Task<Void, Never>?

    private struct Active {
        var fileName: String
        var quality: ScreenClipQuality
        var surface: ScreenRecorderSurface
        var writer: ScreenRecorderVideoWriting
        var startedAtUptime: TimeInterval
        var firstFrameSeen: Bool
    }

    init(picker: ScreenRecorderSurfacePicking,
         streamer: ScreenRecorderStreaming,
         writerFactory: ScreenRecorderWriterMaking = ScreenRecorderLiveWriterFactory(),
         excludedBundleIDs: [String] = [AppPaths.bundleID],
         excludedWindowIDs: @escaping @MainActor () -> [UInt32] = { [] },
         availableBytes: @escaping (URL) -> Int64? = { ScreenRecorderDisk.availableBytes(at: $0) },
         now: @escaping () -> TimeInterval = { ScreenClipTimeline.currentUptime },
         fileManager: FileManager = .default,
         firstFrameTimeout: Duration = .seconds(5),
         diskPollInterval: Duration = .seconds(2)) {
        self.picker = picker
        self.streamer = streamer
        self.writerFactory = writerFactory
        self.excludedBundleIDs = excludedBundleIDs
        self.excludedWindowIDs = excludedWindowIDs
        self.availableBytes = availableBytes
        self.now = now
        self.fileManager = fileManager
        self.firstFrameTimeout = firstFrameTimeout
        self.diskPollInterval = diskPollInterval
    }

    /// True while the picker is up, a clip is being written, or a clip is being
    /// closed. The termination guard and the refile gate key off this.
    var isBusy: Bool { isPicking || active != nil || isClosing }

    /// The session folder a clip is being written into right now, so the refile
    /// gate can wait for *this* meeting's clip without blocking on, or stopping,
    /// a clip that belongs to the meeting after it. `nil` while the picker is up,
    /// because no file has been opened yet.
    ///
    /// It survives the closing window on purpose: the file is still open while
    /// it is being finalized, and that is exactly when the folder must not be
    /// renamed out from under it.
    var activeFolder: URL? {
        active?.writer.outputURL.deletingLastPathComponent() ?? closingFolder
    }

    func cancelPicking() {
        guard isPicking else { return }
        picker.cancelPicking()
    }

    // MARK: - ScreenCaptureBackend

    func start(_ request: ScreenCaptureRequest) async throws -> ScreenCaptureStarted? {
        guard active == nil, !isPicking else { throw ScreenRecorderSessionError.alreadyRecording }
        // The folder belongs to the capture that is already running. The engine
        // never creates it: after a refile that would resurrect a ghost folder
        // at the old path.
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: request.folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw ScreenRecorderSessionError.sessionFolderMissing
        }
        guard ScreenRecorderDisk.mayStartClip(freeBytes: availableBytes(request.folder)) else {
            throw ScreenRecorderSessionError.notEnoughDiskSpace
        }

        isPicking = true
        let picked: ScreenRecorderPickedSurface?
        do {
            picked = try await picker.pick(excludedBundleIDs: excludedBundleIDs,
                                           excludedWindowIDs: excludedWindowIDs())
        } catch {
            isPicking = false
            throw error
        }
        isPicking = false
        guard let picked else { return nil }

        let surface = picked.surface
        guard let pixelSize = ScreenRecorderPresets.pixelSize(for: surface, quality: request.quality) else {
            throw ScreenRecorderSessionError.unusableSurface
        }
        let settings = request.quality.settings
        let url = request.folder.appendingPathComponent(request.fileName)
        let writer = try writerFactory.makeWriter(url: url, pixelSize: pixelSize, settings: settings)

        streamer.onFirstFrame = { [weak self] uptime in
            guard let self, let active = self.active, !active.firstFrameSeen else { return }
            self.active?.firstFrameSeen = true
            self.active?.startedAtUptime = uptime
        }
        streamer.onStopped = { [weak self] message in
            guard let self else { return }
            Task { @MainActor in
                await self.finalizeFromEngine(
                    reason: message ?? PublicUICopy.text(
                        "The screen recording stopped: the shared window or display is gone.",
                        "La grabación de pantalla se detuvo: la ventana o pantalla compartida ya no está."))
            }
        }

        active = Active(fileName: request.fileName, quality: request.quality, surface: surface,
                        writer: writer, startedAtUptime: now(), firstFrameSeen: false)
        do {
            try await streamer.start(surface: picked, writer: writer,
                                     configuration: ScreenRecorderStreamConfiguration(
                                        pixelSize: pixelSize,
                                        framesPerSecond: settings.framesPerSecond))
        } catch {
            writer.cancel()
            active = nil
            throw error
        }

        // The offset has to be the first captured frame, not the moment the
        // request was built: the user may have spent ten seconds in the picker.
        // A surface that never produces a frame still records — the offset is
        // simply stamped here instead, and that is said in the log.
        let deadline = ContinuousClock.now + firstFrameTimeout
        while active != nil, !(active?.firstFrameSeen ?? true), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if active != nil, !(active?.firstFrameSeen ?? true) {
            Log.rec.info("screen clip saw no frame inside the wait; the offset is stamped at the stream start")
            // Freeze the origin: the controller is about to publish this clip's
            // offset, and a frame arriving later must not move it underneath.
            active?.firstFrameSeen = true
        }

        guard let running = active else {
            // Stopped from under us while we waited. `finalizeFromEngine` has
            // already closed the file and published the clip.
            return nil
        }
        startDiskWatchdog(folder: request.folder)
        Log.rec.info("screen clip started \(request.fileName, privacy: .public) at \(Int(pixelSize.width), privacy: .public)x\(Int(pixelSize.height), privacy: .public)")
        return ScreenCaptureStarted(startedAtUptime: running.startedAtUptime,
                                    surfaceKind: surface.kind,
                                    owningAppName: ScreenRecorderPresets.sanitizedAppName(surface.owningAppName))
    }

    func stop() async throws -> ScreenClip {
        guard active != nil else { throw ScreenRecordingError.notRecording }
        guard let clip = await closeActiveClip() else { throw ScreenRecordingError.notRecording }
        return clip
    }

    // MARK: - Internals

    /// The engine ended the clip itself. Order matters: the finished clip is
    /// published first so `session.json` gets its duration and size, and only
    /// then does the banner hear about it and the controller drop the clip.
    private func finalizeFromEngine(reason: String) async {
        guard active != nil else { return }
        // Held across the callbacks as well as the close, so the gate cannot go
        // idle in the instant between the file closing and the clip's metadata
        // being published.
        closingCount += 1
        defer { closingCount -= 1 }
        let clip = await closeActiveClip()
        if let clip { onClipSelfFinished?(clip) }
        onStreamFailure?(reason)
    }

    /// Stops the stream, closes the file and turns what the engine knows into a
    /// `ScreenClip`. The duration comes from the monotonic clock rather than the
    /// media timeline, because a static screen produces very few frames and the
    /// media timeline would then report a clip far shorter than it was.
    private func closeActiveClip() async -> ScreenClip? {
        guard let running = active else { return nil }
        active = nil
        // Stays busy until the file is genuinely closed, not merely until it
        // stopped being the active clip.
        closingCount += 1
        closingFolder = running.writer.outputURL.deletingLastPathComponent()
        defer {
            closingCount -= 1
            if closingCount == 0 { closingFolder = nil }
        }
        diskWatchdog?.cancel()
        diskWatchdog = nil
        streamer.onFirstFrame = nil
        streamer.onStopped = nil
        try? await streamer.stop()

        let duration = ScreenClipTimeline.duration(fromUptime: running.startedAtUptime, toUptime: now())
        guard running.writer.hasMedia else {
            // Nothing was ever captured, so there is no file worth keeping.
            running.writer.cancel()
            onClipAbandoned?(running.fileName)
            Log.rec.error("screen clip \(running.fileName, privacy: .public) captured no frames and was discarded")
            return nil
        }
        let result = await running.writer.finish()
        if let failure = result.failureMessage {
            Log.rec.error("screen clip writer finished with an error: \(failure, privacy: .public)")
        }
        return ScreenClip(fileName: running.fileName,
                          quality: running.quality,
                          durationSeconds: duration,
                          bytes: result.bytes,
                          surfaceKind: running.surface.kind,
                          owningAppName: ScreenRecorderPresets.sanitizedAppName(running.surface.owningAppName))
    }

    /// ADR 0011 D8's running floor. It stops the **clip**, finalizing it, and
    /// never touches the meeting's audio.
    private func startDiskWatchdog(folder: URL) {
        diskWatchdog?.cancel()
        diskWatchdog = Task { @MainActor [weak self, diskPollInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: diskPollInterval)
                guard !Task.isCancelled, let self, self.active != nil else { return }
                guard ScreenRecorderDisk.mustStopClip(freeBytes: self.availableBytes(folder)) else { continue }
                Log.rec.error("screen clip stopped: free disk space below the floor")
                await self.finalizeFromEngine(reason: ScreenRecorderDisk.stoppedForDiskMessage)
                return
            }
        }
    }
}
