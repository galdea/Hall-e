import Foundation
import CryptoKit
import GRDB

actor ProjectSourceImportCoordinator {
    static let shared = ProjectSourceImportCoordinator()

    func linkCodex(projectId: String, projectName: String, folder: URL) async throws -> ProjectSourceRecord {
        guard DistributionCapabilities.supportsCodexHomeImport else {
            throw ProjectImportError.unavailableInStoreEdition("Codex session import")
        }
        let standardized = folder.standardizedFileURL.path
        let sourceId = Self.digest("codex|\(projectId)|\(standardized)")
        let existing = try await AppDatabase.shared.dbQueue.read { db in
            try ProjectSourceRecord.fetchOne(db, key: sourceId)
        }
        var source = ProjectSourceRecord(id: sourceId, projectId: projectId, kind: .codex,
                                         displayName: "Codex · \(folder.lastPathComponent)",
                                         location: standardized, externalId: standardized,
                                         includeInAI: existing?.includeInAI ?? true,
                                         lastImportedAt: existing?.lastImportedAt,
                                         lastError: nil, createdAt: existing?.createdAt ?? Date())
        let initialSource = source
        try await AppDatabase.shared.dbQueue.write { db in try initialSource.save(db) }
        do {
            let documents = try CodexSessionImporter().load(from: folder)
            try await persist(documents, source: source)
            source.lastImportedAt = Date(); source.lastError = nil
            let completedSource = source
            try await AppDatabase.shared.dbQueue.write { db in try completedSource.save(db) }
            postChange(projectId)
            return source
        } catch {
            source.lastError = error.localizedDescription
            let failedSource = source
            try? await AppDatabase.shared.dbQueue.write { db in try failedSource.save(db) }
            throw error
        }
    }

    func importFile(projectId: String, kind: ProjectSourceKind, file: URL,
                    selectedDocuments: [NormalizedProjectDocument]? = nil) async throws -> ProjectSourceRecord {
        let standardized = file.standardizedFileURL.path
        let importIdentity = kind == .chatGPT ? "account-export" : file.deletingPathExtension().lastPathComponent
        let sourceId = Self.digest("\(kind.rawValue)|\(projectId)|\(importIdentity)")
        let existing = try await AppDatabase.shared.dbQueue.read { db in
            try ProjectSourceRecord.fetchOne(db, key: sourceId)
        }
        var source = ProjectSourceRecord(id: sourceId, projectId: projectId, kind: kind,
                                         displayName: "\(kind.displayName) · \(file.lastPathComponent)",
                                         location: standardized, externalId: file.lastPathComponent,
                                         includeInAI: existing?.includeInAI ?? true,
                                         lastImportedAt: existing?.lastImportedAt,
                                         lastError: nil, createdAt: existing?.createdAt ?? Date())
        let initialSource = source
        try await AppDatabase.shared.dbQueue.write { db in try initialSource.save(db) }
        do {
            let importer: any ProjectSourceImporter = kind == .chatGPT
                ? ChatGPTExportImporter() : WhatsAppExportImporter()
            let documents = try selectedDocuments ?? importer.load(from: file)
            try await persist(documents, source: source)
            source.lastImportedAt = Date(); source.lastError = nil
            let completedSource = source
            try await AppDatabase.shared.dbQueue.write { db in try completedSource.save(db) }
            postChange(projectId)
            return source
        } catch {
            source.lastError = error.localizedDescription
            let failedSource = source
            try? await AppDatabase.shared.dbQueue.write { db in try failedSource.save(db) }
            throw error
        }
    }

    @discardableResult
    func linkLocalGitFolder(
        projectId: String,
        projectName: String,
        folder: URL,
        database: AppDatabase = .shared,
        ownerId: String? = nil
    ) async throws -> (source: ProjectSourceRecord, adoption: LocalGitAdoptionResult) {
        let resolvedOwner: String?
        if let ownerId {
            resolvedOwner = ownerId
        } else {
            resolvedOwner = await MainActor.run { AccountAgendaModel.shared.partition }
        }
        let adoption = try LocalGitFolderAdapter().adopt(
            selectedDirectory: folder,
            projectId: projectId,
            ownerId: resolvedOwner
        )
        let sourceId = Self.digest("local_git|\(projectId)|\(adoption.rootPath)")
        let existing = try await database.dbQueue.read { db in
            try ProjectSourceRecord.fetchOne(db, key: sourceId)
        }
        let label = adoption.normalizedRepo ?? URL(fileURLWithPath: adoption.rootPath).lastPathComponent
        var source = ProjectSourceRecord(
            id: sourceId,
            projectId: projectId,
            kind: .localGit,
            displayName: "Git · \(label)",
            location: adoption.rootPath,
            externalId: adoption.binding.externalResourceId,
            includeInAI: existing?.includeInAI ?? true,
            lastImportedAt: existing?.lastImportedAt,
            lastError: nil,
            createdAt: existing?.createdAt ?? Date()
        )
        let initialSource = source
        try await database.dbQueue.write { db in try initialSource.save(db) }
        do {
            let documents = Self.documents(from: adoption, projectName: projectName)
            try await persist(documents, source: source, database: database)
            source.lastImportedAt = Date()
            source.lastError = nil
            let completedSource = source
            try await database.dbQueue.write { db in try completedSource.save(db) }
            postChange(projectId)
            return (source, adoption)
        } catch {
            source.lastError = error.localizedDescription
            let failedSource = source
            try? await database.dbQueue.write { db in try failedSource.save(db) }
            throw error
        }
    }

    func refresh(_ source: ProjectSourceRecord) async throws {
        guard let location = source.location else { return }
        if source.kind == .codex {
            guard DistributionCapabilities.supportsCodexHomeImport else {
                throw ProjectImportError.unavailableInStoreEdition("Codex session refresh")
            }
            _ = try await linkCodex(projectId: source.projectId, projectName: source.displayName,
                                    folder: URL(fileURLWithPath: location))
        } else if source.kind == .localGit {
            _ = try await linkLocalGitFolder(projectId: source.projectId, projectName: source.displayName,
                                             folder: URL(fileURLWithPath: location))
        } else if source.kind == .chatGPT || source.kind == .whatsApp {
            _ = try await importFile(projectId: source.projectId, kind: source.kind,
                                     file: URL(fileURLWithPath: location))
        }
    }

    func remove(_ source: ProjectSourceRecord) async throws {
        if source.kind == .whatsApp, source.externalId?.hasPrefix("wa-pilot:") == true {
            let scope = await MainActor.run { AccountAgendaModel.shared.partition ?? "local" }
            _ = try? WhatsAppLinkStore().revoke(projectId: source.projectId, scope: scope)
        }
        try await AppDatabase.shared.dbQueue.write { db in
            _ = try ProjectSourceDocument.filter(ProjectSourceDocument.Columns.sourceId == source.id).deleteAll(db)
            _ = try source.delete(db)
        }
        postChange(source.projectId)
    }

    @discardableResult
    func syncWhatsAppPilot(
        project: Project,
        binding: WhatsAppChatLinkBinding,
        visibleChat: WhatsAppVisibleChat,
        messages: [WhatsAppVisibleMessage],
        observedWindow: Range<Date>,
        sessionState: WhatsAppSessionState = .active,
        scopedSearchQuery: String? = nil,
        scope: String = "local",
        linkStore: WhatsAppLinkStore = .init(),
        database: AppDatabase = .shared
    ) async throws -> (source: ProjectSourceRecord, result: WhatsAppPilotSyncResult) {
        let externalId = "wa-pilot:\(binding.linkedChatId)"
        let sourceId = Self.digest("whatsapp_pilot|\(scope)|\(project.id)|\(binding.linkedChatId)")
        let existing = try await database.dbQueue.read { db in
            try ProjectSourceRecord.fetchOne(db, key: sourceId)
        }
        let initialSummary = await MainActor.run {
            binding.lastCoverage?.coverageSummary
        } ?? PublicUICopy.text("Visible session only (partial coverage)", "Solo sesión visible (cobertura parcial)")
        var source = ProjectSourceRecord(
            id: sourceId,
            projectId: project.id,
            kind: .whatsApp,
            displayName: "WhatsApp Web · \(binding.chatTitle)",
            location: initialSummary,
            externalId: externalId,
            includeInAI: existing?.includeInAI ?? true,
            lastImportedAt: existing?.lastImportedAt,
            lastError: nil,
            createdAt: existing?.createdAt ?? Date()
        )
        let initialSource = source
        try await database.dbQueue.write { db in try initialSource.save(db) }

        do {
            let result = try WhatsAppWebPilot.extractWorkFacts(
                binding: binding,
                visibleChat: visibleChat,
                messages: messages,
                observedWindow: observedWindow,
                sessionState: sessionState,
                project: project,
                scopedSearchQuery: scopedSearchQuery
            )
            try linkStore.update(result.binding)
            let docs = WhatsAppWebPilot.normalizedDocuments(from: result)
            try await persist(docs, source: source, database: database)
            source.location = await MainActor.run { result.coverage.coverageSummary }
            source.lastImportedAt = Date()
            source.lastError = nil
            let completedSource = source
            try await database.dbQueue.write { db in try completedSource.save(db) }
            postChange(project.id)
            return (completedSource, result)
        } catch let pilotError as WhatsAppPilotError {
            let stopState: WhatsAppSessionState
            switch pilotError {
            case .pilotStopped(let state): stopState = state
            case .serviceDisabled: stopState = .disabled
            case .chatMismatch: stopState = .revoked
            case .notLinked, .chatNotVisible, .scopedSearchRequired:
                stopState = sessionState
            }
            if case .pilotStopped = pilotError {
                _ = try? linkStore.stop(projectId: project.id, scope: scope, state: stopState, error: pilotError.localizedDescription)
            } else if case .serviceDisabled = pilotError {
                _ = try? linkStore.stop(projectId: project.id, scope: scope, state: .disabled, error: pilotError.localizedDescription)
            } else if case .chatMismatch = pilotError {
                _ = try? linkStore.stop(projectId: project.id, scope: scope, state: .revoked, error: pilotError.localizedDescription)
            }
            source.lastError = pilotError.localizedDescription
            let failedSource = source
            try? await database.dbQueue.write { db in try failedSource.save(db) }
            postChange(project.id)
            throw pilotError
        } catch {
            _ = try? linkStore.stop(projectId: project.id, scope: scope, state: .sessionExpired, error: error.localizedDescription)
            source.lastError = error.localizedDescription
            let failedSource = source
            try? await database.dbQueue.write { db in try failedSource.save(db) }
            postChange(project.id)
            throw error
        }
    }

    func revokeWhatsAppPilot(
        projectId: String,
        scope: String,
        linkStore: WhatsAppLinkStore = .init(),
        database: AppDatabase = .shared
    ) async throws {
        _ = try linkStore.revoke(projectId: projectId, scope: scope)
        try await database.dbQueue.write { db in
            let sources = try ProjectSourceRecord
                .filter(ProjectSourceRecord.Columns.projectId == projectId && ProjectSourceRecord.Columns.kind == ProjectSourceKind.whatsApp.rawValue)
                .fetchAll(db)
            for source in sources where source.externalId?.hasPrefix("wa-pilot:") == true {
                _ = try ProjectSourceDocument.filter(ProjectSourceDocument.Columns.sourceId == source.id).deleteAll(db)
                _ = try source.delete(db)
            }
        }
        postChange(projectId)
    }

    func refreshLinkedCodexSources() async {
        guard DistributionCapabilities.supportsCodexHomeImport else { return }
        let sources = (try? await AppDatabase.shared.dbQueue.read { db in
            try ProjectSourceRecord.filter(ProjectSourceRecord.Columns.kind == ProjectSourceKind.codex.rawValue).fetchAll(db)
        }) ?? []
        for source in sources { try? await refresh(source) }
    }

    private func persist(_ documents: [NormalizedProjectDocument], source: ProjectSourceRecord,
                         database: AppDatabase = .shared) async throws {
        let importedAt = Date()
        try await database.dbQueue.write { db in
            for document in documents {
                let contentHash = Self.digest(document.body)
                let id = Self.digest("\(source.id)|\(document.externalId)")
                let metadataData = try JSONEncoder().encode(document.metadata)
                let row = ProjectSourceDocument(id: id, sourceId: source.id,
                                                projectId: source.projectId, kind: source.kind,
                                                title: document.title, author: document.author,
                                                occurredAt: document.occurredAt, body: document.body,
                                                contentHash: contentHash,
                                                metadataJSON: String(decoding: metadataData, as: UTF8.self),
                                                importedAt: importedAt)
                try row.save(db)
            }
        }
    }

    private static func documents(from adoption: LocalGitAdoptionResult, projectName: String) -> [NormalizedProjectDocument] {
        var summaryLines: [String] = [
            "Read-only local Git folder linked to \(projectName).",
            "Root: \(adoption.rootPath)",
            "Repository: \(adoption.normalizedRepo ?? "local-only")",
            "Read-only binding state: \(adoption.binding.state.rawValue) (\(adoption.binding.coverage))",
            "Skipped sensitive files: \(adoption.skippedSensitiveCount), symlink escapes: \(adoption.skippedSymlinkEscapeCount), binary/large: \(adoption.skippedBinaryOrLargeCount)",
            "",
            "Adopted files (\(adoption.files.count)):",
        ]
        summaryLines += adoption.files.prefix(100).map { "- \($0.relativePath) (\($0.byteCount) bytes)" }

        var result: [NormalizedProjectDocument] = [
            NormalizedProjectDocument(
                externalId: "git-index:\(adoption.binding.externalResourceId)",
                title: "Git tree · \(adoption.normalizedRepo ?? URL(fileURLWithPath: adoption.rootPath).lastPathComponent)",
                author: "Local Git (read-only)",
                occurredAt: Date(),
                body: summaryLines.joined(separator: "\n"),
                metadata: [
                    "adapter": adoption.binding.adapter,
                    "scope": adoption.binding.scope,
                    "read_only": "true",
                    "normalized_repo": adoption.normalizedRepo ?? "",
                ]
            )
        ]

        let rootURL = URL(fileURLWithPath: adoption.rootPath, isDirectory: true)
        let docExtensions: Set<String> = ["md", "txt"]
        let docFiles = adoption.files.filter { file in
            let ext = (file.relativePath as NSString).pathExtension.lowercased()
            return docExtensions.contains(ext) && file.byteCount <= 32 * 1024
        }.prefix(8)

        for file in docFiles {
            let fileURL = rootURL.appendingPathComponent(file.relativePath)
            guard let text = try? String(contentsOf: fileURL, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            result.append(NormalizedProjectDocument(
                externalId: "git-file:\(file.relativePath)",
                title: file.relativePath,
                author: "Local Git (read-only)",
                occurredAt: nil,
                body: String(text.prefix(16_000)),
                metadata: ["relative_path": file.relativePath, "read_only": "true"]
            ))
        }
        return result
    }

    private func postChange(_ projectId: String) {
        Task { @MainActor in
            NotificationCenter.default.post(name: .halleProjectKnowledgeChanged,
                                            object: nil, userInfo: ["projectId": projectId])
        }
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension Notification.Name {
    static let halleProjectKnowledgeChanged = Notification.Name("cl.gabriel.hall-e.projectKnowledgeChanged")
}
