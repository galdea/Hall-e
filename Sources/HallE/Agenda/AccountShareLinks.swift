import Foundation
import CryptoKit

// Public share links for one account recording (ADR 0012, S6a).
//
//   POST   …/meetings/{m}/recordings/{r}/shares  {expiresInDays, timeZone}
//          → {shareId, url, expiresAt}   — the URL is shown once
//   GET    …/shares                      → {shares:[{shareId, createdAt, expiresAt, revokedAt}]}
//   DELETE …/shares/{shareId}
//
// The service stores only a hash of the token, so the URL exists exactly once:
// in the answer to the POST. "Copiar enlace" has to work tomorrow as well, so
// the Mac keeps the URL itself, per account partition, in one 0600 file beside
// the calendar cache — not in `*.transcripts`, whose `retain` deletes every
// file it does not recognise, and not in the Keychain, where a read can block
// the whole app on an authorization dialog (see `KeychainStore`).
//
// A link this Mac did not create therefore has no URL to copy. It is still
// listed, with its expiry and "Desactivar", because revoking is the thing that
// matters and the service does know about it.

/// One link as the service lists it. Every timestamp is decoded from either an
/// ISO-8601 string or Unix milliseconds: the contract fixes the field names,
/// not their type, and this API already mixes both.
struct AccountShareLink: Equatable, Identifiable, Decodable {
    let shareId: String
    let createdAt: Date?
    let expiresAt: Date?
    let revokedAt: Date?

    var id: String { shareId }

    init(shareId: String, createdAt: Date? = nil, expiresAt: Date? = nil, revokedAt: Date? = nil) {
        self.shareId = shareId
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
    }

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case shareId, createdAt, expiresAt, revokedAt }
        let c = try decoder.container(keyedBy: Keys.self)
        shareId = try c.decode(String.self, forKey: .shareId)
        createdAt = Self.date(c, .createdAt)
        expiresAt = Self.date(c, .expiresAt)
        revokedAt = Self.date(c, .revokedAt)
    }

    private static func date<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Date? {
        if let text = try? c.decodeIfPresent(String.self, forKey: key) { return AccountMeeting.date(text) }
        guard let milliseconds = try? c.decodeIfPresent(Double.self, forKey: key),
              milliseconds.isFinite, milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1_000)
    }

    /// Live now: neither revoked nor past its expiry. A link with no expiry the
    /// service still lists is treated as live, because the service is the one
    /// that decides and it has not said otherwise.
    func isActive(now: Date = .now) -> Bool {
        revokedAt == nil && (expiresAt.map { $0 > now } ?? true)
    }
}

/// How long a new link lasts. The default is the contract's own default.
enum AccountShareLinkDuration: Int, CaseIterable, Identifiable {
    case week = 7
    case month = 30
    case quarter = 90

    static let `default`: Self = .month
    var id: Int { rawValue }
    var days: Int { rawValue }
    var title: String { PublicUICopy.text("\(rawValue) days", "\(rawValue) días") }
}

/// The URLs this Mac has seen, per account partition. One small JSON file,
/// written 0600 in a 0700 directory, like the transcript cache beside it.
///
/// A share URL is a bearer capability: anyone holding it can read the
/// transcript. Nothing here is ever logged, and `forget` runs on "Desactivar",
/// on sign-out and when the account is deleted.
struct AccountShareLinkStore {
    let file: URL

    init(file: URL) { self.file = file }

    init(root: URL, origin: URL, userId: String) {
        self.file = root.appendingPathComponent(
            AccountCalendarCache.partition(origin, userId) + ".share-links.json", isDirectory: false)
    }

    /// Server IDs never become file content keys verbatim; the triple is hashed
    /// the same way the transcript cache hashes its file names.
    static func key(meetingId: String, recordingId: String, shareId: String) -> String {
        let joined = [meetingId, recordingId, shareId].map { $0.lowercased() }.joined(separator: "\u{0}")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func load() -> [String: String] {
        guard let data = try? Data(contentsOf: file),
              let stored = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return stored
    }

    private func save(_ entries: [String: String]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(entries).write(to: file, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func url(meetingId: String, recordingId: String, shareId: String) -> URL? {
        load()[Self.key(meetingId: meetingId, recordingId: recordingId, shareId: shareId)]
            .flatMap(URL.init(string:))
    }

    func remember(_ url: URL, meetingId: String, recordingId: String, shareId: String) throws {
        var entries = load()
        entries[Self.key(meetingId: meetingId, recordingId: recordingId, shareId: shareId)] = url.absoluteString
        try save(entries)
    }

    func forget(meetingId: String, recordingId: String, shareId: String) {
        var entries = load()
        guard entries.removeValue(forKey: Self.key(meetingId: meetingId, recordingId: recordingId, shareId: shareId)) != nil
        else { return }
        try? save(entries)
    }

    /// Removes any remembered share URLs matching revoked share IDs/tokens (either by hashed
    /// `(meetingId, recordingId, shareId)` key or by `/s/<token>` path component in the URL).
    @discardableResult
    func forget(tokensOrShareIDs: [String], knownRecordings: [(meetingId: String, recordingId: String)] = []) -> Int {
        let normalizedTokens = Set(tokensOrShareIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !normalizedTokens.isEmpty else { return 0 }
        var entries = load()
        guard !entries.isEmpty else { return 0 }
        var keysToRemove = Set<String>()

        for recording in knownRecordings {
            for token in normalizedTokens {
                let candidate = Self.key(meetingId: recording.meetingId, recordingId: recording.recordingId, shareId: token)
                if entries[candidate] != nil {
                    keysToRemove.insert(candidate)
                }
            }
        }

        for (key, urlString) in entries {
            let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalizedTokens.contains(trimmedURL) {
                keysToRemove.insert(key)
                continue
            }
            if let parsed = URL(string: trimmedURL) {
                let last = parsed.lastPathComponent
                if !last.isEmpty && normalizedTokens.contains(last) {
                    keysToRemove.insert(key)
                    continue
                }
            }
            for token in normalizedTokens where trimmedURL.hasSuffix("/s/\(token)") {
                keysToRemove.insert(key)
            }
        }

        guard !keysToRemove.isEmpty else { return 0 }
        for key in keysToRemove { entries.removeValue(forKey: key) }
        try? save(entries)
        return keysToRemove.count
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: file)
    }
}

/// What a created link hands back. `url` is the one copy that will ever exist.
struct AccountShareLinkCreation: Decodable {
    let shareId: String
    let url: URL
    let expiresAt: Date?

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case shareId, url, expiresAt }
        let c = try decoder.container(keyedBy: Keys.self)
        shareId = try c.decode(String.self, forKey: .shareId)
        let raw = try c.decode(String.self, forKey: .url)
        // A share page is a web page on the account service. Anything else —
        // another scheme, embedded credentials — is not a link we will copy to
        // the user's clipboard and call ours.
        guard let parsed = URL(string: raw), let c2 = URLComponents(url: parsed, resolvingAgainstBaseURL: false),
              c2.scheme == "https", c2.host?.isEmpty == false, c2.user == nil, c2.password == nil else {
            throw AccountAgendaError.invalidResponse
        }
        url = parsed
        if let text = try? c.decodeIfPresent(String.self, forKey: .expiresAt) {
            expiresAt = AccountMeeting.date(text)
        } else if let milliseconds = try? c.decodeIfPresent(Double.self, forKey: .expiresAt), milliseconds > 0 {
            expiresAt = Date(timeIntervalSince1970: milliseconds / 1_000)
        } else {
            expiresAt = nil
        }
    }
}

extension AccountAgendaModel {
    /// The account copy of a recording in the Mac library, when the transcript
    /// archive published it (`MacTranscriptArchive`) and the service still has
    /// the row. Without both, a link made from the local detail would publish
    /// something other than what is on screen — or nothing at all.
    func archivedShareTarget(for sessionID: UUID) -> AccountShareTarget? {
        guard account != nil, cacheReady,
              let receipt = cache.macTranscriptArchive?.receipts[sessionID.uuidString.lowercased()],
              receipt.status == .synced, let meetingId = receipt.meetingId, let recordingId = receipt.recordingId,
              let meeting = cache.meetings.first(where: { $0.id == meetingId && !$0.deleted }),
              meeting.recordings.contains(where: { $0.id == recordingId })
        else { return nil }
        return AccountShareTarget(meetingId: meetingId, recordingId: recordingId)
    }

    /// Resolves the account recording backing a local library session so public
    /// share links (`/s/<token>`) and meeting photos work for ALL synced
    /// transcripts: Mac transcript archive copies, auto-cloud-transcribed Mac
    /// recordings, and phone-synced cloud recordings.
    func shareTarget(for session: RecordingSession) -> AccountShareTarget? {
        if let archived = archivedShareTarget(for: session.id) {
            return archived
        }
        guard account != nil, cacheReady, let partition,
              let source = session.accountImport,
              source.accountPartition == partition,
              source.deletedOnAccountAt == nil,
              let meeting = cache.meetings.first(where: { $0.id == source.meetingID && !$0.deleted }),
              let recording = meeting.recordings.first(where: { $0.id == source.recordingID }),
              recording.hasTranscript || recording.status == "completed"
        else { return nil }
        return AccountShareTarget(meetingId: source.meetingID, recordingId: source.recordingID)
    }

    /// Identifiers reach a URL path, so they are checked rather than trusted —
    /// but only for the shape a path segment may have. The contract does not
    /// say a share id is a UUID, and refusing anything else would make
    /// "Desactivar" fail locally against a service that numbers them otherwise.
    static func pathSafeID(_ value: String) -> String? {
        guard value.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil else { return nil }
        return value
    }

    private func sharesPath(_ meetingId: String, _ recordingId: String) throws -> String {
        guard let meeting = Self.pathSafeID(meetingId), let recording = Self.pathSafeID(recordingId) else {
            throw AccountAgendaError.invalidResponse
        }
        return "meetings/\(meeting)/recordings/\(recording)/shares"
    }

    func shareLinkStore() throws -> AccountShareLinkStore {
        guard let account else { throw AccountAgendaError.session }
        return AccountShareLinkStore(root: shareLinkRoot(), origin: account.origin, userId: account.credentials.userId)
    }

    /// Creates a link and keeps its URL, so "Copiar enlace" still works after
    /// the one chance the service gives to see it.
    @discardableResult
    func createShareLink(meetingId: String, recordingId: String,
                         duration: AccountShareLinkDuration = .default) async throws -> AccountShareLinkCreation {
        guard let account, features.shareLinks else { throw AccountAgendaError.session }
        let created = try await api(account.origin).json(
            AccountShareLinkCreation.self, "POST", try sharesPath(meetingId, recordingId),
            token: account.credentials.token,
            // The share page prints times; it needs the reader's zone, which is
            // this Mac's, not the Worker's UTC.
            body: ["expiresInDays": duration.days, "timeZone": TimeZone.current.identifier])
        try? shareLinkStore().remember(created.url, meetingId: meetingId, recordingId: recordingId,
                                       shareId: created.shareId)
        return created
    }

    func shareLinks(meetingId: String, recordingId: String) async throws -> [AccountShareLink] {
        guard let account, features.shareLinks else { throw AccountAgendaError.session }
        struct Listing: Decodable { var shares: [AccountShareLink] }
        return try await api(account.origin).json(Listing.self, "GET", try sharesPath(meetingId, recordingId),
                                                  token: account.credentials.token).shares
    }

    func revokeShareLink(meetingId: String, recordingId: String, shareId: String) async throws {
        guard let account, features.shareLinks else { throw AccountAgendaError.session }
        guard let share = Self.pathSafeID(shareId) else { throw AccountAgendaError.invalidResponse }
        do {
            _ = try await api(account.origin).request(
                "DELETE", try sharesPath(meetingId, recordingId) + "/" + share, token: account.credentials.token)
        } catch AccountAgendaError.response(let status, _) where status == 404 || status == 410 {
            // Revoked on another device, or expired since this list was read.
            // The link is off either way, which is what was asked for.
        }
        // The URL is worthless now and must not outlive the link it opened.
        (try? shareLinkStore())?.forget(meetingId: meetingId, recordingId: recordingId, shareId: shareId)
    }
}
