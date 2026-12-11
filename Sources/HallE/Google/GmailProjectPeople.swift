import Foundation

struct GmailProjectPerson: Codable, Hashable, Identifiable {
    let email: String
    let name: String
    var id: String { email.lowercased() }
}

/// Explicitly invoked, bounded Gmail metadata search. Only From/To/Cc/Subject
/// headers are requested; message bodies are neither fetched nor persisted.
struct GmailProjectPeople {
    typealias Fetch = (URLRequest) async throws -> (Data, URLResponse)
    var fetch: Fetch = { try await URLSession.shared.data(for: $0) }

    static func searchQuery(name: String, aliases: String) -> String? {
        let terms = (name + "\n" + aliases).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 80 && $0.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(.whitespaces).contains($0) } }
        let unique = Array(Set(terms)).sorted().prefix(6)
        guard !unique.isEmpty else { return nil }
        return "{" + unique.map { "subject:\"\($0)\"" }.joined(separator: " ") + "}"
    }

    func search(accessToken: String, accountEmail: String, name: String, aliases: String) async throws -> [GmailProjectPerson] {
        guard let query = Self.searchQuery(name: name, aliases: aliases) else { return [] }
        var listURL = URLComponents(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages")!
        listURL.queryItems = [.init(name: "q", value: query), .init(name: "maxResults", value: "25"),
                              .init(name: "fields", value: "messages(id)")]
        let list = try await request(listURL.url!, token: accessToken)
        let ids = ((list["messages"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }.prefix(25)
        var people: [String: GmailProjectPerson] = [:]
        for id in ids where !id.isEmpty && id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) {
            var detail = URLComponents(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages/\(id)")!
            detail.queryItems = [.init(name: "format", value: "metadata"),
                                 .init(name: "metadataHeaders", value: "From"), .init(name: "metadataHeaders", value: "To"),
                                 .init(name: "metadataHeaders", value: "Cc"), .init(name: "metadataHeaders", value: "Subject"),
                                 .init(name: "fields", value: "id,payload(headers(name,value))")]
            let result = try await request(detail.url!, token: accessToken)
            let headers = ((result["payload"] as? [String: Any])?["headers"] as? [[String: String]]) ?? []
            for header in headers where ["from", "to", "cc"].contains((header["name"] ?? "").lowercased()) {
                for email in Self.emailAddresses(header["value"] ?? "") where email.caseInsensitiveCompare(accountEmail) != .orderedSame {
                    people[email] = GmailProjectPerson(email: email, name: email)
                }
            }
        }
        return people.values.sorted { $0.email < $1.email }
    }

    private func request(_ url: URL, token: String) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        let (data, response) = try await fetch(request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AccountAgendaError.invalidResponse
        }
        return object
    }

    static func emailAddresses(_ header: String) -> [String] {
        let expression = try! NSRegularExpression(pattern: #"[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}"#, options: [.caseInsensitive])
        return expression.matches(in: header, range: NSRange(header.startIndex..., in: header)).compactMap {
            Range($0.range, in: header).map { String(header[$0]).lowercased() }
        }
    }
}


/// Only explicitly selected addresses are saved, partitioned by Hall-e account.
struct SetupMailLink: Codable, Hashable {
    let scope: String
    let projectID: String
    let person: GmailProjectPerson
}

struct SetupMailStore {
    var file: URL = AppPaths.appSupport.appendingPathComponent("project-mail-people.json")
    private static let lock = NSLock()
    func links(scope: String, projectID: String) throws -> [SetupMailLink] {
        try Self.lock.withLock { try read().filter { $0.scope == scope && $0.projectID == projectID } }
    }
    func add(_ people: [GmailProjectPerson], scope: String, projectID: String) throws {
        guard !people.isEmpty else { return }
        try Self.lock.withLock {
            var current = try read()
            for person in people where !current.contains(where: { $0.scope == scope && $0.projectID == projectID && $0.person.id == person.id }) {
                current.append(SetupMailLink(scope: scope, projectID: projectID, person: person))
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(current).write(to: file, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
    private func read() throws -> [SetupMailLink] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([SetupMailLink].self, from: Data(contentsOf: file))
    }
}
