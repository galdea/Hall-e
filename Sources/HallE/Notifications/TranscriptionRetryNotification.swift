import CryptoKit
import Foundation
import UserNotifications

/// A notification never selects a provider or authorizes a fresh cloud upload.
@MainActor
enum TranscriptionRetryNotification {
    nonisolated static let marker = "halle-transcription-retry"
    private static var inFlight = Set<String>()

    enum Route: Equatable { case local(String), existingSpeechmatics }

    static func route(for job: TranscriptionJob) -> Route? {
        guard job.attemptID != nil, !CloudFallbackPolicy.requiresReview(job.cloud),
              job.status == .retryableFailed || (job.status == .actionRequired && job.automaticRetriesExhausted == true)
        else { return nil }
        if job.cloud?.provider == .speechmatics, let id = job.cloud?.providerJobID, !id.isEmpty {
            return .existingSpeechmatics
        }
        if job.cloud?.providerJobID == nil, let language = job.lastLocalLanguage, !language.isEmpty {
            return .local(language)
        }
        return nil
    }

    private static func stamp(_ account: AccountConnection) -> String {
        SHA256.hash(data: Data(account.credentials.token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func current(sessionID: UUID, owner: String, accountStamp: String, attempt: UUID) -> (RecordingSession, Route)? {
        let model = AccountAgendaModel.shared
        guard model.partition == owner, let account = model.account, !account.expired, stamp(account) == accountStamp,
              let session = RecordingStore.activeAccountSessions(forTranscription: true).first(where: { $0.id == sessionID }),
              session.captureOwnerPartition == owner, let job = session.transcriptionJob, job.attemptID == attempt,
              let route = route(for: job),
              MeetingTranscriptionAction.forSession(session, isProcessing: RecordingCoordinator.isProcessing(sessionID: sessionID)) == .transcribe
        else { return nil }
        return (session, route)
    }

    static func postIfEligible(sessionID: UUID) async {
        let model = AccountAgendaModel.shared
        guard AppPreferences.notificationsEnabled, let owner = model.partition, let account = model.account,
              let session = RecordingStore.activeAccountSessions(forTranscription: true).first(where: { $0.id == sessionID }),
              let attempt = session.transcriptionJob?.attemptID else { return }
        let accountStamp = stamp(account)
        guard current(sessionID: sessionID, owner: owner, accountStamp: accountStamp, attempt: attempt) != nil else { return }
        let key = "transcription-retry.\(owner).\(sessionID.uuidString)"
        let attemptString = attempt.uuidString
        guard UserDefaults.standard.string(forKey: key) != attemptString, inFlight.insert(key).inserted else { return }
        defer { inFlight.remove(key) }
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional,
              current(sessionID: sessionID, owner: owner, accountStamp: accountStamp, attempt: attempt) != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = PublicUICopy.text("Retry transcription", "Reintentar transcripción")
        content.body = PublicUICopy.text("Your recording is saved. Tap to retry.", "Tu grabación está guardada. Toca para reintentar.")
        content.userInfo = ["kind": marker, "session": sessionID.uuidString, "owner": owner,
                            "accountStamp": accountStamp, "attempt": attemptString]
        // No sound, meeting name, recording path, or transcript is included.
        let identifier = marker + "|" + attemptString
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
            guard current(sessionID: sessionID, owner: owner, accountStamp: accountStamp, attempt: attempt) != nil else {
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                return
            }
            UserDefaults.standard.set(attemptString, forKey: key)
        } catch { /* No permission prompt or repeated timer; the recording remains available. */ }
    }

    static func retry(session: String, owner: String, accountStamp: String, attempt: String) {
        guard let sessionID = UUID(uuidString: session), let attemptID = UUID(uuidString: attempt),
              let (_, route) = current(sessionID: sessionID, owner: owner, accountStamp: accountStamp, attempt: attemptID)
        else { return }
        let language: String?
        switch route { case .local(let value): language = value; case .existingSpeechmatics: language = nil }
        RecordingCoordinator.requestTranscription(sessionID: sessionID, notificationLocalLanguage: language)
    }
}
