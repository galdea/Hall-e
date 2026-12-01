import Foundation

/// Renames an ad hoc meeting — from the name panel that follows Record, or
/// later from the session UI — and carries the new title to everything that
/// already holds a copy of it: the agenda row, the live capture, the saved
/// sessions on disk and the meeting note's frontmatter.
///
/// The dedup key is deliberately untouched. The note is found by
/// `hall_e_event_id` and the project assignment is keyed by dedup key, so both
/// stay attached to the same meeting across any number of renames.
@MainActor
enum AdHocMeetingRenameService {
    enum RenameError: LocalizedError {
        case notAdHoc
        case activeProcessing

        var errorDescription: String? {
            switch self {
            case .notAdHoc:
                PublicUICopy.text("Only a recording started without a calendar event can be renamed here.",
                                  "Aquí solo se puede renombrar una grabación iniciada sin evento del calendario.")
            case .activeProcessing:
                PublicUICopy.text("Wait for this recording to finish processing before renaming it.",
                                  "Espera a que esta grabación termine de procesarse antes de renombrarla.")
            }
        }
    }

    /// `local:<id>` → `<id>`, and nil for anything that is not a local meeting.
    nonisolated static func localEventID(forDedupKey key: String) -> String? {
        guard key.hasPrefix("local:") else { return nil }
        let id = String(key.dropFirst("local:".count))
        return id.isEmpty ? nil : id
    }

    /// A session the user may rename: one of this Mac's ad hoc meetings, not a
    /// calendar meeting and not a recording that is mid-processing.
    static func canRename(_ session: RecordingSession) -> Bool {
        localEventID(forDedupKey: session.eventDedupKey) != nil
            && session.sourceKind == .manual
            && !RecordingCoordinator.isProcessing(sessionID: session.id)
    }

    static func rename(session: RecordingSession, to raw: String) async throws {
        guard let eventID = localEventID(forDedupKey: session.eventDedupKey),
              session.sourceKind == .manual else { throw RenameError.notAdHoc }
        guard !RecordingCoordinator.isProcessing(sessionID: session.id) else {
            throw RenameError.activeProcessing
        }
        guard let title = AdHocMeeting.typedName(raw, placeholder: session.eventTitle) else { return }
        await apply(title: title, eventID: eventID, dedupKey: session.eventDedupKey)
    }

    /// The name panel's answer. `nil` — skip, dismiss or an untouched
    /// placeholder — leaves the meeting with its placeholder title.
    static func applyPanelAnswer(_ raw: String?, placeholder: String,
                                 eventID: String, dedupKey: String) async {
        guard let title = AdHocMeeting.typedName(raw, placeholder: placeholder) else { return }
        await apply(title: title, eventID: eventID, dedupKey: dedupKey)
    }

    private static func apply(title: String, eventID: String, dedupKey: String) async {
        await LocalCaptureEventStore.shared.rename(id: eventID, title: title)
        RecordingService.shared.renameCurrentSession(dedupKey: dedupKey, to: title)
        var notePaths: Set<String> = []
        for stored in RecordingStore.allSessions() where stored.eventDedupKey == dedupKey {
            guard RecordingService.shared.currentSession?.id != stored.id else { continue }
            AdHocMeeting.renamed(session: stored, to: title).save()
            if let path = stored.notePath { notePaths.insert(path) }
        }
        if let live = RecordingService.shared.currentSession, live.eventDedupKey == dedupKey,
           let path = live.notePath {
            notePaths.insert(path)
        }
        for path in notePaths { updateNoteTitle(relativePath: path, title: title) }
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
    }

    /// The note keeps its filename: it is identified by `hall_e_event_id`, and
    /// moving it would strand the links already written into the daily note and
    /// the project index.
    private static func updateNoteTitle(relativePath: String, title: String) {
        guard let config = ObsidianVaultConfig.load(),
              let vaultURL = VaultAccess.currentVaultURL() else { return }
        do {
            try VaultWriter(vaultURL: vaultURL).updateFrontmatter(
                relativePath: relativePath, key: "title", value: title,
                pathBuilder: VaultPathBuilder(config: config))
        } catch {
            Log.obsidian.error("ad hoc note retitle failed: \(error, privacy: .public)")
        }
    }
}
