import Testing
import Foundation
@testable import HallE

/// `AliasStore` is read from GRDB's writer queue and from
/// `ProjectIntelligenceService`'s actor while the main actor edits it, so every
/// read has to take the lock and take the whole array at once.
@Suite("Directory store snapshots")
struct DirectoryStoreSnapshotTests {
    private func makeStore(_ projects: [Project]) throws -> (AliasStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-aliases-\(UUID().uuidString).json")
        try JSONEncoder().encode(projects).write(to: url)
        return (AliasStore(fileURL: url, seed: []), url)
    }

    private func project(_ id: String) -> Project {
        Project(id: id, name: id.capitalized, aliases: [ProjectAlias(id.capitalized, .projectName, .strong)])
    }

    @Test func classificationFoldsPeopleAliasesIntoTheGivenDirectory() {
        let directory = [project("atlas"), project("studio")]
        let person = Person(id: "p1", name: "Mara Ruiz", emails: ["mara@example.test"],
                            phones: [], projectIds: ["atlas"], notes: nil, isArchived: false)
        let folded = AliasStore.classificationProjects(in: directory, people: [person])

        #expect(folded.map(\.id) == ["atlas", "studio"])
        let atlas = folded.first { $0.id == "atlas" }!
        #expect(atlas.aliases.contains { $0.kind == .email && $0.text == "mara@example.test" })
        #expect(atlas.aliases.contains { $0.kind == .personName && $0.text == "Mara Ruiz" })
        #expect(folded.first { $0.id == "studio" }!.aliases.allSatisfy { $0.kind == .projectName })
    }

    @Test func archivedPeopleContributeNoAliases() {
        let directory = [project("atlas")]
        let archived = Person(id: "p1", name: "Old Contact", emails: ["old@example.test"],
                              phones: [], projectIds: ["atlas"], notes: nil, isArchived: true)
        let folded = AliasStore.classificationProjects(in: directory, people: [archived])
        #expect(folded.first!.aliases.allSatisfy { $0.kind == .projectName })
    }

    /// A person tagged to a project that is not in this snapshot used to be
    /// harmless, but the second pass force-unwrapped `byId[p.id]`, so anything
    /// that reached the two passes with different directories crashed.
    @Test func projectsMissingFromTheFoldAreReturnedUnchanged() {
        let directory = [project("atlas")]
        let person = Person(id: "p1", name: "Mara Ruiz", emails: ["mara@example.test"],
                            phones: [], projectIds: ["ghost"], notes: nil, isArchived: false)
        let folded = AliasStore.classificationProjects(in: directory, people: [person])
        #expect(folded.map(\.id) == ["atlas"])
        #expect(folded.first!.aliases.allSatisfy { $0.kind == .projectName })
    }

    @Test func instanceClassificationUsesTheCurrentDirectory() throws {
        let (store, url) = try makeStore([project("atlas")])
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try store.createProject(named: "Northwind")
        let ids = Set(store.classificationProjects(people: []).map(\.id))
        #expect(ids == ["atlas", "northwind"])
    }

    /// Guards the locked reads. Before them this was a genuine use-after-free
    /// window, not a stale read: it fails by tripping the sanitizer or crashing
    /// the process rather than by a failed expectation, so it is a regression
    /// guard, not a red-then-green reproduction.
    @Test func concurrentReloadsAndReadsStayConsistent() async throws {
        let (store, url) = try makeStore([project("atlas"), project("studio")])
        defer { try? FileManager.default.removeItem(at: url) }
        let other = [project("atlas"), project("studio"), project("northwind")]
        let otherURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-aliases-\(UUID().uuidString).json")
        try JSONEncoder().encode(other).write(to: otherURL)
        defer { try? FileManager.default.removeItem(at: otherURL) }
        let original = try Data(contentsOf: url)
        let swapped = try Data(contentsOf: otherURL)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<400 {
                    try? (i.isMultiple(of: 2) ? swapped : original).write(to: url, options: [.atomic])
                    store.reload()
                }
            }
            for _ in 0..<2 {
                group.addTask {
                    for _ in 0..<400 {
                        let snapshot = store.projects
                        #expect(snapshot.count == 2 || snapshot.count == 3)
                        #expect(Set(snapshot.map(\.id)).count == snapshot.count)
                        let folded = store.classificationProjects(people: [])
                        #expect(folded.count == 2 || folded.count == 3)
                    }
                }
            }
        }
    }
}
