import Testing
import Foundation
import AppKit
import UserNotifications
@testable import HallE

/// The menu bar and macOS notifications are AppKit/UserNotifications objects, so
/// their copy is baked in at build time rather than resolved by SwiftUI. These
/// tests pin both renderings and prove the identifiers never move with it.
@Suite("Spanish parity · menu bar and notifications")
struct SpanishParityTests {
    private func event(_ key: String = "k", title: String = "Weekly sync",
                       meetingURL: String? = "https://meet.google.com/x",
                       projectId: String? = nil) -> UnifiedEvent {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        return UnifiedEvent(dedupKey: key, title: title, startTs: start,
                            endTs: start.addingTimeInterval(1800), isAllDay: false, status: "confirmed",
                            effectiveResponse: "accepted", meetingURL: meetingURL, location: nil,
                            descriptionText: nil, htmlLink: nil, organizerEmail: nil, attendeesJSON: nil,
                            iCalUID: nil, winnerAccountEmail: "a@x.com", projectId: projectId,
                            projectConfidence: nil, sourcesJSON: "[]")
    }

    /// Renders `body` with one explicit language. "system" is never used here:
    /// it would depend on the machine running the suite.
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    // MARK: - Status menu

    @MainActor
    @Test func statusMenuRendersInEnglishAndSpanish() {
        let next = event()
        let english = rendered("en") {
            StatusItemController.makeMenu(nextMeeting: next, isRecording: false,
                                          recordingTitle: nil, target: nil).items.map(\.title)
        }
        // Updated deliberately: "Start recording" lost its ellipsis because it
        // now starts the capture instead of opening a window, and the window it
        // used to open became its own item, "Recording options…".
        #expect(english == ["Next meeting: Weekly sync", "Join", "",
                            "Start recording", "Recording options…", "Record WhatsApp call…", "",
                            "Open Workspace…", "Import audio files…", "",
                            "Settings…", "Refresh", "", "Quit Imba-Context"])

        let spanish = rendered("es") {
            StatusItemController.makeMenu(nextMeeting: next, isRecording: false,
                                          recordingTitle: nil, target: nil).items.map(\.title)
        }
        #expect(spanish == ["Próxima reunión: Weekly sync", "Unirse", "",
                            "Iniciar grabación", "Opciones de grabación…", "Grabar llamada de WhatsApp…", "",
                            "Abrir espacio de trabajo…", "Importar archivos de audio…", "",
                            "Ajustes…", "Actualizar", "", "Salir de Imba-Context"])
        #expect(english.count == spanish.count)
    }

    @MainActor
    @Test func statusMenuRecordingStateRendersInBothLanguages() {
        let english = rendered("en") {
            StatusItemController.makeMenu(nextMeeting: nil, isRecording: true,
                                          recordingTitle: "Weekly sync", target: nil).items.map(\.title)
        }
        #expect(english == ["Recording: Weekly sync", "Stop recording", "",
                            "Open Workspace…", "Import audio files…", "",
                            "Settings…", "Refresh", "", "Quit Imba-Context"])

        let spanish = rendered("es") {
            StatusItemController.makeMenu(nextMeeting: nil, isRecording: true,
                                          recordingTitle: "Weekly sync", target: nil).items.map(\.title)
        }
        #expect(spanish.first == "Grabando: Weekly sync")
        #expect(spanish.contains("Detener grabación"))
        #expect(!spanish.contains("Stop recording"))

        // An untitled session still reads in the chosen language.
        let untitled = rendered("es") {
            StatusItemController.makeMenu(nextMeeting: nil, isRecording: true,
                                          recordingTitle: nil, target: nil).items.first?.title
        }
        #expect(untitled == "Grabando: Grabación")
    }

    @MainActor
    @Test func statusMenuKeyEquivalentsDoNotMoveWithLanguage() {
        func keys(_ language: String) -> [String] {
            rendered(language) {
                StatusItemController.makeMenu(nextMeeting: nil, isRecording: false,
                                              recordingTitle: nil, target: nil).items.map(\.keyEquivalent)
            }
        }
        #expect(keys("en") == keys("es"))
        // One more empty slot than before: "Recording options…" was inserted
        // after "Start recording" and carries no key equivalent.
        #expect(keys("es") == ["", "", "", "", "w", "", "", ",", "r", "", "q"])
    }

    /// The status item is the one indicator that survives the popover closing, so VoiceOver has to
    /// hear that something is being recorded rather than just "Imba-Context".
    @MainActor
    @Test func statusItemAnnouncesRecordingInBothLanguages() {
        func description(_ language: String, recording: Bool, screenRecording: Bool = false) -> String? {
            rendered(language) {
                StatusItemController.statusImage(recording: recording, screenRecording: screenRecording)?
                    .accessibilityDescription
            }
        }
        #expect(description("en", recording: false) == "Imba-Context")
        #expect(description("es", recording: false) == "Imba-Context")
        #expect(description("en", recording: true) == "Imba-Context · recording")
        #expect(description("es", recording: true) == "Imba-Context · grabando")
        #expect(description("es", recording: false, screenRecording: true) == "Imba-Context · grabando")
    }

    /// The picker being up is not a recording, and it used to look exactly
    /// like idle in the menu bar — which is how "waiting for you to pick a
    /// window" went unnoticed until the meeting was over.
    @MainActor
    @Test func theStatusItemAnnouncesChoosingAScreenSeparately() {
        func description(_ language: String) -> String? {
            rendered(language) {
                StatusItemController.statusImage(recording: false, screenRecording: false,
                                                 screenBusy: true)?.accessibilityDescription
            }
        }
        #expect(description("en") == "Imba-Context · choosing a screen")
        #expect(description("es") == "Imba-Context · eligiendo una pantalla")
        // The two older renderings are untouched: `screenBusy` is defaulted.
        #expect(rendered("en") { StatusItemController.statusImage(recording: true)?.accessibilityDescription }
                == "Imba-Context · recording")
    }

    /// The menu bar's tool tip is the one text about a screen recording that
    /// survives the popover closing behind the system picker.
    @MainActor
    @Test func theStatusItemToolTipCoversTheThreeNonIdleScreenStates() {
        rendered("en") {
            #expect(StatusItemController.screenToolTip(recordingClip: true, busy: false, problem: nil)
                    == "Imba-Context is recording a screen")
            #expect(StatusItemController.screenToolTip(recordingClip: false, busy: true, problem: nil)
                    == "Imba-Context is waiting for you to choose a window or screen")
            #expect(StatusItemController.screenToolTip(recordingClip: false, busy: false,
                                                       problem: .pickerDismissed)
                    == "Imba-Context is not recording a screen")
            // Nothing to say about screen recording: the audio tool tip wins.
            #expect(StatusItemController.screenToolTip(recordingClip: false, busy: false, problem: nil) == nil)
        }
        rendered("es") {
            #expect(StatusItemController.screenToolTip(recordingClip: false, busy: true, problem: nil)
                    == "Imba-Context espera a que elijas una ventana o una pantalla")
        }
    }

    /// One notification per outcome, and only when neither surface that could
    /// show it is on screen. `.halleScreenRecordingChanged` fires repeatedly
    /// for one outcome.
    @MainActor
    @Test func aProblemIsOnlyNotifiedWhenNothingOnScreenCanCarryIt() {
        #expect(StatusItemController.shouldNotify(problem: .pickerDismissed, popoverShown: false,
                                                  workspaceVisible: false, lastNotified: nil))
        #expect(!StatusItemController.shouldNotify(problem: .pickerDismissed, popoverShown: true,
                                                   workspaceVisible: false, lastNotified: nil))
        #expect(!StatusItemController.shouldNotify(problem: .pickerDismissed, popoverShown: false,
                                                   workspaceVisible: true, lastNotified: nil))
        #expect(!StatusItemController.shouldNotify(problem: .pickerDismissed, popoverShown: false,
                                                   workspaceVisible: false, lastNotified: .pickerDismissed))
        #expect(StatusItemController.shouldNotify(problem: .noPicture, popoverShown: false,
                                                  workspaceVisible: false, lastNotified: .pickerDismissed))
        #expect(!StatusItemController.shouldNotify(problem: nil, popoverShown: false,
                                                   workspaceVisible: false, lastNotified: nil))
    }

    /// ADR 0011: "No user notification is posted for a stream error", and
    /// stream errors, low-disk stops and recovered orphans "surface only in
    /// the existing in-app banner". The running disk floor arrives as
    /// `.streamEnded` and the start refusal as `.other`, so neither kind may
    /// notify however empty the screen is.
    @MainActor
    @Test func aStreamErrorAndALowDiskStopNeverLeaveTheBanner() {
        for problem in [ScreenRecordingProblem.streamEnded, .other] {
            #expect(!problem.mayNotify, "\(problem) must stay in the banner")
            #expect(!StatusItemController.shouldNotify(problem: problem, popoverShown: false,
                                                       workspaceVisible: false, lastNotified: nil))
        }
        for problem in [ScreenRecordingProblem.pickerDismissed, .noPicture, .permissionDenied,
                        .writeFailed, .clipNotRecorded] {
            #expect(problem.mayNotify)
        }
    }

    /// A clip that is running over a surface sending nothing must not look
    /// identical to one that is capturing. With the popover closed behind the
    /// picker the menu bar is the only surface that can say so before the clip
    /// ends — which is the whole of audit 2.4.
    @MainActor
    @Test func theMenuBarSaysWhenARunningClipHasNoPictureYet() {
        let recording = StatusItemController.statusImage(recording: true, screenRecording: true)
        let blind = StatusItemController.statusImage(recording: true, screenRecording: true,
                                                     screenNoPicture: true)
        #expect(recording?.accessibilityDescription != blind?.accessibilityDescription)
        rendered("en") {
            #expect(StatusItemController.statusImage(recording: true, screenRecording: true,
                                                     screenNoPicture: true)?.accessibilityDescription
                    == "Imba-Context · recording, no picture yet")
            let tip = StatusItemController.screenToolTip(recordingClip: true, busy: false,
                                                         problem: nil, noPicture: true)
            #expect(tip?.contains("no picture") == true)
            #expect(tip != StatusItemController.screenToolTip(recordingClip: true, busy: false,
                                                              problem: nil))
        }
        rendered("es") {
            #expect(StatusItemController.screenToolTip(recordingClip: true, busy: false,
                                                       problem: nil, noPicture: true)?
                        .contains("todavía no llega") == true)
        }
    }

    /// Both lines when there are two. The screen line used to replace the
    /// audio one, so a clip that failed earlier in a meeting left the menu bar
    /// saying only "Imba-Context is not recording a screen" while the meeting's
    /// audio was still being recorded.
    @MainActor
    @Test func theToolTipKeepsTheAudioLineBesideTheScreenLine() {
        rendered("en") {
            let audio = "Imba-Context is recording"
            let screen = StatusItemController.screenToolTip(recordingClip: false, busy: false,
                                                            problem: .writeFailed)
            let tip = try? #require(StatusItemController.toolTip(lines: [audio, screen]))
            #expect(tip?.contains(audio) == true)
            #expect(tip?.contains("Imba-Context is not recording a screen") == true)
            #expect(StatusItemController.toolTip(lines: [nil, nil]) == nil)
            #expect(StatusItemController.toolTip(lines: [nil, screen]) == screen)
        }
    }

    // MARK: - Main menu

    @MainActor
    @Test func mainMenuRendersInEnglishAndSpanish() {
        func titles(_ language: String) -> [String] {
            rendered(language) {
                AppDelegate.makeMainMenu(target: nil).items.flatMap { item in
                    [item.submenu?.title ?? ""] + (item.submenu?.items.map(\.title) ?? [])
                }
            }
        }
        // Updated deliberately: the app's own action had no key equivalent at
        // all. The File menu's first item is now Start/Stop Recording on ⇧⌘R,
        // and `AppDelegate` rebuilds the menu on `.halleRecordingChanged` so
        // the title follows the state. Nothing is recording in a test, so the
        // Start form is the one rendered here.
        #expect(titles("en") == ["", "Quit Imba-Context",
                                 "File", "Start Recording", "Import Audio Files…",
                                 "Edit", "Undo", "Redo", "", "Cut", "Copy", "Paste", "Select All",
                                 "", "Find"])
        #expect(titles("es") == ["", "Salir de Imba-Context",
                                 "Archivo", "Iniciar grabación", "Importar archivos de audio…",
                                 "Edición", "Deshacer", "Rehacer", "", "Cortar", "Copiar", "Pegar", "Seleccionar todo",
                                 "", "Buscar"])
    }

    // MARK: - Notification action titles

    @Test func notificationActionTitlesRenderInEnglishAndSpanish() {
        func titles(_ language: String) -> [String] {
            rendered(language) { NotificationCopy.categories().flatMap { $0.actions.map(\.title) } }
        }
        #expect(titles("en") == ["Join", "Open meeting / Project", "Prepare note", "Snooze 5 min",
                                 "Open Today",
                                 "Stop recording", "Keep recording",
                                 "Stop recording", "Extend 5 minutes"])
        #expect(titles("es") == ["Unirse", "Abrir reunión / Proyecto", "Preparar nota", "Posponer 5 min",
                                 "Abrir Hoy",
                                 "Detener grabación", "Seguir grabando",
                                 "Detener grabación", "Extender 5 minutos"])
    }

    @Test func notificationIdentifiersAreLanguageIndependent() {
        func categoryIdentifiers(_ language: String) -> [String] {
            rendered(language) { NotificationCopy.categories().map(\.identifier) }
        }
        func actionIdentifiers(_ language: String) -> [String] {
            rendered(language) { NotificationCopy.categories().flatMap { $0.actions.map(\.identifier) } }
        }
        // Stored payloads and the delegate's routing depend on these literals.
        #expect(categoryIdentifiers("en") == ["HALLE_MEETING", "HALLE_MORNING_AGENDA",
                                              "HALLE_RECORDING_SILENCE", "HALLE_RECORDING_END"])
        #expect(categoryIdentifiers("es") == categoryIdentifiers("en"))
        #expect(actionIdentifiers("en") == ["JOIN", "OPEN_AGENDA", "PREPARE_NOTE", "SNOOZE_5M",
                                            "OPEN_TODAY",
                                            "RECORDING_STOP", "RECORDING_KEEP",
                                            "RECORDING_STOP", "RECORDING_EXTEND"])
        #expect(actionIdentifiers("es") == actionIdentifiers("en"))
        #expect(NotificationScheduler.categoryId == "HALLE_MEETING")
        #expect(NotificationScheduler.morningAgendaCategoryId == "HALLE_MORNING_AGENDA")
        #expect(NotificationScheduler.recordingSilenceCategoryId == "HALLE_RECORDING_SILENCE")
        #expect(NotificationScheduler.recordingEndCategoryId == "HALLE_RECORDING_END")
    }

    // MARK: - Notification content rendered at scheduling time

    @Test func meetingReminderBodyRendersInBothLanguages() {
        let now = Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(-3600)
        func body(_ language: String) -> String {
            rendered(language) {
                NotificationPlanner.desired(from: [event(projectId: "Apollo")], now: now, leadMinutes: 15,
                                            showDeclined: false, accountLabel: { _ in "a@x.com" })[0].body
            }
        }
        let english = body("en"), spanish = body("es")
        #expect(english.hasPrefix("Starts at "))
        #expect(english.contains("Project: Apollo"))
        #expect(english.contains("has a meeting link"))
        #expect(english.contains("via a@x.com"))
        #expect(spanish.hasPrefix("Comienza: "))
        #expect(spanish.contains("Proyecto: Apollo"))
        #expect(spanish.contains("tiene enlace de reunión"))
        #expect(spanish.contains("vía a@x.com"))
        // The title is the meeting's own, so it is never translated.
        let title = rendered("es") {
            NotificationPlanner.desired(from: [event()], now: now, leadMinutes: 15,
                                        showDeclined: false, accountLabel: { _ in nil })[0].title
        }
        #expect(title == "Weekly sync")
    }

    @Test func recordingPromptAndMorningAgendaCopyRenderInBothLanguages() {
        #expect(rendered("en") { NotificationCopy.stillRecordingTitle } == "Imba-Context is still recording")
        #expect(rendered("es") { NotificationCopy.stillRecordingTitle } == "Imba-Context sigue grabando")
        #expect(rendered("es") {
            NotificationCopy.silenceBody(silenceSeconds: 30, autoStop: false, confirmationSeconds: 20)
        } == "No se detecta voz hace 30 segundos. ¿Sigues en la reunión? Detén o sigue grabando.")
        #expect(rendered("es") { NotificationCopy.scheduledEndBody }
            == "Detén ahora o extiende la grabación cinco minutos.")

        // Spanish pluralises the noun, not an "s" suffix on the English word.
        #expect(rendered("en") { NotificationCopy.morningAgendaTitle(meetingCount: 1) } == "Today’s agenda · 1 meeting")
        #expect(rendered("en") { NotificationCopy.morningAgendaTitle(meetingCount: 3) } == "Today’s agenda · 3 meetings")
        #expect(rendered("es") { NotificationCopy.morningAgendaTitle(meetingCount: 1) } == "Agenda de hoy · 1 reunión")
        #expect(rendered("es") { NotificationCopy.morningAgendaTitle(meetingCount: 3) } == "Agenda de hoy · 3 reuniones")
        #expect(rendered("es") { NotificationCopy.morningAgendaTitle(meetingCount: 0) } == "Hoy no hay reuniones")
        #expect(rendered("es") { NotificationCopy.morningAgendaBody(summary: "x", remaining: 2) } == "x · +2 más en Hoy")
        #expect(rendered("es") { NotificationCopy.snoozedBody("x") } == "Pospuesta · x")
        #expect(rendered("en") { NotificationCopy.snoozedBody("x") } == "Snoozed · x")
    }

    @Test func reminderDiagnosticsCopyRendersInBothLanguages() {
        #expect(rendered("en") { NotificationCopy.authorizationName(.authorized) } == "Allowed")
        #expect(rendered("es") { NotificationCopy.authorizationName(.authorized) } == "Permitidas")
        #expect(rendered("es") { NotificationCopy.authorizationName(.denied) } == "Denegadas")
        // The Spanish sentence agrees with the plural subject it interpolates.
        #expect(rendered("es") {
            NotificationCopy.Diagnostic.permissionUnavailable(NotificationCopy.authorizationName(.denied))
        } == "Las notificaciones de macOS están denegadas.")
        #expect(rendered("es") { NotificationCopy.Diagnostic.scheduled(at: "13:00") } == "Programada: 13:00.")
        #expect(rendered("en") { NotificationCopy.Diagnostic.scheduled(at: "13:00") } == "Scheduled for 13:00.")
        #expect(rendered("es") { NotificationCopy.Diagnostic.allDay }
            == "Los eventos de todo el día no reciben avisos de reunión.")
        #expect(rendered("en") { NotificationCopy.Diagnostic.quietHours }
            == "The reminder time falls within quiet hours.")
    }

    // MARK: - Popover quick actions

    /// The popover's quick actions were the last English left on the menu-bar
    /// surface. They are plain SwiftUI labels, so the copy — not the view — is
    /// what these pin.
    @Test func popoverQuickActionCopyRendersInEnglishAndSpanish() {
        let english = rendered("en") {
            [PopoverQuickActionCopy.now, PopoverQuickActionCopy.nextMeeting,
             PopoverQuickActionCopy.join, PopoverQuickActionCopy.untitledRecording,
             PopoverQuickActionCopy.stopRecording, PopoverQuickActionCopy.startRecording]
        }
        #expect(english == ["Now", "Next meeting", "Join", "Recording",
                            "Stop recording", "Start recording"])

        let spanish = rendered("es") {
            [PopoverQuickActionCopy.now, PopoverQuickActionCopy.nextMeeting,
             PopoverQuickActionCopy.join, PopoverQuickActionCopy.untitledRecording,
             PopoverQuickActionCopy.stopRecording, PopoverQuickActionCopy.startRecording]
        }
        #expect(spanish == ["Ahora", "Próxima reunión", "Unirse", "Grabación",
                            "Detener grabación", "Iniciar grabación"])
        #expect(Set(english).isDisjoint(with: Set(spanish)))
    }

    /// Slice 2 added a focus block with its own labels: the one that records
    /// the meeting on screen, the labelled menu that keeps the ad-hoc
    /// recording, and the gear. The six constants above are unchanged.
    @Test func popoverFocusBlockCopyRendersInEnglishAndSpanish() {
        let copy: () -> [String] = {
            [PopoverQuickActionCopy.recordMeeting, PopoverQuickActionCopy.otherRecording,
             PopoverQuickActionCopy.recordWithoutMeeting, PopoverQuickActionCopy.options,
             PopoverQuickActionCopy.moreMenu]
        }
        let english = rendered("en", copy), spanish = rendered("es", copy)
        #expect(english == ["Record meeting", "Other recording", "Record without a meeting",
                            "Options…", "Settings and more"])
        #expect(spanish == ["Grabar reunión", "Otra grabación", "Grabar sin reunión",
                            "Opciones…", "Ajustes y más"])
        // "Record meeting" opens the consent alert first, but it is the
        // meeting's own Record — it carries no ellipsis, like the row's button.
        #expect(!english[0].contains("…") && !spanish[0].contains("…"))
    }

    /// The calendar's own words, in both languages.
    @Test func calendarCopyRendersInEnglishAndSpanish() {
        let copy: () -> [String] = {
            [CalendarCopy.today, CalendarCopy.tomorrow, CalendarCopy.yesterday, CalendarCopy.cancelled,
             CalendarCopy.noMeetings, CalendarCopy.earlier, CalendarCopy.newGoogleEvent,
             CalendarCopy.tentative, CalendarCopy.declined, CalendarCopy.recorded,
             CalendarCopy.meetingCount(1), CalendarCopy.meetingCount(3)]
        }
        let english = rendered("en", copy), spanish = rendered("es", copy)
        #expect(english == ["Today", "Tomorrow", "Yesterday", "Cancelled", "No meetings", "Earlier today",
                            "New Google event…", "Tentative", "Declined", "Recorded", "1 meeting", "3 meetings"])
        #expect(spanish == ["Hoy", "Mañana", "Ayer", "Cancelada", "Sin reuniones", "Más temprano",
                            "Nuevo evento de Google…", "Provisional", "Rechazada", "Grabada",
                            "1 reunión", "3 reuniones"])
        #expect(Set(english).isDisjoint(with: Set(spanish)))
    }

    /// The popover and the right-click menu name the same actions, so they must
    /// not drift apart into two Spanish wordings for one thing.
    @Test func popoverAndStatusMenuAgreeOnSharedActionCopy() {
        rendered("es") {
            #expect(PopoverQuickActionCopy.join == StatusMenuCopy.join)
            #expect(PopoverQuickActionCopy.stopRecording == StatusMenuCopy.stopRecording)
            #expect(PopoverQuickActionCopy.startRecording == StatusMenuCopy.startRecording)
            #expect(StatusMenuCopy.recordingInProgress(nil)
                == "Grabando: \(PopoverQuickActionCopy.untitledRecording)")
        }
    }

    // MARK: - The seam itself

    @Test func languageOverrideScopesToItsClosureWithoutTouchingThePreference() {
        // Deliberately never reads `AppPreferences.appLanguage`: other suites
        // flip that global, so asserting on it here would race with them.
        #expect(rendered("es") { PublicUICopy.languageCode } == "es")
        #expect(rendered("es") { PublicUICopy.text("Refresh", "Actualizar") } == "Actualizar")
        #expect(PublicUICopy.languageOverride == nil)
        #expect(rendered("en") { PublicUICopy.isSpanish } == false)
        #expect(rendered("es") { PublicUICopy.isSpanish } == true)
    }
}
