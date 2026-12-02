import Foundation
import Testing
@testable import HallE

@Suite struct OnboardingStateTests {
    private func withSuite(_ body: (OnboardingState) throws -> Void) rethrows {
        let suite = "OnboardingStateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(OnboardingState(defaults: defaults))
    }

    @Test func freshSuiteHasNotCompletedOnboarding() {
        withSuite { state in
            #expect(!state.completed)
            #expect(state.step == 0)
            #expect(!state.finishSetupDismissed)
        }
    }

    @Test func closingUnfinishedEndsFirstRunAndKeepsTheResumeStep() {
        withSuite { state in
            state.step = 1
            // "Explore first", or the red close button.
            state.windowClosed(finished: false)
            #expect(state.completed)
            #expect(state.step == 1)
        }
    }

    @Test func finishingClearsTheResumeStep() {
        withSuite { state in
            state.step = 1
            state.windowClosed(finished: true)
            #expect(state.completed)
            #expect(state.step == 0)
        }
    }

    @Test func onboardingNeverReappearsAfterAnEarlyClose() {
        withSuite { state in
            state.windowClosed(finished: false)
            #expect(OnboardingState.launchPresentation(onboardingCompleted: state.completed) == .menuBarOnly)
        }
    }

    @Test func onlyTheFirstEverLaunchOpensAWindow() {
        #expect(OnboardingState.launchPresentation(onboardingCompleted: false) == .onboarding)
        #expect(OnboardingState.launchPresentation(onboardingCompleted: true) == .menuBarOnly)
    }

    @Test func finishSetupIsOfferedOnlyWhileSomethingIsMissing() {
        #expect(OnboardingState.showsFinishSetup(readyToMeet: false, dismissed: false))
        #expect(!OnboardingState.showsFinishSetup(readyToMeet: true, dismissed: false))
        #expect(!OnboardingState.showsFinishSetup(readyToMeet: false, dismissed: true))
        #expect(!OnboardingState.showsFinishSetup(readyToMeet: true, dismissed: true))
    }

    @Test func dismissingTheFinishSetupOfferIsRemembered() {
        withSuite { state in
            #expect(OnboardingState.showsFinishSetup(readyToMeet: false, dismissed: state.finishSetupDismissed))
            state.finishSetupDismissed = true
            #expect(!OnboardingState.showsFinishSetup(readyToMeet: false, dismissed: state.finishSetupDismissed))
        }
    }

    @Test func storedKeysStayCompatibleWithEarlierBuilds() {
        withSuite { state in
            state.defaults.set(true, forKey: "onboardingCompleted")
            state.defaults.set(2, forKey: "onboardingStep")
            #expect(state.completed)
            #expect(state.step == 2)
            #expect(SetupReadiness.restoredStep(state.step) == 1)
        }
    }
}
