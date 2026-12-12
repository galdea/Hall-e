import Testing
import Foundation
@testable import HallE

/// The workspace, recording and account-settings surfaces went bilingual
/// through `PublicUICopy.text`. Most of that copy is written inline in SwiftUI
/// bodies, which a unit test cannot render; these pin the two pieces that are
/// reachable without a window — the Google setup instructions and the one line
/// that says where a recording came from — plus the rule the whole slice rests
/// on: Spanish is a translation, never the English string shipped twice.
@Suite("Workspace & accounts · bilingual copy")
struct WorkspaceAccountsCopyTests {

    /// Renders `body` with one explicit language. "system" is never used: it
    /// would depend on the machine running the suite.
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    private func session(stopReason: RecordingStopReason?) -> RecordingSession {
        let start = Date(timeIntervalSince1970: 1_796_000_000)
        let event = UnifiedEvent(dedupKey: "k", title: "Weekly sync", startTs: start,
                                 endTs: start.addingTimeInterval(1800), isAllDay: false,
                                 status: "confirmed", winnerAccountEmail: "host@example.invalid",
                                 sourcesJSON: "[]")
        var session = RecordingSession(event: event, notePath: nil, startedAt: start)
        session.state = .completed
        session.stopReason = stopReason
        return session
    }

    // MARK: - The Google OAuth walkthrough

    /// It was a `static let`, which would have frozen the language at first
    /// access and kept showing it after Settings switched. The English steps
    /// are load-bearing — they name real Google Cloud Console screens — so they
    /// are pinned verbatim rather than merely checked for being non-empty.
    @Test func theGoogleSetupStepsRenderInBothLanguagesAndTheEnglishIsUnchanged() {
        let english = rendered("en") { AccountsSettingsView.setupHelp }
        let spanish = rendered("es") { AccountsSettingsView.setupHelp }

        #expect(english.hasPrefix("1. Go to console.cloud.google.com → create a project named \"Imba-Context\"."))
        #expect(english.contains("2. APIs & Services → Library → enable \"Google Calendar API\"."))
        #expect(english.contains("add your Gmail as a test user"))
        #expect(english.contains("Desktop app → Download JSON. Import that file here."))

        #expect(spanish != english)
        #expect(!spanish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(spanish.hasPrefix("1. Ve a console.cloud.google.com"))
        // Identifiers Google itself owns are never translated.
        #expect(spanish.contains("\"Google Calendar API\""))
        #expect(spanish.contains("console.cloud.google.com"))
        // Both languages keep the same four numbered steps.
        #expect(english.split(separator: "\n").count == spanish.split(separator: "\n").count)
    }

    // MARK: - Where a recording came from

    @Test func recordingProvenanceRendersInBothLanguages() {
        #expect(rendered("en") { RecordingTransportView.provenance(session(stopReason: nil)) }
                == "Local recording")
        #expect(rendered("es") { RecordingTransportView.provenance(session(stopReason: nil)) }
                == "Grabación local")
    }

    /// The stop reason is interpolated into the line, so it has to move with
    /// the language too — an English "manually" inside a Spanish sentence was
    /// the failure this covers. `.manual` is left out of the loop: stopping a
    /// recording yourself needs no explanation, so it reads as a plain local
    /// recording, pinned below.
    @Test func everyStopReasonIsWrittenInBothLanguages() {
        for reason in [RecordingStopReason.scheduledEnd, .sourceEnded, .silencePrompt,
                       .recorderFinished, .recorderFailed, .sharedSessionEnded] {
            let english = rendered("en") { RecordingTransportView.provenance(session(stopReason: reason)) }
            let spanish = rendered("es") { RecordingTransportView.provenance(session(stopReason: reason)) }

            #expect(english.hasPrefix("Stopped: "), "\(reason.rawValue): \(english)")
            #expect(spanish.hasPrefix("Detenida: "), "\(reason.rawValue): \(spanish)")
            // Neither language leaves the reason itself blank.
            #expect(english.count > "Stopped: ".count, "\(reason.rawValue) has no English reason")
            #expect(spanish.count > "Detenida: ".count, "\(reason.rawValue) has no Spanish reason")
            #expect(english != spanish, "\(reason.rawValue) ships the same string twice")
        }
        #expect(rendered("en") { RecordingTransportView.provenance(session(stopReason: .manual)) }
                == "Local recording")
        #expect(rendered("es") { RecordingTransportView.provenance(session(stopReason: .manual)) }
                == "Grabación local")
    }

    /// The raw values are storage and routing; only the copy moves.
    @Test func stopReasonIdentifiersNeverMoveWithTheLanguage() {
        func ids(_ language: String) -> [String] {
            rendered(language) {
                [RecordingStopReason.manual, .scheduledEnd, .sourceEnded, .silencePrompt,
                 .recorderFinished, .recorderFailed, .sharedSessionEnded].map(\.rawValue)
            }
        }
        #expect(ids("en") == ids("es"))
        #expect(ids("es").first == "manual")
    }
}
