import Foundation
import GRDB

/// Idempotent, reversible reconciliation between an ad-hoc / WhatsApp call recording
/// (`local:<uuid>`) and a scheduled calendar `UnifiedEvent`.
///
/// Never triggers cloud or third-party sync mutations on Google Calendar; all changes
/// remain strictly local (`session.json`, `local_capture_event`, local project cache,
/// and recording folder organization).
@MainActor
enum SessionEventLinkingService {
    /// Re-links a recording session onto `target` while preserving origin metadata
    /// (`callIdentityKey`, `mergedFromLocalEventID`, original title/time) so the action
    /// can always be inspected or reversed via `unlink`.
    ///
    /// Returns `false` if the session is missing or if `target.dedupKey` already has
    /// a different recording attached.
    @discardableResult
    static func link(
        sessionID: UUID,
        to target: UnifiedEvent,
        assignedProject: String? = nil,
        in recordingsRoot: URL = AppPaths.recordingsDir,
        database: AppDatabase = .shared,
        aliasStore: AliasStore = .shared,
        postNotification: Bool = true
    ) async -> Bool {
        let sessions = RecordingStore.sessions(in: recordingsRoot)
        guard var session = sessions.first(where: { $0.id == sessionID }) else { return false }

        // Conflict guard: never overwrite or collide with a different recording already linked to target.
        let conflicting = sessions.contains { $0.id != sessionID && $0.eventDedupKey == target.dedupKey }
        guard !conflicting else { return false }

        // Idempotent path: already linked to this target.
        let alreadyLinked = session.eventDedupKey == target.dedupKey

        if !alreadyLinked {
            let localID = session.localCaptureEventID
                ?? (session.eventDedupKey.hasPrefix("local:")
                    ? String(session.eventDedupKey.dropFirst("local:".count))
                    : nil)
            if session.mergedFromLocalEventID == nil {
                session.mergedFromLocalEventID = localID
            }
            if session.originalUnlinkedTitle == nil {
                session.originalUnlinkedTitle = session.eventTitle
            }
            if session.originalUnlinkedStartAt == nil {
                session.originalUnlinkedStartAt = session.eventStartAt
            }
            session.eventDedupKey = target.dedupKey
            session.eventTitle = target.title
            session.eventStartAt = target.startTs
        }

        var snapshot = target
        let trimmedProject = assignedProject?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedProjectName: String? = trimmedProject.flatMap { raw -> String? in
            guard !raw.isEmpty, raw.lowercased() != "unclassified" else { return nil }
            return aliasStore.project(resolving: raw)?.name ?? raw
        }
        if (snapshot.projectId ?? "").isEmpty, let resolvedProjectName {
            snapshot.projectId = aliasStore.project(resolving: resolvedProjectName)?.id ?? resolvedProjectName
        }
        session.eventSnapshot = snapshot
        session.pendingScheduledMeetingLink = nil
        session.save(in: recordingsRoot)

        // Hide the absorbed local capture row so the agenda shows one clean scheduled meeting row.
        if let localID = session.mergedFromLocalEventID ?? session.localCaptureEventID, !localID.isEmpty {
            await LocalCaptureEventStore.shared.setMergedInto(id: localID, targetDedupKey: target.dedupKey, database: database)
        }

        // Persist project assignment on the scheduled event if still unassigned and known to AliasStore.
        if let resolvedProjectName,
           let canonical = aliasStore.project(resolving: resolvedProjectName) {
            let existingAssignment = try? await database.dbQueue.read { db in
                try EventProjectAssignment.fetchOne(db, key: target.dedupKey)
            }
            if existingAssignment == nil {
                let store = ProjectAssignmentStore(database: database, aliasStore: aliasStore, didAssign: {})
                try? await store.assign(projectID: canonical.id, to: target, rememberFuture: false)
            }
            session = RecordingLibrary.refile(
                session: session,
                project: canonical.name,
                topic: session.contentTitle,
                event: snapshot,
                recordingsRoot: recordingsRoot
            )
            if recordingsRoot == AppPaths.recordingsDir {
                RecordingLibrary.updateNoteRecordingPath(session)
            }
        }

        if postNotification {
            NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
        }
        return true
    }

    /// Reverses a previous `link` so the recording returns to its independent `local:<id>` event.
    @discardableResult
    static func unlink(
        sessionID: UUID,
        in recordingsRoot: URL = AppPaths.recordingsDir,
        database: AppDatabase = .shared,
        postNotification: Bool = true
    ) async -> Bool {
        let sessions = RecordingStore.sessions(in: recordingsRoot)
        guard var session = sessions.first(where: { $0.id == sessionID }) else { return false }
        let localID = session.mergedFromLocalEventID ?? session.localCaptureEventID
        guard let localID, !localID.isEmpty else { return false }

        await LocalCaptureEventStore.shared.setMergedInto(id: localID, targetDedupKey: nil, database: database)

        let localRow = try? await database.dbQueue.read { db in
            try LocalCaptureEvent.fetchOne(db, key: localID)
        }
        let restoredTitle = session.originalUnlinkedTitle ?? localRow?.title ?? "WhatsApp call"
        let restoredStartAt = session.originalUnlinkedStartAt ?? localRow?.startTs ?? session.startedAt

        session.eventDedupKey = "local:\(localID)"
        session.localCaptureEventID = localID
        session.eventTitle = restoredTitle
        session.eventStartAt = restoredStartAt
        session.eventSnapshot = localRow?.unifiedEvent ?? UnifiedEvent(
            dedupKey: "local:\(localID)",
            title: restoredTitle,
            startTs: restoredStartAt,
            endTs: restoredStartAt.addingTimeInterval(60 * 60),
            isAllDay: false,
            status: "confirmed",
            effectiveResponse: nil,
            meetingURL: nil,
            location: nil,
            descriptionText: nil,
            htmlLink: nil,
            organizerEmail: nil,
            attendeesJSON: nil,
            iCalUID: nil,
            winnerAccountEmail: "",
            projectId: nil,
            projectConfidence: nil,
            sourcesJSON: "[]"
        )
        session.mergedFromLocalEventID = nil
        session.originalUnlinkedTitle = nil
        session.originalUnlinkedStartAt = nil
        session.pendingScheduledMeetingLink = nil
        session.save(in: recordingsRoot)

        if postNotification {
            NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
        }
        return true
    }

    /// Persists or clears a 1-click confirmation suggestion on the recording session.
    static func savePendingLink(
        sessionID: UUID,
        pending: PendingScheduledMeetingLink?,
        in recordingsRoot: URL = AppPaths.recordingsDir,
        postNotification: Bool = true
    ) {
        let sessions = RecordingStore.sessions(in: recordingsRoot)
        guard var session = sessions.first(where: { $0.id == sessionID }) else { return }
        guard session.pendingScheduledMeetingLink != pending else { return }
        session.pendingScheduledMeetingLink = pending
        session.save(in: recordingsRoot)
        if postNotification {
            NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
        }
    }
}
