import Foundation

struct Meeting: Identifiable, Equatable {
    let id: URL
    let date: Date
    var title: String? = nil
    var project: String { id.deletingLastPathComponent().lastPathComponent }
    var notes: URL { id.deletingPathExtension().appendingPathExtension("txt") }
    /// Sidecar for the user-visible name. The audio file keeps its UUID name because
    /// publishing, transcripts, participants and pending transcription jobs are keyed by it.
    var titleFile: URL { id.deletingPathExtension().appendingPathExtension("title") }
    var hasTranscript: Bool { FileManager.default.fileExists(atPath: notes.path) }
}

struct Library {
    static let defaultProject = "Mis reuniones"
    static let maxTitleLength = 120
    let root: URL

    func destination(project: String) throws -> URL {
        let name = project.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.hasPrefix("."), name.utf8.count <= 200,
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try dir.setResourceValues(attributes)
        return dir.appendingPathComponent(UUID().uuidString + ".m4a")
    }

    func meetings() throws -> [Meeting] {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let dirs = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        var result = [Meeting]()
        for dir in dirs where try dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            let files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey])
            for file in files where file.pathExtension == "m4a" {
                let date = try file.resourceValues(forKeys: [.creationDateKey]).creationDate
                var meeting = Meeting(id: file, date: date ?? .distantPast)
                meeting.title = Self.readTitle(meeting.titleFile)
                result.append(meeting)
            }
        }
        return result.sorted { $0.date > $1.date }
    }

    /// Normalizes a user-entered title. Returns nil for an empty title (clears the custom name).
    static func cleanTitle(_ raw: String) -> String? {
        let collapsed = raw.components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maxTitleLength))
    }

    func rename(_ meeting: Meeting, to raw: String) throws {
        guard isInside(meeting.id) else { throw CocoaError(.fileWriteNoPermission) }
        if let title = Self.cleanTitle(raw) {
            try Data(title.utf8).write(to: meeting.titleFile, options: .atomic)
        } else if FileManager.default.fileExists(atPath: meeting.titleFile.path) {
            try FileManager.default.removeItem(at: meeting.titleFile)
        }
    }

    /// Removes the audio and every sidecar that belongs to it. Sidecars go first so a failure
    /// never leaves an orphan transcript visible without its audio.
    func delete(_ meeting: Meeting) throws {
        guard isInside(meeting.id) else { throw CocoaError(.fileWriteNoPermission) }
        let fm = FileManager.default
        let base = meeting.id.deletingPathExtension()
        let sidecars = ["txt", "json", "title", "speechmatics-job.json"].map { base.appendingPathExtension($0) }
        for file in sidecars where fm.fileExists(atPath: file.path) {
            try fm.removeItem(at: file)
        }
        if fm.fileExists(atPath: meeting.id.path) { try fm.removeItem(at: meeting.id) }
    }

    private func isInside(_ file: URL) -> Bool {
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        let folder = file.deletingLastPathComponent().deletingLastPathComponent()
            .standardizedFileURL.resolvingSymlinksInPath().path
        return folder == rootPath && file.pathExtension == "m4a"
    }

    private static func readTitle(_ file: URL) -> String? {
        guard let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) else { return nil }
        return cleanTitle(text)
    }
}
