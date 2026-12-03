import Foundation

enum CloudTranscriptionSpendError: Error, Equatable {
    case limitExceeded(projected: Double, limit: Double)
}

struct CloudTranscriptionSpendEntry: Codable, Equatable {
    var fingerprint: String
    var month: String
    var estimatedUSD: Double
    var state: String
    var requestID: String?
    var updatedAt: Date
    var provider: CloudTranscriptionProvider
    var rateUSDPerHour: Double?
    var rateObservedAt: String?

    init(fingerprint: String, month: String, estimatedUSD: Double, state: String,
         requestID: String?, updatedAt: Date, provider: CloudTranscriptionProvider,
         rateUSDPerHour: Double? = nil, rateObservedAt: String? = nil) {
        self.fingerprint = fingerprint
        self.month = month
        self.estimatedUSD = estimatedUSD
        self.state = state
        self.requestID = requestID
        self.updatedAt = updatedAt
        self.provider = provider
        self.rateUSDPerHour = rateUSDPerHour
        self.rateObservedAt = rateObservedAt
    }

    private enum CodingKeys: String, CodingKey {
        case fingerprint, month, estimatedUSD, state, requestID, updatedAt
        case provider, rateUSDPerHour, rateObservedAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fingerprint = try values.decode(String.self, forKey: .fingerprint)
        month = try values.decode(String.self, forKey: .month)
        estimatedUSD = try values.decode(Double.self, forKey: .estimatedUSD)
        state = try values.decode(String.self, forKey: .state)
        requestID = try values.decodeIfPresent(String.self, forKey: .requestID)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        // Schema v1 contained only Deepgram entries.
        provider = try values.decodeIfPresent(CloudTranscriptionProvider.self, forKey: .provider) ?? .deepgram
        rateUSDPerHour = try values.decodeIfPresent(Double.self, forKey: .rateUSDPerHour)
        rateObservedAt = try values.decodeIfPresent(String.self, forKey: .rateObservedAt)
    }
}

struct CloudTranscriptionSpendLedgerDocument: Codable, Equatable {
    var schemaVersion = 2
    var entries: [CloudTranscriptionSpendEntry] = []
}

enum CloudTranscriptionSpendLedger {
    static func authorize(provider: CloudTranscriptionProvider, estimateUSD: Double,
                          fingerprint: String, rateUSDPerHour: Double? = nil,
                          rateObservedAt: String? = nil, now: Date = Date(),
                          url: URL = AppPaths.cloudTranscriptionSpendLedgerFile) throws {
        var ledger = load(url: url)
        let month = monthKey(now)
        let existing = ledger.entries.firstIndex { $0.fingerprint == fingerprint }
        if let existing, ledger.entries[existing].state != "failed" { return }
        let projected = ledger.entries
            .filter { $0.month == month && ["reserved", "completed", "ambiguous"].contains($0.state) }
            .reduce(estimateUSD) { $0 + $1.estimatedUSD }
        let limit = AppPreferences.cloudTranscriptionMonthlyLimitUSD
        guard projected <= limit else {
            throw CloudTranscriptionSpendError.limitExceeded(projected: projected, limit: limit)
        }
        let entry = CloudTranscriptionSpendEntry(fingerprint: fingerprint, month: month,
                                                 estimatedUSD: estimateUSD, state: "reserved",
                                                 requestID: nil, updatedAt: now, provider: provider,
                                                 rateUSDPerHour: rateUSDPerHour,
                                                 rateObservedAt: rateObservedAt)
        // Reuse a released reservation in place. A second entry for the same
        // fingerprint would be invisible to `complete` and `markAmbiguous`,
        // which settle the first one they find — leaving the new reservation
        // counted against the monthly guard for a request that did settle.
        if let existing { ledger.entries[existing] = entry } else { ledger.entries.append(entry) }
        save(ledger, url: url)
    }

    /// Releases a reservation for a request the provider definitively did not
    /// process, so money that was never spent stops counting against the
    /// monthly guard. Only a reservation is released: a completed or ambiguous
    /// entry records a charge that may be real and is never rewritten here.
    static func release(fingerprint: String, now: Date = Date(),
                        url: URL = AppPaths.cloudTranscriptionSpendLedgerFile) {
        var ledger = load(url: url)
        guard let index = ledger.entries.firstIndex(where: {
            $0.fingerprint == fingerprint && $0.state == "reserved"
        }) else { return }
        ledger.entries[index].state = "failed"
        ledger.entries[index].updatedAt = now
        save(ledger, url: url)
    }

    /// Ages out reservations left behind by builds that never released one for
    /// a failed request. A reservation is written before the request and
    /// settled after it, so one still open long after any request could be in
    /// flight is one no settle is coming for.
    ///
    /// It cannot be proved from the ledger alone that such a reservation was
    /// never charged: before this build only `complete` wrote `requestID`, so a
    /// Speechmatics job that was accepted and then failed validation looks
    /// exactly like a request that never left the Mac. `keeping` is how the
    /// caller excludes the ones a recording can still account for. Completed
    /// and ambiguous entries are untouched, and re-running finds nothing left
    /// to change.
    @discardableResult
    static func repairStaleReservations(olderThan age: TimeInterval = 48 * 60 * 60,
                                        keeping protected: Set<String> = [],
                                        now: Date = Date(),
                                        url: URL = AppPaths.cloudTranscriptionSpendLedgerFile) -> Int {
        var ledger = load(url: url)
        let cutoff = now.addingTimeInterval(-age)
        var repaired = 0
        for index in ledger.entries.indices
        where ledger.entries[index].state == "reserved"
            && ledger.entries[index].requestID == nil
            && ledger.entries[index].updatedAt < cutoff
            && !protected.contains(ledger.entries[index].fingerprint) {
            ledger.entries[index].state = "failed"
            ledger.entries[index].updatedAt = now
            repaired += 1
        }
        // An unreadable ledger loads as an empty document. Writing one back
        // would erase the recorded spend it could not decode, so a pass that
        // changed nothing writes nothing.
        guard repaired > 0 else { return 0 }
        save(ledger, url: url)
        return repaired
    }

    /// Preserve reservations for acknowledged jobs and uploads whose outcome is still unknown.
    static func chargeableFingerprints(in sessions: [RecordingSession]) -> Set<String> {
        var fingerprints = Set<String>()
        for session in sessions {
            guard let job = session.transcriptionJob else { continue }
            if let priorUpload = job.interruptedDeepgramUpload { fingerprints.insert(priorUpload.requestFingerprint) }
            if let cloud = job.cloud, cloud.providerJobID != nil || cloud.requestID != nil
                || CloudFallbackPolicy.requiresReview(cloud) {
                fingerprints.insert(cloud.requestFingerprint)
            }
        }
        return fingerprints
    }

    /// Runs the repair once. Later stale reservations cannot accumulate: every
    /// error path that is known not to have reached a provider now releases its
    /// own reservation.
    static func repairStaleReservationsOnce() {
        guard AppPreferences.cloudSpendLedgerRepair < 1 else { return }
        let repaired = repairStaleReservations(
            keeping: chargeableFingerprints(in: RecordingStore.allSessions()))
        AppPreferences.cloudSpendLedgerRepair = 1
        if repaired > 0 {
            Log.rec.info("released \(repaired, privacy: .public) stale cloud spend reservation(s)")
        }
    }

    static func complete(provider: CloudTranscriptionProvider, estimateUSD: Double,
                         fingerprint: String, requestID: String?, now: Date = Date(),
                         url: URL = AppPaths.cloudTranscriptionSpendLedgerFile) {
        var ledger = load(url: url)
        if let index = ledger.entries.firstIndex(where: { $0.fingerprint == fingerprint }) {
            ledger.entries[index].state = "completed"
            // A later call carries the provider's reference; an earlier one
            // settles the charge the moment the provider accepted the audio.
            if let requestID { ledger.entries[index].requestID = requestID }
            ledger.entries[index].updatedAt = now
        } else {
            ledger.entries.append(.init(fingerprint: fingerprint, month: monthKey(now),
                                        estimatedUSD: estimateUSD, state: "completed",
                                        requestID: requestID, updatedAt: now, provider: provider))
        }
        save(ledger, url: url)
    }

    static func markAmbiguous(fingerprint: String, now: Date = Date(),
                              url: URL = AppPaths.cloudTranscriptionSpendLedgerFile) {
        var ledger = load(url: url)
        guard let index = ledger.entries.firstIndex(where: { $0.fingerprint == fingerprint }) else { return }
        ledger.entries[index].state = "ambiguous"
        ledger.entries[index].updatedAt = now
        save(ledger, url: url)
    }

    static func load(url: URL = AppPaths.cloudTranscriptionSpendLedgerFile) -> CloudTranscriptionSpendLedgerDocument {
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(CloudTranscriptionSpendLedgerDocument.self, from: data) else {
            return .init()
        }
        return value
    }

    static func save(_ ledger: CloudTranscriptionSpendLedgerDocument,
                     url: URL = AppPaths.cloudTranscriptionSpendLedgerFile) {
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        try? data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func monthKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "America/Santiago")
        formatter.dateFormat = "yyyy-MM"
        return formatter.string(from: date)
    }
}
