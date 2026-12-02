import AVFoundation
import Foundation
import Speech

extension SetupReadiness {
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
        let deepgramConfigured = await KeychainStore.existsAsync(account: KeychainStore.deepgramTranscriptionAccount)
        // The region short-circuit comes first, so an unconfigured region never
        // sends a question to the Keychain.
        var speechmaticsConfigured = false
        if region?.isSupported == true {
            speechmaticsConfigured = await KeychainStore.existsAsync(
                account: KeychainStore.speechmaticsTranscriptionAccount)
        }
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
            cloud: .init(deepgramConfigured: deepgramConfigured,
                         deepgramConsented: AppPreferences.allowCloudAudioTranscription,
                         speechmaticsConfigured: speechmaticsConfigured,
                         speechmaticsConsented: AppPreferences.allowSpeechmaticsAudioTranscription),
            deepgramVerified: deepgramVerified,
            speechmaticsVerified: speechmaticsVerified)
    }
}
