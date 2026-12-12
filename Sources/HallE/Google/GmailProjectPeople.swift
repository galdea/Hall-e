import Foundation

struct GmailProjectPerson: Codable, Hashable, Identifiable {
    let email: String
    let name: String
    var id: String { email.lowercased() }
}

/// Explicitly invoked, bounded Gmail metadata search. Only From/To/Cc
/// headers are requested; message bodies are neither fetched nor persisted.
struct GmailProjectPeople {
    typealias Fetch = (URLRequest) async throws -> (Data, URLResponse)
    var fetch: Fetch = { try await URLSession.shared.data(for: $0) }

    static func searchQuery(name: String, aliases: String, repositoryNames: [String] = []) -> String? {
        let terms = (name + "\n" + aliases).components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "-", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 4 && $0.count <= 80 && $0.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(.whitespaces).contains($0) } }
        let bases = terms.flatMap { $0.components(separatedBy: CharacterSet.whitespaces) }
            .map { $0.lowercased() }.filter { $0.count >= 5 }
        // Only expand with a nearby spelling from repository metadata already shown to this account.
        // Never insert the owner name, full repository path, or an arbitrary Gmail operator.
        let observed = repositoryNames.flatMap { fullName in
            (fullName.split(separator: "/").last.map(String.init) ?? "")
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
        }.filter { candidate in
            let lower = candidate.lowercased()
            return lower.count >= 5 && lower.count <= 32 && bases.contains {
                lower != $0 && lower.contains($0) && lower.count - $0.count <= 3
            }
        }
        let unique = Array(Set(terms)).sorted().prefix(6)
        let seen = Set(unique.map { $0.lowercased() })
        let evidence = Array(Set(observed.map { $0.lowercased() })).filter { !seen.contains($0) }.sorted().prefix(max(0, 6 - unique.count))
        let searchTerms = Array(unique) + evidence
        guard !searchTerms.isEmpty else { return nil }
        return "{" + searchTerms.map { "subject:\"\($0)\"" }.joined(separator: " ") + "}"
    }

    func search(accessToken: String, accountEmail: String, name: String, aliases: String,
                repositoryNames: [String] = []) async throws -> [GmailProjectPerson] {
        try await evidence(accessToken: accessToken, accountEmail: accountEmail, name: name,
                           aliases: aliases, repositoryNames: repositoryNames).people
    }

    struct Evidence: Equatable {
        var people: [GmailProjectPerson] = []
        var senders: Set<String> = []
    }

    func evidence(accessToken: String, accountEmail: String, name: String, aliases: String,
                  repositoryNames: [String] = []) async throws -> Evidence {
        var senders = Set<String>()
        guard let query = Self.searchQuery(name: name, aliases: aliases, repositoryNames: repositoryNames) else { return Evidence() }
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
                                 .init(name: "metadataHeaders", value: "Cc"),
                                 .init(name: "fields", value: "id,payload(headers(name,value))")]
            let result = try await request(detail.url!, token: accessToken)
            let headers = ((result["payload"] as? [String: Any])?["headers"] as? [[String: String]]) ?? []
            for header in headers where ["from", "to", "cc"].contains((header["name"] ?? "").lowercased()) {
                let addresses = Self.emailAddresses(header["value"] ?? "")
                // A copied address alone must never trigger a preselection.
                if header["name"]?.lowercased() == "from", addresses.count == 1, let sender = addresses.first {
                    senders.insert(sender)
                }
                for email in addresses where email.caseInsensitiveCompare(accountEmail) != .orderedSame {
                    people[email] = GmailProjectPerson(email: email, name: email)
                }
            }
        }
        return Evidence(people: people.values.sorted { $0.email < $1.email }, senders: senders)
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


/// Only explicitly selected addresses are saved, partitioned by Imba-Context account.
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
            try save(current)
        }
    }
    func remove(_ link: SetupMailLink) throws {
        try Self.lock.withLock {
            let current = try read()
            let kept = current.filter { !($0.scope == link.scope && $0.projectID == link.projectID && $0.person.id == link.person.id) }
            if kept.count != current.count { try save(kept) }
        }
    }
    private func save(_ links: [SetupMailLink]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(links).write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    private func read() throws -> [SetupMailLink] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([SetupMailLink].self, from: Data(contentsOf: file))
    }
}
