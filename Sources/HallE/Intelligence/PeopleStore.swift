import Foundation

/// Persisted people directory (people.json). Mirrors AliasStore's shape.
final class PeopleStore: @unchecked Sendable {
    static let shared = PeopleStore()

    /// Guarded by `lock`. Never touch it outside a locked section — use
    /// `people`, which takes one coherent snapshot.
    private var _people: [Person]
    private let lock = NSLock()
    private let fileURL: URL

    /// A snapshot of the directory. Reads take the lock for the same reason
    /// `AliasStore.projects` does: the readers are off the main actor.
    var people: [Person] {
        lock.lock(); defer { lock.unlock() }
        return _people
    }

    init(fileURL: URL = AppPaths.peopleFile) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([Person].self, from: data) {
            _people = decoded
        } else {
            _people = []
        }
    }

    func reload() {
        lock.lock(); defer { lock.unlock() }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([Person].self, from: data) {
            _people = decoded
        }
    }

    func save() {
        lock.lock(); defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(_people) {
            try? data.write(to: fileURL, options: [.atomic])
        }
    }

    func update(_ person: Person) {
        lock.lock()
        if let i = _people.firstIndex(where: { $0.id == person.id }) { _people[i] = person }
        else { _people.append(person) }
        lock.unlock()
        save()
    }
    /// Link only the people the user selected. Refuse to replace an unreadable or
    /// externally changed directory, and do not change memory if the write fails.
    func linkPeople(_ ids: Set<String>, to projectID: String) throws {
        guard !ids.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let current: [Person]
        if FileManager.default.fileExists(atPath: fileURL.path) {
            current = try JSONDecoder().decode([Person].self, from: Data(contentsOf: fileURL))
        } else {
            current = _people
        }
        guard current == _people, ids.isSubset(of: Set(current.map(\.id))) else { throw PeopleLinkError.directoryChanged }
        let updated = current.map { person -> Person in
            guard ids.contains(person.id), !person.projectIds.contains(projectID) else { return person }
            var result = person
            result.projectIds.append(projectID)
            return result
        }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: fileURL, options: [.atomic])
        _people = updated
    }

}


enum PeopleLinkError: LocalizedError {
    case directoryChanged
    var errorDescription: String? {
        PublicUICopy.text("The people list changed. Reopen the project and try again.",
                          "La lista de personas cambió. Vuelve a abrir el proyecto e inténtalo de nuevo.")
    }
}
