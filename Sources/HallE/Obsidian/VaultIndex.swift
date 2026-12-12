import Foundation
import CryptoKit
import GRDB

/// Rebuilds a disposable local index over the configured Imba-Context vault folder.
/// The Markdown files remain authoritative; this actor only accelerates search,
/// task views, and explicit project exports.
actor VaultIndex {
    static let shared = VaultIndex()

    private(set) var lastIndexedAt: Date?

    func reindex() async {
        // Restore a previously confirmed cache even when the original volume is disconnected.
        if let key = await MainActor.run(body: { () -> String? in
            guard NotesFolderAccounts.shared.ownsPreviousIndex(AccountAgendaModel.shared.partition) else { return nil }
            return NotesFolderAccounts.currentIndexKey
        }) {
            do { try await AppDatabase.shared.dbQueue.write { db in try Self.restorePreviousIndex(in: db, for: key) } }
            catch { Log.obsidian.error("previous notes index could not be restored"); return }
        }
        let source = await MainActor.run { () -> (URL, String)? in
            guard let config = ObsidianVaultConfig.load(), let root = VaultAccess.currentVaultURL(),
                  let key = NotesFolderAccounts.currentIndexKey else { return nil }
            return (root.appendingPathComponent(config.subfolderName, isDirectory: true), key)
        }
        guard let (root, key) = source else { return }
        guard let documents = scan(root: root, key: key) else { return }
        let actions = documents.flatMap(Self.parseActionItems)
        guard await MainActor.run(body: { NotesFolderAccounts.currentIndexKey == key }) else { return }
        do {
            try await AppDatabase.shared.dbQueue.write { db in
                try VaultDocument.filter(Column("notesFolderKey") == key).deleteAll(db)
                for document in documents { try document.insert(db) }
                try IndexedActionItem.filter(Column("notesFolderKey") == key).deleteAll(db)
                for action in actions { try action.insert(db) }
            }
            lastIndexedAt = Date()
            Log.obsidian.info("vault indexed: \(documents.count) notes, \(actions.count) action items")
            await MainActor.run {
                NotificationCenter.default.post(name: .halleProjectKnowledgeChanged, object: nil)
            }
        } catch {
            Log.obsidian.error("vault index failed: \(error, privacy: .public)")
        }
    }

    static func restorePreviousIndex(in db: Database, for key: String) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO legacy_notes_index_receipt(notesFolderKey) VALUES (?)", arguments: [key])
        guard db.changesCount == 1 else { return }
        let docs = "path,title,type,project,eventId,contentHash,modifiedAt,body"
        let actions = "id,notePath,eventId,task,owner,dueDate,project,isCompleted,confidence,updatedAt"
        for (original, fields) in [("vault_document", docs), ("indexed_action_item", actions)] {
            try db.execute(sql: """
                INSERT OR IGNORE INTO account_\(original) (\(fields),notesFolderKey)
                SELECT \(fields),? FROM \(original) WHERE notesFolderKey IS NULL
                """, arguments: [key])
        }
    }

    func search(_ query: String, project: String? = nil, limit: Int = 50, offset: Int = 0) async -> [VaultDocument] {
        guard let key = await NotesFolderAccounts.currentIndexKey else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? await AppDatabase.shared.dbQueue.read { db in
            var request = VaultDocument.filter(Column("notesFolderKey") == key).order(VaultDocument.Columns.modifiedAt.desc)
            if !trimmed.isEmpty {
                let escaped = trimmed
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_")
                let pattern = "%\(escaped)%"
                request = request.filter(
                    sql: "title LIKE ? ESCAPE '\\' OR body LIKE ? ESCAPE '\\'",
                    arguments: [pattern, pattern])
            }
            if let project, !project.isEmpty {
                request = request.filter(VaultDocument.Columns.project == project)
            }
            return try request.limit(max(1, min(limit, 200)), offset: max(0, offset)).fetchAll(db)
        }) ?? []
    }

    private func scan(root: URL, key: String) -> [VaultDocument]? {
        guard FileManager.default.fileExists(atPath: root.path),
              let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]) else { return nil }

        var result: [VaultDocument] = []
        let prefix = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "md" {
            guard url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(prefix),
                  let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let values = { (key: String) in FrontmatterCodec.readValue(content, key: key) }
            let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                .flatMap { $0 } ?? Date.distantPast
            let title = content.components(separatedBy: "\n")
                .first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("# ") })?
                .trimmingCharacters(in: .whitespaces)
                .dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines) ?? url.deletingPathExtension().lastPathComponent
            let hash = SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
            result.append(VaultDocument(path: relative, title: String(title), type: values("type"),
                                        project: values("project"), eventId: values("hall_e_event_id"),
                                        contentHash: hash, modifiedAt: modified, body: content, notesFolderKey: key))
        }
        return result.sorted { $0.path < $1.path }
    }

    static func parseActionItems(from document: VaultDocument) -> [IndexedActionItem] {
        let start = "<!-- hall-e:actions:start -->"
        let end = "<!-- hall-e:actions:end -->"
        var inside = false
        var result: [IndexedActionItem] = []
        var duplicateOrdinals: [String: Int] = [:]
        for line in document.body.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == start { inside = true; continue }
            if trimmed == end { inside = false; continue }
            guard inside else { continue }
            let completed: Bool
            let prefix: String
            if trimmed.hasPrefix("- [ ] ") { completed = false; prefix = "- [ ] " }
            else if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
                completed = true; prefix = String(trimmed.prefix(6))
            } else { continue }
            let raw = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else { continue }
            var task = raw
            var owner: String?
            var due: String?
            if let range = task.range(of: "\\(@[^ )]+\\)", options: .regularExpression) {
                owner = String(task[range]).trimmingCharacters(in: CharacterSet(charactersIn: "(@)"))
                task.removeSubrange(range)
            }
            if let range = task.range(of: "— due .*$", options: .regularExpression) {
                due = String(task[range]).replacingOccurrences(of: "— due ", with: "")
                task.removeSubrange(range)
            }
            let normalizedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            let ordinal = duplicateOrdinals[normalizedTask, default: 0]
            duplicateOrdinals[normalizedTask] = ordinal + 1
            // Keep local completion overrides through checkbox changes and
            // unrelated lines, while distinguishing repeated identical tasks.
            // Editing the task text or moving its note intentionally creates a
            // new identity instead of risking an override on another action.
            let identity = "\(document.path)|\(normalizedTask)|\(ordinal)"
            let id = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
            result.append(IndexedActionItem(id: String(id.prefix(32)), notePath: document.path,
                                            eventId: document.eventId, task: task.trimmingCharacters(in: .whitespaces),
                                            owner: owner, dueDate: due, project: document.project,
                                            isCompleted: completed, confidence: nil, updatedAt: document.modifiedAt,
                                            notesFolderKey: document.notesFolderKey))
        }
        return result
    }
}
