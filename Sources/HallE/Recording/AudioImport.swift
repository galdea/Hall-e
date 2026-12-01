import Foundation
import AVFoundation
import CryptoKit

/// Turns audio files from outside Hall-e (for example recordings exported from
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

    static func dedupKey(sha256: String) -> String { dedupKeyPrefix + sha256 }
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

    /// Nil when there is no sidecar. Throws when there is one Hall-e cannot read,
    /// so the import stops instead of filing the recording under a wrong date.
    static func load(for audio: URL) throws -> (sidecar: AudioImportSidecar, url: URL)? {
        for candidate in candidates(for: audio) where FileManager.default.fileExists(atPath: candidate.path) {
            return (try parse(Data(contentsOf: candidate)), candidate)
        }
        return nil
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
    var now: () -> Date = Date.init

    private enum Failure: Error {
        case unsupported(String)
        case failed(String)
    }

    mutating func importFiles(_ urls: [URL]) async -> AudioImportReport {
        var report = AudioImportReport()
        let files = urls.map(\.standardizedFileURL)
            .filter { !AudioImportFormat.isSidecar($0) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        for url in files {
            let name = url.lastPathComponent
            do {
                switch try await importFile(url) {
                case .imported(let item): report.imported.append(item)
                case .duplicate(let existingTitle):
                    report.duplicates.append(.init(fileName: name, reason: PublicUICopy.text(
                        "Already in the library as “\(existingTitle)”.",
                        "Ya está en la biblioteca como “\(existingTitle)”.")))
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
        case duplicate(String)
    }

    private mutating func importFile(_ source: URL) async throws -> Outcome {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            throw Failure.failed(PublicUICopy.text("The file no longer exists.", "El archivo ya no existe."))
        }
        guard !isDirectory.boolValue, AudioImportFormat.isSupported(source) else {
            throw Failure.unsupported(PublicUICopy.text(
                "Not a supported audio file. Use .m4a, .mp4, .wav, .mp3, .aac or .caf.",
                "No es un archivo de audio compatible. Usa .m4a, .mp4, .wav, .mp3, .aac o .caf."))
        }

        let digest: String
        do { digest = try Self.sha256(of: source) } catch {
            throw Failure.failed(PublicUICopy.text("Hall-e could not read the file.", "Hall-e no pudo leer el archivo."))
        }
        if let existing = existingSessions.first(where: {
            $0.importedAudio?.sha256 == digest || $0.eventDedupKey == AudioImportFormat.dedupKey(sha256: digest)
        }) {
            return .duplicate(existing.eventTitle)
        }

        let probe = await Self.probe(source)
        guard probe.hasAudio, probe.duration.isFinite, probe.duration > 0 else {
            throw Failure.unsupported(PublicUICopy.text("The file has no readable audio.",
                                                        "El archivo no tiene audio legible."))
        }

        let sidecar: (sidecar: AudioImportSidecar, url: URL)?
        do { sidecar = try AudioImportSidecar.load(for: source) } catch {
            // Importing with defaults would make the corrected sidecar useless:
            // a second import of the same audio is a duplicate by design.
            throw Failure.failed(PublicUICopy.text(
                "Its .halle.json could not be read (\(error.localizedDescription)). Fix it and import again.",
                "No se pudo leer su .halle.json (\(error.localizedDescription)). Corrígelo e impórtalo de nuevo."))
        }

        let title = String((sidecar?.sidecar.title ?? source.deletingPathExtension().lastPathComponent).prefix(180))
        let startedAt = sidecar?.sidecar.startedAt ?? Self.fileDate(source) ?? now()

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

        let ext = source.pathExtension.lowercased()
        let convert = AudioImportFormat.convertedExtensions.contains(ext) || probe.hasVideo
        let event = UnifiedEvent(dedupKey: AudioImportFormat.dedupKey(sha256: digest), title: title,
                                 startTs: startedAt, endTs: startedAt.addingTimeInterval(probe.duration),
                                 isAllDay: false, status: "confirmed", winnerAccountEmail: accountEmail,
                                 projectId: projectName, sourcesJSON: "[]")
        var session = RecordingSession(event: event, notePath: nil, sourceKind: .manual, startedAt: startedAt)
        session.micFileName = convert ? "audio.m4a" : "audio.\(ext)"
        session.micStartedAt = startedAt
        session.endedAt = startedAt.addingTimeInterval(probe.duration)
        session.state = .completed
        session.importedAudio = ImportedAudioSource(
            originalFileName: source.lastPathComponent, sha256: digest, importedAt: now(),
            libraryOriginalFileName: convert ? "original.\(ext)" : nil,
            requestedProject: sidecar?.sidecar.project, usedSidecar: sidecar == nil ? nil : true)

        let folder = session.folderURL(in: recordingsRoot)
        guard !FileManager.default.fileExists(atPath: folder.path) else {
            throw Failure.failed(PublicUICopy.text("A library folder with the same name already exists.",
                                                   "Ya existe una carpeta con el mismo nombre en la biblioteca."))
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            let copy = folder.appendingPathComponent(session.importedAudio?.libraryOriginalFileName ?? session.micFileName)
            try FileManager.default.copyItem(at: source, to: copy)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            guard try Self.sha256(of: copy) == digest else {
                throw Failure.failed(PublicUICopy.text("The copy in the library did not match the original.",
                                                       "La copia en la biblioteca no coincide con el original."))
            }
            if convert {
                let converted = folder.appendingPathComponent(session.micFileName)
                try await Self.convertToM4A(copy, to: converted)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: converted.path)
            }
            // Written last: a folder without session.json is not a recording.
            try session.persist(in: recordingsRoot)
        } catch {
            // Only this import's own half-written folder is removed; the source
            // file is never touched and no session.json exists yet.
            if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("session.json").path) {
                try? FileManager.default.removeItem(at: folder)
            }
            if let failure = error as? Failure { throw failure }
            throw Failure.failed(PublicUICopy.text("Hall-e could not save it to the library: \(error.localizedDescription)",
                                                   "Hall-e no pudo guardarlo en la biblioteca: \(error.localizedDescription)"))
        }

        existingSessions.append(session)
        return .imported(.init(sessionID: session.id, fileName: source.lastPathComponent, title: title,
                               projectID: projectID, projectName: projectName, projectProblem: projectProblem))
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
