import Foundation

@MainActor
enum RecordingDeletionService {
    enum DeletionError: LocalizedError {
        case activeRecording
        case activeProcessing
        case audioStillOnDisk

        var errorDescription: String? {
            switch self {
            case .activeRecording: "Stop the active recording before deleting it."
            case .activeProcessing: "Wait for this recording to finish processing before deleting it."
            case .audioStillOnDisk:
                PublicUICopy.text("Imba-Context could not finish deleting this recording: its audio is still on this Mac. The link in your note was left as it is. Open the recordings folder to see where the audio ended up.",
                                  "Imba-Context no pudo terminar de borrar esta grabación: su audio sigue en esta Mac. El enlace en tu nota quedó igual. Abre la carpeta de grabaciones para ver dónde quedó el audio.")
            }
        }
    }

    static func delete(_ session: RecordingSession,
                       database: AppDatabase = .shared,
                       recordingsDirectory: URL = AppPaths.recordingsDir) async throws {
        guard RecordingService.shared.currentSession?.id != session.id else {
            throw DeletionError.activeRecording
        }
        guard !RecordingCoordinator.isProcessing(sessionID: session.id) else {
            throw DeletionError.activeProcessing
        }
        if RecordingPlaybackService.shared.activeSessionID == session.id {
            RecordingPlaybackService.shared.stop()
        }
        // The folder the recording is in right now wins over the one this
        // handle remembers: deleting the remembered path is a silent no-op
        // once they diverge, and reporting success for it would clear the
        // note's `recording_path` while the audio stayed on disk — orphaned,
        // and back in the list on the next scan (M8).
        let located = RecordingStore.sessions(in: recordingsDirectory).first { $0.id == session.id }
        try RecordingStore.deleteSessionFolder(relativePath: located?.folderPath ?? session.folderPath ?? session.slug,
                                               recordingsDirectory: recordingsDirectory)
        // Nothing the user can see is changed until the audio is really gone.
        // A recording that was already deleted is found nowhere and the
        // deletion stands, as it always has.
        guard !RecordingStore.sessions(in: recordingsDirectory).contains(where: { $0.id == session.id }) else {
            throw DeletionError.audioStillOnDisk
        }
        await removeOrphanedAdHocMeeting(for: session, database: database,
                                         recordingsDirectory: recordingsDirectory)
        RecordingCoordinator.cancelScheduledRetry(sessionID: session.id)
        if recordingsDirectory.standardizedFileURL.resolvingSymlinksInPath()
            == AppPaths.recordingsDir.standardizedFileURL.resolvingSymlinksInPath() {
            TranscriptMarkdownMaterializer.remove(sessionID: session.id)
        }
        clearRecordingPath(in: session.notePath)
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
    }

    /// *Descartar* at Stop (ADR 0009 §9, *Mistaken Record*). The capture has
    /// only just finished, so it is still `RecordingService`'s current session
    /// and the ordinary guard would refuse it; releasing the finished session
    /// first is what lets the answer take effect at once rather than half a
    /// second later, while a running recorder stays untouchable.
    static func discardAtStop(_ session: RecordingSession,
                              database: AppDatabase = .shared,
                              recordingsDirectory: URL = AppPaths.recordingsDir) async throws {
        RecordingService.shared.releaseFinishedSession(id: session.id)
        try await delete(session, database: database, recordingsDirectory: recordingsDirectory)
    }

    /// A meeting this Mac created ad hoc exists only to hold its recordings
    /// (ADR 0009 §10). Deleting the last of them must take the
    /// `local_capture_event` row too, or a mistaken Record stays in the agenda
    /// for an hour with nothing behind it. A meeting that still has another
    /// recording, and a browser-call meeting, are both left alone.
    @discardableResult
    static func removeOrphanedAdHocMeeting(for session: RecordingSession,
                                           database: AppDatabase = .shared,
                                           recordingsDirectory: URL = AppPaths.recordingsDir) async -> Bool {
        guard let eventID = AdHocMeetingRenameService.localEventID(forDedupKey: session.eventDedupKey),
              !RecordingStore.sessions(in: recordingsDirectory)
                  .contains(where: { $0.eventDedupKey == session.eventDedupKey }) else { return false }
        AdHocMeetingRenameService.forget(dedupKey: session.eventDedupKey)
        return await LocalCaptureEventStore.shared.deleteAdHoc(id: eventID, database: database)
    }

    private static func clearRecordingPath(in notePath: String?) {
        guard let notePath,
              let config = ObsidianVaultConfig.load(),
              let vaultURL = VaultAccess.currentVaultURL() else { return }
        do {
            try VaultWriter(vaultURL: vaultURL).updateFrontmatter(
                relativePath: notePath,
                key: "recording_path",
                value: "",
                pathBuilder: VaultPathBuilder(config: config))
        } catch {
            Log.rec.warning("recording deleted but note link could not be cleared: \(error, privacy: .public)")
        }
    }
}
