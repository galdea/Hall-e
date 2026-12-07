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
    static func makePlaybackMix(for session: RecordingSession,
                                in recordingsRoot: URL = AppPaths.recordingsDir) async -> RecordingMixdownOutcome {
        // Stated rather than left to the file checks below: a text-only session
        // has no tracks to mix, and must not have a `playback.m4a` written into
        // its folder on the way to finding that out.
        guard !session.isTextOnly,
              session.systemAudioFileName != nil,
              FileManager.default.fileExists(atPath: session.micURL(in: recordingsRoot).path),
              FileManager.default.fileExists(atPath: session.systemAudioURL(in: recordingsRoot).path)
        else { return .notNeeded }

        let outputName = "playback.m4a"
        let folder = session.folderURL(in: recordingsRoot)
        let outputURL = folder.appendingPathComponent(outputName)
        let stagingURL = folder.appendingPathComponent("playback.staging-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: stagingURL) }

        do {
            let composition = AVMutableComposition()
            let micAsset = AVURLAsset(url: session.micURL(in: recordingsRoot))
            let systemAsset = AVURLAsset(url: session.systemAudioURL(in: recordingsRoot))
            let systemDuration = try await systemAsset.load(.duration)
            // A system file that carries no audio — no track, or a track with
            // no samples — is the one case where the microphone alone really is
            // the complete recording, so it must not be reported as a failure.
            guard let systemSource = try await systemAsset.loadTracks(withMediaType: .audio).first,
                  CMTimeGetSeconds(systemDuration) > 0 else { return .notNeeded }
            guard let micSource = try await micAsset.loadTracks(withMediaType: .audio).first,
                  let micTrack = composition.addMutableTrack(withMediaType: .audio,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid),
                  let systemTrack = composition.addMutableTrack(withMediaType: .audio,
                                                                 preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return .failed }

            let micDuration = try await micAsset.load(.duration)
            try micTrack.insertTimeRange(CMTimeRange(start: .zero, duration: micDuration),
                                         of: micSource, at: .zero)
            // Align against when the mic actually began capturing, not the
            // session timestamp (stamped before the permission prompt).
            let offsetSeconds = session.timelineOffset(for: "system")
            try systemTrack.insertTimeRange(CMTimeRange(start: .zero, duration: systemDuration),
                                            of: systemSource,
                                            at: CMTime(seconds: offsetSeconds, preferredTimescale: 600))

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
