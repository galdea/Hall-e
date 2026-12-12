import Foundation
import CryptoKit
import Observation

/// User's notes-folder settings. App Store builds require a selected-folder
/// security-scoped bookmark; direct builds retain their path fallback.
struct ObsidianVaultConfig: Codable, Equatable {
    var vaultPath: String
    var bookmarkData: Data?
    var subfolderName: String = "Imba-Context"
    var resolvedVaultName: String?

    @MainActor static func load() -> ObsidianVaultConfig? {
        NotesFolderAccounts.shared.folder(for: AccountAgendaModel.shared.partition)
    }

    @MainActor @discardableResult func save() -> Bool {
        NotesFolderAccounts.shared.set(self, for: AccountAgendaModel.shared.partition,
                                       canReconnectLegacy: AccountAgendaModel.shared.allowsLocalLibraryAdoption)
    }

    /// Forgets the extra notes folder. Files already written there stay put;
    /// Imba-Context simply stops adding to them.
    @MainActor static func clear() {
        _ = NotesFolderAccounts.shared.set(nil, for: AccountAgendaModel.shared.partition)
    }

    /// The Imba-Context root inside the vault (…/AgentBrain/Imba-Context).
    var rootURL: URL {
        URL(fileURLWithPath: vaultPath, isDirectory: true)
            .appendingPathComponent(subfolderName, isDirectory: true)
    }
}

/// Keeps each user's folder selection and its security-scoped bookmark on this Mac.
/// The original preference remains available for rollback. A separate receipt prevents a second claim.
@MainActor @Observable final class NotesFolderAccounts {
    static let shared = NotesFolderAccounts(defaults: .standard)
    private let defaults: UserDefaults
    private let key = "accountNotesFolders.v1"
    private(set) var revision = 0
    private struct Settings: Codable {
        var folders: [String: ObsidianVaultConfig] = [:]
        var legacyOwner: String?
    }

    init(defaults: UserDefaults) { self.defaults = defaults }

    private var settings: Settings? {
        guard let data = defaults.data(forKey: key) else { return Settings() }
        return try? JSONDecoder().decode(Settings.self, from: data)
    }

    private var legacy: ObsidianVaultConfig? {
        guard let data = defaults.data(forKey: AppPreferences.obsidianVaultConfigKey) else { return nil }
        return try? JSONDecoder().decode(ObsidianVaultConfig.self, from: data)
    }

    func folder(for owner: String?) -> ObsidianVaultConfig? {
        _ = revision
        guard let owner else { return nil }
        return settings?.folders[owner]
    }

    func canAdopt(for owner: String?) -> Bool {
        _ = revision
        guard let owner, let settings else { return false }
        return settings.legacyOwner == nil && settings.folders[owner] == nil && legacy != nil
    }

    func adopt(for owner: String?) -> Bool {
        guard canAdopt(for: owner), let config = legacy else { return false }
        return set(config, for: owner)
    }

    @discardableResult func set(_ config: ObsidianVaultConfig?, for owner: String?, canReconnectLegacy: Bool = true) -> Bool {
        guard let owner, var next = settings else { return false }
        if let config {
            let root = config.rootURL.standardizedFileURL.resolvingSymlinksInPath().path
            let base = URL(fileURLWithPath: config.vaultPath).standardizedFileURL.resolvingSymlinksInPath().path
            guard !config.subfolderName.isEmpty, root.hasPrefix(base + "/") else { return false }
            func overlaps(_ other: ObsidianVaultConfig) -> Bool {
                let path = other.rootURL.standardizedFileURL.resolvingSymlinksInPath().path
                return path == root || path.hasPrefix(root + "/") || root.hasPrefix(path + "/")
            }
            guard !next.folders.contains(where: { $0.key != owner && overlaps($0.value) }) else { return false }
            if let legacy, overlaps(legacy) {
                guard canReconnectLegacy else { return false }
                guard next.legacyOwner == owner || (next.legacyOwner == nil &&
                    root == legacy.rootURL.standardizedFileURL.resolvingSymlinksInPath().path) else { return false }
                if next.legacyOwner == nil { next.legacyOwner = owner }
            }
        }
        next.folders[owner] = config
        guard let data = try? JSONEncoder().encode(next) else { return false }
        defaults.set(data, forKey: key)
        revision += 1
        return true
    }

    func indexKey(for owner: String?) -> String? {
        guard let owner, let folder = folder(for: owner) else { return nil }
        let source = owner + "\u{0}" + folder.rootURL.standardizedFileURL.path
        return SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func ownsPreviousIndex(_ owner: String?) -> Bool {
        guard let owner, let config = folder(for: owner), settings?.legacyOwner == owner else { return false }
        return config.rootURL.standardizedFileURL == legacy?.rootURL.standardizedFileURL
    }

    static var currentIndexKey: String? {
        shared.indexKey(for: AccountAgendaModel.shared.partition)
    }
}
