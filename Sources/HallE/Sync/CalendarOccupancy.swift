import Foundation
import CryptoKit
import UserNotifications

/// Ephemeral scheduling inputs. Never retain a meeting title or attendee list.
struct CalendarOccupancy {
    let key: String
    let uid: String?
    let start: Date
    let end: Date
    let pending: Bool

    init?(_ event: CalendarEvent, free: Bool) {
        guard !free, event.status != "cancelled", event.myResponseStatus != "declined",
              event.startTs < event.endTs else { return nil }
        key = event.id
        uid = event.iCalUID.flatMap { $0.isEmpty ? nil : $0 }
        start = event.startTs
        end = event.endTs
        pending = event.myResponseStatus == "needsAction"
    }

    static func conflicts(_ slots: [Self], now: Date) -> [Self] {
        let commitments = slots.filter { !$0.pending && $0.end > now }
        return slots.filter { invite in
            invite.pending && invite.end > now && commitments.contains { other in
                other.key != invite.key && (invite.uid == nil || invite.uid != other.uid) &&
                other.start < invite.end && other.end > invite.start
            }
        }.sorted { $0.start < $1.start }
    }

    @MainActor
    static func notify(_ slots: [Self], owner: String, now: Date = Date()) async {
        guard AppPreferences.notificationsEnabled, AccountAgendaModel.shared.partition == owner else { return }
        let hour = Calendar.current.component(.hour, from: now)
        let lo = AppPreferences.quietHoursStart, hi = AppPreferences.quietHoursEnd
        if lo <= hi ? (lo..<hi).contains(hour) : hour >= lo || hour < hi { return }
        func hash(_ value: String) -> String {
            Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
        }
        let storage = "calendarConflictAlerts." + hash(owner)
        let defaults = UserDefaults.standard
        var sent = (defaults.dictionary(forKey: storage) as? [String: Double] ?? [:])
            .filter { $0.value > now.timeIntervalSince1970 }
        let unsent = conflicts(slots, now: now).filter { slot in
            let id = hash("\(owner)|\(slot.key)|\(slot.start.timeIntervalSince1970)|\(slot.end.timeIntervalSince1970)")
            return sent.updateValue(slot.end.timeIntervalSince1970, forKey: id) == nil
        }
        guard let first = unsent.first else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized,
              AccountAgendaModel.shared.partition == owner else { return }
        let content = UNMutableNotificationContent()
        content.title = PublicUICopy.text("Time already booked", "Horario ocupado")
        let date = first.start.formatted(date: .abbreviated, time: .shortened)
        content.body = unsent.count == 1
            ? PublicUICopy.text("The invitation for \(date) overlaps another event. Check your calendar before accepting.",
                                "La invitación del \(date) se cruza con otra reunión. Revisa tu agenda antes de aceptar.")
            : PublicUICopy.text("\(unsent.count) invitations overlap existing events. Check your calendar before accepting.",
                                "Hay \(unsent.count) invitaciones que se cruzan con tu agenda. Revísalas antes de aceptar.")
        do {
            try await center.add(.init(identifier: storage, content: content, trigger: nil))
            defaults.set(sent, forKey: storage)
        } catch { /* Retry on the next successful sync. */ }
    }
}
