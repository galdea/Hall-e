import Foundation
import UserNotifications

/// Tells Gabriel when Deepgram transcription is about to stop, or has stopped,
/// for a money reason. Two independent things can halt it and both are covered:
///
/// - the Deepgram account running out of credit (the free grant being used up),
///   which the API reports as HTTP 402 or an insufficient-credits error code; and
/// - Imba-Context's own monthly spend guard being reached, which stops uploads locally
///   before any request is made.
///
/// Balance cannot be polled with a transcription-scoped key — Deepgram answers
/// `INSUFFICIENT_PERMISSIONS` without `billing:read`. Reacting to the failed
/// request is therefore the only path that actually gives notice.
enum DeepgramCreditReason: String {
    case creditExhausted = "credit-exhausted"
    case monthlyGuardReached = "monthly-guard-reached"
    /// The primary account ran dry and the spare took over. Transcription still
    /// works, so this is a warning, not a failure — but it must not be silent,
    /// because the spare is the last line before transcription stops entirely.
    case switchedToFallback = "switched-to-fallback"
}

@MainActor enum DeepgramCreditMonitor {
    /// One alert per reason per day, so a batch of failures is not a batch of alerts.
    static let renotifyInterval: TimeInterval = 24 * 60 * 60

    private static let defaults = UserDefaults.standard
    private static func key(_ reason: DeepgramCreditReason) -> String {
        "deepgramCreditNotified.\(reason.rawValue)"
    }

    static func shouldNotify(_ reason: DeepgramCreditReason, now: Date = Date()) -> Bool {
        guard let last = defaults.object(forKey: key(reason)) as? Date else { return true }
        return now.timeIntervalSince(last) >= renotifyInterval
    }

    /// Clears the throttle so a recovered account alerts again if it later fails.
    static func resetThrottle() {
        for reason in [DeepgramCreditReason.creditExhausted, .monthlyGuardReached, .switchedToFallback] {
            defaults.removeObject(forKey: key(reason))
        }
    }

    enum NotifyOutcome: Equatable {
        case posted
        case throttled
        case notAuthorized(String)
        case failed(String)
    }

    @discardableResult
    static func notify(_ reason: DeepgramCreditReason, detail: String? = nil,
                       now: Date = Date()) async -> NotifyOutcome {
        guard shouldNotify(reason, now: now) else { return .throttled }
        defaults.set(now, forKey: key(reason))

        let content = UNMutableNotificationContent()
        switch reason {
        case .creditExhausted:
            content.title = PublicUICopy.text("Deepgram credit has run out", "El crédito de Deepgram se acabó")
            content.body = detail ?? PublicUICopy.text(
                "Every configured Deepgram account is out of credit, so meeting transcription has stopped. Recordings and audio are kept, and queued meetings will transcribe once credit is restored.",
                "Todas las cuentas de Deepgram configuradas se quedaron sin crédito, así que la transcripción de reuniones se detuvo. Las grabaciones y el audio se conservan, y las reuniones en cola se transcribirán cuando vuelva a haber crédito.")
        case .monthlyGuardReached:
            content.title = PublicUICopy.text("Imba-Context paused Deepgram uploads", "Imba-Context pausó los envíos a Deepgram")
            content.body = detail ?? PublicUICopy.text(
                "The monthly spending limit was reached. Raise it in Settings → Transcription to continue.",
                "Se alcanzó el límite mensual de gasto. Súbelo en Ajustes → Transcripción para continuar.")
        case .switchedToFallback:
            content.title = PublicUICopy.text("Deepgram switched to the fallback account",
                                              "Deepgram cambió a la cuenta de respaldo")
            content.body = detail ?? PublicUICopy.text(
                "The primary Deepgram account is out of credit. Transcription continues on the fallback key — top the primary up, or add another spare, before this one runs out too.",
                "La cuenta principal de Deepgram se quedó sin crédito. La transcripción sigue con la clave de respaldo; recarga la principal, o agrega otra de repuesto, antes de que esta también se acabe.")
        }
        content.sound = .default

        // A credit alert follows a transcription, including one retried at
        // launch, so it must not be the thing that makes macOS ask.
        let status = await NotificationScheduler.shared.authorizationStatus()
        guard status == .authorized || status == .provisional else {
            Log.notify.error("deepgram credit alert suppressed: notifications not authorized")
            return .notAuthorized("authorization status \(status.rawValue)")
        }
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "halle-deepgram-\(reason.rawValue)-\(UUID().uuidString)",
                content: content, trigger: nil))
            Log.notify.info("deepgram credit alert posted: \(reason.rawValue, privacy: .public)")
            return .posted
        } catch {
            Log.notify.error("deepgram credit alert failed: \(error, privacy: .public)")
            return .failed(error.localizedDescription)
        }
    }

    /// Maps a provider failure onto an alert. Only money-related failures notify;
    /// a transient 500 or a bad request must not cry wolf about credit.
    /// Called after a successful transcription so a silent failover still tells
    /// Gabriel the primary account is finished.
    static func noteCredentialUsed(_ credential: String?) async {
        guard credential == "fallback" else { return }
        await notify(.switchedToFallback)
    }

    static func handle(_ error: DeepgramError) async {
        switch error {
        case .creditExhausted(let message):
            await notify(.creditExhausted, detail: message)
        case .spendLimitExceeded(let projected, let limit):
            await notify(.monthlyGuardReached,
                         detail: "$\(String(format: "%.2f", projected)) would pass your $\(String(format: "%.2f", limit)) monthly limit. Raise it in Settings → Transcription to continue.")
        default:
            break
        }
    }

    // MARK: - Balance diagnostic

    /// Reads the remaining balance when the key is allowed to. Returns `nil` when
    /// the scope is missing, the network fails, or the account has no balance
    /// record — none of which are evidence that credit is gone, so none notify.
    /// Only the operator diagnostics call this; nothing polls it.
    static func remainingBalanceUSD(session: URLSession = PrivateHTTP.session) async -> Double? {
        guard let key = try? await KeychainStore.getAsync(account: KeychainStore.deepgramTranscriptionAccount),
              !key.isEmpty else { return nil }

        func get(_ url: URL) async -> [String: Any]? {
            var request = URLRequest(url: url)
            request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 20
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return json
        }

        guard let projects = await get(URL(string: "https://api.deepgram.com/v1/projects")!),
              let list = projects["projects"] as? [[String: Any]],
              let projectID = list.first?["project_id"] as? String,
              let balances = await get(URL(string: "https://api.deepgram.com/v1/projects/\(projectID)/balances")!),
              let entries = balances["balances"] as? [[String: Any]] else { return nil }

        let total = entries.compactMap { $0["amount"] as? Double }.reduce(0, +)
        return total
    }
}
