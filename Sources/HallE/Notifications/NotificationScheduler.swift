import Foundation
import UserNotifications
import GRDB
import CoreGraphics
import AppKit

/// Applies `NotificationPlanner` decisions to UNUserNotificationCenter and keeps
/// the `notification_record` ledger so meetings never re-notify on every resync.
@MainActor
final class NotificationScheduler {
    static let shared = NotificationScheduler()

    static let categoryId = NotificationCopy.Category.meeting
    static let morningAgendaCategoryId = NotificationCopy.Category.morningAgenda
    static let recordingSilenceCategoryId = NotificationCopy.Category.recordingSilence
    static let recordingEndCategoryId = NotificationCopy.Category.recordingEnd
    /// Resolved on first use, so a scheduler built with an injected client in a
    /// test never reaches the real notification system.
    private lazy var center = UNUserNotificationCenter.current()
    /// Likewise lazy, so `init(client:)` can replace it before anything asks.
    private lazy var client: NotificationSystemClient = SystemNotificationClient()
    private let delegate = NotificationDelegate()
    private var authorized = false
    private var reconcileGeneration = 0
    private var reconciling = false
    private var queuedReconcile: ([UnifiedEvent], (UnifiedEvent) -> String?)?
    private var recordingPromptIdentifiers: Set<String> = []
    private var morningActivityTimer: Timer?
    private var morningWakeObserver: NSObjectProtocol?
    private var lastMouseActivityAt: Date?
    private var pendingMorningActivityAt: Date?
    private var morningAgendaDaysInFlight: Set<String> = []
    private var schedulingErrors: [String: String] = [:]
    private var languageObserver: NSObjectProtocol?

    private init() {}

    /// A scheduler over an injected notification system, for tests that need to
    /// see which paths ask macOS for permission and which only read it.
    init(client: NotificationSystemClient) {
        self.client = client
    }

    func configure() {
        center.delegate = delegate
        startMorningActivityMonitoring()
        registerCategories()
        // Action titles are baked into the registered categories, so a language
        // change has to re-register them. Pending reminders carry their copy in
        // the request, and `NotificationPlanner.needsReplacement` already diffs
        // title and body, so reconciling re-renders those too.
        if languageObserver == nil {
            languageObserver = NotificationCenter.default.addObserver(
                forName: .halleAppLanguageChanged, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.registerCategories()
                    // Reconciling asks for authorization, which launch gates on
                    // onboarding being finished; don't let a language change in
                    // the setup assistant bring the prompt forward.
                    guard AppPreferences.onboardingCompleted else { return }
                    await self?.refreshReminders()
                }
            }
        }
    }

    private func registerCategories() {
        center.setNotificationCategories(Set(NotificationCopy.categories()))
    }

    enum RecordingPromptKind { case silence, scheduledEnd }

    func postRecordingPrompt(_ kind: RecordingPromptKind, sessionID: UUID, promptID: UUID) {
        let identifier = "halle-recording-prompt|\(promptID.uuidString)"
        recordingPromptIdentifiers.insert(identifier)
        Task {
            // The silence and scheduled-end prompts are raised by a timer, not
            // by the user, and `RecordingService` already shows both in the
            // recording window. The notification is the second surface, so it
            // adopts the decision rather than asking for one mid-recording.
            await adoptExistingAuthorization()
            guard authorized, RecordingService.shared.currentSession?.id == sessionID,
                  RecordingService.shared.activePromptID == promptID else { return }
            let content = UNMutableNotificationContent()
            content.title = kind == .silence ? NotificationCopy.stillRecordingTitle : NotificationCopy.scheduledEndTitle
            content.body = kind == .silence
                ? NotificationCopy.silenceBody(silenceSeconds: Int(AppPreferences.recordingSilenceSeconds),
                                               autoStop: true,
                                               confirmationSeconds: Int(AppPreferences.recordingConfirmationSeconds))
                : NotificationCopy.scheduledEndBody
            content.categoryIdentifier = kind == .silence
                ? Self.recordingSilenceCategoryId : Self.recordingEndCategoryId
            content.sound = .default
            content.userInfo = ["recordingPrompt": kind == .silence ? "silence" : "scheduledEnd", "recordingSessionID": sessionID.uuidString, "recordingPromptID": promptID.uuidString]
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            try? await center.add(request)
            if RecordingService.shared.currentSession?.id != sessionID || RecordingService.shared.activePromptID != promptID {
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
            }
        }
    }

    func postRecordingAudioFault(sessionID: UUID, message: String) {
        Task {
            await adoptExistingAuthorization()
            guard authorized, RecordingService.shared.currentSession?.id == sessionID else { return }
            let content = UNMutableNotificationContent()
            content.title = PublicUICopy.text("Check the recording audio", "Revisa el audio de la grabación")
            content.body = message
            content.sound = .default
            let request = UNNotificationRequest(identifier: "halle-recording-audio-fault|\(sessionID)", content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    /// A screen recording the owner asked for is not running. The popover is
    /// transient and the Workspace window is usually closed during a call, so
    /// without this the only two surfaces that can say so are both gone by the
    /// time it matters.
    ///
    /// ADR 0011 (*Security and privacy*) forbids a notification that **names a
    /// file or a surface**, because a notification is visible on a shared
    /// screen. These bodies are fixed sentences per kind: no file name, no
    /// window, no app, no path, and never the state message or a system error
    /// string. `NotificationScheduler` is still never handed stream-error,
    /// low-disk or recovered-orphan text — those stay in the banner. Flagged
    /// in the slice notes as an owner reading of that clause.
    func postScreenRecordingProblem(_ problem: ScreenRecordingProblem) {
        guard Self.hasApplicationBundle else { return }
        // The caller's rule, repeated here because this method is public: a
        // stream error and a low-disk stop never leave the in-app banner.
        guard problem.mayNotify else { return }
        let body = Self.screenRecordingProblemBody(problem)
        Task {
            // Adopts an authorization the owner already gave; it never asks for
            // a new one (the quiet-launch rule).
            await adoptExistingAuthorization()
            guard authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = PublicUICopy.text("Imba-Context is not recording a screen",
                                              "Imba-Context no está grabando ninguna pantalla")
            content.body = body
            // Silent for a picker the owner closed on purpose: deciding not to
            // record is a normal outcome, and a sound mid-call for it is noise.
            content.sound = problem == .pickerDismissed ? nil : .default
            let request = UNNotificationRequest(identifier: "halle-screen-recording-problem",
                                                content: content, trigger: nil)
            center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
            try? await center.add(request)
        }
    }

    /// Posts a local macOS notification when ImbaBrain holds back items or needs
    /// user confirmation after analyzing a meeting transcript.
    func postPendingContextReview(sessionID: UUID, meetingTitle: String, pendingCount: Int) {
        guard Self.hasApplicationBundle, pendingCount > 0 else { return }
        let title = NotificationCopy.pendingReviewTitle()
        let body = NotificationCopy.pendingReviewBody(meetingTitle: meetingTitle, pendingCount: pendingCount)
        let identifier = "halle-context-review|\(sessionID.uuidString)"
        Task {
            await adoptExistingAuthorization()
            guard authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = [
                "contextReviewSessionID": sessionID.uuidString,
                "pendingCount": pendingCount,
            ]
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
            try? await center.add(request)
        }
    }

    /// Posts a single summary macOS notification at the end of an automatic
    /// ImbaBrain backfill batch when one or more meetings need user review.
    func postPendingContextReviewBatch(
        meetingsCount: Int,
        totalPendingItems: Int,
        firstSessionID: UUID? = nil,
        singleMeetingTitle: String? = nil
    ) {
        guard Self.hasApplicationBundle, meetingsCount > 0, totalPendingItems > 0 else { return }
        if meetingsCount == 1, let firstSessionID {
            postPendingContextReview(
                sessionID: firstSessionID,
                meetingTitle: singleMeetingTitle ?? "",
                pendingCount: totalPendingItems
            )
            return
        }
        let title = NotificationCopy.pendingReviewTitle()
        let body = NotificationCopy.pendingReviewBatchBody(
            meetingsCount: meetingsCount,
            pendingCount: totalPendingItems
        )
        let identifier = "halle-context-review|batch"
        Task {
            await adoptExistingAuthorization()
            guard authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            var info: [AnyHashable: Any] = [
                "pendingCount": totalPendingItems,
                "meetingsCount": meetingsCount,
                "isBatchSummary": true,
            ]
            if let firstSessionID {
                info["contextReviewSessionID"] = firstSessionID.uuidString
            }
            content.userInfo = info
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
            try? await center.add(request)
        }
    }

    /// One fixed sentence per outcome. Pure and `nonisolated`, so the "names
    /// nothing" rule is checkable without a notification centre.
    nonisolated static func screenRecordingProblemBody(_ problem: ScreenRecordingProblem) -> String {
        switch problem {
        case .pickerDismissed:
            PublicUICopy.text("No window was chosen, so the screen recording never started.",
                              "No elegiste ninguna ventana, así que la grabación de pantalla no empezó.")
        case .noPicture:
            PublicUICopy.text("No picture arrived, so nothing was recorded. Try again.",
                              "No llegó ninguna imagen, así que no se grabó nada. Inténtalo de nuevo.")
        case .permissionDenied:
            PublicUICopy.text("macOS did not allow it. Give Imba-Context permission in System Settings.",
                              "macOS no lo permitió. Dale permiso a Imba-Context en Ajustes del Sistema.")
        case .streamEnded:
            PublicUICopy.text("The screen recording stopped on its own. The meeting's audio is still recording.",
                              "La grabación de pantalla se detuvo sola. El audio de la reunión sigue grabándose.")
        case .writeFailed:
            PublicUICopy.text("The video file could not be finished, so the screen recording is incomplete.",
                              "No se pudo terminar el archivo de video, así que la grabación de pantalla quedó incompleta.")
        case .clipNotRecorded:
            PublicUICopy.text("The video was saved but the meeting could not be updated. Open Imba-Context to check.",
                              "El video se guardó pero no se pudo actualizar la reunión. Abre Imba-Context para revisar.")
        case .other:
            PublicUICopy.text("The screen recording did not start. Open Imba-Context to see why.",
                              "La grabación de pantalla no empezó. Abre Imba-Context para ver por qué.")
        }
    }

    func clearRecordingPrompts() {
        let identifiers = Array(recordingPromptIdentifiers) + ["halle-recording-prompt"]
        recordingPromptIdentifiers.removeAll()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func refreshReminders() async {
        await reconcile(events: AppState.shared.agenda, accountColorLabel: { $0.winnerAccountEmail })
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await client.authorizationStatus()
    }

    /// Adopt whatever macOS already decided, without ever showing the system
    /// prompt. Launch, syncs and timers use this; the prompt belongs to the
    /// moment the user asks for notifications in Settings → Notifications.
    func adoptExistingAuthorization() async {
        let status = await client.authorizationStatus()
        authorized = status == .authorized || status == .provisional
    }

    /// Ask for permission and return the status macOS reports after the request.
    ///
    /// This is the only call that may show the system dialog, so it belongs to
    /// explicit user actions alone: the Settings → Notifications toggle, its
    /// "Allow Notifications" button, the morning-agenda toggle and the test
    /// notification. Nothing driven by a launch, a sync or a timer may use it.
    @discardableResult
    func requestAuthorizationIfNeeded() async -> UNAuthorizationStatus {
        switch await client.authorizationStatus() {
        case .authorized, .provisional:
            authorized = true
        case .notDetermined:
            do {
                authorized = try await client.requestAuthorization()
            } catch {
                authorized = false
                Log.app.error("notification authorization request failed: \(error, privacy: .public)")
            }
        default:
            authorized = false
        }
        return await authorizationStatus()
    }

    @discardableResult
    func sendTestNotification() async throws -> String {
        let status = await requestAuthorizationIfNeeded()
        guard status == .authorized || status == .provisional else {
            throw NotificationError.notAuthorized
        }
        let content = UNMutableNotificationContent()
        content.title = NotificationCopy.testTitle
        content.body = NotificationCopy.testBody
        content.sound = AppPreferences.meetingReminderSound.notificationSound
        let identifier = "halle-notification-test-\(UUID().uuidString)"
        try await center.add(UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil))
        return identifier
    }

    func testNotificationWasDelivered(identifier: String) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            center.getDeliveredNotifications { notifications in
                continuation.resume(returning: notifications.contains {
                    $0.request.identifier == identifier
                })
            }
        }
    }

    private enum NotificationError: LocalizedError {
        case notAuthorized
        var errorDescription: String? { NotificationCopy.notAuthorized }
    }

    /// Reconcile scheduled reminders against the current agenda.
    func reconcile(events: [UnifiedEvent], accountColorLabel: @escaping (UnifiedEvent) -> String?) async {
        reconcileGeneration += 1
        queuedReconcile = (events, accountColorLabel)
        guard !reconciling else { return }
        reconciling = true
        defer { reconciling = false }
        // The loop — one `whileRescheduling` per queued pass, and `next` asked
        // again after each pass — is in `drainReconciles`, which needs no
        // UNUserNotificationCenter and is tested. The three arguments below are
        // not: `.shared`, taking and clearing `queuedReconcile` before the pass
        // so a reconcile requested during it queues a fresh one, and running
        // the real pass. Only the app exercises those.
        await Self.drainReconciles(signal: ReminderScheduleSignal.shared, next: {
            defer { queuedReconcile = nil }
            return queuedReconcile
        }, pass: { await reconcilePass(events: $0.0, accountColorLabel: $0.1) })
    }

    /// Run every queued reconcile request, each one inside
    /// `ReminderScheduleSignal.whileRescheduling` so the cards that show a
    /// reminder time are told once the pass has actually landed.
    static func drainReconciles<Request>(signal: ReminderScheduleSignal,
                                         next: () -> Request?,
                                         pass: (Request) async -> Void) async {
        while let request = next() {
            await signal.whileRescheduling { await pass(request) }
        }
    }

    private func reconcilePass(events: [UnifiedEvent], accountColorLabel: @escaping (UnifiedEvent) -> String?) async {
        let generation = reconcileGeneration
        let leadMinutes = AppPreferences.notificationLeadMinutes
        let sound = AppPreferences.meetingReminderSound
        let showDeclined = AppPreferences.showDeclinedEvents
        let quietStart = AppPreferences.quietHoursStart
        let quietEnd = AppPreferences.quietHoursEnd
        let isQuiet: (Date) -> Bool = { date in
            let hour = Calendar.current.component(.hour, from: date)
            return quietStart <= quietEnd ? (quietStart..<quietEnd).contains(hour) : hour >= quietStart || hour < quietEnd
        }
        let pending = await client.pendingRequests()
        guard generation == reconcileGeneration else { return }
        let owned = pending.filter { $0.content.categoryIdentifier == Self.categoryId }
        guard AppPreferences.notificationsEnabled else {
            center.removePendingNotificationRequests(withIdentifiers: owned.map(\.identifier))
            await markLedger(identifiers: owned.map(\.identifier), status: .cancelled)
            return
        }
        // Reconcile runs on every launch, sync and timer tick, so it may only
        // adopt the existing decision. While it is `.notDetermined` no reminder
        // is scheduled and macOS stays silent; Settings → Notifications is
        // where the user asks for the prompt.
        await adoptExistingAuthorization()
        guard authorized, generation == reconcileGeneration else { return }
        for notification in await center.deliveredNotifications() {
            let info = notification.request.content.userInfo
            if let key = info["dedupKey"] as? String, let epoch = info["startTs"] as? Double {
                await markDelivered(dedupKey: key, startTs: Date(timeIntervalSince1970: epoch))
            }
        }
        let now = Date()
        let desired = NotificationPlanner.desired(
            from: events, now: now,
            leadMinutes: leadMinutes,
            showDeclined: showDeclined,
            accountLabel: accountColorLabel).filter { !isQuiet($0.fireAt) }

        let desiredByID = Dictionary(uniqueKeysWithValues: desired.map { ($0.identifier, $0) })
        let ordinary = owned.filter { !$0.identifier.hasSuffix("|snooze") }
        let unchanged = ordinary.filter { request in
            guard let target = desiredByID[request.identifier] else { return true }
            let info = request.content.userInfo
            let storedFireAt = (info["fireAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            let nextTriggerDate = (request.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate()
            guard NotificationPlanner.pendingRequestHasNotExpired(scheduledFireAt: storedFireAt,
                nextTriggerDate: nextTriggerDate, now: now) else { return false }
            return !NotificationPlanner.needsReplacement(
                .init(title: request.content.title, body: request.content.body,
                      meetingURL: info["meetingURL"] as? String, htmlLink: info["htmlLink"] as? String,
                      leadMinutes: info["leadMinutes"] as? Int, sound: info["soundChoice"] as? String),
                desired: target, leadMinutes: leadMinutes,
                sound: sound.rawValue)
        }
        let pendingIds = Set(unchanged.map(\.identifier))
        let deliveredKeys = await deliveredLedgerKeys()
        guard generation == reconcileGeneration, AppPreferences.notificationsEnabled else { return }
        // Preserve snoozes while their occurrence remains eligible, cancel on changes.
        let eligible = NotificationPlanner.snoozableOccurrences(from: events, now: now, showDeclined: showDeclined)
        let snoozes = owned.filter { $0.identifier.hasSuffix("|snooze") }
        let obsoleteSnoozes = snoozes.filter { request in
            let fire = (request.content.userInfo["snoozeFireAt"] as? Double).map(Date.init(timeIntervalSince1970:))
                ?? (request.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate()
            return !eligible.contains(String(request.identifier.dropLast(7))) || fire.map(isQuiet) == true
        }
        let obsoleteIDs = Set(obsoleteSnoozes.map(\.identifier))
        center.removePendingNotificationRequests(withIdentifiers: Array(obsoleteIDs))
        for snooze in snoozes where !obsoleteIDs.contains(snooze.identifier) {
            guard (snooze.content.userInfo["soundChoice"] as? String) != sound.rawValue,
                  let content = snooze.content.mutableCopy() as? UNMutableNotificationContent else { continue }
            let fire = (content.userInfo["snoozeFireAt"] as? Double).map(Date.init(timeIntervalSince1970:))
                ?? (snooze.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate()
            guard let fire, fire > Date() else { continue }
            content.sound = sound.notificationSound
            content.userInfo["soundChoice"] = sound.rawValue
            content.userInfo["snoozeFireAt"] = fire.timeIntervalSince1970
            guard generation == reconcileGeneration else { return }
            try? await center.add(UNNotificationRequest(identifier: snooze.identifier, content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, fire.timeIntervalSinceNow), repeats: false)))
            guard generation == reconcileGeneration else { return }
        }

        let plan = NotificationPlanner.plan(desired: desired,
                                            pendingIdentifiers: pendingIds,
                                            deliveredKeys: deliveredKeys)

        if !plan.toCancelIdentifiers.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: plan.toCancelIdentifiers)
            await markLedger(identifiers: plan.toCancelIdentifiers, status: .cancelled)
        }

        for d in plan.toSchedule {
            let content = UNMutableNotificationContent()
            content.title = d.title
            content.body = d.body
            content.categoryIdentifier = Self.categoryId
            content.sound = sound.notificationSound
            content.userInfo = ["startTs": d.startTs.timeIntervalSince1970,
                                "fireAt": d.fireAt.timeIntervalSince1970,
                                "leadMinutes": leadMinutes,
                                "soundChoice": sound.rawValue,
                                "dedupKey": d.dedupKey,
                                "meetingURL": d.meetingURL ?? "",
                                "htmlLink": d.htmlLink ?? ""]
            let interval = max(1, d.fireAt.timeIntervalSinceNow)
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            let request = UNNotificationRequest(identifier: d.identifier, content: content, trigger: trigger)
            guard generation == reconcileGeneration, AppPreferences.notificationsEnabled else { return }
            do {
                try await center.add(request)
                if generation != reconcileGeneration || !AppPreferences.notificationsEnabled {
                    center.removePendingNotificationRequests(withIdentifiers: [d.identifier])
                    return
                }
            await upsertLedger(dedupKey: d.dedupKey, startTs: d.startTs, scheduledFor: d.fireAt,
                               catchUpClaimed: d.startTs <= Date())
                schedulingErrors.removeValue(forKey: d.identifier)
            } catch {
                schedulingErrors[d.identifier] = error.localizedDescription
                Log.app.error("Could not schedule meeting reminder: \(error, privacy: .private)")
            }
        }
    }

    /// True in the app, always: an application bundle is what
    /// `UNUserNotificationCenter.current()` resolves itself from, and it raises
    /// an uncaught `NSInternalInconsistencyException` — not an error — when
    /// there is none. A command-line process that hosts a view offscreen (the
    /// snapshot harness) is the only thing in this repository without one.
    static var hasApplicationBundle: Bool { Bundle.main.bundleIdentifier != nil }

    func reminderDiagnostics(events: [UnifiedEvent], now: Date = Date()) async -> NotificationPlanner.ReminderDiagnosticsSnapshot {
        guard Self.hasApplicationBundle else {
            return NotificationPlanner.ReminderDiagnosticsSnapshot(
                notificationsEnabled: false, authorization: NotificationCopy.authorizationName(.notDetermined),
                alertsEnabled: false, soundsEnabled: false, pendingCount: 0, nextFireAt: nil, occurrences: [])
        }
        let settings = await center.notificationSettings()
        let pending = await center.pendingNotificationRequests().filter { $0.content.categoryIdentifier == Self.categoryId }
        let pendingByID = Dictionary(uniqueKeysWithValues: pending.map { ($0.identifier, $0) })
        let ledgerStatuses = await notificationLedgerStatuses()
        let auth = settings.authorizationStatus
        let authName = NotificationCopy.authorizationName(auth)
        let alertEnabled = settings.alertSetting == .enabled
        let soundEnabled = settings.soundSetting == .enabled
        let quietStart = AppPreferences.quietHoursStart, quietEnd = AppPreferences.quietHoursEnd
        let isQuiet: (Date) -> Bool = { date in
            let hour = Calendar.current.component(.hour, from: date)
            return quietStart <= quietEnd ? (quietStart..<quietEnd).contains(hour) : hour >= quietStart || hour < quietEnd
        }
        let rows = events.map { event -> NotificationPlanner.ReminderDiagnostic in
            let id = NotificationPlanner.identifier(dedupKey: event.dedupKey, startTs: event.startTs)
            let occurrenceKey = NotificationPlanner.ledgerKey(dedupKey: event.dedupKey, startTs: event.startTs)
            let (state, detail): (NotificationPlanner.ReminderState, String)
            var pendingFireAt: Date?
            if event.isAllDay { (state, detail) = (.allDay, NotificationCopy.Diagnostic.allDay) }
            else if event.status == "cancelled" { (state, detail) = (.cancelled, NotificationCopy.Diagnostic.cancelled) }
            else if !AppPreferences.showDeclinedEvents && event.effectiveResponse == "declined" { (state, detail) = (.declined, NotificationCopy.Diagnostic.declined) }
            else if !AppPreferences.notificationsEnabled { (state, detail) = (.disabled, NotificationCopy.Diagnostic.disabled) }
            // Not having asked yet is now an ordinary state, since no launch or
            // sync asks on the user's behalf, so say where to ask rather than
            // only reporting the status.
            else if auth == .notDetermined { (state, detail) = (.permissionUnavailable, NotificationCopy.Diagnostic.notAskedYet) }
            else if auth != .authorized && auth != .provisional { (state, detail) = (.permissionUnavailable, NotificationCopy.Diagnostic.permissionUnavailable(authName)) }
            else if !alertEnabled { (state, detail) = (.permissionUnavailable, NotificationCopy.Diagnostic.alertsDisabled) }
            else if event.endTs <= now { (state, detail) = (.alreadyStarted, NotificationCopy.Diagnostic.meetingEnded) }
            else if event.startTs <= now && now.timeIntervalSince(event.startTs) > 10 * 60 { (state, detail) = (.alreadyStarted, NotificationCopy.Diagnostic.catchUpWindowPassed) }
            else if let request = pendingByID[id] {
                let storedFireAt = (request.content.userInfo["fireAt"] as? Double).map(Date.init(timeIntervalSince1970:))
                let nextFireAt = (request.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate()
                if NotificationPlanner.pendingRequestHasNotExpired(scheduledFireAt: storedFireAt,
                    nextTriggerDate: nextFireAt, now: now) {
                    let fire = storedFireAt ?? nextFireAt!
                    pendingFireAt = fire
                    (state, detail) = (event.startTs <= now ? .lateCatchUp : .scheduled,
                                       NotificationCopy.Diagnostic.scheduled(at: fire.formatted(date: .omitted, time: .shortened)))
                } else {
                    (state, detail) = (.notScheduled, NotificationCopy.Diagnostic.expired)
                }
            } else if NotificationPlanner.diagnosticState(for: ledgerStatuses[occurrenceKey]) == .delivered { (state, detail) = (.delivered, NotificationCopy.Diagnostic.delivered) }
            else if NotificationPlanner.diagnosticState(for: ledgerStatuses[occurrenceKey]) == .catchUpClaimed { (state, detail) = (.catchUpClaimed, NotificationCopy.Diagnostic.catchUpClaimed) }
            else {
                let fire = max(event.startTs.addingTimeInterval(-TimeInterval(AppPreferences.notificationLeadMinutes * 60)), now.addingTimeInterval(1))
                if isQuiet(fire) { (state, detail) = (.quietHours, NotificationCopy.Diagnostic.quietHours) }
                else if event.startTs.timeIntervalSince(now) >= 48 * 3600 { (state, detail) = (.outsideHorizon, NotificationCopy.Diagnostic.outsideHorizon) }
                else {
                    (state, detail) = (.notScheduled,
                        schedulingErrors[id].map { NotificationCopy.Diagnostic.rejected($0) }
                            ?? NotificationCopy.Diagnostic.notRegistered)
                }
            }
            return .init(id: id, title: event.title, startTs: event.startTs, state: state,
                         detail: detail, fireAt: pendingFireAt)
        }.sorted { $0.startTs < $1.startTs }
        let next = pending.compactMap { ($0.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate() }.min()
        return .init(notificationsEnabled: AppPreferences.notificationsEnabled,
                     authorization: authName, alertsEnabled: alertEnabled, soundsEnabled: soundEnabled,
                     pendingCount: pending.count, nextFireAt: next, occurrences: rows)
    }

    private func startMorningActivityMonitoring() {
        guard AppPreferences.morningAgendaEnabled, morningActivityTimer == nil else { return }
        morningActivityTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkMorningMouseActivity() }
        }
        checkMorningMouseActivity()
        if morningWakeObserver == nil {
            morningWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self?.checkMorningMouseActivity()
                }
            }
        }
    }

    private func checkMorningMouseActivity(now: Date = Date()) {
        guard AppPreferences.morningAgendaEnabled else { return }
        if let pendingMorningActivityAt,
           NotificationPlanner.shouldSendMorningAgenda(enabled: true,
               lastSentDay: AppPreferences.morningAgendaLastBriefDay,
               activityAt: pendingMorningActivityAt, now: now),
           !AppState.shared.isSyncing {
            self.pendingMorningActivityAt = nil
            Task { await postMorningAgenda(for: pendingMorningActivityAt) }
            return
        }
        let state = CGEventSourceStateID.combinedSessionState
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let idle = types.map { CGEventSource.secondsSinceLastEventType(state, eventType: $0) }.min() ?? .infinity
        guard idle.isFinite, idle >= 0, idle <= 15 else { return }
        let activityAt = now.addingTimeInterval(-idle)
        if let lastMouseActivityAt, activityAt.timeIntervalSince(lastMouseActivityAt) < 1 { return }
        lastMouseActivityAt = activityAt
        guard NotificationPlanner.shouldSendMorningAgenda(enabled: true,
            lastSentDay: AppPreferences.morningAgendaLastBriefDay,
            activityAt: activityAt, now: now) else { return }
        pendingMorningActivityAt = activityAt
        guard !AppState.shared.isSyncing else { return }
        let key = NotificationPlanner.localDayKey(activityAt)
        guard AppPreferences.morningAgendaLastBriefDay != key else { pendingMorningActivityAt = nil; return }
        pendingMorningActivityAt = nil
        Task { await postMorningAgenda(for: activityAt) }
    }

    private func postMorningAgenda(for activityAt: Date) async {
        let calendar = Calendar.current
        let key = NotificationPlanner.localDayKey(activityAt, calendar: calendar)
        guard NotificationPlanner.shouldSendMorningAgenda(enabled: AppPreferences.morningAgendaEnabled,
            lastSentDay: AppPreferences.morningAgendaLastBriefDay, activityAt: activityAt, now: Date(), calendar: calendar),
              !morningAgendaDaysInFlight.contains(key) else { return }
        morningAgendaDaysInFlight.insert(key)
        defer { morningAgendaDaysInFlight.remove(key) }
        let status = await center.notificationSettings()
        guard AppPreferences.morningAgendaEnabled,
              NotificationPlanner.shouldSendMorningAgenda(enabled: AppPreferences.morningAgendaEnabled,
                lastSentDay: AppPreferences.morningAgendaLastBriefDay, activityAt: activityAt, now: Date(), calendar: calendar) else { return }
        guard status.authorizationStatus == .authorized || status.authorizationStatus == .provisional,
              status.alertSetting == .enabled else { return }
        guard AppPreferences.morningAgendaLastBriefDay != key else { return }
        let identifier = "halle-morning-agenda|\(key)"
        let pendingIDs = await center.pendingNotificationRequests().map(\.identifier)
        let deliveredIDs = await center.deliveredNotifications().map { $0.request.identifier }
        if pendingIDs.contains(identifier) || deliveredIDs.contains(identifier) {
            AppPreferences.morningAgendaLastBriefDay = key
            return
        }
        let cached = try? await AppDatabase.shared.dbQueue.read { db in
            (try UnifiedEvent.fetchAll(db), try CalendarSource.filter(CalendarSource.Columns.isSelected == true).fetchCount(db) > 0)
        }
        guard let (events, hasSelectedCalendar) = cached, hasSelectedCalendar else { return }
        let dayEvents = NotificationPlanner.morningAgendaEvents(events, on: activityAt,
            showDeclined: AppPreferences.showDeclinedEvents, calendar: calendar)
        let summary = dayEvents.prefix(3).map { event in
            event.isAllDay ? NotificationCopy.morningAgendaAllDay(title: event.title)
                : "\(event.startTs.formatted(date: .omitted, time: .shortened)) \(event.title)"
        }.joined(separator: " · ")
        let remaining = dayEvents.count - min(3, dayEvents.count)
        let content = UNMutableNotificationContent()
        content.title = NotificationCopy.morningAgendaTitle(meetingCount: dayEvents.count)
        content.body = dayEvents.isEmpty ? NotificationCopy.morningAgendaEmptyBody
            : NotificationCopy.morningAgendaBody(summary: summary, remaining: remaining)
        content.categoryIdentifier = Self.morningAgendaCategoryId
        content.sound = AppPreferences.meetingReminderSound.notificationSound
        content.userInfo = ["agendaDate": calendar.startOfDay(for: activityAt).timeIntervalSince1970]
        guard AppPreferences.morningAgendaEnabled,
              NotificationPlanner.shouldSendMorningAgenda(enabled: AppPreferences.morningAgendaEnabled,
                lastSentDay: AppPreferences.morningAgendaLastBriefDay, activityAt: activityAt, now: Date(), calendar: calendar),
              AppPreferences.morningAgendaLastBriefDay != key else { return }
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
            AppPreferences.morningAgendaLastBriefDay = key
        } catch {
            Log.app.error("Could not schedule morning agenda notification: \(error, privacy: .private)")
        }
    }

    func morningAgendaPreferenceChanged() {
        if AppPreferences.morningAgendaEnabled {
            startMorningActivityMonitoring()
        } else {
            morningActivityTimer?.invalidate()
            morningActivityTimer = nil
            pendingMorningActivityAt = nil
        }
    }

    // MARK: - Ledger

    // Ledger access is async so SQLite I/O runs on GRDB's queue, not the main
    // actor (reconcile runs after every sync).
    private func deliveredLedgerKeys() async -> Set<String> {
        Set((await notificationLedgerStatuses()).compactMap { key, status in
            NotificationPlanner.ledgerStatusSuppressesReminder(status) ? key : nil
        })
    }

    private func notificationLedgerStatuses() async -> [String: NotificationStatus] {
        (try? await AppDatabase.shared.dbQueue.read { db -> [String: NotificationStatus] in
            let rows = try NotificationRecord.fetchAll(db)
            return Dictionary(rows.compactMap { row in
                guard let status = NotificationStatus(rawValue: row.status) else { return nil }
                return (NotificationPlanner.ledgerKey(dedupKey: row.dedupKey, startTs: row.startTs), status)
            }, uniquingKeysWith: { _, latest in latest })
        }) ?? [:]
    }

    private func upsertLedger(dedupKey: String, startTs: Date, scheduledFor: Date, catchUpClaimed: Bool = false) async {
        try? await AppDatabase.shared.dbQueue.write { db in
            var rec = try NotificationRecord.fetchOne(db, key: ["dedupKey": dedupKey, "startTs": startTs])
                ?? NotificationRecord(dedupKey: dedupKey, startTs: startTs, scheduledFor: scheduledFor,
                                      status: NotificationStatus.pending.rawValue, deliveredAt: nil, snoozedUntil: nil)
            rec.scheduledFor = scheduledFor
            if rec.status != NotificationStatus.delivered.rawValue {
                rec.status = catchUpClaimed ? NotificationStatus.catchUpClaimed.rawValue : NotificationStatus.pending.rawValue
            }
            try rec.save(db)
        }
    }

    private func markLedger(identifiers: [String], status: NotificationStatus) async {
        // Identifiers encode dedupKey + start epoch; parse back to update rows.
        let parsed: [(dedupKey: String, startTs: Date)] = identifiers.compactMap { id in
            guard let occurrence = NotificationPlanner.occurrence(from: id) else { return nil }
            return (occurrence.key, occurrence.start)
        }
        guard !parsed.isEmpty else { return }
        try? await AppDatabase.shared.dbQueue.write { db in
            for entry in parsed {
                if var rec = try NotificationRecord.fetchOne(db, key: ["dedupKey": entry.dedupKey, "startTs": entry.startTs]) {
                    rec.status = status.rawValue
                    try rec.save(db)
                }
            }
        }
    }

    func markDelivered(dedupKey: String, startTs: Date) async {
        try? await AppDatabase.shared.dbQueue.write { db in
            var rec = try NotificationRecord.fetchOne(db, key: ["dedupKey": dedupKey, "startTs": startTs])
                ?? NotificationRecord(dedupKey: dedupKey, startTs: startTs, scheduledFor: Date(),
                                      status: NotificationStatus.delivered.rawValue, deliveredAt: Date(), snoozedUntil: nil)
            rec.status = NotificationStatus.delivered.rawValue
            rec.deliveredAt = Date()
            try rec.save(db)
        }
    }
}
