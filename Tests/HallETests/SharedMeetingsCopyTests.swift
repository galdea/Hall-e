import Testing
import Foundation
@testable import HallE

/// The "Devices & shared meetings" pane writes most of its copy straight into
/// the views, where a test cannot reach it. What it builds in code — the
/// device-name fallbacks, the rows that carry a name, the two validation
/// messages — lives in `SharedMeetingsCopy`, and these pin that it is written
/// in both languages rather than shipped in English twice.
@Suite("Shared meetings · copy")
struct SharedMeetingsCopyTests {

    /// Renders `body` in one explicit language. "system" is never used: it
    /// would depend on the machine running the suite.
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    /// Every member, named one by one so a new string cannot be added without
    /// a decision about its Spanish.
    private func every(_ language: String) -> [String] {
        rendered(language) {
            [SharedMeetingsCopy.thisDevice,
             SharedMeetingsCopy.anotherDevice,
             SharedMeetingsCopy.unlinkedDevice,
             SharedMeetingsCopy.noProject,
             SharedMeetingsCopy.projectLabel("Atlas"),
             SharedMeetingsCopy.projectLabel(nil),
             SharedMeetingsCopy.recordingOn("Mac mini"),
             SharedMeetingsCopy.unlinkDeviceQuestion("Mac mini"),
             SharedMeetingsCopy.unlinkDeviceQuestion(nil),
             SharedMeetingsCopy.projectNameUnsaveable,
             SharedMeetingsCopy.invalidMeetingLink]
        }
    }

    @Test func nothingIsBlankInEitherLanguage() {
        for language in ["en", "es"] {
            for string in every(language) {
                #expect(!string.trimmingCharacters(in: .whitespaces).isEmpty,
                        "a \(language) string is empty")
            }
        }
    }

    /// Spanish is a translation, not the English string shipped twice. Checked
    /// member by member, since every one of these genuinely differs.
    @Test func spanishIsTranslatedNotCopied() {
        let english = every("en")
        let spanish = every("es")
        #expect(english.count == spanish.count)
        for (en, es) in zip(english, spanish) {
            #expect(en != es, "\(en) was not translated")
        }
    }

    /// The English wording is what the views and the people reading them
    /// already rely on, so it is pinned rather than merely checked for length.
    @Test func englishKeepsItsExactWording() {
        let english = rendered("en") {
            (device: SharedMeetingsCopy.thisDevice,
             none: SharedMeetingsCopy.noProject,
             link: SharedMeetingsCopy.invalidMeetingLink,
             unlink: SharedMeetingsCopy.unlinkDeviceQuestion(nil))
        }
        #expect(english.device == "This device")
        #expect(english.none == "No project")
        #expect(english.link == "Enter an http or https meeting link.")
        #expect(english.unlink == "Unlink device?")
    }

    /// Names are user data: they are carried through, never translated, and a
    /// missing project still reads as the "no project" label in both languages.
    @Test func interpolatedValuesSurviveBothLanguages() {
        for language in ["en", "es"] {
            let copy = rendered(language) {
                (project: SharedMeetingsCopy.projectLabel("Atlas"),
                 recording: SharedMeetingsCopy.recordingOn("Mac mini"),
                 unlink: SharedMeetingsCopy.unlinkDeviceQuestion("Mac mini"),
                 empty: SharedMeetingsCopy.projectLabel(nil))
            }
            #expect(copy.project.contains("Atlas"), "\(language) dropped the project name")
            #expect(copy.recording.contains("Mac mini"), "\(language) dropped the device name")
            #expect(copy.unlink.contains("Mac mini"), "\(language) dropped the device name")
            #expect(copy.empty == rendered(language) { SharedMeetingsCopy.noProject })
        }
    }

    /// A Spanish question opens with its own mark, and the product name is left
    /// untranslated on the one string this suite can reach that carries it.
    @Test func spanishPunctuatesQuestionsAndLeavesTheProductNameAlone() {
        let spanish = rendered("es") { SharedMeetingsCopy.unlinkDeviceQuestion(nil) }
        #expect(spanish.hasPrefix("¿"))
        #expect(rendered("es") { DistributionCapabilities.sharedMeetingsUnavailableExplanation }
            .contains("Hall-e"))
    }
}
