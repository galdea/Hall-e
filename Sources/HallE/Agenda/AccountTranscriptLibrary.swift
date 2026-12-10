import Darwin
import Foundation
import GRDB

struct TranscriptDeliveryKey: Codable, Hashable {
    let meetingId: String
    let recordingId: String
    var valid: Bool { UUID(uuidString: meetingId) != nil && UUID(uuidString: recordingId) != nil }
    var route: String { "meetings/\(meetingId)/recordings/\(recordingId)" }
}

/// A completed directory makes the session and its transcript visible to library readers together.
actor AccountTranscriptLibrary {
    nonisolated let root: URL
    let database: (() -> AppDatabase)?
    /// Optional local directory where ready-to-open `YYYY-MM-DD Title.md` files
    /// are materialized automatically as transcripts arrive from the cloud.
    nonisolated let transcriptsRoot: URL?
    /// Optional resolver for a connected Obsidian / Notes folder mirror.
    nonisolated let vaultTranscriptsRoot: (@MainActor @Sendable () -> URL?)?
    var archiveFileIndex: [UUID: MacArchiveFileIndex] = [:]

    init(
        root: URL,
        database: (() -> AppDatabase)? = nil,
        transcriptsRoot: URL? = nil,
        vaultTranscriptsRoot: (@MainActor @Sendable () -> URL?)? = nil
    ) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.database = database
        self.transcriptsRoot = transcriptsRoot?.standardizedFileURL.resolvingSymlinksInPath()
        self.vaultTranscriptsRoot = vaultTranscriptsRoot
    }

    /// Finds the local library session linked to a cloud `(meetingId, recordingId)`
    /// pair in `partition`, used for post-delivery audio pruning and `.md` updates.
    func session(forDeliveryKey key: TranscriptDeliveryKey, partition: String) -> RecordingSession? {
        RecordingStore.sessions(in: root).first { session in
            guard let source = session.accountImport else { return false }
            return source.accountPartition == partition
                && source.meetingID == key.meetingId
                && source.recordingID == key.recordingId
        }
    }

    /// Changes in the shared project update the workspace association, never the recording's folder.
    func reconcileProjects(meetings: [AccountMeeting], partition: String, localSlugs: [String: String]) throws -> Bool {
        guard let database, !meetings.isEmpty else { return false }
        let byID = Dictionary(meetings.filter { !$0.deleted }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var revised = false
        for var session in RecordingStore.sessions(in: root) {
            guard session.isTextOnly, let source = session.accountImport, source.accountPartition == partition,
                  source.deletedOnAccountAt == nil, let meeting = byID[source.meetingID],
                  meeting.recordings.contains(where: { $0.id == source.recordingID }), session.eventSnapshot != nil else { continue }
            let slug = meeting.project.flatMap { localSlugs[$0.id] }
            // A temporarily unresolved project must not clear the user's existing assignment.
            if meeting.project != nil && slug == nil { continue }
            let previous = session.eventSnapshot?.projectId
            let key = session.eventDedupKey
            let dbChanged: Bool = try database().dbQueue.write { db in
                let existing = try EventProjectAssignment.fetchOne(db, key: key)
                if let slug {
                    guard existing?.projectId != slug else { return false }
                    try EventProjectAssignment(dedupKey: key, projectId: slug, updatedAt: .now).save(db)
                } else {
                    guard let previous, existing?.projectId == previous else { return false }
                    _ = try EventProjectAssignment.deleteOne(db, key: key)
                }
                return true
            }
            if previous != slug {
                session.eventSnapshot?.projectId = slug
                try session.persist(in: root)
            }
            revised = revised || dbChanged || previous != slug
        }
        return revised
    }

    func keptKeys(partition: String) -> Set<TranscriptDeliveryKey> {
        Set(RecordingStore.sessions(in: root).compactMap {
            guard let source = $0.accountImport, source.accountPartition == partition, source.deletedOnAccountAt != nil else { return nil }
            return TranscriptDeliveryKey(meetingId: source.meetingID, recordingId: source.recordingID)
        })
    }

    func importedKeys(partition: String) -> Set<TranscriptDeliveryKey> {
        Set(RecordingStore.sessions(in: root).compactMap {
            guard let source = $0.accountImport, source.accountPartition == partition else { return nil }
            return TranscriptDeliveryKey(meetingId: source.meetingID, recordingId: source.recordingID)
        })
    }

    @discardableResult
    func receive(_ text: String, meeting: AccountMeeting, recording: AccountRecording, partition: String,
                 projectName: String?, projectSlug: String?, occurrence: UnifiedEvent?) throws -> Bool {
        guard text.utf8.count <= 8 * 1024 * 1024, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              recording.transcriptBytes.map({ $0 == text.utf8.count }) ?? true,
              let start = AccountMeeting.date(meeting.startAt), let end = AccountMeeting.date(meeting.endAt), end > start
        else { throw AccountAgendaError.invalidResponse }
        let source = AccountImportSource(accountPartition: partition, meetingID: meeting.id, recordingID: recording.id,
                                         provider: recording.provider, audioSHA256: recording.audioSha256, importedAt: .now)
        let sessions = RecordingStore.sessions(in: root)
        let owned: [RecordingSession]
        if let database {
            owned = try database().dbQueue.read { try LegacyLibraryAdoption($0).visible(sessions, to: partition) }
        } else {
            owned = sessions.filter {
                Set([$0.captureOwnerPartition, $0.accountImport?.accountPartition].compactMap { $0 }) == [partition]
            }
        }
        if var existing = owned.first(where: { session in
            guard let old = session.accountImport else { return false }
            return old.accountPartition == partition && old.meetingID == meeting.id && old.recordingID == recording.id
        }) {
            guard existing.accountImport?.deletedOnAccountAt == nil else { return false }
            // A Mac recording uploaded to Coordinator already has its folder and
            // local audio, and may still be awaiting its cloud transcript. Write
            // the transcript durably into that existing session instead of
            // failing verification or creating a duplicate text-only copy.
            if existing.transcriptStatus != .completed || TranscriptStore.load(existing, in: root) == nil {
                let transcript = Transcript(
                    sessionID: existing.id,
                    localeUsed: existing.localeUsed ?? "und",
                    segments: Self.segments(text, provider: recording.provider),
                    status: .completed,
                    source: ["account-service", recording.provider].compactMap { $0 }.joined(separator: "/")
                )
                try TranscriptStaging.promote(transcript, for: existing, in: root)
                existing.transcriptStatus = .completed
                existing.transcriptionJob?.status = .completed
                existing.transcriptionJob?.completedAt = .now
                existing.transcriptionJob?.lastError = nil
                existing.transcriptionJob?.cloud?.state = .completed
                existing.transcriptionJob?.cloud?.phase = .completed
                if let provider = recording.provider {
                    existing.accountImport?.provider = provider
                }
                try existing.persist(in: root)
            }
            try verify(existing)
            return true
        }
        let fileMatches = owned.filter { $0.accountImport == nil && recording.audioSha256 != nil &&
                                         $0.importedAudio?.sha256 == recording.audioSha256 }
        if fileMatches.count == 1, var existing = fileMatches.first {
            try verify(existing)
            existing.accountImport = source
            try existing.persist(in: root)
            try verify(existing)
            return true
        }
        var event = occurrence ?? UnifiedEvent(dedupKey: "account:\(partition):\(meeting.id)", title: meeting.title,
            startTs: start, endTs: end, isAllDay: false, status: "confirmed", effectiveResponse: nil, meetingURL: nil,
            location: nil, descriptionText: nil, htmlLink: nil, organizerEmail: nil, attendeesJSON: nil,
            iCalUID: nil, winnerAccountEmail: "", projectId: nil, projectConfidence: nil, sourcesJSON: "[]")
        event.projectId = projectSlug
        var session = RecordingSession(event: event, notePath: nil, sourceKind: occurrence == nil ? .manual : .calendarMeeting, startedAt: start)
        session.folderPath = RecordingFolderName.projectFolder(projectName) + "/" + session.slug
        session.endedAt = end
        session.state = .completed
        session.transcriptStatus = .completed
        session.transcriptionJob = nil
        session.audioAvailable = false
        session.accountImport = source
        let fm = FileManager.default
        let destination = session.folderURL(in: root)
        try ensureContained(destination)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let staging = root.appendingPathComponent(".receiving-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let folder = session.folderURL(in: staging)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let transcript = Transcript(sessionID: session.id, localeUsed: "und", segments: Self.segments(text, provider: recording.provider),
                                    status: .completed, source: ["account-service", recording.provider].compactMap { $0 }.joined(separator: "/"))
        let file = session.transcriptFileURL(in: staging)
        try Transcript.encoded(transcript, screenRecordingNotice: nil).write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try session.persist(in: staging)
        try fm.moveItem(at: folder, to: destination)
        try verify(session)
        return true
    }

    func ensureContained(_ folder: URL) throws {
        let actual = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard actual.pathComponents.count > root.pathComponents.count,
              Array(actual.pathComponents.prefix(root.pathComponents.count)) == root.pathComponents,
              actual.path == folder.standardizedFileURL.path else { throw AccountAgendaError.invalidResponse }
    }

    private func verify(_ session: RecordingSession) throws {
        let folder = session.folderURL(in: root)
        let metadata = folder.appendingPathComponent("session.json")
        let file = session.transcriptFileURL(in: root)
        try ensureContained(folder)
        try ensureContained(file)
        try ensureContained(metadata)
        let saved = try JSONDecoder().decode(RecordingSession.self, from: Data(contentsOf: metadata))
        guard saved.id == session.id, let text = TranscriptStore.load(session, in: root), text.sessionID == saved.id,
              text.status == .completed, !text.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AccountAgendaError.invalidResponse }
        for url in [file, metadata, folder, folder.deletingLastPathComponent(), root] {
            let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { _ = Darwin.close(descriptor) }
            var result: Int32
            repeat { result = Darwin.fsync(descriptor) } while result != 0 && errno == EINTR
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
    }

    static func segments(_ text: String, provider: String?) -> [TranscriptSegment] {
        text.components(separatedBy: .newlines).filter { !$0.isEmpty }.map { line in
            let fallback = TranscriptSegment(start: 0, duration: 0, text: line, track: "mic")
            guard line.first == "[", let closing = line.firstIndex(of: "]") else { return fallback }
            let parts = line[line.index(after: line.startIndex)..<closing].components(separatedBy: " · ")
            let times = parts[0].components(separatedBy: "–")
            guard times.count == 2, let start = seconds(times[0]), let end = seconds(times[1]), end >= start else { return fallback }
            let body = String(line[line.index(after: closing)...]).trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { return fallback }
            var speaker: Int?
            if parts.count == 2, parts[1].first == "S", let number = Int(parts[1].dropFirst()), (0..<Int.max).contains(number) {
                if provider == "deepgram" || provider == "elevenlabs" { speaker = number }
                if provider == "speechmatics", number > 0 { speaker = number - 1 }
            }
            return TranscriptSegment(start: start, duration: end - start, text: parts.count == 1 || speaker != nil ? body : line,
                                     track: "mic", speaker: speaker)
        }
    }

    private static func seconds(_ timestamp: String) -> Double? {
        let parts = timestamp.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let h = Int(parts[0]), (0...9_999).contains(h), let m = Int(parts[1]), (0..<60).contains(m),
              let s = Double(parts[2]), s.isFinite, (0..<60).contains(s) else { return nil }
        return Double(h * 3600 + m * 60) + s
    }
}

@MainActor extension AccountAgendaModel {
    func receiveAccountTranscripts(_ connection: AccountConnection, api: AccountAPI, reviewed: TranscriptDeliveryKey? = nil) async throws -> Bool {
        guard let transcriptLibrary, let partition, account == connection else { return true }
        var complete = true
        var libraryChanged = false
        defer { if libraryChanged { NotificationCenter.default.post(name: .halleRecordingChanged, object: nil) } }
        func eligible(_ recording: AccountRecording, in meeting: AccountMeeting) -> Bool {
            let isPhoneTextImport = recording.source == "local-import" && recording.audioSha256 == nil
            guard !meeting.deleted, (!recording.isMacTranscriptCopy || isPhoneTextImport), recording.hasTranscript,
                  recording.deliveredAt == nil, (recording.audioSha256 != nil || isPhoneTextImport) else { return false }
            let key = TranscriptDeliveryKey(meetingId: meeting.id, recordingId: recording.id)
            if cache.recordingDeletes?.contains(where: { $0.key == key }) == true { return false }
            if let reviewed {
                return recording.status == "review" && reviewed.meetingId == meeting.id && reviewed.recordingId == recording.id
            }
            return recording.status == "completed"
        }
        let hasCandidates = cache.meetings.contains { meeting in meeting.recordings.contains { eligible($0, in: meeting) } }
        let localProjects = directory?.projects ?? []
        var localSlugs: [String: String] = [:]
        for pair in projectSyncState.pairs where localProjects.contains(where: { $0.id == pair.localSlug }) {
            localSlugs[pair.accountId] = pair.localSlug
        }
        if !hasCandidates && (cache.pendingDeliveries ?? []).isEmpty {
            let reconciled = try await transcriptLibrary.reconcileProjects(meetings: cache.meetings, partition: partition, localSlugs: localSlugs)
            libraryChanged = reconciled
            if reconciled { await rematerializeAccountSessions(partition: partition) }
            return true
        }
        let kept = await transcriptLibrary.keptKeys(partition: partition)
        let alreadyImported = await transcriptLibrary.importedKeys(partition: partition)
        guard account == connection else { return false }
        if (cache.pendingDeliveries ?? []).contains(where: kept.contains) {
            var next = cache
            next.pendingDeliveries?.removeAll(where: kept.contains)
            try update(next)
        }
        let occurrences = localEvents()
        for meeting in cache.meetings where !meeting.deleted {
            for recording in meeting.recordings where eligible(recording, in: meeting) {
                let isPhoneTextImport = recording.source == "local-import" && recording.audioSha256 == nil
                // The digest and deliveredAt shipped together for audio recordings; phone local-import
                // transcripts carry text only (no server audioSha256) and should still materialize cleanly.
                if let digest = recording.audioSha256 {
                    guard digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { continue }
                } else if !isPhoneTextImport {
                    continue
                }
                let key = TranscriptDeliveryKey(meetingId: meeting.id, recordingId: recording.id)
                guard key.valid, !kept.contains(key), !(isPhoneTextImport && alreadyImported.contains(key)), !(cache.pendingDeliveries ?? []).contains(key) else { continue }
                let slug = meeting.project.flatMap { localSlugs[$0.id] }
                let localProject = localProjects.first { $0.id == slug }
                let occurrence = occurrences.first {
                    AccountCalendarCache.importID(source: $0.dedupKey, origin: connection.origin,
                                                  userId: connection.credentials.userId) == meeting.id
                }
                do {
                    let text: String
                    if let inline = recording.inlineTranscript { text = inline }
                    else {
                        let (_, data) = try await api.request("GET", key.route + "/transcript", token: connection.credentials.token,
                                                             expectedMediaType: "text/plain")
                        guard let decoded = String(data: data, encoding: .utf8) else { throw AccountAgendaError.invalidResponse }
                        text = decoded
                    }
                    guard account == connection else { return false }
                    guard try await transcriptLibrary.receive(text, meeting: meeting, recording: recording, partition: partition,
                                                              projectName: localProject?.name, projectSlug: slug, occurrence: occurrence)
                    else { continue }
                    guard account == connection else { return false }
                    libraryChanged = true
                    if let saved = await transcriptLibrary.session(forDeliveryKey: key, partition: partition) {
                        var current = saved
                        // When the server does not advertise `/delivered`, successful
                        // `receive` + `verify` already confirms durable local + server sync.
                        if !features.audioDelivery, !current.isTextOnly {
                            current = RecordingAudioPruner.pruneAfterConfirmedTranscription(
                                session: current,
                                syncConfirmed: true,
                                recordingsRoot: transcriptLibrary.root
                            )
                        }
                        if let mdRoot = transcriptLibrary.transcriptsRoot {
                            let vaultMirror: TranscriptMarkdownMaterializer.VaultMirror =
                                transcriptLibrary.vaultTranscriptsRoot?().map { .custom($0) } ?? .none
                            _ = TranscriptMarkdownMaterializer.materialize(
                                session: current,
                                in: transcriptLibrary.root,
                                transcriptsRoot: mdRoot,
                                vaultMirror: vaultMirror,
                                photos: meeting.attachedPhotos
                            )
                        }
                    }
                    // M22: only queue delivery confirmation when the server
                    // advertises `features.audioDelivery` and the recording carries server audio.
                    if features.audioDelivery, recording.audioSha256 != nil {
                        var next = cache
                        next.pendingDeliveries = (next.pendingDeliveries ?? []) + [key]
                        try update(next)
                    }
                } catch AccountAgendaError.response(401, let code) { throw AccountAgendaError.response(401, code) }
                catch is CancellationError { throw CancellationError() }
                catch { complete = false }
            }
        }
        guard account == connection else { return false }
        if try await transcriptLibrary.reconcileProjects(meetings: cache.meetings, partition: partition, localSlugs: localSlugs) {
            libraryChanged = true
            await rematerializeAccountSessions(partition: partition)
        }
        guard features.audioDelivery else { return complete }
        for key in cache.pendingDeliveries ?? [] where reviewed == nil || key == reviewed {
            guard account == connection else { return false }
            guard key.valid else { complete = false; continue }
            if cache.recordingDeletes?.contains(where: { $0.key == key }) == true { continue }
            do {
                struct Receipt: Decodable { let id: String; let meetingId: String; let deliveredAt: Double }
                let receipt = try await api.json(Receipt.self, "POST", key.route + "/delivered", token: connection.credentials.token, body: [:])
                guard receipt.id == key.recordingId, receipt.meetingId == key.meetingId, receipt.deliveredAt > 0 else {
                    throw AccountAgendaError.invalidResponse
                }
                guard account == connection else { return false }
                var next = cache
                next.pendingDeliveries?.removeAll { $0 == key }
                if let i = next.meetings.firstIndex(where: { $0.id == key.meetingId }),
                   let j = next.meetings[i].recordings.firstIndex(where: { $0.id == key.recordingId }) {
                    next.meetings[i].recordings[j].deliveredAt = receipt.deliveredAt
                }
                try update(next)
                // Now that POST .../delivered succeeded, prune any local Mac audio
                // while keeping transcript.json, metadata, notes, and `.md` permanently.
                if let saved = await transcriptLibrary.session(forDeliveryKey: key, partition: partition),
                   !saved.isTextOnly {
                    let pruned = RecordingAudioPruner.pruneAfterConfirmedTranscription(
                        session: saved,
                        syncConfirmed: true,
                        recordingsRoot: transcriptLibrary.root
                    )
                    if pruned.wasAudioPruned { libraryChanged = true }
                }
            } catch AccountAgendaError.response(410, let code) where ["recording_deleted", "meeting_deleted"].contains(code) {
                guard account == connection else { return false }
                var next = cache
                next.pendingDeliveries?.removeAll { $0 == key }
                try update(next)
            } catch AccountAgendaError.response(401, let code) { throw AccountAgendaError.response(401, code) }
            catch is CancellationError { throw CancellationError() }
            catch { complete = false }
        }
        return complete
    }

    private func rematerializeAccountSessions(partition: String) async {
        guard let transcriptLibrary, let mdRoot = transcriptLibrary.transcriptsRoot else { return }
        let vaultRoot = transcriptLibrary.vaultTranscriptsRoot?()
        let byID = Dictionary(cache.meetings.filter { !$0.deleted }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for session in RecordingStore.sessions(in: transcriptLibrary.root) {
            guard session.transcriptStatus == .completed,
                  let source = session.accountImport,
                  source.accountPartition == partition,
                  source.deletedOnAccountAt == nil else { continue }
            let photos = byID[source.meetingID]?.attachedPhotos ?? []
            let vaultMirror: TranscriptMarkdownMaterializer.VaultMirror = vaultRoot.map { .custom($0) } ?? .none
            _ = TranscriptMarkdownMaterializer.materialize(
                session: session,
                in: transcriptLibrary.root,
                transcriptsRoot: mdRoot,
                vaultMirror: vaultMirror,
                photos: photos
            )
        }
    }
}
