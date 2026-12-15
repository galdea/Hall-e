import Testing
import Foundation
@testable import HallE

/// M24 and M25 — the four strings macOS shows in its own permission dialogs.
/// One of them described a WhatsApp call for a feature whose picker lists every
/// running app, and none of them had a Spanish rendering, so a Spanish user met
/// four English dialogs during first-run setup.
@Suite("System permission prompt strings")
struct PermissionStringsTests {

    static let usageKeys = [
        "NSCalendarsFullAccessUsageDescription",
        "NSMicrophoneUsageDescription",
        "NSAudioCaptureUsageDescription",
        "NSSpeechRecognitionUsageDescription",
    ]

    static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    static func plist(at url: URL) throws -> [String: String] {
        let data = try Data(contentsOf: url)
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dictionary = object as? [String: Any] ?? [:]
        return dictionary.compactMapValues { $0 as? String }
    }

    // MARK: - M24

    @Test func audioCaptureDescriptionCoversEveryMeetingApp() throws {
        let info = try Self.plist(at: Self.repositoryRoot.appendingPathComponent("BundleResources/Info.plist"))
        let description = try #require(info["NSAudioCaptureUsageDescription"])
        // The capture target is an arbitrary bundle ID chosen from a picker of
        // running apps; the code already models Chrome and Zoom targets too.
        #expect(!description.contains("WhatsApp"),
                "the one audio-capture dialog cannot name a single app")
        #expect(description.contains("Imba Context"))
        #expect(description.lowercased().contains("consent"))
    }

    // MARK: - M25

    @Test func everyUsageStringHasAnEnglishAndSpanishRendering() throws {
        let info = try Self.plist(at: Self.repositoryRoot.appendingPathComponent("BundleResources/Info.plist"))
        let english = try Self.plist(at: Self.repositoryRoot.appendingPathComponent("BundleResources/en.lproj/InfoPlist.strings"))
        let spanish = try Self.plist(at: Self.repositoryRoot.appendingPathComponent("BundleResources/es.lproj/InfoPlist.strings"))

        #expect(Set(english.keys) == Set(Self.usageKeys))
        #expect(Set(spanish.keys) == Set(Self.usageKeys))

        let calendarKey = "NSCalendarsFullAccessUsageDescription"
        #expect(english[calendarKey]?.contains("creates and removes its own busy blocks") == true)
        #expect(spanish[calendarKey]?.contains("crea y quita sus propios bloques") == true)

        for key in Self.usageKeys {
            // The English rendering is the base Info.plist value, so macOS shows
            // the same sentence whichever one it resolves.
            #expect(english[key] == info[key], "\(key) drifted from Info.plist")
            let translated = try #require(spanish[key])
            #expect(!translated.isEmpty)
            #expect(translated != english[key], "\(key) is not translated")
            #expect(translated.contains("Imba Context"))
        }
    }

    /// `InfoPlist.strings` is only read from the main bundle's
    /// `Contents/Resources/<locale>.lproj`, which the SwiftPM resource bundle is
    /// not. The build script is what puts them there.
    @Test func theBuildScriptStagesBothLocalizations() throws {
        let script = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("scripts/build.sh"),
                                encoding: .utf8)
        #expect(script.contains("InfoPlist.strings"))
        #expect(script.contains("$locale.lproj"))
    }
}
