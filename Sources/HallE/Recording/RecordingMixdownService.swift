import Foundation
import AVFoundation

/// What a mixdown attempt established about this recording's audio coverage.
/// The distinction matters because the cloud providers upload a single file:
/// when a second track holds speech and the mix is missing, that upload covers
/// one side of the call only.
enum RecordingMixdownOutcome: Equatable {
    /// There is nothing to mix — one track only, or a second track that holds
    /// no audio at all. The microphone file alone is the whole recording.
    case notNeeded
    case mixed(String)
    /// A second track holds audio and the mix could not be produced.
    case failed
}

enum RecordingMixdownService {
    private struct LoadedSegment {
        let track: AVAssetTrack
        let duration: CMTime
        let offsetSeconds: TimeInterval
    }

    static func makePlaybackMix(for session: RecordingSession,
                                in recordingsRoot: URL = AppPaths.recordingsDir) async -> RecordingMixdownOutcome {
        // Stated rather than left to the file checks below: a text-only session
        // has no tracks to mix, and must not have a `playback.m4a` written into
        // its folder on the way to finding that out.
        guard !session.isTextOnly else { return .notNeeded }

        let micDescriptors = session.allMicSegments(in: recordingsRoot)
            .filter { FileManager.default.fileExists(atPath: $0.url.path) }
        let systemDescriptors = session.allSystemAudioSegments(in: recordingsRoot)
            .filter { FileManager.default.fileExists(atPath: $0.url.path) }

        // Nothing to mix when there is at most one mic file and no system audio file on disk.
        guard !micDescriptors.isEmpty,
              !systemDescriptors.isEmpty || micDescriptors.count > 1
        else { return .notNeeded }

        let outputName = "playback.m4a"
        let folder = session.folderURL(in: recordingsRoot)
        let outputURL = folder.appendingPathComponent(outputName)
        let stagingURL = folder.appendingPathComponent("playback.staging-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: stagingURL) }

        do {
            let (micLoaded, micUnreadable) = await loadSegments(micDescriptors)
            let (systemLoaded, systemUnreadable) = await loadSegments(systemDescriptors)

            // An unreadable system file (e.g. corrupt bytes) must never be treated
            // as "nothing to mix" when no readable system segment replaced it.
            if systemLoaded.isEmpty && systemUnreadable > 0 {
                return .failed
            }

            // A system file that carries no audio — no track, or a track with
            // no samples — is the one case where a single microphone file really
            // is the complete recording, so it must not be reported as a failure.
            if systemLoaded.isEmpty && micLoaded.count <= 1 {
                return micUnreadable > 0 ? .failed : .notNeeded
            }

            // If we have system audio (or multiple mic segments) we need at least
            // one readable mic segment to build the combined playback file.
            guard !micLoaded.isEmpty else { return .failed }

            let composition = AVMutableComposition()
            guard let micTrack = composition.addMutableTrack(withMediaType: .audio,
                                                             preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return .failed }
            try insert(micLoaded, into: micTrack)

            if !systemLoaded.isEmpty {
                guard let systemTrack = composition.addMutableTrack(withMediaType: .audio,
                                                                    preferredTrackID: kCMPersistentTrackID_Invalid)
                else { return .failed }
                try insert(systemLoaded, into: systemTrack)
            }

            guard let exporter = AVAssetExportSession(asset: composition,
                                                       presetName: AVAssetExportPresetAppleM4A) else { return .failed }
            exporter.outputURL = stagingURL
            exporter.outputFileType = .m4a
            await exporter.export()
            guard exporter.status == .completed else {
                Log.rec.error("recording mixdown failed: \(exporter.error?.localizedDescription ?? "unknown", privacy: .public)")
                return .failed
            }
            if FileManager.default.fileExists(atPath: outputURL.path) {
                _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: stagingURL)
            } else {
                try FileManager.default.moveItem(at: stagingURL, to: outputURL)
            }
            return .mixed(outputName)
        } catch {
            Log.rec.error("recording mixdown failed: \(error, privacy: .public)")
            return .failed
        }
    }

    private static func loadSegments(_ descriptors: [(fileName: String, url: URL, offsetSeconds: TimeInterval)]) async -> (loaded: [LoadedSegment], unreadableCount: Int) {
        var loaded: [LoadedSegment] = []
        var unreadableCount = 0
        for descriptor in descriptors {
            let asset = AVURLAsset(url: descriptor.url)
            do {
                let duration = try await asset.load(.duration)
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                if let track = tracks.first, CMTimeGetSeconds(duration) > 0 {
                    loaded.append(LoadedSegment(track: track, duration: duration, offsetSeconds: descriptor.offsetSeconds))
                } else {
                    // Distinguish a genuinely 0-byte empty file from non-empty corrupt data.
                    let size = (try? descriptor.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if size > 0 { unreadableCount += 1 }
                }
            } catch {
                unreadableCount += 1
            }
        }
        return (loaded, unreadableCount)
    }

    private static func insert(_ segments: [LoadedSegment], into compositionTrack: AVMutableCompositionTrack) throws {
        var cursorSeconds: TimeInterval = 0
        for segment in segments {
            let insertAt = max(cursorSeconds, segment.offsetSeconds)
            let atTime = CMTime(seconds: insertAt, preferredTimescale: 600)
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: segment.duration),
                of: segment.track,
                at: atTime
            )
            cursorSeconds = insertAt + CMTimeGetSeconds(segment.duration)
        }
    }

    /// Runs the mix and records what it established on the session, so a
    /// failure is durable rather than a log line nobody sees. Returns the
    /// session as it now stands; it is saved only when something changed.
    static func refreshPlaybackMix(for session: RecordingSession,
                                   in recordingsRoot: URL = AppPaths.recordingsDir) async -> RecordingSession {
        var updated = session
        switch await makePlaybackMix(for: session, in: recordingsRoot) {
        case .mixed(let playback):
            updated.playbackFileName = playback
            updated.mixdownFailedAt = nil
        case .failed:
            updated.mixdownFailedAt = Date()
        case .notNeeded:
            // A recording that never needed a mix has full coverage, so a
            // stale failure from an earlier attempt must not keep blocking it.
            guard session.mixdownFailedAt != nil else { return session }
            updated.mixdownFailedAt = nil
        }
        updated.save(in: recordingsRoot)
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
        return updated
    }
}
