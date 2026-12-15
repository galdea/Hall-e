import Foundation
import Testing
@testable import HallE

@Suite("HAL-21 · Transcription notices and retry")
struct HAL21NoticeAndFilterTests {
    @Test @MainActor func attentionItemsDeduplicateAndGateRetryByEligibility() throws {
        func makeSession(title: String, dedupKey: String, job: TranscriptionJob) -> RecordingSession {
            let event = UnifiedEvent(
                dedupKey: dedupKey,
                title: title,
                startTs: Date(),
                endTs: Date().addingTimeInterval(1800),
                isAllDay: false,
                status: "confirmed",
                winnerAccountEmail: "owner@example.test",
                sourcesJSON: "[]"
            )
            var session = RecordingSession(event: event, notePath: nil)
            session.endedAt = Date()
            session.state = .idle
            session.transcriptStatus = .failed
            session.transcriptionJob = job
            return session
        }

        var retryJob = TranscriptionJob(status: .retryableFailed, attemptCount: 1, lastError: "Network timeout")
        retryJob.attemptID = UUID()
        retryJob.lastLocalLanguage = "es"
        let retryable = makeSession(title: "Retryable Meeting", dedupKey: "k1", job: retryJob)

        let processing = makeSession(title: "Processing Meeting", dedupKey: "k2", job: retryJob)

        var ambiguousJob = TranscriptionJob(
            status: .ambiguousBilling,
            attemptCount: 1,
            lastError: "Uncertain response",
            cloud: CloudTranscriptionJob(
                state: .ambiguousBilling,
                requestFingerprint: "fp",
                estimatedCostUSD: 0.1,
                requestID: nil,
                retryAfter: nil,
                lastHTTPStatus: 500,
                lastErrorCode: nil,
                updatedAt: Date(),
                provider: .speechmatics,
                providerJobID: nil
            )
        )
        ambiguousJob.attemptID = UUID()
        let ambiguous = makeSession(title: "Ambiguous Billing Meeting", dedupKey: "k3", job: ambiguousJob)

        let items = WorkspaceViewModel.transcriptionAttentionItems(
            from: [retryable, retryable, processing, ambiguous],
            hasPlayableAudio: { _ in true },
            isProcessing: { $0 == processing.id }
        )

        #expect(items.count == 3)
        let rItem = try #require(items.first { $0.id == "transcript-\(retryable.id.uuidString)" })
        #expect(rItem.retrySessionID == retryable.id)
        #expect(!rItem.isProcessing)

        let pItem = try #require(items.first { $0.id == "transcript-\(processing.id.uuidString)" })
        #expect(pItem.retrySessionID == nil)
        #expect(pItem.isProcessing)

        let aItem = try #require(items.first { $0.id == "transcript-\(ambiguous.id.uuidString)" })
        #expect(aItem.retrySessionID == nil)
        #expect(!aItem.isProcessing)
    }
}
