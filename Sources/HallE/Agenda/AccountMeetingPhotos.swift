import CryptoKit
import Foundation

// Photos attached to a meeting (ADR 0012, P1).
//
//   PUT    /meetings/{m}/photos/{p}   raw body, client UUID, idempotent
//   GET    /meetings/{m}/photos/{p}   bytes, private/no-store
//   DELETE /meetings/{m}/photos/{p}
//
// `GET meetings` carries the list, so nothing here edits the cached meeting by
// hand: an upload or a delete is followed by a sync, and the service's answer
// is what the strip renders.
//
// Two stores, because the two kinds of file have opposite needs. Fetched bytes
// can always be fetched again, so they live in Caches where the system may
// reclaim them. A photo chosen but not yet uploaded exists nowhere else, so its
// encoded bytes wait beside the calendar cache in Application Support, under
// the client UUID that makes the retry idempotent.

/// One photo as `GET meetings` lists it.
struct AccountMeetingPhoto: Codable, Equatable, Identifiable {
    var id: String
    var contentType: String
    var bytes: Int
    var width: Int?
    var height: Int?
    var source: String?
    /// The service sends Unix milliseconds; older or other writers may send an
    /// ISO-8601 string. Decoding is tolerant of both because a throw here would
    /// fail the whole `GET meetings` page, not just one photo.
    var createdAt: Date?

    init(id: String, contentType: String, bytes: Int, width: Int? = nil, height: Int? = nil,
         source: String? = nil, createdAt: Date? = nil) {
        self.id = id
        self.contentType = contentType
        self.bytes = bytes
        self.width = width
        self.height = height
        self.source = source
        self.createdAt = createdAt
    }

    private enum Keys: String, CodingKey { case id, contentType, bytes, width, height, source, createdAt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        contentType = (try? c.decodeIfPresent(String.self, forKey: .contentType)) ?? "image/jpeg"
        bytes = (try? c.decodeIfPresent(Int.self, forKey: .bytes)) ?? 0
        width = try? c.decodeIfPresent(Int.self, forKey: .width)
        height = try? c.decodeIfPresent(Int.self, forKey: .height)
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        if let text = try? c.decodeIfPresent(String.self, forKey: .createdAt) {
            createdAt = AccountMeeting.date(text)
        } else if let milliseconds = try? c.decodeIfPresent(Double.self, forKey: .createdAt),
                  milliseconds.isFinite, milliseconds > 0 {
            createdAt = Date(timeIntervalSince1970: milliseconds / 1_000)
        } else {
            createdAt = nil
        }
    }

    /// Written to the cache file as milliseconds, the shape it arrived in, so a
    /// cache round trip cannot change what the next decode sees.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(contentType, forKey: .contentType)
        try c.encode(bytes, forKey: .bytes)
        try c.encodeIfPresent(width, forKey: .width)
        try c.encodeIfPresent(height, forKey: .height)
        try c.encodeIfPresent(source, forKey: .source)
        try c.encodeIfPresent(createdAt.map { $0.timeIntervalSince1970 * 1_000 }, forKey: .createdAt)
    }

    /// `jpg` or `png`: a cached file needs the extension or Quick Look has
    /// nothing to decide by.
    var fileExtension: String {
        contentType.lowercased().hasPrefix("image/png") ? "png" : "jpg"
    }

    /// The name this photo is listed under in a downloaded `.md`. The contract
    /// names no file name, so one is derived: stable for a given photo, and
    /// ordered so a reader can match a line to a thumbnail.
    static func fileName(index: Int, photo: AccountMeetingPhoto) -> String {
        String(format: "foto-%02d.%@", index + 1, photo.fileExtension)
    }
}

extension AccountMeeting {
    /// Absent on older caches and older services, so this is read-only and
    /// never sent back: meeting writes build their own body.
    var attachedPhotos: [AccountMeetingPhoto] { photos ?? [] }
}

/// ADR 0012 revision 3 addendum: a meeting holds at most 50 photos.
enum AccountMeetingPhotoLimits {
    static let perMeeting = 50
}

/// Fetched photo bytes, per account partition, in the app's cache directory.
struct AccountPhotoCache {
    let directory: URL

    init(directory: URL) { self.directory = directory }

    init(root: URL, origin: URL, userId: String) {
        self.directory = root.appendingPathComponent(
            AccountCalendarCache.partition(origin, userId) + ".photos", isDirectory: true)
    }

    /// Hashed, like the transcript cache: a server identifier never becomes a
    /// path component. The extension is kept so Quick Look can read the file.
    static func name(meetingId: String, photo: AccountMeetingPhoto) -> String {
        let digest = SHA256.hash(data: Data((meetingId.lowercased() + "\u{0}" + photo.id.lowercased()).utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + "." + photo.fileExtension
    }

    func file(meetingId: String, photo: AccountMeetingPhoto) -> URL {
        directory.appendingPathComponent(Self.name(meetingId: meetingId, photo: photo))
    }

    func load(meetingId: String, photo: AccountMeetingPhoto) -> URL? {
        let url = file(meetingId: meetingId, photo: photo)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    func save(_ data: Data, meetingId: String, photo: AccountMeetingPhoto) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let url = file(meetingId: meetingId, photo: photo)
        try data.write(to: url, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    /// Keeps only the photos the service still lists, so a deleted photo's
    /// bytes do not sit in the cache afterwards.
    func retain(_ photos: [(meetingId: String, photo: AccountMeetingPhoto)]) {
        let keep = Set(photos.map { Self.name(meetingId: $0.meetingId, photo: $0.photo) })
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where !keep.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    @discardableResult
    func remove(_ photos: [(meetingId: String, photo: AccountMeetingPhoto)]) -> Int {
        var removed = 0
        for item in photos {
            let url = file(meetingId: item.meetingId, photo: item.photo)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
                removed += 1
            }
        }
        return removed
    }

    func removeAll() { try? FileManager.default.removeItem(at: directory) }
}

/// A photo chosen but not yet accepted by the service. The bytes are already
/// re-encoded, and the id is the one the retry will use, so a failed upload
/// resumed after a relaunch cannot create a second copy.
struct PendingMeetingPhoto: Codable, Equatable, Identifiable {
    var id: String
    var meetingId: String
    var width: Int
    var height: Int
    var contentType: String
    var fileName: String
    var attempts: Int = 0
    var lastError: String?
}

/// The queue of not-yet-uploaded photos, beside the calendar cache rather than
/// in Caches: nothing else holds these bytes.
struct AccountPhotoOutbox {
    let directory: URL

    init(directory: URL) { self.directory = directory }

    init(root: URL, origin: URL, userId: String) {
        self.directory = root.appendingPathComponent(
            AccountCalendarCache.partition(origin, userId) + ".photo-outbox", isDirectory: true)
    }

    private var indexFile: URL { directory.appendingPathComponent("queue.json") }
    func bytesFile(_ pending: PendingMeetingPhoto) -> URL {
        directory.appendingPathComponent(pending.id + "." + (pending.contentType.hasSuffix("png") ? "png" : "jpg"))
    }

    func pending() -> [PendingMeetingPhoto] {
        guard let data = try? Data(contentsOf: indexFile),
              let queue = try? JSONDecoder().decode([PendingMeetingPhoto].self, from: data) else { return [] }
        return queue
    }

    /// Writes the bytes for an id exactly once.
    ///
    /// The service answers 409 `photo_conflict` when a `{p}` it already holds
    /// arrives with different bytes, so an id and its bytes are bound together
    /// for life: a retry — now, or after a relaunch, or after the encoder has
    /// been changed — sends byte-for-byte what was first queued. Re-encoding a
    /// photo therefore has to take a new id, which `queueMeetingPhoto` does by
    /// minting a fresh UUID on every call.
    func enqueue(_ pending: PendingMeetingPhoto, bytes: Data) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: bytesFile(pending).path) {
            try bytes.write(to: bytesFile(pending), options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bytesFile(pending).path)
        }
        var queue = self.pending().filter { $0.id != pending.id }
        queue.append(pending)
        try write(queue)
    }

    func bytes(of pending: PendingMeetingPhoto) -> Data? {
        try? Data(contentsOf: bytesFile(pending))
    }

    func update(_ pending: PendingMeetingPhoto) {
        var queue = self.pending()
        guard let index = queue.firstIndex(where: { $0.id == pending.id }) else { return }
        queue[index] = pending
        try? write(queue)
    }

    func remove(_ id: String) {
        let queue = pending()
        guard let gone = queue.first(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: bytesFile(gone))
        try? write(queue.filter { $0.id != id })
    }

    func removeAll() { try? FileManager.default.removeItem(at: directory) }

    private func write(_ queue: [PendingMeetingPhoto]) throws {
        try JSONEncoder().encode(queue).write(to: indexFile, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexFile.path)
    }
}

extension AccountAgendaModel {
    func photoCache() throws -> AccountPhotoCache {
        guard let account else { throw AccountAgendaError.session }
        return AccountPhotoCache(root: photoCacheRoot(), origin: account.origin, userId: account.credentials.userId)
    }

    func photoOutbox() throws -> AccountPhotoOutbox {
        guard let account else { throw AccountAgendaError.session }
        return AccountPhotoOutbox(root: shareLinkRoot(), origin: account.origin, userId: account.credentials.userId)
    }

    private func photoPath(_ meetingId: String, _ photoId: String) throws -> String {
        guard let meeting = Self.pathSafeID(meetingId), let photo = Self.pathSafeID(photoId) else {
            throw AccountAgendaError.invalidResponse
        }
        return "meetings/\(meeting)/photos/\(photo)"
    }

    /// Re-reads the outbox into observable state. Every meeting row renders the
    /// queue, so it must not be a disk read in a view's body.
    func reloadPendingPhotos() {
        pendingPhotos = (try? photoOutbox())?.pending() ?? []
    }

    func discardPendingPhoto(_ id: String) {
        (try? photoOutbox())?.remove(id)
        reloadPendingPhotos()
    }

    /// Uploads whatever is still queued: when a strip appears, and after a
    /// synchronisation. Without this a photo queued while the network was down
    /// would sit there, saying "Subiendo", for ever.
    ///
    /// Single-flight, and skipping anything already going out. The agenda draws
    /// a strip per meeting and each one asks for a drain, so without this one
    /// photo would be sent once per visible meeting.
    func drainPendingPhotos() async {
        guard account != nil, features.meetingPhotos, !drainingPhotos else { return }
        drainingPhotos = true
        defer { drainingPhotos = false }
        reloadPendingPhotos()
        for pending in pendingPhotos where pending.attempts < 6 && !photoUploadsInFlight.contains(pending.id) {
            photoUploadsInFlight.insert(pending.id)
            defer { photoUploadsInFlight.remove(pending.id) }
            do { try await uploadPendingPhoto(pending) } catch { /* left queued, or already dropped */ }
            if Task.isCancelled { break }
        }
        reloadPendingPhotos()
    }

    /// Marks one photo as going out, so a drain running beside `attach` does
    /// not send the same bytes twice.
    func withPhotoUploadSlot<T>(_ id: String, _ work: () async throws -> T) async rethrows -> T {
        photoUploadsInFlight.insert(id)
        defer { photoUploadsInFlight.remove(id) }
        return try await work()
    }

    /// Queues an encoded photo under a client UUID. The id is generated once
    /// and persisted with the bytes, so a retry — now, or after a relaunch —
    /// addresses the same `{p}` and the service's idempotency applies.
    ///
    /// The 50-per-meeting cap is counted here rather than where the photos are
    /// chosen: encoding happens off the main actor, so two drops landing
    /// together would both have measured the room before either had queued
    /// anything. This runs on the main actor with no suspension between the
    /// count and the write, so the two are ordered and cannot both pass.
    @discardableResult
    func queueMeetingPhoto(_ encoded: EncodedMeetingPhoto, meetingId: String,
                           fileName: String) throws -> PendingMeetingPhoto {
        guard features.meetingPhotos else { throw AccountAgendaError.session }
        let attached = Set(cache.meetings.first { $0.id == meetingId }?.attachedPhotos.map(\.id) ?? [])
        // Anything the cache has caught up with is no longer tracked here.
        var accepted = (acceptedPhotoIds[meetingId] ?? []).subtracting(attached)
        let queued = Set(pendingPhotos.filter { $0.meetingId == meetingId }.map(\.id))
        acceptedPhotoIds[meetingId] = accepted.isEmpty ? nil : accepted
        accepted.formUnion(queued)
        accepted.formUnion(attached)
        guard accepted.count < AccountMeetingPhotoLimits.perMeeting else {
            throw AccountAgendaError.response(409, "photo_limit")
        }
        let pending = PendingMeetingPhoto(id: UUID().uuidString.lowercased(), meetingId: meetingId,
                                          width: encoded.width, height: encoded.height,
                                          contentType: encoded.contentType, fileName: fileName)
        try photoOutbox().enqueue(pending, bytes: encoded.data)
        reloadPendingPhotos()
        return pending
    }

    /// Uploads one queued photo. A success — or a refusal the service will give
    /// again — takes it off the queue; anything else leaves it to retry.
    func uploadPendingPhoto(_ pending: PendingMeetingPhoto) async throws {
        guard let account, features.meetingPhotos else { throw AccountAgendaError.session }
        let outbox = try photoOutbox()
        guard let bytes = outbox.bytes(of: pending) else {
            outbox.remove(pending.id)
            throw AccountAgendaError.invalidResponse
        }
        var request = URLRequest(url: account.origin
            .appendingPathComponent("account/v1")
            .appendingPathComponent(try photoPath(pending.meetingId, pending.id)))
        request.httpMethod = "PUT"
        request.setValue("Bearer " + account.credentials.token, forHTTPHeaderField: "Authorization")
        request.setValue(pending.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(String(pending.width), forHTTPHeaderField: "X-Halle-Width")
        request.setValue(String(pending.height), forHTTPHeaderField: "X-Halle-Height")
        request.setValue("mac", forHTTPHeaderField: "X-Halle-Source")
        request.httpBody = bytes
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await api(account.origin).session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A failure with no answer is the case the retry exists for, so it
            // has to be recorded: without this the slot says "Subiendo" for
            // ever and never offers Reintentar.
            note(failure: (error as? URLError).map { "network_\($0.code.rawValue)" } ?? "network", on: pending)
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            note(failure: "invalid_response", on: pending)
            throw AccountAgendaError.invalidResponse
        }
        if (200..<300).contains(http.statusCode) {
            outbox.remove(pending.id)
            // Counted against the meeting's 50 from here until `GET meetings`
            // lists it: it is in neither the queue nor the cache meanwhile.
            acceptedPhotoIds[pending.meetingId, default: []].insert(pending.id)
            reloadPendingPhotos()
            return
        }
        struct Failure: Decodable { var error: String }
        let code = (try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "request_failed"
        // A refusal the service will repeat is not worth retrying forever:
        // `invalid_photo` 400, `photo_too_large` 413, `unsupported_media_type`
        // 415, `meeting_deleted`/`photo_deleted` 410, `photo_limit`/
        // `photo_conflict` 409 and `photo_quota` 507 all need the user to act.
        if [400, 403, 404, 409, 410, 413, 415, 422, 507].contains(http.statusCode) {
            outbox.remove(pending.id)
        } else {
            note(failure: code, on: pending)
        }
        reloadPendingPhotos()
        throw AccountAgendaError.response(http.statusCode, code)
    }

    /// Records why an upload did not happen, so the strip can offer Reintentar
    /// and Descartar instead of an endless spinner.
    private func note(failure code: String, on pending: PendingMeetingPhoto) {
        var next = pending
        next.attempts += 1
        next.lastError = code
        (try? photoOutbox())?.update(next)
        reloadPendingPhotos()
    }

    /// The bytes of one photo, from the cache when they are already here.
    func meetingPhotoFile(meetingId: String, photo: AccountMeetingPhoto) async throws -> URL {
        guard let account, features.meetingPhotos else { throw AccountAgendaError.session }
        let cache = try photoCache()
        if let existing = cache.load(meetingId: meetingId, photo: photo) { return existing }
        let (_, data) = try await api(account.origin).request("GET", try photoPath(meetingId, photo.id),
                                                              token: account.credentials.token)
        // The service states the size; bytes that disagree are not the photo.
        guard !data.isEmpty, photo.bytes <= 0 || data.count == photo.bytes else {
            throw AccountAgendaError.invalidResponse
        }
        return try cache.save(data, meetingId: meetingId, photo: photo)
    }

    func deleteMeetingPhoto(meetingId: String, photo: AccountMeetingPhoto) async throws {
        guard let account, features.meetingPhotos else { throw AccountAgendaError.session }
        do {
            _ = try await api(account.origin).request("DELETE", try photoPath(meetingId, photo.id),
                                                      token: account.credentials.token)
        } catch AccountAgendaError.response(let status, _) where status == 404 || status == 410 {
            // Already gone, which is what was asked for.
        }
        // A deleted photo gives its place back before the next synchronisation.
        acceptedPhotoIds[meetingId]?.remove(photo.id)
        try? FileManager.default.removeItem(at: try photoCache().file(meetingId: meetingId, photo: photo))
    }
}
