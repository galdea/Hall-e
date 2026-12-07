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

    static func projectFolderURL(for projectName: String, root: URL = localProjectsDirectory) -> URL {
        root.appendingPathComponent(safeFolderName(projectName), isDirectory: true)
    }

    static func projectFileURL(for projectName: String, root: URL = localProjectsDirectory) -> URL? {
        let url = projectFolderURL(for: projectName, root: root).appendingPathComponent("PROJECT.md")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func contextFileURL(for projectName: String, root: URL = localProjectsDirectory) -> URL? {
        let url = projectFolderURL(for: projectName, root: root).appendingPathComponent("CONTEXT.md")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func tasksFileURL(for projectName: String, root: URL = localProjectsDirectory) -> URL? {
        let url = projectFolderURL(for: projectName, root: root).appendingPathComponent("TASKS.md")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Fast deterministic local pre-meeting recommendation using title, description,
    /// organizer email, and attendee domains (mirrors Coordinator recommendPreMeetingProject).
    static func recommendPreMeetingLocal(
        event: UnifiedEvent,
        projects: [Project],
        people: [Person] = []
    ) -> PreMeetingRecommendation {
        let normalize: (String) -> String = { raw in
            raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let haystack = normalize("\(event.title) \(event.descriptionText ?? "")")
        let attendeeEmails = (event.attendees.compactMap(\.email) + [event.organizerEmail].compactMap { $0 })
            .map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let genericDomains: Set<String> = ["gmail.com", "hotmail.com", "outlook.com", "icloud.com", "yahoo.com"]
        let attendeeDomains = Set(attendeeEmails.compactMap { email -> String? in
            let parts = email.split(separator: "@")
            guard parts.count == 2 else { return nil }
            let domain = String(parts[1])
            return genericDomains.contains(domain) ? nil : domain
        })

        var scores: [String: (score: Double, reasons: [String])] = [:]
        func add(_ id: String, _ points: Double, _ reason: String) {
            var entry = scores[id] ?? (0, [])
            entry.score += points
            entry.reasons.append(reason)
            scores[id] = entry
        }

        for project in projects where !project.isArchived {
            let normName = normalize(project.name)
            if !normName.isEmpty && haystack.contains(normName) {
                add(project.id, 0.75, PublicUICopy.text("Title mentions \"\(project.name)\"", "El título menciona \"\(project.name)\""))
            }
            for alias in project.aliases {
                let normAlias = normalize(alias.text)
                if alias.kind == .domain, attendeeDomains.contains(alias.text.lowercased()) {
                    add(project.id, 0.65, PublicUICopy.text("Attendee domain @\(alias.text)", "Dominio de invitado @\(alias.text)"))
                } else if alias.kind == .email, attendeeEmails.contains(alias.text.lowercased()) {
                    add(project.id, 0.70, PublicUICopy.text("Known contact \(alias.text)", "Contacto conocido \(alias.text)"))
                } else if alias.kind.isTextSignal, normAlias.count >= 3, haystack.contains(normAlias) {
                    add(project.id, 0.35 * alias.strength.multiplier, PublicUICopy.text("Matches \"\(alias.text)\"", "Coincide con \"\(alias.text)\""))
                }
            }
        }

        for person in people where !person.isArchived {
            let matchesEmail = person.emails.contains { attendeeEmails.contains($0.lowercased()) }
            guard matchesEmail else { continue }
            if person.projectIds.count == 1, let onlyId = person.projectIds.first {
                add(onlyId, 0.45, PublicUICopy.text("Attendee \(person.name)", "Asistente \(person.name)"))
            } else if person.projectIds.count > 1 {
                let shared = 0.15 / Double(person.projectIds.count)
                for pid in person.projectIds {
                    add(pid, shared, PublicUICopy.text("Shared team member \(person.name)", "Miembro compartido \(person.name)"))
                }
            }
        }

        let ranked = scores.sorted { $0.value.score > $1.value.score }
        guard let best = ranked.first else {
            if let unknownDomain = attendeeDomains.sorted().first {
                let suggested = unknownDomain.split(separator: ".").first.map { String($0).capitalized }
                return PreMeetingRecommendation(
                    recommendedProjectId: nil,
                    confidence: 0,
                    suggestNewProjectName: suggested,
                    reasons: [PublicUICopy.text("New external domain @\(unknownDomain)", "Dominio externo nuevo @\(unknownDomain)")]
                )
            }
            return PreMeetingRecommendation(recommendedProjectId: nil, confidence: 0, suggestNewProjectName: nil, reasons: [])
        }
        let secondScore = ranked.dropFirst().first?.value.score ?? 0
        let margin = best.value.score - secondScore
        let confidence = min(0.98, min(1.0, best.value.score) * (margin < 0.15 ? 0.65 : 1.0))
        return PreMeetingRecommendation(
            recommendedProjectId: best.key,
            confidence: confidence,
            suggestNewProjectName: nil,
            reasons: Array(best.value.reasons.prefix(2))
        )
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
