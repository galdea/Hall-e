import Foundation

// The owner's side of "share this project's meetings" (ADR 0012 revision 4).
//
// Nothing is copied: sharing a meeting tells the account service that the members of a project
// may read the transcript the owner's account already stores, plus the summary this Mac already
// has, if it has one. It happens only for projects whose owner turned the switch on, only for
// meetings the service itself has in that project, and never for a meeting marked private.

// MARK: - What the service says

/// `GET context/shared-meetings/mine`: the projects this person owns that have the switch on, what
/// is shared in each, and every meeting they marked private.
struct OwnerSharingStatus: Decodable, Equatable, Sendable {
    struct Shared: Decodable, Equatable, Sendable {
        var meetingId: String
        var recordingId: String?
        var hasSummary: Bool?
    }
    struct ProjectRow: Decodable, Equatable, Sendable {
        var projectId: String
        var sharingSince: String?
        var shared: [Shared]
    }
    var projects: [ProjectRow]
    var privateMeetingIds: [String]
}

/// One meeting of the owner's that could be shared.
struct MeetingSharingCandidate: Equatable, Sendable {
    /// The project the service has the meeting in, by the account's id.
    var projectId: String
    var meetingId: String
    var recordingId: String
    var title: String
    var startAt: Date
    /// Every other id this meeting may have been marked private under: the calendar event's key
    /// and its copy in the account. A recording made on this Mac has an id of its own, so the
    /// private mark of its event would otherwise not be found.
    var privacyKeys: [String] = []
    /// The summary this Mac already has. Never produced for the occasion.
    var summary: String?
    /// Why this Mac will not share it, however much it should be shared. Said to the owner.
    var hold: Hold?

    enum Hold: Equatable, Sendable {
        /// Recorded on another Mac: only that Mac knows whether its calendar event is private.
        case recordedOnAnotherMac
        /// Its calendar event cannot be found here, so a private mark on it could not be seen.
        case privacyUnknown
        /// The recording is on this Mac and its transcript is not in the account.
        case transcriptSyncOff, tooLong, notAccepted, notUploadedYet
    }
}

// MARK: - Deciding what to do

enum MeetingSharingPlan {
    struct Outcome: Equatable {
        /// Meetings private under another id: the mark is repeated under the meeting's own id, so
        /// the service refuses and retires them by itself from then on.
        var markPrivate: [MeetingSharingCandidate] = []
        var share: [MeetingSharingCandidate] = []
        /// Meetings that should be shared and that this Mac cannot share; each has its reason.
        var held: [MeetingSharingCandidate] = []
        /// Per project: shared now, and held before the switch was turned on and not shared.
        var sharedCount: [String: Int] = [:]
        var older: [String: Int] = [:]
    }

    static func key(_ id: String) -> String { id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// Whether the meeting is private under any id it could have been marked with.
    static func isPrivate(_ candidate: MeetingSharingCandidate, privateIds: Set<String>) -> Bool {
        privateIds.contains(key(candidate.meetingId)) || candidate.privacyKeys.contains { privateIds.contains(key($0)) }
    }

    static func make(status: OwnerSharingStatus, candidates: [MeetingSharingCandidate],
                     includingOlderOf olderProject: String? = nil) -> Outcome {
        var outcome = Outcome()
        let privateIds = Set(status.privateMeetingIds.map(key))
        for project in status.projects {
            let projectKey = key(project.projectId)
            // No moment the switch was turned on means it is not on: nothing is shared.
            guard let since = project.sharingSince.flatMap(AccountMeeting.date) else { continue }
            let shared = Dictionary(project.shared.map { (key($0.meetingId), $0) }, uniquingKeysWith: { first, _ in first })
            outcome.sharedCount[projectKey] = shared.count
            for candidate in candidates where key(candidate.projectId) == projectKey {
                if isPrivate(candidate, privateIds: privateIds) {
                    if !privateIds.contains(key(candidate.meetingId)) { outcome.markPrivate.append(candidate) }
                    continue
                }
                if candidate.hold != nil {
                    // Never sent by this Mac. Shown only where it would otherwise have been shared.
                    if shared[key(candidate.meetingId)] != nil { continue }
                    if candidate.startAt >= since || olderProject.map(key) == projectKey { outcome.held.append(candidate) }
                    else { outcome.older[projectKey, default: 0] += 1 }
                    continue
                }
                if let already = shared[key(candidate.meetingId)] {
                    let summaryArrived = already.hasSummary != true && candidate.summary != nil
                    let otherRecording = already.recordingId.map { key($0) != key(candidate.recordingId) } ?? false
                    if summaryArrived || otherRecording { outcome.share.append(candidate) }
                } else if candidate.startAt >= since || olderProject.map(key) == projectKey {
                    outcome.share.append(candidate)
                } else {
                    outcome.older[projectKey, default: 0] += 1
                }
            }
        }
        return outcome
    }
}

// MARK: - Doing it

@MainActor
struct MeetingSharingServices {
    /// Identifies the session's account, or nil when nobody is signed in or shared projects are off.
    var accountKey: () -> String?
    var status: () async throws -> OwnerSharingStatus
    /// The owner's meetings in these projects that have a stored transcript.
    var candidates: (Set<String>) async -> [MeetingSharingCandidate]
    var share: (MeetingSharingCandidate) async throws -> Void
    var markPrivate: (MeetingSharingCandidate) async throws -> Void
    var now: () -> Date = { Date() }
}

@MainActor
@Observable
final class ProjectMeetingSharing {
    struct Failure: Equatable, Identifiable {
        var meetingId: String
        var title: String
        var message: String
        var id: String { meetingId }
    }

    struct ProjectState: Equatable {
        var sharedCount = 0
        /// Meetings from before the switch was turned on, not shared.
        var olderNotShared = 0
        /// Meetings that should be shared and are not yet: the pass was cut short.
        var waiting = 0
        var failures: [Failure] = []
    }

    /// At most this many writes per pass; the rest goes on the next sync or "Reintentar".
    static let writesPerPass = 40

    /// By the account's project id, lower-cased. A project absent from here has the switch off,
    /// or is not this person's to share.
    private(set) var projects: [String: ProjectState] = [:]
    /// Why the last pass could not finish, said to the owner. Nil when it did.
    private(set) var problem: String?
    private(set) var running = false
    private(set) var checkedAt: Date?

    @ObservationIgnored private let services: MeetingSharingServices
    @ObservationIgnored private var heldFor: String?
    @ObservationIgnored private var again = false
    @ObservationIgnored private var olderRequested: Set<String> = []

    init(services: MeetingSharingServices) { self.services = services }

    func state(for projectId: String) -> ProjectState? { projects[MeetingSharingPlan.key(projectId)] }

    /// Shares what should be shared. `includingOlderOf` is the owner pressing "share the earlier
    /// meetings" for one project: it is asked for once and never remembered.
    func run(includingOlderOf olderProject: String? = nil) async {
        if let olderProject { olderRequested.insert(MeetingSharingPlan.key(olderProject)) }
        guard !running else { again = true; return }
        running = true
        defer { running = false }
        repeat {
            again = false
            await pass()
        } while again
    }

    private func pass() async {
        guard let key = services.accountKey() else { forget(); return }
        if heldFor != key { forget(); heldFor = key }
        let older = olderRequested
        olderRequested = []
        do {
            var status = try await services.status()
            guard stillOn(key) else { return }
            let projectIds = Set(status.projects.map { MeetingSharingPlan.key($0.projectId) })
            guard !projectIds.isEmpty else { projects = [:]; problem = nil; checkedAt = services.now(); return }
            let candidates = await services.candidates(projectIds)
            guard stillOn(key) else { return }
            var failures: [String: [Failure]] = [:]
            var interruption: String?
            var writes = 0
            // One project's earlier meetings at a time is all the button can ask for.
            let plan = MeetingSharingPlan.make(status: status, candidates: candidates, includingOlderOf: older.first)
            for candidate in plan.held {
                failures[MeetingSharingPlan.key(candidate.projectId), default: []].append(
                    Failure(meetingId: candidate.meetingId, title: candidate.title,
                            message: MeetingSharingCopy.held(candidate.hold ?? .privacyUnknown)))
            }
            // Private marks first: a meeting is never offered before its mark is in place.
            var refusedPrivate = Set<String>()
            for candidate in plan.markPrivate {
                do { try await services.markPrivate(candidate); writes += 1 }
                catch {
                    refusedPrivate.insert(candidate.meetingId)
                    if let stop = Self.interruption(error) { interruption = stop; break }
                    failures[MeetingSharingPlan.key(candidate.projectId), default: []].append(
                        Failure(meetingId: candidate.meetingId, title: candidate.title, message: MeetingSharingCopy.privateMarkFailed))
                }
                guard stillOn(key) else { return }
            }
            if interruption == nil {
                for candidate in plan.share {
                    if writes >= Self.writesPerPass { break }
                    do { try await services.share(candidate); writes += 1 }
                    catch {
                        if let stop = Self.interruption(error) { interruption = stop; break }
                        if let message = MeetingSharingCopy.failure(error) {
                            failures[MeetingSharingPlan.key(candidate.projectId), default: []].append(
                                Failure(meetingId: candidate.meetingId, title: candidate.title, message: message))
                        }
                    }
                    guard stillOn(key) else { return }
                }
            }
            // What is true now is what the service says after the writes.
            if writes > 0 {
                status = try await services.status()
                guard stillOn(key) else { return }
            }
            let after = MeetingSharingPlan.make(status: status, candidates: candidates)
            var next: [String: ProjectState] = [:]
            for project in status.projects where project.sharingSince != nil {
                let id = MeetingSharingPlan.key(project.projectId)
                let failed = failures[id] ?? []
                next[id] = ProjectState(
                    sharedCount: after.sharedCount[id] ?? 0,
                    olderNotShared: after.older[id] ?? 0,
                    waiting: after.share.filter { candidate in
                        MeetingSharingPlan.key(candidate.projectId) == id && !failed.contains { $0.meetingId == candidate.meetingId }
                    }.count,
                    failures: failed
                )
            }
            projects = next
            problem = interruption
            checkedAt = services.now()
        } catch {
            guard stillOn(key) else { return }
            // Nothing was decided: what was known stays on screen, with the reason.
            problem = Self.interruption(error) ?? MeetingSharingCopy.couldNotCheck(error)
        }
    }

    /// An error that ends the pass instead of belonging to one meeting.
    private static func interruption(_ error: Error) -> String? {
        if error is URLError { return MeetingSharingCopy.offline }
        guard let client = error as? ProjectContextClientError, case .apiError(let status, let code) = client else { return nil }
        if status == 429 { return MeetingSharingCopy.continuesLater }
        if status == 401 { return SharedWithMeProblem.sessionExpired.message }
        if code == "shared_projects_disabled" { return SharedWithMeProblem.featureOff.message }
        if status >= 500 { return SharedWithMeProblem.busy.message }
        return nil
    }

    private func stillOn(_ key: String) -> Bool {
        guard heldFor == key, services.accountKey() == key else { forget(); return false }
        return true
    }

    private func forget() {
        projects = [:]; problem = nil; checkedAt = nil; heldFor = nil; olderRequested = []
    }
}

// MARK: - Words

enum MeetingSharingCopy {
    static var boxTitle: String { PublicUICopy.text("Project meetings", "Reuniones del proyecto") }
    static var switchTitle: String {
        PublicUICopy.text("Share this project's meetings", "Compartir las reuniones de este proyecto")
    }
    static var help: String {
        PublicUICopy.text(
            "Off unless you turn it on. While it is on, the meetings of this project you record from now on are shared with its members when they end: the transcript as text, and the summary if there already is one. Never the audio or the video, never a meeting you mark as private, and guests see none. If you turn it off, or mark a meeting private, members stop seeing it; what someone already read cannot be taken back.",
            "Apagado mientras no lo enciendas. Con esto encendido, las reuniones de este proyecto que grabes desde ahora se comparten con sus miembros al terminar: la transcripción como texto, y el resumen si ya existe. Nunca el audio ni el video, nunca una reunión que marques como privada, y los invitados no ven ninguna. Si lo apagas, o marcas una reunión como privada, los miembros dejan de verla; lo que alguien ya leyó no se puede recuperar."
        )
    }
    static var ownerOnly: String {
        PublicUICopy.text("Only the project's owner can share its meetings.",
                          "Solo el dueño del proyecto puede compartir sus reuniones.")
    }
    static func sharedCount(_ count: Int) -> String {
        switch count {
        case 0: return PublicUICopy.text("No meeting shared yet.", "Aún no hay reuniones compartidas.")
        case 1: return PublicUICopy.text("1 meeting shared.", "1 reunión compartida.")
        default: return PublicUICopy.text("\(count) meetings shared.", "\(count) reuniones compartidas.")
        }
    }
    static func waiting(_ count: Int) -> String {
        count == 1
            ? PublicUICopy.text("1 meeting is still to be shared.", "Falta compartir 1 reunión.")
            : PublicUICopy.text("\(count) meetings are still to be shared.", "Falta compartir \(count) reuniones.")
    }
    static func older(_ count: Int) -> String {
        count == 1
            ? PublicUICopy.text("1 earlier meeting of this project is not shared.",
                                "Hay 1 reunión anterior de este proyecto sin compartir.")
            : PublicUICopy.text("\(count) earlier meetings of this project are not shared.",
                                "Hay \(count) reuniones anteriores de este proyecto sin compartir.")
    }
    static var shareOlder: String {
        PublicUICopy.text("Share the earlier meetings", "Compartir las reuniones anteriores")
    }
    static var retry: String { PublicUICopy.text("Try again", "Reintentar") }
    static func more(_ count: Int) -> String { PublicUICopy.text("…and \(count) more.", "…y \(count) más.") }
    static var notShared: String { PublicUICopy.text("Not shared:", "No se compartió:") }
    static var offline: String {
        PublicUICopy.text("No connection: the meetings will be shared when it comes back.",
                          "Sin conexión: las reuniones se compartirán cuando vuelva.")
    }
    static var continuesLater: String {
        PublicUICopy.text("The service asked to slow down. Sharing continues on the next sync.",
                          "El servicio pidió ir más lento. Se sigue compartiendo en la próxima sincronización.")
    }
    static var privateMarkFailed: String {
        PublicUICopy.text("It is marked private and that could not be saved for its recording. It was not shared.",
                          "Está marcada como privada y eso no se pudo guardar para su grabación. No se compartió.")
    }
    static func couldNotCheck(_ error: Error) -> String {
        PublicUICopy.text("Could not check what is shared. (\(error.localizedDescription))",
                          "No se pudo comprobar qué está compartido. (\(error.localizedDescription))")
    }

    static func held(_ hold: MeetingSharingCandidate.Hold) -> String {
        switch hold {
        case .recordedOnAnotherMac:
            return PublicUICopy.text("Recorded on another Mac: it is shared from that Mac.",
                                     "Grabada en otro Mac: se comparte desde ese Mac.")
        case .privacyUnknown:
            return PublicUICopy.text("Its calendar event could not be found on this Mac, so it could not be checked whether it is private. It was not shared.",
                                     "No se encontró su evento del calendario en este Mac, así que no se pudo comprobar si es privada. No se compartió.")
        case .transcriptSyncOff:
            return PublicUICopy.text("Its transcript is not in your account: transcript sync is off on this Mac. Turn it on to share it.",
                                     "Su transcripción no está en tu cuenta: la sincronización de transcripciones está apagada en este Mac. Enciéndela para compartirla.")
        case .tooLong:
            return PublicUICopy.text("Too long to share: its transcript is over the size your account stores.",
                                     "Demasiado larga para compartir: su transcripción supera el tamaño que guarda tu cuenta.")
        case .notAccepted:
            return PublicUICopy.text("Your account did not accept its transcript, so it cannot be shared.",
                                     "Tu cuenta no aceptó su transcripción, así que no se puede compartir.")
        case .notUploadedYet:
            return PublicUICopy.text("Its transcript has not been saved to your account yet. It will be shared after that.",
                                     "Su transcripción aún no se guarda en tu cuenta. Se compartirá después de eso.")
        }
    }

    /// What to tell the owner about one meeting that was not shared; nil when the refusal only
    /// says the meeting should not be shared after all (switched off or made private meanwhile).
    static func failure(_ error: Error) -> String? {
        guard let client = error as? ProjectContextClientError, case .apiError(_, let code) = client else {
            return PublicUICopy.text("It could not be shared. (\(error.localizedDescription))",
                                     "No se pudo compartir. (\(error.localizedDescription))")
        }
        switch code {
        case "project_meeting_sharing_off", "meeting_marked_private":
            return nil
        case "summary_too_large":
            return PublicUICopy.text("Its summary is too long to share.", "Su resumen es demasiado largo para compartir.")
        case "transcript_not_found":
            return PublicUICopy.text("Its transcript is not saved in your account yet.",
                                     "Su transcripción aún no está guardada en tu cuenta.")
        case "meeting_not_in_project":
            return PublicUICopy.text("The account service does not have it in this project.",
                                     "El servicio de cuentas no la tiene en este proyecto.")
        case "insufficient_role":
            return ownerOnly
        default:
            return PublicUICopy.text("It could not be shared. (\(code))", "No se pudo compartir. (\(code))")
        }
    }
}

// MARK: - The real services

extension AccountTranscriptLibrary {
    struct SharingSource: Sendable {
        var eventKey: String
        var event: UnifiedEvent?
        var summary: String?
    }

    /// For the recordings of this Mac with these ids: the calendar event each belongs to and the
    /// summary already saved beside it. Reads files and this Mac's calendar; asks nobody else.
    /// The event is the one in the calendar now, as the "keep private" control sees it, and only
    /// failing that the copy kept with the recording.
    func sharingSources(ids: Set<String>) -> [String: SharingSource] {
        var sessions: [String: RecordingSession] = [:]
        for session in RecordingStore.sessions(in: root) {
            let id = session.id.uuidString.lowercased()
            if ids.contains(id), sessions[id] == nil { sessions[id] = session }
        }
        var live: [String: UnifiedEvent] = [:]
        if let database, !sessions.isEmpty {
            let keys = Array(Set(sessions.values.map(\.eventDedupKey)))
            live = (try? database().dbQueue.read { db in
                var found: [String: UnifiedEvent] = [:]
                for start in stride(from: 0, to: keys.count, by: 200) {
                    let batch = Array(keys[start..<min(keys.count, start + 200)])
                    for row in try UnifiedEvent.filter(batch.contains(UnifiedEvent.Columns.dedupKey)).fetchAll(db) { found[row.id] = row }
                }
                return found
            }) ?? [:]
        }
        return sessions.mapValues { session in
            let summary = MeetingInsightsStore.load(session, in: root)?.summary
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return SharingSource(eventKey: session.eventDedupKey, event: live[session.eventDedupKey] ?? session.eventSnapshot,
                                 summary: summary?.isEmpty == false ? summary : nil)
        }
    }

    /// The recordings of this Mac that belong to one calendar event.
    func recordingIDs(forEvent eventKey: String) -> [String] {
        RecordingStore.sessions(in: root).filter { $0.eventDedupKey == eventKey }.map { $0.id.uuidString.lowercased() }
    }
}

extension AccountAgendaModel {
    /// The id the "keep private" control stores a meeting's mark under.
    func privacyMeetingID(for event: UnifiedEvent) -> String {
        if let mirror = cache.visible.first(where: { $0.matchesGoogleSources(event.sources) }) {
            return ProjectContextEngineClient.normalizeMeetingId(mirror.id)
        }
        return ProjectContextEngineClient.normalizeMeetingId(event.dedupKey)
    }

    /// The account's meetings that hold the recordings this Mac made of one calendar event.
    func recordedMeetingIDs(forEvent eventKey: String) async -> [String] {
        guard let transcriptLibrary else { return [] }
        let receipts = cache.macTranscriptArchive?.receipts ?? [:]
        let known = Set(cache.meetings.filter { !$0.deleted }.map(\.id))
        return await transcriptLibrary.recordingIDs(forEvent: eventKey)
            .map { receipts[$0]?.meetingId ?? $0 }
            .filter { known.contains($0) }
    }

    /// The meetings of these projects, as the service has them, that have a stored transcript —
    /// and the recordings of this Mac in those projects whose transcript is not in the account,
    /// each with the reason, so that none of them is left out without a word.
    func meetingSharingCandidates(in projectIds: Set<String>) async -> [MeetingSharingCandidate] {
        let state = cache.macTranscriptArchive
        let rows = MeetingSharingSources.rows(meetings: cache.meetings, receipts: state?.receipts ?? [:], projectIds: projectIds)
        let sources = rows.isEmpty ? [:] : await transcriptLibrary?.sharingSources(ids: Set(rows.map(\.session))) ?? [:]
        var candidates = MeetingSharingSources.candidates(rows: rows, sources: sources) { privacyMeetingID(for: $0) }
        guard let transcriptLibrary, let partition, allowsLocalLibraryAdoption,
              let inventory = try? await transcriptLibrary.archiveInventory(partition: partition) else { return candidates }
        let inAccount = Set(rows.map(\.session))
        let pairs = cache.projectSync?.pairs ?? [], projects = directory?.projects ?? []
        for item in inventory.candidates where !inAccount.contains(item.id) {
            guard let pair = item.project?.pair(in: pairs, projects: projects),
                  projectIds.contains(MeetingSharingPlan.key(pair.accountId)),
                  let hold = MeetingSharingSources.hold(archiveEnabled: state?.enabled == true, receipt: state?.receipts[item.id])
            else { continue }
            let title = InvitationText.line(item.session.contentTitle ?? item.session.eventTitle)
            candidates.append(MeetingSharingCandidate(
                projectId: pair.accountId, meetingId: item.id, recordingId: item.id, title: title,
                startAt: item.session.startedAt, hold: hold))
        }
        return candidates
    }
}

/// From what the account has and what this Mac recorded to the meetings that could be shared.
enum MeetingSharingSources {
    struct Row: Equatable {
        var meetingId: String
        var recordingId: String
        var projectId: String
        var title: String
        var startAt: Date
        /// The id of the recording on this Mac that the meeting came from, when it came from here.
        var session: String
        /// The stored text was uploaded by a Mac, this one or another.
        var fromAMac = false
    }

    /// Ids come from the account and from the receipts of what this Mac uploaded: a recording
    /// usually is its own meeting there, but one copied by an older build sits in another meeting.
    static func rows(meetings: [AccountMeeting], receipts: [String: MacTranscriptArchiveState.Receipt],
                     projectIds: Set<String>) -> [Row] {
        var sessionOf: [String: String] = [:]
        for (session, receipt) in receipts.sorted(by: { $0.key < $1.key }) where receipt.status != .removed {
            if let meetingId = receipt.meetingId, sessionOf[meetingId] == nil { sessionOf[meetingId] = session }
        }
        return meetings.compactMap { meeting in
            guard !meeting.deleted, let project = meeting.project?.id,
                  projectIds.contains(MeetingSharingPlan.key(project)),
                  let start = AccountMeeting.date(meeting.startAt),
                  let recording = meeting.recordings.first(where: { $0.source == "mac-archive" && $0.hasStoredText })
                    ?? meeting.recordings.first(where: \.hasStoredText) else { return nil }
            return Row(meetingId: meeting.id, recordingId: recording.id, projectId: project,
                       title: InvitationText.line(meeting.title), startAt: start,
                       session: sessionOf[meeting.id] ?? meeting.id.lowercased(),
                       fromAMac: recording.source == "mac-archive")
        }
    }

    static func candidates(rows: [Row], sources: [String: AccountTranscriptLibrary.SharingSource],
                           privacyID: (UnifiedEvent) -> String) -> [MeetingSharingCandidate] {
        rows.map { row in
            let source = sources[row.session]
            var keys: [String] = []
            var hold: MeetingSharingCandidate.Hold?
            if let source {
                keys.append(ProjectContextEngineClient.normalizeMeetingId(source.eventKey))
                if let event = source.event {
                    keys.append(ProjectContextEngineClient.normalizeMeetingId(event.dedupKey))
                    keys.append(privacyID(event))
                } else {
                    hold = .privacyUnknown
                }
            } else if row.fromAMac {
                hold = .recordedOnAnotherMac
            } else {
                // A meeting the account itself holds: its own id is what a mark would carry.
                keys.append("account:" + row.meetingId.lowercased())
            }
            return MeetingSharingCandidate(
                projectId: row.projectId, meetingId: row.meetingId, recordingId: row.recordingId,
                title: row.title, startAt: row.startAt,
                privacyKeys: Array(Set(keys)).sorted(), summary: source?.summary, hold: hold
            )
        }
    }

    /// Why a recording of this Mac has no transcript in the account to share; nil when it has one,
    /// or when the owner removed it from the account on purpose.
    static func hold(archiveEnabled: Bool, receipt: MacTranscriptArchiveState.Receipt?) -> MeetingSharingCandidate.Hold? {
        switch receipt?.status {
        case .synced, .previousCopy, .removed: return nil
        case .tooLarge, .recordTooLarge: return .tooLong
        case .rejected, .changed: return .notAccepted
        case nil: return archiveEnabled ? .notUploadedYet : .transcriptSyncOff
        }
    }
}

extension AccountRecording {
    /// Whether the account stores text for this recording.
    var hasStoredText: Bool {
        inlineTranscript != nil || transcriptAvailable == true || transcriptStoredSeparately == true
    }
}

extension MeetingSharingServices {
    static func live(_ model: AccountAgendaModel) -> MeetingSharingServices {
        func account() throws -> AccountConnection {
            guard let account = model.account else {
                throw ProjectContextClientError.apiError(status: 401, code: "unauthorized")
            }
            return account
        }
        return MeetingSharingServices(
            accountKey: { [weak model] in
                guard let model, let account = model.account, !account.expired, model.sharedProjectsUIEnabled else { return nil }
                return AccountCalendarCache.partition(account.origin, account.credentials.userId)
            },
            status: {
                let account = try account()
                return try await ProjectContextEngineClient.mySharingStatus(
                    origin: account.origin, bearerToken: account.credentials.token, session: model.contextTransportSession)
            },
            candidates: { await model.meetingSharingCandidates(in: $0) },
            share: { candidate in
                let account = try account()
                try await ProjectContextEngineClient.shareMeeting(
                    origin: account.origin, bearerToken: account.credentials.token,
                    projectId: candidate.projectId, meetingId: candidate.meetingId,
                    recordingId: candidate.recordingId, summary: candidate.summary,
                    session: model.contextTransportSession)
            },
            markPrivate: { candidate in
                let account = try account()
                _ = try await ProjectContextEngineClient.setMeetingVisibility(
                    origin: account.origin, bearerToken: account.credentials.token,
                    projectId: candidate.projectId, meetingId: candidate.meetingId,
                    visibilityMode: .privateOverride, session: model.contextTransportSession)
            }
        )
    }
}
