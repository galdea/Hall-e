import AVFoundation
import Foundation
import Speech

extension SetupReadiness {
    /// The current permission and provider situation. The setup window and the
    /// Today screen's "Finish setup" entry both read this, so they agree on
    /// what is still missing. Reads status only — nothing is requested here.
    @MainActor static func current(language: TranscriptionLanguagePreference = AppPreferences.transcriptionLanguage) -> SetupReadiness {
        let speechGranted = SFSpeechRecognizer.authorizationStatus() == .authorized
        return SetupReadiness(
            microphoneGranted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            speechGranted: speechGranted,
            localModelAvailable: speechGranted
                ? LocalTranscriptionProvider.firstAvailableRecognizer(language: language.sfSpeechCode)?.1 != nil
                : false,
            engine: AppPreferences.transcriptionEngine,
            cloud: .init(deepgramConfigured: KeychainStore.exists(account: KeychainStore.deepgramTranscriptionAccount),
                         deepgramConsented: AppPreferences.allowCloudAudioTranscription,
                         speechmaticsConfigured: AppPreferences.speechmaticsRegion?.isSupported == true
                             && KeychainStore.exists(account: KeychainStore.speechmaticsTranscriptionAccount),
                         speechmaticsConsented: AppPreferences.allowSpeechmaticsAudioTranscription),
            deepgramVerified: CloudCredentialValidation.savedKeyIsVerified(target: .deepgram),
            speechmaticsVerified: AppPreferences.speechmaticsRegion.map {
                CloudCredentialValidation.savedKeyIsVerified(target: .speechmatics($0))
            } ?? false)
    }
}
