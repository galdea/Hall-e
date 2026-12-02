import Foundation

/// Persisted people directory (people.json). Mirrors AliasStore's shape.
final class PeopleStore: @unchecked Sendable {
    static let shared = PeopleStore()

    /// Guarded by `lock`. Never touch it outside a locked section — use
    /// `people`, which takes one coherent snapshot.
    private var _people: [Person]
    private let lock = NSLock()

    /// A snapshot of the directory. Reads take the lock for the same reason
    /// `AliasStore.projects` does: the readers are off the main actor.
    var people: [Person] {
        lock.lock(); defer { lock.unlock() }
        return _people
    }

    private init() {
        if let data = try? Data(contentsOf: AppPaths.peopleFile),
           let decoded = try? JSONDecoder().decode([Person].self, from: data) {
            _people = decoded
        } else {
            _people = []
        }
    }

    func reload() {
        lock.lock(); defer { lock.unlock() }
        if let data = try? Data(contentsOf: AppPaths.peopleFile),
           let decoded = try? JSONDecoder().decode([Person].self, from: data) {
            _people = decoded
        }
    }

    func save() {
        lock.lock(); defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(_people) {
            try? data.write(to: AppPaths.peopleFile, options: [.atomic])
        }
    }

    func update(_ person: Person) {
        lock.lock()
        if let i = _people.firstIndex(where: { $0.id == person.id }) { _people[i] = person }
        else { _people.append(person) }
        lock.unlock()
        save()
    }
}
