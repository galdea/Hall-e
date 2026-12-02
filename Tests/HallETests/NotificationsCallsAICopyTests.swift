import Testing
import Foundation
import UserNotifications
@testable import HallE

/// The reminders, calls and AI panes are SwiftUI views, so most of their copy
/// can only be read with a window. What is decided in code — the permission
/// status lines, the two call-setup outcomes and the strings written in more
/// than one place — is pinned here: it has to read in both languages, and the
/// call status line has to stay green in Spanish as well as English.
@Suite("Spanish copy · reminders, calls and AI")
struct NotificationsCallsAICopyTests {

    /// Renders `body` with one explicit language. "system" is never used here:
    /// it would depend on the machine running the suite.
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    /// Spanish is written, not left as English, and neither rendering is blank.
    private func bothLanguagesAreWritten(_ label: String, _ copy: @escaping () -> String) {
        let english = rendered("en", copy)
        let spanish = rendered("es", copy)
        #expect(!english.trimmingCharacters(in: .whitespaces).isEmpty, "\(label) has no English")
        #expect(!spanish.trimmingCharacters(in: .whitespaces).isEmpty, "\(label) has no Spanish")
        #expect(english != spanish, "\(label) was never translated")
    }

    // MARK: - Reminders

    @Test func permissionStatusLinesAreWrittenInBothLanguages() {
        bothLanguagesAreWritten("allowed") { NotificationsSettingsCopy.systemPermission(.authorized) }
        bothLanguagesAreWritten("denied") { NotificationsSettingsCopy.systemPermission(.denied) }
        bothLanguagesAreWritten("not requested") { NotificationsSettingsCopy.systemPermission(.notDetermined) }
        // No status read yet: the pane says it is still checking.
        bothLanguagesAreWritten("checking") { NotificationsSettingsCopy.systemPermission(nil) }
        bothLanguagesAreWritten("alerts blocked") {
            NotificationsSettingsCopy.alertStatus(.authorized, alertSetting: .disabled)
        }
        bothLanguagesAreWritten("alerts enabled") {
            NotificationsSettingsCopy.alertStatus(.authorized, alertSetting: .enabled)
        }
        bothLanguagesAreWritten("sound while denied") {
            NotificationsSettingsCopy.soundStatus(.denied, soundSetting: .enabled, soundTitle: "Gentle ring")
        }
    }

    /// The sound's own name is data, not copy, so it survives the translation.
    @Test func theSoundNameIsNotTranslatedAwayFromTheSoundLine() {
        for language in ["en", "es"] {
            let line = rendered(language) {
                NotificationsSettingsCopy.soundStatus(.authorized, soundSetting: .enabled, soundTitle: "Gentle ring")
            }
            #expect(line.contains("Gentle ring"), "the \(language) sound line dropped the sound name")
        }
    }

    @Test func theTestNotificationMessagesAreWrittenInBothLanguages() {
        bothLanguagesAreWritten("allow notifications") { NotificationsSettingsCopy.allowNotifications }
        bothLanguagesAreWritten("access denied") { NotificationsSettingsCopy.accessDenied }
        bothLanguagesAreWritten("request accepted") { NotificationsSettingsCopy.testRequestAccepted }
        bothLanguagesAreWritten("delivered") { NotificationsSettingsCopy.testDelivered }
        bothLanguagesAreWritten("not visible yet") { NotificationsSettingsCopy.testNotVisibleYet }
    }

    /// The English wording is what the pane has always said, and the button and
    /// the two sentences that tell people to choose it have to agree.
    @Test func theEnglishPermissionButtonKeepsItsWording() {
        #expect(rendered("en") { NotificationsSettingsCopy.allowNotifications } == "Allow Notifications")
        #expect(rendered("es") { NotificationsSettingsCopy.allowNotifications } == "Permitir notificaciones")
    }

    // MARK: - Calls

    @Test func theCallSetupOutcomesAreWrittenInBothLanguages() {
        bothLanguagesAreWritten("extension ready") { BrowserCallsCopy.extensionReady }
        bothLanguagesAreWritten("extension connected") { BrowserCallsCopy.extensionConnected }
    }

    /// The status line is green for those two outcomes and red for anything
    /// else — a thrown error's description in particular. Translating the two
    /// messages must not turn the Spanish ones red.
    @Test func bothRenderingsOfTheCallOutcomesReadAsSuccess() {
        for language in ["en", "es"] {
            let ready = rendered(language) { BrowserCallsCopy.extensionReady }
            let connected = rendered(language) { BrowserCallsCopy.extensionConnected }
            #expect(BrowserCallsCopy.isSuccessStatus(ready), "\(language) ready status is not green")
            #expect(BrowserCallsCopy.isSuccessStatus(connected), "\(language) connected status is not green")
        }
        #expect(!BrowserCallsCopy.isSuccessStatus("The operation couldn’t be completed."))
        #expect(!BrowserCallsCopy.isSuccessStatus("No se pudo completar la operación."))
    }

    // MARK: - AI

    @Test func theAIPaneCopyIsWrittenInBothLanguages() {
        bothLanguagesAreWritten("provider") { AISettingsCopy.provider }
        bothLanguagesAreWritten("api key prompt") { AISettingsCopy.apiKeyPrompt }
        bothLanguagesAreWritten("test connection") { AISettingsCopy.testConnection }
    }
}
