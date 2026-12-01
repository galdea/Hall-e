import Foundation

/// A recording started on this Mac without a calendar event becomes a meeting at
/// the moment it starts (ADR 0009 §9). The meeting is a `LocalCaptureEvent` with
/// a manual identity rather than a call identity, so it reuses the agenda,
/// note and project machinery a browser-call capture already uses; nothing here
/// introduces a second "recording without a meeting" concept.
///
/// Everything in this enum is a pure function of its inputs: the recording path
/// and the name panel only arrange the order of the calls.
enum AdHocMeeting {
    /// Namespace for the `identityKey` of a meeting this Mac created ad hoc. It
    /// can never collide with a `CallIdentity.key`, whose prefix is a
    /// `CallProvider` raw value, and it is the local mark of "this device
    /// created this meeting" that ADR 0009 §10 relies on for deletion scope.
    static let identityPrefix = "manual:"
    static let provider = "manual"

    /// The placeholder end. `PUT meetings` requires `end > start`, and the
    /// `LocalCaptureEvent` convention is one hour.
    static let placeholderDuration: TimeInterval = 60 * 60
    /// The floor the real end is clamped to at Stop, so a very short capture
    /// still leaves `end > start`.
    static let minimumDuration: TimeInterval = 60
    /// A typed name is stored, like a calendar title, at a sane length.
    static let maximumTitleLength = 180

    static func identityKey(id: String) -> String { identityPrefix + id }

    static func isAdHoc(identityKey: String) -> Bool { identityKey.hasPrefix(identityPrefix) }

    /// `Grabación — 2 dic, 14:30` / `Recording — 2 Dec, 14:30`, in the language
    /// the rest of the interface is using. `HalleDate` is deliberately POSIX, so
    /// its month would always be English; this formats with the user's locale.
    static func placeholderTitle(at date: Date, spanish: Bool = PublicUICopy.isSpanish,
                                 timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: spanish ? "es_ES" : "en_US")
        formatter.timeZone = timeZone
        formatter.dateFormat = "d MMM"
        let day = formatter.string(from: date)
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: date)
        return (spanish ? "Grabación — " : "Recording — ") + "\(day), \(time)"
    }

    static func placeholderEnd(start: Date) -> Date { start.addingTimeInterval(placeholderDuration) }

    /// The placeholder hour is replaced at Stop by the real end, never less than
    /// a minute after the start.
    static func finalEnd(start: Date, stoppedAt: Date) -> Date {
        max(stoppedAt, start.addingTimeInterval(minimumDuration))
    }

    /// What the name panel actually typed, or nil for skip. Whitespace, an empty
    /// field and the untouched placeholder all mean "keep the placeholder".
    static func typedName(_ raw: String?, placeholder: String) -> String? {
        guard let cleaned = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleaned.isEmpty, cleaned != placeholder else { return nil }
        return String(cleaned.prefix(maximumTitleLength))
    }

    /// The event the capture itself records against. Its end equals its start
    /// so the placeholder hour never becomes a scheduled hard stop for a
    /// recording that has no planned end (`RecordingSession.init` turns a future
    /// `endTs` into `scheduledEndAt`, which `stopRecordingAtScheduledEnd` acts
    /// on). The persisted row keeps the ADR's start + 60 minutes.
    static func recordingEvent(for event: LocalCaptureEvent,
                               accountEmail: String? = AppPreferences.primaryAccountEmail) -> UnifiedEvent {
        var unified = event.unifiedEvent
        unified.endTs = unified.startTs
        // The note's `source_account` was filled from here before ad hoc
        // meetings existed; keep writing it.
        unified.winnerAccountEmail = accountEmail ?? ""
        return unified
    }

    /// Applies a rename to a session in memory. The dedup key never changes, so
    /// the note (found by `hall_e_event_id`) and the project assignment (keyed
    /// by dedup key) stay attached to the same meeting.
    static func renamed(session: RecordingSession, to title: String) -> RecordingSession {
        var renamed = session
        renamed.eventTitle = title
        renamed.eventSnapshot?.title = title
        return renamed
    }

    struct StartOutcome {
        var meeting: LocalCaptureEvent
        var sessionID: UUID?
        var persisted: Bool
        var askedForName: Bool
    }

    /// The ordering ADR 0009 §9 requires, kept in one place so it can be
    /// exercised without a microphone:
    ///
    /// 1. the meeting exists, as a value stamped with the start moment, before
    ///    anything else — the capture therefore records against its real id;
    /// 2. the capture starts; a failure leaves no meeting behind;
    /// 3. the row is written, and a write failure is reported but never stops
    ///    the capture that is already running;
    /// 4. only then, and only when nothing was typed up front, the name is
    ///    asked for — after the recording, never before it.
    ///
    /// Main-actor isolated because `askForName` builds a window: the package
    /// builds in Swift 5 language mode, where a `nonisolated` async function
    /// runs off the caller's actor.
    @MainActor
    static func start(enteredName: String?, now: Date = Date(),
                      startCapture: (LocalCaptureEvent, UnifiedEvent) async -> UUID?,
                      persist: (LocalCaptureEvent) async throws -> Void,
                      askForName: (LocalCaptureEvent, String) -> Void,
                      reportPersistFailure: (Error) -> Void = { _ in }) async -> StartOutcome {
        let placeholder = placeholderTitle(at: now)
        let typed = typedName(enteredName, placeholder: placeholder)
        let meeting = LocalCaptureEvent(adHocTitle: typed ?? placeholder, startedAt: now)
        var outcome = StartOutcome(meeting: meeting, sessionID: nil, persisted: false, askedForName: false)

        guard let sessionID = await startCapture(meeting, recordingEvent(for: meeting)) else { return outcome }
        outcome.sessionID = sessionID
        do {
            try await persist(meeting)
            outcome.persisted = true
        } catch {
            reportPersistFailure(error)
        }
        if typed == nil {
            askForName(meeting, placeholder)
            outcome.askedForName = true
        }
        return outcome
    }
}
