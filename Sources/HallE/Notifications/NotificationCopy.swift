import Foundation
import UserNotifications

/// Every user-visible string macOS shows for a Imba-Context notification, rendered in
/// the language chosen in Settings (not only the system language).
///
/// Identifiers stay here too, as constants: category identifiers, action
/// identifiers and `userInfo` keys are part of the stored payload and the
/// delegate's routing, so they are never translated. Action titles are baked
/// into the registered categories, so `NotificationScheduler` re-registers them
/// when the language changes.
enum NotificationCopy {
    // MARK: - Identifiers (never translated)

    enum Category {
        static let meeting = "HALLE_MEETING"
        static let morningAgenda = "HALLE_MORNING_AGENDA"
        static let recordingSilence = "HALLE_RECORDING_SILENCE"
        static let recordingEnd = "HALLE_RECORDING_END"
    }

    enum Action {
        static let join = "JOIN"
        static let openAgenda = "OPEN_AGENDA"
        static let prepareNote = "PREPARE_NOTE"
        static let snooze = "SNOOZE_5M"
        static let openToday = "OPEN_TODAY"
        static let recordingStop = "RECORDING_STOP"
        static let recordingKeep = "RECORDING_KEEP"
        static let recordingExtend = "RECORDING_EXTEND"
    }

    // MARK: - Action titles

    static var join: String { PublicUICopy.text("Join", "Unirse") }
    static var openAgenda: String { PublicUICopy.text("Open meeting / Project", "Abrir reunión / Proyecto") }
    static var prepareNote: String { PublicUICopy.text("Prepare note", "Preparar nota") }
    static var snooze: String { PublicUICopy.text("Snooze 5 min", "Posponer 5 min") }
    static var openToday: String { PublicUICopy.text("Open Today", "Abrir Hoy") }
    static var stopRecording: String { PublicUICopy.text("Stop recording", "Detener grabación") }
    static var keepRecording: String { PublicUICopy.text("Keep recording", "Seguir grabando") }
    static var extendFiveMinutes: String { PublicUICopy.text("Extend 5 minutes", "Extender 5 minutos") }

    /// The four categories, with their titles rendered in the current language.
    static func categories() -> [UNNotificationCategory] {
        let meeting = UNNotificationCategory(
            identifier: Category.meeting,
            actions: [
                UNNotificationAction(identifier: Action.join, title: join, options: [.foreground]),
                UNNotificationAction(identifier: Action.openAgenda, title: openAgenda, options: [.foreground]),
                UNNotificationAction(identifier: Action.prepareNote, title: prepareNote, options: [.foreground]),
                UNNotificationAction(identifier: Action.snooze, title: snooze, options: []),
            ],
            intentIdentifiers: [], options: [])
        let morning = UNNotificationCategory(
            identifier: Category.morningAgenda,
            actions: [UNNotificationAction(identifier: Action.openToday, title: openToday, options: [.foreground])],
            intentIdentifiers: [], options: [])
        let stop = UNNotificationAction(identifier: Action.recordingStop, title: stopRecording,
                                        options: [.foreground, .destructive])
        let silence = UNNotificationCategory(
            identifier: Category.recordingSilence,
            actions: [stop, UNNotificationAction(identifier: Action.recordingKeep, title: keepRecording, options: [])],
            intentIdentifiers: [], options: [])
        let end = UNNotificationCategory(
            identifier: Category.recordingEnd,
            actions: [stop, UNNotificationAction(identifier: Action.recordingExtend, title: extendFiveMinutes, options: [])],
            intentIdentifiers: [], options: [])
        return [meeting, morning, silence, end]
    }

    // MARK: - Recording prompts

    static var stillRecordingTitle: String {
        PublicUICopy.text("Imba-Context is still recording", "Imba-Context sigue grabando")
    }

    static var scheduledEndTitle: String {
        PublicUICopy.text("Scheduled meeting ended", "La reunión agendada terminó")
    }

    static func silenceBody(silenceSeconds: Int, autoStop: Bool, confirmationSeconds: Int) -> String {
        let lead = PublicUICopy.text(
            "No voice detected for \(silenceSeconds) seconds. ",
            "No se detecta voz hace \(silenceSeconds) segundos. ")
        let tail = autoStop
            ? PublicUICopy.text(
                "Are you still in the meeting? Recording will stop in \(confirmationSeconds) seconds unless you keep recording or speech resumes.",
                "¿Sigues en reunión? La grabación se detendrá en \(confirmationSeconds) segundos, salvo que sigas grabando o vuelva a escucharse voz.")
            : PublicUICopy.text("Are you still in the meeting? Stop or keep recording.", "¿Sigues en la reunión? Detén o sigue grabando.")
        return lead + tail
    }

    static var scheduledEndBody: String {
        PublicUICopy.text("Stop now or extend the recording by five minutes.",
                          "Detén ahora o extiende la grabación cinco minutos.")
    }

    // MARK: - Test notification

    static var testTitle: String {
        PublicUICopy.text("Imba-Context notifications are working", "Las notificaciones de Imba-Context funcionan")
    }

    static var testBody: String {
        PublicUICopy.text("Meeting reminders and recording prompts can appear on this Mac.",
                          "Los recordatorios de reuniones y los avisos de grabación pueden aparecer en este Mac.")
    }

    static var notAuthorized: String {
        PublicUICopy.text("Notifications are not allowed in System Settings.",
                          "Las notificaciones no están permitidas en Ajustes del Sistema.")
    }

    // MARK: - Morning agenda

    static func morningAgendaTitle(meetingCount: Int) -> String {
        guard meetingCount > 0 else {
            return PublicUICopy.text("No meetings today", "Hoy no hay reuniones")
        }
        return PublicUICopy.text(
            "Today’s agenda · \(meetingCount) meeting\(meetingCount == 1 ? "" : "s")",
            "Agenda de hoy · \(meetingCount) \(meetingCount == 1 ? "reunión" : "reuniones")")
    }

    static var morningAgendaEmptyBody: String {
        PublicUICopy.text("You have no calendar meetings today. Open Today to review your agenda.",
                          "Hoy no tienes reuniones en el calendario. Abre Hoy para revisar tu agenda.")
    }

    static func morningAgendaAllDay(title: String) -> String {
        PublicUICopy.text("All day: \(title)", "Todo el día: \(title)")
    }

    static func morningAgendaBody(summary: String, remaining: Int) -> String {
        guard remaining > 0 else {
            return summary + PublicUICopy.text(" · Open Today for the full agenda",
                                               " · Abre Hoy para ver la agenda completa")
        }
        return summary + PublicUICopy.text(" · +\(remaining) more in Today", " · +\(remaining) más en Hoy")
    }

    // MARK: - Snooze

    static func snoozedBody(_ body: String) -> String {
        PublicUICopy.text("Snoozed · \(body)", "Pospuesta · \(body)")
    }

    // MARK: - Reminder diagnostics

    static func authorizationName(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized: PublicUICopy.text("Allowed", "Permitidas")
        case .provisional: PublicUICopy.text("Provisional", "Provisional")
        case .denied: PublicUICopy.text("Denied", "Denegadas")
        case .notDetermined: PublicUICopy.text("Not requested", "Sin solicitar")
        case .ephemeral: PublicUICopy.text("Temporary", "Temporales")
        @unknown default: PublicUICopy.text("Restricted", "Restringidas")
        }
    }

    enum Diagnostic {
        static var allDay: String {
            PublicUICopy.text("All-day events do not get meeting alerts.",
                              "Los eventos de todo el día no reciben avisos de reunión.")
        }
        static var cancelled: String {
            PublicUICopy.text("This event is cancelled.", "Este evento está cancelado.")
        }
        static var declined: String {
            PublicUICopy.text("Declined events are hidden from reminders.",
                              "Los eventos rechazados no aparecen en los recordatorios.")
        }
        static var disabled: String {
            PublicUICopy.text("Meeting notifications are turned off in Imba-Context.",
                              "Las notificaciones de reuniones están desactivadas en Imba-Context.")
        }
        static func permissionUnavailable(_ authorizationName: String) -> String {
            PublicUICopy.text("macOS notification access is \(authorizationName.lowercased()).",
                              "Las notificaciones de macOS están \(authorizationName.lowercased()).")
        }
        static var notAskedYet: String {
            PublicUICopy.text("Imba-Context has not asked macOS for notification access. Choose Allow Notifications in Settings → General → Reminders.",
                              "Imba-Context aún no ha pedido acceso a las notificaciones de macOS. Elige Permitir notificaciones en Ajustes → General → Recordatorios.")
        }
        static var alertsDisabled: String {
            PublicUICopy.text("macOS banners and alerts are disabled for Imba-Context. Enable them in System Settings.",
                              "Los avisos y alertas de macOS están desactivados para Imba-Context. Actívalos en Ajustes del Sistema.")
        }
        static var meetingEnded: String {
            PublicUICopy.text("The meeting has ended.", "La reunión ya terminó.")
        }
        static var catchUpWindowPassed: String {
            PublicUICopy.text("The meeting started more than 10 minutes ago, so no reminder will arrive.",
                              "La reunión empezó hace más de 10 minutos, así que no llegará ningún recordatorio.")
        }
        // No article before the time: "a la 1:00" and "a las 2:00" differ, and
        // the formatter hands us the digits only.
        static func scheduled(at time: String) -> String {
            PublicUICopy.text("Scheduled for \(time).", "Programada: \(time).")
        }
        static var expired: String {
            PublicUICopy.text("The reminder expired. Refresh the agenda to set it again.",
                              "El recordatorio expiró. Actualiza la agenda para programarlo de nuevo.")
        }
        static var delivered: String {
            PublicUICopy.text("macOS delivered this reminder.",
                              "macOS entregó este recordatorio.")
        }
        static var catchUpClaimed: String {
            PublicUICopy.text("macOS accepted this reminder but has not confirmed it arrived.",
                              "macOS aceptó este recordatorio, pero no ha confirmado que llegara.")
        }
        static var quietHours: String {
            PublicUICopy.text("The reminder time falls within quiet hours.",
                              "La hora del recordatorio cae dentro de las horas en silencio.")
        }
        static var outsideHorizon: String {
            PublicUICopy.text("Reminders are scheduled within 48 hours.",
                              "Los recordatorios se programan dentro de las 48 horas.")
        }
        static func rejected(_ message: String) -> String {
            PublicUICopy.text("macOS rejected this request: \(message)",
                              "macOS rechazó esta solicitud: \(message)")
        }
        static var notRegistered: String {
            PublicUICopy.text("No reminder is set yet. Refresh the agenda to set it.",
                              "Todavía no hay un recordatorio programado. Actualiza la agenda para programarlo.")
        }
    }

    // MARK: - Meeting reminder body

    /// No article before the time: "a la 1:00" and "a las 2:00" differ, and the
    /// formatter hands us the digits only.
    static func startsAt(_ time: String) -> String {
        PublicUICopy.text("Starts at \(time)", "Comienza: \(time)")
    }

    static func project(_ name: String) -> String {
        PublicUICopy.text("Project: \(name)", "Proyecto: \(name)")
    }

    static var hasMeetingLink: String {
        PublicUICopy.text("has a meeting link", "tiene enlace de reunión")
    }

    static func viaAccount(_ label: String) -> String {
        PublicUICopy.text("via \(label)", "vía \(label)")
    }

    // MARK: - Post-meeting context review

    static func pendingReviewTitle() -> String {
        PublicUICopy.text("Pending review", "Revisión pendiente")
    }

    static func pendingReviewBody(meetingTitle: String, pendingCount: Int) -> String {
        let count = max(1, pendingCount)
        let trimmedTitle = meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleEN = trimmedTitle.isEmpty ? "this meeting" : trimmedTitle
        let titleES = trimmedTitle.isEmpty ? "esta reunión" : trimmedTitle
        if count == 1 {
            return PublicUICopy.text(
                "1 item left to confirm in “\(titleEN)”",
                "Queda 1 elemento por confirmar en «\(titleES)»"
            )
        }
        return PublicUICopy.text(
            "\(count) items left to confirm in “\(titleEN)”",
            "Quedan \(count) elementos por confirmar en «\(titleES)»"
        )
    }

    static func pendingReviewBatchBody(meetingsCount: Int, pendingCount: Int) -> String {
        let meetings = max(1, meetingsCount)
        let items = max(1, pendingCount)
        if meetings == 1 {
            return pendingReviewBody(meetingTitle: "", pendingCount: items)
        }
        if items == 1 {
            return PublicUICopy.text(
                "1 item left to confirm across \(meetings) meetings",
                "Queda 1 elemento por confirmar en \(meetings) reuniones"
            )
        }
        return PublicUICopy.text(
            "\(items) items left to confirm across \(meetings) meetings",
            "Quedan \(items) elementos por confirmar en \(meetings) reuniones"
        )
    }
}
