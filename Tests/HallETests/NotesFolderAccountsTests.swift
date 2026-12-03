import Foundation
import GRDB
import Testing
@testable import HallE

@Suite("Existing notes folder ownership") @MainActor
struct NotesFolderAccountsTests {
    @Test func reconnectingRestoresOnlyOwnersCacheWithoutOverwritingAnotherFolder() throws {
        let library = try AppDatabase(inMemory: true)
        try library.dbQueue.write { db in
            try db.execute(sql: "INSERT INTO vault_document(path,title,contentHash,modifiedAt,body) VALUES (?,?,?,?,?)",
                           arguments: ["notes.md", "Legacy", "synthetic-a", Date(), "Legacy text"])
            let b = VaultDocument(path: "notes.md", title: "Separate", contentHash: "synthetic-b", modifiedAt: Date(),
                                  body: "Separate text", notesFolderKey: "B")
            try b.insert(db)
            try VaultIndex.restorePreviousIndex(in: db, for: "A")
            try VaultIndex.restorePreviousIndex(in: db, for: "A")
            #expect(try VaultDocument.filter(Column("notesFolderKey") == "A").fetchOne(db)?.body == "Legacy text")
            #expect(try VaultDocument.filter(Column("notesFolderKey") == "B").fetchOne(db)?.body == "Separate text")
            #expect(try VaultDocument.fetchCount(db) == 2)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM vault_document") == 1)
        }
    }
    @Test func reservedLocalLibraryRequiresVerifiedEmailOnPackagedService() {
        #expect(AccountAgendaModel.allowsLocalLibraryDestination(nil, verifiedEmail: nil, serviceMatches: false))
        #expect(AccountAgendaModel.allowsLocalLibraryDestination("Owner@Example.test", verifiedEmail: "owner@example.test", serviceMatches: true))
        #expect(!AccountAgendaModel.allowsLocalLibraryDestination("owner@example.test", verifiedEmail: "other@example.test", serviceMatches: true))
        #expect(!AccountAgendaModel.allowsLocalLibraryDestination("owner@example.test", verifiedEmail: nil, serviceMatches: true))
        #expect(!AccountAgendaModel.allowsLocalLibraryDestination("owner@example.test", verifiedEmail: "owner@example.test", serviceMatches: false))
    }
    @Test func migrationRequestCannotSendEmailToAnOldTestService() async throws {
        let name = "notes-destination-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("owner@example.test", forKey: AccountAgendaModel.localLibraryDestinationKey)
        defaults.set(true, forKey: "private-agenda-initialized-v1")
        defaults.set("https://old-staging.example.test", forKey: "private-agenda-origin-v1")
        let client = AccountAgendaModel(preferences: defaults, loadVault: { nil }, saveVault: { _ in },
                                       packagedOrigin: "https://customer.example.test")
        #expect(client.endpoint == "https://customer.example.test")
        #expect(client.email == "owner@example.test" && client.account == nil)
        client.endpoint = "https://old-staging.example.test"
        await #expect(throws: AccountAgendaError.self) { try await client.startEmail() }
        #expect(client.challenge == nil)
        let unavailable = AccountAgendaModel(preferences: defaults, loadVault: { nil },
                                             saveVault: { _ in }, packagedOrigin: nil)
        #expect(unavailable.endpoint.isEmpty && unavailable.account == nil)
    }
    @Test func preservesOriginalBookmarkAndFilesAcrossSignInSwitchAndRetry() throws {
        let name = "notes-folder-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let config = ObsidianVaultConfig(vaultPath: directory.path, bookmarkData: Data([2, 8, 1]))
        try FileManager.default.createDirectory(at: config.rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let note = config.rootURL.appendingPathComponent("Transcript.md")
        let contents = Data("Synthetic transcript".utf8)
        try contents.write(to: note)
        let original = try JSONEncoder().encode(config)
        defaults.set(original, forKey: AppPreferences.obsidianVaultConfigKey)
        let registry = NotesFolderAccounts(defaults: defaults)
        #expect(!registry.canAdopt(for: nil))
        #expect(registry.folder(for: "A") == nil && registry.folder(for: "B") == nil)
        #expect(registry.adopt(for: "A"))
        #expect(registry.folder(for: "A") == config)
        #expect(registry.indexKey(for: "A") != nil && registry.indexKey(for: "B") == nil)
        let restarted = NotesFolderAccounts(defaults: defaults)
        #expect(!restarted.adopt(for: "B"))
        #expect(!restarted.set(config, for: "B"))
        #expect(!restarted.set(ObsidianVaultConfig(vaultPath: config.rootURL.path), for: "B"))
        #expect(!restarted.set(ObsidianVaultConfig(vaultPath: directory.path, subfolderName: "../outside"), for: "A"))
        let second = ObsidianVaultConfig(vaultPath: directory.appendingPathComponent("other-user").path)
        #expect(restarted.set(second, for: "B"))
        #expect(restarted.indexKey(for: "B") != restarted.indexKey(for: "A"))
        #expect(restarted.set(nil, for: "A"))
        #expect(!restarted.adopt(for: "B") && !restarted.set(config, for: "B"))
        #expect(restarted.set(config, for: "A"))
        #expect(restarted.folder(for: "B") == second)
        #expect(defaults.data(forKey: AppPreferences.obsidianVaultConfigKey) == original)
        #expect(try Data(contentsOf: note) == contents)
    }
}
