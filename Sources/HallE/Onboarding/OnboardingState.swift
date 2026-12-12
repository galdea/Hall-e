import Foundation

/// First-run bookkeeping over an injectable `UserDefaults` suite, so the launch
/// and "Finish setup" rules can be exercised without touching the app's own
/// domain. `AppPreferences` forwards to this over `UserDefaults.standard`.
struct OnboardingState {
    enum Key {
        static let completed = "onboardingCompleted"
        static let step = "onboardingStep"
        static let finishSetupDismissed = "onboardingFinishSetupDismissed"
    }

    /// What the app may put on screen by itself when it finishes launching.
    enum LaunchPresentation: Equatable {
        case onboarding
        case menuBarOnly
    }

    let defaults: UserDefaults
    init(defaults: UserDefaults) { self.defaults = defaults }

    /// True once first run is over, by any route out of the setup window.
    var completed: Bool {
        get { defaults.bool(forKey: Key.completed) }
        nonmutating set { defaults.set(newValue, forKey: Key.completed) }
    }

    /// Where to resume the setup window, kept even when first run ended early.
    var step: Int {
        get { defaults.object(forKey: Key.step) as? Int ?? 0 }
        nonmutating set { defaults.set(newValue, forKey: Key.step) }
    }

    /// Set once the user waves off the Today screen's "Finish setup" entry.
    var finishSetupDismissed: Bool {
        get { defaults.bool(forKey: Key.finishSetupDismissed) }
        nonmutating set { defaults.set(newValue, forKey: Key.finishSetupDismissed) }
    }

    /// The setup window closing ends first run whichever way it was closed —
    /// "Explore first" and the red close button included — so onboarding never
    /// reappears at every launch. Only reaching the end clears the resume step.
    func windowClosed(finished: Bool) {
        completed = true
        if finished { step = 0 }
    }

    /// Imba-Context lives in the menu bar. Only the first ever launch opens a window
    /// by itself; afterwards the app starts quietly, whether macOS started it
    /// at login or the user did, and the workspace opens on an explicit reopen
    /// (menu-bar icon, status menu, Dock or Spotlight).
    static func launchPresentation(onboardingCompleted: Bool) -> LaunchPresentation {
        onboardingCompleted ? .menuBarOnly : .onboarding
    }

    /// The Today screen offers to finish setup only while recording or
    /// transcription is still unusable, and never again once dismissed.
    static func showsFinishSetup(readyToMeet: Bool, dismissed: Bool) -> Bool {
        !readyToMeet && !dismissed
    }
}
