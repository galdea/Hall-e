import AppKit
import Testing
@testable import HallE

@MainActor
struct MeetingAudioPresentationTests {
    @Test func calendarStartDescribesBothSourcesAndRespectsTheChosenButton() {
        PublicUICopy.$languageOverride.withValue("es") {
            let source = MeetingAudioPresentation.calendarConsent(offersMacAudio: true) { alert in
                #expect(alert.informativeText.contains("todas las demás apps"))
                #expect(alert.informativeText.contains("micrófono"))
                #expect(alert.buttons.map(\.title) == ["Grabar Mac y micrófono", "Cancelar", "Solo micrófono"])
                return .alertFirstButtonReturn
            }
            #expect(source == .computer)
        }
        #expect(MeetingAudioPresentation.calendarConsent(offersMacAudio: true) { _ in .alertThirdButtonReturn } == .microphoneOnly)
        #expect(MeetingAudioPresentation.calendarConsent(offersMacAudio: true) { _ in .alertSecondButtonReturn } == nil)
        let limited = MeetingAudioPresentation.calendarConsent(offersMacAudio: false) { alert in
            #expect(alert.buttons.count == 2)
            return .alertFirstButtonReturn
        }
        #expect(limited == .microphoneOnly)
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
