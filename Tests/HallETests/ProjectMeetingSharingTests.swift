import Foundation
import Testing
@testable import HallE

// ADR 0012 revision 4: the owner's Mac shares the meetings of a project whose switch is on, and a
// member reads them. These tests script the account service; nothing here reaches a network.

private final class MeetingSharingFixtureHTTP: URLProtocol {
    static var handler: ((URLRequest, Data) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "meeting-sharing.example.invalid"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    body.append(buffer, count: read)
                }
                stream.close()
            }
            let (status, data) = try Self.handler!(request, body)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }
private func inEnglish<T>(_ body: () -> T) -> T { PublicUICopy.$languageOverride.withValue("en", operation: body) }
private func inSpanish<T>(_ body: () -> T) -> T { PublicUICopy.$languageOverride.withValue("es", operation: body) }

private let since = "2026-12-02T10:00:00.000Z"
private func day(_ day: Int) -> Date { AccountMeeting.date("2026-12-\(String(format: "%02d", day))T15:00:00.000Z")! }

private func candidate(_ id: String, project: String = "p-atlas", day d: Int = 5, keys: [String] = [],
                       summary: String? = nil) -> MeetingSharingCandidate {
    MeetingSharingCandidate(projectId: project, meetingId: id, recordingId: id, title: "Reunión \(id)",
                            startAt: day(d), privacyKeys: keys, summary: summary)
}

private func status(_ shared: [OwnerSharingStatus.Shared] = [], since value: String? = since,
                    project: String = "p-atlas", privateIds: [String] = []) -> OwnerSharingStatus {
    OwnerSharingStatus(projects: [.init(projectId: project, sharingSince: value, shared: shared)],
                       privateMeetingIds: privateIds)
}

private func refused(_ status: Int, _ code: String) -> ProjectContextClientError { .apiError(status: status, code: code) }

@Suite("Meeting sharing · what the owner's Mac decides")
struct MeetingSharingPlanTests {
    @Test func nothingIsSharedWithoutASwitchThatWasTurnedOn() {
        let meetings = [candidate("m-1"), candidate("m-2", project: "p-otro")]
        // No project has it on.
        #expect(MeetingSharingPlan.make(status: .init(projects: [], privateMeetingIds: []), candidates: meetings) == .init())
        // A row that is "on" but was never turned on by anyone (left by an older build).
        #expect(MeetingSharingPlan.make(status: status(since: nil), candidates: meetings) == .init())
        // On for Atlas: the meeting of another project is not touched.
        let plan = MeetingSharingPlan.make(status: status(), candidates: meetings)
        #expect(plan.share.map(\.meetingId) == ["m-1"])
        #expect(plan.markPrivate.isEmpty)
    }

    @Test func turningItOnSharesOnlyNewMeetingsUntilTheOwnerAsksForTheEarlierOnes() {
        let meetings = [candidate("vieja", day: 1), candidate("nueva", day: 2), candidate("otra-vieja", project: "p-otro", day: 1)]
        let both = OwnerSharingStatus(projects: [
            .init(projectId: "p-atlas", sharingSince: since, shared: []),
            .init(projectId: "P-OTRO", sharingSince: since, shared: []),
        ], privateMeetingIds: [])
        let plan = MeetingSharingPlan.make(status: both, candidates: meetings)
        #expect(plan.share.map(\.meetingId) == ["nueva"])
        #expect(plan.older == ["p-atlas": 1, "p-otro": 1])
        // The button is for one project; the other project's earlier meetings stay where they are.
        let asked = MeetingSharingPlan.make(status: both, candidates: meetings, includingOlderOf: "P-Atlas")
        #expect(asked.share.map(\.meetingId) == ["vieja", "nueva"])
        #expect(asked.older == ["p-otro": 1])
    }

    @Test func aPrivateMeetingIsNeverSharedUnderWhicheverIdItWasMarked() {
        // The private control marks the calendar event; the recording has an id of its own.
        let byEvent = candidate("grabacion-1", keys: ["google:evento-9", "espejo-3"])
        let byItself = candidate("grabacion-2")
        let free = candidate("grabacion-3", keys: ["google:evento-libre"])
        let plan = MeetingSharingPlan.make(
            status: status(privateIds: ["ESPEJO-3", "grabacion-2"]), candidates: [byEvent, byItself, free])
        #expect(plan.share.map(\.meetingId) == ["grabacion-3"])
        // The mark is repeated under the recording's id so the service enforces it by itself.
        #expect(plan.markPrivate.map(\.meetingId) == ["grabacion-1"])
        // Not even when the owner asks for the earlier meetings.
        let older = MeetingSharingPlan.make(
            status: status(privateIds: ["google:evento-9"]),
            candidates: [candidate("grabacion-1", day: 1, keys: ["google:evento-9"])], includingOlderOf: "p-atlas")
        #expect(older.share.isEmpty)
        #expect(older.markPrivate.map(\.meetingId) == ["grabacion-1"])
        // Already shared, then marked private: it is not shared again, and the mark goes on it.
        let wasShared = MeetingSharingPlan.make(
            status: status([.init(meetingId: "grabacion-1", recordingId: "grabacion-1", hasSummary: false)], privateIds: ["espejo-3"]),
            candidates: [candidate("grabacion-1", keys: ["espejo-3"], summary: "Resumen")])
        #expect(wasShared.share.isEmpty)
        #expect(wasShared.markPrivate.map(\.meetingId) == ["grabacion-1"])
    }

    @Test func aSharedMeetingIsSentAgainOnlyWhenASummaryAppeared() {
        let shared: [OwnerSharingStatus.Shared] = [
            .init(meetingId: "sin", recordingId: "sin", hasSummary: false),
            .init(meetingId: "con", recordingId: "con", hasSummary: true),
            .init(meetingId: "nada", recordingId: "nada", hasSummary: false),
        ]
        let plan = MeetingSharingPlan.make(status: status(shared), candidates: [
            candidate("sin", summary: "Ya hay resumen"), candidate("con", summary: "Otro"), candidate("nada"),
        ])
        #expect(plan.share.map(\.meetingId) == ["sin"])
        #expect(plan.sharedCount == ["p-atlas": 3])
    }

    @Test func theStatusOfTheServiceDecodes() throws {
        let data = json(["ok": true, "projects": [
            ["projectId": "p-atlas", "sharingSince": since,
             "shared": [["meetingId": "m-1", "recordingId": "m-1", "hasSummary": true, "updatedAt": since]]],
        ], "privateMeetingIds": ["m-9"]])
        let decoded = try JSONDecoder().decode(OwnerSharingStatus.self, from: data)
        #expect(decoded == status([.init(meetingId: "m-1", recordingId: "m-1", hasSummary: true)], privateIds: ["m-9"]))
    }

    @Test func everyRefusalHasWordsInBothLanguagesAndTwoAreNotFailures() {
        for code in ["summary_too_large", "transcript_not_found", "meeting_not_in_project", "insufficient_role", "algo_nuevo"] {
            let en = inEnglish { MeetingSharingCopy.failure(refused(400, code)) }
            let es = inSpanish { MeetingSharingCopy.failure(refused(400, code)) }
            #expect(en?.isEmpty == false && es?.isEmpty == false && en != es)
        }
        // The meeting should not be shared after all: nothing to tell the owner.
        #expect(MeetingSharingCopy.failure(refused(409, "project_meeting_sharing_off")) == nil)
        #expect(MeetingSharingCopy.failure(refused(409, "meeting_marked_private")) == nil)
        let texts: [() -> String] = [
            { MeetingSharingCopy.boxTitle }, { MeetingSharingCopy.switchTitle }, { MeetingSharingCopy.help },
            { MeetingSharingCopy.ownerOnly }, { MeetingSharingCopy.sharedCount(0) }, { MeetingSharingCopy.sharedCount(1) },
            { MeetingSharingCopy.sharedCount(4) }, { MeetingSharingCopy.waiting(1) }, { MeetingSharingCopy.waiting(3) },
            { MeetingSharingCopy.older(1) }, { MeetingSharingCopy.older(5) }, { MeetingSharingCopy.shareOlder },
            { MeetingSharingCopy.notShared }, { MeetingSharingCopy.offline }, { MeetingSharingCopy.continuesLater },
            { MeetingSharingCopy.privateMarkFailed }, { MeetingSharingCopy.retry },
            { SharedWithMeCopy.meetingsTab }, { SharedWithMeCopy.noMeetings }, { SharedWithMeCopy.meetingGone },
            { SharedWithMeCopy.summaryHeading }, { SharedWithMeCopy.transcriptHeading }, { SharedWithMeCopy.backToMeetings },
            { SharedWithMeCopy.meetingsReadOnly }, { InvitationText.earlierMeetingsOption },
            { InvitationText.earlierMeetingsDetail(sharesMeetings: true) }, { InvitationText.earlierMeetingsDetail(sharesMeetings: false) },
        ]
        for text in texts {
            let en = inEnglish(text), es = inSpanish(text)
            #expect(!en.isEmpty && !es.isEmpty && en != es)
        }
        // The switch says what it does, and what it cannot undo.
        let help = inSpanish { MeetingSharingCopy.help }
        #expect(help.contains("Nunca el audio ni el video") && help.contains("privada") && help.contains("no se puede recuperar"))
        #expect(inSpanish { MeetingSharingCopy.switchTitle } == "Compartir las reuniones de este proyecto")
        #expect(inSpanish { MeetingSharingCopy.shareOlder } == "Compartir las reuniones anteriores")
    }
}

@Suite("Meeting sharing · which meeting a recording of this Mac is")
struct MeetingSharingSourcesTests {
    private func recording(_ id: String, source: String? = "mac-archive", text: Bool = true) -> AccountRecording {
        AccountRecording(id: id, status: "ready", transcript: nil, source: source, transcriptAvailable: text)
    }
    private func meeting(_ id: String, project: String? = "p-atlas", recordings: [AccountRecording], deleted: Bool = false) -> AccountMeeting {
        AccountMeeting(id: id, title: "  Reunión\u{202E} \(id) ", startAt: "2026-12-05T15:00:00.000Z", endAt: "2026-12-05T16:00:00.000Z",
                       revision: 1, deleted: deleted, recordings: recordings,
                       project: project.map { AccountProject(id: $0, name: "Atlas") })
    }
    private func receipt(meeting: String?, recording: String?, status: MacTranscriptArchiveState.Receipt.Status = .synced) -> MacTranscriptArchiveState.Receipt {
        .init(title: "t", stamp: MacArchiveStamp(URL(fileURLWithPath: "/nonexistent")), status: status, sha256: nil,
              structuredSHA256: nil, meetingId: meeting, recordingId: recording)
    }
    private func event(_ key: String) -> UnifiedEvent {
        UnifiedEvent(dedupKey: key, title: key, startTs: Date(), endTs: Date().addingTimeInterval(3600),
                     isAllDay: false, status: "confirmed", effectiveResponse: "accepted", meetingURL: nil,
                     location: nil, descriptionText: nil, htmlLink: nil, organizerEmail: nil,
                     attendeesJSON: nil, iCalUID: nil, winnerAccountEmail: "person@example.com",
                     projectId: nil, projectConfidence: nil, sourcesJSON: "[]")
    }

    @Test func onlyMeetingsTheAccountHasInASwitchedOnProjectWithStoredTextAreCandidates() {
        let rows = MeetingSharingSources.rows(meetings: [
            meeting("s-1", recordings: [recording("s-1")]),
            meeting("otro-proyecto", project: "p-otro", recordings: [recording("otro-proyecto")]),
            meeting("sin-proyecto", project: nil, recordings: [recording("sin-proyecto")]),
            meeting("borrada", recordings: [recording("borrada")], deleted: true),
            meeting("sin-texto", recordings: [recording("sin-texto", text: false)]),
            meeting("telefono", project: "P-ATLAS", recordings: [recording("r-tel", source: nil)]),
        ], receipts: [:], projectIds: ["p-atlas"])
        #expect(rows.map(\.meetingId) == ["s-1", "telefono"])
        #expect(rows.map(\.recordingId) == ["s-1", "r-tel"])
        // The project is the one the service has the meeting in, and the title is one plain line.
        #expect(rows[1].projectId == "P-ATLAS" && rows[0].title == "Reunión s-1")
    }

    @Test func aRecordingCopiedIntoAnotherMeetingIsFoundThroughItsReceipt() {
        // An older build put this Mac's recording "sesion-9" inside the calendar meeting "m-cal".
        let meetings = [meeting("m-cal", recordings: [recording("imp-1", source: "local-import")]),
                        meeting("sesion-2", recordings: [recording("sesion-2")])]
        let rows = MeetingSharingSources.rows(meetings: meetings, receipts: [
            "sesion-9": receipt(meeting: "m-cal", recording: "imp-1", status: .previousCopy),
            "sesion-2": receipt(meeting: "sesion-2", recording: "sesion-2"),
            "sesion-0": receipt(meeting: "m-cal", recording: "x", status: .removed),
        ], projectIds: ["p-atlas"])
        #expect(rows.map(\.session) == ["sesion-9", "sesion-2"])
        #expect(rows.map(\.recordingId) == ["imp-1", "sesion-2"])
    }

    @Test func aRecordingCarriesEveryIdItsEventCouldHaveBeenMarkedPrivateUnder() {
        let rows = MeetingSharingSources.rows(
            meetings: [meeting("sesion-1", recordings: [recording("sesion-1")]), meeting("tel", recordings: [recording("r", source: nil)])],
            receipts: [:], projectIds: ["p-atlas"])
        let candidates = MeetingSharingSources.candidates(
            rows: rows,
            sources: ["sesion-1": .init(eventKey: "Google:EVT-1", event: event("Google:EVT-1"), summary: "Resumen local")],
            privacyID: { _ in "espejo-7" })
        #expect(candidates[0].privacyKeys == ["espejo-7", "google:evt-1"])
        #expect(candidates[0].summary == "Resumen local")
        // A meeting this Mac did not record has only its own id, and no summary is made up for it.
        #expect(candidates[1].privacyKeys == ["account:tel"] && candidates[1].summary == nil && candidates[1].hold == nil)
        // Marked private on the calendar event → never shared, and the mark is repeated on the recording.
        let plan = MeetingSharingPlan.make(status: status(privateIds: ["espejo-7"]), candidates: candidates)
        #expect(plan.share.map(\.meetingId) == ["tel"] && plan.markPrivate.map(\.meetingId) == ["sesion-1"])
    }
}

extension MeetingSharingSourcesTests {
    @Test func aRecordingWhosePrivacyThisMacCannotCheckIsHeldNotShared() {
        let rows = MeetingSharingSources.rows(meetings: [
            meeting("de-otro-mac", recordings: [recording("de-otro-mac")]),
            meeting("sin-evento", recordings: [recording("sin-evento")]),
            meeting("normal", recordings: [recording("normal")]),
        ], receipts: [:], projectIds: ["p-atlas"])
        let candidates = MeetingSharingSources.candidates(rows: rows, sources: [
            // Recorded here, but neither the calendar nor the recording has its event any more.
            "sin-evento": .init(eventKey: "google:evt-perdido", event: nil, summary: nil),
            "normal": .init(eventKey: "google:evt-2", event: event("google:evt-2"), summary: nil),
        ], privacyID: { _ in "espejo-2" })
        #expect(candidates.map(\.hold) == [.recordedOnAnotherMac, .privacyUnknown, nil])
        let plan = MeetingSharingPlan.make(status: status(), candidates: candidates)
        #expect(plan.share.map(\.meetingId) == ["normal"])
        #expect(plan.held.map(\.meetingId) == ["de-otro-mac", "sin-evento"])
        // Even so, a private mark under the one id that is known still counts.
        let marked = MeetingSharingPlan.make(status: status(privateIds: ["google:evt-perdido"]), candidates: candidates)
        #expect(marked.markPrivate.map(\.meetingId) == ["sin-evento"] && marked.held.map(\.meetingId) == ["de-otro-mac"])
        // Shared already (by the Mac that recorded it): nothing to say. From before the switch: counted with the earlier ones.
        let already = MeetingSharingPlan.make(
            status: status([.init(meetingId: "de-otro-mac", recordingId: "de-otro-mac", hasSummary: false)]), candidates: candidates)
        #expect(already.held.map(\.meetingId) == ["sin-evento"])
        var old = candidates[0]; old.startAt = day(1)
        let earlier = MeetingSharingPlan.make(status: status(), candidates: [old])
        #expect(earlier.held.isEmpty && earlier.older == ["p-atlas": 1])
        #expect(MeetingSharingPlan.make(status: status(), candidates: [old], includingOlderOf: "p-atlas").held.count == 1)
    }

    @Test func aRecordingWithNoTranscriptInTheAccountHasAReasonTheOwnerCanRead() {
        typealias Status = MacTranscriptArchiveState.Receipt.Status
        func hold(_ enabled: Bool, _ status: Status?) -> MeetingSharingCandidate.Hold? {
            MeetingSharingSources.hold(archiveEnabled: enabled, receipt: status.map { receipt(meeting: nil, recording: nil, status: $0) })
        }
        #expect(hold(false, nil) == .transcriptSyncOff)
        #expect(hold(true, nil) == .notUploadedYet)
        #expect(hold(true, .tooLarge) == .tooLong && hold(true, .recordTooLarge) == .tooLong)
        #expect(hold(true, .rejected) == .notAccepted && hold(true, .changed) == .notAccepted)
        // In the account, or taken out of it by the owner on purpose: not this list's business.
        #expect(hold(true, .synced) == nil && hold(true, .previousCopy) == nil && hold(false, .removed) == nil)
        let holds: [MeetingSharingCandidate.Hold] = [.recordedOnAnotherMac, .privacyUnknown, .transcriptSyncOff, .tooLong, .notAccepted, .notUploadedYet]
        var seen = Set<String>()
        for item in holds {
            let en = inEnglish { MeetingSharingCopy.held(item) }, es = inSpanish { MeetingSharingCopy.held(item) }
            #expect(!en.isEmpty && !es.isEmpty && en != es && seen.insert(es).inserted)
        }
        #expect(inSpanish { MeetingSharingCopy.held(.tooLong) }.hasPrefix("Demasiado larga para compartir"))
    }

    @Test func whatThisMacKnowsOfARecordingComesFromItsFilesAndNothingIsMadeUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sharing-sources-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func save(_ session: RecordingSession, summary: String?) throws {
            let folder = session.folderURL(in: root)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(session).write(to: folder.appendingPathComponent("session.json"))
            if let summary {
                MeetingInsightsStore.save(MeetingInsights(cleanedTranscript: nil, summary: summary, decisions: [], actionItems: [],
                                                          followUps: [], risks: [], confidence: nil, source: nil),
                                          to: session, in: root)
            }
        }
        let withSummary = RecordingSession(event: event("google:evt-1"), notePath: nil)
        let without = RecordingSession(event: event("google:evt-1"), notePath: nil)
        let other = RecordingSession(event: event("google:evt-2"), notePath: nil)
        try save(withSummary, summary: "  ## Acuerdos\n- Uno  ")
        try save(without, summary: "   ")
        try save(other, summary: "No pedido")
        let library = AccountTranscriptLibrary(root: root)
        let ids = [withSummary, without].map { $0.id.uuidString.lowercased() }
        let sources = await library.sharingSources(ids: Set(ids))
        #expect(Set(sources.keys) == Set(ids))
        #expect(sources[ids[0]]?.summary == "## Acuerdos\n- Uno")
        #expect(sources[ids[0]]?.eventKey == "google:evt-1" && sources[ids[0]]?.event?.dedupKey == "google:evt-1")
        // No summary on this Mac means none is sent; none is generated.
        #expect(sources[ids[1]]?.summary == nil)
        #expect(!FileManager.default.fileExists(atPath: MeetingInsightsStore.fileURL(for: without, in: root).path)
                || sources[ids[1]]?.summary == nil)
        // The private control finds every recording of its event.
        #expect(Set(await library.recordingIDs(forEvent: "google:evt-1")) == Set(ids))
        #expect(await library.recordingIDs(forEvent: "google:nada").isEmpty)
    }
}

/// The owner's sharing with every call to the service scripted by the test.
@MainActor
private final class SharingHarness {
    var account: String? = "cuenta-a"
    var status = HallETests.status()
    var statusError: Error?
    var meetings: [MeetingSharingCandidate] = []
    var shareError: [String: Error] = [:]
    var privateError: Error?
    var shared: [String] = []
    var markedPrivate: [String] = []
    var statusCalls = 0
    var onShare: (() -> Void)?

    func sharing() -> ProjectMeetingSharing {
        ProjectMeetingSharing(services: MeetingSharingServices(
            accountKey: { self.account },
            status: {
                self.statusCalls += 1
                if let error = self.statusError { throw error }
                return self.status
            },
            candidates: { projects in self.meetings.filter { projects.contains($0.projectId) } },
            share: { candidate in
                self.onShare?()
                if let error = self.shareError[candidate.meetingId] { throw error }
                self.shared.append(candidate.meetingId)
                self.status.projects[0].shared.append(
                    .init(meetingId: candidate.meetingId, recordingId: candidate.recordingId, hasSummary: candidate.summary != nil))
            },
            markPrivate: { candidate in
                if let error = self.privateError { throw error }
                self.markedPrivate.append(candidate.meetingId)
                self.status.privateMeetingIds.append(candidate.meetingId)
            }
        ))
    }
}

@MainActor
@Suite("Meeting sharing · the owner's pass")
struct MeetingSharingPassTests {
    @Test func withTheSwitchOffNothingIsReadFromThisMacOrSent() async {
        let h = SharingHarness()
        h.status = .init(projects: [], privateMeetingIds: [])
        h.meetings = [candidate("m-1")]
        let sharing = h.sharing()
        await sharing.run()
        #expect(h.shared.isEmpty && h.markedPrivate.isEmpty)
        #expect(sharing.projects.isEmpty && sharing.problem == nil)
        #expect(sharing.state(for: "p-atlas") == nil)
        // Signed out, or shared projects off: the service is not even asked.
        h.account = nil
        await sharing.run()
        #expect(h.statusCalls == 1)
    }

    @Test func newMeetingsAreSharedEarlierOnesOnlyWhenAskedAndTheRequestIsNotRemembered() async {
        let h = SharingHarness()
        h.meetings = [candidate("vieja-1", day: 1), candidate("nueva", day: 3, summary: "Resumen")]
        let sharing = h.sharing()
        await sharing.run()
        #expect(h.shared == ["nueva"])
        #expect(sharing.state(for: "P-ATLAS") == .init(sharedCount: 1, olderNotShared: 1, waiting: 0, failures: []))
        await sharing.run(includingOlderOf: "p-atlas")
        #expect(h.shared == ["nueva", "vieja-1"])
        #expect(sharing.state(for: "p-atlas")?.olderNotShared == 0)
        // A meeting from before that shows up later is not swept in by the earlier press.
        h.meetings.append(candidate("vieja-2", day: 1))
        await sharing.run()
        #expect(h.shared == ["nueva", "vieja-1"])
        #expect(sharing.state(for: "p-atlas") == .init(sharedCount: 2, olderNotShared: 1, waiting: 0, failures: []))
    }

    @Test func aMeetingThatCouldNotBeSharedIsShownToTheOwnerAndCanBeRetried() async {
        let h = SharingHarness()
        h.meetings = [candidate("larga", summary: "x"), candidate("bien")]
        h.shareError["larga"] = refused(413, "summary_too_large")
        let sharing = h.sharing()
        await inSpanish { Task { await sharing.run() } }.value
        #expect(h.shared == ["bien"])
        let state = sharing.state(for: "p-atlas")
        #expect(state?.sharedCount == 1)
        #expect(state?.failures.map(\.meetingId) == ["larga"])
        #expect(state?.failures.first?.title == "Reunión larga")
        #expect(state?.failures.first?.message.isEmpty == false)
        // Fixed, then "Reintentar".
        h.shareError = [:]
        await sharing.run()
        #expect(h.shared == ["bien", "larga"])
        #expect(sharing.state(for: "p-atlas") == .init(sharedCount: 2, olderNotShared: 0, waiting: 0, failures: []))
    }

    @Test func aPrivateMeetingIsMarkedBeforeAnythingIsSharedAndNeverSharedIfTheMarkFails() async {
        let h = SharingHarness()
        h.status.privateMeetingIds = ["google:evento-9"]
        h.meetings = [candidate("privada", keys: ["google:evento-9"]), candidate("publica")]
        var order: [String] = []
        h.onShare = { order.append("share after \(h.markedPrivate.count) marks") }
        let sharing = h.sharing()
        await sharing.run()
        #expect(h.markedPrivate == ["privada"])
        #expect(h.shared == ["publica"])
        #expect(order == ["share after 1 marks"])

        // The mark cannot be saved: the meeting still is not shared, and the owner is told.
        let failing = SharingHarness()
        failing.status.privateMeetingIds = ["google:evento-9"]
        failing.meetings = [candidate("privada", keys: ["google:evento-9"]), candidate("publica")]
        failing.privateError = refused(400, "meeting_id_required")
        let second = failing.sharing()
        await second.run()
        #expect(failing.shared == ["publica"])
        #expect(second.state(for: "p-atlas")?.failures.map(\.meetingId) == ["privada"])
    }

    @Test func aRecordingThisMacCannotShareIsListedWithItsReasonAndNeverSent() async {
        let h = SharingHarness()
        var long = candidate("larga"); long.hold = .tooLong
        var off = candidate("sin-subir", day: 1); off.hold = .transcriptSyncOff
        h.meetings = [long, off, candidate("bien")]
        let sharing = h.sharing()
        await sharing.run()
        #expect(h.shared == ["bien"])
        let state = sharing.state(for: "p-atlas")
        #expect(state?.failures == [.init(meetingId: "larga", title: "Reunión larga", message: MeetingSharingCopy.held(.tooLong))])
        // The one from before the switch is among the earlier ones, and gets its reason when asked for.
        #expect(state?.olderNotShared == 1)
        await sharing.run(includingOlderOf: "p-atlas")
        #expect(h.shared == ["bien"])
        #expect(sharing.state(for: "p-atlas")?.failures.map(\.meetingId) == ["larga", "sin-subir"])
    }

    @Test func aBusyServiceOrNoConnectionStopsThePassAndSaysSo() async {
        let h = SharingHarness()
        h.meetings = [candidate("m-1"), candidate("m-2")]
        h.shareError["m-1"] = refused(429, "rate_limited")
        let sharing = h.sharing()
        await sharing.run()
        #expect(h.shared.isEmpty)
        #expect(sharing.problem == MeetingSharingCopy.continuesLater)
        #expect(sharing.state(for: "p-atlas") == .init(sharedCount: 0, olderNotShared: 0, waiting: 2, failures: []))
        // Offline: what was known stays, with the reason; nothing is sent.
        h.shareError = [:]
        h.statusError = URLError(.notConnectedToInternet)
        await sharing.run()
        #expect(h.shared.isEmpty)
        #expect(sharing.problem == MeetingSharingCopy.offline)
        #expect(sharing.state(for: "p-atlas")?.waiting == 2)
        h.statusError = nil
        await sharing.run()
        #expect(h.shared == ["m-1", "m-2"] && sharing.problem == nil)
    }

    @Test func aLongBacklogGoesInPassesAndTheRestIsShownAsWaiting() async {
        let h = SharingHarness()
        let total = ProjectMeetingSharing.writesPerPass + 5
        h.meetings = (0..<total).map { candidate("m-\($0)") }
        let sharing = h.sharing()
        await sharing.run()
        #expect(h.shared.count == ProjectMeetingSharing.writesPerPass)
        #expect(sharing.state(for: "p-atlas")?.waiting == 5)
        await sharing.run()
        #expect(h.shared.count == total)
        #expect(sharing.state(for: "p-atlas")?.waiting == 0)
    }

    @Test func leavingTheAccountInTheMiddleStopsThePassAndForgetsItsState() async {
        let h = SharingHarness()
        h.meetings = [candidate("m-1"), candidate("m-2"), candidate("m-3")]
        let sharing = h.sharing()
        await sharing.run()
        #expect(sharing.state(for: "p-atlas")?.sharedCount == 3)
        // Another account signs in on this Mac while the next pass is under way.
        h.status = HallETests.status()
        h.shared = []
        h.meetings = [candidate("m-4"), candidate("m-5")]
        h.onShare = { h.account = "cuenta-b"; h.onShare = nil }
        await sharing.run()
        #expect(h.shared == ["m-4"])
        #expect(sharing.projects.isEmpty && sharing.problem == nil)
    }
}

@Suite("Meeting sharing · what is sent and asked", .serialized)
struct MeetingSharingClientTests {
    private let origin = URL(string: "https://meeting-sharing.example.invalid")!
    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MeetingSharingFixtureHTTP.self]
        return URLSession(configuration: config)
    }

    @Test func sharingSendsTheRecordingToReadAndTheSummaryAndNoTranscript() async throws {
        var seen: [(String, String, [String: Any])] = []
        MeetingSharingFixtureHTTP.handler = { request, body in
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            seen.append((request.httpMethod ?? "", request.url!.path, object))
            return (200, json(["ok": true, "meetingId": "m-1"]))
        }
        try await ProjectContextEngineClient.shareMeeting(
            origin: origin, bearerToken: "t", projectId: "p-atlas", meetingId: "m-1", recordingId: "r-1",
            summary: "## Resumen", session: session())
        try await ProjectContextEngineClient.shareMeeting(
            origin: origin, bearerToken: "t", projectId: "p-atlas", meetingId: "m-2", recordingId: "m-2",
            summary: nil, session: session())
        #expect(seen.map(\.0) == ["PUT", "PUT"])
        #expect(seen.map(\.1) == ["/account/v1/context/projects/p-atlas/meetings/m-1/share",
                                  "/account/v1/context/projects/p-atlas/meetings/m-2/share"])
        #expect(Set(seen[0].2.keys) == ["recordingId", "summaryMd"])
        #expect(seen[0].2["recordingId"] as? String == "r-1" && seen[0].2["summaryMd"] as? String == "## Resumen")
        #expect(Set(seen[1].2.keys) == ["recordingId"])
        // An id that is not an id never becomes part of a path.
        await #expect(throws: (any Error).self) {
            try await ProjectContextEngineClient.shareMeeting(
                origin: self.origin, bearerToken: "t", projectId: "p-atlas", meetingId: "../otro", recordingId: "r",
                summary: nil, session: self.session())
        }
        #expect(seen.count == 2)
    }

    @Test func aMemberAsksForTheOwnersProjectAndGetsTitlesThenText() async throws {
        var paths: [String] = []
        MeetingSharingFixtureHTTP.handler = { request, _ in
            paths.append(request.httpMethod! + " " + request.url!.path + "?" + (request.url!.query ?? ""))
            if request.url!.path.hasSuffix("/meetings/shared") {
                return (200, json(["ok": true, "meetings": [
                    ["meetingId": "m-1", "title": "Kickoff\u{202E}", "startAt": since, "hasSummary": true, "sharedAt": since],
                    ["meetingId": "../x", "title": "Trampa"],
                    ["title": "Sin id"],
                    ["meetingId": "m-1", "title": "Repetida"],
                    ["meetingId": "m-2"],
                ]]))
            }
            return (200, json(["ok": true, "meeting": [
                "meetingId": "m-1", "title": "Kickoff", "startAt": since, "summaryMd": "",
                "transcriptText": "Nico: hola", "sharedAt": since,
            ]]))
        }
        let project = SharedWithMeProject(projectId: "p-atlas", projectName: "Atlas", ownerUserId: "u-nico",
                                          sharedByEmail: nil, sharedByName: nil, role: "member", status: "active",
                                          historicalScope: "from_join")
        let list = try await ProjectContextEngineClient.sharedWithMeMeetings(
            origin: origin, bearerToken: "t", project: project, session: session())
        #expect(list.map(\.meetingId) == ["m-1", "m-2"])
        #expect(list[0].displayTitle == "Kickoff" && list[0].hasSummary && list[0].date != nil)
        #expect(!list[1].displayTitle.isEmpty && !list[1].hasSummary && list[1].date == nil)
        let text = try await ProjectContextEngineClient.sharedWithMeMeeting(
            origin: origin, bearerToken: "t", project: project, meetingId: "m-1", session: session())
        #expect(text.transcriptText == "Nico: hola" && text.summary == nil)
        #expect(paths == [
            "GET /account/v1/context/projects/p-atlas/meetings/shared?ownerUserId=u-nico",
            "GET /account/v1/context/projects/p-atlas/meetings/shared/m-1?ownerUserId=u-nico",
        ])
    }
}

/// A shared-with-me library with its reads scripted by the test.
@MainActor
private final class MemberHarness {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swm-meetings-" + UUID().uuidString)
    var account: String? = "cuenta-a"
    var projects: [SharedWithMeProject] = []
    var meetings: () async throws -> [SharedWithMeMeeting] = { [] }
    var meeting: (String) async throws -> SharedWithMeMeetingText = { id in
        .init(meetingId: id, title: "T", startAt: since, summaryMd: "## Resumen secreto", transcriptText: "Transcripción secreta de \(id)")
    }
    var meetingListCalls = 0

    var file: URL { root.appendingPathComponent((account ?? "nadie") + ".shared-with-me.json") }

    func library() -> SharedWithMeLibrary {
        SharedWithMeLibrary(services: SharedWithMeServices(
            accountKey: { self.account },
            store: { self.account.map { _ in SharedWithMeCacheStore(file: self.file) } },
            list: { self.projects },
            bundle: { _ in .init(contextMarkdown: "# Atlas") },
            meetings: { _ in self.meetingListCalls += 1; return try await self.meetings() },
            meeting: { _, id in try await self.meeting(id) }
        ))
    }

    func tearDown() { try? FileManager.default.removeItem(at: root) }
}

private func shared(_ role: String = "member", status: String = "active") -> SharedWithMeProject {
    SharedWithMeProject(projectId: "p-atlas", projectName: "Atlas", ownerUserId: "u-nico", sharedByEmail: "nico@imba.example",
                        sharedByName: "Nico", role: role, status: status, historicalScope: "from_join")
}
private func listed(_ id: String, summary: Bool = false) -> SharedWithMeMeeting {
    .init(meetingId: id, title: "Reunión \(id)", startAt: since, hasSummary: summary)
}

@MainActor
@Suite("Meeting sharing · what a member reads")
struct SharedMeetingsMemberTests {
    @Test func aMemberListsAndReadsAndTheTextNeverTouchesTheDisk() async throws {
        let h = MemberHarness(); defer { h.tearDown() }
        h.projects = [shared()]
        h.meetings = { [listed("m-1", summary: true), listed("m-2")] }
        let library = h.library()
        await library.refresh(force: true)
        let id = h.projects[0].id
        await library.openMeetings(id)
        #expect(library.meetings[id] == .loaded([listed("m-1", summary: true), listed("m-2")]))
        await library.readMeeting(id, meetingId: "m-1")
        guard case .loaded(let text) = library.meetingTexts[SharedWithMeLibrary.textKey(id, "m-1")] else {
            Issue.record("the meeting was not read"); return
        }
        #expect(text.transcriptText == "Transcripción secreta de m-1" && text.summary == "## Resumen secreto")
        // Titles are kept for the next launch; the words of the meeting are not.
        let saved = try String(contentsOf: h.file, encoding: .utf8)
        #expect(saved.contains("m-1") && !saved.contains("secret"))
        let again = h.library()
        await again.refresh(force: true)
        #expect(again.meetings[id]?.list.map(\.meetingId) == ["m-1", "m-2"])
        #expect(again.meetingTexts.isEmpty)
    }

    @Test func aGuestAndSomeoneWaitingForApprovalAreNeverAskedFor() async {
        for project in [shared("guest"), shared(status: "pending_approval")] {
            let h = MemberHarness(); defer { h.tearDown() }
            h.projects = [project]
            h.meetings = { [listed("m-1")] }
            let library = h.library()
            await library.refresh(force: true)
            await library.openMeetings(project.id)
            #expect(h.meetingListCalls == 0)
            #expect(library.meetings[project.id] == nil)
        }
    }

    @Test func aMeetingTheOwnerStoppedSharingLeavesTheListAndItsTextIsDropped() async {
        let h = MemberHarness(); defer { h.tearDown() }
        h.projects = [shared()]
        h.meetings = { [listed("m-1"), listed("m-2")] }
        let library = h.library()
        await library.refresh(force: true)
        let id = h.projects[0].id
        await library.openMeetings(id)
        await library.readMeeting(id, meetingId: "m-1")
        await library.readMeeting(id, meetingId: "m-2")
        // The list no longer has m-1: what was read of it goes with it.
        h.meetings = { [listed("m-2")] }
        await library.openMeetings(id)
        #expect(library.meetingTexts[SharedWithMeLibrary.textKey(id, "m-1")] == nil)
        #expect(library.meetingTexts[SharedWithMeLibrary.textKey(id, "m-2")] != nil)
        // m-2 is withdrawn while the person has it open: the read says so and the list loses it.
        h.meeting = { _ in throw refused(404, "meeting_not_found") }
        await library.readMeeting(id, meetingId: "m-2")
        #expect(library.meetingTexts[SharedWithMeLibrary.textKey(id, "m-2")] == .gone)
        #expect(library.meetings[id] == .loaded([]))
        // The same when the owner removed the transcript.
        h.meetings = { [listed("m-3")] }
        await library.openMeetings(id)
        h.meeting = { _ in throw refused(404, "transcript_removed") }
        await library.readMeeting(id, meetingId: "m-3")
        #expect(library.meetingTexts[SharedWithMeLibrary.textKey(id, "m-3")] == .gone)
    }

    @Test func withoutConnectionWhatWasLoadedStaysWithANoticeAndAnErrorIsNotAnEmptyList() async {
        let h = MemberHarness(); defer { h.tearDown() }
        h.projects = [shared()]
        // Never loaded: an error, not "no meetings".
        h.meetings = { throw URLError(.notConnectedToInternet) }
        let library = h.library()
        await library.refresh(force: true)
        let id = h.projects[0].id
        await library.openMeetings(id)
        #expect(library.meetings[id] == .failed(.offline))
        h.meetings = { [listed("m-1")] }
        await library.openMeetings(id)
        await library.readMeeting(id, meetingId: "m-1")
        h.meetings = { throw URLError(.notConnectedToInternet) }
        h.meeting = { _ in throw URLError(.timedOut) }
        await library.openMeetings(id)
        await library.readMeeting(id, meetingId: "m-1")
        #expect(library.meetings[id] == .savedCopy([listed("m-1")], .offline))
        guard case .savedCopy(let text, .offline) = library.meetingTexts[SharedWithMeLibrary.textKey(id, "m-1")] else {
            Issue.record("the text read earlier should still be shown, with a notice"); return
        }
        #expect(text.transcriptText.contains("m-1"))
        // A meeting never read, offline: an error with a way to retry.
        await library.readMeeting(id, meetingId: "m-9")
        #expect(library.meetingTexts[SharedWithMeLibrary.textKey(id, "m-9")] == .failed(.offline))
    }

    @Test func beingRemovedOrSigningOutLeavesNothingOfTheMeetings() async {
        let h = MemberHarness(); defer { h.tearDown() }
        h.projects = [shared()]
        h.meetings = { [listed("m-1")] }
        let library = h.library()
        await library.refresh(force: true)
        let id = h.projects[0].id
        await library.openMeetings(id)
        await library.readMeeting(id, meetingId: "m-1")
        // Removed from the project: the read is refused and everything of the project goes.
        h.meeting = { _ in throw ProjectContextClientError.membershipRevoked(projectId: "p-atlas", purgeCaches: true) }
        await library.readMeeting(id, meetingId: "m-1")
        #expect(library.projects.isEmpty && library.meetings.isEmpty && library.meetingTexts.isEmpty)
        #expect(library.removed.map(\.id) == [id])
        #expect((try? String(contentsOf: h.file, encoding: .utf8))?.contains("m-1") != true)

        // Signed out with a meeting on screen.
        let h2 = MemberHarness(); defer { h2.tearDown() }
        h2.projects = [shared()]
        h2.meetings = { [listed("m-1")] }
        let second = h2.library()
        await second.refresh(force: true)
        await second.openMeetings(id)
        await second.readMeeting(id, meetingId: "m-1")
        h2.account = nil
        await second.refresh(force: true)
        #expect(second.meetings.isEmpty && second.meetingTexts.isEmpty)
        // The session ended: the saved titles go too.
        let h3 = MemberHarness(); defer { h3.tearDown() }
        h3.projects = [shared()]
        h3.meetings = { [listed("m-1")] }
        let third = h3.library()
        await third.refresh(force: true)
        await third.openMeetings(id)
        h3.meetings = { throw refused(401, "unauthorized") }
        await third.openMeetings(id)
        #expect(third.meetings.isEmpty && third.projects.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h3.file.path))
    }

    @Test func aTranscriptIsShownAsItsCharactersNeverAsHeadingsOrMarkup() {
        let lines = SharedMarkdownLines.plain("# No es un título\n[enlace](https://x.example)\u{202E}\n\nNico: hola\u{0007}")
        #expect(lines.map(\.kind) == [.text, .text, .blank, .text])
        #expect(lines[0].text == "# No es un título")
        #expect(lines[1].text == "[enlace](https://x.example)")
        #expect(lines[3].text == "Nico: hola")
        // The summary keeps its headings, like the project's documents.
        #expect(SharedMarkdownLines.parse("# Resumen")[0].kind == .heading(1))
    }
}

@Suite("Meeting sharing · what an invitation promises")
struct MeetingSharingInvitationTextTests {
    @Test func meetingsAreNamedOnlyWhenTheProjectSharesThemAndNeverToAGuest() {
        for language in ["en", "es"] {
            PublicUICopy.$languageOverride.withValue(language) {
                let word = language == "es" ? "reuniones" : "meetings"
                #expect(InvitationText.whatYouWillSee(role: "member", sharesMeetings: true).contains(word))
                #expect(InvitationText.whatTheyWillSee(role: "admin", sharesMeetings: true).contains(word))
                #expect(!InvitationText.whatYouWillSee(role: "member", sharesMeetings: false).contains(word))
                #expect(!InvitationText.whatYouWillSee(role: "member").contains(word))
                #expect(!InvitationText.whatTheyWillSee(role: "member").contains(word))
                #expect(!InvitationText.whatYouWillSee(role: "guest", sharesMeetings: true).contains(word))
                #expect(!InvitationText.whatTheyWillSee(role: "guest", sharesMeetings: true).contains(word))
            }
        }
        #expect(inSpanish { InvitationText.whatTheyWillSee(role: "member", sharesMeetings: true) }.contains("Nunca el audio ni el video"))
        #expect(inSpanish { InvitationText.earlierMeetingsOption } == "También puede ver las reuniones anteriores")
    }

    @Test func anInvitationSaysWhetherTheProjectSharesMeetingsAndOlderServicesSayNothing() throws {
        var row: [String: Any] = [
            "invitationId": "i-1", "projectId": "p-1", "projectName": "Atlas", "ownerUserId": "u-1",
            "inviterEmail": "nico@imba.example", "targetEmail": "ana@imba.example", "role": "member",
            "requiresApproval": false, "createdAt": 1.0, "expiresAt": 2.0,
        ]
        #expect(try JSONDecoder().decode(PendingProjectInvitation.self, from: json(row)).sharesMeetings == nil)
        row["sharesMeetings"] = true
        #expect(try JSONDecoder().decode(PendingProjectInvitation.self, from: json(row)).sharesMeetings == true)
    }
}

extension SharedMeetingsMemberTests {
    @Test func sameRoleReinviteAndOutboxPurgeBothRetireSavedTitles() async throws {
        let h = MemberHarness(); defer { h.tearDown() }
        h.projects = [shared(), shared()]
        h.projects[1].projectId = "other"
        h.meetings = { [listed("m-secret")] }
        let library = h.library()
        let id = h.projects[0].id
        await library.refresh(force: true)
        await library.openMeetings(id)
        h.projects[0].cacheGrantVersion = "fresh-grant"
        await library.refresh(force: true)
        #expect(library.meetings[id] == nil)
        await library.openMeetings(id)
        library.invalidate(projectId: "p-atlas", accountKey: "different")
        #expect(library.meetings[id] != nil)
        library.invalidate(projectId: "p-atlas", accountKey: "cuenta-a")
        #expect(library.projects == [h.projects[1]])
        #expect(library.meetings[id] == nil)
        #expect(try !String(contentsOf: h.file, encoding: .utf8).contains("m-secret"))
    }

    @Test func narrowingAccessDiscardsSavedTitlesAndLateText() async throws {
        let h = MemberHarness(); defer { h.tearDown() }
        h.projects = [shared()]
        h.meetings = { [listed("m-secret")] }
        let library = h.library()
        let id = h.projects[0].id
        await library.refresh(force: true)
        await library.open(id)
        await library.openMeetings(id)
        h.meeting = { meetingId in
            h.projects = [shared("guest")]
            await library.refresh(force: true)
            return .init(meetingId: meetingId, title: "Late", startAt: since, summaryMd: "", transcriptText: "Secret")
        }
        await library.readMeeting(id, meetingId: "m-secret")
        #expect(library.meetings[id] == nil)
        #expect(library.meetingTexts.isEmpty)
        #expect(library.content[id] == nil)
        #expect(try !String(contentsOf: h.file, encoding: .utf8).contains("m-secret"))
    }
}
