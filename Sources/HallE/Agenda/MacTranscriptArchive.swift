import CryptoKit
import Foundation
import GRDB

/// Identifies changes without keeping any transcript content in the agenda cache.
struct MacArchiveStamp: Codable, Equatable {
    let modified: Date?
    let size: Int?
    let inode: UInt64?

    init(_ url: URL) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        modified = attrs?[.modificationDate] as? Date
        size = attrs?[.size] as? Int
        inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}

struct MacTranscriptArchiveState: Codable, Equatable {
    struct Receipt: Codable, Equatable {
        enum Status: String, Codable { case synced, previousCopy, changed, removed, tooLarge, recordTooLarge, rejected }
        let title: String
        let stamp: MacArchiveStamp
        let status: Status
        let sha256: String?
        let structuredSHA256: String?
        let meetingId: String?
        let recordingId: String?
    }

    var enabled = false
    var receipts: [String: Receipt] = [:]
    // A missing or temporarily unreadable file leaves its last successful publication intact.
    // Its confirmed hashes are needed if an edited version of the same recording reappears.
    var visibleIDs: Set<String>?
    var visibleReceipts: [String: Receipt] {
        guard let visibleIDs else { return receipts }
        return receipts.filter { visibleIDs.contains($0.key) }
    }
    var eligible = 0
    var unfinished = 0
    var pending = 0
}

enum MacArchiveProjectReference {
    case assigned(String)
    case folder(String)

    func pair(in pairs: [ProjectPair], projects: [Project]) -> ProjectPair? {
        switch self {
        case .assigned(let reference):
            if let exact = pairs.first(where: { $0.localSlug == reference }) { return exact }
            let matches = projects.filter { $0.matchesReference(reference) }
            return matches.count == 1 ? pairs.first(where: { $0.localSlug == matches[0].id }) : nil
        case .folder(let folder):
            guard folder.caseInsensitiveCompare(RecordingFolderName.unclassifiedProject) != .orderedSame else { return nil }
            let matches = projects.filter { RecordingFolderName.projectFolder($0.name).caseInsensitiveCompare(folder) == .orderedSame }
            return matches.count == 1 ? pairs.first(where: { $0.localSlug == matches[0].id }) : nil
        }
    }
}

struct MacArchiveCandidate {
    let session: RecordingSession
    let project: MacArchiveProjectReference?
    let stamp: MacArchiveStamp
    var id: String { session.id.uuidString.lowercased() }
}

struct MacArchiveReview {
    let account: AccountConnection
    let ids: Set<String>
    let unfinished: Int
    var eligible: Int { ids.count }
}

struct MacArchiveStructure: Codable {
    let version: Int
    let localeUsed: String
    let segments: [TranscriptSegment]
    let words: [TranscriptWord]?
}

struct MacArchivePayload {
    let text: String
    let structure: String
    let digest: String
    let structuredDigest: String

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    init(_ transcript: Transcript) throws {
        // These portable fields are all that leave the library. Provider responses,
        // request identifiers, file names and local project rules stay on the Mac.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(MacArchiveStructure(version: 1, localeUsed: transcript.localeUsed, segments: transcript.segments, words: transcript.words))
        text = transcript.speakerLabeledText
        let bytes = Data(text.utf8)
        guard data.count <= 8 * 1024 * 1024, bytes.count <= 8 * 1024 * 1024 else { throw MacArchiveFailure.tooLarge }
        structure = String(decoding: data, as: UTF8.self)
        digest = Self.digest(bytes)
        structuredDigest = Self.digest(data)
    }
}

enum MacArchiveFailure: Error { case tooLarge, recordTooLarge, changedDuringRead }

struct MacArchiveFileIndex {
    let canonical: MacArchiveStamp
    let historical: MacArchiveStamp
    let cloudCopy: Bool
    let selected: URL?
    let stamp: MacArchiveStamp?
}

extension AccountTranscriptLibrary {
    func archiveInventory(partition: String, rescan: Bool = false) throws -> (candidates: [MacArchiveCandidate], unfinished: Int) {
        let sessions = RecordingStore.sessions(in: root)
        let owned: [RecordingSession]
        var decisions = LocalProjectDecisions()
        var live: [String: UnifiedEvent] = [:]
        if let database {
            (owned, decisions, live) = try database().dbQueue.read { db in
                let visible = try LegacyLibraryAdoption(db).visible(sessions, to: partition)
                let keys = Array(Set(visible.map(\.eventDedupKey)))
                var live: [String: UnifiedEvent] = [:]
                for start in stride(from: 0, to: keys.count, by: 200) {
                    let batch = Array(keys[start..<min(keys.count, start + 200)])
                    for row in try UnifiedEvent.filter(batch.contains(UnifiedEvent.Columns.dedupKey)).fetchAll(db) { live[row.id] = row }
                }
                return (visible, try LocalProjectDecisions.read(db), live)
            }
        } else {
            // Isolated native QA has no global database. Require explicit, unambiguous ownership.
            let groups = Dictionary(grouping: sessions, by: \.id)
            owned = sessions.filter { groups[$0.id]?.count == 1 && $0.captureOwnerPartition == partition }
        }
        var candidates: [MacArchiveCandidate] = []
        var unfinished = 0
        var nextIndex: [UUID: MacArchiveFileIndex] = [:]
        for session in owned where session.accountImport == nil {
            let folder = session.folderURL(in: root)
            let primary = session.transcriptFileURL(in: root)
            guard (try? ensureContained(folder)) != nil else { continue }
            let canonical = MacArchiveStamp(primary), historical = MacArchiveStamp(folder.appendingPathComponent("pre-deepgram/transcript.json"))
            let found: MacArchiveFileIndex
            if !rescan, let old = archiveFileIndex[session.id], old.canonical == canonical, old.historical == historical,
               old.selected.map(MacArchiveStamp.init) == old.stamp {
                found = old
            } else {
                let source = MacArchiveSource.load(for: session, in: root)
                found = MacArchiveFileIndex(canonical: canonical, historical: historical, cloudCopy: source?.transcript.source.hasPrefix("account-service") == true, selected: source?.url, stamp: source.map { MacArchiveStamp($0.url) })
            }
            nextIndex[session.id] = found
            if found.cloudCopy || (session.isTextOnly && !session.wasAudioPruned && session.eventDedupKey.hasPrefix("account:")) { continue }
            guard let stamp = found.stamp else { unfinished += 1; continue }
            let event = live[session.eventDedupKey] ?? session.eventSnapshot
            let decision = decisions.occurrences[session.eventDedupKey].map { ManualProjectAssignmentDecision.assigned($0.projectId) } ??
                event.map { decisions.decision(for: $0) } ?? .none
            let project: MacArchiveProjectReference?
            switch decision {
            case .assigned(let explicit): project = explicit.map(MacArchiveProjectReference.assigned)
            case .none:
                if let ref = event?.projectId ?? session.eventSnapshot?.projectId { project = .assigned(ref) }
                else if let path = session.folderPath, path.split(separator: "/").count == 2,
                        let folder = path.split(separator: "/").first { project = .folder(String(folder)) }
                else { project = nil }
            }
            candidates.append(.init(session: session, project: project, stamp: stamp))
        }
        archiveFileIndex = nextIndex
        return (candidates.sorted { $0.id < $1.id }, unfinished)
    }

    func archivePayload(_ candidate: MacArchiveCandidate, partition: String) throws -> MacArchivePayload {
        let url = candidate.session.folderURL(in: root).appendingPathComponent("session.json")
        try ensureContained(url)
        let current = try JSONDecoder().decode(RecordingSession.self, from: Data(contentsOf: url))
        guard current.id == candidate.session.id, current.accountImport == nil else { throw MacArchiveFailure.changedDuringRead }
        if let database {
            guard try database().dbQueue.read({ try !LegacyLibraryAdoption($0).visible([current], to: partition).isEmpty }) else {
                throw MacArchiveFailure.changedDuringRead
            }
        } else if current.captureOwnerPartition != partition { throw MacArchiveFailure.changedDuringRead }
        guard let source = MacArchiveSource.load(for: candidate.session, in: root),
              !source.transcript.source.hasPrefix("account-service"), MacArchiveStamp(source.url) == candidate.stamp else { throw MacArchiveFailure.changedDuringRead }
        return try MacArchivePayload(source.transcript)
    }
}

extension AccountAgendaModel {
    fileprivate func archiveOwner(_ expected: AccountConnection) throws -> String {
        guard expected == account, canEdit, allowsLocalLibraryAdoption, let partition,
              !(expected.credentials.email ?? cache.ownerEmail ?? "").isEmpty else { throw AccountAgendaError.session }
        return partition
    }

    func reviewMacArchive() async throws -> MacArchiveReview {
        guard let account, let transcriptLibrary else { throw AccountAgendaError.session }
        let owner = try archiveOwner(account)
        let inventory = try await transcriptLibrary.archiveInventory(partition: owner, rescan: true)
        _ = try archiveOwner(account)
        return MacArchiveReview(account: account, ids: Set(inventory.candidates.map(\.id)), unfinished: inventory.unfinished)
    }

    func pauseMacArchive(account: AccountConnection) throws {
        _ = try archiveOwner(account)
        var next = cache
        guard var state = next.macTranscriptArchive else { return }
        state.enabled = false
        next.macTranscriptArchive = state
        try update(next)
        archiveLastError = nil
    }

    func confirmMacArchive(_ review: MacArchiveReview) throws {
        _ = try archiveOwner(review.account)
        var next = cache
        var state = next.macTranscriptArchive ?? MacTranscriptArchiveState()
        state.enabled = true
        state.eligible = review.eligible
        state.visibleIDs = review.ids
        state.unfinished = review.unfinished
        state.pending = review.eligible - state.visibleReceipts.count
        next.macTranscriptArchive = state
        try update(next)
        archiveLastError = nil
        archiveRetryAt = .distantPast
    }

    private func saveArchive(_ state: MacTranscriptArchiveState, account expected: AccountConnection) throws {
        _ = try archiveOwner(expected)
        guard cache.macTranscriptArchive?.enabled == true else { throw CancellationError() }
        if cache.macTranscriptArchive != state {
            var next = cache
            next.macTranscriptArchive = state
            try update(next)
        }
    }

    func publishMacTranscripts(account: AccountConnection, api: AccountAPI) async throws -> Bool {
        guard var state = cache.macTranscriptArchive, state.enabled, let library = transcriptLibrary, allowsLocalLibraryAdoption else { return false }
        let owner = try archiveOwner(account)
        guard Date() >= archiveRetryAt else { return false }
        guard features.transcriptArchive else {
            archiveLastError = PublicUICopy.text("Your account service hasn’t enabled transcript sync yet. Your Mac will check again when you sync.",
                                                  "El servicio de tu cuenta aún no habilita la sincronización de transcripciones. El Mac volverá a comprobarlo al sincronizar.")
            return false
        }
        var published = false
        do {
            let inventory = try await library.archiveInventory(partition: owner)
            _ = try archiveOwner(account)
            let ids = Set(inventory.candidates.map(\.id))
            state.visibleIDs = ids
            state.eligible = ids.count
            state.unfinished = inventory.unfinished
            var pending: [MacArchiveCandidate] = []
            for candidate in inventory.candidates {
                if let receipt = state.receipts[candidate.id] {
                    if receipt.status == .removed { continue }
                    if let mid = receipt.meetingId, let rid = receipt.recordingId {
                        let row = cache.meetings.first(where: { $0.id == mid && !$0.deleted })?.recordings.first(where: { $0.id == rid })
                        if row == nil {
                            state.receipts[candidate.id] = .init(title: receipt.title, stamp: candidate.stamp, status: .removed, sha256: receipt.sha256,
                                                                structuredSHA256: receipt.structuredSHA256, meetingId: mid, recordingId: rid)
                            continue
                        }
                        if receipt.stamp == candidate.stamp, receipt.status == .synced, let row, row.source == "mac-archive",
                           let remote = row.sha256, remote != receipt.sha256 || row.structuredSHA256 != receipt.structuredSHA256 {
                            state.receipts[candidate.id] = .init(title: receipt.title, stamp: candidate.stamp, status: .changed, sha256: receipt.sha256,
                                                                structuredSHA256: receipt.structuredSHA256, meetingId: mid, recordingId: rid)
                            continue
                        }
                    }
                    if receipt.stamp == candidate.stamp { continue }
                }
                pending.append(candidate)
            }
            state.pending = pending.count
            try saveArchive(state, account: account)
            archiveLastError = nil
            for candidate in pending.prefix(12) {
                try Task.checkCancellation()
                _ = try archiveOwner(account)
                let receipt: MacTranscriptArchiveState.Receipt
                do {
                    let payload = try await library.archivePayload(candidate, partition: owner)
                    _ = try archiveOwner(account)
                    receipt = try await sendMacArchive(candidate, payload: payload, previous: state.receipts[candidate.id], account: account, api: api)
                    if receipt.status == .synced { published = true }
                } catch MacArchiveFailure.changedDuringRead { continue }
                catch let sizeError as MacArchiveFailure {
                    let old = state.receipts[candidate.id]
                    receipt = .init(title: candidate.session.eventTitle, stamp: candidate.stamp, status: sizeError == .recordTooLarge ? .recordTooLarge : .tooLarge, sha256: old?.sha256,
                                    structuredSHA256: old?.structuredSHA256, meetingId: old?.meetingId, recordingId: old?.recordingId)
                } catch AccountAgendaError.response(let status, let code) where [400, 409, 410, 413, 422].contains(status) {
                    let outcome: MacTranscriptArchiveState.Receipt.Status = code == "archive_removed" ? .removed : (code == "archive_conflict" ? .changed : (status == 413 ? .tooLarge : .rejected))
                    let old = state.receipts[candidate.id]
                    receipt = .init(title: candidate.session.eventTitle, stamp: candidate.stamp, status: outcome, sha256: old?.sha256,
                                    structuredSHA256: old?.structuredSHA256, meetingId: old?.meetingId, recordingId: old?.recordingId)
                }
                state.pending -= 1
                state.receipts[candidate.id] = receipt
                try saveArchive(state, account: account)
            }
        } catch AccountAgendaError.response(401, let code) { throw AccountAgendaError.response(401, code) }
        catch is CancellationError { throw CancellationError() }
        catch is MacArchiveStagingRetry {
            guard self.account == account else { throw AccountAgendaError.session }
            archiveRetryAt = Date().addingTimeInterval(60)
            archiveLastError = PublicUICopy.text("The upload changed while it was in progress. Imba-Context will check the saved parts and resume automatically.",
                                                 "La carga cambió mientras estaba en curso. Imba-Context comprobará las partes guardadas y la reanudará automáticamente.")
        }
        catch AccountAgendaError.response(507, "archive_quota") {
            guard self.account == account else { throw AccountAgendaError.session }
            archiveRetryAt = Date().addingTimeInterval(15 * 60)
            archiveLastError = PublicUICopy.text("Your Imba-Context account’s transcript storage is full. Your remaining transcripts are saved on this Mac. Free account storage, then choose Sync now.",
                                                 "El almacenamiento de transcripciones de tu cuenta Imba-Context está lleno. Las transcripciones pendientes se guardan en este Mac. Libera espacio en tu cuenta y elige Sincronizar ahora.")
        }
        catch {
            guard self.account == account else { throw AccountAgendaError.session }
            archiveLastError = PublicUICopy.text("Transcript sync paused. Imba-Context will retry when connected.", "Se pausó la sincronización de transcripciones. Imba-Context volverá a intentarlo cuando haya conexión.")
        }
        return published
    }

    private func sendMacArchive(_ item: MacArchiveCandidate, payload: MacArchivePayload, previous: MacTranscriptArchiveState.Receipt?, account: AccountConnection, api: AccountAPI) async throws -> MacTranscriptArchiveState.Receipt {
        // Previous releases could copy this recording into a specific meeting. Retain
        // that link when its transcript still exists instead of creating a second entry.
        for meeting in cache.meetings where previous?.structuredSHA256 == nil && !meeting.deleted && meeting.recordings.contains(where: { $0.source == "local-import" }) {
            let rid = Self.transcriptImportID(meetingId: meeting.id, sessionId: item.session.id, account: account)
            guard let existing = meeting.recordings.first(where: { $0.id == rid && $0.source == "local-import" }) else { continue }
            let bytes: Data
            if let text = existing.inlineTranscript { bytes = Data(text.utf8) }
            else { bytes = try await api.request("GET", "meetings/\(meeting.id)/recordings/\(rid)/transcript", token: account.credentials.token, expectedMediaType: "text/plain").1 }
            let sha = MacArchivePayload.digest(bytes)
            return .init(title: item.session.eventTitle, stamp: item.stamp, status: sha == payload.digest ? .previousCopy : .changed,
                         sha256: sha, structuredSHA256: nil, meetingId: meeting.id, recordingId: rid)
        }
        let session = item.session
        let proposed = (session.contentTitle ?? session.eventTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = proposed.isEmpty ? PublicUICopy.text("Recording", "Grabación") : String(decoding: proposed.utf16.prefix(512), as: UTF16.self)
        let end = max(session.endedAt ?? session.startedAt, session.startedAt.addingTimeInterval(1))
        var body: [String: Any] = ["consent": true, "title": title, "startAt": AccountMeeting.timestamp(session.startedAt),
                                   "endAt": AccountMeeting.timestamp(end), "transcript": payload.text, "structuredTranscript": payload.structure]
        // Only the original device can present its previously acknowledged pair. A lost
        // update response is safe to replay because the service first checks the new hashes.
        if let previous, previous.meetingId == item.id, previous.recordingId == item.id,
           let sha = previous.sha256, let structured = previous.structuredSHA256,
           sha != payload.digest || structured != payload.structuredDigest {
            body["previous"] = ["sha256": sha, "structuredSHA256": structured]
        }
        if let pair = item.project?.pair(in: cache.projectSync?.pairs ?? [], projects: directory?.projects ?? []) {
            body["project"] = ["id": pair.accountId, "name": pair.name]
        }
        let path = "transcript-archive/\(item.id)"
        let ack: MacArchiveAcknowledgment
        if features.transcriptArchiveChunks, payload.text.utf8.count + payload.structure.utf8.count > MacArchiveParts.limit {
            guard let parts = await Task.detached(priority: .utility, operation: { MacArchiveParts(payload) }).value else {
                throw MacArchiveFailure.recordTooLarge
            }
            ack = try await parts.upload(payload: payload, body: body, path: path, account: account, api: api) {
                _ = try self.archiveOwner(account)
                guard self.cache.macTranscriptArchive?.enabled == true else { throw CancellationError() }
            }
        } else {
            _ = try archiveOwner(account)
            guard cache.macTranscriptArchive?.enabled == true else { throw CancellationError() }
            ack = try await api.json(MacArchiveAcknowledgment.self, "PUT", path, token: account.credentials.token, body: body)
        }
        guard ack.meetingId == item.id, ack.recordingId == item.id, ack.sha256 == payload.digest, ack.structuredSHA256 == payload.structuredDigest else {
            throw AccountAgendaError.invalidResponse
        }
        return .init(title: session.eventTitle, stamp: item.stamp, status: .synced, sha256: ack.sha256, structuredSHA256: ack.structuredSHA256,
                     meetingId: ack.meetingId, recordingId: ack.recordingId)
    }
}
