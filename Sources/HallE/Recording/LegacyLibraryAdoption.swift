import Foundation
import GRDB

/// The account assignment lives outside the library. A legacy session, transcript, audio file
/// or project attachment is never rewritten, and a late save by a recorder cannot erase its owner.
struct LegacyLibraryAdoption {
    struct Selection {
        let partition: String
        var recordings: Set<UUID> = []
        var meetings: Set<String> = []
        var isEmpty: Bool { recordings.isEmpty && meetings.isEmpty }
    }

    private let claims: [String: String]
    private let transcriptionRequests: Set<String>
    private let meetings: [LocalCaptureEvent]
    private let meetingOwners: [String: String]

    init(_ db: Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT sessionID, ownerPartition, resumeTranscription FROM local_recording_owner")
        claims = Dictionary(uniqueKeysWithValues: rows.map { ($0["sessionID"], $0["ownerPartition"]) })
        transcriptionRequests = Set(rows.compactMap { ($0["resumeTranscription"] as Bool) ? ($0["sessionID"] as String) : nil })
        meetings = try LocalCaptureEvent.fetchAll(db)
        meetingOwners = Dictionary(uniqueKeysWithValues: meetings.compactMap { event in
            event.ownerPartition.map { (event.id, $0) }
        })
    }

    private func localMeeting(_ session: RecordingSession) -> String? {
        if let id = session.localCaptureEventID { return id }
        guard session.eventDedupKey.hasPrefix("local:") else { return nil }
        return String(session.eventDedupKey.dropFirst("local:".count))
    }

    private func owners(_ session: RecordingSession) -> Set<String> {
        var bound = Set([session.captureOwnerPartition, session.accountImport?.accountPartition, claims[session.id.uuidString]].compactMap { $0 })
        // Old app versions could resave a manifest without its newer accountImport property.
        // The account-qualified event key survives that round trip.
        let key = session.eventDedupKey.split(separator: ":", maxSplits: 2)
        if key.count == 3, key[0] == "account", UUID(uuidString: String(key[2])) != nil { bound.insert(String(key[1])) }
        return bound
    }

    func permitsHistoricalCopy(_ session: RecordingSession, to partition: String) -> Bool {
        let linked = localMeeting(session).flatMap { meetingOwners[$0] }
        return owners(session).subtracting([partition]).isEmpty && (linked == nil || linked == partition)
    }

    func visible(_ sessions: [RecordingSession], to partition: String, forTranscription: Bool = false) -> [RecordingSession] {
        let counts = Dictionary(grouping: sessions, by: \.id)
        return sessions.filter {
            let linkedOwner = localMeeting($0).flatMap { meetingOwners[$0] }
            return counts[$0.id]?.count == 1 && owners($0) == [partition] && (linkedOwner == nil || linkedOwner == partition) &&
                (!forTranscription || $0.captureOwnerPartition == partition || transcriptionRequests.contains($0.id.uuidString))
        }
    }

    static func allowTranscription(_ session: RecordingSession, database: AppDatabase, partition: String) throws {
        try database.dbQueue.write { db in
            guard try !Self(db).visible([session], to: partition).isEmpty else { throw AccountAgendaError.session }
            try db.execute(sql: """
                INSERT INTO local_recording_owner (sessionID, ownerPartition, resumeTranscription) VALUES (?, ?, 1)
                ON CONFLICT(sessionID) DO UPDATE SET resumeTranscription = 1 WHERE ownerPartition = excluded.ownerPartition
                """, arguments: [session.id.uuidString, partition])
        }
    }

    func eligible(_ sessions: [RecordingSession], for partition: String) -> Selection {
        var result = Selection(partition: partition)
        var protectedMeetings = Set<String>()
        let groups = Dictionary(grouping: sessions, by: \.id)
        for session in sessions {
            let bound = owners(session)
            if let id = localMeeting(session), groups[session.id]?.count != 1 || !bound.subtracting([partition]).isEmpty ||
                (meetingOwners[id] != nil && meetingOwners[id] != partition) {
                protectedMeetings.insert(id)
            }
        }
        for session in sessions where groups[session.id]?.count == 1 && owners(session).isEmpty {
            if let id = localMeeting(session), protectedMeetings.contains(id) { continue }
            result.recordings.insert(session.id)
        }
        for meeting in meetings where meeting.ownerPartition == nil && !protectedMeetings.contains(meeting.id) {
            result.meetings.insert(meeting.id)
        }
        return result
    }

    static func preview(root: URL, database: AppDatabase, partition: String) throws -> Selection {
        let sessions = RecordingStore.sessions(in: root)
        return try database.dbQueue.read { try Self($0).eligible(sessions, for: partition) }
    }

    static func adopt(_ selection: Selection, root: URL, database: AppDatabase, partition: String) throws {
        guard partition == selection.partition, !partition.isEmpty else { throw AccountAgendaError.session }
        let sessions = RecordingStore.sessions(in: root)
        try database.dbQueue.write { db in
            let current = try Self(db)
            let eligible = current.eligible(sessions, for: partition)
            let owned = Set(current.visible(sessions, to: partition).map(\.id))
            let ownedMeetings = Set(current.meetingOwners.filter { $0.value == partition }.map(\.key))
            guard selection.recordings.isSubset(of: eligible.recordings.union(owned)),
                  selection.meetings.isSubset(of: eligible.meetings.union(ownedMeetings)) else {
                throw LegacyLibraryError.changed
            }
            for id in selection.recordings.intersection(eligible.recordings) {
                try db.execute(sql: "INSERT INTO local_recording_owner (sessionID, ownerPartition) VALUES (?, ?)",
                               arguments: [id.uuidString, partition])
            }
            for id in selection.meetings.intersection(eligible.meetings) {
                try db.execute(sql: "UPDATE local_capture_event SET ownerPartition = ? WHERE id = ? AND ownerPartition IS NULL",
                               arguments: [partition, id])
            }
        }
    }
}

enum LegacyLibraryError: LocalizedError {
    case changed, storage
    var errorDescription: String? {
        switch self {
        case .changed: PublicUICopy.text("The Mac library changed. Review its current contents and try again.",
                                         "La biblioteca del Mac ha cambiado. Revisa su contenido y vuelve a intentarlo.")
        case .storage: PublicUICopy.text("Imba-Context could not save account access on this Mac. Reopen the app when its database is available.",
                                         "Imba-Context no pudo guardar el acceso en este Mac. Vuelve a abrir la aplicación cuando su base de datos esté disponible.")
        }
    }
}
