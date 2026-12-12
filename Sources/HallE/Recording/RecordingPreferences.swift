import Foundation

extension AppPreferences {
    static var silenceDetectionEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "silenceDetectionEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "silenceDetectionEnabled") }
    }
    static var silenceAutoStopEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "silenceAutoStopEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "silenceAutoStopEnabled") }
    }
    static var recordingSilenceSeconds: Double {
        get { boundedRecordingInterval("recordingSilenceSeconds", range: 5...300) }
        set { UserDefaults.standard.set(newValue.isFinite ? min(300, max(5, newValue)) : 20, forKey: "recordingSilenceSeconds") }
    }
    static var recordingConfirmationSeconds: Double {
        get { boundedRecordingInterval("recordingConfirmationSeconds", range: 5...120) }
        set { UserDefaults.standard.set(newValue.isFinite ? min(120, max(5, newValue)) : 20, forKey: "recordingConfirmationSeconds") }
    }
    /// The audio source the owner last chose **by hand**, so the one-click
    /// start does not silently change what it records from one day to the next.
    ///
    /// Written only from the New Recording window, after a successful start.
    /// Never from `RecordingService.start`, which is also reached by a detected
    /// call with an `.application(…)` source the owner never picked, and never
    /// before the start succeeds. Validated on read, because the app it names
    /// may be closed and Mac audio may be unavailable in this build.
    static var lastMeetingAudioSource: String? {
        get { UserDefaults.standard.string(forKey: "lastMeetingAudioSource") }
        set {
            guard let newValue else {
                UserDefaults.standard.removeObject(forKey: "lastMeetingAudioSource")
                return
            }
            UserDefaults.standard.set(newValue, forKey: "lastMeetingAudioSource")
        }
    }

    private static func boundedRecordingInterval(_ key: String, range: ClosedRange<Double>) -> Double {
        guard let value = UserDefaults.standard.object(forKey: key) as? Double, value.isFinite else { return 20 }
        return min(range.upperBound, max(range.lowerBound, value))
    }
}
