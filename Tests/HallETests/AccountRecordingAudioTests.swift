import Foundation
import Testing
@testable import HallE

@Suite("Private phone audio playback")
struct AccountRecordingAudioTests {
    @Test func downloadUsesOnlyTheSelectedAccountAndKnownRecording() throws {
        let api = AccountAPI(origin: try AccountAPI.origin("https://owner.example.test"))
        let meeting = UUID().uuidString.lowercased(), id = UUID().uuidString.lowercased()
        var recording = AccountRecording(id: id, status: "stored", audioSha256: String(repeating: "a", count: 64), audioAvailable: true)
        let request = try api.recordingAudioRequest(meetingId: meeting, recording: recording, token: "synthetic")
        #expect(request.url?.absoluteString == "https://owner.example.test/account/v1/meetings/\(meeting)/recordings/\(id)/audio")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic")
        #expect(throws: AccountAgendaError.self) { try api.recordingAudioRequest(meetingId: "../other", recording: recording, token: "synthetic") }
        recording.audioAvailable = nil
        #expect(throws: AccountAgendaError.self) { try api.recordingAudioRequest(meetingId: meeting, recording: recording, token: "synthetic") }
    }

    @Test func acceptOnlyCompleteAudioWithMatchingDigest() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bytes = Data("synthetic".utf8)
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let hash = try AudioImporter.sha256(of: file)
        let url = try #require(URL(string: "https://owner.example.test/audio"))
        func response(_ status: Int = 200, _ type: String = "audio/mp4", _ length: Int = 9) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                         headerFields: ["Content-Type": type, "Content-Length": String(length)]))
        }
        #expect(try AccountAPI.verifyAudio(file, response: response(), expectedDigest: hash) == "m4a")
        for invalid in [try response(206), try response(200, "text/html"), try response(200, "audio/mp4", 10)] {
            #expect(throws: AccountAgendaError.self) { try AccountAPI.verifyAudio(file, response: invalid, expectedDigest: hash) }
        }
        #expect(throws: AccountAgendaError.self) { try AccountAPI.verifyAudio(file, response: response(), expectedDigest: String(repeating: "0", count: 64)) }
    }
}
