import CryptoKit
import Darwin
import Foundation
import GRDB

/// The standalone app and the earlier sandboxed app have separate Application Support directories.
/// Read the historical profile in place. Only the currently running app's profile receives copies.
struct EarlierMacLibrary {
    static var supportsEarlierInstallation: Bool {
        DebugFixtures.isActive || (!DistributionCapabilities.isMacAppStore && !AppPaths.isStaging)
    }

    static var sourceProfile: URL? {
        guard supportsEarlierInstallation else { return nil }
        let url: URL
        if DebugFixtures.isActive {
            url = AppPaths.appSupport.appendingPathComponent("EarlierMacProfile")
        } else {
            url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Containers/\(AppPaths.productionBundleID)/Data/Library/Application Support/Hall-e")
        }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved != AppPaths.appSupport.standardizedFileURL.resolvingSymlinksInPath(),
              FileManager.default.fileExists(atPath: resolved.path) else { return nil }
        return resolved
    }

    struct Item: Equatable {
        let id: UUID
        let folder: String
        let fingerprint: String
        let notes: Bool
    }
    struct Review {
        let partition: String
        var items: [Item] = []
        var conflicts = 0
    }
    let source: URL
    let destination: URL
    let database: AppDatabase
    private let fm = FileManager.default

    init(source: URL, destination: URL, database: AppDatabase) {
        self.source = source.standardizedFileURL.resolvingSymlinksInPath()
        self.destination = destination.standardizedFileURL.resolvingSymlinksInPath()
        self.database = database
    }

    private struct Receipt {
        let owner: String
        let fingerprint: String?
        let folder: String?
        let complete: Bool
        init(_ row: Row) {
            owner = row["ownerPartition"]
            fingerprint = row["fingerprint"]
            folder = row["folder"]
            complete = (row["complete"] as Bool?) ?? false
        }
    }

    private func receipts(_ db: Database) throws -> [String: Receipt] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT o.sessionID, o.ownerPartition, c.fingerprint, c.folder, c.complete
            FROM local_recording_owner o LEFT JOIN earlier_mac_recording c ON o.sessionID = c.sessionID
            """)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["sessionID"], Receipt($0)) })
    }

    /// A profile upgraded in the old app might already have per-account owners.
    private func sourceSessions(for owner: String) throws -> [RecordingSession] {
        let recordingRoot = source.appendingPathComponent("Recordings")
        let sessions = RecordingStore.sessions(in: recordingRoot)
        guard !sessions.isEmpty else { return [] }
        let path = source.appendingPathComponent("halle.sqlite")
        guard try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw LegacyLibraryError.changed }
        var config = Configuration()
        config.readonly = true
        let old = try DatabaseQueue(path: path.path, configuration: config)
        return try old.read { db in
            let ownership = try db.tableExists("local_recording_owner") ? LegacyLibraryAdoption(db) : nil
            let related = try db.tableExists("local_capture_event") ? LocalCaptureEvent.fetchAll(db) : []
            let captures = Dictionary(uniqueKeysWithValues: related.compactMap { event in event.ownerPartition.map { (event.id, $0) } })
            let own = Set(ownership?.visible(sessions, to: owner).map(\.id) ?? [])
            let available = ownership?.eligible(sessions, for: owner).recordings
            let duplicates = Set(Dictionary(grouping: sessions, by: \.id).filter { $0.value.count > 1 }.map(\.key))
            return sessions.filter { s in
                if duplicates.contains(s.id) { return false }
                if let available { return own.contains(s.id) || available.contains(s.id) }
                let linked = s.localCaptureEventID ?? (s.eventDedupKey.hasPrefix("local:") ? String(s.eventDedupKey.dropFirst(6)) : "")
                let owners = Set([s.captureOwnerPartition, s.accountImport?.accountPartition, captures[linked]].compactMap { $0 })
                if s.eventDedupKey.hasPrefix("account:") && !s.eventDedupKey.hasPrefix("account:\(owner):") { return false }
                return owners.isEmpty || owners == [owner]
            }
        }
    }

    private func note(_ id: UUID, in profile: URL) -> URL {
        MeetingNotesStore(directory: profile.appendingPathComponent("Meeting Notes")).url(for: id)
    }

    private func fingerprint(folder: URL, note: URL?) throws -> String {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var records: [(String, String)] = []
        func visit(_ dir: URL, prefix: String) throws {
            for child in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)) {
                let flags = try child.resourceValues(forKeys: keys)
                guard flags.isSymbolicLink != true else { throw LegacyLibraryError.changed }
                let name = prefix + child.lastPathComponent
                if flags.isDirectory == true {
                    records.append((name + "/", ""))
                    try visit(child, prefix: name + "/")
                } else if flags.isRegularFile == true { records.append((name, try AudioImporter.sha256(of: child))) }
                else { throw LegacyLibraryError.changed }
            }
        }
        guard folder.standardizedFileURL.path == folder.resolvingSymlinksInPath().path else { throw LegacyLibraryError.changed }
        try visit(folder, prefix: "recording/")
        if let note {
            guard note.standardizedFileURL.path == note.resolvingSymlinksInPath().path,
                  try note.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw LegacyLibraryError.changed }
            records.append(("meeting-note", try AudioImporter.sha256(of: note)))
        }
        var hash = SHA256()
        for (path, digest) in records.sorted(by: { $0.0 < $1.0 }) {
            hash.update(data: Data((path + "\u{0}" + digest + "\u{0}").utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func review(partition: String) throws -> Review {
        guard source.path != destination.path, !partition.isEmpty else { throw LegacyLibraryError.changed }
        let (prior, ownership) = try database.dbQueue.read { (try receipts($0), try LegacyLibraryAdoption($0)) }
        let active = Dictionary(grouping: RecordingStore.sessions(in: destination.appendingPathComponent("Recordings")), by: \.id)
        let candidates = try sourceSessions(for: partition)
        let grouped = Dictionary(grouping: candidates, by: \.id)
        var review = Review(partition: partition)
        for (id, items) in grouped {
            guard items.count == 1, let session = items.first else { review.conflicts += 1; continue }
            guard ownership.permitsHistoricalCopy(session, to: partition), session.state.canProcessQueuedTranscriptions else { continue }
            let receipt = prior[id.uuidString]
            if let receipt, receipt.owner != partition || receipt.complete { continue }
            let relative = session.folderPath ?? session.slug
            let parts = relative.components(separatedBy: "/")
            guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                review.conflicts += 1; continue
            }
            let sourceFolder = source.appendingPathComponent("Recordings").appendingPathComponent(relative)
            let sourceNote = note(id, in: source)
            let hasNotes = fm.fileExists(atPath: sourceNote.path)
            let digest = try fingerprint(folder: sourceFolder, note: hasNotes ? sourceNote : nil)
            let final = destination.appendingPathComponent("Recordings").appendingPathComponent(relative)
            let targetNote = note(id, in: destination)
            if let receipt, receipt.fingerprint != digest || receipt.folder != relative { review.conflicts += 1; continue }
            if let matches = active[id], receipt == nil {
                // An existing recording is never claimed as part of copying another profile.
                // The active library's own adoption view handles an identical, unassigned copy.
                if matches.count != 1 || (try? fingerprint(folder: matches[0].folderURL(in: destination.appendingPathComponent("Recordings")),
                         note: fm.fileExists(atPath: targetNote.path) ? targetNote : nil)) != digest { review.conflicts += 1 }
                continue
            }
            if receipt == nil && (fm.fileExists(atPath: final.path) || fm.fileExists(atPath: targetNote.path)) {
                review.conflicts += 1; continue
            }
            review.items.append(Item(id: id, folder: relative, fingerprint: digest, notes: hasNotes))
        }
        return review
    }

    func copy(_ accepted: Review, partition: String) throws {
        guard accepted.partition == partition, !partition.isEmpty else { throw AccountAgendaError.session }
        let current = try review(partition: partition)
        for item in accepted.items {
            if try database.dbQueue.read({ try receipts($0)[item.id.uuidString].map {
                $0.owner == partition && $0.complete && $0.fingerprint == item.fingerprint
            } ?? false }) { continue }
            guard current.items.contains(item) else { throw LegacyLibraryError.changed }
            try copy(item, partition: partition)
        }
    }

    private func copy(_ item: Item, partition: String) throws {
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
            .resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: staging) }
        let staged = staging.appendingPathComponent("recording")
        let stagedNote = staging.appendingPathComponent("note")
        try fm.copyItem(at: source.appendingPathComponent("Recordings").appendingPathComponent(item.folder), to: staged)
        if item.notes { try fm.copyItem(at: note(item.id, in: source), to: stagedNote) }
        guard try fingerprint(folder: staged, note: item.notes ? stagedNote : nil) == item.fingerprint else { throw LegacyLibraryError.changed }
        let id = item.id.uuidString
        let target = destination.appendingPathComponent("Recordings").appendingPathComponent(item.folder)
        let targetNote = note(item.id, in: destination)
        try database.dbQueue.write { db in
            if let prior = try receipts(db)[id] {
                guard prior.owner == partition, prior.fingerprint == item.fingerprint, prior.folder == item.folder else { throw LegacyLibraryError.changed }
            } else {
                guard !fm.fileExists(atPath: target.path), !fm.fileExists(atPath: targetNote.path),
                      !RecordingStore.sessions(in: destination.appendingPathComponent("Recordings")).contains(where: { $0.id == item.id })
                else { throw LegacyLibraryError.changed }
                try db.execute(sql: "INSERT INTO local_recording_owner (sessionID, ownerPartition) VALUES (?, ?)", arguments: [id, partition])
                try db.execute(sql: "INSERT INTO earlier_mac_recording (sessionID, fingerprint, folder) VALUES (?, ?, ?)",
                               arguments: [id, item.fingerprint, item.folder])
            }
        }
        // Publish an optional note first. The recording becomes visible only when its entire verified folder is ready.
        if item.notes {
            let original = try AudioImporter.sha256(of: stagedNote)
            try publish(stagedNote, to: targetNote)
            guard try AudioImporter.sha256(of: targetNote) == original else { throw LegacyLibraryError.changed }
        }
        try publish(staged, to: target)
        guard try fingerprint(folder: target, note: item.notes ? targetNote : nil) == item.fingerprint else { throw LegacyLibraryError.changed }
        try database.dbQueue.write { db in
            try db.execute(sql: "UPDATE earlier_mac_recording SET complete = 1 WHERE sessionID = ? AND fingerprint = ?",
                           arguments: [id, item.fingerprint])
        }
    }

    private func publish(_ staged: URL, to target: URL) throws {
        let dir = target.deletingLastPathComponent()
        guard target.standardizedFileURL.path == target.resolvingSymlinksInPath().path else { throw LegacyLibraryError.changed }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            guard code == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        }
    }
}
