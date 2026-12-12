import Foundation
import UserNotifications

/// The slice of `UNUserNotificationCenter` that `NotificationScheduler` touches
/// before it decides whether it may schedule anything.
///
/// It exists as a seam for one rule: a launch, a sync or a timer may *read* the
/// notification decision, but only an explicit user action may ask macOS for
/// it. Tests inject a client that counts the two apart, so the rule is checked
/// rather than re-read.
@MainActor
protocol NotificationSystemClient: AnyObject {
    /// The decision macOS already holds. Never shows the permission dialog.
    func authorizationStatus() async -> UNAuthorizationStatus

    /// Shows the macOS "Allow Notifications" dialog when the status is
    /// `.notDetermined`. Only explicit user actions may reach this.
    func requestAuthorization() async throws -> Bool

    /// The reminders Imba-Context has already handed to macOS.
    func pendingRequests() async -> [UNNotificationRequest]
}

/// The real client. `UNUserNotificationCenter.current()` is resolved per call so
/// that merely constructing a scheduler never touches the notification system.
@MainActor
final class SystemNotificationClient: NotificationSystemClient {
    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func requestAuthorization() async throws -> Bool {
        try await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge])
    }

    func pendingRequests() async -> [UNNotificationRequest] {
        await UNUserNotificationCenter.current().pendingNotificationRequests()
    }
}
