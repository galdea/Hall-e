import Foundation
import Testing
@testable import HallE

/// M23: the transcript reader asked `TranscriptStore` for the transcript in
/// four places per render, and `query` is `@State` on its search field, so
/// every keystroke re-read and re-decoded transcript.json four more times —
/// on a file that is ~210 KB at the median and 2.6 MB at the largest in the
/// owner's library.
///
/// What is pinned here is the read count, because that is the defect. The
/// cache must also never be allowed to answer with something the file no
/// longer says, so the invalidation cases are pinned beside it.
@Suite struct TranscriptReadCacheTests {

    @MainActor @Test func repeatedReadsOfAnUnchangedTranscriptDecodeItOnce() throws {
        let box = try Box()
        defer { box.cleanUp() }
        try box.writeTranscript("Buenos días")

        let first = try #require(box.load())
        for _ in 0..<20 { _ = box.load() }

        #expect(first.text.contains("Buenos días"))
        // One read for twenty renders. Before the cache this was eighty.
        #expect(box.reads == 1)
    }

    /// The derived values are what the view actually renders, so deriving them
    /// once is half the fix: `speakerLabeledText` rebuilds the whole string
    /// from every segment, and the search filter wants it already split.
    @MainActor @Test func theCachedValueCarriesTheDerivedTextAndMetadata() throws {
        let box = try Box()
        defer { box.cleanUp() }
        try box.writeTranscript("Buenos días", provider: "deepgram")

        let loaded = try #require(box.load())

        #expect(loaded.text.contains("Buenos días"))
        #expect(loaded.lines == loaded.text.components(separatedBy: .newlines))
        #expect(loaded.providerMetadata?.provider == "deepgram")
        #expect(box.reads == 1)
    }

    /// A transcript is rewritten in place while transcription progresses and
    /// again on re-transcription, under the same path and the same session id.
    /// Serving the old text there would be worse than the re-reads.
    @MainActor @Test func rewritingTheTranscriptIsPickedUpOnTheNextRead() throws {
        let box = try Box()
        defer { box.cleanUp() }
        try box.writeTranscript("Primera parte")
        #expect(try #require(box.load()).text.contains("Primera parte"))

        try box.writeTranscript("Primera parte y la segunda")

        let reloaded = try #require(box.load())
        #expect(reloaded.text.contains("y la segunda"))
        #expect(box.reads == 2)
    }

    /// Same size, so only the modification date distinguishes the two. A cache
    /// keyed on size alone would hand back the first text here.
    @MainActor @Test func aRewriteOfTheSameLengthIsStillPickedUp() throws {
        let box = try Box()
        defer { box.cleanUp() }
        try box.writeTranscript("AAAA")
        #expect(try #require(box.load()).text.contains("AAAA"))

        try box.writeTranscript("BBBB", modified: Date().addingTimeInterval(5))

        #expect(try #require(box.load()).text.contains("BBBB"))
        #expect(box.reads == 2)
    }

    /// A deleted recording must read as absent rather than as whatever was
    /// last in memory, and must not be answered from the cache afterwards.
    @MainActor @Test func aRemovedTranscriptIsReportedMissingAndForgotten() throws {
        let box = try Box()
        defer { box.cleanUp() }
        try box.writeTranscript("Buenos días")
        #expect(box.load() != nil)

        try FileManager.default.removeItem(at: box.transcriptURL)

        #expect(box.load() == nil)
        #expect(box.load() == nil)
        // The missing file is settled by its absence, not by another decode.
        #expect(box.reads == 1)
    }

    /// A session with no transcript at all must not decode anything, which is
    /// what keeps the empty state cheap.
    @MainActor @Test func aSessionWithNoTranscriptNeverReachesTheDecoder() throws {
        let box = try Box()
        defer { box.cleanUp() }

        #expect(box.load() == nil)
        #expect(box.reads == 0)
    }

    /// Two sessions in a row are both held, so moving between recordings does
    /// not re-read the one just left.
    @MainActor @Test func aSecondSessionDoesNotEvictTheFirst() throws {
        let box = try Box()
        defer { box.cleanUp() }
        try box.writeTranscript("Primera")
        let other = try box.secondSession(text: "Segunda")

        _ = box.load()
        _ = box.load(other)
        _ = box.load()
        _ = box.load(other)

        #expect(box.reads == 2)
    }

    // MARK: - Fixture

    /// A temporary recordings root plus a counting loader, so no test here
    /// reads or writes the installed library.
    @MainActor private final class Box {
        let url: URL
        private(set) var reads = 0
        private var session: RecordingSession

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("halle-transcript-cache-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            session = Self.session(folder: "Unclassified/first")
            try FileManager.default.createDirectory(at: session.folderURL(in: url),
                                                    withIntermediateDirectories: true)
            TranscriptReadCache.removeAll()
            TranscriptReadCache.loader = { [weak self] session, root in
                self?.reads += 1
                return TranscriptStore.load(session, in: root)
            }
        }

        func cleanUp() {
            TranscriptReadCache.loader = { TranscriptStore.load($0, in: $1) }
            TranscriptReadCache.removeAll()
            try? FileManager.default.removeItem(at: url)
        }

        var transcriptURL: URL { session.transcriptFileURL(in: url) }

        func load(_ session: RecordingSession? = nil) -> LoadedTranscript? {
            TranscriptReadCache.load(session ?? self.session, in: url)
        }

        /// `modified` forces the timestamp rather than sleeping for one, so a
        /// same-length rewrite is still a different file.
        func writeTranscript(_ text: String, provider: String? = nil,
                             modified: Date? = nil, into target: RecordingSession? = nil) throws {
            let target = target ?? session
            var transcript = Transcript(
                sessionID: target.id, localeUsed: "es-419",
                segments: [.init(start: 0, duration: 4, text: text, track: "mic", speaker: 0)],
                status: .completed, source: "test")
            if let provider {
                transcript.providerMetadata = .init(provider: provider, model: "test",
                                                    createdAt: Date(), audioSHA256: "d0",
                                                    optionsFingerprint: "f0")
            }
            let file = target.transcriptFileURL(in: url)
            try JSONEncoder().encode(transcript).write(to: file, options: [.atomic])
            if let modified {
                try FileManager.default.setAttributes([.modificationDate: modified],
                                                      ofItemAtPath: file.path)
            }
        }

        func secondSession(text: String) throws -> RecordingSession {
            let other = Self.session(folder: "Unclassified/second")
            try FileManager.default.createDirectory(at: other.folderURL(in: url),
                                                    withIntermediateDirectories: true)
            try writeTranscript(text, into: other)
            return other
        }

        private static func session(folder: String) -> RecordingSession {
            let start = Date(timeIntervalSince1970: 1_764_000_000)
            let event = UnifiedEvent(dedupKey: "local:\(UUID().uuidString)", title: "Reunión",
                                     startTs: start, endTs: start.addingTimeInterval(3600),
                                     isAllDay: false, status: "confirmed",
                                     effectiveResponse: nil, meetingURL: nil, location: nil,
                                     descriptionText: nil, htmlLink: nil, organizerEmail: nil,
                                     attendeesJSON: nil, iCalUID: nil,
                                     winnerAccountEmail: "owner@example.com", projectId: nil,
                                     projectConfidence: nil, sourcesJSON: "[]")
            var session = RecordingSession(event: event, notePath: nil,
                                           sourceKind: .manual, startedAt: start)
            session.folderPath = folder
            session.endedAt = start.addingTimeInterval(600)
            session.state = .completed
            session.transcriptStatus = .completed
            return session
        }
    }
}
