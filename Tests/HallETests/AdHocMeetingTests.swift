import Testing
import Foundation
import GRDB
@testable import HallE

/// ADR 0009 §9 — a recording started on the Mac with no calendar event becomes
/// a meeting at the moment it starts, and is named afterwards without ever
/// interrupting the capture.
@Suite("Mac ad hoc meetings")
struct AdHocMeetingTests {
    /// 2026-11-30 00:53 UTC — a fixed instant, read in whichever zone a test names.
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
        final class Trace { var steps: [String] = [] }
        let trace = Trace()
        let captured = UUID()
        let outcome = await AdHocMeeting.start(
            enteredName: "  ", now: start,
            startCapture: { _, event in
                trace.steps.append("capture:\(event.dedupKey)")
                return captured
            },
            persist: { _ in trace.steps.append("persist") },
            askForName: { _, _ in trace.steps.append("prompt") })

        #expect(outcome.sessionID == captured)
        #expect(outcome.persisted)
        #expect(outcome.askedForName)
        // Whitespace is not a name, so the meeting keeps the placeholder.
        #expect(outcome.meeting.title == AdHocMeeting.placeholderTitle(at: start))
        // The capture is first and the prompt is last: the microphone is never
        // waiting on the meeting or on the user answering.
        #expect(trace.steps == ["capture:local:\(outcome.meeting.id)", "persist", "prompt"])
        #expect(outcome.meeting.startTs == start)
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

    /// The propagation itself: every saved recording of this meeting takes the
    /// new title on disk, its note is retitled once, and an unrelated recording
    /// is left exactly as it was.
    @Test @MainActor func renameRewritesEveryRecordingOfTheMeetingAndItsNoteOnly() async throws {
        let root = try TemporaryRecordingsRoot()
        defer { root.cleanUp() }
        let meeting = LocalCaptureEvent(adHocTitle: AdHocMeeting.placeholderTitle(at: start), startedAt: start)
        let event = AdHocMeeting.recordingEvent(for: meeting, accountEmail: "me@example.com")
        let note = "Hall-e/Inbox/2026-12-02 - Grabacion - abc.md"

        var first = RecordingSession(event: event, notePath: note, sourceKind: .manual)
        first.folderPath = "Unclassified/first"
        var second = RecordingSession(event: event, notePath: note, sourceKind: .manual)
        second.folderPath = "Unclassified/second"
        let other = UnifiedEvent(dedupKey: "google:zzz", title: "Comité semanal", startTs: start,
                                 endTs: start.addingTimeInterval(3_600), isAllDay: false,
                                 status: "confirmed", winnerAccountEmail: "me@example.com",
                                 sourcesJSON: "[]")
        var unrelated = RecordingSession(event: other, notePath: "Hall-e/Meetings/other.md",
                                          sourceKind: .calendarMeeting)
        unrelated.folderPath = "Accurate/unrelated"
        for session in [first, second, unrelated] { try root.write(session) }

        var retitled: [String: String] = [:]
        let paths = await AdHocMeetingRenameService.propagate(
            title: "Revisión de resultados", dedupKey: event.dedupKey,
            recordingsDirectory: root.url, retitleNote: { path, title in retitled[path] = title })

        let saved = RecordingStore.sessions(in: root.url)
        let byID = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
        #expect(byID[first.id]?.eventTitle == "Revisión de resultados")
        #expect(byID[second.id]?.eventTitle == "Revisión de resultados")
        #expect(byID[first.id]?.eventSnapshot?.title == "Revisión de resultados")
        // The note is identified by its event id, so one note, retitled once.
        #expect(paths == [note])
        #expect(retitled == [note: "Revisión de resultados"])
        // Nothing else moved: same key, same note, same folder, same account.
        #expect(byID[first.id]?.eventDedupKey == event.dedupKey)
        #expect(byID[first.id]?.notePath == note)
        #expect(byID[first.id]?.folderPath == "Unclassified/first")
        #expect(byID[first.id]?.eventSnapshot?.winnerAccountEmail == "me@example.com")
        // The calendar recording is untouched.
        #expect(byID[unrelated.id]?.eventTitle == "Comité semanal")
        #expect(byID[unrelated.id]?.eventSnapshot?.title == "Comité semanal")
    }

    /// A live capture is owned by `RecordingService`; propagation must not
    /// re-save a stale copy of it from disk.
    @Test @MainActor func propagationLeavesTheLiveCaptureToTheRecorder() async throws {
        let root = try TemporaryRecordingsRoot()
        defer { root.cleanUp() }
        let meeting = LocalCaptureEvent(adHocTitle: "Grabación", startedAt: start)
        var live = RecordingSession(event: AdHocMeeting.recordingEvent(for: meeting),
                                     notePath: nil, sourceKind: .manual)
        live.folderPath = "Unclassified/live"
        try root.write(live)

        await AdHocMeetingRenameService.propagate(title: "Comité", dedupKey: live.eventDedupKey,
                                                   liveSessionID: live.id,
                                                   recordingsDirectory: root.url,
                                                   retitleNote: { _, _ in })
        #expect(RecordingStore.sessions(in: root.url).first?.eventTitle == "Grabación")
    }

    // MARK: - Calendar recordings are unchanged

    /// A recording started from a calendar event creates no ad hoc meeting, is
    /// not renameable through this path, and keeps its scheduled end.
    @Test @MainActor func calendarMeetingRecordingsAreUntouched() async {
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
        #expect(!AdHocMeetingRenameService.canRename(session))
        // The refusal happens before any shared state is touched.
        await #expect(throws: AdHocMeetingRenameService.RenameError.notAdHoc) {
            try await AdHocMeetingRenameService.rename(session: session, to: "Otra cosa")
        }
    }

    /// Nor is a WhatsApp or browser-call capture renamed through the ad hoc
    /// path, even though it also has no calendar event.
    @Test @MainActor func onlyManualCapturesOfALocalMeetingAreRenameableHere() async {
        let whatsApp = CallEvent.makeWhatsAppCall(at: start)
        #expect(AdHocMeetingRenameService.localEventID(forDedupKey: whatsApp.dedupKey) == nil)

        let identity = CallIdentity(provider: .googleMeet, normalizedURL: "https://meet.google.com/abc-defg-hij")
        let call = LocalCaptureEvent(identity: identity, title: "Team sync", startedAt: start)
        let callSession = RecordingSession(event: call.unifiedEvent, notePath: nil, sourceKind: .chromeCall)
        // The dedup key is local, but the capture is a call, not an ad hoc start.
        #expect(AdHocMeetingRenameService.localEventID(forDedupKey: callSession.eventDedupKey) == call.id)
        #expect(callSession.sourceKind != .manual)
        #expect(!AdHocMeetingRenameService.canRename(callSession))
        await #expect(throws: AdHocMeetingRenameService.RenameError.notAdHoc) {
            try await AdHocMeetingRenameService.rename(session: callSession, to: "Otro nombre")
        }
    }

    /// Whitespace, an empty field and the untouched placeholder return before
    /// the rename reaches the store at all — the session UI's Save on an
    /// unchanged field is a no-op, not an error and not a write.
    @Test @MainActor func renamingAnAdHocMeetingToNothingReturnsWithoutWriting() async throws {
        let meeting = LocalCaptureEvent(adHocTitle: AdHocMeeting.placeholderTitle(at: start), startedAt: start)
        let session = RecordingSession(event: AdHocMeeting.recordingEvent(for: meeting),
                                        notePath: nil, sourceKind: .manual)
        #expect(AdHocMeetingRenameService.canRename(session))
        // Reaching the shared store would need the real library and database;
        // these all return before that, so the call is both safe and silent.
        for answer in ["", "   ", "\n", session.eventTitle] {
            try await AdHocMeetingRenameService.rename(session: session, to: answer)
        }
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

/// A recordings library under the temporary directory, so nothing here reads or
/// writes the real one.
private struct TemporaryRecordingsRoot {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-adhoc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url) }

    func write(_ session: RecordingSession) throws {
        var folder = url
        for part in (session.folderPath ?? session.slug).split(separator: "/") {
            folder.appendPathComponent(String(part))
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(session).write(to: folder.appendingPathComponent("session.json"))
    }
}
