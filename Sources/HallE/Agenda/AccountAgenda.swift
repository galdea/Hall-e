import Foundation
import CryptoKit

struct AccountProject: Codable, Equatable, Hashable, Identifiable {
    var id: String
    var name: String

    /// The id is derived from the slug only while the slug has no pair: once a project has been
    /// adopted from the service the map is authoritative, or this would send a different id every
    /// time (ADR 0009 section 1).
    static func accountID(for project: Project, map: [ProjectPair], account: AccountConnection) -> String {
        map.first { $0.localSlug == project.id }?.accountId
            ?? AccountCalendarCache.importID(source: "local-project:" + project.id, origin: account.origin,
                                             userId: account.credentials.userId)
    }

    static func confirmedCopy(for event: UnifiedEvent, decisions: LocalProjectDecisions, projects: [Project],
                              account: AccountConnection, existing: [AccountProject],
                              map: [ProjectPair] = []) -> Self? {
        guard case .assigned(let reference?) = decisions.decision(for: event) else { return nil }
        // Older decisions can contain a historical display name. Only a unique reference is safe to copy.
        let matches = projects.filter { $0.matchesReference(reference) }
        guard let project = projects.first(where: { $0.id == reference }) ?? (matches.count == 1 ? matches.first : nil),
              !project.isArchived else { return nil }
        let id = accountID(for: project, map: map, account: account)
        if let known = existing.first(where: { $0.id == id }) { return known }
        let name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf16.count <= 120, name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return Self(id: id, name: name)
    }
}

struct AccountRecording: Codable, Equatable, Identifiable {
    var id: String
    var status: String
    var transcript: String?
    var source: String? = nil
    var provider: String? = nil
    var audioSha256: String? = nil
    var audioAvailable: Bool? = nil
    var deliveredAt: Double? = nil
    var detail: String? = nil
    /// Lazy agendas (`transcripts=lazy`) send `transcript: null` and say here whether text exists.
    var transcriptAvailable: Bool? = nil
    var transcriptBytes: Int? = nil
    var sha256: String? = nil
    var structuredSHA256: String? = nil
    /// Without lazy mode, a large transcript kept in object storage arrives as `transcript: null` plus this flag.
    var transcriptStoredSeparately: Bool? = nil

    /// The service stopped on this recording, so the owner may discard it.
    var canDiscard: Bool { status == "review" || status == "failed" }

    /// Text sent inline with the agenda (old servers, old caches, small non-lazy transcripts).
    var inlineTranscript: String? {
        guard let transcript, !transcript.isEmpty else { return nil }
        return transcript
    }

    /// The text is not in the agenda and must be fetched from the transcript endpoint.
    var transcriptIsRemote: Bool {
        inlineTranscript == nil && (transcriptAvailable == true || transcriptStoredSeparately == true)
    }

    var canImportReview: Bool {
        status == "review" && !isMacTranscriptCopy && hasTranscript && deliveredAt == nil &&
            audioSha256?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
    }

    var hasTranscript: Bool { inlineTranscript != nil || transcriptIsRemote }
    var isMacTranscriptCopy: Bool { source == "local-import" || source == "mac-archive" }

    /// A digest change selects a fresh memory and disk entry. Older services keep their existing key.
    func transcriptCacheID(structured: Bool = false) -> String {
        if structured { return id + "/structure/" + (structuredSHA256 ?? "") }
        return sha256.map { id + "/" + $0 } ?? id
    }
}

/// What `GET auth/session` says this service supports. A missing `features` object means none.
typealias AccountSessionFeatures = AccountFeatures

struct AccountFeatures: Decodable, Equatable {
    var accountDeletion = false
    var lazyTranscripts = false
    var projectSync = false
    var recordingDelete = false
    var scheduleProtection = false
    var scheduleConflictOverride = false
    var transcriptArchive = false
    var transcriptArchiveChunks = false
    /// Cloud audio upload, delivery confirmation (M22), and owner-safe requeue (M21).
    var audioStorage = false
    var audioDelivery = false
    var recordingRequeue = false
    /// ADR 0012 revision 3. Each is false against every service that does not
    /// name it, so the buttons simply are not there on an older coordinator.
    var shareLinks = false
    var mcp = false
    var mcpOAuth = false
    var meetingPhotos = false
    var directCloudTranscription = false
    var sharedProjects = false
    var idempotentInvitations = false

    init(accountDeletion: Bool = false, lazyTranscripts: Bool = false, projectSync: Bool = false, recordingDelete: Bool = false, scheduleProtection: Bool = false, transcriptArchive: Bool = false, transcriptArchiveChunks: Bool = false,
         audioStorage: Bool = false, audioDelivery: Bool = false, recordingRequeue: Bool = false,
         shareLinks: Bool = false, mcp: Bool = false, mcpOAuth: Bool = false, meetingPhotos: Bool = false,
         directCloudTranscription: Bool = false, sharedProjects: Bool = false, idempotentInvitations: Bool = false) {
        self.accountDeletion = accountDeletion
        self.lazyTranscripts = lazyTranscripts
        self.projectSync = projectSync
        self.recordingDelete = recordingDelete
        self.scheduleProtection = scheduleProtection
        self.transcriptArchive = transcriptArchive
        self.transcriptArchiveChunks = transcriptArchiveChunks
        self.audioStorage = audioStorage
        self.audioDelivery = audioDelivery
        self.recordingRequeue = recordingRequeue
        self.shareLinks = shareLinks
        self.mcp = mcp
        self.mcpOAuth = mcpOAuth
        self.meetingPhotos = meetingPhotos
        self.directCloudTranscription = directCloudTranscription
        self.sharedProjects = sharedProjects
        self.idempotentInvitations = idempotentInvitations
    }

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey {
            case accountDeletion, lazyTranscripts, projectSync, recordingDelete, scheduleProtection, scheduleConflictOverride,
                 transcriptArchive, transcriptArchiveChunks, audioStorage, audioDelivery, recordingRequeue,
                 shareLinks, mcp, mcpOAuth, meetingPhotos, directCloudTranscription, sharedProjects, idempotentInvitations
        }
        let c = try decoder.container(keyedBy: Keys.self)
        audioStorage = (try? c.decodeIfPresent(Bool.self, forKey: .audioStorage)) == true
        audioDelivery = (try? c.decodeIfPresent(Bool.self, forKey: .audioDelivery)) == true
        recordingRequeue = (try? c.decodeIfPresent(Bool.self, forKey: .recordingRequeue)) == true
        shareLinks = (try? c.decodeIfPresent(Bool.self, forKey: .shareLinks)) == true
        mcp = (try? c.decodeIfPresent(Bool.self, forKey: .mcp)) == true
        mcpOAuth = (try? c.decodeIfPresent(Bool.self, forKey: .mcpOAuth)) == true
        meetingPhotos = (try? c.decodeIfPresent(Bool.self, forKey: .meetingPhotos)) == true
        directCloudTranscription = (try? c.decodeIfPresent(Bool.self, forKey: .directCloudTranscription)) == true
        sharedProjects = (try? c.decodeIfPresent(Bool.self, forKey: .sharedProjects)) == true
        idempotentInvitations = (try? c.decodeIfPresent(Bool.self, forKey: .idempotentInvitations)) == true
        accountDeletion = (try? c.decodeIfPresent(Bool.self, forKey: .accountDeletion)) == true
        lazyTranscripts = (try? c.decodeIfPresent(Bool.self, forKey: .lazyTranscripts)) == true
        projectSync = (try? c.decodeIfPresent(Bool.self, forKey: .projectSync)) == true
        scheduleProtection = (try? c.decodeIfPresent(Bool.self, forKey: .scheduleProtection)) == true
        scheduleConflictOverride = (try? c.decodeIfPresent(Bool.self, forKey: .scheduleConflictOverride)) == true
        transcriptArchiveChunks = (try? c.decodeIfPresent(Bool.self, forKey: .transcriptArchiveChunks)) == true
        transcriptArchive = (try? c.decodeIfPresent(Bool.self, forKey: .transcriptArchive)) == true
        recordingDelete = (try? c.decodeIfPresent(Bool.self, forKey: .recordingDelete)) == true
    }
}

struct GoogleBookingReference: Codable, Equatable {
    var account: String
    var calendarId: String
    var eventId: String
    var marker: String
    var updatedAt: String?
    var busy: Bool? = nil
    var status: String? = nil
}

struct AccountGoogleHold: Codable {
    var id: String
    var title: String
    var startAt: String
    var endAt: String
    var googleBooking: GoogleBookingReference
    var occurrence: AccountMeeting {
        AccountMeeting(id: id, title: title, startAt: startAt, endAt: endAt, revision: 0, deleted: false, recordings: [], googleBooking: googleBooking)
    }
}

struct AccountMeeting: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var startAt: String
    var endAt: String
    var revision: Int
    var deleted: Bool
    var recordings: [AccountRecording]
    var project: AccountProject?
    var deletedRecordings: [AccountRecordingTombstone]? = nil
    var meetingUrl: String? = nil
    var kind: String? = nil
    var googleBooking: GoogleBookingReference? = nil
    /// ADR 0012 P1. Optional so older caches still decode, and read-only: a
    /// meeting edit builds its own body and never sends this back.
    var photos: [AccountMeetingPhoto]? = nil
    /// An explicit owner on a shared snapshot. Personal agenda rows may omit it.
    var ownerUserId: String? = nil

    var safeMeetingURL: URL? {
        guard let raw = meetingUrl, let c = URLComponents(string: raw), c.scheme?.lowercased() == "https",
              c.user == nil, c.password == nil, c.host?.isEmpty == false else { return nil }
        return c.url
    }

    /// A recording made on the phone (or uploaded as audio) shows on the calendar at the time it was recorded.
    var isCapture: Bool { kind == "capture" }

    /// A Mac recording archived to the account is already on this Mac's calendar through its own event or library entry.
    var isMacArchiveCapture: Bool { isCapture && recordings.contains { $0.source == "mac-archive" } }

    static func forSchedule(_ meetings: [Self], alongside google: [UnifiedEvent]) -> [Self] {
        let sources = google.flatMap(\.sources)
        return meetings.filter { meeting in
            guard !meeting.deleted, !meeting.isMacArchiveCapture, meeting.googleBooking?.status != "cancelled" else { return false }
            return !meeting.matchesGoogleSources(sources)
        }
    }

    func matchesGoogleSources(_ sources: [EventSource]) -> Bool {
        if let ref = googleBooking {
            return sources.contains { $0.accountEmail.caseInsensitiveCompare(ref.account) == .orderedSame &&
                $0.calendarId == ref.calendarId && $0.eventId == ref.eventId }
        }
        let legacyID = id.lowercased().replacingOccurrences(of: "-", with: "")
        return sources.contains { $0.eventId == legacyID }
    }

    static func recordedOccurrences(outside agenda: [UnifiedEvent], recordings: [String: RecordingSession]) -> [UnifiedEvent] {
        let current = Set(agenda.map(\.dedupKey))
        return recordings.compactMap { key, session -> UnifiedEvent? in
            guard !current.contains(key), session.isFinished, session.eventDedupKey == key,
                  let event = session.eventSnapshot, event.dedupKey == key, event.status != "cancelled",
                  !event.isAllDay, event.endTs > event.startTs else { return nil }
            return event
        }.sorted { $0.startTs == $1.startTs ? $0.id < $1.id : $0.startTs > $1.startTs }
    }

    static func timestamp(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }

    static func date(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text)) ??
        (try? Date(text, strategy: .iso8601))
    }

    func occurs(on day: Date, calendar: Calendar) -> Bool {
        guard !deleted, let start = Self.date(startAt), let end = Self.date(endAt),
              let interval = calendar.dateInterval(of: .day, for: day) else { return false }
        return start < interval.end && (end > interval.start || start == interval.start)
    }

    static func draft(id: String = UUID().uuidString.lowercased(), title: String = "",
                      start: Date = .now, end: Date? = nil) -> Self {
        .init(id: id, title: title, startAt: timestamp(start), endAt: timestamp(end ?? start.addingTimeInterval(3600)),
              revision: 0, deleted: false, recordings: [])
    }
}

struct AgendaMutation: Codable, Identifiable {
    var meeting: AccountMeeting
    var mutationId = UUID().uuidString.lowercased()
    var conflict = false
    var problemCode: String? = nil
    var projectChanged: Bool?
    var acceptScheduleConflict: Bool? = nil
    var id: String { mutationId }
    var body: [String: Any] {
        var result: [String: Any] = ["title": meeting.title, "startAt": meeting.startAt, "endAt": meeting.endAt, "deleted": meeting.deleted,
         "baseRevision": meeting.revision, "mutationId": mutationId]
        if projectChanged == true {
            if let project = meeting.project { result["project"] = ["id": project.id, "name": project.name] }
            else { result["project"] = NSNull() }
        }
        if acceptScheduleConflict == true { result["acceptScheduleConflict"] = true }
        return result
    }
}

/// A parked change beside the server's current copy of the same meeting.
struct AgendaConflict: Equatable {
    enum ServerState: Equatable {
        /// The server still has a live copy, possibly changed by another device.
        case live(AccountMeeting)
        /// Another device deleted the meeting; the tombstone is kept for reference.
        case deleted(AccountMeeting)
        /// The server never accepted this meeting (for example a rejected new meeting).
        case missing
    }

    let local: AccountMeeting
    let server: ServerState

    init(local: AccountMeeting, server: AccountMeeting?) {
        self.local = local
        if let server { self.server = server.deleted ? .deleted(server) : .live(server) }
        else { self.server = .missing }
    }

    /// The pending change itself was a delete.
    var localDeletes: Bool { local.deleted }
    /// Rebase the change onto the server's current revision.
    var canReapply: Bool { if case .live = server { return true } else { return false } }
    /// Only an edit can become a new meeting: a pending delete must never resurrect the meeting.
    var canSaveAsNew: Bool { !canReapply && !localDeletes }
}

struct AccountCalendarCache: Codable {
    var meetings: [AccountMeeting] = []
    var ownerEmail: String? = nil
    var macTranscriptArchive: MacTranscriptArchiveState? = nil
    var linkedCalendarEmails: [String]? = nil
    var pendingGoogleBookings: [AccountGoogleHold]? = nil
    var recordingDeletes: [AccountRecordingRemovalRequest]? = nil
    var pending: [AgendaMutation] = []
    var version: String? = nil
    /// Whether `meetings` came from a lazy-transcript agenda; `version` is only reused for the same mode.
    var lazyTranscripts: Bool? = nil
    /// The project map, registry copy and project queue of ADR 0009. Optional so a cache file
    /// written before project synchronisation existed still opens.
    var projectSync: AccountProjectSyncState? = nil
    /// Written only after the receipt's matching library session has been durably published.
    var pendingDeliveries: [TranscriptDeliveryKey]? = nil

    var visible: [AccountMeeting] {
        var byID = Dictionary(meetings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for edit in pending where !edit.conflict { byID[edit.meeting.id] = edit.meeting }
        return byID.values.filter { !$0.deleted }.sorted { $0.startAt < $1.startAt }
    }

    mutating func enqueue(_ meeting: AccountMeeting) throws {
        guard !pending.contains(where: { $0.meeting.id == meeting.id }) else {
            throw AccountAgendaError.pending
        }
        if !meeting.deleted {
            guard !meeting.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, meeting.title.utf16.count <= 512,
                  let start = AccountMeeting.date(meeting.startAt), let end = AccountMeeting.date(meeting.endAt),
                  end > start else { throw AccountAgendaError.invalidMeeting }
        }
        let previous = meetings.first { $0.id == meeting.id }
        pending.append(.init(meeting: meeting, projectChanged: !meeting.deleted && previous?.project != meeting.project))
    }

    mutating func importOccurrence(_ event: UnifiedEvent, project: AccountProject?, into account: AccountConnection) throws -> Bool {
        guard !event.isAllDay, event.status != "cancelled" else { throw AccountAgendaError.invalidMeeting }
        let id = Self.importID(source: event.dedupKey, origin: account.origin, userId: account.credentials.userId)
        if let inFlight = pending.first(where: { $0.meeting.id == id }) {
            if project != nil && inFlight.meeting.project == nil && !inFlight.meeting.deleted { throw AccountAgendaError.pending }
            return false
        }
        var meeting: AccountMeeting
        if let previous = meetings.first(where: { $0.id == id }) {
            // A pre-project copy can gain its confirmed link without overwriting edits from a phone.
            guard !previous.deleted, previous.project == nil, project != nil else { return false }
            meeting = previous
        } else {
            meeting = .draft(id: id, title: event.title, start: event.startTs, end: event.endTs)
        }
        meeting.project = project
        try enqueue(meeting)
        return true
    }

    mutating func reapply(_ edit: AgendaMutation) throws {
        guard let index = pending.firstIndex(where: { $0.id == edit.id && $0.conflict }),
              let current = meetings.first(where: { $0.id == edit.meeting.id && !$0.deleted }) else {
            throw AccountAgendaError.pending
        }
        var revised = pending[index].meeting
        revised.revision = current.revision
        revised.recordings = current.recordings
        if edit.projectChanged != true { revised.project = current.project }
        pending[index] = .init(meeting: revised, projectChanged: edit.projectChanged)
    }

    /// What the conflict banner shows and offers for a parked change.
    func conflict(for edit: AgendaMutation) -> AgendaConflict {
        AgendaConflict(local: edit.meeting, server: meetings.first { $0.id == edit.meeting.id })
    }

    /// Keeps a parked change whose server copy is gone by saving it as a brand-new meeting.
    /// The new meeting has a fresh ID and revision 0 so it cannot resurrect or overwrite the
    /// deleted one; the conflicted change is discarded in the same step.
    @discardableResult
    mutating func saveAsNew(_ edit: AgendaMutation, id: String = UUID().uuidString.lowercased()) throws -> AccountMeeting {
        guard let index = pending.firstIndex(where: { $0.id == edit.id && $0.conflict }),
              conflict(for: pending[index]).canSaveAsNew,
              !meetings.contains(where: { $0.id == id }), !pending.contains(where: { $0.meeting.id == id }) else {
            throw AccountAgendaError.pending
        }
        let local = pending[index].meeting
        let copy = AccountMeeting(id: id, title: local.title, startAt: local.startAt, endAt: local.endAt,
                                  revision: 0, deleted: false, recordings: [], project: local.project)
        var next = self
        next.pending.remove(at: index)
        try next.enqueue(copy)
        self = next
        return copy
    }

    mutating func acknowledge(_ mutation: AgendaMutation, result: AccountMeeting) {
        version = nil
        // `PUT meetings` answers without the photo list — its serializer
        // defaults to none — so taking the answer whole would empty the strip
        // after every title edit. Photos change only through their own routes;
        // the next `GET meetings` is what moves them (ADR 0012 P1).
        var result = result
        if result.photos?.isEmpty != false {
            result.photos = meetings.first { $0.id == result.id }?.photos
        }
        meetings.removeAll { $0.id == result.id }
        meetings.append(result)
        if mutation.projectChanged == true && mutation.meeting.project?.id != result.project?.id {
            if let i = pending.firstIndex(where: { $0.id == mutation.id }) { pending[i].conflict = true }
        } else { pending.removeAll { $0.id == mutation.id } }
    }

    static func partition(_ origin: URL, _ userId: String) -> String {
        SHA256.hash(data: Data((origin.absoluteString + "\u{0}" + userId).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func file(in root: URL, origin: URL, userId: String) -> URL {
        root.appendingPathComponent(partition(origin, userId)).appendingPathExtension("json")
    }

    static func load(from file: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else { return .init() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Re-importing a timed occurrence selects the same private copy, including after its deletion.
    static func importID(source: String, origin: URL, userId: String) -> String {
        let namespace = partition(origin, userId)
        var bytes = Array(SHA256.hash(data: Data((namespace + "\u{0}" + source).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return NSUUID(uuidBytes: bytes).uuidString.lowercased()
    }
}

enum AccountAgendaError: LocalizedError {
    case origin, invalidMeeting, pending, session, response(Int, String), invalidResponse, browser
    case deletionConfirmation, deletionFailed(Int, String)

    var errorDescription: String? {
        switch self {
        case .origin: return PublicUICopy.text("Enter the HTTPS origin of your Imba Context account service.", "Introduce el origen HTTPS del servicio de cuentas de Imba Context.")
        case .invalidMeeting: return PublicUICopy.text("Use a title of 1–512 characters and an end after the start.", "Usa un título de 1–512 caracteres y una hora de fin posterior al inicio.")
        case .pending: return PublicUICopy.text("This meeting already has a change waiting to sync.", "Esta reunión ya tiene un cambio pendiente.")
        case .session: return PublicUICopy.text("Sign in again to sync this account.", "Vuelve a iniciar sesión para sincronizar esta cuenta.")
        case .response(let status, let code):
            if ["google_unavailable", "browser_auth_unavailable"].contains(code) { return PublicUICopy.text("Google sign-in is unavailable for Imba Context right now.", "El inicio de sesión con Google no está disponible para Imba Context en este momento.") }
            if code == "microsoft_unavailable" {
                return PublicUICopy.text("Microsoft sign-in is unavailable for Imba Context right now.",
                                         "El inicio de sesión con Microsoft no está disponible para Imba Context en este momento.")
            }
            // The user said no on the provider's own page, which is an answer,
            // not a fault.
            if code.hasSuffix("_denied") {
                return PublicUICopy.text("The sign-in was cancelled. Nothing was shared with Imba Context.",
                                         "Se canceló el inicio de sesión. No se compartió nada con Imba Context.")
            }
            if code.hasSuffix("_exchange_failed") {
                return PublicUICopy.text("The sign-in didn’t complete. Start it again.",
                                         "El inicio de sesión no se completó. Vuelve a empezarlo.")
            }
            // Photos (ADR 0012 P1). Each of these needs the user to do
            // something, so each says what.
            if ["photo_too_large", "invalid_photo", "unsupported_media_type",
                "invalid_photo_metadata"].contains(code) {
                return PublicUICopy.text("That photo couldn’t be attached. Use a JPEG or PNG under 4 MB.",
                                         "No se pudo adjuntar esa foto. Usa un JPEG o PNG de menos de 4 MB.")
            }
            // The same photo id already holds different bytes: another device
            // uploaded it, or this one re-encoded after queueing. Nothing the
            // user can fix, and nothing to retry — the photo is already there.
            if code == "photo_conflict" {
                return PublicUICopy.text("That photo is already attached to this meeting.",
                                         "Esa foto ya está adjunta a esta reunión.")
            }
            if code == "photo_limit" {
                return PublicUICopy.text("This meeting already holds its 50 photos.",
                                         "Esta reunión ya tiene sus 50 fotos.")
            }
            if code == "photo_quota" {
                return PublicUICopy.text("Your account has no space left for photos. Delete some and try again.",
                                         "Tu cuenta no tiene espacio para más fotos. Elimina algunas e inténtalo de nuevo.")
            }
            if ["photo_deleted", "meeting_deleted"].contains(code) {
                return PublicUICopy.text("That meeting or photo no longer exists. Sync and try again.",
                                         "Esa reunión o foto ya no existe. Sincroniza e inténtalo de nuevo.")
            }
            if code == "token_limit" {
                return PublicUICopy.text("You’ve reached the number of AI accesses this account allows. Revoke one first.",
                                         "Alcanzaste el número de accesos de IA que permite esta cuenta. Revoca uno primero.")
            }
            if code == "invalid_label" {
                return PublicUICopy.text("Use a name of 1–80 characters.", "Usa un nombre de 1 a 80 caracteres.")
            }
            if code == "mail_unavailable" { return PublicUICopy.text("Imba Context couldn’t send the sign-in code. Try again later.", "Imba Context no pudo enviar el código de acceso. Inténtalo más tarde.") }
            if ["auth_unavailable", "roster_unconfigured"].contains(code) { return PublicUICopy.text("Imba Context account sign-in is temporarily unavailable. Your local library is still on this Mac.", "El inicio de sesión de Imba Context no está disponible por el momento. Tu biblioteca local se conserva en este Mac.") }
            if code == "tester_required" { return PublicUICopy.text("This Imba Context service is limited to invited test accounts.", "Este servicio de Imba Context solo admite cuentas de prueba invitadas.") }
            if code == "schedule_conflict" { return PublicUICopy.text("Another meeting occupies this time. Choose another time.", "Ya hay una reunión a esa hora. Elige otro horario.") }
            if code == "link_required" {
                return PublicUICopy.text("You already have Imba Context with this email. Sign in with your earlier method and link this one in Settings.",
                                         "Ya tienes Imba Context con este correo. Entra con tu método anterior y vincula este en Ajustes.")
            }
            // Microsoft's `email` claim is unverified outside the consumer tenant
            // (nOAuth), and Imba Context merges accounts by email, so the service
            // refuses rather than guess. Nothing the user can retry here.
            if code == "email_unverified" {
                return PublicUICopy.text("Your organization doesn’t confirm this email to Imba Context, so it can’t be used to sign in. Use another method, or ask your administrator to release the verified email.",
                                         "Tu organización no confirma este correo a Imba Context, así que no se puede usar para iniciar sesión. Usa otro método o pídele a tu administrador que habilite el correo verificado.")
            }
            if code == "recording_active" { return PublicUICopy.text("This recording is still being processed and cannot be discarded. Sync and try again later.", "Esta grabación aún se está procesando y no se puede descartar. Sincroniza e inténtalo más tarde.") }
            if code == "recording_not_requeueable" {
                return PublicUICopy.text("This recording cannot be requeued right now. Sync to check its latest status.",
                                         "Esta grabación no se puede volver a poner en cola ahora. Sincroniza para ver su estado actual.")
            }
            if code == "audio_removed" {
                return PublicUICopy.text("The cloud audio copy is no longer stored on the service.",
                                         "La copia de audio en la nube ya no está almacenada en el servicio.")
            }
            if code == "provider_not_allowed" {
                return PublicUICopy.text("Cloud transcription is not enabled for that provider on your Imba Context service.",
                                         "La transcripción en la nube no está habilitada para ese proveedor en tu servicio de Imba Context.")
            }
            if ["consent_expired", "consent_not_found"].contains(code) {
                return PublicUICopy.text("This authorization request expired. Start the connection again from your AI tool.",
                                         "Esta solicitud de autorización caducó. Inicia la conexión de nuevo desde tu herramienta de IA.")
            }
            if ["consent_already_decided", "consent_used"].contains(code) {
                return PublicUICopy.text("This authorization request has already been answered.",
                                         "Esta solicitud de autorización ya fue respondida.")
            }
            if code == "unsupported_scope" {
                return PublicUICopy.text("This tool requested an unsupported scope.",
                                         "Esta herramienta solicitó un alcance no compatible.")
            }
            return PublicUICopy.text("The account service returned HTTP \(status) (\(code)).", "El servicio de cuentas devolvió HTTP \(status) (\(code)).")
        case .invalidResponse: return PublicUICopy.text("Unexpected response from the account service.", "Respuesta inesperada del servicio de cuentas.")
        case .browser: return PublicUICopy.text("The sign-in page could not open or timed out.", "No se pudo abrir la página de inicio de sesión o venció el plazo.")
        case .deletionConfirmation: return PublicUICopy.text("Type DELETE to confirm.", "Escribe DELETE para confirmar.")
        case .deletionFailed(let status, let code):
            let prefix = PublicUICopy.text("The account was not deleted.", "La cuenta no se eliminó.")
            switch (status, code) {
            case (403, "deletion_disabled"):
                return prefix + " " + PublicUICopy.text("Account deletion is turned off on this service.",
                                                        "La eliminación de cuentas está desactivada en este servicio.")
            case (400, "confirmation_required"):
                return prefix + " " + PublicUICopy.text("Type DELETE to confirm.", "Escribe DELETE para confirmar.")
            case (401, _):
                return prefix + " " + PublicUICopy.text("Sign in again and retry.", "Vuelve a iniciar sesión e inténtalo de nuevo.")
            case (0, _):
                return prefix + " " + PublicUICopy.text("Check the connection and try again.", "Revisa la conexión e inténtalo de nuevo.")
            default:
                return prefix + " " + PublicUICopy.text("The account service returned HTTP \(status). Try again later.",
                                                        "El servicio de cuentas devolvió HTTP \(status). Inténtalo más tarde.")
            }
        }
    }
}

final class AccountRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct AccountAPI {
    let origin: URL
    let session: URLSession

    init(origin: URL, session: URLSession = AccountAPI.session) {
        self.origin = origin
        self.session = session
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config, delegate: AccountRedirectPolicy(), delegateQueue: nil)
    }()

    static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "127.0.0.1" || lower == "localhost" || lower == "::1" || lower == "[::1]"
    }

    static func origin(_ input: String) throws -> URL {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var c = URLComponents(string: value),
              let scheme = c.scheme?.lowercased(),
              let host = c.host, !host.isEmpty,
              scheme == "https" || (scheme == "http" && isLoopbackHost(host)),
              c.user == nil, c.password == nil, c.query == nil,
              c.fragment == nil, ["", "/", "/account/v1", "/account/v1/"].contains(c.path) else { throw AccountAgendaError.origin }
        c.host = host.lowercased()
        c.scheme = scheme
        c.path = ""
        if (scheme == "https" && c.port == 443) || (scheme == "http" && c.port == 80) { c.port = nil }
        guard let origin = c.url else { throw AccountAgendaError.origin }
        return origin
    }

    func request(_ method: String, _ path: String, token: String? = nil,
                 body: [String: Any]? = nil, query: [URLQueryItem] = [], expectedMediaType: String? = nil) async throws -> (Int, Data) {
        let (status, data) = try await result(method, path, token: token, body: body, query: query, expectedMediaType: expectedMediaType)
        guard (200..<300).contains(status) else {
            struct Failure: Decodable { var error: String }
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw AccountAgendaError.response(status, failure?.error ?? "request_failed")
        }
        return (status, data)
    }

    /// `request` without turning a refusal into an error. The project registry answers a `409` with
    /// the record the client has to adopt or park, which the thrown form would discard.
    func result(_ method: String, _ path: String, token: String? = nil,
                body: [String: Any]? = nil, query: [URLQueryItem] = [], expectedMediaType: String? = nil) async throws -> (Int, Data) {
        let url = origin.appendingPathComponent("account/v1").appendingPathComponent(path)
        var request = URLRequest(url: query.isEmpty ? url : url.appending(queryItems: query))
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AccountAgendaError.invalidResponse }
        if let expectedMediaType, (200..<300).contains(http.statusCode), http.mimeType?.lowercased() != expectedMediaType {
            throw AccountAgendaError.invalidResponse
        }
        return (http.statusCode, data)
    }

    func json<T: Decodable>(_ type: T.Type, _ method: String, _ path: String, token: String? = nil,
                            body: [String: Any]? = nil, query: [URLQueryItem] = []) async throws -> T {
        let (_, data) = try await request(method, path, token: token, body: body, query: query)
        return try JSONDecoder().decode(type, from: data)
    }

    /// Uploads raw binary bytes (such as audio recording parts) using the same
    /// ephemeral, non-caching, non-redirecting account session.
    func putBytes(_ path: String, token: String, data: Data,
                  contentType: String = "application/octet-stream") async throws -> (Int, Data) {
        let url = origin.appendingPathComponent("account/v1").appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let (responseData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AccountAgendaError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            struct Failure: Decodable { var error: String }
            let failure = try? JSONDecoder().decode(Failure.self, from: responseData)
            throw AccountAgendaError.response(http.statusCode, failure?.error ?? "request_failed")
        }
        return (http.statusCode, responseData)
    }
}
