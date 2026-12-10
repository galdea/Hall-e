import AVFoundation
import Foundation
import Testing
@testable import HallE

/// Regression tests for macOS production readiness:
/// - M1 staging mixdown (preserves existing playback.m4a on failed retry)
/// - M2 CoreAudio default input device monitor & bilingual stall/change copy
/// - AliasStore safe corruption handling (never overwrites unreadable aliases.json)
/// - M23 off-main-thread TranscriptReadCache.loadAsync
/// - M21 owner-safe requeue & M22 features.audioDelivery gating
/// - Automatic Hall-e account cloud upload, provider fallback, polling & delivery
/// - Full-context Markdown export with AI summary, decisions, action items & follow-ups
@Suite(.serialized)
struct ProdReadinessMacTests {
    // MARK: - Helpers

    private func tempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeEvent(title: String = "Sprint Review",
                           start: Date = Date(timeIntervalSince1970: 1_796_000_000),
                           project: String? = "Atlas") -> UnifiedEvent {
        UnifiedEvent(
            dedupKey: "local:test-\(UUID().uuidString)",
            title: title,
            startTs: start,
            endTs: start.addingTimeInterval(1800),
            isAllDay: false,
            status: "confirmed",
            effectiveResponse: nil,
            meetingURL: nil,
            location: nil,
            descriptionText: nil,
            htmlLink: nil,
            organizerEmail: nil,
            attendeesJSON: #"[{"name":"Ana Pérez","email":"ana@example.test","isSelf":false,"isOrganizer":true}]"#,
            iCalUID: nil,
            winnerAccountEmail: "owner@example.test",
            projectId: project,
            projectConfidence: nil,
            sourcesJSON: "[]"
        )
    }

    private func writeSilentAudioM4A(to url: URL, durationSeconds: Double = 0.25) throws {
        let sampleRate = 48_000.0
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
        ])
        try file.write(from: buffer)
    }

    // MARK: - M1: RecordingMixdownService preserves existing playback.m4a on failure

    @Test func mixdownFailureDoesNotDeleteExistingPlaybackFile() async throws {
        let root = try tempDir("halle-mixdown")
        defer { try? FileManager.default.removeItem(at: root) }

        var session = RecordingSession(event: makeEvent(), notePath: nil, sourceKind: .calendarMeeting)
        session.systemAudioFileName = "system.m4a"
        session.playbackFileName = "playback.m4a"
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // Valid system track (with audio samples), corrupt mic track (forces mixdown failure),
        // and a pre-existing playback.m4a that must NOT be deleted before export succeeds.
        try writeSilentAudioM4A(to: session.systemAudioURL(in: root))
        try Data("not-valid-audio".utf8).write(to: session.micURL(in: root))
        let originalPlayback = Data("existing-good-two-track-mix".utf8)
        let playbackURL = folder.appendingPathComponent("playback.m4a")
        try originalPlayback.write(to: playbackURL)
        try session.persist(in: root)

        let outcome = await RecordingMixdownService.makePlaybackMix(for: session, in: root)
        #expect(outcome == .failed)
        #expect(FileManager.default.fileExists(atPath: playbackURL.path))
        #expect(try Data(contentsOf: playbackURL) == originalPlayback)
        // No staging leftovers remain in the folder.
        let contents = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(!contents.contains { $0.hasPrefix("playback.staging-") })
    }

    // MARK: - M2: CoreAudio input monitor & honest bilingual notices

    @MainActor @Test func coreAudioInputMonitorStartsAndStopsCleanlyAndCopyIsBilingual() {
        let monitor = CoreAudioInputDeviceMonitor()
        monitor.start { _ in }
        monitor.stop()
        monitor.stop() // idempotent

        let enChanged = PublicUICopy.$languageOverride.withValue("en") { RecordingService.inputDeviceChangedNotice }
        let esChanged = PublicUICopy.$languageOverride.withValue("es") { RecordingService.inputDeviceChangedNotice }
        #expect(enChanged != esChanged)
        #expect(enChanged.lowercased().contains("microphone"))
        #expect(esChanged.lowercased().contains("micrófono"))
        #expect(!enChanged.lowercased().contains("recording continues"))
    }

    // MARK: - AliasStore safe corruption handling

    @Test func corruptAliasesFileIsNeverSilentlyOverwritten() throws {
        let dir = try tempDir("halle-aliases-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("aliases.json")
        let corrupt = Data("{ definitely not valid json [ ".utf8)
        try corrupt.write(to: fileURL)

        let store = AliasStore(fileURL: fileURL, seed: [])
        #expect(store.hasUnreadableDirectoryFile)
        #expect(store.projects.isEmpty)

        // save() must be a no-op while unreadable.
        store.save()
        #expect(try Data(contentsOf: fileURL) == corrupt)

        // updateThrowing() must refuse to overwrite and throw unreadableDirectory.
        let newProject = Project(id: "new-proj", name: "New Project", aliases: [])
        #expect(throws: ProjectDirectoryError.self) {
            try store.updateThrowing(newProject)
        }
        #expect(try Data(contentsOf: fileURL) == corrupt)

        // Localized error copy works in both languages.
        let esError = PublicUICopy.$languageOverride.withValue("es") {
            ProjectDirectoryError.unreadableDirectory.errorDescription ?? ""
        }
        #expect(esError.contains("aliases.json"))

        // Once repaired on disk, reload() recovers cleanly and allows writes again.
        try JSONEncoder().encode([Project(id: "orig", name: "Original", aliases: [])]).write(to: fileURL)
        store.reload()
        #expect(!store.hasUnreadableDirectoryFile)
        #expect(store.projects.map(\.id) == ["orig"])
        try store.updateThrowing(newProject)
        #expect(store.projects.count == 2)
    }

    // MARK: - M23: TranscriptReadCache.loadAsync decodes off main thread and caches

    @MainActor @Test func loadAsyncDecodesOffMainThreadAndCachesResult() async throws {
        let root = try tempDir("halle-read-cache-async")
        defer {
            TranscriptReadCache.loader = { TranscriptStore.load($0, in: $1) }
            TranscriptReadCache.removeAll()
            try? FileManager.default.removeItem(at: root)
        }
        var session = RecordingSession(event: makeEvent(), notePath: nil, sourceKind: .manual)
        session.state = .completed
        session.transcriptStatus = .completed
        try session.persist(in: root)
        TranscriptStore.save(
            Transcript(sessionID: session.id, localeUsed: "es-419",
                       segments: [.init(start: 0, duration: 2, text: "Prueba async", track: "mic", speaker: 0)],
                       status: .completed, source: "deepgram"),
            to: session, in: root
        )
        TranscriptReadCache.removeAll()

        let lock = NSLock()
        var reads = 0
        var decodedOffMainThread = false
        let targetSessionID = session.id
        TranscriptReadCache.loader = { s, r in
            if s.id == targetSessionID {
                let offMain = !Thread.isMainThread
                lock.withLock {
                    reads += 1
                    decodedOffMainThread = offMain
                }
            }
            return TranscriptStore.load(s, in: r)
        }

        let first = try #require(await TranscriptReadCache.loadAsync(session, in: root))
        #expect(first.text.contains("Prueba async"))
        #expect(lock.withLock { reads == 1 && decodedOffMainThread })

        // Subsequent cached/sync/async reads hit the cache with zero extra decodes.
        #expect(TranscriptReadCache.cached(session, in: root)?.text == first.text)
        #expect(await TranscriptReadCache.loadAsync(session, in: root)?.text == first.text)
        #expect(lock.withLock { reads == 1 })
    }

    // MARK: - Engine routing & CloudFallbackPolicy for signed-in Hall-e Account

    @Test func engineResolverPrefersAccountCloudWhenSignedInAndPreservesFallbacks() {
        let signedIn = CloudFallbackPolicy.Availability(
            accountCloudAvailable: true,
            deepgramConfigured: true,
            deepgramConsented: true,
            speechmaticsConfigured: true,
            speechmaticsConsented: true
        )
        // Automatic uses Hall-e Account Cloud when signed in & enabled.
        #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .spanish, availability: signedIn) == .accountCloud)
        // Explicit fallbacks in Settings are always honored.
        #expect(TranscriptionEngineResolver.resolve(preference: .sfSpeech, language: .spanish, availability: signedIn) == .sfSpeech(language: "es"))
        #expect(TranscriptionEngineResolver.resolve(preference: .deepgram, language: .spanish, availability: signedIn) == .deepgram)
        #expect(TranscriptionEngineResolver.resolve(preference: .speechmatics, language: .spanish, availability: signedIn) == .speechmatics)

        // Signed out or account cloud disabled falls back to BYO Deepgram / Speechmatics / Apple Speech.
        let byoOnly = CloudFallbackPolicy.Availability(accountCloudAvailable: false, deepgramConfigured: true, deepgramConsented: true)
        #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .spanish, availability: byoOnly) == .deepgram)
        let localOnly = CloudFallbackPolicy.Availability(accountCloudAvailable: false)
        #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .spanish, availability: localOnly) == .sfSpeech(language: "es"))

        // Idempotent Hall-e Account checkpoints never trigger BYO ambiguousBilling lock.
        let checkpoint = CloudTranscriptionJob(
            state: .uploading, requestFingerprint: "halle-account|m|r", estimatedCostUSD: 0,
            requestID: "m", retryAfter: nil, lastHTTPStatus: nil, lastErrorCode: nil,
            updatedAt: .now, provider: .halleAccount, phase: .submitting, providerJobID: "r"
        )
        #expect(!CloudFallbackPolicy.requiresReview(checkpoint))
    }

    // MARK: - AccountFeatures decoding (M21, M22, audioStorage)

    @Test func accountFeaturesDecodesAudioStorageDeliveryAndRequeueFlags() throws {
        let empty = try JSONDecoder().decode(AccountFeatures.self, from: Data("{}".utf8))
        #expect(!empty.audioStorage)
        #expect(!empty.audioDelivery)
        #expect(!empty.recordingRequeue)

        let full = try JSONDecoder().decode(
            AccountFeatures.self,
            from: Data(#"{"audioStorage":true,"audioDelivery":true,"recordingRequeue":true,"lazyTranscripts":true}"#.utf8)
        )
        #expect(full.audioStorage)
        #expect(full.audioDelivery)
        #expect(full.recordingRequeue)
        #expect(full.lazyTranscripts)
    }

    // MARK: - M22: Delivery confirmation gated on features.audioDelivery

    @Test @MainActor func deliveryConfirmationIsGatedOnAudioDeliveryFeature() async throws {
        let root = try tempDir("halle-m22-gate")
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryDir = root.appendingPathComponent("Library", isDirectory: true)
        let suiteName = "cl.gabriel.hall-e.test.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suiteName)!
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let origin = URL(string: "https://account.example.test")!
        let creds = AccountCredentials(userId: "user-m22", token: "tok-m22", expiresAt: 9_999_999_999_999, email: "u@example.test")
        var storedVault: String?
        let transcript = "[0:00:01.000–0:00:03.000 · S0] Hola mundo."
        let digest = String(repeating: "c", count: 64)
        let recording = AccountRecording(id: UUID().uuidString.lowercased(), status: "completed", transcript: nil,
                                         provider: "deepgram", audioSha256: digest,
                                         transcriptAvailable: true, transcriptBytes: transcript.utf8.count)
        var meeting = AccountMeeting.draft(title: "Sync Test")
        meeting.revision = 1
        meeting.recordings = [recording]

        let stateLock = NSLock()
        var deliveredPosts = 0
        var deliveryEnabled = false

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAccountURLProtocol.self]
        MockAccountURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("auth/email/start") { return (200, "application/json", Data(#"{"challengeId":"c1"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, "application/json", try JSONEncoder().encode(creds)) }
            if path.hasSuffix("auth/session") {
                let flag = stateLock.withLock { deliveryEnabled }
                let json = #"{"features":{"lazyTranscripts":true,"audioDelivery":\#(flag)}}"#
                return (200, "application/json", Data(json.utf8))
            }
            if path.hasSuffix("/meetings") {
                struct Page: Encodable { let meetings: [AccountMeeting] }
                return (200, "application/json", try JSONEncoder().encode(Page(meetings: [meeting])))
            }
            if path.hasSuffix("/transcript") {
                return (200, "text/plain", Data(transcript.utf8))
            }
            if path.hasSuffix("/delivered"), request.httpMethod == "POST" {
                stateLock.withLock { deliveredPosts += 1 }
                return (200, "application/json", try JSONSerialization.data(withJSONObject: [
                    "id": recording.id, "meetingId": meeting.id, "deliveredAt": 1_796_000_123
                ]))
            }
            return (404, "application/json", Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { MockAccountURLProtocol.handler = nil }

        let model = AccountAgendaModel(
            preferences: prefs,
            cacheRoot: { root.appendingPathComponent("Cache", isDirectory: true) },
            loadVault: { storedVault },
            saveVault: { storedVault = $0 },
            transport: URLSession(configuration: config),
            transcriptLibrary: AccountTranscriptLibrary(root: libraryDir)
        )
        model.endpoint = origin.absoluteString
        model.email = "u@example.test"
        await model.run { try await model.startEmail() }
        model.code = "12345678"
        await model.run { try await model.finishEmail() }

        // With audioDelivery == false: transcript IS durably saved locally, ZERO POST /delivered sent!
        #expect(RecordingStore.sessions(in: libraryDir).count == 1)
        let saved = try #require(RecordingStore.sessions(in: libraryDir).first)
        #expect(TranscriptStore.load(saved, in: libraryDir)?.plainText == "Hola mundo.")
        #expect(stateLock.withLock { deliveredPosts == 0 })

        // Confirm direct helper also respects the gate.
        let api = model.api(origin)
        let account = try #require(model.account)
        let skipped = await AccountCloudTranscriptionService.confirmDeliveryIfSupported(
            meetingId: meeting.id, recordingId: recording.id, account: account, api: api, audioDeliveryEnabled: false
        )
        #expect(skipped == nil)
        #expect(stateLock.withLock { deliveredPosts == 0 })

        // When audioDelivery == true: POST /delivered is sent and returns deliveredAt.
        stateLock.withLock { deliveryEnabled = true }
        let confirmed = await AccountCloudTranscriptionService.confirmDeliveryIfSupported(
            meetingId: meeting.id, recordingId: recording.id, account: account, api: api, audioDeliveryEnabled: true
        )
        #expect(confirmed == 1_796_000_123)
        #expect(stateLock.withLock { deliveredPosts == 1 })
    }

    // MARK: - M21: Owner-safe requeue preserves audio and never calls DELETE

    @Test @MainActor func requeueRecordingCallsRequeueEndpointAndNeverDeletes() async throws {
        let root = try tempDir("halle-m21-requeue")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "cl.gabriel.hall-e.test.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suiteName)!
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let origin = URL(string: "https://account.example.test")!
        let creds = AccountCredentials(userId: "user-m21", token: "tok-m21", expiresAt: 9_999_999_999_999, email: "u@example.test")
        var storedVault: String?
        let recID = UUID().uuidString.lowercased()
        var status = "failed"
        var meeting = AccountMeeting.draft(title: "Failed Upload")
        meeting.revision = 1

        let lock = NSLock()
        var requeueCalls = 0
        var deleteCalls = 0

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAccountURLProtocol.self]
        MockAccountURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("auth/email/start") { return (200, "application/json", Data(#"{"challengeId":"c1"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, "application/json", try JSONEncoder().encode(creds)) }
            if path.hasSuffix("auth/session") {
                return (200, "application/json", Data(#"{"features":{"recordingRequeue":true,"audioStorage":true}}"#.utf8))
            }
            if path.hasSuffix("/requeue"), request.httpMethod == "POST" {
                lock.withLock { requeueCalls += 1; status = "queued" }
                return (200, "application/json", try JSONSerialization.data(withJSONObject: [
                    "id": recID, "meetingId": meeting.id, "status": "queued"
                ]))
            }
            if request.httpMethod == "DELETE" {
                lock.withLock { deleteCalls += 1 }
                return (204, "application/json", Data())
            }
            if path.hasSuffix("/meetings") {
                var current = meeting
                current.recordings = [AccountRecording(id: recID, status: lock.withLock { status }, transcript: nil, audioAvailable: true)]
                struct Page: Encodable { let meetings: [AccountMeeting] }
                return (200, "application/json", try JSONEncoder().encode(Page(meetings: [current])))
            }
            return (404, "application/json", Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { MockAccountURLProtocol.handler = nil }

        let model = AccountAgendaModel(
            preferences: prefs,
            cacheRoot: { root.appendingPathComponent("Cache", isDirectory: true) },
            loadVault: { storedVault },
            saveVault: { storedVault = $0 },
            transport: URLSession(configuration: config)
        )
        model.endpoint = origin.absoluteString
        model.email = "u@example.test"
        await model.run { try await model.startEmail() }
        model.code = "12345678"
        await model.run { try await model.finishEmail() }

        let account = try #require(model.account)
        let failedRec = try #require(model.cache.meetings.first?.recordings.first)
        #expect(failedRec.status == "failed")
        await model.run { try await model.requeueRecording(meetingId: meeting.id, recording: failedRec, from: account) }
        #expect(lock.withLock { requeueCalls == 1 && deleteCalls == 0 })
        #expect(model.cache.meetings.first?.recordings.first?.status == "queued")
    }

    // MARK: - Automatic Cloud Upload, Provider Fallback, Poll & Existing-Session Receive

    @Test func accountCloudUploadFallsBackProviderStreamsPartsPollsAndLinksExistingMacSession() async throws {
        let root = try tempDir("halle-auto-cloud")
        defer { try? FileManager.default.removeItem(at: root) }

        var session = RecordingSession(event: makeEvent(title: "Weekly Sync"), notePath: nil, sourceKind: .calendarMeeting)
        session.endedAt = session.startedAt.addingTimeInterval(300)
        session.state = .completed
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audioBytes = Data((0..<4096).map { UInt8($0 % 251) })
        try audioBytes.write(to: session.micURL(in: root))
        try session.persist(in: root)

        let origin = URL(string: "https://account.example.test")!
        let account = AccountConnection(
            origin: origin,
            credentials: AccountCredentials(userId: "user-cloud", token: "tok-cloud", expiresAt: 9_999_999_999_999)
        )
        let expectedMeetingId = AccountCloudTranscriptionService.meetingID(for: session, account: account)
        let expectedRecordingId = AccountCloudTranscriptionService.recordingID(for: session)
        let transcriptText = "[0:00:00.500–0:00:03.000 · S1] Acordamos lanzar el viernes."

        let lock = NSLock()
        var putMeetingCount = 0
        var manifestProviders: [String] = []
        var uploadedParts = Data()
        var completeCount = 0
        var pollCount = 0

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAccountURLProtocol.self]
        MockAccountURLProtocol.handler = { request in
            let path = request.url!.path
            let body = request.readBodyData()
            if path.hasSuffix("/meetings/\(expectedMeetingId)"), request.httpMethod == "PUT" {
                lock.withLock { putMeetingCount += 1 }
                return (200, "application/json", Data(#"{"meeting":{"id":"\#(expectedMeetingId)","title":"Weekly Sync","startAt":"2026-12-01T10:00:00Z","endAt":"2026-12-01T10:05:00Z","revision":1,"deleted":false,"recordings":[]}}"#.utf8))
            }
            if path.hasSuffix("/recordings/\(expectedRecordingId)"), request.httpMethod == "PUT" {
                let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let provider = obj?["provider"] as? String ?? ""
                lock.withLock { manifestProviders.append(provider) }
                if provider == "elevenlabs" || provider == "deepgram" {
                    // Simulate operator allowing only speechmatics:eu1
                    return (400, "application/json", Data(#"{"error":"provider_not_allowed"}"#.utf8))
                }
                return (200, "application/json", try JSONSerialization.data(withJSONObject: [
                    "id": expectedRecordingId,
                    "meetingId": expectedMeetingId,
                    "status": "uploading",
                    "partSize": 2048,
                    "provider": "speechmatics",
                    "region": "eu1",
                ]))
            }
            if path.contains("/recordings/\(expectedRecordingId)/parts/"), request.httpMethod == "PUT" {
                lock.withLock { uploadedParts.append(body) }
                return (200, "application/json", Data(#"{"stored":true}"#.utf8))
            }
            if path.hasSuffix("/recordings/\(expectedRecordingId)/complete"), request.httpMethod == "POST" {
                lock.withLock { completeCount += 1 }
                return (200, "application/json", try JSONSerialization.data(withJSONObject: [
                    "id": expectedRecordingId,
                    "meetingId": expectedMeetingId,
                    "status": "queued",
                    "provider": "speechmatics",
                    "region": "eu1",
                ]))
            }
            if path.hasSuffix("/meetings"), request.httpMethod == "GET" {
                let currentPoll = lock.withLock { pollCount += 1; return pollCount }
                let status = currentPoll >= 2 ? "completed" : "processing"
                let rec = AccountRecording(
                    id: expectedRecordingId, status: status, transcript: nil, provider: "speechmatics",
                    audioSha256: try AudioImporter.sha256(of: session.micURL(in: root)),
                    transcriptAvailable: status == "completed",
                    transcriptBytes: status == "completed" ? transcriptText.utf8.count : nil
                )
                let mtg = AccountMeeting(
                    id: expectedMeetingId, title: "Weekly Sync",
                    startAt: AccountMeeting.timestamp(session.startedAt),
                    endAt: AccountMeeting.timestamp(session.endedAt!),
                    revision: 1, deleted: false, recordings: [rec], project: nil
                )
                struct Page: Encodable { let meetings: [AccountMeeting] }
                return (200, "application/json", try JSONEncoder().encode(Page(meetings: [mtg])))
            }
            if path.hasSuffix("/recordings/\(expectedRecordingId)/transcript"), request.httpMethod == "GET" {
                return (200, "text/plain", Data(transcriptText.utf8))
            }
            return (404, "application/json", Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { MockAccountURLProtocol.handler = nil }

        let api = AccountAPI(origin: origin, session: URLSession(configuration: config))

        // M1 guard: incomplete mix must refuse cloud upload.
        var incomplete = session
        incomplete.mixdownFailedAt = Date()
        await #expect(throws: AccountCloudTranscriptionError.incompleteMix) {
            _ = try await AccountCloudTranscriptionService.uploadAndStart(
                session: incomplete, account: account, api: api, recordingsRoot: root
            )
        }

        // Complete upload with automatic elevenlabs -> speechmatics:eu1 fallback + 2 parts + /complete.
        let uploaded = try await AccountCloudTranscriptionService.uploadAndStart(
            session: session, account: account, api: api, recordingsRoot: root
        )
        #expect(uploaded.meetingId == expectedMeetingId)
        #expect(uploaded.recordingId == expectedRecordingId)
        #expect(uploaded.provider == "speechmatics")
        #expect(uploaded.region == "eu1")
        #expect(uploaded.status == "queued")
        #expect(lock.withLock { putMeetingCount == 1 && manifestProviders == ["elevenlabs", "speechmatics"] && completeCount == 1 })
        #expect(lock.withLock { uploadedParts == audioBytes })

        // Poll until completed (poll 1 = processing, poll 2 = completed).
        let polled = try await AccountCloudTranscriptionService.pollUntilCompleted(
            meetingId: expectedMeetingId, recordingId: expectedRecordingId,
            account: account, api: api, maxAttempts: 4, sleep: { _ in }
        )
        #expect(polled == .completed(text: transcriptText, provider: "speechmatics", transcriptBytes: transcriptText.utf8.count))

        // Verify AccountTranscriptLibrary.receive updates an existing Mac recording in-place
        // (keeping local audio!) instead of creating a duplicate text-only copy.
        let partition = AccountCalendarCache.partition(origin, account.credentials.userId)
        session.captureOwnerPartition = partition
        session.accountImport = AccountImportSource(
            accountPartition: partition, meetingID: expectedMeetingId, recordingID: expectedRecordingId,
            provider: "speechmatics", audioSHA256: uploaded.audioSha256, importedAt: .now
        )
        session.transcriptStatus = .inProgress
        try session.persist(in: root)

        let library = AccountTranscriptLibrary(root: root)
        let mtg = AccountMeeting(
            id: expectedMeetingId, title: "Weekly Sync",
            startAt: AccountMeeting.timestamp(session.startedAt),
            endAt: AccountMeeting.timestamp(session.endedAt!),
            revision: 1, deleted: false, recordings: [], project: nil
        )
        let rec = AccountRecording(
            id: expectedRecordingId, status: "completed", transcript: nil, provider: "speechmatics",
            audioSha256: uploaded.audioSha256, transcriptAvailable: true, transcriptBytes: transcriptText.utf8.count
        )
        let saved = try await library.receive(transcriptText, meeting: mtg, recording: rec,
                                              partition: partition, projectName: nil, projectSlug: nil, occurrence: nil)
        #expect(saved)
        let all = RecordingStore.sessions(in: root)
        #expect(all.count == 1)
        #expect(all[0].id == session.id)
        #expect(!all[0].isTextOnly)
        #expect(all[0].transcriptStatus == .completed)
        let storedTranscript = try #require(TranscriptStore.load(all[0], in: root))
        #expect(storedTranscript.plainText == "Acordamos lanzar el viernes.")
        #expect(storedTranscript.segments.first?.speaker == 0)
    }

    // MARK: - Unified Full-Context Markdown Export with AI Summary & Action Items

    @MainActor @Test func fullContextMarkdownIncludesAISummaryDecisionsActionItemsAndNotes() throws {
        let root = try tempDir("halle-md-insights")
        defer { try? FileManager.default.removeItem(at: root) }

        let start = Date(timeIntervalSince1970: 1_784_000_000) // 2026-07-13 in America/Santiago
        var session = RecordingSession(event: makeEvent(title: "Planificación Q3", start: start),
                                       notePath: nil, sourceKind: .calendarMeeting, startedAt: start)
        session.folderPath = "Atlas/planificacion-q3"
        session.endedAt = start.addingTimeInterval(2700) // 45 min
        session.state = .completed
        session.transcriptStatus = .completed
        try FileManager.default.createDirectory(at: session.folderURL(in: root), withIntermediateDirectories: true)
        try session.persist(in: root)

        TranscriptStore.save(
            Transcript(sessionID: session.id, localeUsed: "es-419",
                       segments: [
                           .init(start: 0, duration: 5, text: "Revisemos los hitos.", track: "mic", speaker: 0),
                           .init(start: 10, duration: 4, text: "Listo para el viernes.", track: "mic", speaker: 1),
                       ],
                       status: .completed, source: "account-service/deepgram"),
            to: session, in: root
        )
        let notes = MeetingNotesStore(directory: root.appendingPathComponent("Notes"))
        try notes.save("Confirmar presupuesto con finanzas.", sessionID: session.id)

        let insights = MeetingInsights(
            summary: "Se definieron los hitos clave de Q3 y el lanzamiento del viernes.",
            decisions: ["Lanzar la versión 1.0 el viernes"],
            actionItems: [ActionItem(task: "Enviar checklist final", owner: "Ana", due_date: "2026-07-17")],
            followUps: ["Revisar métricas el lunes"]
        )
        MeetingInsightsStore.save(insights, to: session, in: root)
        TranscriptReadCache.removeAll()

        let doc = try #require(TranscriptShareBuilder.document(for: session, in: root, notes: notes))
        let zone = TimeZone(identifier: "America/Santiago")!
        let fileName = TranscriptShareFormatter.fileName(title: doc.title, date: doc.date, timeZone: zone)
        #expect(fileName == "2026-07-13 Planificación Q3.md")

        let esMarkdown = PublicUICopy.$languageOverride.withValue("es") {
            TranscriptShareFormatter.markdown(doc, locale: Locale(identifier: "es_CL"), timeZone: zone)
        }
        #expect(esMarkdown.contains("# Planificación Q3"))
        #expect(esMarkdown.contains("**Fecha:** "))
        #expect(esMarkdown.contains("**Duración:** 45 min"))
        #expect(esMarkdown.contains("**Proyecto:** Atlas"))
        #expect(esMarkdown.contains("**Participantes:** Ana Pérez"))
        #expect(esMarkdown.contains("## Notas\n\nConfirmar presupuesto con finanzas."))
        #expect(esMarkdown.contains("## Resumen\n\nSe definieron los hitos clave de Q3 y el lanzamiento del viernes."))
        #expect(esMarkdown.contains("## Decisiones\n\n- Lanzar la versión 1.0 el viernes"))
        #expect(esMarkdown.contains("## Tareas\n\n- [ ] Enviar checklist final (@Ana) — due 2026-07-17"))
        #expect(esMarkdown.contains("## Seguimientos\n\n- Revisar métricas el lunes"))
        #expect(esMarkdown.contains("## Transcripción"))
        #expect(esMarkdown.contains("**Voz 1** [00:00:00]: Revisemos los hitos."))
        #expect(esMarkdown.contains("**Voz 2** [00:00:10]: Listo para el viernes."))

        let enMarkdown = PublicUICopy.$languageOverride.withValue("en") {
            TranscriptShareFormatter.markdown(doc, locale: Locale(identifier: "en_US"), timeZone: zone)
        }
        #expect(enMarkdown.contains("## Summary"))
        #expect(enMarkdown.contains("## Decisions"))
        #expect(enMarkdown.contains("## Action items"))
        #expect(enMarkdown.contains("## Follow-ups"))
        #expect(enMarkdown.contains("## Transcript"))
    }

    // MARK: - Verifier Defect 1: Early calendar recording sends capture timestamps, never future endAt

    @Test func earlyCalendarRecordingSendsCaptureTimestampsNotFutureScheduledStart() async throws {
        let root = try tempDir("halle-early-calendar")
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date()
        let futureEventStart = now.addingTimeInterval(20 * 60) // scheduled 20 min in the future
        let capturedStart = now.addingTimeInterval(-90)
        let capturedEnd = now.addingTimeInterval(-10)
        var session = RecordingSession(
            event: makeEvent(title: "Early Kickoff", start: futureEventStart),
            notePath: nil,
            sourceKind: .calendarMeeting,
            startedAt: capturedStart
        )
        session.endedAt = capturedEnd
        session.state = .completed
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1024).write(to: session.micURL(in: root))
        try session.persist(in: root)

        let origin = URL(string: "https://account.example.test")!
        let account = AccountConnection(
            origin: origin,
            credentials: AccountCredentials(userId: "user-early", token: "tok-early", expiresAt: 9_999_999_999_999)
        )
        let expectedMeetingId = AccountCloudTranscriptionService.meetingID(for: session, account: account)
        let expectedRecordingId = AccountCloudTranscriptionService.recordingID(for: session)

        let lock = NSLock()
        var sentStartAt: String?
        var sentEndAt: String?
        var sentKind: String?

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAccountURLProtocol.self]
        MockAccountURLProtocol.handler = { request in
            let path = request.url!.path
            let body = request.readBodyData()
            if path.hasSuffix("/meetings/\(expectedMeetingId)"), request.httpMethod == "PUT" {
                let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                lock.withLock {
                    sentStartAt = obj?["startAt"] as? String
                    sentEndAt = obj?["endAt"] as? String
                    sentKind = obj?["kind"] as? String
                }
                // Enforce Coordinator's exact capture rule (`end <= now + 300s`).
                if let endStr = obj?["endAt"] as? String, let parsedEnd = AccountMeeting.date(endStr),
                   parsedEnd.timeIntervalSinceNow > 300 {
                    return (400, "application/json", Data(#"{"error":"invalid_meeting"}"#.utf8))
                }
                return (200, "application/json", Data(#"{"meeting":{"id":"\#(expectedMeetingId)","title":"Early Kickoff","startAt":"\#(AccountMeeting.timestamp(capturedStart))","endAt":"\#(AccountMeeting.timestamp(capturedEnd))","revision":1,"deleted":false,"recordings":[]}}"#.utf8))
            }
            if path.hasSuffix("/recordings/\(expectedRecordingId)"), request.httpMethod == "PUT" {
                return (200, "application/json", try JSONSerialization.data(withJSONObject: [
                    "id": expectedRecordingId, "meetingId": expectedMeetingId,
                    "status": "queued", "provider": "deepgram",
                ]))
            }
            return (404, "application/json", Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { MockAccountURLProtocol.handler = nil }

        let api = AccountAPI(origin: origin, session: URLSession(configuration: config))
        let result = try await AccountCloudTranscriptionService.uploadAndStart(
            session: session, account: account, api: api, recordingsRoot: root
        )
        #expect(result.status == "queued")
        let (startStr, endStr, kind) = lock.withLock { (sentStartAt, sentEndAt, sentKind) }
        #expect(kind == "capture")
        let parsedStart = try #require(startStr.flatMap(AccountMeeting.date))
        let parsedEnd = try #require(endStr.flatMap(AccountMeeting.date))
        #expect(parsedEnd > parsedStart)
        #expect(parsedEnd.timeIntervalSinceNow <= 300)
        // Must reflect actual capture start, not the 20-minute-future calendar slot.
        #expect(abs(parsedStart.timeIntervalSince(capturedStart)) < 1)
    }

    // MARK: - Verifier Defect 2: Share target resolves for auto-cloud & phone-synced sessions

    @Test @MainActor func shareTargetResolvesForAutoCloudAndPhoneSyncedRecordings() async throws {
        let root = try tempDir("halle-share-target")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "cl.gabriel.hall-e.test.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suiteName)!
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let origin = URL(string: "https://account.example.test")!
        let creds = AccountCredentials(userId: "user-share", token: "tok-share", expiresAt: 9_999_999_999_999, email: "u@example.test")
        var storedVault: String?
        let recID = UUID().uuidString.lowercased()
        let meetingID = UUID().uuidString.lowercased()
        let rec = AccountRecording(id: recID, status: "completed", transcript: nil, provider: "deepgram",
                                   audioSha256: String(repeating: "d", count: 64),
                                   transcriptAvailable: true, transcriptBytes: 42)
        var meeting = AccountMeeting.draft(id: meetingID, title: "Cloud Synced Meeting")
        meeting.revision = 1
        meeting.recordings = [rec]

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAccountURLProtocol.self]
        MockAccountURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("auth/email/start") { return (200, "application/json", Data(#"{"challengeId":"c1"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, "application/json", try JSONEncoder().encode(creds)) }
            if path.hasSuffix("auth/session") {
                return (200, "application/json", Data(#"{"features":{"lazyTranscripts":true,"shareLinks":true}}"#.utf8))
            }
            if path.hasSuffix("/meetings") {
                struct Page: Encodable { let meetings: [AccountMeeting] }
                return (200, "application/json", try JSONEncoder().encode(Page(meetings: [meeting])))
            }
            return (404, "application/json", Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { MockAccountURLProtocol.handler = nil }

        let model = AccountAgendaModel(
            preferences: prefs,
            cacheRoot: { root.appendingPathComponent("Cache", isDirectory: true) },
            loadVault: { storedVault },
            saveVault: { storedVault = $0 },
            transport: URLSession(configuration: config)
        )
        model.endpoint = origin.absoluteString
        model.email = "u@example.test"
        await model.run { try await model.startEmail() }
        model.code = "12345678"
        await model.run { try await model.finishEmail() }

        let partition = try #require(model.partition)
        var syncedSession = RecordingSession(event: makeEvent(title: "Cloud Synced Meeting"), notePath: nil, sourceKind: .calendarMeeting)
        syncedSession.transcriptStatus = .completed
        syncedSession.accountImport = AccountImportSource(
            accountPartition: partition, meetingID: meetingID, recordingID: recID,
            provider: "deepgram", audioSHA256: rec.audioSha256, importedAt: .now
        )

        // Not in macTranscriptArchive receipts, yet shareTarget resolves via accountImport!
        #expect(model.archivedShareTarget(for: syncedSession.id) == nil)
        #expect(model.shareTarget(for: syncedSession) == AccountShareTarget(meetingId: meetingID, recordingId: recID))

        // Deleted-on-account or mismatched partition must NOT expose a share target.
        var deletedOnAccount = syncedSession
        deletedOnAccount.accountImport?.deletedOnAccountAt = .now
        #expect(model.shareTarget(for: deletedOnAccount) == nil)

        var wrongPartition = syncedSession
        wrongPartition.accountImport = AccountImportSource(
            accountPartition: "other-partition", meetingID: meetingID, recordingID: recID,
            provider: "deepgram", audioSHA256: rec.audioSha256, importedAt: .now
        )
        #expect(model.shareTarget(for: wrongPartition) == nil)
    }
}

// MARK: - Isolated URLProtocol mock for Coordinator tests

private final class MockAccountURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, String, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, mime, data) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": mime]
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

private extension URLRequest {
    func readBodyData() -> Data {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 16_384
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
