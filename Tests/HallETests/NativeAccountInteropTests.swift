import Foundation
import AVFoundation
import Security
import Testing
@testable import HallE

private struct PhoneLibraryFixture: Decodable {
    let origin: String
    let desktop: AccountCredentials
    let stranger: AccountCredentials
}

private struct NativeFixture: Decodable {
    let phoneLibrary: PhoneLibraryFixture?
    let origin: String
    let certificate: String?
    let desktop: AccountCredentials
    let stranger: AccountCredentials
    let meetingId: String
    let project: AccountProject
}

private struct AndroidRecordingReceipt: Decodable {
    let meetingId: String
    let recordingId: String
    let sha256: String
    let bytes: Int?
}

private struct ImportedOccurrence: Encodable {
    let meetingId: String
    let project: AccountProject
}

/// Trust only the fixture's certificate and refuse redirects before sending synthetic credentials.
private final class NativeLoopbackTrust: NSObject, URLSessionTaskDelegate {
    let port: Int
    let certificate: SecCertificate

    init(port: Int, pem: URL) throws {
        let base64 = try String(contentsOf: pem, encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") }.joined()
        let bytes = try #require(Data(base64Encoded: base64))
        self.certificate = try #require(SecCertificateCreateWithData(nil, bytes as CFData))
        self.port = port
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == "127.0.0.1", space.port == port,
              let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              CFEqual(leaf, certificate),
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@Suite("Native private account interoperability")
struct NativeAccountInteropTests {
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["HALL_E_NATIVE_QA"] != nil))
    func nativeAccountRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        let fixturePath = try #require(env["HALL_E_NATIVE_QA"])
        let phase = try #require(env["HALL_E_NATIVE_PHASE"])
        try #require(["create", "verify"].contains(phase))
        let fixtureURL = URL(fileURLWithPath: fixturePath)
        let fixture = try JSONDecoder().decode(NativeFixture.self, from: Data(contentsOf: fixtureURL))
        let origin = try AccountAPI.origin(fixture.origin)
        let hosted = fixture.certificate == nil
        let delegate: URLSessionTaskDelegate
        if let certificate = fixture.certificate {
            try #require(origin.host == "127.0.0.1")
            let port = try #require(origin.port)
            delegate = try NativeLoopbackTrust(port: port, pem: URL(fileURLWithPath: certificate))
        } else {
            try #require(origin.absoluteString == "https://halle-account-staging.gabriel-aldea.workers.dev")
            try #require(env["HALLE_STAGE_ORIGIN"] == origin.absoluteString)
            delegate = AccountRedirectPolicy()
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let cacheRoot = fixtureURL.deletingLastPathComponent().appendingPathComponent("swift-agenda", isDirectory: true)
        let suite = "test.halle.native." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        preferences.set(true, forKey: "private-agenda-initialized-v1")
        defer { preferences.removePersistentDomain(forName: suite) }

        // Restore the same session as a returning app. Both clients use an in-memory credential vault.
        struct TestVault: Encodable {
            let active: AccountConnection
            let revocations: [AccountConnection] = []
        }
        let libraryRoot = fixtureURL.deletingLastPathComponent().appendingPathComponent("swift-recordings", isDirectory: true)
        func device(_ credentials: AccountCredentials, at endpoint: URL? = nil,
                    transport: URLSession? = nil) async throws -> AccountAgendaModel {
            let connection = AccountConnection(origin: endpoint ?? origin, credentials: credentials)
            var vault = String(decoding: try JSONEncoder().encode(TestVault(active: connection)), as: UTF8.self)
            let model = AccountAgendaModel(preferences: preferences, cacheRoot: { cacheRoot },
                                          loadVault: { vault }, saveVault: { vault = $0 }, transport: transport ?? session,
                                          transcriptLibrary: hosted ? nil : AccountTranscriptLibrary(root: libraryRoot))
            await model.run {}
            guard model.canEdit else { throw AccountAgendaError.session }
            return model
        }

        let desktop = try await device(fixture.desktop)
        let account = try #require(desktop.account)
        let start = Date(timeIntervalSince1970: 1_798_221_600)
        let local = Project(id: "synthetic-local-project", name: "Synthetic archive project", aliases: [])
        let event = UnifiedEvent(dedupKey: "synthetic-local-\(fixture.meetingId)", title: "Synthetic imported meeting",
                                 startTs: start, endTs: start.addingTimeInterval(1_800),
                                 isAllDay: false, status: "confirmed", iCalUID: "synthetic-local-series",
                                 winnerAccountEmail: "host@example.invalid", projectId: nil, sourcesJSON: "[]")
        var decisions = LocalProjectDecisions()
        decisions.occurrences[event.id] = .init(dedupKey: event.id, projectId: local.id, updatedAt: start)
        let confirmed = try #require(AccountProject.confirmedCopy(for: event, decisions: decisions, projects: [local],
                                                                  account: account, existing: []))
        let importedID = AccountCalendarCache.importID(source: event.dedupKey, origin: origin,
                                                      userId: fixture.desktop.userId)
        var privateIDs = [fixture.meetingId, importedID]
        if phase == "create" {
            let draft = AccountMeeting.draft(id: fixture.meetingId, title: "Synthetic native meeting")
            // Record both IDs before writing remotely so a failed synchronization can be cleaned up.
            let cleanup = fixtureURL.deletingLastPathComponent().appendingPathComponent("swift-cleanup.json")
            try JSONEncoder().encode([draft.id, importedID]).write(to: cleanup, options: .withoutOverwriting)
            try desktop.enqueue(draft)
            try desktop.importOccurrence(event, project: confirmed, into: account)
            try await desktop.synchronize()
            try #require(desktop.cache.pending.isEmpty)
            let saved = try #require(desktop.cache.visible.first { $0.id == draft.id })
            try #require(saved.revision == 1 && saved.project == nil && saved.recordings.isEmpty)
            let imported = try #require(desktop.cache.visible.first { $0.id == importedID })
            try #require(imported.title == event.title && imported.project == confirmed && imported.revision == 1)
            let receipt = ImportedOccurrence(meetingId: importedID, project: confirmed)
            let file = fixtureURL.deletingLastPathComponent().appendingPathComponent("swift-import.json")
            try JSONEncoder().encode(receipt).write(to: file, options: .withoutOverwriting)
            if !hosted {
                // Exercise the same review, opt-in and sync as the native Account screen.
                // Completed captures represent elapsed time even when the calendar fixture is in the future.
                let capturedAt = Date(timeIntervalSince1970: 1_704_067_200)
                var recording = RecordingSession(event: event, notePath: nil, startedAt: capturedAt)
                recording.captureOwnerPartition = try #require(desktop.partition)
                recording.endedAt = capturedAt.addingTimeInterval(30)
                recording.state = .completed
                recording.transcriptStatus = .completed
                let folder = recording.folderURL(in: libraryRoot)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try recording.persist(in: libraryRoot)
                let transcript = Transcript(sessionID: recording.id, localeUsed: "en", segments: [
                    .init(start: 1, duration: 2, text: "Synthetic Mac archive for Android.", track: "mic", speaker: 0)
                ], status: .completed, source: "synthetic", words: (0..<28_000).map { index in
                    TranscriptWord(word: "fixture", punctuatedWord: "Fixture.", start: Double(index), end: Double(index) + 0.5,
                                   confidence: 0.99, speaker: 0, speakerConfidence: 0.98)
                })
                try JSONEncoder().encode(transcript).write(to: recording.transcriptFileURL(in: libraryRoot))
                let review = try await desktop.reviewMacArchive()
                try #require(review.eligible == 1)
                try desktop.confirmMacArchive(review)
                try await desktop.synchronize()
                let id = recording.id.uuidString.lowercased()
                try #require(desktop.features.transcriptArchiveChunks)
                let archived = try #require(desktop.cache.macTranscriptArchive?.receipts[id])
                try #require(archived.status == .synced && archived.structuredSHA256 != nil)
                let sha = try #require(archived.sha256)
                try #require(desktop.cache.visible.first(where: { $0.id == id })?.recordings.first?.source == "mac-archive")
                try JSONEncoder().encode(["meetingId": id, "sha256": sha]).write(
                    to: fixtureURL.deletingLastPathComponent().appendingPathComponent("swift-transcript-archive.json"), options: .withoutOverwriting)
                privateIDs.append(id)
            }
        } else {
            // The Mac process has restarted. An incremental refresh must expose the phone's edits.
            let previous = try #require(desktop.cache.visible.first { $0.id == fixture.meetingId })
            try #require(previous.project == nil && previous.recordings.isEmpty)
            try #require(desktop.cache.version != nil)
            try await desktop.synchronize()
            let meetings = desktop.cache.visible.filter { $0.id == fixture.meetingId }
            try #require(meetings.count == 1)
            try #require(meetings[0].project == fixture.project)
            let recordings = meetings[0].recordings
            try #require(recordings.count == 1)
            try #require(recordings[0].status == "completed")
            let expected = hosted ? "[STAGING SYNTHETIC]" : "Synthetic native transcript."
            // Lazy agendas carry no text; the Mac fetches it on demand (inline text is returned as is).
            guard case .loaded(let transcript) = await desktop.loadTranscript(meetingId: fixture.meetingId,
                                                                              recording: recordings[0]) else {
                throw AccountAgendaError.invalidResponse
            }
            try #require(transcript.contains(expected))
            let imported = try #require(desktop.cache.visible.first { $0.id == importedID })
            try #require(imported.project == confirmed && imported.recordings.isEmpty)
            if !hosted {
                struct AndroidBooking: Decodable { let meetingId: String; let link: String }
                let dir = fixtureURL.deletingLastPathComponent()
                let booked = try JSONDecoder().decode(AndroidBooking.self, from: Data(contentsOf: dir.appendingPathComponent("android-booking.json")))
                let audio = try JSONDecoder().decode(AndroidRecordingReceipt.self, from: Data(contentsOf: dir.appendingPathComponent("android-storage.json")))
                let phoneText = try JSONDecoder().decode(AndroidRecordingReceipt.self, from: Data(contentsOf: dir.appendingPathComponent("android-local-transcript.json")))
                let free = try #require(fixture.phoneLibrary)
                let freeOrigin = try AccountAPI.origin(free.origin)
                try #require(freeOrigin.host == "127.0.0.1" && freeOrigin != origin)
                let freeTrust = try NativeLoopbackTrust(port: #require(freeOrigin.port),
                                                        pem: URL(fileURLWithPath: #require(fixture.certificate)))
                let freeSession = URLSession(configuration: config, delegate: freeTrust, delegateQueue: nil)
                defer { freeSession.invalidateAndCancel() }
                let reader = try await device(free.desktop, at: freeOrigin, transport: freeSession)
                try await reader.synchronize()
                let shortText = Data("Synthetic on-device phone transcript · uno dos tres 🗣".utf8)
                try await verifyPhoneText(phoneText, expected: shortText, desktop: reader, stranger: free.stranger, origin: freeOrigin)

                let longText = try JSONDecoder().decode(AndroidRecordingReceipt.self, from: Data(contentsOf: dir.appendingPathComponent("android-long-local-transcript.json")))
                var expectedLong = Data(repeating: 0x41, count: 65_535)
                expectedLong.append(contentsOf: "🗣é\u{0}\n".utf8)
                expectedLong.append(Data(repeating: 0x7a, count: 8 * 1024 * 1024 - expectedLong.count))
                try #require(longText.bytes == expectedLong.count)
                let original = try #require(reader.cache.visible.first { $0.id == longText.meetingId })
                try #require(original.kind == "meeting" && original.title == "Long synthetic phone transcript")
                try #require(original.recordings.count == 1 && original.recordings.first?.transcriptBytes == expectedLong.count)
                try #require(original.recordings.first?.sha256 == longText.sha256 && original.recordings.first?.source == "local-import")
                try #require(reader.cache.visible.filter { $0.recordings.contains { $0.id == longText.recordingId } }.count == 1)
                try await verifyPhoneText(longText, expected: expectedLong, desktop: reader, stranger: free.stranger, origin: freeOrigin)
                privateIDs += [booked.meetingId, audio.meetingId, phoneText.meetingId, longText.meetingId]
                try #require(desktop.cache.visible.first { $0.id == booked.meetingId }?.meetingUrl == booked.link)
                let capture = try #require(desktop.cache.visible.first { $0.id == audio.meetingId })
                let recording = try #require(capture.recordings.first { $0.id == audio.recordingId })
                try #require(recording.status == "stored" && recording.audioAvailable == true && recording.audioSha256 == audio.sha256)
                let downloaded = try await desktop.api(origin).downloadRecordingAudio(meetingId: capture.id, recording: recording,
                                                                                     token: account.credentials.token)
                defer { try? FileManager.default.removeItem(at: downloaded) }
                try #require(try AudioImporter.sha256(of: downloaded) == audio.sha256)
                let player = try AVAudioPlayer(contentsOf: downloaded)
                try #require(player.duration > 0 && player.numberOfChannels > 0)
            }
        }

        let other = try await device(fixture.stranger)
        try #require(!other.cache.visible.contains { privateIDs.contains($0.id) })
        try await other.synchronize()
        try #require(!other.cache.visible.contains { privateIDs.contains($0.id) })
        if phase == "verify" {
            let receipt = fixtureURL.deletingLastPathComponent().appendingPathComponent("swift-verified")
            try Data(fixture.meetingId.utf8).write(to: receipt, options: .withoutOverwriting)
        }
    }
    @MainActor
    private func verifyPhoneText(_ phone: AndroidRecordingReceipt, expected: Data, desktop: AccountAgendaModel,
                                 stranger: AccountCredentials, origin: URL) async throws {
        let meeting = try #require(desktop.cache.visible.first { $0.id == phone.meetingId })
        let matching = meeting.recordings.filter { $0.id == phone.recordingId }
        try #require(matching.count == 1)
        let recording = matching[0]
        try #require(recording.hasTranscript)
        guard case .loaded(let text) = await desktop.loadTranscript(meetingId: meeting.id, recording: recording) else {
            throw AccountAgendaError.invalidResponse
        }
        let exactBytes = Data(text.utf8)
        let matches = exactBytes == expected
        try #require(matches, "The Mac reader must return all original UTF-8 bytes.")
        try #require(MacArchivePayload.digest(exactBytes) == phone.sha256)
        do {
            _ = try await desktop.api(origin).request("GET", "meetings/\(meeting.id)/recordings/\(recording.id)/transcript",
                                                      token: stranger.token, expectedMediaType: "text/plain")
            Issue.record("A second Imba-Context account could read the owner's phone transcript.")
        } catch AccountAgendaError.response(let status, _) {
            try #require(status == 401)
        }
    }
}
