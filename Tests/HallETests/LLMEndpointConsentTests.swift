import Testing
import Foundation
@testable import HallE

/// M18 — the consent checks asked which provider *kind* was selected. The base
/// URL is user-editable for exactly the kinds named "local", so switching
/// OpenAI → "Ollama (local)" kept `https://api.openai.com/v1` and the next call
/// recording POSTed the transcript and attendee names there while Settings
/// still showed cloud transcript processing off.
@Suite("AI endpoint decides consent, not the provider kind")
struct LLMEndpointConsentTests {

    // MARK: - Host test

    @Test func loopbackEndpointsAreOnThisMac() {
        #expect(LLMProviderConfig.isLoopbackEndpoint("http://localhost:11434/v1"))
        #expect(LLMProviderConfig.isLoopbackEndpoint("http://127.0.0.1:1234/v1"))
        #expect(LLMProviderConfig.isLoopbackEndpoint("http://127.1.2.3:1234/v1"))
        #expect(LLMProviderConfig.isLoopbackEndpoint("https://LocalHost:8080/v1"))
        #expect(LLMProviderConfig.isLoopbackEndpoint("http://[::1]:11434/v1"))
        #expect(LLMProviderConfig.isLoopbackEndpoint("http://localhost./v1"))
    }

    @Test func everythingElseCountsAsRemote() {
        #expect(!LLMProviderConfig.isLoopbackEndpoint("https://api.openai.com/v1"))
        // A hostname that merely starts with the word.
        #expect(!LLMProviderConfig.isLoopbackEndpoint("https://localhost.evil.com/v1"))
        // Userinfo, where the real host is after the "@".
        #expect(!LLMProviderConfig.isLoopbackEndpoint("http://localhost@evil.com/v1"))
        // No scheme: "localhost" parses as the scheme and there is no host.
        #expect(!LLMProviderConfig.isLoopbackEndpoint("localhost:11434/v1"))
        #expect(!LLMProviderConfig.isLoopbackEndpoint(""))
        #expect(!LLMProviderConfig.isLoopbackEndpoint("not a url"))
        // Another machine on the LAN is not this Mac, so it needs the consent.
        #expect(!LLMProviderConfig.isLoopbackEndpoint("http://192.168.1.50:11434/v1"))
        // A non-HTTP scheme never reaches these adapters.
        #expect(!LLMProviderConfig.isLoopbackEndpoint("file://localhost/v1"))
    }

    // MARK: - Consent

    @Test func switchingToOllamaWithACloudURLStillNeedsCloudConsent() {
        var config = LLMProviderConfig()
        config.useAI = true
        config.kind = .ollama
        config.baseURL = "https://api.openai.com/v1"
        config.allowCloudTranscriptProcessing = false

        #expect(config.effectiveBaseURL == "https://api.openai.com/v1")
        #expect(!config.staysOnThisMac)
        #expect(!config.allowsSensitiveTranscriptContent)

        config.allowCloudTranscriptProcessing = true
        #expect(config.allowsSensitiveTranscriptContent)
    }

    @Test func aRealLocalProviderNeedsNoCloudConsent() {
        var config = LLMProviderConfig()
        config.useAI = true
        config.kind = .ollama
        config.baseURL = ""
        config.allowCloudTranscriptProcessing = false
        // An empty base URL resolves to the kind's own default, exactly as the
        // adapters resolve it when they build the request.
        #expect(config.effectiveBaseURL == ProviderKind.ollama.defaultBaseURL)
        #expect(config.staysOnThisMac)
        #expect(config.allowsSensitiveTranscriptContent)
    }

    @Test func aCloudProviderPointedAtLoopbackIsJudgedByItsHost() {
        var config = LLMProviderConfig()
        config.kind = .custom
        config.baseURL = "http://127.0.0.1:8080/v1"
        #expect(config.staysOnThisMac)

        config.kind = .openAI
        #expect(config.staysOnThisMac, "the host is what the request uses, whatever the kind is called")
    }

    @Test func cloudKindsWithoutConsentRejectSensitiveContent() {
        for kind in [ProviderKind.openAI, .openRouter, .anthropic, .gemini] {
            var config = LLMProviderConfig()
            config.kind = kind
            config.baseURL = kind.defaultBaseURL
            config.allowCloudTranscriptProcessing = false
            #expect(!config.allowsSensitiveTranscriptContent, "\(kind.rawValue)")
        }
    }

    // MARK: - The settings handler

    @Test func changingProviderAlwaysAdoptsTheNewEndpoint() {
        var config = LLMProviderConfig()
        config.kind = .openAI
        config.baseURL = ProviderKind.openAI.defaultBaseURL
        config.model = "gpt-4o-mini"

        config.applyKindChange(to: .ollama)
        #expect(config.kind == .ollama)
        #expect(config.baseURL == ProviderKind.ollama.defaultBaseURL,
                "the previous provider's endpoint must not survive the switch")
        #expect(config.staysOnThisMac)

        config.applyKindChange(to: .openAI)
        #expect(config.baseURL == ProviderKind.openAI.defaultBaseURL)
        #expect(!config.staysOnThisMac)
    }

    @Test func changingProviderFillsAnEmptyModelAndKeepsAChosenOne() {
        var config = LLMProviderConfig()
        config.applyKindChange(to: .ollama)
        #expect(config.model == ProviderKind.ollama.defaultModel)

        config.model = "mistral"
        config.applyKindChange(to: .lmStudio)
        #expect(config.model == "mistral")
    }

    @Test func baseURLValidationRejectsMalformedSchemesLikeHttpvs() {
        #expect(!LLMProviderConfig.isValidHTTPURL("httpvs://api.anthropic.com/v1"))
        #expect(!LLMProviderConfig.isValidHTTPURL("ftp://api.anthropic.com/v1"))
        #expect(!LLMProviderConfig.isValidHTTPURL("http://remote.example.com/v1"))
        #expect(!LLMProviderConfig.isValidHTTPURL("not-a-url"))
        #expect(!LLMProviderConfig.isValidHTTPURL(""))
        #expect(LLMProviderConfig.isValidHTTPURL("https://api.anthropic.com/v1"))
        #expect(LLMProviderConfig.isValidHTTPURL("http://localhost:11434/v1"))
        #expect(LLMProviderConfig.isValidHTTPURL("http://127.0.0.1:11434/v1"))

        var customA = LLMProviderConfig(kind: .custom, baseURL: "https://one.example.com/v1")
        let customB = LLMProviderConfig(kind: .custom, baseURL: "https://two.example.com/v1")
        #expect(customA.keychainAccount != customB.keychainAccount)
        customA.baseURL = "https://two.example.com/v2"
        #expect(customA.keychainAccount == customB.keychainAccount)

        var config = LLMProviderConfig()
        config.kind = .custom
        config.baseURL = "httpvs://api.anthropic.com/v1"
        #expect(!config.hasValidHTTPBaseURL)
        config.baseURL = "https://api.anthropic.com/v1"
        #expect(config.hasValidHTTPBaseURL)
    }
}

extension LLMEndpointConsentTests {
    @Test func mismatchedAdapterNeverConnectsOrRedirects() async {
        var config = LLMProviderConfig(kind: .custom, baseURL: ProviderKind.anthropic.defaultBaseURL,
                                       model: "gemini-2.5-flash", useAI: true)
        let original = config
        #expect(LLMProviderFactory.makeForTest(config: config, apiKey: "synthetic") is DisabledLLMProvider)
        let provider = await LLMProviderFactory.makeAsync(config: config)
        #expect(provider is DisabledLLMProvider)
        #expect(config == original)
        config.applyKindChange(to: .anthropic)
        #expect(config.model == ProviderKind.anthropic.defaultModel)
        #expect(!config.allowCloudTranscriptProcessing)
        config.applyKindChange(to: .gemini)
        #expect(config.adapterWarning == nil)
    }

    @Test func analysisHasIndependentStates() {
        let tracker = ImbaBrainAnalysisTracker(fileURL: nil)
        tracker.markInFlight(meetingId: "test")
        #expect(tracker.state(for: "test") == .pending)
        tracker.markFailed(meetingId: "test")
        #expect(tracker.state(for: "test") == .failed)
        #expect(!tracker.isAnalyzed(meetingId: "test"))
        tracker.markAnalyzed(meetingId: "test", assignedProjects: [], pendingCount: 1, needsUserConfirmation: false)
        #expect(tracker.state(for: "test") == .review)
        tracker.markAnalyzed(meetingId: "test", assignedProjects: [], pendingCount: 0, needsUserConfirmation: false)
        #expect(tracker.state(for: "test") == .ready)
    }
}
