import Foundation
import Testing
import UserNotifications
@testable import HallE

/// Counts the two notification-authorization moves apart: reading the decision
/// macOS already holds, and asking for one, which is what shows the system
/// "Allow Notifications" dialog.
@MainActor
final class RecordingNotificationClient: NotificationSystemClient {
    var status: UNAuthorizationStatus
    var grantsOnRequest: Bool
    private(set) var statusReads = 0
    private(set) var authorizationRequests = 0

    init(status: UNAuthorizationStatus, grantsOnRequest: Bool = true) {
        self.status = status
        self.grantsOnRequest = grantsOnRequest
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        statusReads += 1
        return status
    }

    func requestAuthorization() async throws -> Bool {
        authorizationRequests += 1
        // macOS only ever shows the dialog while the decision is undecided.
        if status == .notDetermined { status = grantsOnRequest ? .authorized : .denied }
        return grantsOnRequest
    }

    func pendingRequests() async -> [UNNotificationRequest] { [] }
}

@MainActor
@Suite struct NotificationAuthorizationTests {
    /// The launch path. `RefreshScheduler` kicks a sync about a second and a
    /// half after every launch, which reconciles reminders; that must not be
    /// what makes macOS ask a user who has never chosen.
    @Test func reconcileNeverAsksMacOSWhileTheDecisionIsUndetermined() async {
        // The fake refuses the request it must never receive, so a regression
        // stops at the authorization gate and fails on the count below instead
        // of running on into the real notification centre.
        let client = RecordingNotificationClient(status: .notDetermined, grantsOnRequest: false)
        let scheduler = NotificationScheduler(client: client)
        let enabled = AppPreferences.notificationsEnabled
        AppPreferences.notificationsEnabled = true
        defer { AppPreferences.notificationsEnabled = enabled }

        await scheduler.reconcile(events: [], accountColorLabel: { _ in nil })

        #expect(client.authorizationRequests == 0)
        // Non-vacuous: reconcile reached the authorization gate rather than
        // returning early for some unrelated reason.
        #expect(client.statusReads >= 1)
        // Untouched: macOS was never given the chance to settle the question.
        #expect(client.status == .notDetermined)
    }

    /// Denied is just as undisturbed, and nothing is scheduled either.
    @Test func reconcileNeverAsksMacOSAfterADenial() async {
        let client = RecordingNotificationClient(status: .denied)
        let scheduler = NotificationScheduler(client: client)
        let enabled = AppPreferences.notificationsEnabled
        AppPreferences.notificationsEnabled = true
        defer { AppPreferences.notificationsEnabled = enabled }

        await scheduler.reconcile(events: [], accountColorLabel: { _ in nil })

        #expect(client.authorizationRequests == 0)
        #expect(client.statusReads >= 1)
    }

    /// Positive control for the test above: the call the Settings pane makes is
    /// still the one that asks, so the fake would have recorded a prompt.
    @Test func theSettingsCallStillAsksMacOSWhenUndetermined() async {
        let client = RecordingNotificationClient(status: .notDetermined)
        let scheduler = NotificationScheduler(client: client)

        let status = await scheduler.requestAuthorizationIfNeeded()

        #expect(client.authorizationRequests == 1)
        #expect(status == .authorized)
    }

    @Test func adoptingNeverAsksAndNeverSchedulesWhileUndetermined() async {
        let client = RecordingNotificationClient(status: .notDetermined)
        let scheduler = NotificationScheduler(client: client)

        await scheduler.adoptExistingAuthorization()
        let status = await scheduler.authorizationStatus()

        #expect(client.authorizationRequests == 0)
        #expect(status == .notDetermined)
    }

    @Test func adoptingTakesAnExistingGrant() async {
        for granted in [UNAuthorizationStatus.authorized, .provisional] {
            let client = RecordingNotificationClient(status: granted)
            let scheduler = NotificationScheduler(client: client)
            await scheduler.adoptExistingAuthorization()
            let status = await scheduler.authorizationStatus()
            #expect(client.authorizationRequests == 0)
            #expect(status == granted)
        }
    }

    /// An already-settled decision needs no dialog, so even the Settings call
    /// leaves macOS alone.
    @Test func anAlreadySettledDecisionIsNeverReopened() async {
        for settled in [UNAuthorizationStatus.authorized, .provisional, .denied] {
            let client = RecordingNotificationClient(status: settled)
            let scheduler = NotificationScheduler(client: client)
            _ = await scheduler.requestAuthorizationIfNeeded()
            #expect(client.authorizationRequests == 0)
        }
    }
}
