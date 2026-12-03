import Foundation
import Testing
@testable import HallE

@Suite("Mac transcript archive format")
struct MacTranscriptArchiveTests {
    @Test func boundedUTF8PartsRestoreExactSegmentsWordsAndTimestamps() throws {
        let phrase = String(repeating: "🌎 \u{0} \"}],[\" \\\\ chá ", count: 275)
        let segments = (0..<42).map { i in TranscriptSegment(start: Double(i), duration: 2, text: phrase, track: "mic", speaker: 0) }
        let words = (0..<8000).map { i in TranscriptWord(word: "🌎", punctuatedWord: "\"yes?\"", start: Double(i), end: Double(i) + 0.1, confidence: 0.98) }
        for optionalWords in [nil, [], words] {
            let original = Transcript(sessionID: UUID(), localeUsed: "es-419", segments: segments, status: .completed, source: "private-provider-id", words: optionalWords)
            let payload = try MacArchivePayload(original)
            let parts = try #require(MacArchiveParts(payload)?.parts)
            #expect(parts.allSatisfy { (1...65536).contains($0.data.utf8.count) })
            #expect(parts.filter { $0.type == "text" }.count >= 2)
            #expect(parts.filter { $0.type == "text" }.map(\.data).joined() == payload.text)
            #expect(parts.filter { $0.type != "text" }.map(\.data).joined() == payload.structure)
            #expect(parts.last?.type == "end")
            #expect(parts.contains { $0.type == "words-start" } == (optionalWords != nil))
            #expect(parts.contains { $0.type == "words" } == (optionalWords?.isEmpty == false))
            #expect(!payload.structure.contains("private-provider-id"))
        }
        let veryLongSegment = Transcript(sessionID: UUID(), localeUsed: "en", segments: [
            .init(start: 0, duration: 1, text: String(repeating: "a", count: 65536), track: "mic")
        ], status: .completed, source: "local")
        #expect(try MacArchiveParts(MacArchivePayload(veryLongSegment)) == nil)
    }

    @Test func folderAndHistoricalProjectNameResolveOnlyToAnExistingUnambiguousPair() {
        let project = Project(id: "known", name: "Current Name", aliases: [.init("Earlier Name", .projectName)])
        let pair = ProjectPair(accountId: UUID().uuidString.lowercased(), localSlug: project.id, name: project.name, archived: false, revision: 1)
        #expect(MacArchiveProjectReference.assigned("Earlier Name").pair(in: [pair], projects: [project]) == pair)
        #expect(MacArchiveProjectReference.folder("Current Name").pair(in: [pair], projects: [project]) == pair)
        #expect(MacArchiveProjectReference.folder("Unclassified").pair(in: [pair], projects: [project]) == nil)
        #expect(MacArchiveProjectReference.folder("Current Name").pair(in: [], projects: [project]) == nil)
        let ambiguous = Project(id: "other", name: "CURRENT NAME", aliases: [])
        #expect(MacArchiveProjectReference.folder("Current Name").pair(in: [pair], projects: [project, ambiguous]) == nil)
    }
}
