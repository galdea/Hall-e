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

    // MARK: - The hand-off from Stop to the transcription pipeline

    /// Meetings whose Stop has been pressed but whose processing pipeline has
    /// not taken ownership yet.
    ///
    /// `RecordingCoordinator.isProcessing` only becomes true after
    /// `finishCall`'s first `await`, so between the two there was a window in
    /// which a name typed into the panel looked safe to write, was written, and
    /// was then silently reverted by the pipeline's own `session.save()` of the
    /// copy it had already fetched. The mark is set synchronously inside
    /// `RecordingService.stop`, before any suspension, so the window does not
    /// exist: a name answered from here on is *queued*, never dropped and never
    /// raced (ADR 0009 §9).
    private static var handingOff: Set<String> = []
    /// A name typed during that hand-off, kept until the pipeline has made its
    /// last save and `finishedProcessing` can apply it. It is also written to
    /// the meeting row immediately, which is the durable copy: an answer given
    /// seconds before a crash survives there even though this does not.
    private static var pendingTitles: [String: String] = [:]

    static func beginHandoff(dedupKey: String) { handingOff.insert(dedupKey) }

    /// A capture that never reached the pipeline — a recorder failure, or a
    /// discarded short recording — releases the mark itself.
    static func endHandoff(dedupKey: String) { handingOff.remove(dedupKey) }

    /// A discarded capture has no session and no meeting left to rename.
    static func forget(dedupKey: String) {
        handingOff.remove(dedupKey)
        pendingTitles.removeValue(forKey: dedupKey)
    }

    /// Stop has been pressed, or the pipeline owns the session: the on-disk
    /// copy is not ours to write.
    static func isHandingOff(dedupKey: String) -> Bool { handingOff.contains(dedupKey) }

    static func pendingTitle(forDedupKey key: String) -> String? { pendingTitles[key] }

    /// Called from the pipeline's outermost `defer`, after its last save: the
    /// recordings on disk, and the note the pipeline may have created from the
    /// title it was holding, are reconciled with the meeting's real name.
    ///
    /// The name comes from the meeting row first and the in-memory queue only
    /// as a fallback. That matters: the queue dies with the process, while
    /// transcription can run for minutes, so a name typed at Stop and then a
    /// quit would otherwise reach the agenda and nothing else — and the
    /// `finishCall` resumed after relaunch works from the stale copy on disk.
    static func finishedProcessing(dedupKey: String, stillProcessing: Bool = false,
                                   database: AppDatabase = .shared,
                                   recordingsDirectory: URL = AppPaths.recordingsDir,
                                   retitleNote: @MainActor (String, String) -> Void = updateNoteTitle) async {
        handingOff.remove(dedupKey)
        // A second, overlapping pass is still saving; it owns the reconcile.
        guard !stillProcessing else { return }
        let queued = pendingTitles.removeValue(forKey: dedupKey)
        guard let eventID = localEventID(forDedupKey: dedupKey) else { return }
        guard let title = await LocalCaptureEventStore.shared.adHocTitle(id: eventID, database: database)
                ?? queued else { return }
        let stored = RecordingStore.sessions(in: recordingsDirectory).filter { $0.eventDedupKey == dedupKey }
        guard stored.contains(where: { $0.eventTitle != title }) else { return }
        await propagate(title: title, dedupKey: dedupKey, recordingsDirectory: recordingsDirectory,
                        retitleNote: retitleNote)
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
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
            && !isHandingOff(dedupKey: session.eventDedupKey)
    }

    static func rename(session: RecordingSession, to raw: String) async throws {
        guard let eventID = localEventID(forDedupKey: session.eventDedupKey),
              session.sourceKind == .manual else { throw RenameError.notAdHoc }
        guard !RecordingCoordinator.isProcessing(sessionID: session.id),
              !isHandingOff(dedupKey: session.eventDedupKey) else {
            throw RenameError.activeProcessing
        }
        // The same serialized path the name panel takes, so a Stop that lands
        // mid-rename queues the name here too instead of racing the pipeline.
        await applyPanelAnswer(raw, placeholder: session.eventTitle, eventID: eventID,
                               dedupKey: session.eventDedupKey)
    }

    /// What became of a name typed into the panel.
    enum PanelAnswer: Equatable {
        /// Skip, dismiss or an untouched placeholder: the meeting keeps it.
        case keptPlaceholder
        /// Applied everywhere already.
        case applied
        /// Stop had already handed the recording over. The meeting row carries
        /// the name now and the recordings take it when processing ends; the
        /// typed name is never dropped.
        case pending
    }

    /// The name panel's answer. `nil` — skip, dismiss or an untouched
    /// placeholder — leaves the meeting with its placeholder title.
    ///
    /// The answer is recorded before the first `await`, because Stop can land
    /// inside any suspension here. From that point the name is the pipeline's
    /// to apply if it has taken over, and ours otherwise; it is never written
    /// underneath a pipeline that is about to save its own copy.
    @discardableResult
    static func applyPanelAnswer(_ raw: String?, placeholder: String,
                                 eventID: String, dedupKey: String,
                                 database: AppDatabase = .shared,
                                 recordingsDirectory: URL = AppPaths.recordingsDir,
                                 retitleNote: @MainActor (String, String) -> Void = updateNoteTitle) async -> PanelAnswer {
        guard let title = AdHocMeeting.typedName(raw, placeholder: placeholder) else { return .keptPlaceholder }
        pendingTitles[dedupKey] = title
        // The meeting row is safe in every case: the pipeline only ever writes
        // its note path and its end, never its title.
        await LocalCaptureEventStore.shared.rename(id: eventID, title: title, database: database)
        guard !isBusy(dedupKey: dedupKey, recordingsDirectory: recordingsDirectory) else {
            NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
            return .pending
        }
        RecordingService.shared.renameCurrentSession(dedupKey: dedupKey, to: title)
        await propagate(title: title, dedupKey: dedupKey,
                        liveSessionID: RecordingService.shared.currentSession?.id,
                        recordingsDirectory: recordingsDirectory, retitleNote: retitleNote)
        // Only now, and only if Stop did not arrive while we were writing: the
        // pipeline's own save would otherwise be the last word.
        if !isBusy(dedupKey: dedupKey, recordingsDirectory: recordingsDirectory) {
            pendingTitles.removeValue(forKey: dedupKey)
        }
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
        return .applied
    }

    /// Stop has been pressed, or a recording of this meeting is being
    /// processed: either way the on-disk copies belong to the pipeline.
    private static func isBusy(dedupKey: String, recordingsDirectory: URL) -> Bool {
        if handingOff.contains(dedupKey) { return true }
        return RecordingStore.sessions(in: recordingsDirectory).contains {
            $0.eventDedupKey == dedupKey && RecordingCoordinator.isProcessing(sessionID: $0.id)
        }
    }

    /// Carries the new title to every saved recording of this meeting and to
    /// the note each one points at. Collaborators are injected so the
    /// propagation itself can be exercised without the app's real library.
    /// Returns the note paths that were retitled.
    @discardableResult
    static func propagate(title: String, dedupKey: String, liveSessionID: UUID? = nil,
                          recordingsDirectory: URL = AppPaths.recordingsDir,
                          retitleNote: @MainActor (String, String) -> Void = updateNoteTitle) async -> Set<String> {
        var notePaths: Set<String> = []
        for stored in RecordingStore.sessions(in: recordingsDirectory)
        where stored.eventDedupKey == dedupKey {
            // The live capture is owned by RecordingService, which has already
            // been told; re-saving our stale copy here would undo its state.
            guard stored.id != liveSessionID else { continue }
            let renamed = AdHocMeeting.renamed(session: stored, to: title)
            write(renamed, under: recordingsDirectory)
            if renamed.transcriptStatus == .completed,
               recordingsDirectory.standardizedFileURL.resolvingSymlinksInPath()
                   == AppPaths.recordingsDir.standardizedFileURL.resolvingSymlinksInPath() {
                _ = TranscriptMarkdownMaterializer.materialize(session: renamed, in: recordingsDirectory)
            }
            if let path = stored.notePath { notePaths.insert(path) }
        }
        if let live = RecordingService.shared.currentSession, live.eventDedupKey == dedupKey,
           let path = live.notePath {
            notePaths.insert(path)
        }
        for path in notePaths { retitleNote(path, title) }
        return notePaths
    }

    private static func write(_ session: RecordingSession, under root: URL) {
        var folder = root
        for part in (session.folderPath ?? session.slug).split(separator: "/")
        where part != "." && part != ".." {
            folder.appendPathComponent(String(part))
        }
        let file = folder.appendingPathComponent("session.json")
        do {
            try JSONEncoder().encode(session).write(to: file, options: [.atomic])
            // An atomic replace resets the mode, exactly as `persist()` guards against.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            Log.rec.error("ad hoc session retitle failed: \(error, privacy: .public)")
        }
    }

    /// The note keeps its filename: it is identified by `hall_e_event_id`, and
    /// moving it would strand the links already written into the daily note and
    /// the project index.
    static func updateNoteTitle(_ relativePath: String, _ title: String) {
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
