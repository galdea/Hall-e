import Foundation

/// Response returned by POST /account/v1/context/recommend-pre-meeting.
struct PreMeetingRecommendation: Codable, Equatable {
    var recommendedProjectId: String?
    var confidence: Double
    var suggestNewProjectName: String?
    var reasons: [String]
}

/// Response returned by GET /account/v1/context/meetings/:id.
struct MeetingContextPayload: Codable, Equatable {
    var meetingId: String
    var segments: [MeetingTopicSegmentRecord]
    var speakers: [MeetingSpeakerBindingRecord]
    var needsUserConfirmation: Bool
}

/// Response returned by GET /account/v1/context/projects/:id/bundle.
struct ProjectLivingBundlePayload: Codable, Equatable {
    var projectId: String
    var projectName: String
    var contextMarkdown: String
    var tasksMarkdown: String
    var decisionsMarkdown: String
}

/// Thin authenticated client for Hall-e's Coordinator Context Engine routes,
/// plus local disk materialization under ~/Library/Application Support/Hall-e/Projects/.
enum ProjectContextEngineClient {
    static var localProjectsDirectory: URL {
        AppPaths.appSupport.appendingPathComponent("Projects", isDirectory: true)
    }

    /// Writes CONTEXT.md, TASKS.md, and DECISIONS.md locally so Obsidian, Antigravity,
    /// Codex, and Claude Code can read them directly with zero API setup.
    @discardableResult
    static func writeLocalBundle(_ bundle: ProjectLivingBundlePayload, root: URL = localProjectsDirectory) throws -> URL {
        let folderName = safeFolderName(bundle.projectName)
        let projectDir = root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try bundle.contextMarkdown.write(to: projectDir.appendingPathComponent("CONTEXT.md"), atomically: true, encoding: .utf8)
        try bundle.tasksMarkdown.write(to: projectDir.appendingPathComponent("TASKS.md"), atomically: true, encoding: .utf8)
        try bundle.decisionsMarkdown.write(to: projectDir.appendingPathComponent("DECISIONS.md"), atomically: true, encoding: .utf8)
        return projectDir
    }

    static func recommendPreMeeting(
        origin: URL,
        bearerToken: String,
        event: UnifiedEvent,
        session: URLSession = .shared
    ) async throws -> PreMeetingRecommendation {
        let url = origin.appendingPathComponent("account/v1/context/recommend-pre-meeting")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "title": event.title,
            "description": event.descriptionText ?? "",
            "attendees": event.attendees.map(\.email),
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(PreMeetingRecommendation.self, from: data)
    }

    static func applyCorrection(
        origin: URL,
        bearerToken: String,
        meetingId: String?,
        segmentIds: [String],
        targetProjectId: String,
        initiativeTag: String? = nil,
        matchPhrases: [String],
        notes: String = "",
        session: URLSession = .shared
    ) async throws {
        let url = origin.appendingPathComponent("account/v1/context/corrections")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "segmentIds": segmentIds,
            "targetProjectId": targetProjectId,
            "matchPhrases": matchPhrases,
            "notes": notes,
        ]
        if let meetingId { body["meetingId"] = meetingId }
        if let initiativeTag { body["initiativeTag"] = initiativeTag }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }

    private static func safeFolderName(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Untitled" : cleaned
    }
}
