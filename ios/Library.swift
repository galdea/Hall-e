import Foundation

struct Meeting: Identifiable, Equatable {
    let id: URL
    let date: Date
    var project: String { id.deletingLastPathComponent().lastPathComponent }
    var notes: URL { id.deletingPathExtension().appendingPathExtension("txt") }
}

struct Library {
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
                result.append(Meeting(id: file, date: date ?? .distantPast))
            }
        }
        return result.sorted { $0.date > $1.date }
    }
}
