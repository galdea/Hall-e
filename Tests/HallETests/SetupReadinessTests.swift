import Testing
@testable import HallE

@Suite struct SetupReadinessTests {
    @Test func freshInstallNeedsNoCloudAccount() {
        let readiness = SetupReadiness(microphoneGranted: true, speechGranted: true,
                                       localModelAvailable: true, engine: .auto, cloud: .init())
        #expect(readiness.usesLocalTranscription)
        #expect(readiness.readyToMeet)
    }
    @Test func permissionAloneDoesNotGuaranteeLocalModel() {
        let readiness = SetupReadiness(microphoneGranted: true, speechGranted: true,
                                       localModelAvailable: false, engine: .auto, cloud: .init())
        #expect(!readiness.transcriptionReady)
        #expect(!readiness.readyToMeet)
    }
    @Test func explicitCloudChoiceIsPreserved() {
        let readiness = SetupReadiness(microphoneGranted: true, speechGranted: true,
                                       localModelAvailable: true, engine: .deepgram, cloud: .init())
        #expect(!readiness.usesLocalTranscription)
        #expect(!readiness.transcriptionReady)
    }
    @Test func cloudKeyWithoutConsentIsNotReady() {
        let readiness = SetupReadiness(microphoneGranted: true, speechGranted: false,
                                       localModelAvailable: true, engine: .auto,
                                       cloud: .init(deepgramConfigured: true, deepgramConsented: false))
        #expect(!readiness.transcriptionReady)
    }
    @Test func cloudUsersDoNotNeedSpeechPermission() {
        let readiness = SetupReadiness(microphoneGranted: true, speechGranted: false,
                                       localModelAvailable: false, engine: .auto,
                                       cloud: .init(deepgramConfigured: true, deepgramConsented: true),
                                       deepgramVerified: true)
        #expect(readiness.readyToMeet)
        #expect(!readiness.usesLocalTranscription)
    }
    @Test func completionStillRequiresMicrophone() {
        let readiness = SetupReadiness(microphoneGranted: false, speechGranted: true,
                                       localModelAvailable: true, engine: .sfSpeech, cloud: .init())
        #expect(readiness.transcriptionReady)
        #expect(!readiness.readyToMeet)
    }
    @Test func resumedStepsAreClamped() {
        #expect(SetupReadiness.restoredStep(-2) == 0)
        #expect(SetupReadiness.restoredStep(1) == 1)
        // Steps stored by the older four-step setup must land on a step that
        // still exists, not off the end.
        #expect(SetupReadiness.restoredStep(2) == 1)
        #expect(SetupReadiness.restoredStep(3) == 1)
        #expect(SetupReadiness.restoredStep(99) == 1)
    }

    @Test func savedButUntestedKeyCannotFinishOnboarding() {
        let readiness = SetupReadiness(microphoneGranted: true, speechGranted: true,
                                       localModelAvailable: true, engine: .deepgram,
                                       cloud: .init(deepgramConfigured: true, deepgramConsented: true))
        #expect(!readiness.readyToMeet)
    }

    @Test func automaticDoesNotHideUntestedPrimaryBehindVerifiedBackupOrLocalSpeech() {
        var readiness = SetupReadiness(microphoneGranted: true, speechGranted: true,
                                       localModelAvailable: true, engine: .auto,
                                       cloud: .init(deepgramConfigured: true, deepgramConsented: true,
                                                    speechmaticsConfigured: true, speechmaticsConsented: true),
                                       speechmaticsVerified: true)
        #expect(!readiness.readyToMeet)
        readiness.deepgramVerified = true
        #expect(readiness.readyToMeet)
        readiness.cloud.deepgramConsented = false
        #expect(readiness.readyToMeet)
        #expect(!readiness.usesLocalTranscription)
    }

    @Test func speechmaticsNeedsBothVerificationAndRegionConsent() {
        var readiness = SetupReadiness(microphoneGranted: true, speechGranted: false,
                                       localModelAvailable: false, engine: .speechmatics,
                                       cloud: .init(speechmaticsConfigured: true, speechmaticsConsented: true))
        #expect(!readiness.readyToMeet)
        readiness.speechmaticsVerified = true
        #expect(readiness.readyToMeet)
        readiness.cloud.speechmaticsConsented = false
        #expect(!readiness.readyToMeet)
    }
}
