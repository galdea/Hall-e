import AppKit
import Testing
@testable import HallE

@MainActor
struct MeetingAudioPresentationTests {
    /// Replaces `calendarStartDescribesBothSourcesAndRespectsTheChosenButton`.
    /// The alert it exercised was removed by owner decision (2026-12-11): a
    /// calendar meeting records in one click with the default source, and
    /// microphone only is its own labelled menu item.
    @Test func theMicrophoneOnlyItemIsLabelledInBothLanguages() {
        PublicUICopy.$languageOverride.withValue("es") {
            #expect(MeetingAudioPresentation.recordMicrophoneOnly == "Grabar solo con micrófono")
        }
        PublicUICopy.$languageOverride.withValue("en") {
            #expect(MeetingAudioPresentation.recordMicrophoneOnly == "Record microphone only")
        }
    }

    @Test func aWebCallCapturesTheBrowserEvenWhenItsProviderAlsoHasANativeApp() throws {
        for link in ["https://web.whatsapp.com/call", "https://zoom.us/j/123", "https://teams.microsoft.com/meet/123"] {
            let identity = try #require(CallIdentity.make(url: URL(string: link)!, customDomains: []))
            #expect(identity.captureAppBundleID == "com.google.Chrome")
        }
        #expect(CallIdentity(provider: .whatsApp, normalizedURL: "whatsapp://123").captureAppBundleID == "net.whatsapp.WhatsApp")
        #expect(CallIdentity.zoomDesktop(processIdentifier: 123).captureAppBundleID == "us.zoom.xos")
    }

    @Test func absentSamplesAreDistinguishedFromSilenceAndSignal() {
        #expect(RecordingSignalLevel(powerDB: nil) == .noSamples)
        #expect(RecordingSignalLevel(powerDB: .nan) == .noSamples)
        #expect(RecordingSignalLevel(powerDB: -160) == .quiet)
        #expect(RecordingSignalLevel(powerDB: -25.4) == .decibels(-25))
    }
}
