import Foundation

/// A decoded transcript together with the values a reader derives from it, so
/// the derivation is paid for once as well as the read.
struct LoadedTranscript {
    /// `Transcript.speakerLabeledText`, built once.
    var text: String
    /// `text` already split on newlines, which is what a search filter wants.
    var lines: [String]
    /// The decoded segments, so a Markdown export can group turns by speaker
    /// without paying for a second read and decode of `transcript.json`.
    var segments: [TranscriptSegment]
    var providerMetadata: TranscriptProviderMetadata?

    init(_ transcript: Transcript) {
        text = transcript.speakerLabeledText
        lines = text.components(separatedBy: .newlines)
        segments = transcript.segments
        providerMetadata = transcript.providerMetadata
    }
}

/// Reads `transcript.json` once and keeps the result only while the file on
/// disk is unchanged.
///
/// `TranscriptStore.load` reads and decodes the whole file every call, and a
/// SwiftUI body that asks for the transcript in several places pays for it
/// several times per render — including on every keystroke in a search field,
/// where the median transcript in the owner's library is ~210 KB and the
/// largest is ~2.6 MB.
///
/// A transcript is rewritten while transcription progresses and again on
/// re-transcription, under the same path, so the cache must not be keyed by
/// session alone. The modification date and the size together are the key: a
/// rewrite changes at least one of them, and a miss only costs the read that
/// would have happened anyway. Nothing here is a source of truth — a cleared
/// cache is always safe, and a vanished file is reported as missing rather
/// than served from memory.
@MainActor
enum TranscriptReadCache {
    private struct Stamp: Equatable {
        var path: String
        var modified: Date
        var size: Int
    }

    private struct Entry {
        var stamp: Stamp
        var value: LoadedTranscript
    }

    /// Transcripts are read one open session at a time; a few entries cover
    /// moving between them without holding several megabytes for a library.
    private static let limit = 3
    private static var entries: [Entry] = []

    /// The read itself, replaceable so a test can count how often it happens.
    static var loader: (RecordingSession, URL) -> Transcript? = { TranscriptStore.load($0, in: $1) }

    /// Returns a cached value immediately when `transcript.json` has not
    /// changed on disk, without decoding on the calling thread.
    static func cached(_ session: RecordingSession,
                       in recordingsRoot: URL = AppPaths.recordingsDir) -> LoadedTranscript? {
        let file = session.transcriptFileURL(in: recordingsRoot)
        guard let stamp = stamp(of: file) else {
            entries.removeAll { $0.stamp.path == file.path }
            return nil
        }
        return entries.last(where: { $0.stamp == stamp })?.value
    }

    /// Reads and decodes `transcript.json` off the main actor on a cache miss,
    /// so opening a large transcript never stalls typing or scrolling (M23).
    static func loadAsync(_ session: RecordingSession,
                          in recordingsRoot: URL = AppPaths.recordingsDir) async -> LoadedTranscript? {
        let file = session.transcriptFileURL(in: recordingsRoot)
        guard let stamp = stamp(of: file) else {
            entries.removeAll { $0.stamp.path == file.path }
            return nil
        }
        if let hit = entries.last(where: { $0.stamp == stamp }) { return hit.value }
        let readLoader = loader
        let value = await Task.detached(priority: .userInitiated) { () -> LoadedTranscript? in
            guard let transcript = readLoader(session, recordingsRoot) else { return nil }
            return LoadedTranscript(transcript)
        }.value
        guard !Task.isCancelled, let value else { return nil }
        // Only cache if the file did not change again while decoding.
        if Self.stamp(of: file) == stamp {
            entries.removeAll { $0.stamp.path == stamp.path }
            entries.append(Entry(stamp: stamp, value: value))
            if entries.count > limit { entries.removeFirst(entries.count - limit) }
        }
        return value
    }

    /// `recordingsRoot` mirrors `TranscriptStore.load(_:in:)`, so a test reads
    /// a temporary library rather than the installed one.
    static func load(_ session: RecordingSession,
                     in recordingsRoot: URL = AppPaths.recordingsDir) -> LoadedTranscript? {
        let file = session.transcriptFileURL(in: recordingsRoot)
        guard let stamp = stamp(of: file) else {
            // No file: whatever was cached for this path no longer describes it.
            entries.removeAll { $0.stamp.path == file.path }
            return nil
        }
        if let hit = entries.last(where: { $0.stamp == stamp }) { return hit.value }
        entries.removeAll { $0.stamp.path == stamp.path }
        guard let transcript = loader(session, recordingsRoot) else { return nil }
        let value = LoadedTranscript(transcript)
        entries.append(Entry(stamp: stamp, value: value))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        return value
    }

    /// Forgets everything held. Used by the tests; also correct to call at any
    /// time, since the cache only ever mirrors what is on disk.
    static func removeAll() {
        entries.removeAll()
    }

    private static func stamp(of file: URL) -> Stamp? {
        // FileManager rather than URL resource values: a URL caches what it has
        // already been asked for, which is the opposite of what is needed here.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? Int else { return nil }
        return Stamp(path: file.path, modified: modified, size: size)
    }
}
