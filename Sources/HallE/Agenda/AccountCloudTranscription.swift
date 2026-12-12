import Darwin
import Foundation

/// Outcome of uploading a finished Mac recording to the Imba-Context account service
/// for automatic cloud transcription via Coordinator.
struct AccountCloudUploadResult: Equatable {
    let meetingId: String
    let recordingId: String
    let provider: String
    let region: String?
    let audioSha256: String
    let status: String
    let inlineTranscript: String?
}

/// Result of polling Coordinator for a cloud transcription after upload.
enum AccountCloudPollOutcome: Equatable {
    case completed(text: String, provider: String?, transcriptBytes: Int?)
    case inProgress(status: String, detail: String?)
    case needsAttention(status: String, detail: String?)
}

enum AccountCloudTranscriptionError: LocalizedError, Equatable {
    case missingAudio
    case audioTooLarge
    case directAudioTooLarge
    case incompleteMix
    case noAllowedProvider
    case manifestConflict
    case accountTranscriptionUnavailable
    case sessionUnavailable

    var errorDescription: String? {
        switch self {
        case .missingAudio:
            PublicUICopy.text("No recording audio is available to upload.",
                              "No hay audio de grabación disponible para subir.")
        case .audioTooLarge:
            PublicUICopy.text("This recording exceeds the 256 MB cloud upload limit. Choose On this Mac (Apple Speech) in Settings → Transcription to transcribe it locally.",
                              "Esta grabación supera el límite de 256 MB para subida a la nube. Elige En este Mac (Apple Speech) en Ajustes → Transcripción para transcribirla localmente.")
        case .directAudioTooLarge:
            PublicUICopy.text("This recording exceeds the 25 MiB cloud upload limit. Choose another provider or On this Mac (Apple Speech) in Settings → Transcription.",
                              "Esta grabación supera el límite de 25 MiB para subida a la nube. Elige otro proveedor o En este Mac (Apple Speech) en Ajustes → Transcripción.")
        case .incompleteMix:
            RecordingCoordinator.incompleteMixMessage
        case .noAllowedProvider:
            PublicUICopy.text("Cloud transcription is not enabled for your Imba-Context account right now. You can transcribe on this Mac in Settings → Transcription.",
                              "La transcripción en la nube no está habilitada en tu cuenta de Imba-Context ahora. Puedes transcribir en este Mac en Ajustes → Transcripción.")
        case .manifestConflict:
            PublicUICopy.text("Your Imba-Context account already has an entry for this recording, so Imba-Context did not send it anywhere else. Try again in a moment.",
                              "Tu cuenta de Imba-Context ya tiene una entrada para esta grabación, así que Imba-Context no la envió a ningún otro sitio. Inténtalo de nuevo en un momento.")
        case .accountTranscriptionUnavailable:
            PublicUICopy.text("Cloud transcription is unavailable on your Imba-Context account right now. You can use another provider or transcribe on this Mac in Settings → Transcription.",
                              "La transcripción en la nube no está disponible en tu cuenta de Imba-Context ahora. Puedes usar otro proveedor o transcribir en este Mac en Ajustes → Transcripción.")
        case .sessionUnavailable:
            AccountAgendaError.session.localizedDescription
        }
    }
}

/// Uploads finished Mac recordings to the signed-in Imba-Context account service
/// (`PUT meetings/:m` → `PUT .../recordings/:r` → `PUT .../parts/:i` → `POST .../complete`),
/// polls for fast cloud transcription, and confirms durable delivery (`POST .../delivered`)
/// once `transcript.json` and `session.json` are persisted on disk (M22).
enum AccountCloudTranscriptionService {
    static let maxAudioBytes: Int64 = 256 * 1024 * 1024
    static let maxDirectAudioBytes: Int64 = 25 * 1024 * 1024
    static let maxPartSize = 8 * 1024 * 1024

    static func isAccountTranscriptionUnavailableResponse(status: Int, code: String) -> Bool {
        if [400, 403, 404, 405, 413, 415, 501].contains(status) {
            return true
        }
        if status == 503 {
            return [
                "account_transcription_unavailable",
                "direct_transcription_disabled",
                "direct_transcribe_disabled",
                "direct_cloud_transcription_disabled",
                "cloud_transcription_disabled",
                "transcription_disabled",
                "feature_disabled",
                "provider_not_allowed",
                "provider_not_configured",
                "no_provider_configured",
            ].contains(code)
        }
        return false
    }

    /// Deterministic Coordinator meeting ID for a Mac session. If the recording
    /// belongs to an account meeting (`account:<partition>:<uuid>`), reuse that
    /// exact meeting UUID; otherwise derive the stable import UUID.
    static func meetingID(for session: RecordingSession, account: AccountConnection) -> String {
        let partition = AccountCalendarCache.partition(account.origin, account.credentials.userId)
        let prefix = "account:\(partition):"
        if session.eventDedupKey.hasPrefix(prefix) {
            let suffix = String(session.eventDedupKey.dropFirst(prefix.count))
            if let uuid = UUID(uuidString: suffix) {
                return uuid.uuidString.lowercased()
            }
        }
        if let existing = session.accountImport, existing.accountPartition == partition,
           let uuid = UUID(uuidString: existing.meetingID) {
            return uuid.uuidString.lowercased()
        }
        return AccountCalendarCache.importID(source: session.eventDedupKey,
                                             origin: account.origin,
                                             userId: account.credentials.userId)
    }

    static func recordingID(for session: RecordingSession) -> String {
        if let existing = session.accountImport, let uuid = UUID(uuidString: existing.recordingID) {
            return uuid.uuidString.lowercased()
        }
        return session.id.uuidString.lowercased()
    }

    private struct ManifestResponse: Decodable {
        let id: String
        let meetingId: String
        let status: String
        let partSize: Int?
        let provider: String?
        let region: String?
        let transcript: String?
    }

    private struct MeetingsPage: Decodable {
        let meetings: [AccountMeeting]?
    }

    private struct DeliveryReceipt: Decodable {
        let id: String
        let meetingId: String
        let deliveredAt: Double
    }

    /// Actual capture interval for a `"kind": "capture"` meeting write.
    /// Coordinator rejects captures whose `endAt` is more than 5 minutes in the
    /// future (`account-meetings.mjs`), so a calendar recording started early
    /// must send its real capture timestamps rather than a future `eventStartAt`.
    static func captureInterval(for session: RecordingSession, now: Date = Date()) -> (start: Date, end: Date) {
        let start = min(session.startedAt, now)
        let rawEnd = session.endedAt ?? now
        let clampedEnd = min(rawEnd, now)
        let end = max(clampedEnd, start.addingTimeInterval(1))
        return (start, end)
    }

    /// Ensures the meeting exists on Coordinator, initializes the recording
    /// manifest (trying Deepgram first and falling back to Speechmatics if the
    /// operator only enabled Speechmatics), uploads all audio parts, and calls
    /// `/complete` to trigger immediate background transcription. When a prior
    /// server attempt stopped in `failed` or `review` and `requeueEnabled` is
    /// true, calls `POST .../requeue` so Retry recovers instead of looping.
    static func uploadAndStart(
        session: RecordingSession,
        account: AccountConnection,
        api: AccountAPI,
        existingMeetings: [AccountMeeting] = [],
        project: AccountProject? = nil,
        recordingsRoot: URL = AppPaths.recordingsDir,
        requeueEnabled: Bool = false
    ) async throws -> AccountCloudUploadResult {
        guard !session.mixedAudioIsIncomplete(in: recordingsRoot) else {
            throw AccountCloudTranscriptionError.incompleteMix
        }
        let audioURL = session.playbackURL(in: recordingsRoot)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw AccountCloudTranscriptionError.missingAudio
        }
        let values = try audioURL.resourceValues(forKeys: [.fileSizeKey])
        guard let rawSize = values.fileSize, rawSize > 0 else {
            throw AccountCloudTranscriptionError.missingAudio
        }
        guard Int64(rawSize) <= maxAudioBytes else {
            throw AccountCloudTranscriptionError.audioTooLarge
        }

        let sha256 = try AudioImporter.sha256(of: audioURL)
        let mimeType = audioURL.pathExtension.lowercased() == "wav" ? "audio/wav" : "audio/mp4"
        let meetingId = meetingID(for: session, account: account)
        let recordingId = recordingID(for: session)
        let token = account.credentials.token

        // Step 1: Ensure the meeting exists on the account service before creating its recording.
        if !existingMeetings.contains(where: { $0.id == meetingId && !$0.deleted && $0.revision > 0 }) {
            let (start, end) = captureInterval(for: session)
            let cleanedTitle = session.eventTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = cleanedTitle.isEmpty
                ? PublicUICopy.text("Recording", "Grabación")
                : String(decoding: cleanedTitle.utf16.prefix(512), as: UTF16.self)
            var body: [String: Any] = [
                "title": title,
                "startAt": AccountMeeting.timestamp(start),
                "endAt": AccountMeeting.timestamp(end),
                "deleted": false,
                "baseRevision": 0,
                "mutationId": UUID().uuidString.lowercased(),
                "kind": "capture",
            ]
            if let project {
                body["project"] = ["id": project.id, "name": project.name]
            }
            let (status, _) = try await api.result("PUT", "meetings/\(meetingId)", token: token, body: body)
            // 200/201 created, 409 means the meeting already exists on the server — safe to proceed.
            if !(200..<300).contains(status) && status != 409 {
                if [403, 404, 405, 501].contains(status) {
                    throw AccountCloudTranscriptionError.accountTranscriptionUnavailable
                }
                throw AccountAgendaError.response(status, "meeting_upsert_failed")
            }
        }

        // Step 2: Initialize the idempotent recording manifest.
        let recordingPath = "meetings/\(meetingId)/recordings/\(recordingId)"
        let providerCandidates: [(provider: String, region: String?)] = [
            ("elevenlabs", nil),
            ("speechmatics", "eu1"),
            ("speechmatics", "us1"),
            ("deepgram", nil),
        ]
        var manifestReply: ManifestResponse?
        var chosenProvider = "elevenlabs"
        var chosenRegion: String? = nil
        // A 409 means the server already holds a row for this recording, so the
        // audio may already be queued or transcribing there. Exhausting the
        // candidates after one must not read as "nothing started".
        var sawManifestConflict = false

        for candidate in providerCandidates {
            var manifest: [String: Any] = [
                "size": rawSize,
                "sha256": sha256,
                "mimeType": mimeType,
                "consent": true,
                "provider": candidate.provider,
            ]
            if let region = candidate.region { manifest["region"] = region }
            do {
                let reply = try await api.json(ManifestResponse.self, "PUT", recordingPath,
                                               token: token, body: manifest)
                manifestReply = reply
                chosenProvider = reply.provider ?? candidate.provider
                chosenRegion = reply.region ?? candidate.region
                break
            } catch AccountAgendaError.response(let status, "provider_not_allowed") where status == 400 || status == 403 {
                continue
            } catch AccountAgendaError.response(409, "manifest_conflict") {
                // An earlier attempt already initialized this recording under another provider;
                // try the next candidate so the idempotent manifest matches.
                sawManifestConflict = true
                continue
            } catch AccountAgendaError.response(let status, let code) where isAccountTranscriptionUnavailableResponse(status: status, code: code) {
                // A conflict seen on an earlier candidate still means the server
                // holds this recording, whatever a later candidate answers.
                if sawManifestConflict { throw AccountCloudTranscriptionError.manifestConflict }
                throw AccountCloudTranscriptionError.accountTranscriptionUnavailable
            }
        }

        guard let reply = manifestReply else {
            // `provider_not_allowed` means no row was ever written for this
            // recording, so another provider may safely take it. A conflict
            // means the opposite, and keeps its own error so routing cannot
            // treat it as a pre-transcription failure and bill a second time.
            if sawManifestConflict { throw AccountCloudTranscriptionError.manifestConflict }
            throw AccountCloudTranscriptionError.noAllowedProvider
        }

        // Step 3 & 4: Upload parts and complete if the server is still waiting for audio.
        if reply.status == "uploading" {
            let partSize = max(1, min(reply.partSize ?? maxPartSize, maxPartSize))
            try await uploadParts(fileURL: audioURL, fileSize: rawSize, partSize: partSize,
                                  recordingPath: recordingPath, token: token, api: api)
            do {
                let completed = try await api.json(ManifestResponse.self, "POST",
                                                   recordingPath + "/complete", token: token, body: [:])
                return AccountCloudUploadResult(
                    meetingId: meetingId,
                    recordingId: recordingId,
                    provider: completed.provider ?? chosenProvider,
                    region: completed.region ?? chosenRegion,
                    audioSha256: sha256,
                    status: completed.status,
                    inlineTranscript: completed.transcript
                )
            } catch AccountAgendaError.response(409, "missing_parts") {
                // Replay all parts once if storage lost a part or the upload expired mid-flight.
                try await uploadParts(fileURL: audioURL, fileSize: rawSize, partSize: partSize,
                                      recordingPath: recordingPath, token: token, api: api)
                let completed = try await api.json(ManifestResponse.self, "POST",
                                                   recordingPath + "/complete", token: token, body: [:])
                return AccountCloudUploadResult(
                    meetingId: meetingId,
                    recordingId: recordingId,
                    provider: completed.provider ?? chosenProvider,
                    region: completed.region ?? chosenRegion,
                    audioSha256: sha256,
                    status: completed.status,
                    inlineTranscript: completed.transcript
                )
            }
        }

        // If a previous cloud attempt stopped in `failed` or `review` and the
        // service supports owner-safe requeue, requeue it cleanly so clicking
        // Retry recovers instead of looping back into `.needsAttention` (GAP-M4).
        if requeueEnabled, (reply.status == "failed" || reply.status == "review") {
            let requeued = try await api.json(
                ManifestResponse.self, "POST", recordingPath + "/requeue",
                token: token, body: [:]
            )
            return AccountCloudUploadResult(
                meetingId: meetingId,
                recordingId: recordingId,
                provider: requeued.provider ?? reply.provider ?? chosenProvider,
                region: requeued.region ?? reply.region ?? chosenRegion,
                audioSha256: sha256,
                status: requeued.status,
                inlineTranscript: requeued.transcript
            )
        }

        return AccountCloudUploadResult(
            meetingId: meetingId,
            recordingId: recordingId,
            provider: reply.provider ?? chosenProvider,
            region: reply.region ?? chosenRegion,
            audioSha256: sha256,
            status: reply.status,
            inlineTranscript: reply.transcript
        )
    }

    private static func uploadParts(
        fileURL: URL,
        fileSize: Int,
        partSize: Int,
        recordingPath: String,
        token: String,
        api: AccountAPI
    ) async throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let partCount = (fileSize + partSize - 1) / partSize
        for index in 0..<partCount {
            try Task.checkCancellation()
            let offset = UInt64(index) * UInt64(partSize)
            try handle.seek(toOffset: offset)
            let expected = min(partSize, fileSize - index * partSize)
            guard let chunk = try handle.read(upToCount: expected), chunk.count == expected else {
                throw AccountCloudTranscriptionError.missingAudio
            }
            _ = try await api.putBytes("\(recordingPath)/parts/\(index)", token: token, data: chunk)
        }
    }

    /// Polls Coordinator until the recording completes, needs attention, or
    /// exceeds the immediate polling budget (in which case background sync and
    /// scheduled retries continue smoothly without error).
    static func pollUntilCompleted(
        meetingId: String,
        recordingId: String,
        account: AccountConnection,
        api: AccountAPI,
        maxAttempts: Int = 12,
        sleep: (Int) async throws -> Void = { attempt in
            let seconds = min(10, attempt < 3 ? 2 : (attempt < 6 ? 4 : 8))
            try await Task.sleep(for: .seconds(seconds))
        }
    ) async throws -> AccountCloudPollOutcome {
        let token = account.credentials.token
        var lastStatus = "queued"
        var lastDetail: String? = nil

        for attempt in 0..<max(1, maxAttempts) {
            if attempt > 0 { try await sleep(attempt) }
            try Task.checkCancellation()
            let page = try await api.json(
                MeetingsPage.self, "GET", "meetings", token: token,
                query: [URLQueryItem(name: "transcripts", value: "lazy")]
            )
            guard let meeting = page.meetings?.first(where: { $0.id == meetingId && !$0.deleted }),
                  let recording = meeting.recordings.first(where: { $0.id == recordingId }) else {
                continue
            }
            lastStatus = recording.status
            lastDetail = recording.detail
            if recording.status == "completed", recording.hasTranscript {
                let text: String
                if let inline = recording.inlineTranscript {
                    text = inline
                } else {
                    let (_, data) = try await api.request(
                        "GET", "meetings/\(meetingId)/recordings/\(recordingId)/transcript",
                        token: token, expectedMediaType: "text/plain"
                    )
                    guard let decoded = String(data: data, encoding: .utf8),
                          !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw AccountAgendaError.invalidResponse
                    }
                    text = decoded
                }
                return .completed(text: text, provider: recording.provider,
                                  transcriptBytes: recording.transcriptBytes)
            }
            if recording.status == "failed" || recording.status == "review" {
                return .needsAttention(status: recording.status, detail: recording.detail)
            }
        }
        return .inProgress(status: lastStatus, detail: lastDetail)
    }

    /// Fsyncs the persisted `transcript.json`, `session.json`, and their
    /// containing directories so the transcript is durably on disk before
    /// `POST .../delivered` starts the server's 7-day audio retention window (M22).
    static func fsyncDurableLibrary(session: RecordingSession,
                                    in recordingsRoot: URL = AppPaths.recordingsDir) throws {
        let folder = session.folderURL(in: recordingsRoot)
        let files = [
            session.transcriptFileURL(in: recordingsRoot),
            folder.appendingPathComponent("session.json"),
            folder,
            folder.deletingLastPathComponent(),
        ]
        for url in files {
            let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { _ = Darwin.close(descriptor) }
            var result: Int32
            repeat { result = Darwin.fsync(descriptor) } while result != 0 && errno == EINTR
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
    }

    /// Confirms durable local library delivery (`POST .../delivered`, M22) only
    /// when the server advertises `features.audioDelivery`.
    @discardableResult
    static func confirmDeliveryIfSupported(
        meetingId: String,
        recordingId: String,
        account: AccountConnection,
        api: AccountAPI,
        audioDeliveryEnabled: Bool
    ) async -> Double? {
        guard audioDeliveryEnabled else { return nil }
        do {
            let receipt = try await api.json(
                DeliveryReceipt.self, "POST",
                "meetings/\(meetingId)/recordings/\(recordingId)/delivered",
                token: account.credentials.token, body: [:]
            )
            guard receipt.id == recordingId, receipt.meetingId == meetingId, receipt.deliveredAt > 0 else {
                return nil
            }
            return receipt.deliveredAt
        } catch {
            Log.rec.warning("delivery confirmation deferred: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// True for transient offline/connectivity failures where the recording's
    /// local audio must stay intact and automatically upload once back online (GAP-M3).
    static func isTransientNetworkError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .dataNotAllowed, .internationalRoamingOff, .callIsActive,
                 .secureConnectionFailed:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return isTransientNetworkError(URLError(URLError.Code(rawValue: nsError.code)))
        }
        return false
    }

    /// User-facing bilingual explanation for Coordinator recording detail codes.
    static func attentionMessage(status: String, detail: String?) -> String {
        switch detail {
        case "provider_credentials":
            return PublicUICopy.text(
                "Cloud transcription credentials on your Imba-Context service need attention. Your recording is saved safely on this Mac.",
                "Las credenciales de transcripción en la nube de tu servicio Imba-Context requieren atención. Tu grabación está a salvo en este Mac.")
        case "provider_rejected":
            return PublicUICopy.text(
                "The cloud transcription provider rejected this audio. Your recording is safe; you can retry or transcribe on this Mac.",
                "El proveedor de transcripción en la nube rechazó este audio. Tu grabación está a salvo; puedes reintentar o transcribir en este Mac.")
        case "submission_uncertain":
            return PublicUICopy.text(
                "Cloud transcription stopped for review after an uncertain upload response. Sync or retry when ready.",
                "La transcripción en la nube se detuvo para revisión tras una respuesta incierta. Sincroniza o reintenta cuando quieras.")
        default:
            return PublicUICopy.text(
                "Cloud transcription stopped (\(status)). Your recording is saved on this Mac; you can retry or switch to Apple Speech in Settings.",
                "La transcripción en la nube se detuvo (\(status)). Tu grabación está guardada en este Mac; puedes reintentar o cambiar a Apple Speech en Ajustes.")
        }
    }

    /// Zero-config beta cloud transcription via `POST /account/v1/transcribe/direct` (no R2 bucket required).
    static func transcribeDirect(
        session: RecordingSession,
        account: AccountConnection,
        api: AccountAPI,
        language: TranscriptionLanguagePreference,
        recordingsRoot: URL = AppPaths.recordingsDir
    ) async throws -> Transcript {
        guard !session.mixedAudioIsIncomplete(in: recordingsRoot) else { throw AccountCloudTranscriptionError.incompleteMix }
        let audioURL = session.playbackURL(in: recordingsRoot)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw AccountCloudTranscriptionError.missingAudio
        }
        let audioData = try Data(contentsOf: audioURL)
        guard !audioData.isEmpty else { throw AccountCloudTranscriptionError.missingAudio }
        guard Int64(audioData.count) <= maxDirectAudioBytes else {
            throw AccountCloudTranscriptionError.directAudioTooLarge
        }

        let ext = audioURL.pathExtension.lowercased()
        let contentType = ext == "wav" ? "audio/wav" : ext == "mp3" ? "audio/mpeg" : "audio/mp4"
        var url = api.origin.appendingPathComponent("account/v1/transcribe/direct")
        var queryItems = [URLQueryItem(name: "filename", value: audioURL.lastPathComponent)]
        if let code = ElevenLabsConfiguration.languageCode(for: language) {
            queryItems.append(URLQueryItem(name: "language", value: code))
        }
        url = url.appending(queryItems: queryItems)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("Bearer \(account.credentials.token)", forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = audioData

        let (data, response) = try await api.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AccountAgendaError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            struct Failure: Decodable { var error: String? }
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            let code = failure?.error ?? "direct_transcribe_failed"
            if code == "provider_not_allowed" {
                throw AccountCloudTranscriptionError.noAllowedProvider
            }
            if http.statusCode == 413 || ["audio_too_large", "payload_too_large", "file_too_large"].contains(code) {
                throw AccountCloudTranscriptionError.directAudioTooLarge
            }
            if Self.isAccountTranscriptionUnavailableResponse(status: http.statusCode, code: code) {
                throw AccountCloudTranscriptionError.accountTranscriptionUnavailable
            }
            throw AccountAgendaError.response(http.statusCode, code)
        }

        struct DirectSegment: Decodable {
            var speaker: Int?
            var start: Double?
            var end: Double?
            var text: String
        }
        struct DirectResponse: Decodable {
            var provider: String?
            var model: String?
            var transcriptionId: String?
            var languageCode: String?
            var text: String?
            var segments: [DirectSegment]?
        }

        let decoded = try JSONDecoder().decode(DirectResponse.self, from: data)
        var segments = (decoded.segments ?? []).map { seg in
            let start = seg.start ?? 0
            let end = max(start, seg.end ?? start)
            return TranscriptSegment(
                start: start,
                duration: max(0, end - start),
                text: seg.text,
                track: "mixed",
                speaker: seg.speaker
            )
        }.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        if segments.isEmpty, let plain = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines), !plain.isEmpty {
            segments = [TranscriptSegment(start: 0, duration: 0, text: plain, track: "mixed", speaker: 0)]
        }

        let providerName = decoded.provider ?? "elevenlabs"
        let modelName = decoded.model ?? ElevenLabsConfiguration.model
        let locale = (decoded.languageCode?.isEmpty == false ? decoded.languageCode! : (session.localeUsed ?? "spa"))
        return Transcript(
            sessionID: session.id,
            localeUsed: locale,
            segments: segments,
            status: .completed,
            source: "account-direct/\(providerName)",
            words: nil,
            providerMetadata: .init(
                provider: providerName,
                model: modelName,
                requestID: decoded.transcriptionId,
                createdAt: Date(),
                audioSHA256: (try? AudioImporter.sha256(of: audioURL)) ?? "",
                optionsFingerprint: "account-direct|\(providerName)|\(modelName)",
                rawResponseFileName: nil
            )
        )
    }
}
