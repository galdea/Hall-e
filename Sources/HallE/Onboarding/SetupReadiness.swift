import Foundation

/// Pure first-run policy: one permission must never mark everything ready.
struct SetupReadiness {
    var microphoneGranted: Bool
    var speechGranted: Bool
    var localModelAvailable: Bool
    var engine: TranscriptionEnginePreference
    var cloud: CloudFallbackPolicy.Availability
    var elevenLabsVerified = false
    var deepgramVerified = false
    var speechmaticsVerified = false

    var usesLocalTranscription: Bool {
        switch engine {
        case .sfSpeech: return true
        case .auto: return !cloud.accountCloudAvailable && !cloud.elevenLabsAvailable && !cloud.deepgramAvailable && !cloud.speechmaticsAvailable
        case .elevenlabs, .deepgram, .speechmatics: return false
        }
    }

    var transcriptionReady: Bool {
        switch engine {
        case .sfSpeech: return speechGranted && localModelAvailable
        case .elevenlabs: return cloud.elevenLabsAvailable && elevenLabsVerified
        case .deepgram: return cloud.deepgramAvailable && deepgramVerified
        case .speechmatics: return cloud.speechmaticsAvailable && speechmaticsVerified
        case .auto:
            if cloud.accountCloudAvailable { return true }
            // Match actual provider precedence. A working local model or backup
            // must not hide an unverified primary selected by Automatic.
            if cloud.elevenLabsAvailable { return elevenLabsVerified }
            if cloud.deepgramAvailable { return deepgramVerified }
            if cloud.speechmaticsAvailable { return speechmaticsVerified }
            return speechGranted && localModelAvailable
        }
    }

    var readyToMeet: Bool { microphoneGranted && transcriptionReady }

    /// Setup is two steps. A step stored by an older four-step build resumes at
    /// the last one that still exists rather than off the end.
    static let lastStep = 1
    static func restoredStep(_ stored: Int) -> Int { min(lastStep, max(0, stored)) }
}
