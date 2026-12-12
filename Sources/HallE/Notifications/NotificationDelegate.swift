import Foundation
import UserNotifications
import AppKit

/// Handles notification presentation and action taps (Join / Open agenda /
/// Prepare note / Snooze).
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    /// Keep foreground notifications in Notification Center and show banners.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async
    -> UNNotificationPresentationOptions {
        await markDelivered(notification)
        return [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let dedupKey = info["dedupKey"] as? String ?? ""
        let meetingURL = (info["meetingURL"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        let htmlLink = (info["htmlLink"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        await markDelivered(response.notification)

        if info["kind"] as? String == TranscriptionRetryNotification.marker {
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
                  let session = info["session"] as? String, let owner = info["owner"] as? String,
                  let stamp = info["accountStamp"] as? String, let attempt = info["attempt"] as? String else { return }
            await MainActor.run {
                TranscriptionRetryNotification.retry(session: session, owner: owner, accountStamp: stamp, attempt: attempt)
            }
            return
        }

        if response.actionIdentifier.hasPrefix("RECORDING_") {
            await MainActor.run {
                let recorder = RecordingService.shared
                guard let session = info["recordingSessionID"] as? String,
                      let prompt = info["recordingPromptID"] as? String,
                      recorder.isRecording,
                      recorder.currentSession?.id.uuidString == session,
                      recorder.activePromptID?.uuidString == prompt else { return }
                switch response.actionIdentifier {
                case NotificationCopy.Action.recordingStop:
                    recorder.stop(reason: (info["recordingPrompt"] as? String) == "scheduledEnd" ? .scheduledEnd : .silencePrompt)
                case NotificationCopy.Action.recordingKeep: recorder.keepRecordingAfterSilence()
                case NotificationCopy.Action.recordingExtend: recorder.extendScheduledEnd()
                default: break
                }
            }
            return
        }
        if info["recordingPrompt"] != nil {
            await MainActor.run { NotificationCenter.default.post(name: .halleShowPopover, object: nil) }
            return
        }
        if response.notification.request.content.categoryIdentifier == NotificationScheduler.morningAgendaCategoryId {
            await MainActor.run {
                NotificationCenter.default.post(name: .halleOpenToday, object: nil,
                                                userInfo: ["agendaDate": info["agendaDate"] as? Double ?? Date().timeIntervalSince1970])
            }
            return
        }
        switch response.actionIdentifier {
        case NotificationCopy.Action.join:
            await MainActor.run {
                if let event = Self.event(forDedupKey: dedupKey), MeetingLauncher.join(event) { return }
                if let url = meetingURL ?? htmlLink { NSWorkspace.shared.open(url) }
            }
        case NotificationCopy.Action.openAgenda, UNNotificationDefaultActionIdentifier:
            await MainActor.run { NotificationCenter.default.post(name: .halleOpenMeeting, object: nil, userInfo: ["dedupKey": dedupKey]) }
        case NotificationCopy.Action.prepareNote:
            await MainActor.run {
                // The categories are registered at launch and re-registered on a
                // language change, so this action can outlive the notes folder;
                // the hook explains that itself.
                if let event = Self.event(forDedupKey: dedupKey) { Features.current.prepareNote(for: event) }
            }
        case NotificationCopy.Action.snooze:
            await scheduleSnooze(from: response.notification)
        default:
            break
        }
    }

    private func scheduleSnooze(from notification: UNNotification) async {
        guard AppPreferences.notificationsEnabled else { return }
        let info = notification.request.content.userInfo
        guard let key = info["dedupKey"] as? String, let epoch = info["startTs"] as? Double else { return }
        let start = Date(timeIntervalSince1970: epoch)
        let event = await MainActor.run { Self.event(forDedupKey: key, startTs: start) }
        guard let fire = NotificationPlanner.snoozeFireAt(now: Date(), event: event,
            showDeclined: AppPreferences.showDeclinedEvents, quiet: { AppPreferences.isQuietHour($0) }) else { return }
        let content = notification.request.content.mutableCopy() as! UNMutableNotificationContent
        content.body = NotificationCopy.snoozedBody(content.body)
        content.sound = AppPreferences.meetingReminderSound.notificationSound
        content.userInfo["soundChoice"] = AppPreferences.meetingReminderSound.rawValue
        content.userInfo["snoozeFireAt"] = fire.timeIntervalSince1970
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, fire.timeIntervalSinceNow), repeats: false)
        let request = UNNotificationRequest(identifier: notification.request.identifier.replacingOccurrences(of: "|snooze", with: "") + "|snooze",
                                            content: content, trigger: trigger)
        try? await UNUserNotificationCenter.current().add(request)
    }

    private func markDelivered(_ notification: UNNotification) async {
        let info = notification.request.content.userInfo
        guard let key = info["dedupKey"] as? String,
              let epoch = info["startTs"] as? Double else { return }
        await NotificationScheduler.shared.markDelivered(dedupKey: key, startTs: Date(timeIntervalSince1970: epoch))
    }

    @MainActor
    private static func event(forDedupKey key: String) -> UnifiedEvent? {
        AppState.shared.agenda.first { $0.dedupKey == key }
    }

    @MainActor
    private static func event(forDedupKey key: String, startTs: Date) -> UnifiedEvent? {
        AppState.shared.agenda.first { $0.dedupKey == key && $0.startTs == startTs }
    }
}

extension Notification.Name {
    static let halleShowPopover = Notification.Name("cl.gabriel.hall-e.showPopover")
    static let halleOpenToday = Notification.Name("cl.gabriel.hall-e.openToday")
}
