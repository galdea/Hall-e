import Testing
import Foundation
@testable import HallE

private struct TempFolderDiscardPort: EmptyRecordingDiscardPort {
    let trashRoot: URL

    func discard(sessionDirectory: URL, noteURL: URL?) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        if fm.fileExists(atPath: sessionDirectory.path) {
            let dest = trashRoot.appendingPathComponent(sessionDirectory.lastPathComponent)
            try fm.moveItem(at: sessionDirectory, to: dest)
        }
        if let noteURL, fm.fileExists(atPath: noteURL.path) {
            let dest = trashRoot.appendingPathComponent(noteURL.lastPathComponent)
            try fm.moveItem(at: noteURL, to: dest)
        }
    }
}

@Suite("Empty recording guard")
struct EmptyRecordingGuardTests {
    private static func makeEvent(title: String = "WhatsApp call") -> UnifiedEvent {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        return UnifiedEvent(
            dedupKey: "test-\(UUID().uuidString)",
            title: title,
            startTs: now,
            endTs: now.addingTimeInterval(1800),
            isAllDay: false,
            status: "confirmed",
            effectiveResponse: nil,
            meetingURL: nil,
            location: nil,
            descriptionText: nil,
            htmlLink: nil,
            organizerEmail: nil,
            attendeesJSON: "[]",
            iCalUID: nil,
            winnerAccountEmail: "test@example.com",
            projectId: nil,
            projectConfidence: nil,
            sourcesJSON: "[]"
        )
    }

    private static func makeSession(
        status: TranscriptStatus = .completed,
        speechSeconds: Double? = nil,
        durationSeconds: Double? = nil,
        notePath: String? = nil
    ) -> RecordingSession {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var session = RecordingSession(event: makeEvent(), notePath: notePath, sourceKind: .whatsAppCall, startedAt: start)
        session.transcriptStatus = status
        session.detectedSpeechSeconds = speechSeconds
        session.recordingDurationSeconds = durationSeconds
        if let durationSeconds {
            session.endedAt = start.addingTimeInterval(durationSeconds)
        }
        return session
    }

    private static func makeTranscript(sessionID: UUID, text: String, status: TranscriptStatus = .completed) -> Transcript {
        let segments = text.isEmpty ? [] : [
            TranscriptSegment(start: 0, duration: 5, text: text, track: "mic")
        ]
        return Transcript(
            sessionID: sessionID,
            localeUsed: "es-CL",
            segments: segments,
            status: status,
            source: "elevenlabs"
        )
    }

    // (1) (ringing) 0 words, 0s speech, 18s -> .discardEmpty
    @Test func ringingOnlyShortCallIsDiscarded() {
        let session = Self.makeSession(speechSeconds: 0, durationSeconds: 18)
        let transcript = Self.makeTranscript(sessionID: session.id, text: "(ringing) [silencio] {beep}")
        #expect(EmptyRecordingGuard.spokenWordCount(in: transcript) == 0)
        let verdict = EmptyRecordingGuard.evaluate(
            session: session, transcript: transcript, hasUserNotes: false, hasScreenClips: false
        )
        guard case .discardEmpty = verdict else {
            Issue.record("Expected .discardEmpty, got \(verdict)")
            return
        }
    }

    // (2) "Aló?" 1 word, 1.5s speech, 22s -> .discardEmpty
    @Test func singleWordMinimalSpeechShortCallIsDiscarded() {
        let session = Self.makeSession(speechSeconds: 1.5, durationSeconds: 22)
        let transcript = Self.makeTranscript(sessionID: session.id, text: "Aló?")
        #expect(EmptyRecordingGuard.spokenWordCount(in: transcript) == 1)
        let verdict = EmptyRecordingGuard.evaluate(
            session: session, transcript: transcript, hasUserNotes: false, hasScreenClips: false
        )
        guard case .discardEmpty = verdict else {
            Issue.record("Expected .discardEmpty, got \(verdict)")
            return
        }
    }

    // (3) Real voice note 12 words -> .keep
    @Test func realVoiceNoteTwelveWordsIsKept() {
        let session = Self.makeSession(speechSeconds: 8, durationSeconds: 15)
        let transcript = Self.makeTranscript(
            sessionID: session.id,
            text: "Recordatorio importante para mañana revisar el presupuesto trimestral con el equipo comercial."
        )
        #expect(EmptyRecordingGuard.spokenWordCount(in: transcript) == 12)
        let verdict = EmptyRecordingGuard.evaluate(
            session: session, transcript: transcript, hasUserNotes: false, hasScreenClips: false
        )
        #expect(verdict == .keep)
    }

    // (4) 45 min meeting with 800s speech and 0 words -> .suspectedTranscriptionFailure
    @Test func longMeetingWithSpeechAndEmptyTranscriptTriggersSafetyLock() {
        let session = Self.makeSession(speechSeconds: 800, durationSeconds: 45 * 60)
        let transcript = Self.makeTranscript(sessionID: session.id, text: "")
        let verdict = EmptyRecordingGuard.evaluate(
            session: session, transcript: transcript, hasUserNotes: false, hasScreenClips: false
        )
        guard case .suspectedTranscriptionFailure = verdict else {
            Issue.record("Expected .suspectedTranscriptionFailure, got \(verdict)")
            return
        }
    }

    // (5) 60s recording with 12s speech and 0 words -> .suspectedTranscriptionFailure
    @Test func sixtySecondRecordingWithTwelveSecondsSpeechTriggersSafetyLock() {
        let session = Self.makeSession(speechSeconds: 12, durationSeconds: 60)
        let transcript = Self.makeTranscript(sessionID: session.id, text: "(música)")
        let verdict = EmptyRecordingGuard.evaluate(
            session: session, transcript: transcript, hasUserNotes: false, hasScreenClips: false
        )
        guard case .suspectedTranscriptionFailure = verdict else {
            Issue.record("Expected .suspectedTranscriptionFailure, got \(verdict)")
            return
        }
    }

    // (6) Empty recording with user notes or screen clips -> .keep
    @Test func emptyRecordingWithUserNotesOrScreenClipsIsKept() {
        let session = Self.makeSession(speechSeconds: 0, durationSeconds: 18)
        let transcript = Self.makeTranscript(sessionID: session.id, text: "(ringing)")
        #expect(EmptyRecordingGuard.evaluate(
            session: session, transcript: transcript, hasUserNotes: true, hasScreenClips: false
        ) == .keep)
        #expect(EmptyRecordingGuard.evaluate(
            session: session, transcript: transcript, hasUserNotes: false, hasScreenClips: true
        ) == .keep)
    }

    // (7) transcriptStatus == .failed -> .keep
    @Test func failedTranscriptStatusIsAlwaysKept() {
        let session = Self.makeSession(status: .failed, speechSeconds: 0, durationSeconds: 12)
        let transcript = Self.makeTranscript(sessionID: session.id, text: "", status: .failed)
        #expect(EmptyRecordingGuard.evaluate(
            session: session, transcript: transcript, hasUserNotes: false, hasScreenClips: false
        ) == .keep)
    }

    @Test func sessionWithoutLiveVADRequiresZeroWordsAndUnderNinetySecondsToDiscard() {
        let emptyShort = Self.makeSession(speechSeconds: nil, durationSeconds: 30)
        let zeroWords = Self.makeTranscript(sessionID: emptyShort.id, text: "(ringing)")
        guard case .discardEmpty = EmptyRecordingGuard.evaluate(
            session: emptyShort, transcript: zeroWords, hasUserNotes: false, hasScreenClips: false
        ) else {
            Issue.record("Expected .discardEmpty for 0 words, nil VAD, 30s")
            return
        }

        let oneWord = Self.makeTranscript(sessionID: emptyShort.id, text: "Aló?")
        #expect(EmptyRecordingGuard.evaluate(
            session: emptyShort, transcript: oneWord, hasUserNotes: false, hasScreenClips: false
        ) == .keep)

        let longNoVAD = Self.makeSession(speechSeconds: nil, durationSeconds: 200)
        guard case .suspectedTranscriptionFailure = EmptyRecordingGuard.evaluate(
            session: longNoVAD, transcript: zeroWords, hasUserNotes: false, hasScreenClips: false
        ) else {
            Issue.record("Expected .suspectedTranscriptionFailure for 200s nil VAD")
            return
        }
    }

    @Test func backwardCompatibleDecodingWithoutAcousticFields() throws {
        let session = Self.makeSession(speechSeconds: 10, durationSeconds: 42)
        let encoded = try JSONEncoder().encode(session)
        var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        json.removeValue(forKey: "detectedSpeechSeconds")
        json.removeValue(forKey: "recordingDurationSeconds")
        let legacyData = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(RecordingSession.self, from: legacyData)
        #expect(decoded.detectedSpeechSeconds == nil)
        #expect(decoded.recordingDurationSeconds == nil)
    }

    // (8) Integration test: discard moves session + empty note out of recordingsRoot into discard destination
    @MainActor @Test func integrationDiscardRemovesEmptySessionFromRecordingsRoot() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmptyRecordingGuardTests-\(UUID().uuidString)")
        let recordingsRoot = tempBase.appendingPathComponent("Recordings")
        let vaultRoot = tempBase.appendingPathComponent("Vault")
        let trashRoot = tempBase.appendingPathComponent("Trash")
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let noteRelPath = "Inbox/2026-12-15 - WhatsApp call.md"
        let noteURL = vaultRoot.appendingPathComponent(noteRelPath)
        try FileManager.default.createDirectory(at: noteURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let blankTemplate = """
        ---
        type: call
        date: 2026-12-15
        ---

        # WhatsApp call

        ## Context
        - Project:
        - Source: WhatsApp call

        ## Transcript
        <!-- hall-e:transcript:start -->
        <!-- transcript goes here -->
        <!-- hall-e:transcript:end -->
        """
        try blankTemplate.write(to: noteURL, atomically: true, encoding: .utf8)
        #expect(!EmptyRecordingGuard.noteHasUserContent(blankTemplate))

        let session = Self.makeSession(speechSeconds: 0, durationSeconds: 18, notePath: noteRelPath)
        try session.persist(in: recordingsRoot)
        try Data("fake-audio".utf8).write(to: session.micURL(in: recordingsRoot))

        let transcript = Self.makeTranscript(sessionID: session.id, text: "(ringing)")
        let port = TempFolderDiscardPort(trashRoot: trashRoot)

        let result = RecordingCoordinator.applyEmptyRecordingGuardAndPrune(
            session: session,
            transcript: transcript,
            syncConfirmed: true,
            recordingsRoot: recordingsRoot,
            vaultRoot: vaultRoot,
            discardPort: port
        )

        #expect(result == nil)
        #expect(!FileManager.default.fileExists(atPath: session.folderURL(in: recordingsRoot).path))
        #expect(!FileManager.default.fileExists(atPath: noteURL.path))
        #expect(FileManager.default.fileExists(
            atPath: trashRoot.appendingPathComponent(session.folderURL(in: recordingsRoot).lastPathComponent).path
        ))
        #expect(FileManager.default.fileExists(
            atPath: trashRoot.appendingPathComponent(noteURL.lastPathComponent).path
        ))
    }

    @MainActor @Test func integrationSuspectedFailurePreservesAudioAndMarksRetryableFailed() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmptyRecordingGuardSuspected-\(UUID().uuidString)")
        let recordingsRoot = tempBase.appendingPathComponent("Recordings")
        let trashRoot = tempBase.appendingPathComponent("Trash")
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let session = Self.makeSession(speechSeconds: 45, durationSeconds: 120)
        try session.persist(in: recordingsRoot)
        let micURL = session.micURL(in: recordingsRoot)
        try Data(repeating: 0xAB, count: 2048).write(to: micURL)

        let transcript = Self.makeTranscript(sessionID: session.id, text: "")
        let port = TempFolderDiscardPort(trashRoot: trashRoot)

        let result = RecordingCoordinator.applyEmptyRecordingGuardAndPrune(
            session: session,
            transcript: transcript,
            syncConfirmed: true,
            recordingsRoot: recordingsRoot,
            vaultRoot: nil,
            discardPort: port
        )

        #expect(result == nil)
        // Audio MUST NOT be deleted or pruned.
        #expect(FileManager.default.fileExists(atPath: micURL.path))
        #expect(!FileManager.default.fileExists(atPath: trashRoot.path))

        let reloaded = try JSONDecoder().decode(
            RecordingSession.self,
            from: Data(contentsOf: session.folderURL(in: recordingsRoot).appendingPathComponent("session.json"))
        )
        #expect(reloaded.transcriptStatus == .failed)
        #expect(reloaded.transcriptionJob?.status == .retryableFailed)
        #expect(reloaded.transcriptionJob?.lastError == EmptyRecordingGuard.suspectedFailureMessage)
        #expect(reloaded.audioPrunedAt == nil)
    }

    // MARK: - Opus audit (classifier-first speech telemetry, ghost-free discard)

    @Test func speechMeterIgnoresLoudRingWhenClassifierSaysNotSpeech() {
        var meter = SpeechActivityMeter()
        // 3 s classifier warm-up (unknown) while the WhatsApp ring is loud on both tracks.
        for _ in 0..<3 {
            meter.observe(micClassified: nil, micPowerDB: -30, systemClassified: nil, systemPowerDB: -12)
        }
        // 12 s of ringing the classifier knows is not speech.
        for _ in 0..<12 {
            meter.observe(micClassified: false, micPowerDB: -30, systemClassified: false, systemPowerDB: -12)
        }
        #expect(meter.detectedSpeechSeconds == 0)
        let session = Self.makeSession(speechSeconds: meter.detectedSpeechSeconds, durationSeconds: 15)
        let verdict = EmptyRecordingGuard.evaluate(
            session: session,
            transcript: Self.makeTranscript(sessionID: session.id, text: "[phone beeping]"),
            hasUserNotes: false,
            hasScreenClips: false
        )
        guard case .discardEmpty = verdict else {
            Issue.record("Expected discardEmpty for a missed-call ring, got \(verdict)")
            return
        }
    }

    @Test func speechMeterCountsClassifiedVoiceOnEitherTrack() {
        var meter = SpeechActivityMeter()
        for _ in 0..<4 { meter.observe(micClassified: true, micPowerDB: -50, systemClassified: false, systemPowerDB: -60) }
        for _ in 0..<3 { meter.observe(micClassified: false, micPowerDB: -60, systemClassified: true, systemPowerDB: -20) }
        #expect(meter.detectedSpeechSeconds == 7)
    }

    @Test func speechMeterFallsBackToLevelOnlyWhenClassifierNeverReports() {
        var meter = SpeechActivityMeter()
        for _ in 0..<6 { meter.observe(micClassified: nil, micPowerDB: -30) }
        meter.observe(micClassified: nil, micPowerDB: -70)
        meter.observe(micClassified: nil, micPowerDB: -.infinity)
        #expect(meter.detectedSpeechSeconds == 6)

        // System classifier unavailable, mic classifier working: loud system audio still counts.
        var mixed = SpeechActivityMeter()
        for _ in 0..<6 { mixed.observe(micClassified: false, micPowerDB: -60, systemClassified: nil, systemPowerDB: -20) }
        #expect(mixed.detectedSpeechSeconds == 6)
    }

    @Test func noteWithGeneratedLinksIsTemplateButUserWikilinkIsContent() {
        let template = """
        # Call

        ## Context
        - Project: Demo

        ## Links
        <!-- hall-e:links:start -->
        - [[Projects/Demo]]
        <!-- hall-e:links:end -->
        """
        #expect(!EmptyRecordingGuard.noteHasUserContent(template))
        let withUserLink = template + "\n\n## Pre-meeting notes\n- [[Pricing idea]]\n"
        #expect(EmptyRecordingGuard.noteHasUserContent(withUserLink))
    }

    private struct FailingDiscardPort: EmptyRecordingDiscardPort {
        struct Failure: Error {}
        func discard(sessionDirectory: URL, noteURL: URL?) throws { throw Failure() }
    }

    @MainActor @Test func failedDiscardKeepsSessionWithoutPruningAudio() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmptyRecordingGuardFailedDiscard-\(UUID().uuidString)")
        let recordingsRoot = tempBase.appendingPathComponent("Recordings")
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let session = Self.makeSession(speechSeconds: 0, durationSeconds: 12)
        try session.persist(in: recordingsRoot)
        let micURL = session.micURL(in: recordingsRoot)
        try Data(repeating: 0xCD, count: 1024).write(to: micURL)

        let result = RecordingCoordinator.applyEmptyRecordingGuardAndPrune(
            session: session,
            transcript: Self.makeTranscript(sessionID: session.id, text: "(ringing)"),
            syncConfirmed: true,
            recordingsRoot: recordingsRoot,
            vaultRoot: nil,
            discardPort: FailingDiscardPort()
        )

        #expect(result?.session.id == session.id)
        #expect(FileManager.default.fileExists(atPath: micURL.path))
        #expect(result?.session.audioPrunedAt == nil)
    }
}
