import AVFoundation
import EventKit
import Foundation
import Speech

extension SetupReadiness {
    /// Nonblocking first-run readiness snapshot using passive EventKit status
    /// and executable-only CLI detection (never prompts or reads auth files).
    func firstRunSnapshot(
        localNotesWritable: Bool = true,
        calendarAuthStatus: EKAuthorizationStatus = EKEventStore.authorizationStatus(for: .event),
        connectedAccountsCount: Int = 0,
        discoveredCLIs: [String] = []
    ) -> FirstRunReadinessSnapshot {
        FirstRunReadinessSnapshot.evaluate(
            microphoneGranted: microphoneGranted,
            localNotesWritable: localNotesWritable,
            calendarAuthStatus: calendarAuthStatus,
            connectedAccountsCount: connectedAccountsCount,
            discoveredCLIs: discoveredCLIs
        )
    }

    @MainActor static func currentFirstRunSnapshot(readiness: SetupReadiness? = nil) async -> FirstRunReadinessSnapshot {
        let micGranted = readiness?.microphoneGranted
            ?? (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        let notesWritable = FileManager.default.isWritableFile(atPath: AppPaths.transcriptsDir.path)
        let calendarStatus = EKEventStore.authorizationStatus(for: .event)
        let accountsCount = AppState.shared.accounts.count + (AccountAgendaModel.shared.account != nil ? 1 : 0)
        let detectedCLIs = LocalCLIDiscovery().discover()
            .filter { $0.state == .detected }
            .map(\.toolId)
        return FirstRunReadinessSnapshot.evaluate(
            microphoneGranted: micGranted,
            localNotesWritable: notesWritable,
            calendarAuthStatus: calendarStatus,
            connectedAccountsCount: accountsCount,
            discoveredCLIs: detectedCLIs
        )
    }

    /// The current permission and provider situation. The setup window and the
    /// Today screen's "Finish setup" entry both read this, so they agree on
    /// what is still missing. Reads status only — nothing is requested here.
    ///
    /// Async because the verification receipts are confirmed against the saved
    /// key, and a Keychain secret read can wait on a macOS authorization
    /// dialog. The presence checks below return no data, so they never prompt.
    @MainActor static func current(language: TranscriptionLanguagePreference = AppPreferences.transcriptionLanguage) async -> SetupReadiness {
        let speechGranted = SFSpeechRecognizer.authorizationStatus() == .authorized
        let region = AppPreferences.speechmaticsRegion
        let elevenLabsConfigured = await KeychainStore.existsAsync(account: KeychainStore.elevenLabsTranscriptionAccount)
        let deepgramConfigured = await KeychainStore.existsAsync(account: KeychainStore.deepgramTranscriptionAccount)
        // The region short-circuit comes first, so an unconfigured region never
        // sends a question to the Keychain.
        var speechmaticsConfigured = false
        if region?.isSupported == true {
            speechmaticsConfigured = await KeychainStore.existsAsync(
                account: KeychainStore.speechmaticsTranscriptionAccount)
        }
        let elevenLabsVerified = await CloudCredentialValidation.savedKeyIsVerified(target: .elevenlabs)
        let deepgramVerified = await CloudCredentialValidation.savedKeyIsVerified(target: .deepgram)
        var speechmaticsVerified = false
        if let region {
            speechmaticsVerified = await CloudCredentialValidation.savedKeyIsVerified(target: .speechmatics(region))
        }
        return SetupReadiness(
            microphoneGranted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            speechGranted: speechGranted,
            localModelAvailable: speechGranted
                ? LocalTranscriptionProvider.firstAvailableRecognizer(language: language.sfSpeechCode)?.1 != nil
                : false,
            engine: AppPreferences.transcriptionEngine,
            cloud: .init(elevenLabsConfigured: elevenLabsConfigured,
                         elevenLabsConsented: AppPreferences.allowElevenLabsAudioTranscription,
                         deepgramConfigured: deepgramConfigured,
                         deepgramConsented: AppPreferences.allowCloudAudioTranscription,
                         speechmaticsConfigured: speechmaticsConfigured,
                         speechmaticsConsented: AppPreferences.allowSpeechmaticsAudioTranscription),
            elevenLabsVerified: elevenLabsVerified,
            deepgramVerified: deepgramVerified,
            speechmaticsVerified: speechmaticsVerified)
    }
}
