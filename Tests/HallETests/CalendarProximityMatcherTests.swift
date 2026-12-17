import Foundation
import Testing
@testable import HallE

@Suite("Calendar proximity matcher & generic call title guard")
struct CalendarProximityMatcherTests {
    private func makeEvent(
        dedupKey: String,
        title: String,
        startOffsetMinutes: Double,
        durationMinutes: Double = 60,
        isAllDay: Bool = false,
        status: String = "confirmed",
        response: String? = nil,
        base: Date
    ) -> UnifiedEvent {
        let start = base.addingTimeInterval(startOffsetMinutes * 60)
        return UnifiedEvent(
            dedupKey: dedupKey,
            title: title,
            startTs: start,
            endTs: start.addingTimeInterval(durationMinutes * 60),
            isAllDay: isAllDay,
            status: status,
            effectiveResponse: response,
            meetingURL: "https://meet.google.com/abc-defg-hij",
            winnerAccountEmail: "gabriel@imba.cl",
            projectId: nil,
            sourcesJSON: "[]"
        )
    }

    @Test func findsUniqueCandidateInsideWindowAndSortsByClosestStart() {
        let callAt = Date(timeIntervalSince1970: 1_797_400_000)
        let events = [
            makeEvent(dedupKey: "local:prev-wa", title: "WhatsApp call", startOffsetMinutes: 0, base: callAt),
            makeEvent(dedupKey: "all-day", title: "Holiday", startOffsetMinutes: -60, durationMinutes: 1440, isAllDay: true, base: callAt),
            makeEvent(dedupKey: "cancelled", title: "Cancelled Accurate", startOffsetMinutes: 1, base: callAt)
                .with(status: "cancelled"),
            makeEvent(dedupKey: "declined", title: "Declined Sync", startOffsetMinutes: 2, response: "declined", base: callAt),
            makeEvent(dedupKey: "too-far", title: "Afternoon Sync", startOffsetMinutes: 40, base: callAt),
            makeEvent(dedupKey: "account:acc:1", title: "Revisión Accurate", startOffsetMinutes: 1, base: callAt),
        ]

        let candidates = CalendarProximityMatcher.candidates(in: events, at: callAt)
        #expect(candidates.map(\.dedupKey) == ["account:acc:1"])
    }

    @Test func returnsMultipleCandidatesWhenOverlappingSoCallerDefersToImbaBrain() {
        let callAt = Date(timeIntervalSince1970: 1_797_400_000)
        let events = [
            makeEvent(dedupKey: "account:acc:farther", title: "Accurate", startOffsetMinutes: 8, base: callAt),
            makeEvent(dedupKey: "account:acc:closer", title: "Internal Sync", startOffsetMinutes: -2, base: callAt),
        ]
        let candidates = CalendarProximityMatcher.candidates(in: events, at: callAt)
        #expect(candidates.map(\.dedupKey) == ["account:acc:closer", "account:acc:farther"])
    }

    @Test func genericTitlesDoNotBiasDeterministicOrLocalProjectClassifier() {
        let rumbo = Project(
            id: "rumbo",
            name: "Rumbo",
            aliases: [ProjectAlias("WhatsApp", .keyword, .strong)]
        )
        let classifier = MeetingClassifier(projects: [rumbo], rules: UserRuleStore())
        let whatsAppCall = UnifiedEvent(
            dedupKey: "local:test",
            title: "WhatsApp call",
            startTs: Date(),
            endTs: Date().addingTimeInterval(3600),
            isAllDay: false,
            status: "confirmed",
            meetingURL: nil,
            winnerAccountEmail: "",
            projectId: nil,
            sourcesJSON: "[]"
        )

        #expect(GenericCallTitles.isGeneric("WhatsApp call"))
        #expect(GenericCallTitles.isGeneric("Grabación — 15 dic, 14:48"))
        #expect(!GenericCallTitles.isGeneric("Revisión Accurate"))

        let res = classifier.classify(whatsAppCall)
        #expect(res.project == nil)
        #expect(res.confidence == 0)

        let rec = ProjectContextEngineClient.recommendPreMeetingLocal(event: whatsAppCall, projects: [rumbo])
        #expect(rec.recommendedProjectId == nil)

        let copy = PublicUICopy.$languageOverride.withValue("es") {
            CallDetectionCopy.suggestedNearby(provider: "WhatsApp", eventTitle: "Accurate")
        }
        #expect(copy.buttons.count == 3)
        #expect(copy.buttons[0].contains("Accurate"))
    }
}

private extension UnifiedEvent {
    func with(status: String) -> UnifiedEvent {
        var copy = self
        copy.status = status
        return copy
    }
}
