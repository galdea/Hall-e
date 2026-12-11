import Foundation
import CryptoKit

/// Reference to a third-party meeting/recording cached locally under a shared project.
struct SharedProjectCachedRecordingRef: Codable, Equatable, Sendable {
    var meetingId: String
    var recordingId: String
    var shareIds: [String]
    var photos: [AccountMeetingPhoto]?

    init(
        meetingId: String,
        recordingId: String,
        shareIds: [String] = [],
        photos: [AccountMeetingPhoto]? = nil
    ) {
        self.meetingId = meetingId.lowercased()
        self.recordingId = recordingId.lowercased()
        self.shareIds = shareIds
        self.photos = photos
    }
}

/// Locally cached third-party metadata, epistemic context, and bundle snapshot for a shared project.
/// Stored separately from personal `Recordings/` so revoking membership never touches user recordings.
struct SharedProjectLocalCacheEntry: Codable, Equatable, Sendable {
    var projectId: String
    var projectName: String?
    var ownerUserId: String?
    var role: SharedProjectRole?
    var historicalScope: SharedProjectHistoricalScope?
    var bundle: ProjectLivingBundlePayload?
    var contextItems: [EpistemicContextItem]
    var memberships: [SharedProjectMembership]
    var autoShare: ProjectAutoShareState?
    var meetingVisibilities: [String: MeetingVisibilityState]
    var thirdPartyRecordings: [SharedProjectCachedRecordingRef]
    var outboxRevision: Int
    var updatedAt: Date
    var cacheGrantVersion: String? = nil

    init(
        projectId: String,
        projectName: String? = nil,
        ownerUserId: String? = nil,
        role: SharedProjectRole? = nil,
        historicalScope: SharedProjectHistoricalScope? = nil,
        bundle: ProjectLivingBundlePayload? = nil,
        contextItems: [EpistemicContextItem] = [],
        memberships: [SharedProjectMembership] = [],
        autoShare: ProjectAutoShareState? = nil,
        meetingVisibilities: [String: MeetingVisibilityState] = [:],
        thirdPartyRecordings: [SharedProjectCachedRecordingRef] = [],
        outboxRevision: Int = 0,
        updatedAt: Date = .now
    ) {
        self.projectId = projectId
        self.projectName = projectName
        self.ownerUserId = ownerUserId
        self.role = role
        self.historicalScope = historicalScope
        self.bundle = bundle
        self.contextItems = contextItems
        self.memberships = memberships
        self.autoShare = autoShare
        self.meetingVisibilities = meetingVisibilities
        self.thirdPartyRecordings = thirdPartyRecordings
        self.outboxRevision = outboxRevision
        self.updatedAt = updatedAt
    }
}

/// Per-account-partition store for third-party shared project caches (`<partition>.shared-projects.json`, 0600).
struct SharedProjectLocalCacheStore {
    let file: URL

    init(file: URL) { self.file = file }

    init(root: URL, origin: URL, userId: String) {
        self.file = root.appendingPathComponent(
            AccountCalendarCache.partition(origin, userId) + ".shared-projects.json",
            isDirectory: false
        )
    }

    func loadAll() -> [String: SharedProjectLocalCacheEntry] {
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String: SharedProjectLocalCacheEntry].self, from: data) else {
            return [:]
        }
        return decoded
    }

    func entry(for projectId: String) -> SharedProjectLocalCacheEntry? {
        loadAll()[projectId]
    }

    func upsert(_ entry: SharedProjectLocalCacheEntry) throws {
        var all = loadAll()
        all[entry.projectId] = entry
        try saveAll(all)
    }

    @discardableResult
    func remove(projectId: String) -> SharedProjectLocalCacheEntry? {
        var all = loadAll()
        guard let removed = all.removeValue(forKey: projectId) else { return nil }
        try? saveAll(all)
        return removed
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: file)
    }

    private func saveAll(_ entries: [String: SharedProjectLocalCacheEntry]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(entries).write(to: file, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

extension Notification.Name {
    static let halleSharedProjectCachesPurged = Notification.Name("cl.gabriel.hall-e.sharedProjectCachesPurged")
}

struct SharedProjectPurgeResult: Equatable, Sendable {
    var projectId: String
    var removedSharedCacheEntry: Bool
    var removedTranscriptCount: Int
    var removedShareLinkCount: Int
    var removedPhotoCount: Int
    var removedProjectFolderPaths: [String]
    var removedProjectSyncBindings: Int
    var purgedMeetingIDs: [String]
}

/// Purges all third-party caches and revoked `/s/*` share links for a project upon
/// `membership_revoked` / `purgeCaches: true` (from HTTP 403 or sync outbox),
/// while strictly preserving the user's personal recordings (`Recordings/`).
enum SharedProjectCachePurger {
    @discardableResult
    static func purge(
        projectId: String,
        revokedShareTokens: [String] = [],
        projectNameHint: String? = nil,
        additionalRecordings: [(meetingId: String, recordingId: String)] = [],
        cacheRoot: URL,
        photoCacheRoot: URL? = nil,
        projectsDirectory: URL,
        recordingsDirectory: URL? = nil,
        origin: URL,
        userId: String,
        calendarCache: inout AccountCalendarCache
    ) -> SharedProjectPurgeResult {
        let cleanProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanProjectId.isEmpty else {
            return SharedProjectPurgeResult(
                projectId: projectId,
                removedSharedCacheEntry: false,
                removedTranscriptCount: 0,
                removedShareLinkCount: 0,
                removedPhotoCount: 0,
                removedProjectFolderPaths: [],
                removedProjectSyncBindings: 0,
                purgedMeetingIDs: []
            )
        }

        // 1. Remove third-party shared project metadata/bundle cache entry.
        let sharedStore = SharedProjectLocalCacheStore(root: cacheRoot, origin: origin, userId: userId)
        let removedEntry = sharedStore.remove(projectId: cleanProjectId)

        // 2. Collect all recordings/photos/share IDs associated with this revoked shared project.
        var recordingPairs: [(meetingId: String, recordingId: String)] = additionalRecordings
        var photoRefs: [(meetingId: String, photo: AccountMeetingPhoto)] = []
        var shareTokensToForget = revokedShareTokens
        let ownMeetings = Set(calendarCache.meetings.filter {
            $0.ownerUserId?.trimmingCharacters(in: .whitespacesAndNewlines) == userId
        }.map { $0.id.lowercased() })
        recordingPairs.removeAll { ownMeetings.contains($0.meetingId.lowercased()) }

        if let removedEntry {
            for ref in removedEntry.thirdPartyRecordings where !ownMeetings.contains(ref.meetingId.lowercased()) {
                recordingPairs.append((ref.meetingId, ref.recordingId))
                shareTokensToForget.append(contentsOf: ref.shareIds)
                if let photos = ref.photos {
                    for photo in photos {
                        photoRefs.append((ref.meetingId, photo))
                    }
                }
            }
        }

        // A project link alone does not prove a calendar meeting is third-party: the
        // calendar endpoint includes the signed-in user's own meetings. Expand cache
        // references only for meetings with explicit shared-recording provenance.
        var provenSharedMeetings = Set(recordingPairs.map { $0.meetingId.lowercased() })
        for meeting in calendarCache.meetings {
            let meetingID = meeting.id.lowercased()
            if !ownMeetings.contains(meetingID),
               let owner = meeting.ownerUserId?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty,
               meeting.project?.id.caseInsensitiveCompare(cleanProjectId) == .orderedSame {
                provenSharedMeetings.insert(meetingID)
            }
        }
        for meeting in calendarCache.meetings where provenSharedMeetings.contains(meeting.id.lowercased()) {
            for recording in meeting.recordings {
                recordingPairs.append((meeting.id, recording.id))
                recordingPairs.append((meeting.id, recording.transcriptCacheID(structured: false)))
                if recording.structuredSHA256 != nil {
                    recordingPairs.append((meeting.id, recording.transcriptCacheID(structured: true)))
                }
            }
            for photo in meeting.attachedPhotos {
                photoRefs.append((meeting.id, photo))
            }
        }

        // Deduplicate recording pairs while keeping order.
        var seenPairs = Set<String>()
        let uniqueRecordings = recordingPairs.filter { pair in
            let key = pair.meetingId.lowercased() + "\u{0}" + pair.recordingId.lowercased()
            return seenPairs.insert(key).inserted
        }

        // 3. Purge on-demand transcript cache files for the project's meetings.
        let transcriptCache = AccountTranscriptCache(root: cacheRoot, origin: origin, userId: userId)
        let removedTranscripts = transcriptCache.remove(uniqueRecordings)

        // 4. Purge revoked /s/* share URLs from AccountShareLinkStore.
        let shareLinkStore = AccountShareLinkStore(root: cacheRoot, origin: origin, userId: userId)
        let removedShareLinks = shareLinkStore.forget(
            tokensOrShareIDs: shareTokensToForget,
            knownRecordings: uniqueRecordings
        )

        // 5. Purge cached photos for third-party meetings of the revoked project.
        let removedPhotos: Int
        if let photoCacheRoot, !photoRefs.isEmpty {
            let photoCache = AccountPhotoCache(root: photoCacheRoot, origin: origin, userId: userId)
            removedPhotos = photoCache.remove(photoRefs)
        } else {
            removedPhotos = 0
        }

        // 6. Purge third-party materialized project bundle folders under `Projects/`,
        //    explicitly verifying we never touch `Recordings/`.
        let candidateNames = [removedEntry?.projectName, projectNameHint]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let removedFolders = purgeMaterializedProjectFolders(
            projectId: cleanProjectId,
            nameHints: candidateNames,
            projectsDirectory: projectsDirectory,
            recordingsDirectory: recordingsDirectory
        )

        // 7. Unbind third-party projectSync references for `cleanProjectId` and clear meeting project link
        //    for third-party meetings so stale shared metadata does not linger in calendar cache.
        var removedSyncBindings = 0
        if var syncState = calendarCache.projectSync {
            let beforePairs = syncState.pairs.count
            let beforeRecords = syncState.records.count
            let beforeQueue = syncState.queue.count
            syncState.pairs.removeAll { $0.accountId == cleanProjectId }
            syncState.records.removeAll { $0.id == cleanProjectId }
            syncState.queue.removeAll { $0.accountId == cleanProjectId }
            removedSyncBindings = (beforePairs - syncState.pairs.count)
                + (beforeRecords - syncState.records.count)
                + (beforeQueue - syncState.queue.count)
            calendarCache.projectSync = syncState
        }

        calendarCache.meetings.removeAll { provenSharedMeetings.contains($0.id.lowercased()) }

        return SharedProjectPurgeResult(
            projectId: cleanProjectId,
            removedSharedCacheEntry: removedEntry != nil,
            removedTranscriptCount: removedTranscripts,
            removedShareLinkCount: removedShareLinks,
            removedPhotoCount: removedPhotos,
            removedProjectFolderPaths: removedFolders,
            removedProjectSyncBindings: removedSyncBindings,
            purgedMeetingIDs: provenSharedMeetings.sorted()
        )
    }

    private static func purgeMaterializedProjectFolders(
        projectId: String,
        nameHints: [String],
        projectsDirectory: URL,
        recordingsDirectory: URL?
    ) -> [String] {
        let fm = FileManager.default
        let resolvedProjectsRoot = projectsDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedRecordingsRoot = recordingsDirectory?.standardizedFileURL.resolvingSymlinksInPath()
        guard fm.fileExists(atPath: resolvedProjectsRoot.path) else { return [] }

        var foldersToDelete = Set<URL>()
        for hint in nameHints {
            let candidate = ProjectContextEngineClient.projectFolderURL(for: hint, root: resolvedProjectsRoot)
                .standardizedFileURL.resolvingSymlinksInPath()
            // A name is not proof of ownership: a personal project may carry the
            // same name as the revoked shared one. Delete only what the project
            // id marker claims, exactly as the scan below does.
            if isContained(candidate, inside: resolvedProjectsRoot),
               fm.fileExists(atPath: candidate.path),
               folderMatchesProjectID(candidate, projectId: projectId) {
                foldersToDelete.insert(candidate)
            }
        }

        if let contents = try? fm.contentsOfDirectory(
            at: resolvedProjectsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for folder in contents {
                guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let resolvedFolder = folder.standardizedFileURL.resolvingSymlinksInPath()
                guard isContained(resolvedFolder, inside: resolvedProjectsRoot) else { continue }
                if folderMatchesProjectID(resolvedFolder, projectId: projectId) {
                    foldersToDelete.insert(resolvedFolder)
                }
            }
        }

        var removedPaths: [String] = []
        for folder in foldersToDelete.sorted(by: { $0.path < $1.path }) {
            // Never delete anything inside `Recordings/`.
            if let resolvedRecordingsRoot,
               folder.path == resolvedRecordingsRoot.path || isContained(folder, inside: resolvedRecordingsRoot) {
                continue
            }
            if (try? fm.removeItem(at: folder)) != nil {
                removedPaths.append(folder.path)
            }
        }
        return removedPaths
    }

    /// Header bytes read when looking for a project id marker. Coordinator puts
    /// it in the first lines of `PROJECT.md` and `CONTEXT.md`.
    private static let markerScanBytes = 16_384

    private static func folderMatchesProjectID(_ folder: URL, projectId: String) -> Bool {
        let markers = [
            "project_id: \"\(projectId)\"",
            "Proyecto ID: `\(projectId)`",
        ]
        for fileName in ["PROJECT.md", "CONTEXT.md"] {
            let fileURL = folder.appendingPathComponent(fileName)
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else { continue }
            defer { try? handle.close() }
            // The marker sits in the header, so a bounded read is enough — but
            // the boundary can land inside an accented character, and a strict
            // UTF-8 decode of that would return nil and silently spare a folder
            // that should go. Decode leniently instead.
            guard let data = try? handle.read(upToCount: markerScanBytes) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            if markers.contains(where: { text.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func isContained(_ url: URL, inside root: URL) -> Bool {
        url.path.hasPrefix(root.path + "/")
    }
}
