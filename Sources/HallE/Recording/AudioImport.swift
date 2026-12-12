import Foundation
import AVFoundation
import CryptoKit

/// Turns audio files from outside Imba-Context (for example recordings exported from
/// a phone) into ordinary library sessions.
///
/// This layer only copies and describes. It never moves or deletes the source
/// file, never touches `AppPaths` (the recordings root, projects and existing
/// sessions are passed in), and never calls a transcription provider. The
/// sessions it writes carry the same queued `TranscriptionJob` a finished
/// recording does, so the normal pipeline — engine selection, consent and the
/// monthly spend guard included — decides what happens to them next.
enum AudioImportFormat {
    /// Every format here decodes with AVFoundation, which is what the local
    /// engine, the chunker and the playback view all use.
    static let supportedExtensions: Set<String> = ["m4a", "mp4", "wav", "mp3", "aac", "caf"]
    /// Copied verbatim and also converted to AAC `.m4a`: the local chunker's
    /// passthrough export cannot repackage MP3 into `.m4a`, and the cloud
    /// providers would be told `audio/mp4` for raw AAC and CAF.
    static let convertedExtensions: Set<String> = ["mp3", "aac", "caf"]
    static let sidecarSuffix = ".halle.json"
    static let dedupKeyPrefix = "import:"

    static func isSidecar(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased().hasSuffix(sidecarSuffix)
    }

    static func isSupported(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// The dedup key carries the digest, so a second import of the same audio
    /// is recognised even after an older build re-saves the session and drops
    /// the `importedAudio` block it does not know about. That older build does
    /// lose the "imported" label itself; the recording and its audio are
    /// unaffected, and the next new-build save does not bring the label back.
    static func dedupKey(sha256: String, owner: String? = nil) -> String {
        dedupKeyPrefix + (owner.map { $0 + ":" } ?? "") + sha256
    }
}

/// What transcribing a finished import would cost, worked out from the same
/// per-minute and per-hour rates the providers charge the spend ledger with.
/// Nothing here reserves or spends: it is shown so the user can decide before
/// the first upload. Note that a ledger reservation made later, by the
/// provider itself, is not released when that transcription fails — a
/// pre-existing behaviour of `CloudTranscriptionSpendLedger` that this preview
/// deliberately does not change.
struct AudioImportCostEstimate: Equatable {
    var engine: SolvedTranscriptionEngine
    var fileCount: Int
    var totalDuration: TimeInterval
    var estimatedUSD: Double

    /// Nil when the resolved engine runs on this Mac: nothing is uploaded and
    /// nothing is charged, so there is nothing to confirm.
    static func make(engine: SolvedTranscriptionEngine, files: [AudioImportReport.Imported]) -> Self? {
        guard engine.isCloud, !files.isEmpty else { return nil }
        let duration = files.reduce(0) { $0 + max(0, $1.duration) }
        let usd: Double = switch engine {
        case .accountCloud: 0
        case .elevenlabs: ElevenLabsConfiguration.estimatedCostUSD(duration: duration)
        case .deepgram: DeepgramConfiguration.estimatedCostUSD(duration: duration)
        case .speechmatics: SpeechmaticsConfiguration.estimatedCostUSD(duration: duration)
        case .sfSpeech: 0
        }
        return .init(engine: engine, fileCount: files.count, totalDuration: duration, estimatedUSD: usd)
    }

    /// `1 h 04 min`, or `3 min 20 s` for a short batch.
    var durationText: String {
        let total = Int(totalDuration.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        if hours > 0 { return String(format: "%d h %02d min", hours, minutes) }
        if minutes > 0 { return String(format: "%d min %02d s", minutes, seconds) }
        return "\(seconds) s"
    }

    var costText: String { String(format: "US$%.2f", estimatedUSD) }
}

/// Optional `<audio file>.halle.json` (or `<name without extension>.halle.json`)
/// next to the audio: `{"title": "…", "startedAt": "ISO-8601", "project": "…"}`.
struct AudioImportSidecar: Equatable {
    var title: String?
    var startedAt: Date?
    var project: String?

    enum ParseError: LocalizedError, Equatable {
        case notAnObject
        case wrongType(String)
        case invalidDate(String)

        var errorDescription: String? {
            switch self {
            case .notAnObject:
                PublicUICopy.text("The sidecar is not a JSON object.", "El archivo .halle.json no es un objeto JSON.")
            case .wrongType(let key):
                PublicUICopy.text("“\(key)” in the sidecar must be text.", "“\(key)” en el archivo .halle.json debe ser texto.")
            case .invalidDate(let value):
                PublicUICopy.text("“\(value)” is not an ISO-8601 date.", "“\(value)” no es una fecha ISO-8601.")
            }
        }
    }

    /// `meeting.m4a.halle.json` first, then `meeting.halle.json`.
    static func candidates(for audio: URL) -> [URL] {
        let folder = audio.deletingLastPathComponent()
        let full = folder.appendingPathComponent(audio.lastPathComponent + AudioImportFormat.sidecarSuffix)
        let stem = folder.appendingPathComponent(audio.deletingPathExtension().lastPathComponent
                                                 + AudioImportFormat.sidecarSuffix)
        return full == stem ? [full] : [full, stem]
    }

    /// What a sidecar lookup found beside one audio file.
    enum Lookup: Equatable {
        case none
        /// A `.halle.json` sibling is there but its bytes could not be read —
        /// the sandboxed build without a selection for it, or a mode the user
        /// cannot read. The audio still imports, and the summary says the
        /// sidecar was ignored.
        case unreadable(URL)
        case found(AudioImportSidecar, URL)

        var sidecar: AudioImportSidecar? {
            if case .found(let value, _) = self { return value }
            return nil
        }
    }

    /// Throws only for a sidecar that was read and could not be understood, so
    /// the import stops instead of filing the recording under a wrong date. A
    /// sidecar that cannot be opened at all is reported, not fatal: in the
    /// sandboxed build that is the normal case for a file the user did not
    /// select, and failing every such import would make the feature unusable.
    static func lookup(for audio: URL) throws -> Lookup {
        for candidate in candidates(for: audio) where FileManager.default.fileExists(atPath: candidate.path) {
            guard let data = try? Data(contentsOf: candidate) else { return .unreadable(candidate) }
            return .found(try parse(data), candidate)
        }
        return .none
    }

    /// Nil when there is no sidecar, or one that could not be opened. Throws
    /// when there is one Imba-Context read but could not understand.
    static func load(for audio: URL) throws -> (sidecar: AudioImportSidecar, url: URL)? {
        guard case .found(let sidecar, let url) = try lookup(for: audio) else { return nil }
        return (sidecar, url)
    }

    static func parse(_ data: Data) throws -> AudioImportSidecar {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError.notAnObject
        }
        func text(_ key: String) throws -> String? {
            guard let raw = object[key], !(raw is NSNull) else { return nil }
            guard let value = raw as? String else { throw ParseError.wrongType(key) }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        var sidecar = AudioImportSidecar(title: try text("title"), startedAt: nil, project: try text("project"))
        if let raw = try text("startedAt") {
            guard let date = parseDate(raw) else { throw ParseError.invalidDate(raw) }
            sidecar.startedAt = date
        }
        return sidecar
    }

    /// Accepts `2026-11-20T14:05:00Z`, `…T14:05:00.123-03:00` and the other
    /// internet date-time shapes, with or without fractional seconds.
    static func parseDate(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}

/// Case-, diacritic- and width-insensitive match of a sidecar project name
/// against the Mac's projects (display names, ids and former names). Never
/// creates a project.
enum AudioImportProjectMatcher {
    enum Result: Equatable {
        case matched(id: String, name: String)
        case notFound
        case ambiguous([String])
        case archived(String)
    }

    static func match(_ reference: String, in projects: [Project]) -> Result {
        let wanted = TextNormalizer.fold(reference.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !wanted.isEmpty else { return .notFound }
        let hits = projects.filter { project in
            project.referenceNames.contains { TextNormalizer.fold($0) == wanted }
        }
        let active = hits.filter { !$0.isArchived }
        if active.count == 1, let project = active.first { return .matched(id: project.id, name: project.name) }
        if active.count > 1 { return .ambiguous(active.map(\.name).sorted()) }
        if let archived = hits.first { return .archived(archived.name) }
        return .notFound
    }
}

struct AudioImportReport: Equatable {
    struct Imported: Equatable {
        var sessionID: UUID
        var fileName: String
        var title: String
        /// Matched project to assign, by id and display name.
        var projectID: String?
        var projectName: String?
        /// The sidecar named a project that was not assigned, and why.
        var projectProblem: String?
        /// Why the title and date are the file's own: no `.halle.json` was
        /// found or it could not be read. Only set when the user could
        /// reasonably have expected one to apply (see `AudioImporter`).
        var sidecarNote: String?
        /// Audio length, used for the cloud cost estimate shown before
        /// anything is queued. Not persisted: the session carries its own.
        var duration: TimeInterval = 0
    }
    struct Skipped: Equatable {
        var fileName: String
        var reason: String
    }

    var imported: [Imported] = []
    var duplicates: [Skipped] = []
    var unsupported: [Skipped] = []
    var failed: [Skipped] = []

    var isEmpty: Bool { imported.isEmpty && duplicates.isEmpty && unsupported.isEmpty && failed.isEmpty }

    mutating func merge(_ other: AudioImportReport) {
        imported += other.imported
        duplicates += other.duplicates
        unsupported += other.unsupported
        failed += other.failed
    }
}

struct AudioImporter {
    let recordingsRoot: URL
    let projects: [Project]
    /// Sessions already in the library. Grows as files are imported so a batch
    /// holding the same file twice imports it once.
    var existingSessions: [RecordingSession]
    var accountEmail: String = ""
    var ownerPartition: String? = nil
    var now: () -> Date = Date.init
    /// The sandboxed App Store build can read only what the user selected or
    /// dropped, so a sidecar sitting next to the audio is invisible to it.
    /// Injected so the note can be exercised in both builds.
    var isSandboxed: Bool = DistributionCapabilities.isMacAppStore
    /// Keeps the imported sessions out of the automatic queue. Set when the
    /// resolved engine is a paid cloud one: the user confirms the estimated
    /// cost before anything is uploaded. The recording is complete either way
    /// and the normal "Transcribe" button still works on it.
    var holdTranscription = false
    /// Seams. The defaults are the real conversion and the real write; tests
    /// replace them to prove a failure after the folder exists leaves nothing
    /// behind.
    var convert: (URL, URL) async throws -> Void = { try await AudioImporter.convertToM4A($0, to: $1) }
    var persist: (RecordingSession, URL) throws -> Void = { try $0.persist(in: $1) }

    private enum Failure: Error {
        case unsupported(String)
        case failed(String)
    }

    mutating func importFiles(_ urls: [URL]) async -> AudioImportReport {
        Self.sweepOrphanImportFolders(in: recordingsRoot, now: now())
        var report = AudioImportReport()
        let files = urls.map(\.standardizedFileURL)
            .filter { !AudioImportFormat.isSidecar($0) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        for url in files {
            let name = url.lastPathComponent
            do {
                switch try await importFile(url) {
                case .imported(let item): report.imported.append(item)
                case .duplicate(let existingTitle, let unappliedSidecar):
                    // A second import cannot apply a corrected sidecar to the
                    // session that is already there: its title, date and
                    // folder were fixed when it was imported. Say so, with the
                    // only way out, instead of letting the user repeat an
                    // import that silently does nothing.
                    let reason = PublicUICopy.text(
                        "Already in the library as “\(existingTitle)”.",
                        "Ya está en la biblioteca como “\(existingTitle)”.")
                    let withSidecar = PublicUICopy.text(
                        " Its .halle.json was not applied; delete that recording and import it again to use it.",
                        " Su .halle.json no se aplicó; borra esa grabación e impórtala de nuevo para usarlo.")
                    report.duplicates.append(.init(fileName: name,
                                                   reason: reason + (unappliedSidecar ? withSidecar : "")))
                }
            } catch Failure.unsupported(let reason) {
                report.unsupported.append(.init(fileName: name, reason: reason))
            } catch Failure.failed(let reason) {
                report.failed.append(.init(fileName: name, reason: reason))
            } catch {
                report.failed.append(.init(fileName: name, reason: error.localizedDescription))
            }
        }
        return report
    }

    private enum Outcome {
        case imported(AudioImportReport.Imported)
        case duplicate(String, unappliedSidecar: Bool)
    }

    private mutating func importFile(_ source: URL) async throws -> Outcome {
        var isDirectory: ObjCBool = false
        // `fileExists` follows symbolic links, so a dangling one is reported as
        // a missing file and nothing is written for it.
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            throw Failure.failed(PublicUICopy.text("The file no longer exists.", "El archivo ya no existe."))
        }
        guard !isDirectory.boolValue, AudioImportFormat.isSupported(source) else {
            throw Failure.unsupported(PublicUICopy.text(
                "Not a supported audio file. Use .m4a, .mp4, .wav, .mp3, .aac or .caf.",
                "No es un archivo de audio compatible. Usa .m4a, .mp4, .wav, .mp3, .aac o .caf."))
        }
        // Everything that reads bytes works on the resolved file. A selection
        // can be a symbolic link (an alias folder, a file picked inside a
        // synced tree); copying the link itself would leave the library
        // pointing at a file Imba-Context does not own, and the permission fix that
        // follows a copy would change that file's own mode.
        let contents = source.resolvingSymlinksInPath()
        guard Self.isRegularFile(at: contents) else {
            throw Failure.unsupported(PublicUICopy.text(
                "Not a regular file. Import the audio file itself.",
                "No es un archivo normal. Importa el archivo de audio en sí."))
        }

        let digest: String
        do { digest = try Self.sha256(of: contents) } catch {
            throw Failure.failed(PublicUICopy.text("Imba-Context could not read the file.", "Imba-Context no pudo leer el archivo."))
        }

        if let existing = existingSessions.first(where: {
            $0.importedAudio?.sha256 == digest || $0.accountImport?.audioSHA256 == digest ||
                $0.eventDedupKey == AudioImportFormat.dedupKey(sha256: digest) ||
                $0.eventDedupKey == AudioImportFormat.dedupKey(sha256: digest, owner: ownerPartition)
        }) {
            // Checked without parsing: a duplicate must stay a duplicate even
            // when the sidecar beside it is malformed.
            let present = AudioImportSidecar.candidates(for: source)
                .contains { FileManager.default.isReadableFile(atPath: $0.path) }
            return .duplicate(existing.eventTitle, unappliedSidecar: present)
        }

        let probe = await Self.probe(contents)
        guard probe.hasAudio, probe.duration.isFinite, probe.duration > 0 else {
            throw Failure.unsupported(PublicUICopy.text("The file has no readable audio.",
                                                        "El archivo no tiene audio legible."))
        }

        let lookup = try Self.sidecarLookup(for: source)
        let sidecar: (sidecar: AudioImportSidecar, url: URL)?
        switch lookup {
        case .found(let value, let url): sidecar = (value, url)
        case .none, .unreadable: sidecar = nil
        }

        // Said only when a sidecar could plausibly have applied: the sandboxed
        // build cannot see one that was not selected, and an unreadable
        // sibling was found and ignored. Otherwise the note would appear for
        // every ordinary audio file that never had a sidecar.
        var sidecarNote: String?
        if case .unreadable = lookup {
            sidecarNote = PublicUICopy.text(
                "Its .halle.json could not be read; the file's own name and date were used.",
                "No se pudo leer su .halle.json; se usaron el nombre y la fecha del archivo.")
        } else if sidecar == nil, isSandboxed {
            sidecarNote = PublicUICopy.text(
                "No .halle.json sidecar found; the file's own name and date were used. Select the sidecar together with its audio to apply it.",
                "Sin archivo .halle.json; se usaron el nombre y la fecha del archivo. Selecciona el .halle.json junto con su audio para aplicarlo.")
        }

        let title = String((sidecar?.sidecar.title ?? source.deletingPathExtension().lastPathComponent).prefix(180))
        let startedAt = sidecar?.sidecar.startedAt ?? Self.fileDate(contents) ?? now()

        var projectID: String?
        var projectName: String?
        var projectProblem: String?
        if let requested = sidecar?.sidecar.project {
            switch AudioImportProjectMatcher.match(requested, in: projects) {
            case .matched(let id, let name): projectID = id; projectName = name
            case .notFound:
                projectProblem = PublicUICopy.text("No project named “\(requested)” on this Mac; left unassigned.",
                                                   "No hay un proyecto “\(requested)” en este Mac; quedó sin asignar.")
            case .ambiguous(let names):
                projectProblem = PublicUICopy.text("“\(requested)” matches several projects (\(names.joined(separator: ", "))); left unassigned.",
                                                   "“\(requested)” coincide con varios proyectos (\(names.joined(separator: ", "))); quedó sin asignar.")
            case .archived(let name):
                projectProblem = PublicUICopy.text("Project “\(name)” is archived; left unassigned.",
                                                   "El proyecto “\(name)” está archivado; quedó sin asignar.")
            }
        }

        // The format follows the bytes, not the selection: a link named
        // `memo.wav` can point at an MP3, and copying that as `audio.wav`
        // without converting would leave an unplayable recording.
        let ext = (AudioImportFormat.isSupported(contents) ? contents : source).pathExtension.lowercased()
        let needsConversion = AudioImportFormat.convertedExtensions.contains(ext) || probe.hasVideo
        let event = UnifiedEvent(dedupKey: AudioImportFormat.dedupKey(sha256: digest, owner: ownerPartition), title: title,
                                 startTs: startedAt, endTs: startedAt.addingTimeInterval(probe.duration),
                                 isAllDay: false, status: "confirmed", winnerAccountEmail: accountEmail,
                                 projectId: projectName, sourcesJSON: "[]")
        var session = RecordingSession(event: event, notePath: nil, sourceKind: .manual, startedAt: startedAt)
        session.captureOwnerPartition = ownerPartition
        session.micFileName = needsConversion ? "audio.m4a" : "audio.\(ext)"
        session.micStartedAt = startedAt
        session.endedAt = startedAt.addingTimeInterval(probe.duration)
        session.state = .completed
        // Held out of the automatic queue until the cost is confirmed. The
        // recording itself is complete, and the recording's own "Transcribe"
        // button queues it later through the usual consent and spend guard.
        if holdTranscription { session.transcriptionJob?.status = .cancelled }
        session.importedAudio = ImportedAudioSource(
            originalFileName: source.lastPathComponent, sha256: digest, importedAt: now(),
            libraryOriginalFileName: needsConversion ? "original.\(ext)" : nil,
            requestedProject: sidecar?.sidecar.project, usedSidecar: sidecar == nil ? nil : true)

        let folder = session.folderURL(in: recordingsRoot)
        let parent = folder.deletingLastPathComponent()
        let parentExisted = FileManager.default.fileExists(atPath: parent.path)
        guard !FileManager.default.fileExists(atPath: folder.path) else {
            throw Failure.failed(PublicUICopy.text("A library folder with the same name already exists.",
                                                   "Ya existe una carpeta con el mismo nombre en la biblioteca."))
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            // Marks the folder as an import that has not finished. Only a
            // folder carrying this marker is ever swept, so a recording — or
            // anything else the user keeps in the library — is never touched.
            FileManager.default.createFile(atPath: folder.appendingPathComponent(Self.markerName).path,
                                           contents: Data(), attributes: [.posixPermissions: 0o600])
            let copy = folder.appendingPathComponent(session.importedAudio?.libraryOriginalFileName ?? session.micFileName)
            try Self.copyFileContents(from: contents, to: copy)
            guard Self.isRegularFile(at: copy) else {
                throw Failure.failed(PublicUICopy.text("The copy in the library is not a regular file.",
                                                       "La copia en la biblioteca no es un archivo normal."))
            }
            guard try Self.sha256(of: copy) == digest else {
                throw Failure.failed(PublicUICopy.text("The copy in the library did not match the original.",
                                                       "La copia en la biblioteca no coincide con el original."))
            }
            if needsConversion {
                let converted = folder.appendingPathComponent(session.micFileName)
                try await convert(copy, converted)
                if Self.isRegularFile(at: converted) {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: converted.path)
                }
            }
            // Written last: a folder without session.json is not a recording.
            try persist(session, recordingsRoot)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(Self.markerName))
        } catch {
            // Only this import's own half-written folder is removed, and with
            // it the project folder this import had to create. The source file
            // is never touched and no session.json exists yet.
            if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("session.json").path) {
                try? FileManager.default.removeItem(at: folder)
                Self.removeIfEmpty(parent, unless: parentExisted, root: recordingsRoot)
            }
            if let failure = error as? Failure { throw failure }
            throw Failure.failed(PublicUICopy.text("Imba-Context could not save it to the library: \(error.localizedDescription)",
                                                   "Imba-Context no pudo guardarlo en la biblioteca: \(error.localizedDescription)"))
        }

        existingSessions.append(session)
        return .imported(.init(sessionID: session.id, fileName: source.lastPathComponent, title: title,
                               projectID: projectID, projectName: projectName, projectProblem: projectProblem,
                               sidecarNote: sidecarNote, duration: probe.duration))
    }

    // MARK: - Sidecar

    private static func sidecarLookup(for source: URL) throws -> AudioImportSidecar.Lookup {
        do { return try AudioImportSidecar.lookup(for: source) } catch {
            // Importing with defaults would make the corrected sidecar useless:
            // a second import of the same audio is a duplicate by design.
            throw Failure.failed(PublicUICopy.text(
                "Its .halle.json could not be read (\(error.localizedDescription)). Fix it and import again.",
                "No se pudo leer su .halle.json (\(error.localizedDescription)). Corrígelo e impórtalo de nuevo."))
        }
    }

    // MARK: - Copying

    /// True only for a real file. `attributesOfItem` does not follow symbolic
    /// links, so a link reports `.typeSymbolicLink` here even when it points at
    /// a file that exists.
    static func isRegularFile(at url: URL) -> Bool { fileType(at: url) == .typeRegular }

    static func fileType(at url: URL) -> FileAttributeType? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return attributes[.type] as? FileAttributeType
    }

    /// Copies the bytes of `source` into a newly created regular file.
    ///
    /// `FileManager.copyItem` recreates a symbolic link as a link, which would
    /// leave the library holding a pointer to a file outside it — unreadable as
    /// soon as the original is deleted or moved — and would make the mode fix
    /// that follows change the original file's own permissions. Creating the
    /// destination here means it is a regular file owned by Imba-Context, 0600 from
    /// the moment it exists.
    static func copyFileContents(from source: URL, to destination: URL) throws {
        guard isRegularFile(at: source) else {
            throw Failure.failed(PublicUICopy.text("Not a regular file. Import the audio file itself.",
                                                   "No es un archivo normal. Importa el archivo de audio en sí."))
        }
        guard !FileManager.default.fileExists(atPath: destination.path),
              FileManager.default.createFile(atPath: destination.path, contents: Data(),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw Failure.failed(PublicUICopy.text("Imba-Context could not create the copy in its library.",
                                                   "Imba-Context no pudo crear la copia en su biblioteca."))
        }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
    }

    // MARK: - Leftovers

    /// Marks a folder as an import in flight. Removed once `session.json` is
    /// written; the sweep below removes only folders that still carry it.
    static let markerName = ".halle-import-in-progress"
    /// A crash can leave a marked folder behind; an hour is far longer than any
    /// import takes and keeps a long conversion safe.
    static let orphanAge: TimeInterval = 3600

    /// Removes the project folder this import had to create, when the import
    /// failed and left it empty. `unless` carries whether it was already there.
    static func removeIfEmpty(_ folder: URL, unless existedBefore: Bool, root: URL) {
        guard !existedBefore,
              folder.standardizedFileURL != root.standardizedFileURL,
              folder.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"),
              (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Removes import folders a crash left half-written, before a new batch
    /// adds more. Deliberately narrow: only inside the recordings root, only
    /// `<project>/<slug>` folders carrying this importer's own marker, never
    /// one with a `session.json`, never a symbolic link, and only once the
    /// marker is older than `olderThan`. Recordings are never pruned by
    /// Imba-Context; a marked folder is not a recording, it is this importer's own
    /// debris.
    @discardableResult
    static func sweepOrphanImportFolders(in root: URL, olderThan: TimeInterval = orphanAge,
                                         now: Date = Date()) -> [String] {
        var removed: [String] = []
        for project in directories(in: root) {
            var removedHere = false
            for folder in directories(in: project) {
                let marker = folder.appendingPathComponent(markerName)
                guard isRegularFile(at: marker),
                      !FileManager.default.fileExists(atPath: folder.appendingPathComponent("session.json").path),
                      let modified = (try? FileManager.default.attributesOfItem(atPath: marker.path))?[.modificationDate]
                          as? Date,
                      now.timeIntervalSince(modified) > olderThan else { continue }
                do {
                    try FileManager.default.removeItem(at: folder)
                    removed.append(folder.lastPathComponent)
                    removedHere = true
                    Log.rec.info("removed an unfinished audio import folder: \(folder.lastPathComponent, privacy: .public)")
                } catch {
                    Log.rec.error("could not remove an unfinished audio import folder: \(error, privacy: .public)")
                }
            }
            // Only a project folder this sweep itself emptied — an empty
            // project folder the user made stays.
            if removedHere { removeIfEmpty(project, unless: false, root: root) }
        }
        return removed
    }

    /// Real directories one level down. A symbolic link to a folder is skipped:
    /// following one could walk out of the library.
    private static func directories(in url: URL) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return contents.filter { fileType(at: $0) == .typeDirectory }
    }

    // MARK: - File facts

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func probe(_ url: URL) async -> (hasAudio: Bool, hasVideo: Bool, duration: TimeInterval) {
        let asset = AVURLAsset(url: url)
        let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let video = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        return (!audio.isEmpty, !video.isEmpty, duration)
    }

    static func fileDate(_ url: URL) -> Date? {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate
    }

    /// AAC in `.m4a` works with every engine and with the chunker's passthrough
    /// export. A video track is dropped: only the audio is transcribed.
    static func convertToM4A(_ source: URL, to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure.failed(PublicUICopy.text("This audio could not be converted for transcription.",
                                                   "Este audio no se pudo convertir para transcribirlo."))
        }
        export.outputURL = destination
        export.outputFileType = .m4a
        await export.export()
        guard export.status == .completed else {
            throw Failure.failed(PublicUICopy.text("This audio could not be converted for transcription.",
                                                   "Este audio no se pudo convertir para transcribirlo."))
        }
        let converted = await probe(destination)
        guard converted.hasAudio, converted.duration > 0 else {
            throw Failure.failed(PublicUICopy.text("The converted audio is empty.", "El audio convertido está vacío."))
        }
    }
}
