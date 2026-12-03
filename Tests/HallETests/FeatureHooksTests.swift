import Testing
import Foundation
@testable import HallE

/// Recording used to be wired through a no-op until a notes folder was chosen,
/// so every per-meeting Record button and the WhatsApp call item only wrote a
/// log line on a fresh install. These pin the installed implementation and the
/// gating of the note-only actions.
@Suite("Per-meeting feature hooks")
@MainActor
struct FeatureHooksTests {
    private func event() -> UnifiedEvent {
        UnifiedEvent(dedupKey: "ical:UID-501@2000", title: "Weekly sync",
                     startTs: Date(timeIntervalSince1970: 1_800_000_000),
                     endTs: Date(timeIntervalSince1970: 1_800_003_600), isAllDay: false,
                     status: "confirmed", effectiveResponse: "accepted",
                     meetingURL: "https://meet.google.com/x", location: nil, descriptionText: nil,
                     htmlLink: nil, organizerEmail: "ana@example.cl", attendeesJSON: nil,
                     iCalUID: "UID-501", winnerAccountEmail: "gabriel@example.cl",
                     projectId: nil, projectConfidence: 0, sourcesJSON: "[]")
    }

    /// The hooks under test never touch the vault, the keychain, or user
    /// defaults: every collaborator is a closure supplied here.
    private final class RecordingSpy {
        var startedEvents: [UnifiedEvent] = []
        var callRecordings = 0
    }

    private func hooks(vaultAvailable: Bool, preview: Bool = false,
                       spy: RecordingSpy) -> AppFeatureHooks {
        AppFeatureHooks(vaultAvailable: { vaultAvailable },
                        beginRecording: { spy.startedEvents.append($0) },
                        beginCallRecording: { spy.callRecordings += 1 },
                        isPreview: { preview })
    }

    @Test func recordReachesTheRecordingCoordinatorWithNoNotesFolder() {
        let spy = RecordingSpy()
        let hooks = hooks(vaultAvailable: false, spy: spy)

        hooks.startRecording(for: event())
        hooks.startCallRecording()

        #expect(spy.startedEvents.map(\.dedupKey) == ["ical:UID-501@2000"])
        #expect(spy.callRecordings == 1)
        #expect(hooks.canOpenObsidian == false)
    }

    @Test func recordStillReachesTheRecordingCoordinatorWithANotesFolder() {
        let spy = RecordingSpy()
        let hooks = hooks(vaultAvailable: true, spy: spy)

        hooks.startRecording(for: event())
        hooks.startCallRecording()

        #expect(spy.startedEvents.count == 1)
        #expect(spy.callRecordings == 1)
        #expect(hooks.canOpenObsidian)
    }

    /// Preview fixtures must never start a capture or touch the real notes
    /// folder, which the retired no-op used to guarantee by accident: fixture
    /// mode returned before any hooks were installed.
    @Test func previewFixturesStartNoCaptureAndOfferNoNoteActions() {
        let spy = RecordingSpy()
        let hooks = hooks(vaultAvailable: true, preview: true, spy: spy)

        hooks.startRecording(for: event())
        hooks.startCallRecording()

        #expect(spy.startedEvents.isEmpty)
        #expect(spy.callRecordings == 0)
        #expect(hooks.canOpenObsidian == false)
        #expect(MeetingActionAvailability(hooks: hooks) == MeetingActionAvailability(vaultAvailable: false))
    }

    @Test func installedHooksAreTheRealImplementation() {
        #expect(Features.current is AppFeatureHooks)
    }

    @Test func noteActionsAreHiddenWithoutAVault() {
        let withoutVault = MeetingActionAvailability(vaultAvailable: false)
        #expect(!withoutVault.canPrepareNote)
        #expect(!withoutVault.canOpenProjectNote)

        let withVault = MeetingActionAvailability(vaultAvailable: true)
        #expect(withVault.canPrepareNote)
        #expect(withVault.canOpenProjectNote)
    }

    @Test func availabilityFollowsTheHooksVaultState() {
        let spy = RecordingSpy()
        #expect(MeetingActionAvailability(hooks: hooks(vaultAvailable: false, spy: spy))
                == MeetingActionAvailability(vaultAvailable: false))
        #expect(MeetingActionAvailability(hooks: hooks(vaultAvailable: true, spy: spy))
                == MeetingActionAvailability(vaultAvailable: true))
    }
}
