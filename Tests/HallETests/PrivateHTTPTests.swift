import Testing
import Foundation
@testable import HallE

/// M17 — `URLSession.shared` carries the process-default `URLCache`, so GET
/// response bodies were written to `~/Library/Caches/<bundle id>/`. The
/// Speechmatics transcript fetch is a GET, so whole transcripts landed there,
/// and nothing in the app ever removed them.
@Suite("Provider HTTP never caches responses")
struct PrivateHTTPTests {

    @Test func sharedTransportCachesNothing() {
        let configuration = PrivateHTTP.session.configuration
        #expect(configuration.urlCache == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        // `.shared` is the session this exists to replace.
        #expect(PrivateHTTP.session !== URLSession.shared)
    }

    /// The two transcription providers take a session so tests can inject one;
    /// what matters here is the default a shipped build gets.
    @Test func transcriptionProvidersDefaultToTheNonCachingTransport() {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let speechmatics = SpeechmaticsTranscriptionProvider(configuration: .init(region: .us1),
                                                             rawResponseDirectory: directory,
                                                             duration: 60)
        let deepgram = DeepgramTranscriptionProvider(configuration: .init(),
                                                     rawResponseDirectory: directory,
                                                     duration: 60)
        #expect(speechmatics.session === PrivateHTTP.session)
        #expect(deepgram.session === PrivateHTTP.session)
    }

    /// Every client that can carry meeting content, calendar bodies, prompts or
    /// an OAuth exchange. Listed by name rather than scanning the whole target
    /// so an unrelated new file in another branch is not failed by this test.
    @Test func namedNetworkClientsDoNotUseTheSharedSession() throws {
        let sources = Self.repositoryRoot.appendingPathComponent("Sources/HallE")
        let files = [
            "Transcription/SpeechmaticsTranscriptionProvider.swift",
            "Transcription/DeepgramTranscriptionProvider.swift",
            "Transcription/DeepgramCreditMonitor.swift",
            "Google/GoogleCalendarAPI.swift",
            "Google/GoogleOAuthClient.swift",
            "AI/AnthropicProvider.swift",
            "AI/OpenAICompatibleProvider.swift",
        ]
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains("URLSession.shared"), "\(file) still uses the caching shared session")
        }
    }

    /// Entries earlier builds left on disk. `URLCache` has no host-scoped
    /// removal, so the purge takes the whole of this app's own cache.
    @Test func purgeEmptiesAnExistingOnDiskCache() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("halle-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // No memory capacity, so anything read back afterwards came from disk.
        let cache = URLCache(memoryCapacity: 0, diskCapacity: 5 * 1024 * 1024, directory: directory)
        let request = URLRequest(url: URL(string: "https://us1.asr.api.speechmatics.com/v2/jobs/1/transcript")!)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                       httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        let body = Data(repeating: UInt8(ascii: "x"), count: 64 * 1024)
        cache.storeCachedResponse(CachedURLResponse(response: response, data: body), for: request)

        try await Self.waitUntil { cache.cachedResponse(for: request) != nil }
        #expect(cache.cachedResponse(for: request) != nil, "the cache never accepted the entry; the purge is untested")

        PrivateHTTP.purgeSharedResponseCache(cache)

        try await Self.waitUntil { cache.cachedResponse(for: request) == nil }
        #expect(cache.cachedResponse(for: request) == nil)
    }

    // MARK: - Helpers

    static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// `URLCache` writes and removes on its own queue, so both sides are polled
    /// rather than assumed immediate.
    static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
