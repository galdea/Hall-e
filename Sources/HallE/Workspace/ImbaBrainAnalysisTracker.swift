import Foundation

/// Persisted metadata for a single meeting that completed ImbaBrain cloud analysis.
struct ImbaBrainAnalysisRecord: Codable, Equatable, Sendable {
    var analyzedAt: Date
    var assignedProjects: [String]
    var pendingCount: Int
    var needsUserConfirmation: Bool

    init(
        analyzedAt: Date = Date(),
        assignedProjects: [String] = [],
        pendingCount: Int = 0,
        needsUserConfirmation: Bool = false
    ) {
        self.analyzedAt = analyzedAt
        self.assignedProjects = assignedProjects
        self.pendingCount = pendingCount
        self.needsUserConfirmation = needsUserConfirmation
    }
}

/// Thread-safe persistent tracker of meetings analyzed by ImbaBrain, plus in-memory
/// tracking of meetings currently queued or in-flight for background analysis.
///
/// Stored at `~/Library/Application Support/Hall-e/imba-brain-analyzed.json` in
/// production; unit tests pass an explicit temporary `fileURL` (and `.shared`
/// runs in-memory-only under unit tests so tests never touch user app data).
final class ImbaBrainAnalysisTracker: @unchecked Sendable {
    static var defaultFileURL: URL {
        AppPaths.appSupport.appendingPathComponent("imba-brain-analyzed.json")
    }

    static let shared = ImbaBrainAnalysisTracker(
        fileURL: RecordingCoordinator.isRunningUnitTests ? nil : defaultFileURL
    )

    private let lock = NSLock()
    private let fileURL: URL?
    private var records: [String: ImbaBrainAnalysisRecord] = [:]
    private var inFlightMeetingIds: Set<String> = []
    private var failedIDs: Set<String> = []

    enum State { case pending, failed, review, ready }

    func state(for meetingId: String) -> State? {
        let key = normalize(meetingId)
        return lock.withLock {
            ensureLoadedLocked()
            if inFlightMeetingIds.contains(key) { return .pending }
            if failedIDs.contains(key) { return .failed }
            guard let record = records[key] else { return nil }
            return record.pendingCount > 0 || record.needsUserConfirmation ? .review : .ready
        }
    }

    func markFailed(meetingId: String) {
        let key = normalize(meetingId)
        guard !key.isEmpty else { return }
        lock.withLock {
            inFlightMeetingIds.remove(key)
            failedIDs.insert(key)
        }
        postStateChanged(meetingId: key, status: "failed")
    }

    private var loadedFromDisk = false

    init(fileURL: URL? = ImbaBrainAnalysisTracker.defaultFileURL) {
        self.fileURL = fileURL
    }

    func isAnalyzed(meetingId: String) -> Bool {
        let key = normalize(meetingId)
        guard !key.isEmpty else { return false }
        return lock.withLock {
            ensureLoadedLocked()
            return records[key] != nil
        }
    }

    func record(for meetingId: String) -> ImbaBrainAnalysisRecord? {
        let key = normalize(meetingId)
        guard !key.isEmpty else { return nil }
        return lock.withLock {
            ensureLoadedLocked()
            return records[key]
        }
    }

    func allRecords() -> [String: ImbaBrainAnalysisRecord] {
        lock.withLock {
            ensureLoadedLocked()
            return records
        }
    }

    func markAnalyzed(
        meetingId: String,
        assignedProjects: [String],
        pendingCount: Int,
        needsUserConfirmation: Bool,
        analyzedAt: Date = Date()
    ) {
        let key = normalize(meetingId)
        guard !key.isEmpty else { return }
        let entry = ImbaBrainAnalysisRecord(
            analyzedAt: analyzedAt,
            assignedProjects: assignedProjects,
            pendingCount: max(0, pendingCount),
            needsUserConfirmation: needsUserConfirmation
        )
        lock.withLock {
            ensureLoadedLocked()
            failedIDs.remove(key)
            records[key] = entry
            inFlightMeetingIds.remove(key)
            saveLocked()
        }
        postStateChanged(meetingId: key, status: "analyzed")
    }

    /// Reconciles local tracker state with server truth (e.g. from `GET /findings` or
    /// after resolving a pending finding/segment in `ContextReviewSheet`).
    /// - Clears `.failed` when the server actually persisted findings or segments.
    /// - Updates `.review` -> `.ready` when all pending items are resolved (`pendingCount == 0`).
    /// - Leaves an unanalyzed meeting (`nil`) untouched when the server has zero findings/segments.
    /// - No-ops (no disk write, no notification) when the existing record already matches.
    /// - Posts `"reconciled"` (never `"analyzed"`) so observing views update state without re-fetching.
    @discardableResult
    func reconcile(
        meetingId: String,
        hasServerResults: Bool,
        pendingCount: Int,
        needsUserConfirmation: Bool,
        assignedProjects: [String]? = nil
    ) -> Bool {
        let key = normalize(meetingId)
        guard !key.isEmpty else { return false }
        let clampedPending = max(0, pendingCount)
        let effectiveConfirmation = needsUserConfirmation || clampedPending > 0
        let updated: Bool = lock.withLock {
            ensureLoadedLocked()
            if inFlightMeetingIds.contains(key) { return false }
            let existing = records[key]
            let wasFailed = failedIDs.contains(key)
            guard hasServerResults || existing != nil else { return false }
            let targetAssigned = (assignedProjects?.isEmpty == false)
                ? assignedProjects!
                : (existing?.assignedProjects ?? [])
            let unchanged = !wasFailed
                && existing != nil
                && existing?.pendingCount == clampedPending
                && existing?.needsUserConfirmation == effectiveConfirmation
                && existing?.assignedProjects == targetAssigned
            if unchanged {
                return false
            }
            failedIDs.remove(key)
            var entry = existing ?? ImbaBrainAnalysisRecord(
                analyzedAt: Date(),
                assignedProjects: targetAssigned,
                pendingCount: clampedPending,
                needsUserConfirmation: effectiveConfirmation
            )
            entry.assignedProjects = targetAssigned
            entry.pendingCount = clampedPending
            entry.needsUserConfirmation = effectiveConfirmation
            records[key] = entry
            saveLocked()
            return true
        }
        if updated {
            postStateChanged(meetingId: key, status: "reconciled")
        }
        return updated
    }

    func clear(meetingId: String) {
        let key = normalize(meetingId)
        guard !key.isEmpty else { return }
        let removed = lock.withLock { () -> Bool in
            ensureLoadedLocked()
            let had = records.removeValue(forKey: key) != nil || failedIDs.contains(key)
            failedIDs.remove(key)
            if had {
                saveLocked()
            }
            return had
        }
        if removed {
            postStateChanged(meetingId: key, status: "cleared")
        }
    }

    func markInFlight(meetingId: String) {
        let key = normalize(meetingId)
        guard !key.isEmpty else { return }
        let inserted = lock.withLock { inFlightMeetingIds.insert(key).inserted }
        if inserted {
            postStateChanged(meetingId: key, status: "inFlight")
        }
    }

    func markInFlight(meetingIds: [String]) {
        let keys = meetingIds.map(normalize).filter { !$0.isEmpty }
        guard !keys.isEmpty else { return }
        let changed = lock.withLock { () -> Bool in
            let before = inFlightMeetingIds.count
            inFlightMeetingIds.formUnion(keys)
            return inFlightMeetingIds.count != before
        }
        if changed {
            postStateChanged(meetingId: nil, status: "inFlight")
        }
    }

    func clearInFlight(meetingId: String) {
        let key = normalize(meetingId)
        guard !key.isEmpty else { return }
        let removed = lock.withLock { inFlightMeetingIds.remove(key) != nil }
        if removed {
            postStateChanged(meetingId: key, status: "idle")
        }
    }

    func clearInFlight(meetingIds: [String]) {
        let keys = Set(meetingIds.map(normalize).filter { !$0.isEmpty })
        guard !keys.isEmpty else { return }
        let changed = lock.withLock { () -> Bool in
            let before = inFlightMeetingIds.count
            inFlightMeetingIds.subtract(keys)
            return inFlightMeetingIds.count != before
        }
        if changed {
            postStateChanged(meetingId: nil, status: "idle")
        }
    }

    func isInFlight(meetingId: String) -> Bool {
        let key = normalize(meetingId)
        guard !key.isEmpty else { return false }
        return lock.withLock { inFlightMeetingIds.contains(key) }
    }

    private func normalize(_ meetingId: String) -> String {
        ProjectContextEngineClient.normalizeMeetingId(meetingId)
    }

    private func ensureLoadedLocked() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            records = try decoder.decode([String: ImbaBrainAnalysisRecord].self, from: data)
        } catch {
            Log.rec.warning("ImbaBrainAnalysisTracker load failed: \(error.localizedDescription, privacy: .public)")
            records = [:]
        }
    }

    private func saveLocked() {
        guard let fileURL else { return }
        do {
            let dir = fileURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(records)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Log.rec.warning("ImbaBrainAnalysisTracker save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func postStateChanged(meetingId: String?, status: String) {
        var info: [String: Any] = ["status": status]
        if let meetingId {
            info["meetingId"] = meetingId
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .imbaBrainAnalysisStateChanged,
                object: nil,
                userInfo: info
            )
        }
    }
}

extension Notification.Name {
    static let imbaBrainAnalysisStateChanged = Notification.Name("imba.brainAnalysisStateChanged")
}
