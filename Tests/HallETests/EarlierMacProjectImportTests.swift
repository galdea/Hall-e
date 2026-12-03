import Foundation
import Testing
@testable import HallE

@Suite struct EarlierMacProjectImportTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source: URL
        let directFile: URL
        let store: AliasStore

        init(source: [Project], direct: [Project] = []) throws {
            self.source = root.appendingPathComponent("old")
            try FileManager.default.createDirectory(at: self.source, withIntermediateDirectories: true)
            try JSONEncoder().encode(source).write(to: self.source.appendingPathComponent("aliases.json"))
            directFile = root.appendingPathComponent("aliases.json")
            store = AliasStore(fileURL: directFile, seed: direct)
            store.selectEarlierOwner("owner-a", expires: .distantFuture)
        }
        func clean() { try? FileManager.default.removeItem(at: root) }
    }

    private func project(_ id: String, _ name: String, _ historical: String) -> Project {
        Project(id: id, name: name, aliases: [ProjectAlias(historical, .projectName, .strong), ProjectAlias("signal", .keyword, .weak)], isArchived: true)
    }

    @Test func recoveryIsAdditiveOwnerScopedAndReplayable() throws {
        let earlier = project("design", "Design", "Studio")
        let f = try Fixture(source: [earlier])
        defer { f.clean() }
        let sourceFile = f.source.appendingPathComponent("aliases.json")
        let original = try Data(contentsOf: sourceFile)
        let base = try Data(contentsOf: f.directFile)
        let plan = try f.store.reviewEarlierProjects(profile: f.source, owner: "owner-a")
        #expect(plan.projects == [earlier])
        try f.store.adoptEarlierProjects(plan, profile: f.source)
        try f.store.adoptEarlierProjects(plan, profile: f.source)
        #expect(f.store.projects == [earlier])
        #expect(f.store.projectID(for: "Studio") == earlier.id)
        var revised = earlier
        revised.name = "New Studio"
        try f.store.updateThrowing(revised)
        #expect(f.store.projectID(for: "Design") == earlier.id)
        f.store.selectEarlierOwner("owner-b", expires: .distantFuture)
        #expect(f.store.projects.isEmpty)
        #expect(try f.store.reviewEarlierProjects(profile: f.source, owner: "owner-b").projects.isEmpty)
        #expect(throws: EarlierMacProjects.Failure.self) { try f.store.adoptEarlierProjects(plan, profile: f.source) }
        #expect(throws: EarlierMacProjects.Failure.self) { try f.store.updateThrowing(revised) }
        #expect(try Data(contentsOf: sourceFile) == original)
        #expect(try Data(contentsOf: f.directFile) == base)
        let fresh = AliasStore(fileURL: f.directFile, seed: [])
        #expect(fresh.projects.isEmpty)
        fresh.selectEarlierOwner("owner-a", expires: .distantPast)
        #expect(fresh.projects.isEmpty)
        fresh.selectEarlierOwner("owner-a", expires: .distantFuture)
        #expect(fresh.projectID(for: "New Studio") == earlier.id)
    }

    @Test func collisionsAndAmbiguousSourcesPreserveAttachments() throws {
        let current = project("prod", "Production", "Product Planning")
        let candidate = project("safety", "Safety", "Old Safety")
        let f = try Fixture(source: [current, project("other-id", "Pródúction", "Other"),
                                     project("planning", "Planning", "prod"), project("unsafe", "../Bad", "No"),
                                     project("one", "Shared", "One"), project("two", "shared", "Two"), candidate], direct: [current])
        defer { f.clean() }
        let review = try f.store.reviewEarlierProjects(profile: f.source, owner: "owner-a")
        #expect(review.projects == [candidate])
        #expect(review.conflicts == 5)
        try f.store.adoptEarlierProjects(review, profile: f.source)
        #expect(f.store.projects == [current, candidate])
    }

    @Test func reviewCannotAdoptAfterExternalEditsOrCorruption() throws {
        let first = project("earlier", "Earlier", "Archive")
        let f = try Fixture(source: [first])
        defer { f.clean() }
        let review = try f.store.reviewEarlierProjects(profile: f.source, owner: "owner-a")
        let collision = project("other", "Archive", "Other Archive")
        try JSONEncoder().encode([collision]).write(to: f.directFile, options: .atomic)
        #expect(throws: EarlierMacProjects.Failure.self) { try f.store.adoptEarlierProjects(review, profile: f.source) }
        try JSONEncoder().encode([Project]()).write(to: f.directFile, options: .atomic)
        try Data("broken".utf8).write(to: f.root.appendingPathComponent("earlier-project-claims.json"))
        #expect(throws: (any Error).self) { try f.store.adoptEarlierProjects(review, profile: f.source) }
        #expect(throws: (any Error).self) { try f.store.updateThrowing(first) }
        #expect(f.store.projects.isEmpty)
    }
}
