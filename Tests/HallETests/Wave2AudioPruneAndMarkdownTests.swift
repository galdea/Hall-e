import Foundation
import Testing
@testable import HallE

/// Wave-2 regression tests covering:
/// 1. Automatic post-transcription audio pruning (and strict safety invariants
///    so audio is NEVER deleted while pending/uploading/running/failed/empty/unsynced).
/// 2. Zero-click ready `.md` materialization on Mac (both default Transcripts folder
///    and connected Obsidian/Notes folder) for phone-synced and Mac recordings.
/// 3. Honest bilingual macOS UI state for audio-pruned transcribed sessions.
/// 4. GAP-M2 (immediate foreground pull + materialization), GAP-M3 (offline URLError
///    auto-retry classification), and GAP-M4 (cloud `/requeue` on failed retry).
@Suite(.serialized)
struct Wave2AudioPruneAndMarkdownTests {
    private let start = Date(timeIntervalSince1970: 1_784_000_000) // 2026-07-13

    private func tempDir(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeEvent(title: String = "Weekly Sync", projectId: String? = nil) -> UnifiedEvent {
        UnifiedEvent(
            dedupKey: "local:w2-\(UUID().uuidString)",
            title: title,
            startTs: start,
            endTs: start.addingTimeInterval(1_800),
            isAllDay: false,
            status: "confirmed",
            effectiveResponse: nil,
            meetingURL: nil,
            location: nil,
            descriptionText: nil,
            htmlLink: nil,
            organizerEmail: nil,
            attendeesJSON: #"[{"name":"Ana","email":"ana@example.com","isSelf":false,"isOrganizer":true}]"#,
            iCalUID: nil,
            winnerAccountEmail: "owner@example.com",
            projectId: projectId,
            projectConfidence: nil,
            sourcesJSON: "[]"
        )
    }

    private func writeCompletedLocalSession(
        in root: URL,
        title: String = "Revisión de arquitectura",
        folderPath: String = "Atlas/2026-07-13-revision",
        transcriptText: String = "Acordamos eliminar el audio tras transcribir.",
        includeSystemAndPlayback: Bool = true,
        includeScreenClip: Bool = false,
        accountImport: AccountImportSource? = nil
    ) throws -> RecordingSession {
        var session = RecordingSession(
            event: makeEvent(title: title),
            notePath: nil,
            sourceKind: .calendarMeeting,
            startedAt: start
        )
        session.folderPath = folderPath
        session.endedAt = start.addingTimeInterval(1_800)
        session.state = .completed
        session.transcriptStatus = .completed
        var job = TranscriptionJob(status: .completed, completedAt: start.addingTimeInterval(1_850))
        if accountImport != nil {
            job.cloud = CloudTranscriptionJob(
                state: .completed,
                requestFingerprint: "halle-account|m|r",
                estimatedCostUSD: 0,
                requestID: "m",
                retryAfter: nil,
                lastHTTPStatus: 200,
                lastErrorCode: nil,
                updatedAt: start,
                provider: .halleAccount,
                phase: .completed,
                providerJobID: "r"
            )
        }
        session.transcriptionJob = job
        session.accountImport = accountImport
        if includeSystemAndPlayback {
            session.systemAudioFileName = "system.m4a"
            session.playbackFileName = "playback.m4a"
        }

        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("fake-mic-audio-bytes".utf8).write(to: folder.appendingPathComponent("mic.m4a"))
        if includeSystemAndPlayback {
            try Data("fake-system-audio-bytes".utf8).write(to: folder.appendingPathComponent("system.m4a"))
            try Data("fake-playback-mix-bytes".utf8).write(to: folder.appendingPathComponent("playback.m4a"))
        }
        if includeScreenClip {
            let clip = ScreenClip(
                fileName: "screen-01-light.mp4", quality: .light,
                startOffsetSeconds: 12, durationSeconds: 30, bytes: 16,
                surfaceKind: .window, owningAppName: "Keynote"
            )
            session.screenClips = [clip]
            try Data(repeating: 1, count: 16).write(to: folder.appendingPathComponent(clip.fileName))
            try Data("Screen clip notice\n".utf8)
                .write(to: folder.appendingPathComponent(ScreenRecordingArtifacts.sidecarFileName))
        }
        try session.persist(in: root)

        let segments: [TranscriptSegment] = transcriptText.isEmpty
            ? []
            : [TranscriptSegment(start: 0, duration: 5, text: transcriptText, track: "mic", speaker: 0)]
        TranscriptStore.save(
            Transcript(
                sessionID: session.id,
                localeUsed: "es-419",
                segments: segments,
                status: .completed,
                source: accountImport != nil ? "account-service/deepgram" : "sfspeech-on-device"
            ),
            to: session,
            in: root
        )
        return session
    }

    // MARK: - 1. Audio Auto-Pruning & Safety Invariants

    @MainActor @Test func prunesLocalAudioFilesAfterConfirmedStandaloneTranscriptionAndKeepsArtifacts() throws {
        let root = try tempDir("halle-prune-ok")
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try writeCompletedLocalSession(in: root, includeSystemAndPlayback: true, includeScreenClip: true)
        let notesStore = MeetingNotesStore(directory: root.appendingPathComponent("Notes"))
        try notesStore.save("Notas privadas que deben sobrevivir.", sessionID: session.id)
        let insights = MeetingInsights(
            summary: "Resumen permanente.",
            decisions: ["Guardar transcripción para siempre"],
            actionItems: [ActionItem(task: "Revisar entrega", owner: "Ana", due_date: nil)],
            followUps: []
        )
        MeetingInsightsStore.save(insights, to: session, in: root)

        let folder = session.folderURL(in: root)
        let (updated, result) = RecordingAudioPruner.pruneIfEligible(
            session: session,
            in: root,
            syncConfirmed: true
        )

        guard case .pruned(let deleted, let freed) = result else {
            Issue.record("Expected .pruned, got \(result)")
            return
        }
        #expect(Set(deleted) == Set(["mic.m4a", "system.m4a", "playback.m4a"]))
        #expect(freed > 0)

        // All audio files are removed.
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("mic.m4a").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("system.m4a").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("playback.m4a").path))

        // Transcript, metadata, insights, screen clips, and notes remain permanently intact.
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.json").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("session.json").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("insights.json").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("screen-01-light.mp4").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(ScreenRecordingArtifacts.sidecarFileName).path))
        #expect(try notesStore.load(sessionID: session.id) == "Notas privadas que deben sobrevivir.")

        #expect(updated.audioAvailable == false)
        #expect(updated.audioPrunedAt != nil)
        #expect(updated.wasAudioPruned)
        #expect(updated.isTextOnly)
        #expect(!updated.hasPlayableAudio)

        // Transcript still reads and builds full Markdown seamlessly after audio deletion.
        let doc = try #require(TranscriptShareBuilder.document(for: updated, in: root, notes: notesStore))
        #expect(doc.summary == "Resumen permanente.")
        #expect(doc.notes == "Notas privadas que deben sobrevivir.")
        #expect(doc.segments.count == 1)

        // Re-running is idempotent.
        let (_, second) = RecordingAudioPruner.pruneIfEligible(session: updated, in: root, syncConfirmed: true)
        #expect(second == .alreadyPruned)
    }

    @Test func neverDeletesAudioWhilePendingUploadingRunningFailedAmbiguousOrActionRequired() throws {
        let root = try tempDir("halle-prune-guard-states")
        defer { try? FileManager.default.removeItem(at: root) }

        let base = try writeCompletedLocalSession(in: root, includeSystemAndPlayback: false)
        let micPath = base.folderURL(in: root).appendingPathComponent("mic.m4a").path

        // 1. Actively recording flag
        let (_, activeRes) = RecordingAudioPruner.pruneIfEligible(
            session: base, in: root, syncConfirmed: true, isActivelyRecording: true)
        #expect(activeRes == .skipped(.activelyRecording))
        #expect(FileManager.default.fileExists(atPath: micPath))

        // 2. Session not finished
        var recording = base
        recording.state = .recording
        recording.endedAt = nil
        let (_, recRes) = RecordingAudioPruner.pruneIfEligible(session: recording, in: root, syncConfirmed: true)
        #expect(recRes == .skipped(.sessionNotFinished))
        #expect(FileManager.default.fileExists(atPath: micPath))

        // 3. Transcript status not completed
        for status: TranscriptStatus in [.pending, .inProgress, .failed] {
            var s = base
            s.transcriptStatus = status
            let (_, res) = RecordingAudioPruner.pruneIfEligible(session: s, in: root, syncConfirmed: true)
            #expect(res == .skipped(.transcriptStatusNotCompleted))
            #expect(FileManager.default.fileExists(atPath: micPath))
        }

        // 4. Job status not completed (queued, running, retryableFailed, actionRequired, ambiguousBilling, consentBlocked, cancelled)
        for jobStatus: TranscriptionJobStatus in [.queued, .running, .retryableFailed, .actionRequired, .ambiguousBilling, .consentBlocked, .cancelled] {
            var s = base
            s.transcriptionJob?.status = jobStatus
            let (_, res) = RecordingAudioPruner.pruneIfEligible(session: s, in: root, syncConfirmed: true)
            #expect(res == .skipped(.jobNotCompleted))
            #expect(FileManager.default.fileExists(atPath: micPath))
        }

        // 5. Cloud checkpoint still uploading / awaitingResponse / ambiguousBilling
        for cloudState: CloudTranscriptionState in [.queued, .uploading, .awaitingResponse, .retryableFailure, .actionRequired, .ambiguousBilling, .consentBlocked] {
            var s = base
            s.transcriptionJob?.cloud = CloudTranscriptionJob(
                state: cloudState,
                requestFingerprint: "fp",
                estimatedCostUSD: 0,
                requestID: nil,
                retryAfter: nil,
                lastHTTPStatus: nil,
                lastErrorCode: nil,
                updatedAt: start,
                provider: .deepgram
            )
            let (_, res) = RecordingAudioPruner.pruneIfEligible(session: s, in: root, syncConfirmed: true)
            #expect(!res.didPrune)
            #expect(FileManager.default.fileExists(atPath: micPath))
        }
    }

    @Test func neverDeletesAudioWhenTranscriptMissingCorruptOrEmpty() throws {
        let root = try tempDir("halle-prune-guard-transcript")
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try writeCompletedLocalSession(in: root, includeSystemAndPlayback: false)
        let folder = session.folderURL(in: root)
        let micPath = folder.appendingPathComponent("mic.m4a").path
        let transcriptURL = session.transcriptFileURL(in: root)

        // Empty segments
        TranscriptStore.save(
            Transcript(sessionID: session.id, localeUsed: "es", segments: [], status: .completed, source: "sfspeech"),
            to: session, in: root
        )
        let (_, emptyRes) = RecordingAudioPruner.pruneIfEligible(session: session, in: root, syncConfirmed: true)
        #expect(emptyRes == .skipped(.transcriptInvalidOrEmpty))
        #expect(FileManager.default.fileExists(atPath: micPath))

        // Whitespace-only text
        TranscriptStore.save(
            Transcript(sessionID: session.id, localeUsed: "es",
                       segments: [.init(start: 0, duration: 1, text: "   \n  ", track: "mic")],
                       status: .completed, source: "sfspeech"),
            to: session, in: root
        )
        let (_, blankRes) = RecordingAudioPruner.pruneIfEligible(session: session, in: root, syncConfirmed: true)
        #expect(blankRes == .skipped(.transcriptInvalidOrEmpty))
        #expect(FileManager.default.fileExists(atPath: micPath))

        // Wrong sessionID
        TranscriptStore.save(
            Transcript(sessionID: UUID(), localeUsed: "es",
                       segments: [.init(start: 0, duration: 1, text: "Wrong owner", track: "mic")],
                       status: .completed, source: "sfspeech"),
            to: session, in: root
        )
        let (_, mismatchRes) = RecordingAudioPruner.pruneIfEligible(session: session, in: root, syncConfirmed: true)
        #expect(mismatchRes == .skipped(.transcriptInvalidOrEmpty))
        #expect(FileManager.default.fileExists(atPath: micPath))

        // Corrupt JSON
        try Data("{not-valid-json".utf8).write(to: transcriptURL)
        let (_, corruptRes) = RecordingAudioPruner.pruneIfEligible(session: session, in: root, syncConfirmed: true)
        #expect(corruptRes == .skipped(.transcriptInvalidOrEmpty))
        #expect(FileManager.default.fileExists(atPath: micPath))

        // Missing transcript.json
        try FileManager.default.removeItem(at: transcriptURL)
        let (_, missingRes) = RecordingAudioPruner.pruneIfEligible(session: session, in: root, syncConfirmed: true)
        #expect(missingRes == .skipped(.transcriptMissing))
        #expect(FileManager.default.fileExists(atPath: micPath))
    }

    @Test func cloudAccountRecordingRequiresConfirmedSyncBeforeDeletingAudio() throws {
        let root = try tempDir("halle-prune-cloud-sync")
        defer { try? FileManager.default.removeItem(at: root) }

        let accountSource = AccountImportSource(
            accountPartition: "part-1",
            meetingID: UUID().uuidString.lowercased(),
            recordingID: UUID().uuidString.lowercased(),
            provider: "deepgram",
            audioSHA256: String(repeating: "b", count: 64),
            importedAt: start
        )
        let session = try writeCompletedLocalSession(in: root, accountImport: accountSource)
        let micPath = session.folderURL(in: root).appendingPathComponent("mic.m4a").path

        // Without sync confirmation, audio MUST NOT be deleted.
        let (kept, skipped) = RecordingAudioPruner.pruneIfEligible(session: session, in: root, syncConfirmed: false)
        #expect(skipped == .skipped(.syncNotConfirmed))
        #expect(!kept.wasAudioPruned)
        #expect(FileManager.default.fileExists(atPath: micPath))

        // Once sync/delivery is confirmed, audio is pruned while transcript stays.
        let (pruned, result) = RecordingAudioPruner.pruneIfEligible(session: session, in: root, syncConfirmed: true)
        #expect(result.didPrune)
        #expect(pruned.wasAudioPruned)
        #expect(!FileManager.default.fileExists(atPath: micPath))
        #expect(TranscriptStore.load(pruned, in: root)?.plainText.contains("eliminar el audio") == true)
    }

    // MARK: - 2. Zero-Click Ready `.md` Materialization (Mac & Phone Sync)

    @MainActor @Test func materializesToGeneralAndMovesCleanlyOnProjectOrTitleChangeWithoutDuplicates() throws {
        let root = try tempDir("halle-md-mat")
        defer { try? FileManager.default.removeItem(at: root) }
        let recordingsRoot = root.appendingPathComponent("Recordings", isDirectory: true)
        let transcriptsRoot = root.appendingPathComponent("Transcripts", isDirectory: true)
        let vaultRoot = root.appendingPathComponent("ObsidianVault/Imba-Context/Transcripts", isDirectory: true)
        let notesStore = MeetingNotesStore(directory: root.appendingPathComponent("Notes", isDirectory: true))

        var session = try writeCompletedLocalSession(
            in: recordingsRoot,
            title: "Grabación rápida",
            folderPath: "Unclassified/2026-07-13-rapida",
            transcriptText: "Primera versión de la reunión."
        )
        try notesStore.save("Revisar presupuesto el martes.", sessionID: session.id)

        let firstURL = try #require(TranscriptMarkdownMaterializer.materialize(
            session: session,
            in: recordingsRoot,
            transcriptsRoot: transcriptsRoot,
            vaultMirror: .custom(vaultRoot),
            notes: notesStore,
            locale: Locale(identifier: "es_CL"),
            timeZone: TimeZone(identifier: "UTC")!
        ))
        #expect(firstURL.deletingLastPathComponent().lastPathComponent == "General")
        #expect(firstURL.lastPathComponent == "2026-07-14 Grabación rápida.md")
        let firstBody = try String(contentsOf: firstURL, encoding: .utf8)
        #expect(firstBody.contains("# Grabación rápida"))
        #expect(firstBody.contains("Revisar presupuesto el martes."))
        #expect(firstBody.contains("Primera versión de la reunión."))

        // Vault mirror exists with identical content.
        let firstVaultURL = vaultRoot.appendingPathComponent("General/2026-07-14 Grabación rápida.md")
        #expect(FileManager.default.fileExists(atPath: firstVaultURL.path))
        #expect(try String(contentsOf: firstVaultURL, encoding: .utf8) == firstBody)

        // Now rename meeting + assign project "Imba" -> old file moves cleanly with zero duplicates.
        session.eventTitle = "Demo Sprint"
        session.eventSnapshot?.title = "Demo Sprint"
        session.eventSnapshot?.projectId = "Imba"
        try session.persist(in: recordingsRoot)

        let secondURL = try #require(TranscriptMarkdownMaterializer.materialize(
            session: session,
            in: recordingsRoot,
            transcriptsRoot: transcriptsRoot,
            vaultMirror: .custom(vaultRoot),
            notes: notesStore,
            locale: Locale(identifier: "es_CL"),
            timeZone: TimeZone(identifier: "UTC")!
        ))
        #expect(secondURL.deletingLastPathComponent().lastPathComponent == "Imba")
        #expect(secondURL.lastPathComponent == "2026-07-14 Demo Sprint.md")
        #expect(!FileManager.default.fileExists(atPath: firstURL.path))
        #expect(!FileManager.default.fileExists(atPath: firstVaultURL.path))
        #expect(FileManager.default.fileExists(atPath: vaultRoot.appendingPathComponent("Imba/2026-07-14 Demo Sprint.md").path))
    }

    @MainActor @Test func twoMeetingsWithSameDateAndTitleDisambiguateWithoutOverwriting() throws {
        let root = try tempDir("halle-md-collision")
        defer { try? FileManager.default.removeItem(at: root) }
        let recordingsRoot = root.appendingPathComponent("Recordings", isDirectory: true)
        let transcriptsRoot = root.appendingPathComponent("Transcripts", isDirectory: true)

        let s1 = try writeCompletedLocalSession(
            in: recordingsRoot,
            title: "Daily Standup",
            folderPath: "General/s1",
            transcriptText: "Primera reunión del día."
        )
        let s2 = try writeCompletedLocalSession(
            in: recordingsRoot,
            title: "Daily Standup",
            folderPath: "General/s2",
            transcriptText: "Segunda reunión del día."
        )

        let u1 = try #require(TranscriptMarkdownMaterializer.materialize(
            session: s1, in: recordingsRoot, transcriptsRoot: transcriptsRoot, vaultMirror: .none,
            timeZone: TimeZone(identifier: "UTC")!))
        let u2 = try #require(TranscriptMarkdownMaterializer.materialize(
            session: s2, in: recordingsRoot, transcriptsRoot: transcriptsRoot, vaultMirror: .none,
            timeZone: TimeZone(identifier: "UTC")!))

        #expect(u1 != u2)
        #expect(u1.lastPathComponent == "2026-07-14 Daily Standup.md")
        #expect(u2.lastPathComponent == "2026-07-14 Daily Standup (2).md")
        #expect(try String(contentsOf: u1, encoding: .utf8).contains("Primera reunión del día."))
        #expect(try String(contentsOf: u2, encoding: .utf8).contains("Segunda reunión del día."))
    }

    // MARK: - 3. End-to-End Phone Sync -> Ready `.md` & Deferred Delivery Audio Prune

    @MainActor @Test func phoneTranscriptSyncMaterializesMarkdownAndForegroundPollPullsImmediately() async throws {
        let root = try tempDir("halle-phone-sync-md")
        defer { try? FileManager.default.removeItem(at: root) }
        let recordingsRoot = root.appendingPathComponent("Recordings", isDirectory: true)
        let transcriptsRoot = root.appendingPathComponent("Transcripts", isDirectory: true)
        let vaultRoot = root.appendingPathComponent("Vault/Imba-Context/Transcripts", isDirectory: true)
        let cacheRoot = root.appendingPathComponent("Cache", isDirectory: true)
        let photoCache = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)

        let suiteName = "cl.gabriel.hall-e.wave2-test.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suiteName)!
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let origin = URL(string: "https://wave2-phone-sync.test")!
        let userId = "user-wave2"
        let token = "tok-wave2"
        let meetingId = UUID().uuidString.lowercased()
        let recordingId = UUID().uuidString.lowercased()
        let digest = String(repeating: "c", count: 64)
        let transcriptText = "[00:00:01.000–00:00:04.500 · S0] Grabado desde el teléfono y listo en el Mac."

        final class MockBox: @unchecked Sendable {
            let lock = NSLock()
            var hasPhoneMeeting = false
            var version = String(repeating: "1", count: 32)
            var deliveredCalls = 0
        }
        let box = MockBox()

        let session = Wave2StubURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let path = url.path
            if path.hasSuffix("/auth/session") {
                return (200, "application/json", Data(#"{"userId":"user-wave2","email":"owner@example.com","features":{"audioStorage":true,"audioDelivery":true,"lazyTranscripts":true}}"#.utf8))
            }
            if path.hasSuffix("/meetings") {
                let (include, ver) = box.lock.withLock { (box.hasPhoneMeeting, box.version) }
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                if query?.first(where: { $0.name == "since" })?.value == ver {
                    let data = try JSONSerialization.data(withJSONObject: ["unchanged": true, "version": ver])
                    return (200, "application/json", data)
                }
                var meetings: [[String: Any]] = []
                if include {
                    meetings.append([
                        "id": meetingId,
                        "title": "Llamada con cliente",
                        "startAt": AccountMeeting.timestamp(self.start),
                        "endAt": AccountMeeting.timestamp(self.start.addingTimeInterval(900)),
                        "revision": 1,
                        "deleted": false,
                        "recordings": [[
                            "id": recordingId,
                            "status": "completed",
                            "provider": "deepgram",
                            "audioSha256": digest,
                            "transcriptAvailable": true,
                            "transcriptBytes": transcriptText.utf8.count,
                        ]],
                    ])
                }
                let data = try JSONSerialization.data(withJSONObject: ["version": ver, "meetings": meetings])
                return (200, "application/json", data)
            }
            if path.hasSuffix("/recordings/\(recordingId)/transcript") {
                return (200, "text/plain; charset=utf-8", Data(transcriptText.utf8))
            }
            if path.hasSuffix("/recordings/\(recordingId)/delivered") {
                box.lock.withLock { box.deliveredCalls += 1 }
                let data = try JSONSerialization.data(withJSONObject: [
                    "id": recordingId,
                    "meetingId": meetingId,
                    "deliveredAt": Date().timeIntervalSince1970 * 1000,
                ])
                return (200, "application/json", data)
            }
            return (404, "application/json", Data(#"{"error":"not_found"}"#.utf8))
        }

        let library = AccountTranscriptLibrary(
            root: recordingsRoot,
            transcriptsRoot: transcriptsRoot,
            vaultTranscriptsRoot: { vaultRoot }
        )
        let vaultJSON = """
        {"active":{"origin":"\(origin.absoluteString)","credentials":{"userId":"\(userId)","token":"\(token)","expiresAt":\(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),"email":"owner@example.com"}},"revocations":[]}
        """
        prefs.set(true, forKey: "private-agenda-initialized-v1")
        let model = AccountAgendaModel(
            preferences: prefs,
            cacheRoot: { cacheRoot },
            photoCacheDirectory: { photoCache },
            loadVault: { vaultJSON },
            saveVault: { _ in },
            transport: session,
            transcriptLibrary: library
        )

        // Initial sync: empty agenda.
        await model.run { try await model.synchronize(force: true) }
        #expect(RecordingStore.sessions(in: recordingsRoot).isEmpty)

        // Phone finishes recording & cloud transcribes it.
        box.lock.withLock {
            box.hasPhoneMeeting = true
            box.version = String(repeating: "2", count: 32)
        }

        // Foreground fast poll (GAP-M2) sees change and IMMEDIATELY pulls & materializes `.md`!
        await model.automaticRefresh(maintenance: false, foreground: true)

        let sessions = RecordingStore.sessions(in: recordingsRoot)
        #expect(sessions.count == 1)
        #expect(sessions[0].eventTitle == "Llamada con cliente")
        #expect(sessions[0].isTextOnly)
        #expect(box.lock.withLock { box.deliveredCalls } == 1)

        // Ready `.md` exists automatically in BOTH TranscriptsRoot AND connected Vault mirror!
        let readyMD = try #require(TranscriptMarkdownMaterializer.existingURL(
            for: sessions[0], transcriptsRoot: transcriptsRoot))
        #expect(readyMD.pathExtension == "md")
        #expect(readyMD.lastPathComponent.contains("Llamada con cliente"))
        let content = try String(contentsOf: readyMD, encoding: .utf8)
        #expect(content.contains("# Llamada con cliente"))
        #expect(content.contains("Grabado desde el teléfono y listo en el Mac."))

        let vaultMD = try #require(TranscriptMarkdownMaterializer.existingURL(
            for: sessions[0], transcriptsRoot: vaultRoot))
        #expect(try String(contentsOf: vaultMD, encoding: .utf8) == content)
    }

    @MainActor @Test func deferredDeliveryReceiptPrunesMacAudioOnlyAfterPostDeliveredSucceeds() async throws {
        let root = try tempDir("halle-deferred-prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let recordingsRoot = root.appendingPathComponent("Recordings", isDirectory: true)
        let transcriptsRoot = root.appendingPathComponent("Transcripts", isDirectory: true)
        let cacheRoot = root.appendingPathComponent("Cache", isDirectory: true)
        let photoCache = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)

        let suiteName = "cl.gabriel.hall-e.wave2-defer.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suiteName)!
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let origin = URL(string: "https://wave2-defer.test")!
        let userId = "user-defer"
        let token = "tok-defer"
        let partition = AccountCalendarCache.partition(origin, userId)
        let meetingId = UUID().uuidString.lowercased()
        let recordingId = UUID().uuidString.lowercased()
        let digest = String(repeating: "d", count: 64)
        let transcriptText = "[00:00:01.000–00:00:05.000 · S0] Audio se borra solo al confirmar entrega."

        // Seed a Mac recording that was uploaded to cloud and is waiting for its transcript.
        var macSession = RecordingSession(
            event: makeEvent(title: "Sync Mac Cloud"),
            notePath: nil,
            sourceKind: .calendarMeeting,
            startedAt: start
        )
        macSession.folderPath = "Atlas/sync-mac-cloud"
        macSession.endedAt = start.addingTimeInterval(600)
        macSession.state = .completed
        macSession.transcriptStatus = .inProgress
        macSession.captureOwnerPartition = partition
        macSession.playbackFileName = "playback.m4a"
        macSession.accountImport = AccountImportSource(
            accountPartition: partition,
            meetingID: meetingId,
            recordingID: recordingId,
            provider: "deepgram",
            audioSHA256: digest,
            importedAt: start
        )
        let folder = macSession.folderURL(in: recordingsRoot)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let micURL = folder.appendingPathComponent("mic.m4a")
        let playbackURL = folder.appendingPathComponent("playback.m4a")
        try Data("mac-mic-audio".utf8).write(to: micURL)
        try Data("mac-mix-audio".utf8).write(to: playbackURL)
        try macSession.persist(in: recordingsRoot)

        final class DeliveryGate: @unchecked Sendable {
            let lock = NSLock()
            var allowDelivered = false
        }
        let gate = DeliveryGate()

        let session = Wave2StubURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let path = url.path
            if path.hasSuffix("/auth/session") {
                return (200, "application/json", Data(#"{"userId":"user-defer","email":"owner@example.com","features":{"audioStorage":true,"audioDelivery":true,"lazyTranscripts":true}}"#.utf8))
            }
            if path.hasSuffix("/meetings") {
                let data = try JSONSerialization.data(withJSONObject: [
                    "version": String(repeating: "a", count: 32),
                    "meetings": [[
                        "id": meetingId,
                        "title": "Sync Mac Cloud",
                        "startAt": AccountMeeting.timestamp(self.start),
                        "endAt": AccountMeeting.timestamp(self.start.addingTimeInterval(600)),
                        "revision": 1,
                        "deleted": false,
                        "recordings": [[
                            "id": recordingId,
                            "status": "completed",
                            "provider": "deepgram",
                            "audioSha256": digest,
                            "transcriptAvailable": true,
                            "transcriptBytes": transcriptText.utf8.count,
                        ]],
                    ]],
                ])
                return (200, "application/json", data)
            }
            if path.hasSuffix("/recordings/\(recordingId)/transcript") {
                return (200, "text/plain; charset=utf-8", Data(transcriptText.utf8))
            }
            if path.hasSuffix("/recordings/\(recordingId)/delivered") {
                if !gate.lock.withLock({ gate.allowDelivered }) {
                    return (503, "application/json", Data(#"{"error":"temporarily_unavailable"}"#.utf8))
                }
                let data = try JSONSerialization.data(withJSONObject: [
                    "id": recordingId,
                    "meetingId": meetingId,
                    "deliveredAt": Date().timeIntervalSince1970 * 1000,
                ])
                return (200, "application/json", data)
            }
            return (404, "application/json", Data(#"{"error":"not_found"}"#.utf8))
        }

        let library = AccountTranscriptLibrary(root: recordingsRoot, transcriptsRoot: transcriptsRoot)
        let vaultJSON = """
        {"active":{"origin":"\(origin.absoluteString)","credentials":{"userId":"\(userId)","token":"\(token)","expiresAt":\(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),"email":"owner@example.com"}},"revocations":[]}
        """
        prefs.set(true, forKey: "private-agenda-initialized-v1")
        let model = AccountAgendaModel(
            preferences: prefs,
            cacheRoot: { cacheRoot },
            photoCacheDirectory: { photoCache },
            loadVault: { vaultJSON },
            saveVault: { _ in },
            transport: session,
            transcriptLibrary: library
        )

        // Pass 1: transcript arrives, but POST .../delivered fails with 503.
        await model.run { try await model.synchronize(force: true) }
        #expect(TranscriptStore.load(macSession, in: recordingsRoot)?.plainText.contains("confirmar entrega") == true)
        #expect(TranscriptMarkdownMaterializer.existingURL(for: macSession, transcriptsRoot: transcriptsRoot) != nil)
        // CRITICAL SAFETY INVARIANT: audio MUST still be on disk because /delivered failed!
        #expect(FileManager.default.fileExists(atPath: micURL.path))
        #expect(FileManager.default.fileExists(atPath: playbackURL.path))

        // Pass 2: POST .../delivered succeeds -> audio is now pruned, transcript & .md stay!
        gate.lock.withLock { gate.allowDelivered = true }
        await model.run { try await model.synchronize(force: true) }

        #expect(!FileManager.default.fileExists(atPath: micURL.path))
        #expect(!FileManager.default.fileExists(atPath: playbackURL.path))
        let reloaded = try #require(RecordingStore.sessions(in: recordingsRoot).first)
        #expect(reloaded.wasAudioPruned)
        #expect(reloaded.isTextOnly)
        #expect(TranscriptStore.load(reloaded, in: recordingsRoot)?.plainText.contains("confirmar entrega") == true)
        #expect(TranscriptMarkdownMaterializer.existingURL(for: reloaded, transcriptsRoot: transcriptsRoot) != nil)
    }

    // MARK: - 4. UI State & Bilingual Copy for Audio-Pruned Sessions

    @MainActor @Test func audioPrunedSessionUIStateAndBilingualCopyAreHonest() throws {
        let root = try tempDir("halle-ui-pruned")
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try writeCompletedLocalSession(in: root)
        let (pruned, result) = RecordingAudioPruner.pruneIfEligible(session: session, in: root, syncConfirmed: true)
        #expect(result.didPrune)

        // Action evaluation disables Re-transcribe with dedicated .audioPruned block.
        let action = MeetingTranscriptionAction.forSession(pruned, isProcessing: false)
        #expect(action == .unavailable(.audioPruned))
        #expect(!action.isEnabled)

        let enHelp = PublicUICopy.$languageOverride.withValue("en") { action.help }
        let esHelp = PublicUICopy.$languageOverride.withValue("es") { action.help }
        #expect(enHelp.contains("automatically removed"))
        #expect(esHelp.contains("eliminó automáticamente"))
        #expect(enHelp != esHelp)

        // Transport summary & detail audio status distinguish pruned vs never-had-audio.
        let enTransport = PublicUICopy.$languageOverride.withValue("en") { RecordingTransportView.noAudioSummary(pruned) }
        let esTransport = PublicUICopy.$languageOverride.withValue("es") { RecordingTransportView.noAudioSummary(pruned) }
        #expect(enTransport.contains("audio automatically deleted"))
        #expect(esTransport.contains("audio eliminado automáticamente"))

        let enAudio = PublicUICopy.$languageOverride.withValue("en") { RecordingDetailView.audioStatusText(for: pruned) }
        let esAudio = PublicUICopy.$languageOverride.withValue("es") { RecordingDetailView.audioStatusText(for: pruned) }
        #expect(enAudio.contains("Removed automatically"))
        #expect(esAudio.contains("Eliminado automáticamente"))

        // JSON round-trip preserves audioPrunedAt.
        let data = try JSONEncoder().encode(pruned)
        let decoded = try JSONDecoder().decode(RecordingSession.self, from: data)
        #expect(decoded.wasAudioPruned)
        #expect(decoded.audioPrunedAt != nil)
    }

    // MARK: - 5. GAP-M3 (Offline URLError) & GAP-M4 (Cloud Requeue on Retry)

    @Test func transientNetworkErrorsAreClassifiedForOfflineAutoRetry() {
        #expect(AccountCloudTranscriptionService.isTransientNetworkError(URLError(.notConnectedToInternet)))
        #expect(AccountCloudTranscriptionService.isTransientNetworkError(URLError(.networkConnectionLost)))
        #expect(AccountCloudTranscriptionService.isTransientNetworkError(URLError(.timedOut)))
        #expect(AccountCloudTranscriptionService.isTransientNetworkError(URLError(.cannotFindHost)))
        #expect(AccountCloudTranscriptionService.isTransientNetworkError(URLError(.dnsLookupFailed)))
        #expect(!AccountCloudTranscriptionService.isTransientNetworkError(URLError(.badURL)))
        #expect(!AccountCloudTranscriptionService.isTransientNetworkError(AccountCloudTranscriptionError.missingAudio))
    }

    @Test func uploadAndStartRequeuesExistingFailedRecordingWhenSupported() async throws {
        let root = try tempDir("halle-requeue-retry")
        defer { try? FileManager.default.removeItem(at: root) }

        var session = RecordingSession(
            event: makeEvent(title: "Retry Cloud Test"),
            notePath: nil,
            sourceKind: .manual,
            startedAt: start
        )
        session.folderPath = "Unclassified/retry-cloud"
        session.endedAt = start.addingTimeInterval(120)
        session.state = .completed
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("audio-bytes-for-retry".utf8).write(to: folder.appendingPathComponent("mic.m4a"))
        try session.persist(in: root)

        let origin = URL(string: "https://wave2-requeue.test")!
        let account = AccountConnection(
            origin: origin,
            credentials: AccountCredentials(
                userId: "u1", token: "t1",
                expiresAt: Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000,
                email: "owner@example.com"
            )
        )
        let expectedMeetingId = AccountCloudTranscriptionService.meetingID(for: session, account: account)
        let expectedRecordingId = AccountCloudTranscriptionService.recordingID(for: session)

        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var requeueCalls = 0
        }
        let counter = Counter()

        let urlSession = Wave2StubURLProtocol.makeSession { request in
            let url = try #require(request.url)
            if request.httpMethod == "PUT", url.path.hasSuffix("/meetings/\(expectedMeetingId)") {
                return (201, "application/json", Data(#"{"ok":true}"#.utf8))
            }
            if request.httpMethod == "PUT", url.path.hasSuffix("/recordings/\(expectedRecordingId)") {
                let data = try JSONSerialization.data(withJSONObject: [
                    "id": expectedRecordingId,
                    "meetingId": expectedMeetingId,
                    "status": "failed",
                    "provider": "deepgram",
                ])
                return (200, "application/json", data)
            }
            if request.httpMethod == "POST", url.path.hasSuffix("/recordings/\(expectedRecordingId)/requeue") {
                counter.lock.withLock { counter.requeueCalls += 1 }
                let data = try JSONSerialization.data(withJSONObject: [
                    "id": expectedRecordingId,
                    "meetingId": expectedMeetingId,
                    "status": "queued",
                    "provider": "deepgram",
                ])
                return (200, "application/json", data)
            }
            return (404, "application/json", Data(#"{"error":"not_found"}"#.utf8))
        }

        let api = AccountAPI(origin: origin, session: urlSession)
        let result = try await AccountCloudTranscriptionService.uploadAndStart(
            session: session,
            account: account,
            api: api,
            recordingsRoot: root,
            requeueEnabled: true
        )
        #expect(counter.lock.withLock { counter.requeueCalls } == 1)
        #expect(result.status == "queued")
        #expect(result.provider == "deepgram")
    }
}

// MARK: - Local URLProtocol stub for isolated Wave-2 HTTP tests

private final class Wave2StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, String, Data)
    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func makeSession(handler: @escaping Handler) -> URLSession {
        let id = UUID().uuidString
        lock.withLock { handlers[id] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Self.self]
        config.httpAdditionalHeaders = ["X-Wave2-Stub-ID": id]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Wave2-Stub-ID") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-Wave2-Stub-ID"),
              let handler = Self.lock.withLock({ Self.handlers[id] }),
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (status, contentType, data) = try handler(request)
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": contentType]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
