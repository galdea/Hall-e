import Foundation
import Testing
@testable import HallE

/// A Keychain stand-in that parks every call until the test opens the gate, and
/// records which thread each call arrived on.
///
/// macOS can put an authorization dialog in front of `SecItemCopyMatching` and
/// leave it there for as long as the user ignores it. That is what this backend
/// imitates: when it ever runs on the main thread, the real app stops drawing
/// and stops answering Apple events — the freeze these tests exist to prevent.
final class GatedKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var entries = 0
    private var mainThreadEntries = 0
    /// Bounds a failing run: without this a regression would hang the suite
    /// instead of reporting a failed expectation.
    private let parkLimit: TimeInterval = 5

    var callCount: Int { condition.lock(); defer { condition.unlock() }; return entries }
    var mainThreadCallCount: Int { condition.lock(); defer { condition.unlock() }; return mainThreadEntries }

    private func park() {
        let onMain = Thread.isMainThread
        condition.lock()
        entries += 1
        if onMain { mainThreadEntries += 1 }
        condition.broadcast()
        let deadline = Date().addingTimeInterval(parkLimit)
        while !isOpen, Date() < deadline { condition.wait(until: deadline) }
        condition.unlock()
    }

    /// Waits off the main thread, so the caller's main actor stays free while
    /// the gate is closed.
    func waitForCalls(_ count: Int = 1, timeout: TimeInterval = 5) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                self.condition.lock()
                let deadline = Date().addingTimeInterval(timeout)
                while self.entries < count, Date() < deadline { self.condition.wait(until: deadline) }
                let reached = self.entries >= count
                self.condition.unlock()
                continuation.resume(returning: reached)
            }
        }
    }

    func open() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }

    func value(service: String, account: String) throws -> String? { park(); return nil }
    func store(_ value: String, service: String, account: String) throws { park() }
    func remove(service: String, account: String) -> Bool { park(); return true }
    func contains(service: String, account: String) -> Bool { park(); return false }
}

/// Minimal mutable box, so a `@Sendable` probe can report back.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// An ordinary in-memory keychain, for the ordering and presence assertions.
final class MemoryKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]
    /// Runs on the Keychain queue just before a write commits, so a test can
    /// simulate another window changing the key mid-flight.
    var beforeStore: (@Sendable () -> Void)?

    init(items: [String: String] = [:]) { self.items = items }

    func snapshot() -> [String: String] { lock.withLock { items } }
    func set(_ value: String?, account: String) { lock.withLock { items[account] = value } }

    func value(service: String, account: String) throws -> String? { lock.withLock { items[account] } }

    func store(_ value: String, service: String, account: String) throws {
        beforeStore?()
        lock.withLock { items[account] = value }
    }

    func remove(service: String, account: String) -> Bool {
        lock.withLock { items[account] = nil }
        return true
    }

    func contains(service: String, account: String) -> Bool { lock.withLock { items[account] != nil } }
}

@Suite("Keychain stays off the main actor")
struct KeychainThreadingTests {

    @MainActor @Test func cloudAvailabilityNeverTouchesTheKeychainOnTheMainThread() async {
        let backend = GatedKeychainBackend()
        await KeychainStore.$backendOverride.withValue(backend) {
            async let availability = RecordingCoordinator.cloudAvailability()
            #expect(await backend.waitForCalls(), "the availability check never reached the Keychain")
            // Still on the main actor while the Keychain call is parked: the
            // UI would keep drawing and the app would answer Quit.
            var reachedMainActor = false
            await MainActor.run { reachedMainActor = true }
            #expect(reachedMainActor)
            #expect(backend.mainThreadCallCount == 0)
            backend.open()
            let resolved = await availability
            #expect(!resolved.deepgramConfigured)
            #expect(backend.mainThreadCallCount == 0)
        }
    }

    @MainActor @Test func resolvingTheImportEngineNeverBlocksTheMainThread() async {
        let backend = GatedKeychainBackend()
        await KeychainStore.$backendOverride.withValue(backend) {
            async let engine = AudioImportCenter.liveEngine()
            #expect(await backend.waitForCalls())
            #expect(backend.mainThreadCallCount == 0)
            backend.open()
            _ = await engine
            #expect(backend.mainThreadCallCount == 0)
        }
    }

    @MainActor @Test func buildingAnAIProviderNeverBlocksTheMainThread() async {
        let backend = GatedKeychainBackend()
        var config = LLMProviderConfig()
        config.kind = .anthropic
        config.useAI = true
        config.model = "claude-fixture"
        await KeychainStore.$backendOverride.withValue(backend) {
            async let provider = LLMProviderFactory.makeAsync(config: config)
            #expect(await backend.waitForCalls())
            #expect(backend.mainThreadCallCount == 0)
            backend.open()
            _ = await provider
            #expect(backend.mainThreadCallCount == 0)
        }
    }

    @Test func compareAndWriteShareOneHopOffTheMainThread() async throws {
        let backend = MemoryKeychainBackend(items: ["fixture-account": "old-key"])
        let sawMainThread = Locked(false)
        backend.beforeStore = { if Thread.isMainThread { sawMainThread.value = true } }
        let wrote = try await KeychainStore.$backendOverride.withValue(backend) {
            try await KeychainStore.replaceAsync("new-key", account: "fixture-account", expecting: "old-key")
        }
        #expect(wrote)
        #expect(backend.snapshot()["fixture-account"] == "new-key")
        // Nothing suspends between the compare and the write, and neither runs
        // on the main thread.
        #expect(!sawMainThread.value)
    }

    @Test func replaceRefusesWhenTheStoredSecretChanged() async throws {
        let backend = MemoryKeychainBackend(items: ["fixture-account": "changed-elsewhere"])
        let wrote = try await KeychainStore.$backendOverride.withValue(backend) {
            try await KeychainStore.replaceAsync("new-key", account: "fixture-account", expecting: "old-key")
        }
        #expect(!wrote)
        #expect(backend.snapshot()["fixture-account"] == "changed-elsewhere")
    }

    @Test func replaceWritesWhenNoSecretWasStoredBefore() async throws {
        let backend = MemoryKeychainBackend()
        let wrote = try await KeychainStore.$backendOverride.withValue(backend) {
            try await KeychainStore.replaceAsync("new-key", account: "fixture-account", expecting: nil)
        }
        #expect(wrote)
        #expect(backend.snapshot()["fixture-account"] == "new-key")
    }

    @Test func presenceIsAnsweredWithoutRequestingTheSecret() async {
        let backend = MemoryKeychainBackend(items: ["fixture-account": "stored"])
        let present = await KeychainStore.$backendOverride.withValue(backend) {
            await KeychainStore.existsAsync(account: "fixture-account")
        }
        #expect(present)
    }

    @MainActor @Test func savedKeyVerificationNeverBlocksTheMainThread() async {
        let suite = "KeychainThreading.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Without a receipt the check short-circuits before reaching the Keychain.
        CloudCredentialValidation.recordSuccess(target: .deepgram, key: "fixture-key", defaults: defaults)
        let backend = GatedKeychainBackend()
        await KeychainStore.$backendOverride.withValue(backend) {
            async let verified = CloudCredentialValidation.savedKeyIsVerified(target: .deepgram,
                                                                              defaults: defaults)
            #expect(await backend.waitForCalls())
            #expect(backend.mainThreadCallCount == 0)
            backend.open()
            #expect(!(await verified))
            #expect(backend.mainThreadCallCount == 0)
        }
    }
}
