import Foundation
import SwiftUI

private final class AudioDownloadLimit: NSObject, URLSessionDownloadDelegate {
    static let maxBytes: Int64 = 256 * 1024 * 1024

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if max(totalBytesWritten, totalBytesExpectedToWrite) > Self.maxBytes { downloadTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

extension AccountAPI {
    func recordingAudioRequest(meetingId: String, recording: AccountRecording, token: String) throws -> URLRequest {
        guard let meeting = UUID(uuidString: meetingId), let id = UUID(uuidString: recording.id),
              recording.audioAvailable == true, let digest = recording.audioSha256, digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw AccountAgendaError.invalidResponse
        }
        let url = origin.appendingPathComponent("account/v1/meetings").appendingPathComponent(meeting.uuidString.lowercased())
            .appendingPathComponent("recordings").appendingPathComponent(id.uuidString.lowercased()).appendingPathComponent("audio")
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    static func verifyAudio(_ file: URL, response: URLResponse, expectedDigest: String?) throws -> String {
        guard let http = response as? HTTPURLResponse else { throw AccountAgendaError.invalidResponse }
        guard http.statusCode == 200 else { throw AccountAgendaError.response(http.statusCode, "audio_unavailable") }
        let formats = ["audio/mp4": "m4a", "audio/wav": "wav"]
        guard let ext = formats[http.mimeType?.lowercased() ?? ""],
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0,
              size <= AudioDownloadLimit.maxBytes,
              http.expectedContentLength < 0 || http.expectedContentLength == Int64(size),
              try AudioImporter.sha256(of: file) == expectedDigest else { throw AccountAgendaError.invalidResponse }
        return ext
    }

    // The caller owns the verified temporary file only for the lifetime of the displayed row.
    func downloadRecordingAudio(meetingId: String, recording: AccountRecording, token: String) async throws -> URL {
        let request = try recordingAudioRequest(meetingId: meetingId, recording: recording, token: token)
        let (file, response) = try await session.download(for: request, delegate: AudioDownloadLimit())
        defer { try? FileManager.default.removeItem(at: file) }
        let ext = try Self.verifyAudio(file, response: response, expectedDigest: recording.audioSha256)
        try Task.checkCancellation()
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try FileManager.default.moveItem(at: file, to: destination)
        return destination
    }
}

@MainActor
struct AccountAudioControl: View {
    let model: AccountAgendaModel
    let account: AccountConnection
    let meetingId: String
    let recording: AccountRecording
    @State private var playbackID = UUID()
    @State private var file: URL?
    @State private var loading = false
    @State private var failure = ""
    private var player: RecordingPlaybackService { .shared }
    private var selected: Bool { player.activeSessionID == playbackID }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button(selected && player.isPlaying ? PublicUICopy.text("Pause", "Pausar") : PublicUICopy.text("Play recording", "Reproducir grabación"),
                       systemImage: selected && player.isPlaying ? "pause.fill" : "play.fill") {
                    failure = ""
                    if selected && player.errorMessage == nil { player.isPlaying ? player.pause() : player.resume() }
                    else if let file { player.playFile(file, id: playbackID) }
                    else { loading = true }
                }.disabled(loading)
                if loading { ProgressView().controlSize(.small) }
                if selected, player.duration > 0 {
                    Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }), in: 0...player.duration)
                        .frame(maxWidth: 180).accessibilityLabel(PublicUICopy.text("Playback position", "Posición de reproducción"))
                }
            }
            if !failure.isEmpty { Text(failure).font(.caption).foregroundStyle(.secondary) }
            if selected, let error = player.errorMessage { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
        .task(id: loading) {
            guard loading, model.account == account else { return }
            defer { loading = false }
            do {
                let url = try await model.api(account.origin).downloadRecordingAudio(meetingId: meetingId, recording: recording,
                                                                                   token: account.credentials.token)
                guard !Task.isCancelled, model.account == account else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                file = url
                player.playFile(url, id: playbackID)
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .onDisappear {
            if selected { player.stop() }
            if let file { try? FileManager.default.removeItem(at: file) }
            file = nil
        }
    }
}
