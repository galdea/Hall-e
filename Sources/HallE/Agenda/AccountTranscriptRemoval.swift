import Foundation
import SwiftUI

struct AccountRecordingTombstone: Codable, Equatable {
    let id: String
    let deletedAt: Double
}

struct AccountRecordingRemovalRequest: Codable, Equatable {
    let key: TranscriptDeliveryKey
    let notBefore: Date
    var localSessionID: UUID? = nil
}

struct AccountTranscriptRemoval: Equatable, Identifiable {
    let id: UUID
    let partition: String
    let meetingID: String
    let recordingID: String
    let title: String

    func confirmed(in meetings: [AccountMeeting]) -> Bool {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return false }
        return meeting.deleted || meeting.deletedRecordings?.contains { $0.id == recordingID } == true
    }
}

extension AccountTranscriptLibrary {
    func pendingRemovals(in meetings: [AccountMeeting], partition: String) -> [AccountTranscriptRemoval] {
        let affected = meetings.filter { $0.deleted || $0.deletedRecordings?.isEmpty == false }
        guard !affected.isEmpty else { return [] }
        return RecordingStore.sessions(in: root).compactMap { session in
            guard let source = session.accountImport, source.accountPartition == partition, source.deletedOnAccountAt == nil else { return nil }
            let item = AccountTranscriptRemoval(id: session.id, partition: partition, meetingID: source.meetingID,
                                                recordingID: source.recordingID, title: session.eventTitle)
            return item.confirmed(in: affected) ? item : nil
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func confirmedSession(_ item: AccountTranscriptRemoval) throws -> RecordingSession {
        guard let session = try sessionForQueuedRemoval(item) else { throw AccountAgendaError.invalidResponse }
        return session
    }

    /// Re-read before either decision. A stale sheet, duplicate UUID or relocated folder cannot target a different copy.
    func sessionForQueuedRemoval(_ item: AccountTranscriptRemoval) throws -> RecordingSession? {
        let matches = RecordingStore.sessions(in: root).filter { $0.id == item.id }
        if matches.isEmpty { return nil } // A crash may have followed removal of the folder.
        guard matches.count == 1, let session = matches.first, let source = session.accountImport,
              source.accountPartition == item.partition, source.meetingID == item.meetingID,
              source.recordingID == item.recordingID else { throw AccountAgendaError.invalidResponse }
        if source.deletedOnAccountAt != nil { return nil } // A later Keep decision takes precedence on this Mac.
        let file = session.folderURL(in: root).appendingPathComponent("session.json").standardizedFileURL
        let resolved = file.resolvingSymlinksInPath()
        guard file.path == resolved.path, resolved.path.hasPrefix(root.path + "/") else { throw AccountAgendaError.invalidResponse }
        return session
    }
}

@MainActor extension AccountAgendaModel {
    func linkedRecording(for session: RecordingSession) -> AccountRecording? {
        guard features.recordingDelete, let account, !account.expired, canEdit,
              let source = session.accountImport, source.accountPartition == partition, source.deletedOnAccountAt == nil,
              let meeting = cache.meetings.first(where: { $0.id == source.meetingID && !$0.deleted }) else { return nil }
        return meeting.recordings.first { $0.id == source.recordingID && !$0.isMacTranscriptCopy }
    }

    func stageRecordingDelete(meetingId: String, recordingId: String, from expected: AccountConnection,
                              localSession: RecordingSession? = nil, now: Date = .now) throws {
        guard account == expected, !expected.expired, canEdit, features.recordingDelete else { throw AccountAgendaError.session }
        let key = TranscriptDeliveryKey(meetingId: meetingId, recordingId: recordingId)
        guard key.valid, let meeting = cache.meetings.first(where: { $0.id == meetingId && !$0.deleted }),
              let recording = meeting.recordings.first(where: { $0.id == recordingId }), !recording.isMacTranscriptCopy,
              !cache.pending.contains(where: { $0.meeting.id == meetingId }) else { throw AccountAgendaError.invalidMeeting }
        if let localSession {
            guard localSession.accountImport?.meetingID == key.meetingId, linkedRecording(for: localSession)?.id == key.recordingId
            else { throw AccountAgendaError.invalidMeeting }
        }
        if cache.recordingDeletes?.contains(where: { $0.key == key }) == true { return }
        var next = cache
        next.recordingDeletes = (next.recordingDeletes ?? []) + [.init(key: key, notBefore: now.addingTimeInterval(10), localSessionID: localSession?.id)]
        try update(next)
    }

    func undoRecordingDelete(_ item: AccountRecordingRemovalRequest, from expected: AccountConnection, now: Date = .now) throws {
        guard account == expected, !expected.expired, item.notBefore > now else { throw AccountAgendaError.pending }
        var next = cache
        next.recordingDeletes?.removeAll { $0 == item }
        try update(next)
    }

    func flushRecordingDeletes(from expected: AccountConnection, now: Date = .now, database: AppDatabase? = nil,
                              send: (TranscriptDeliveryKey) async throws -> Void) async throws {
        guard features.recordingDelete else { return }
        for item in cache.recordingDeletes ?? [] where item.notBefore <= now {
            guard account == expected, !expected.expired else { throw AccountAgendaError.session }
            guard item.key.valid else { throw AccountAgendaError.invalidResponse }
            do { try await send(item.key) }
            catch AccountAgendaError.response(404, _) { }
            catch AccountAgendaError.response(410, let code) where ["recording_deleted", "meeting_deleted"].contains(code) { }
            guard account == expected else { throw AccountAgendaError.session }
            if let id = item.localSessionID, let partition {
                guard let transcriptLibrary else { throw AccountAgendaError.invalidResponse }
                let local = AccountTranscriptRemoval(id: id, partition: partition, meetingID: item.key.meetingId,
                                                    recordingID: item.key.recordingId, title: "")
                if let session = try await transcriptLibrary.sessionForQueuedRemoval(local) {
                    guard account == expected else { throw AccountAgendaError.session }
                    try await RecordingDeletionService.delete(session, database: database ?? .shared, recordingsDirectory: transcriptLibrary.root)
                }
            }
            guard account == expected else { throw AccountAgendaError.session }
            var next = cache
            next.recordingDeletes?.removeAll { $0 == item }
            next.version = nil
            try update(next)
        }
    }

    var visibleTranscriptRemovals: [AccountTranscriptRemoval] {
        guard let partition, canEdit, account?.expired == false else { return [] }
        return transcriptRemovals.filter { $0.partition == partition && $0.confirmed(in: cache.meetings) }
    }

    func refreshTranscriptRemovals(_ connection: AccountConnection) async {
        guard let transcriptLibrary, let partition, account == connection else { return }
        let found = await transcriptLibrary.pendingRemovals(in: cache.meetings, partition: partition)
        guard account == connection else { return }
        transcriptRemovals = found
    }

    func resolveTranscriptRemoval(_ item: AccountTranscriptRemoval, keep: Bool, database: AppDatabase? = nil) async throws {
        guard let account, let transcriptLibrary, visibleTranscriptRemovals.contains(item) else { throw AccountAgendaError.session }
        var session = try await transcriptLibrary.confirmedSession(item)
        guard self.account == account, visibleTranscriptRemovals.contains(item) else { throw AccountAgendaError.session }
        if keep {
            session.accountImport?.deletedOnAccountAt = .now
            try session.persist(in: transcriptLibrary.root)
        } else {
            try await RecordingDeletionService.delete(session, database: database ?? .shared, recordingsDirectory: transcriptLibrary.root)
        }
        if self.account == account { transcriptRemovals.removeAll { $0.id == item.id && $0.partition == item.partition } }
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
    }
}

struct AccountRecordingDeletionStatus: View {
    let model: AccountAgendaModel
    let request: AccountRecordingRemovalRequest
    let account: AccountConnection
    let onError: (String) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { clock in
            if clock.date < request.notBefore {
                Button(PublicUICopy.text("Undo deletion", "Deshacer eliminación")) {
                    do { try model.undoRecordingDelete(request, from: account) }
                    catch { onError(error.localizedDescription) }
                }
            } else { Text(PublicUICopy.text("Deleting…", "Eliminando…")).font(.caption) }
        }
        .task(id: request.notBefore) {
            try? await Task.sleep(for: .seconds(max(0, request.notBefore.timeIntervalSinceNow)))
            guard !Task.isCancelled, model.account == account else { return }
            await model.run { try await model.synchronize() }
        }
    }
}

/// A passive workspace notice. Merely receiving a tombstone leaves the owner's library untouched.
struct AccountTranscriptRemovalNotice: View {
    let model: AccountAgendaModel
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        if let item = model.visibleTranscriptRemovals.first {
            VStack(alignment: .leading, spacing: 6) {
                Text(PublicUICopy.text("“\(item.title)” was deleted from your Imba-Context account. Keep the transcript on this Mac?",
                                       "«\(item.title)» se eliminó de tu cuenta de Imba-Context. ¿Conservar la transcripción en esta Mac?"))
                Text(PublicUICopy.text("Deleting the Mac copy removes its recording folder, including any saved audio and screen clips.",
                                       "Al eliminar la copia de esta Mac, se borra su carpeta de grabación con el audio y los videos de pantalla guardados."))
                    .font(.caption)
                HStack {
                    Button(PublicUICopy.text("Keep on this Mac", "Conservar en esta Mac")) { resolve(item, keep: true) }
                    Button(PublicUICopy.text("Delete Mac copy", "Eliminar copia de esta Mac"), role: .destructive) { resolve(item, keep: false) }
                }.disabled(saving)
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Grafito.card, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Grafito.divider))
            .foregroundStyle(Grafito.text)
            .onChange(of: item.id) { _, _ in error = nil }
        }
    }

    private func resolve(_ item: AccountTranscriptRemoval, keep: Bool) {
        guard !saving else { return }
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do { try await model.resolveTranscriptRemoval(item, keep: keep) }
            catch { self.error = error.localizedDescription }
        }
    }
}
