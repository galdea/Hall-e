import Foundation
import Security

/// Everything Imba-Context needs from the system keychain, behind a protocol so tests
/// can inject a slow or scripted backend without touching the login keychain.
///
/// Implementations are synchronous and may block for a long time: macOS can put
/// an authorization dialog in front of `SecItemCopyMatching` when a secret's ACL
/// no longer matches the running binary (an ad-hoc rebuild changes the
/// designated requirement). Nothing on the main actor may call them directly.
protocol KeychainBackend: Sendable {
    func value(service: String, account: String) throws -> String?
    func store(_ value: String, service: String, account: String) throws
    func remove(service: String, account: String) -> Bool
    /// Presence only. Never requests the secret's data, so macOS does not ask
    /// the user to authorize access.
    func contains(service: String, account: String) -> Bool
}

/// Thin wrapper over the login keychain (kSecClassGenericPassword).
/// Used for Google refresh tokens and LLM API keys. Never logs values.
///
/// Deliberately uses the file-based login keychain (no kSecUseDataProtectionKeychain)
/// so a self-signed app without Apple-issued entitlements can store items whose
/// ACL is keyed on our stable designated requirement.
///
/// ## Threading
/// A secret read can wait on a macOS authorization dialog for as long as the
/// user ignores it. When that happens on the main actor the whole app freezes —
/// it stops drawing and stops answering Apple events, including Quit. Callers
/// that can be reached from the main actor or a view must therefore use the
/// `…Async` API, which runs the blocking call on a private serial queue (not a
/// cooperative-pool thread, which blocking would starve).
enum KeychainStore {
    static let service = service(isStaging: AppPaths.isStaging)

    /// Staging and production keep their secrets under different Keychain services.
    static func service(isStaging: Bool) -> String { AppPaths.bundleID(isStaging: isStaging) }

    enum KeychainError: Error, LocalizedError {
        case unexpectedStatus(OSStatus)
        case invalidUTF8

        var errorDescription: String? {
            switch self {
            case .unexpectedStatus(let s):
                let msg = SecCopyErrorMessageString(s, nil) as String? ?? "OSStatus \(s)"
                return "Keychain error: \(msg)"
            case .invalidUTF8: return "The saved Keychain item is not valid UTF-8."
            }
        }
    }

    // MARK: - Test seam

    /// Installed by tests for the duration of a closure, like
    /// `PublicUICopy.languageOverride`, so parallel suites never see each
    /// other's backend. Task-locals are not inherited by detached work, so
    /// every async entry point resolves the backend *before* leaving the
    /// caller's task.
    @TaskLocal static var backendOverride: (any KeychainBackend)?

    static var backend: any KeychainBackend { backendOverride ?? SystemKeychainBackend() }

    /// The private queue the blocking calls run on. Serial, so two Keychain
    /// authorization dialogs are never requested at once, and separate from the
    /// Swift concurrency pool, which a blocking syscall would starve.
    private static let queue = DispatchQueue(label: "cl.gabriel.hall-e.keychain", qos: .userInitiated)

    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    // MARK: - Presence cache

    /// Caches *whether* an account has an item — never the secret itself. The
    /// presence query returns no data, so it cannot prompt; the cache exists so
    /// a view that re-renders does not re-enter the Keychain on every pass.
    /// Every write and delete through this type updates it, so Imba-Context's own
    /// changes are always reflected. A secret removed by another app (Keychain
    /// Access) is picked up at the next launch or `invalidatePresenceCache()`.
    private static let presence = PresenceCache()

    final class PresenceCache: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Bool] = [:]

        func read(_ key: String) -> Bool? { lock.withLock { values[key] } }
        func write(_ key: String, _ value: Bool) { lock.withLock { values[key] = value } }
        func removeAll() { lock.withLock { values.removeAll() } }
    }

    /// Drops every cached presence answer. Called after a write or delete, and
    /// available to tests and to anything that knows the keychain changed
    /// outside Imba-Context.
    static func invalidatePresenceCache() { presence.removeAll() }

    // MARK: - Synchronous API (callers must be off the main actor)

    /// Store (or replace) a secret for `account`.
    static func set(_ value: String, account: String) throws {
        let overridden = backendOverride != nil
        try backend.store(value, service: service, account: account)
        if !overridden { presence.write(account, true) }
    }

    /// Retrieve a secret, or nil if absent.
    static func get(account: String) -> String? {
        try? getThrowing(account: account)
    }

    /// Retrieve a secret, distinguishing an absent item from a denied or failed read.
    static func getThrowing(account: String) throws -> String? {
        try backend.value(service: service, account: account)
    }

    static func exists(account: String) -> Bool {
        if backendOverride == nil, let cached = presence.read(account) { return cached }
        let found = backend.contains(service: service, account: account)
        if backendOverride == nil { presence.write(account, found) }
        return found
    }

    @discardableResult
    static func delete(account: String) -> Bool {
        let overridden = backendOverride != nil
        let removed = backend.remove(service: service, account: account)
        if removed, !overridden { presence.write(account, false) }
        return removed
    }

    // MARK: - Async API (safe from the main actor)

    /// Keychain operations can wait for user authorization. Keep them off the UI actor.
    static func getAsync(account: String) async throws -> String? {
        let backend = self.backend, service = self.service
        return try await offMain { try backend.value(service: service, account: account) }
    }

    /// `get` without the throwing variant's distinction, for callers that treat
    /// a failed read as "no key" exactly as the synchronous `get` does.
    static func valueAsync(account: String) async -> String? {
        try? await getAsync(account: account)
    }

    static func setAsync(_ value: String, account: String) async throws {
        let backend = self.backend, service = self.service, cache = cacheIfLive()
        // The cache is updated inside the queue block, so a presence query that
        // started earlier cannot land its older answer after this write.
        try await offMain {
            try backend.store(value, service: service, account: account)
            cache?.write(account, true)
        }
    }

    @discardableResult
    static func deleteAsync(account: String) async -> Bool {
        let backend = self.backend, service = self.service, cache = cacheIfLive()
        return await offMain {
            let removed = backend.remove(service: service, account: account)
            if removed { cache?.write(account, false) }
            return removed
        }
    }

    /// Presence without reading the secret, off the main thread.
    ///
    /// `cached` answers from the warm cache, which is what a view that
    /// re-renders wants. Transcription routing passes `false`: a key removed in
    /// Keychain Access must not keep Imba-Context routing to a provider it can no
    /// longer use until the next launch.
    static func existsAsync(account: String, cached: Bool = true) async -> Bool {
        let cache = cacheIfLive()
        if cached, let hit = cache?.read(account) { return hit }
        let backend = self.backend, service = self.service
        return await offMain {
            let found = backend.contains(service: service, account: account)
            cache?.write(account, found)
            return found
        }
    }

    /// The cache, or nil when a test backend is installed — a fake's answers
    /// must never leak into the process-wide cache or into another suite.
    private static func cacheIfLive() -> PresenceCache? {
        backendOverride == nil ? presence : nil
    }

    /// Re-read and write in a single hop on the Keychain queue. Returns false,
    /// writing nothing, when the stored value no longer equals `expecting`.
    ///
    /// Compare and write must not be split across two `await`s: another window
    /// could remove the key in between, and the write would resurrect it.
    static func replaceAsync(_ value: String, account: String, expecting: String?) async throws -> Bool {
        let backend = self.backend, service = self.service, cache = cacheIfLive()
        return try await offMain { () -> Bool in
            let current = try? backend.value(service: service, account: account)
            guard current == expecting else { return false }
            try backend.store(value, service: service, account: account)
            cache?.write(account, true)
            return true
        }
    }

    // MARK: - Account key conventions

    static func googleRefreshAccount(email: String) -> String { "google-refresh:\(email)" }
    static func llmKeyAccount(providerKind: String, host: String) -> String { "\(providerKind)#\(host)" }
    static let deepgramTranscriptionAccount = "deepgram#prerecorded-transcription"
    /// A second Deepgram account, used only after the primary reports no credit.
    /// It is a different account with independent credit, not a second key on the
    /// same one, so it survives the primary's free grant being used up.
    static let deepgramFallbackTranscriptionAccount = "deepgram#prerecorded-transcription-fallback"
    static let speechmaticsTranscriptionAccount = "speechmatics#batch-transcription"
    static let elevenLabsTranscriptionAccount = "elevenlabs#scribe-transcription"
}

/// The real login-keychain implementation.
struct SystemKeychainBackend: KeychainBackend {
    func value(service: String, account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainStore.KeychainError.unexpectedStatus(status) }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw KeychainStore.KeychainError.invalidUTF8
        }
        return value
    }

    func store(_ value: String, service: String, account: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainStore.KeychainError.unexpectedStatus(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainStore.KeychainError.unexpectedStatus(status)
        }
    }

    func remove(service: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    func contains(service: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }
}
