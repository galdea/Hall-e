import Foundation
import GRDB

enum CallProvider: String, Codable, CaseIterable, Hashable {
    case googleMeet = "google-meet"
    case zoom
    case teams
    case whatsApp = "whatsapp"
    case jitsi
    case whereby
    case custom
    case zoomDesktop = "zoom-desktop"

    var displayName: String {
        switch self {
        case .googleMeet: "Google Meet"
        case .zoom: "Zoom"
        case .teams: "Microsoft Teams"
        case .whatsApp: "WhatsApp"
        case .jitsi: "Jitsi"
        case .whereby: "Whereby"
        case .custom: "Browser call"
        case .zoomDesktop: "Zoom"
        }
    }

    var recordingSource: RecordingSourceKind {
        switch self {
        case .whatsApp: .whatsAppCall
        case .zoom, .zoomDesktop: .zoomCall
        default: .chromeCall
        }
    }
}

/// A stable, privacy-minimal identity for an approved call URL. It intentionally
/// excludes page title, query tracking, and unrelated browsing state.
struct CallIdentity: Codable, Hashable, Identifiable {
    var provider: CallProvider
    var normalizedURL: String

    var id: String { key }
    var key: String { "\(provider.rawValue):\(normalizedURL)" }

    /// Both native and web calls can have the same provider (WhatsApp, Zoom).
    /// A URL received from the Chrome extension always plays in the browser.
    var captureAppBundleID: String {
        switch URL(string: normalizedURL)?.scheme {
        case "whatsapp": return "net.whatsapp.WhatsApp"
        case "zoom-desktop": return "us.zoom.xos"
        default: return "com.google.Chrome"
        }
    }

    static func make(url: URL, customDomains: [String] = AppPreferences.customCallDomains) -> CallIdentity? {
        guard let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty else { return nil }
        let path = normalizedPath(url.path)
        let provider: CallProvider
        let canonicalPath: String

        if host == "meet.google.com" {
            provider = .googleMeet
            guard let code = path.split(separator: "/").first, !code.isEmpty else { return nil }
            canonicalPath = "/\(code.lowercased())"
        } else if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            provider = .zoom
            guard !path.isEmpty, path != "/" else { return nil }
            canonicalPath = path
        } else if host == "teams.microsoft.com" || host.hasSuffix(".teams.microsoft.com") {
            provider = .teams
            guard !path.isEmpty, path != "/" else { return nil }
            canonicalPath = path
        } else if host == "web.whatsapp.com" {
            provider = .whatsApp
            // WhatsApp Web does not expose a durable call id. This is still a
            // distinct approved source and is never used to fuzzily match an
            // arbitrary calendar event.
            canonicalPath = path == "/" ? "/call" : path
        } else if host == "meet.jit.si" || host.hasSuffix(".jitsi.org") {
            provider = .jitsi
            guard !path.isEmpty, path != "/" else { return nil }
            canonicalPath = path
        } else if host == "whereby.com" || host.hasSuffix(".whereby.com") {
            provider = .whereby
            guard !path.isEmpty, path != "/" else { return nil }
            canonicalPath = path
        } else if customDomains.contains(where: { domainMatches(host, approved: $0) }) {
            provider = .custom
            canonicalPath = path
        } else {
            return nil
        }
        return CallIdentity(provider: provider, normalizedURL: "https://\(host)\(canonicalPath)")
    }

    static func zoomDesktop(processIdentifier: Int32) -> CallIdentity {
        CallIdentity(provider: .zoomDesktop, normalizedURL: "zoom-desktop://\(processIdentifier)")
    }

    private static func normalizedPath(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        let components = decoded.split(separator: "/").map { String($0) }
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    private static func domainMatches(_ host: String, approved raw: String) -> Bool {
        let approved = raw.lowercased()
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .split(separator: "/").first.map(String.init) ?? ""
        return !approved.isEmpty && (host == approved || host.hasSuffix(".\(approved)"))
    }
}

enum CallLaunchType: String, Codable, Hashable {
    case opened
    case ended
    case tabClosed = "tab-closed"
}

struct CallLaunch: Codable, Hashable {
    var version: Int
    var type: CallLaunchType
    var tabID: Int?
    var url: String
    var title: String?
    var detectedAt: Date

    func identity(customDomains: [String] = AppPreferences.customCallDomains) -> CallIdentity? {
        guard let value = URL(string: url) else { return nil }
        return CallIdentity.make(url: value, customDomains: customDomains)
    }
}

enum CapturePrompt: Equatable {
    case matched(event: UnifiedEvent, launch: CallLaunch)
    case unmatched(launch: CallLaunch)
}

enum CallEventMatcher {
    /// Only exact identities match. Time merely prevents a stale calendar item
    /// with the same recurring URL from being selected days later.
    static func match(_ identity: CallIdentity, in events: [UnifiedEvent],
                      detectedAt: Date, calendar: Calendar = .current) -> UnifiedEvent? {
        let nearby = events.filter { event in
            guard let url = event.meetingURL,
                  let eventIdentity = CallIdentity.make(url: URL(string: url) ?? URL(fileURLWithPath: "/")),
                  eventIdentity == identity else { return false }
            return event.startTs.addingTimeInterval(-6 * 60 * 60) <= detectedAt
                && event.endTs.addingTimeInterval(2 * 60 * 60) >= detectedAt
        }
        return nearby.min { abs($0.startTs.timeIntervalSince(detectedAt)) < abs($1.startTs.timeIntervalSince(detectedAt)) }
    }
}

/// Finds nearby scheduled calendar events for calls without a calendar URL (e.g., WhatsApp).
/// Used only to offer a pre-recording suggestion or supply context candidates to ImbaBrain —
/// time proximity alone never silently merges or links a call.
enum CalendarProximityMatcher {
    static func candidates(
        in events: [UnifiedEvent],
        at date: Date,
        beforeWindow: TimeInterval = 15 * 60,
        afterWindow: TimeInterval = 10 * 60
    ) -> [UnifiedEvent] {
        events.filter { event in
            guard !event.dedupKey.hasPrefix("local:"),
                  !event.isAllDay,
                  event.status != "cancelled",
                  event.effectiveResponse != "declined" else { return false }
            let windowStart = event.startTs.addingTimeInterval(-beforeWindow)
            let windowEnd = max(event.endTs, event.startTs).addingTimeInterval(afterWindow)
            return date >= windowStart && date <= windowEnd
        }
        .sorted { abs($0.startTs.timeIntervalSince(date)) < abs($1.startTs.timeIntervalSince(date)) }
    }
}

/// Keeps URL changes, repeated extension messages, and a dismissed prompt from
/// producing a stack of dialogs for the same tab/call.
final class CallPromptDebouncer {
    private var seen: [String: Date] = [:]
    private let interval: TimeInterval

    init(interval: TimeInterval = 90) { self.interval = interval }

    func shouldPrompt(identity: CallIdentity, tabID: Int?, now: Date = Date()) -> Bool {
        purge(now: now)
        let value = key(identity, tabID)
        guard seen[value] == nil else { return false }
        seen[value] = now
        return true
    }

    func end(identity: CallIdentity, tabID: Int?) { seen.removeValue(forKey: key(identity, tabID)) }

    private func purge(now: Date) { seen = seen.filter { now.timeIntervalSince($0.value) < interval } }
    private func key(_ identity: CallIdentity, _ tabID: Int?) -> String { "\(identity.key)|\(tabID.map(String.init) ?? "process")" }
}

/// Imba-Context-only event. It is stored locally and deliberately never goes through
/// Google Calendar APIs or the sync replacement path.
struct LocalCaptureEvent: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord {
    var ownerPartition: String? = nil
    var id: String
    var identityKey: String
    var provider: String
    var title: String
    var startTs: Date
    var endTs: Date
    var notePath: String?
    var createdAt: Date
    var mergedIntoDedupKey: String? = nil

    static let databaseTableName = "local_capture_event"
    enum Columns {
        static let startTs = Column(CodingKeys.startTs)
        static let endTs = Column(CodingKeys.endTs)
    }

    init(identity: CallIdentity, title: String?, startedAt: Date = Date()) {
        id = UUID().uuidString
        identityKey = identity.key
        provider = identity.provider.rawValue
        let cleaned = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = (cleaned?.isEmpty == false ? cleaned! : "\(identity.provider.displayName) call")
        startTs = startedAt
        endTs = startedAt.addingTimeInterval(60 * 60)
        notePath = nil
        createdAt = startedAt
    }

    /// A recording started on this Mac with no calendar event (ADR 0009 §9).
    /// There is no call to identify, so the identity is a manual one; the row,
    /// the agenda entry, the note and the project assignment are otherwise the
    /// same as a local call capture's.
    init(adHocTitle: String, startedAt: Date = Date()) {
        id = UUID().uuidString
        identityKey = AdHocMeeting.identityKey(id: id)
        provider = AdHocMeeting.provider
        title = adHocTitle
        startTs = startedAt
        endTs = AdHocMeeting.placeholderEnd(start: startedAt)
        notePath = nil
        createdAt = startedAt
    }

    var isAdHoc: Bool { AdHocMeeting.isAdHoc(identityKey: identityKey) }

    var unifiedEvent: UnifiedEvent {
        UnifiedEvent(dedupKey: "local:\(id)", title: title, startTs: startTs, endTs: endTs,
                     isAllDay: false, status: "confirmed", effectiveResponse: nil,
                     meetingURL: nil, location: nil, descriptionText: nil, htmlLink: nil,
                     organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                     winnerAccountEmail: "", projectId: nil, projectConfidence: nil, sourcesJSON: "[]")
    }
}

actor LocalCaptureEventStore {
    static let shared = LocalCaptureEventStore()

    /// What a Stop asked for before the meeting row existed. `persist(adHoc:)`
    /// creates the row at Record, but the capture can be stopped — or discarded
    /// — before that write lands, and the actor is reentrant, so the write can
    /// also still be in flight. Both intents are therefore recorded here and
    /// applied the moment the row appears, instead of being dropped against a
    /// `fetchOne` that finds nothing (ADR 0009 §9, §10).
    ///
    /// An entry is only ever consumed by a `persist` of the same id, so a row
    /// that never arrives leaves one small entry behind; nothing reads it.
    private struct PendingFinish { var at: Date; var minimumDuration: TimeInterval }
    private var pendingFinishes: [String: PendingFinish] = [:]
    private var pendingDeletions: Set<String> = []

    func create(identity: CallIdentity, title: String?, at date: Date = Date()) async throws -> LocalCaptureEvent {
        var event = LocalCaptureEvent(identity: identity, title: title, startedAt: date)
        event.ownerPartition = await AccountAgendaModel.shared.partition
        try await AppDatabase.shared.dbQueue.write { db in try event.insert(db) }
        return event
    }

    /// Persists an ad hoc meeting that was already built in memory, so the
    /// capture could be started against its dedup key first. The caller has the
    /// microphone running by this point: a failure here must never stop it.
    ///
    /// A Stop or a *Descartar* that overtook this write is folded in, so the
    /// row is never inserted with the placeholder hour it has already outlived
    /// — and never inserted at all when the capture has already been discarded.
    func persist(adHoc event: LocalCaptureEvent, database: AppDatabase = .shared) async throws {
        try await write(adHoc: event, database: database)
        // The insert above suspends, so a Stop could have run inside it and
        // found no row. Apply anything that arrived while it was in flight.
        while pendingFinishes[event.id] != nil || pendingDeletions.contains(event.id) {
            try await write(adHoc: event, database: database, reinserting: false)
        }
    }

    private func write(adHoc event: LocalCaptureEvent, database: AppDatabase,
                       reinserting insert: Bool = true) async throws {
        let finish = pendingFinishes.removeValue(forKey: event.id)
        let discarded = pendingDeletions.remove(event.id) != nil
        try await database.dbQueue.write { db in
            if discarded {
                _ = try LocalCaptureEvent.deleteOne(db, key: event.id)
                return
            }
            guard insert else {
                guard var row = try LocalCaptureEvent.fetchOne(db, key: event.id), let finish else { return }
                row.endTs = max(row.startTs.addingTimeInterval(finish.minimumDuration), finish.at)
                try row.update(db)
                return
            }
            var row = event
            if let finish {
                row.endTs = max(row.startTs.addingTimeInterval(finish.minimumDuration), finish.at)
            }
            try row.insert(db)
        }
    }

    /// Removes a meeting this Mac created ad hoc, once its last recording is
    /// gone (ADR 0009 §10). A browser-call row is never touched: its meeting
    /// was not created by a mistaken Record and is not ours to delete.
    @discardableResult
    func deleteAdHoc(id: String, database: AppDatabase = .shared) async -> Bool {
        let removed = (try? await database.dbQueue.write { db -> Bool in
            guard let event = try LocalCaptureEvent.fetchOne(db, key: id) else { return false }
            guard event.isAdHoc else { return true }
            return try LocalCaptureEvent.deleteOne(db, key: id)
        }) ?? false
        // The create has not landed yet: remember, so it is not resurrected.
        if !removed { pendingDeletions.insert(id) }
        return removed
    }

    /// The name the user typed in the panel, or an ordinary later edit. The id
    /// — and therefore the dedup key the note and the project assignment hang
    /// off — does not change.
    @discardableResult
    func rename(id: String, title: String, database: AppDatabase = .shared) async -> LocalCaptureEvent? {
        try? await database.dbQueue.write { db in
            guard var event = try LocalCaptureEvent.fetchOne(db, key: id) else { return nil }
            event.title = title
            try event.update(db)
            return event
        }
    }

    /// The title of a meeting this Mac created ad hoc, which is the durable
    /// record of a name typed at Stop: it is written there before anything
    /// else, and unlike an in-memory queue it survives a quit mid-processing.
    /// Nil for a browser-call row, whose title is not ours to propagate.
    func adHocTitle(id: String, database: AppDatabase = .shared) async -> String? {
        let event = try? await database.dbQueue.read { db in try LocalCaptureEvent.fetchOne(db, key: id) }
        guard let event, event.isAdHoc else { return nil }
        return event.title
    }

    func updateNote(id: String, notePath: String?) async {
        try? await AppDatabase.shared.dbQueue.write { db in
            guard var event = try LocalCaptureEvent.fetchOne(db, key: id) else { return }
            event.notePath = notePath
            try event.update(db)
        }
    }

    func setMergedInto(id: String, targetDedupKey: String?, database: AppDatabase = .shared) async {
        try? await database.dbQueue.write { db in
            guard var event = try LocalCaptureEvent.fetchOne(db, key: id) else { return }
            event.mergedIntoDedupKey = targetDedupKey
            try event.update(db)
        }
    }

    /// Replaces the placeholder end with the real one at Stop. `minimumDuration`
    /// is the floor an ad hoc meeting needs so its end stays after its start.
    ///
    /// A Stop that beats the create is not lost: with no row to update, the end
    /// is remembered and applied by the `persist(adHoc:)` that follows, so the
    /// placeholder hour never outlives the recording it stood in for.
    func finish(id: String, at date: Date = Date(), minimumDuration: TimeInterval = 0,
                database: AppDatabase = .shared) async {
        let applied = (try? await database.dbQueue.write { db -> Bool in
            guard var event = try LocalCaptureEvent.fetchOne(db, key: id) else { return false }
            event.endTs = max(event.startTs.addingTimeInterval(minimumDuration), date)
            try event.update(db)
            return true
        }) ?? false
        if !applied { pendingFinishes[id] = PendingFinish(at: date, minimumDuration: minimumDuration) }
    }
}
