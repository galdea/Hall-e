import Foundation

@main struct SilenceReminderCheck {
    static func main() {
        precondition(MeetingLink.safeURL("https://meet.google.com/abc-defg-hij") != nil)
        precondition(MeetingLink.safeURL("http://example.test") == nil)
        precondition(MeetingLink.safeURL("https://name:password@example.test") == nil)
        precondition(MeetingLink.safeURL("file:///tmp/test") == nil)
        let start = Date(timeIntervalSince1970: 1000)
        var state = SilenceReminder()
        for second in 0..<20 {
            precondition(!state.observe(at: start.addingTimeInterval(Double(second)), power: -80))
        }
        precondition(state.observe(at: start.addingTimeInterval(20), power: -80))
        for second in 21...60 {
            precondition(!state.observe(at: start.addingTimeInterval(Double(second)), power: -80))
        }
        state.keepRecording()
        for second in 61...80 {
            precondition(!state.observe(at: start.addingTimeInterval(Double(second)), power: -80))
        }
        precondition(!state.observe(at: start.addingTimeInterval(81), power: -20))
        for second in 82..<102 {
            precondition(!state.observe(at: start.addingTimeInterval(Double(second)), power: -80))
        }
        precondition(state.observe(at: start.addingTimeInterval(102), power: -80))
        var interrupted = SilenceReminder()
        for second in 0...19 { _ = interrupted.observe(at: start.addingTimeInterval(Double(second)), power: -80) }
        precondition(!interrupted.observe(at: start.addingTimeInterval(40), power: -80))
        precondition(!interrupted.observe(at: start.addingTimeInterval(41), power: nil))
        print("Silence reminder checks passed")
    }
}
