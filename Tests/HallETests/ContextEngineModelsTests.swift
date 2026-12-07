import Foundation
import Testing
@testable import HallE

struct ContextEngineModelsTests {
    @Test func mistralPresetIsOpenAICompatibleWithJSONMode() {
        var config = LLMProviderConfig()
        config.applyKindChange(to: .mistral)
        #expect(config.kind == .mistral)
        #expect(config.effectiveBaseURL == "https://api.mistral.ai/v1")
        #expect(config.model == "mistral-small-latest")
        #expect(config.kind.supportsJSONMode == true)
        #expect(config.kind.needsAPIKey == true)
        #expect(config.staysOnThisMac == false)

        let provider = LLMProviderFactory.makeForTest(config: config, apiKey: "synthetic-test-key")
        #expect(provider is OpenAICompatibleProvider)
    }

    @Test func contextEngineRecordsRoundTripJSON() throws {
        let segment = MeetingTopicSegmentRecord(
            id: "seg-1",
            meetingId: "meet-1",
            ordinal: 0,
            startMs: 0,
            endMs: 120_000,
            segmentKind: .projectTopic,
            projectId: "imba",
            suggestedNewProjectName: nil,
            confidence: 0.91,
            routingStatus: .autoAssigned,
            title: "Planificación sprint Imba",
            summary: "Definición de entregas de la semana.",
            cleanExcerptMarkdown: "- Entregar motor de contexto"
        )
        let data = try JSONEncoder().encode(segment)
        let decoded = try JSONDecoder().decode(MeetingTopicSegmentRecord.self, from: data)
        #expect(decoded == segment)
    }
}
