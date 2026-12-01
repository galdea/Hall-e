import Testing
import Foundation
import GRDB
@testable import HallE

/// ADR 0009 §9 — a recording started on the Mac with no calendar event becomes
/// a meeting at the moment it starts, and is named afterwards without ever
/// interrupting the capture.
@Suite("Mac ad hoc meetings")
struct AdHocMeetingTests {
    /// 2026-12-02 14:30 in the test's own time zone.
    private let start = Date(timeIntervalSince1970: 1_796_000_000)
    private let madrid = TimeZone(identifier: "Europe/Madrid")!

    // MARK: - Placeholder title

    @Test func placeholderCarriesTheDateAndTimeInTheUserLanguage() {
        let spanish = AdHocMeeting.placeholderTitle(at: start, spanish: true, timeZone: madrid)
        let english = AdHocMeeting.placeholderTitle(at: start, spanish: false, timeZone: madrid)

        #expect(spanish.hasPrefix("Grabación — "))
        #expect(english.hasPrefix("Recording — "))

        // The month is formatted in the interface language, not HalleDate's
        // fixed POSIX locale, so the two titles differ beyond the first word.
        let stamp = DateFormatter()
        stamp.timeZone = madrid
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "d"
        let day = stamp.string(from: start)
        stamp.dateFormat = "HH:mm"
        let time = stamp.string(from: start)
        for title in [spanish, english] {
            #expect(title.contains("\(day) "))
            #expect(title.hasSuffix(", \(time)"))
        }
        #expect(spanish.dropFirst("Grabación — ".count) != english.dropFirst("Recording — ".count))
    }

    @Test func placeholderFollowsTheClockOfTheZoneItIsReadIn() {
        let madridTitle = AdHocMeeting.placeholderTitle(at: start, spanish: true, timeZone: madrid)
        let santiago = AdHocMeeting.placeholderTitle(at: start, spanish: true,
                                                     timeZone: TimeZone(identifier: "America/Santiago")!)
        #expect(madridTitle != santiago)
    }

    // MARK: - The meeting exists at once

    /// The meeting value is stamped with the start moment, persisted with the
    /// `LocalCaptureEvent` pattern, and reachable from the agenda as an ordinary
    /// local event — no parallel "recording without a meeting" model.
    @Test func recordingWithoutACalendarEventBecomesAPersistedMeeting() throws {
        let database = try AppDatabase(inMemory: true)
        let meeting = LocalCaptureEvent(adHocTitle: AdHocMeeting.placeholderTitle(at: start), startedAt: start)
        try database.dbQueue.write { db in try meeting.insert(db) }

        let stored = try database.dbQueue.read { db in try LocalCaptureEvent.fetchOne(db, key: meeting.id) }
        #expect(stored?.startTs == start)
        #expect(stored?.endTs == start.addingTimeInterval(60 * 60))
        #expect(stored?.unifiedEvent.dedupKey == "local:\(meeting.id)")
        #expect(stored?.isAdHoc == true)
        #expect(stored?.provider == "manual")
        // The local mark ADR 0009 §10 needs: this device created this meeting.
        #expect(stored?.identityKey == "manual:\(meeting.id)")
        // Calendar sync owns neither table.
        let other = try database.dbQueue.read { db in
            (try CalendarEvent.fetchCount(db), try UnifiedEvent.fetchCount(db))
        }
        #expect(other == (0, 0))
    }

    /// A browser-call capture keeps its call identity; only a manual start is
    /// ad hoc, so the deletion scope rule can tell them apart.
    @Test func aCallCaptureIsNotMarkedAdHoc() {
        let identity = CallIdentity(provider: .googleMeet, normalizedURL: "https://meet.google.com/abc-defg-hij")
        let call = LocalCaptureEvent(identity: identity, title: "Team sync", startedAt: start)
        #expect(!call.isAdHoc)
        #expect(AdHocMeeting.isAdHoc(identityKey: AdHocMeeting.identityKey(id: "x")))
    }

    /// The capture must run before anything else, and the name must be asked
    /// for only once it does.
    @Test func recordingStartsBeforeTheMeetingIsWrittenAndBeforeTheNamePrompt() async {
        actor Trace {
            private(set) var steps: [String] = []
            func add(_ step: String) { steps.append(step) }
        }
        let trace = Trace()
        let captured = UUID()
        let outcome = await AdHocMeeting.start(
            enteredName: "  ", now: start,
            startCapture: { _, event in
                await trace.add("capture:\(event.dedupKey)")
                return captured
            },
            persist: { _ in await trace.add("persist") },
            askForName: { _, _ in Task { await trace.add("prompt") } })

        #expect(outcome.sessionID == captured)
        #expect(outcome.persisted)
        #expect(outcome.askedForName)
        #expect(outcome.meeting.title == AdHocMeeting.placeholderTitle(at: start))
        // `askForName` hands off to the main actor, so only the first two steps
        // are strictly ordered; what matters is that capture precedes both.
        let steps = await trace.steps
        #expect(steps.first == "capture:local:\(outcome.meeting.id)")
        #expect(steps.contains("persist"))
        #expect(steps.firstIndex(of: "persist") ?? 0 > 0)
    }

    /// The capture is the only thing that cannot be lost: a meeting that fails
    /// to persist is reported, and the recording carries on.
    @Test func aFailedMeetingWriteDoesNotStopTheRecording() async {
        struct Boom: Error {}
        var reported = 0
        let outcome = await AdHocMeeting.start(
            enteredName: nil, now: start,
            startCapture: { _, _ in UUID() },
            persist: { _ in throw Boom() },
            askForName: { _, _ in },
            reportPersistFailure: { _ in reported += 1 })

        #expect(outcome.sessionID != nil)
        #expect(!outcome.persisted)
        #expect(reported == 1)
    }

    /// A capture that never started leaves no meeting and asks nothing.
    @Test func nothingIsCreatedWhenTheRecorderRefusesToStart() async {
        var persisted = false
        var prompted = false
        let outcome = await AdHocMeeting.start(
            enteredName: nil, now: start,
            startCapture: { _, _ in nil },
            persist: { _ in persisted = true },
            askForName: { _, _ in prompted = true })

        #expect(outcome.sessionID == nil)
        #expect(!persisted)
        #expect(!prompted)
    }

    /// A name typed before Record is the name; the prompt is not shown twice.
    @Test func aNameTypedUpFrontSkipsThePrompt() async {
        var prompted = false
        let outcome = await AdHocMeeting.start(
            enteredName: "  Revisión de resultados  ", now: start,
            startCapture: { _, _ in UUID() },
            persist: { _ in },
            askForName: { _, _ in prompted = true })

        #expect(outcome.meeting.title == "Revisión de resultados")
        #expect(!prompted)
        #expect(!outcome.askedForName)
    }

    // MARK: - Open end

    /// The persisted placeholder is start + 60 min so `end > start` holds, but
    /// the capture itself has no scheduled end: an ad hoc recording has no
    /// planned finish, and `stopRecordingAtScheduledEnd` must not cut it off at
    /// the placeholder hour.
    @Test func theCaptureHasNoScheduledEndEvenThoughTheMeetingHasAPlaceholderHour() {
        let meeting = LocalCaptureEvent(adHocTitle: "Grabación", startedAt: Date())
        #expect(meeting.endTs == AdHocMeeting.placeholderEnd(start: meeting.startTs))

        let event = AdHocMeeting.recordingEvent(for: meeting)
        #expect(event.dedupKey == meeting.unifiedEvent.dedupKey)
        #expect(event.endTs == event.startTs)
        #expect(RecordingSession(event: event, notePath: nil, sourceKind: .manual).scheduledEndAt == nil)
    }

    /// Stop replaces the placeholder hour with the real end, never leaving an
    /// end that is not after the start.
    @Test func stopReplacesThePlaceholderEndWithAFloorOfOneMinute() async throws {
        let database = try AppDatabase(inMemory: true)
        let meeting = LocalCaptureEvent(adHocTitle: "Grabación", startedAt: start)
        try await LocalCaptureEventStore.shared.persist(adHoc: meeting, database: database)

        await LocalCaptureEventStore.shared.finish(id: meeting.id, at: start.addingTimeInterval(9),
                                                   minimumDuration: AdHocMeeting.minimumDuration,
                                                   database: database)
        let short = try await database.dbQueue.read { db in try LocalCaptureEvent.fetchOne(db, key: meeting.id) }
        #expect(short?.endTs == start.addingTimeInterval(60))

        await LocalCaptureEventStore.shared.finish(id: meeting.id, at: start.addingTimeInterval(2_400),
                                                   minimumDuration: AdHocMeeting.minimumDuration,
                                                   database: database)
        let real = try await database.dbQueue.read { db in try LocalCaptureEvent.fetchOne(db, key: meeting.id) }
        #expect(real?.endTs == start.addingTimeInterval(2_400))

        #expect(AdHocMeeting.finalEnd(start: start, stoppedAt: start) == start.addingTimeInterval(60))
    }

    // MARK: - Naming afterwards

    @Test func skippingOrDismissingThePromptKeepsThePlaceholder() async throws {
        let database = try AppDatabase(inMemory: true)
        let placeholder = AdHocMeeting.placeholderTitle(at: start)
        let meeting = LocalCaptureEvent(adHocTitle: placeholder, startedAt: start)
        try await LocalCaptureEventStore.shared.persist(adHoc: meeting, database: database)

        // Skip, an empty field, whitespace and the untouched placeholder are
        // all "keep the placeholder".
        for answer in [nil, "", "   ", placeholder] {
            #expect(AdHocMeeting.typedName(answer, placeholder: placeholder) == nil)
            if let name = AdHocMeeting.typedName(answer, placeholder: placeholder) {
                await LocalCaptureEventStore.shared.rename(id: meeting.id, title: name, database: database)
            }
        }
        let stored = try await database.dbQueue.read { db in try LocalCaptureEvent.fetchOne(db, key: meeting.id) }
        #expect(stored?.title == placeholder)
        // And it is still editable later.
        await LocalCaptureEventStore.shared.rename(id: meeting.id, title: "Café con Ana", database: database)
        let named = try await database.dbQueue.read { db in try LocalCaptureEvent.fetchOne(db, key: meeting.id) }
        #expect(named?.title == "Café con Ana")
    }

    @Test func typedNamesAreTrimmedAndBounded() {
        #expect(AdHocMeeting.typedName(" Kickoff ", placeholder: "x") == "Kickoff")
        let long = String(repeating: "a", count: 400)
        #expect(AdHocMeeting.typedName(long, placeholder: "x")?.count == AdHocMeeting.maximumTitleLength)
    }

    /// The rename reaches the agenda row, the recording session and its
    /// snapshot, while the dedup key — which the note and the project
    /// assignment hang off — is untouched.
    @Test func renamePropagatesToTheMeetingAndItsRecordingWithoutMovingEitherOne() async throws {
        let database = try AppDatabase(inMemory: true)
        let placeholder = AdHocMeeting.placeholderTitle(at: start)
        let meeting = LocalCaptureEvent(adHocTitle: placeholder, startedAt: start)
        try await LocalCaptureEventStore.shared.persist(adHoc: meeting, database: database)

        var session = RecordingSession(event: AdHocMeeting.recordingEvent(for: meeting),
                                        notePath: "Hall-e/Inbox/2026-12-02 - Grabación - abc.md",
                                        sourceKind: .manual)
        session.eventSnapshot?.projectId = "Accurate"
        #expect(session.eventTitle == placeholder)

        await LocalCaptureEventStore.shared.rename(id: meeting.id, title: "Revisión de resultados",
                                                   database: database)
        let renamedSession = AdHocMeeting.renamed(session: session, to: "Revisión de resultados")
        let renamedMeeting = try await database.dbQueue.read { db in
            try LocalCaptureEvent.fetchOne(db, key: meeting.id)
        }

        #expect(renamedMeeting?.title == "Revisión de resultados")
        #expect(renamedSession.eventTitle == "Revisión de resultados")
        #expect(renamedSession.eventSnapshot?.title == "Revisión de resultados")
        // Identity, note and project assignment all survive the rename.
        #expect(renamedMeeting?.id == meeting.id)
        #expect(renamedMeeting?.unifiedEvent.dedupKey == session.eventDedupKey)
        #expect(renamedSession.eventDedupKey == session.eventDedupKey)
        #expect(renamedSession.notePath == session.notePath)
        #expect(renamedSession.eventSnapshot?.projectId == "Accurate")
        #expect(AdHocMeetingRenameService.localEventID(forDedupKey: session.eventDedupKey) == meeting.id)
    }

    /// Renaming a session reaches every recording of that meeting, so a second
    /// capture of the same ad hoc meeting is not left with the placeholder.
    @Test func everyRecordingOfTheMeetingTakesTheNewName() {
        let meeting = LocalCaptureEvent(adHocTitle: "Grabación", startedAt: start)
        let event = AdHocMeeting.recordingEvent(for: meeting)
        let sessions = [RecordingSession(event: event, notePath: nil, sourceKind: .manual),
                        RecordingSession(event: event, notePath: nil, sourceKind: .manual)]
        let renamed = sessions.map { AdHocMeeting.renamed(session: $0, to: "Comité") }
        #expect(renamed.allSatisfy { $0.eventTitle == "Comité" })
        #expect(Set(renamed.map(\.eventDedupKey)) == [event.dedupKey])
    }

    // MARK: - Calendar recordings are unchanged

    /// A recording started from a calendar event creates no ad hoc meeting, is
    /// not renameable through this path, and keeps its scheduled end.
    @Test func calendarMeetingRecordingsAreUntouched() {
        let event = UnifiedEvent(dedupKey: "google:abc", title: "Comité semanal",
                                 startTs: Date(), endTs: Date().addingTimeInterval(3_600),
                                 isAllDay: false, status: "confirmed", effectiveResponse: "accepted",
                                 meetingURL: "https://meet.google.com/abc-defg-hij", location: nil,
                                 descriptionText: nil, htmlLink: nil, organizerEmail: nil,
                                 attendeesJSON: nil, iCalUID: nil, winnerAccountEmail: "a@example.com",
                                 projectId: "Accurate", projectConfidence: nil, sourcesJSON: "[]")
        let session = RecordingSession(event: event, notePath: nil, sourceKind: .calendarMeeting)

        #expect(AdHocMeetingRenameService.localEventID(forDedupKey: session.eventDedupKey) == nil)
        #expect(session.scheduledEndAt == event.endTs)
        #expect(session.eventTitle == "Comité semanal")
    }

    /// Nor is a WhatsApp or browser-call capture renamed through the ad hoc
    /// path, even though it also has no calendar event.
    @Test func onlyManualCapturesOfALocalMeetingAreRenameableHere() {
        let whatsApp = CallEvent.makeWhatsAppCall(at: start)
        #expect(AdHocMeetingRenameService.localEventID(forDedupKey: whatsApp.dedupKey) == nil)

        let identity = CallIdentity(provider: .googleMeet, normalizedURL: "https://meet.google.com/abc-defg-hij")
        let call = LocalCaptureEvent(identity: identity, title: "Team sync", startedAt: start)
        let callSession = RecordingSession(event: call.unifiedEvent, notePath: nil, sourceKind: .chromeCall)
        // The dedup key is local, but the capture is a call, not an ad hoc start.
        #expect(AdHocMeetingRenameService.localEventID(forDedupKey: callSession.eventDedupKey) == call.id)
        #expect(callSession.sourceKind != .manual)
    }

    // MARK: - Older builds

    /// `eventTitle` became mutable for the rename; a `session.json` written by
    /// a build that predates ad hoc meetings must still decode unchanged.
    @Test func sessionsWrittenByOlderBuildsStillDecode() throws {
        let json = """
        {"id":"7E4B4E9A-6E58-4E1B-9B55-7B0E8F2B1A33",
         "eventDedupKey":"manual:5C1D6E4F-0000-4E1B-9B55-7B0E8F2B1A33",
         "eventTitle":"Grabación — 18:04",
         "micFileName":"mic.m4a",
         "startedAt":781000000,
         "state":{"completed":{}},
         "transcriptStatus":"completed",
         "slug":"2026-08-04-1804-Grabacion-7e4b"}
        """
        let session = try JSONDecoder().decode(RecordingSession.self, from: Data(json.utf8))

        #expect(session.eventTitle == "Grabación — 18:04")
        #expect(session.eventDedupKey == "manual:5C1D6E4F-0000-4E1B-9B55-7B0E8F2B1A33")
        #expect(session.sourceKind == nil)
        #expect(session.eventSnapshot == nil)
        #expect(session.localCaptureEventID == nil)
        // An old ephemeral `manual:` key is not a local meeting, so the rename
        // path leaves those recordings alone instead of writing a stray row.
        #expect(AdHocMeetingRenameService.localEventID(forDedupKey: session.eventDedupKey) == nil)
        // It still round-trips through the now-mutable field.
        let again = try JSONDecoder().decode(RecordingSession.self,
                                             from: JSONEncoder().encode(session))
        #expect(again.eventTitle == session.eventTitle)
    }
}
