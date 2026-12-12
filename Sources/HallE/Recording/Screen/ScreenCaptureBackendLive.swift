import Foundation
import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

// Public API of this file — the only place in Imba-Context that imports
// ScreenCaptureKit. Everything above it works on `ScreenRecorderSurface` values
// and the seams in `ScreenRecorderSession.swift`.
//
//   enum ScreenCaptureBackendLive
//       static func make() -> ScreenRecorderSession
//
// Three things this file deliberately never calls, because calling them would
// throw away the privacy argument that chose the picker in the first place
// (ADR 0011, *Security and privacy*):
//
//   * System-wide shareable-content queries. A display filter needs only the
//     selected display and Imba-Context’s own process-scoped application record.
//   * `CGWindowListCopyWindowInfo` — the same, plus window titles.
//   * `CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess` — the
//     app must not raise a permission prompt of its own accord (the quiet-launch
//     rule of PR #20). The picker is presented, and if macOS refuses, the user
//     sees one line in the in-app banner.
//
// No window title is read here. `SCContentFilter` cannot be introspected at all
// on macOS 14 (`includedApplications` and its siblings are 15.2+), so
// `owningAppName` is simply `nil` there, and the notice says *Window* or
// *Display*. That is a decision, not a gap to close later.

@MainActor
enum ScreenCaptureBackendLive {
    /// The real engine, with the system picker, an `SCStream` and an
    /// `AVAssetWriter` behind it.
    static func make() -> ScreenRecorderSession {
        ScreenRecorderSession(picker: ScreenRecorderSystemPicker(),
                              streamer: ScreenRecorderStream(),
                              writerFactory: ScreenRecorderLiveWriterFactory(),
                              excludedBundleIDs: [AppPaths.bundleID],
                              excludedWindowIDs: { ownWindowIDs() })
    }

    /// Imba-Context's own windows, so the picker does not offer them (ADR 0011 D2).
    /// `NSApp.windows` is the app's own list — nothing here looks at anyone
    /// else's windows.
    static func ownWindowIDs() -> [UInt32] {
        NSApp?.windows.compactMap { window in
            let number = window.windowNumber
            return number > 0 ? UInt32(number) : nil
        } ?? []
    }
}

/// What the picker chose, carrying the `SCContentFilter` the stream needs. The
/// seam `ScreenRecorderSession` codes against only sees `surface`, so a test's
/// fake surface needs no ScreenCaptureKit type at all.
@MainActor
final class ScreenRecorderPickedFilter: ScreenRecorderPickedSurface {
    let filter: SCContentFilter
    let surface: ScreenRecorderSurface

    init(filter: SCContentFilter, surface: ScreenRecorderSurface) {
        self.filter = filter
        self.surface = surface
    }
}

/// `SCContentSharingPicker` wrapped so `ScreenRecorderSession` can await one
/// choice. The picker is a shared singleton and is marked active **only** around
/// the call that presents it, never at launch.
@MainActor
final class ScreenRecorderSystemPicker: NSObject, ScreenRecorderSurfacePicking, SCContentSharingPickerObserver {
    private var pending: CheckedContinuation<ScreenRecorderPickedSurface?, Error>?
    private var observing = false

    func pick(excludedBundleIDs: [String],
              excludedWindowIDs: [UInt32]) async throws -> ScreenRecorderPickedSurface? {
        guard pending == nil else { throw ScreenRecorderSessionError.alreadyRecording }
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        // Window first, display allowed — the owner's story is a client sharing
        // a window inside a call app, but a whole display must stay possible.
        if #available(macOS 15.2, *) {
            configuration.allowedPickerModes = [.singleWindow, .singleDisplay]
        } else {
            // Earlier releases cannot identify the display in the user's filter.
            configuration.allowedPickerModes = [.singleWindow]
        }
        configuration.excludedBundleIDs = excludedBundleIDs
        configuration.excludedWindowIDs = excludedWindowIDs.map { Int($0) }
        // One surface for the life of the clip: a filter that changed mid-clip
        // would silently start recording something the user picked for a
        // different reason.
        configuration.allowsChangingSelectedContent = false
        // Both, deliberately. The header says a picker with no per-stream
        // configuration falls back to `defaultConfiguration`, and this picker is
        // presented without a stream; the Swift overlay also exposes
        // `configuration`, and nothing documents that one as forwarding to the
        // other. If the exclusions were set on the property the picker ignores,
        // Imba-Context's own windows would silently stay selectable.
        picker.defaultConfiguration = configuration
        picker.configuration = configuration
        picker.maximumStreamCount = 1
        if !observing {
            picker.add(self)
            observing = true
        }
        picker.isActive = true
        defer { picker.isActive = false }
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            picker.present(using: .window)
        }
    }

    func cancelPicking() {
        SCContentSharingPicker.shared.isActive = false
        resume(with: .success(nil))
    }

    // MARK: - SCContentSharingPickerObserver

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                          didCancelFor stream: SCStream?) {
        Task { @MainActor in self.resume(with: .success(nil)) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                          didUpdateWith filter: SCContentFilter,
                                          for stream: SCStream?) {
        Task { @MainActor in
            let rect = filter.contentRect
            let kind: ScreenSurfaceKind = filter.style == .display ? .display : .window
            let surface = ScreenRecorderSurface(kind: kind,
                                                pointSize: rect.size,
                                                pointPixelScale: CGFloat(filter.pointPixelScale),
                                                owningAppName: kind == .window ? Self.owningAppName(of: filter) : nil)
            self.resume(with: .success(ScreenRecorderPickedFilter(filter: filter, surface: surface)))
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        // Classified here as well as around `startCapture`: a refusal can land
        // on either stage, and an unclassified one reaches the control as
        // `.other` — which offers *Try again* over a grant that will refuse
        // identically, instead of *Open System Settings*.
        Task { @MainActor in
            self.resume(with: .failure(ScreenCaptureFailureClassifier.classify(error)))
        }
    }

    /// The **application** name, and only where macOS supplies it lawfully —
    /// `includedApplications` is macOS 15.2+. Never a window title. The result
    /// is sanitized before it is stored, by `ScreenRecorderSession`.
    private static func owningAppName(of filter: SCContentFilter) -> String? {
        guard #available(macOS 15.2, *) else { return nil }
        if let application = filter.includedApplications.first {
            return application.applicationName
        }
        if let window = filter.includedWindows.first {
            return window.owningApplication?.applicationName
        }
        return nil
    }

    private func resume(with result: Result<ScreenRecorderPickedSurface?, Error>) {
        guard let continuation = pending else { return }
        pending = nil
        continuation.resume(with: result)
    }
}

/// A display needs a second, explicit filter: picker exclusions only decide
/// which sources can be chosen. A failure to exclude Imba-Context must never fall
/// back to handing the entire display to the writer.
enum ScreenCapturePrivacy {
    static func filterForCapture<Filter>(_ picked: Filter, kind: ScreenSurfaceKind,
                                         excludingOwnWindows: () async throws -> Filter?) async throws -> Filter {
        guard kind == .display else { return picked }
        guard let protected = try await excludingOwnWindows() else { throw DisplayProtectionUnavailable() }
        return protected
    }

    struct DisplayProtectionUnavailable: LocalizedError {
        var errorDescription: String? {
            PublicUICopy.text("Imba-Context couldn’t exclude its windows from this display. Choose a single window to record.",
                              "Imba-Context no pudo excluir sus ventanas de esta pantalla. Elige una sola ventana para grabar.")
        }
    }
}

/// Turns the one ScreenCaptureKit error the UI has to react to differently
/// into a Imba-Context error with Imba-Context copy. This is the only place allowed to read
/// an `SCStreamError` code — above it nothing imports ScreenCaptureKit — and it
/// is the only way the app can learn the Screen Recording grant is missing,
/// because it never calls `CGPreflightScreenCaptureAccess` (the quiet-launch
/// rule). Anything else is passed through untouched, so a backend's own
/// sentence still reaches the banner.
enum ScreenCaptureFailureClassifier {
    static func classify(_ error: Error) -> Error {
        let failure = error as NSError
        guard failure.domain == SCStreamErrorDomain,
              failure.code == SCStreamError.Code.userDeclined.rawValue else { return error }
        return ScreenRecordingPermissionError()
    }
}

/// The `SCStream` half. Frames arrive on a private serial queue and go straight
/// into the writer from there; nothing is buffered, analysed or sampled.
@MainActor
final class ScreenRecorderStream: NSObject, ScreenRecorderStreaming, SCStreamOutput, SCStreamDelegate {
    var onFirstFrame: ((TimeInterval) -> Void)?
    var onStopped: ((String?) -> Void)?

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "cl.gabriel.hall-e.screen-capture", qos: .userInitiated)
    private let state = FrameState()

    /// The little mutable box the capture queue touches. `SCStream` calls back
    /// off the main actor, so the writer reference and the first-frame flag live
    /// behind a lock rather than on the main actor.
    private final class FrameState: @unchecked Sendable {
        private let lock = NSLock()
        private var writer: ScreenRecorderVideoWriting?
        private var sawFirstFrame = false

        func begin(writer: ScreenRecorderVideoWriting) {
            lock.lock(); defer { lock.unlock() }
            self.writer = writer
            sawFirstFrame = false
        }

        func end() {
            lock.lock(); defer { lock.unlock() }
            writer = nil
        }

        /// Returns true the first time a frame is accepted, so the caller knows
        /// to stamp the monotonic origin exactly once.
        func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
            lock.lock()
            let target = writer
            lock.unlock()
            guard let target, target.append(sampleBuffer) else { return false }
            lock.lock(); defer { lock.unlock() }
            guard !sawFirstFrame else { return false }
            sawFirstFrame = true
            return true
        }
    }

    func start(surface: ScreenRecorderPickedSurface,
               writer: ScreenRecorderVideoWriting,
               configuration: ScreenRecorderStreamConfiguration) async throws {
        guard let picked = surface as? ScreenRecorderPickedFilter else {
            throw ScreenRecorderSessionError.unusableSurface
        }
        let filter = try await ScreenCapturePrivacy.filterForCapture(picked.filter, kind: picked.surface.kind) {
            guard #available(macOS 15.2, *), picked.filter.includedDisplays.count == 1,
                  let display = picked.filter.includedDisplays.first
            else { return nil }
            // A refusal here is a missing grant, not a filter Imba-Context could not
            // build, and it has to say so: the old `try?` turned it into
            // "choose a single window", which is advice that cannot work.
            // Anything else still falls back to refusing the display capture.
            let ownContent: SCShareableContent
            do { ownContent = try await SCShareableContent.currentProcess } catch {
                let classified = ScreenCaptureFailureClassifier.classify(error)
                if classified is ScreenRecordingPermissionError { throw classified }
                return nil
            }
            guard let app = ownContent.applications.first(where: { $0.processID == ProcessInfo.processInfo.processIdentifier })
            else { return nil }
            // This excludes all present and future windows of this process.
            // No other app's windows are enumerated or inspected.
            let protected = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: [])
            protected.includeMenuBar = picked.filter.includeMenuBar
            return protected
        }
        let streamConfiguration = SCStreamConfiguration()
        streamConfiguration.width = Int(configuration.pixelSize.width)
        streamConfiguration.height = Int(configuration.pixelSize.height)
        streamConfiguration.minimumFrameInterval = CMTime(value: 1,
                                                          timescale: CMTimeScale(configuration.framesPerSecond))
        streamConfiguration.showsCursor = configuration.showsCursor
        // ADR 0011 D4: no audio inside the clip, ever. The meeting's own audio
        // recording is the transcript's source.
        streamConfiguration.capturesAudio = false
        // "When false, the output only scales down" — which is exactly the
        // never-upscale rule; a small window is not blown up into blur.
        streamConfiguration.scalesToFit = false
        streamConfiguration.preservesAspectRatio = true
        streamConfiguration.queueDepth = 5
        streamConfiguration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        state.begin(writer: writer)
        let stream = SCStream(filter: filter, configuration: streamConfiguration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = stream
        do {
            try await stream.startCapture()
        } catch {
            state.end()
            self.stream = nil
            throw ScreenCaptureFailureClassifier.classify(error)
        }
    }

    func stop() async throws {
        guard let stream else { return }
        self.stream = nil
        state.end()
        try await stream.stopCapture()
    }

    // MARK: - SCStreamOutput

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        // Only complete frames carry new pixels; idle, blank and suspended ones
        // would be written as duplicates of a frame we already have.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete else { return }
        guard state.append(sampleBuffer) else { return }
        let uptime = ScreenClipTimeline.currentUptime
        Task { @MainActor in
            guard self.stream === stream else { return }
            self.onFirstFrame?(uptime)
        }
    }

    // MARK: - SCStreamDelegate

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        // The message is already user-facing copy; it never names the file or
        // the surface, because it reaches the in-app banner (ADR 0011 D7).
        Task { @MainActor in
            guard self.stream === stream else { return }
            self.stream = nil
            self.onStopped?(nil)
        }
    }
}
