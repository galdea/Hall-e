import Foundation

/// Automatically materializes and keeps up-to-date a ready-to-open, full-context
/// `YYYY-MM-DD Title.md` file whenever a transcript finishes on Mac or syncs from
/// the phone via `AccountTranscriptLibrary`.
///
/// Primary location:
///   `~/Library/Application Support/Hall-e/Transcripts/<Project or General>/YYYY-MM-DD Title.md`
/// Optional mirror (when an Obsidian / Notes folder is connected):
///   `<Vault>/<subfolderName>/Transcripts/<Project or General>/YYYY-MM-DD Title.md`
///
/// A hidden `.index.json` inside each root maps `sessionID -> relativePath` so:
/// - The `.md` file itself stays 100% clean `TranscriptShareFormatter.markdown(...)`.
/// - Re-materializing after AI summary enrichment, note edits, ad-hoc renames,
///   or project reassignment updates/moves the file cleanly with zero duplicates.
/// - Two different meetings on the same day with identical titles never overwrite
///   each other (` (2)`, ` (3)`…).
enum TranscriptMarkdownMaterializer {
    enum VaultMirror: Equatable {
        case connected
        case none
        case custom(URL)
    }

    static let defaultProjectFolder = "General"
    private static let indexFileName = ".index.json"

    @MainActor private static func resolveVaultMirror(_ mirror: VaultMirror) -> URL? {
        switch mirror {
        case .connected: connectedVaultTranscriptsRoot()
        case .none: nil
        case .custom(let url): url
        }
    }

    /// Resolves `<Vault>/<subfolderName>/Transcripts` when a notes folder is connected.
    @MainActor static func connectedVaultTranscriptsRoot() -> URL? {
        guard let config = ObsidianVaultConfig.load(),
              let vaultURL = VaultAccess.currentVaultURL() else { return nil }
        return vaultURL
            .appendingPathComponent(config.subfolderName, isDirectory: true)
            .appendingPathComponent("Transcripts", isDirectory: true)
    }

    /// Resolves the destination project folder name (`<Project>` or `General`).
    static func projectFolderName(for project: String?) -> String {
        guard let raw = project?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.caseInsensitiveCompare(RecordingFolderName.unclassifiedProject) != .orderedSame else {
            return defaultProjectFolder
        }
        let sanitized = FilenameSanitizer.sanitize(raw, maxBytes: 60)
        return sanitized.isEmpty ? defaultProjectFolder : sanitized
    }

    /// Builds and writes the full-context `.md` for `session` into `transcriptsRoot`
    /// (and mirrors into `vaultTranscriptsRoot` when configured).
    /// Returns the primary `.md` URL on success, or `nil` if the session has no
    /// completed transcript content to materialize yet.
    @MainActor @discardableResult
    static func materialize(
        session: RecordingSession,
        in recordingsRoot: URL = AppPaths.recordingsDir,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultMirror: VaultMirror = .connected,
        notes: MeetingNotesStore = MeetingNotesStore(),
        photos: [AccountMeetingPhoto] = [],
        locale: Locale? = nil,
        timeZone: TimeZone = .current
    ) -> URL? {
        guard session.transcriptStatus == .completed else { return nil }
        guard let document = TranscriptShareBuilder.document(
            for: session,
            in: recordingsRoot,
            notes: notes,
            photos: photos
        ) else { return nil }
        let key = session.id.uuidString.lowercased()
        return materialize(
            document: document,
            stableKey: key,
            transcriptsRoot: transcriptsRoot,
            vaultTranscriptsRoot: resolveVaultMirror(vaultMirror),
            locale: locale ?? AppLanguageStore.shared.locale,
            timeZone: timeZone
        )
    }

    /// Writes an explicitly reviewed Markdown draft into `transcriptsRoot` (and
    /// connected vault mirror when configured), updating `.index.json`.
    @MainActor @discardableResult
    static func materializeReviewedMarkdown(
        _ markdown: String,
        for session: RecordingSession,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultMirror: VaultMirror = .connected,
        timeZone: TimeZone = .current
    ) -> URL? {
        writeReviewedMarkdown(
            markdown,
            for: session,
            transcriptsRoot: transcriptsRoot,
            vaultTranscriptsRoot: resolveVaultMirror(vaultMirror),
            timeZone: timeZone
        )
    }

    /// Nonisolated variant for actor-backed pipelines that pre-resolve the vault root.
    @discardableResult
    static func writeReviewedMarkdown(
        _ markdown: String,
        for session: RecordingSession,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultTranscriptsRoot: URL? = nil,
        timeZone: TimeZone = .current
    ) -> URL? {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let key = session.id.uuidString.lowercased()
        let project = session.eventSnapshot?.projectId
        let projectFolder = projectFolderName(for: project)
        let fileName = TranscriptShareFormatter.fileName(
            title: session.eventTitle,
            date: session.eventStartAt ?? session.startedAt,
            timeZone: timeZone
        )
        let primaryURL = writeMarkdown(
            markdown,
            stableKey: key,
            projectFolder: projectFolder,
            fileName: fileName,
            root: transcriptsRoot
        )
        if let vaultRoot = vaultTranscriptsRoot {
            _ = writeMarkdown(
                markdown,
                stableKey: key,
                projectFolder: projectFolder,
                fileName: fileName,
                root: vaultRoot
            )
        }
        return primaryURL
    }

    /// Lower-level materialization from an already-built `TranscriptShareDocument`
    /// (used by both local library sessions and account-only disclosures).
    @discardableResult
    static func materialize(
        document: TranscriptShareDocument,
        stableKey: String,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultTranscriptsRoot: URL? = nil,
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .current
    ) -> URL? {
        let markdown = TranscriptShareFormatter.markdown(document, locale: locale, timeZone: timeZone)
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let projectFolder = projectFolderName(for: document.project)
        let fileName = TranscriptShareFormatter.fileName(
            title: document.title,
            date: document.date,
            timeZone: timeZone
        )
        let primaryURL = writeMarkdown(
            markdown,
            stableKey: stableKey.lowercased(),
            projectFolder: projectFolder,
            fileName: fileName,
            root: transcriptsRoot
        )
        if let vaultRoot = vaultTranscriptsRoot {
            _ = writeMarkdown(
                markdown,
                stableKey: stableKey.lowercased(),
                projectFolder: projectFolder,
                fileName: fileName,
                root: vaultRoot
            )
        }
        return primaryURL
    }

    /// Returns the existing materialized `.md` URL for `session` if it is already
    /// on disk under `transcriptsRoot`, without rewriting it.
    static func existingURL(
        for session: RecordingSession,
        transcriptsRoot: URL = AppPaths.transcriptsDir
    ) -> URL? {
        existingURL(forStableKey: session.id.uuidString.lowercased(), transcriptsRoot: transcriptsRoot)
    }

    static func existingURL(
        forStableKey key: String,
        transcriptsRoot: URL = AppPaths.transcriptsDir
    ) -> URL? {
        let root = transcriptsRoot.standardizedFileURL.resolvingSymlinksInPath()
        let index = loadIndex(in: root)
        guard let rel = index[key.lowercased()] else { return nil }
        let url = resolveRelative(rel, under: root)
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Returns the ready `.md` URL for `session`, materializing it immediately if
    /// it has not been written yet (e.g. sessions completed before Wave 2).
    @MainActor static func ensureMaterialized(
        for session: RecordingSession,
        in recordingsRoot: URL = AppPaths.recordingsDir,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultMirror: VaultMirror = .connected,
        notes: MeetingNotesStore = MeetingNotesStore(),
        photos: [AccountMeetingPhoto] = [],
        locale: Locale? = nil,
        timeZone: TimeZone = .current
    ) -> URL? {
        if let existing = existingURL(for: session, transcriptsRoot: transcriptsRoot) {
            return existing
        }
        return materialize(
            session: session,
            in: recordingsRoot,
            transcriptsRoot: transcriptsRoot,
            vaultMirror: vaultMirror,
            notes: notes,
            photos: photos,
            locale: locale,
            timeZone: timeZone
        )
    }

    /// Removes the materialized `.md` file and its index entry when a session is
    /// explicitly deleted by the user.
    @MainActor static func remove(
        sessionID: UUID,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultMirror: VaultMirror = .connected
    ) {
        let key = sessionID.uuidString.lowercased()
        removeEntry(stableKey: key, root: transcriptsRoot)
        if let vaultRoot = resolveVaultMirror(vaultMirror) {
            removeEntry(stableKey: key, root: vaultRoot)
        }
    }

    /// Startup catch-up: ensures every completed session in the active library
    /// has a ready-to-open `.md` in `transcriptsRoot` (skips sessions already
    /// materialized on disk so steady-state startup is O(1) index lookups).
    @MainActor @discardableResult
    static func materializeMissingCompletedSessions(
        sessions: [RecordingSession]? = nil,
        in recordingsRoot: URL = AppPaths.recordingsDir,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultMirror: VaultMirror = .connected,
        notes: MeetingNotesStore = MeetingNotesStore()
    ) -> Int {
        let candidates = (sessions ?? RecordingStore.activeAccountSessions())
            .filter { $0.transcriptStatus == .completed }
        var created = 0
        for session in candidates {
            if existingURL(for: session, transcriptsRoot: transcriptsRoot) != nil { continue }
            let photos = AccountAgendaModel.shared.shareTarget(for: session).flatMap { target in
                AccountAgendaModel.shared.cache.meetings.first(where: { $0.id == target.meetingId })?.attachedPhotos
            } ?? []
            if materialize(
                session: session,
                in: recordingsRoot,
                transcriptsRoot: transcriptsRoot,
                vaultMirror: vaultMirror,
                notes: notes,
                photos: photos
            ) != nil {
                created += 1
            }
        }
        return created
    }

    // MARK: - Storage internals

    private static func writeMarkdown(
        _ markdown: String,
        stableKey: String,
        projectFolder: String,
        fileName: String,
        root rawRoot: URL
    ) -> URL? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: rawRoot, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        } catch {
            Log.rec.error("transcripts root creation failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let root = rawRoot.standardizedFileURL.resolvingSymlinksInPath()
        var index = loadIndex(in: root)
        let previousRelative = index[stableKey]

        let targetRelative = chooseRelativePath(
            projectFolder: projectFolder,
            fileName: fileName,
            stableKey: stableKey,
            previousRelative: previousRelative,
            index: index,
            root: root
        )
        guard let targetURL = resolveRelative(targetRelative, under: root) else { return nil }
        let parentURL = targetURL.deletingLastPathComponent()

        do {
            try fm.createDirectory(at: parentURL, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try Data(markdown.utf8).write(to: targetURL, options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
            index[stableKey] = targetRelative
            saveIndex(index, in: root)

            if let previousRelative, previousRelative != targetRelative,
               let oldURL = resolveRelative(previousRelative, under: root),
               fm.fileExists(atPath: oldURL.path) {
                try? fm.removeItem(at: oldURL)
                pruneEmptyProjectDir(oldURL.deletingLastPathComponent(), under: root)
            }
            return targetURL
        } catch {
            Log.rec.error("markdown materialization write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func removeEntry(stableKey: String, root rawRoot: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rawRoot.path) else { return }
        let root = rawRoot.standardizedFileURL.resolvingSymlinksInPath()
        var index = loadIndex(in: root)
        guard let rel = index.removeValue(forKey: stableKey) else { return }
        if let url = resolveRelative(rel, under: root), fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
            pruneEmptyProjectDir(url.deletingLastPathComponent(), under: root)
        }
        saveIndex(index, in: root)
    }

    private static func chooseRelativePath(
        projectFolder: String,
        fileName: String,
        stableKey: String,
        previousRelative: String?,
        index: [String: String],
        root: URL
    ) -> String {
        let desired = "\(projectFolder)/\(fileName)"
        let ownedByOthers = Set(index.filter { $0.key != stableKey }.values.map { $0.lowercased() })

        func isTaken(_ candidate: String) -> Bool {
            if candidate.lowercased() == previousRelative?.lowercased() {
                return false
            }
            if ownedByOthers.contains(candidate.lowercased()) {
                return true
            }
            if let url = resolveRelative(candidate, under: root),
               FileManager.default.fileExists(atPath: url.path) {
                return true
            }
            return false
        }

        if !isTaken(desired) { return desired }

        let stem = fileName.hasSuffix(".md") ? String(fileName.dropLast(3)) : fileName
        for suffix in 2...100 {
            let disambiguated = "\(projectFolder)/\(stem) (\(suffix)).md"
            if !isTaken(disambiguated) { return disambiguated }
        }
        return "\(projectFolder)/\(stem) (\(stableKey.prefix(8))).md"
    }

    private static func resolveRelative(_ relative: String, under root: URL) -> URL? {
        var url = root
        let parts = relative.split(separator: "/")
        guard parts.count == 2 else { return nil }
        for part in parts {
            let component = String(part)
            guard !component.isEmpty, component != ".", component != "..",
                  !component.contains("\\") else { return nil }
            url.appendPathComponent(component)
        }
        let standardized = url.standardizedFileURL
        let rootParts = root.pathComponents
        let targetParts = standardized.pathComponents
        guard targetParts.count == rootParts.count + 2,
              Array(targetParts.prefix(rootParts.count)) == rootParts else { return nil }
        return standardized
    }

    private static func pruneEmptyProjectDir(_ dir: URL, under root: URL) {
        let standardized = dir.standardizedFileURL.resolvingSymlinksInPath()
        let rootParts = root.pathComponents
        let dirParts = standardized.pathComponents
        guard dirParts.count == rootParts.count + 1,
              Array(dirParts.prefix(rootParts.count)) == rootParts else { return }
        let items = (try? FileManager.default.contentsOfDirectory(atPath: standardized.path)) ?? []
        if items.isEmpty {
            try? FileManager.default.removeItem(at: standardized)
        }
    }

    private static func loadIndex(in root: URL) -> [String: String] {
        let file = root.appendingPathComponent(indexFileName)
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func saveIndex(_ index: [String: String], in root: URL) {
        let file = root.appendingPathComponent(indexFileName)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(index)
            try data.write(to: file, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            Log.rec.error("transcripts index save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
