import Foundation
import Testing
@testable import HallE

@Suite("Project setup")
struct ProjectSetupTests {
    @Test func peopleSuggestionsUseExplicitNamesAliasesAndSearch() {
        let people = [
            Person(id: "one", name: "Ana", emails: ["ana@arriela.cl"]),
            Person(id: "two", name: "Beto", emails: ["beto@unrelated.cl"]),
            Person(id: "three", name: "Archived", emails: ["old@riela.cl"], isArchived: true),
        ]
        #expect(ProjectSetupPeople.candidates(people, name: "Riela", aliases: "Arriela", search: "").map(\.id) == ["one"])
        #expect(ProjectSetupPeople.candidates(people, name: "Riela", aliases: "", search: "").map(\.id) == ["one"])
        #expect(ProjectSetupPeople.candidates(people, name: "Riela", aliases: "", search: "beto").map(\.id) == ["two"])
    }

    @Test func onlySelectedPeopleArePersistedWithoutDuplicateLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("people.json")
        let initial = [Person(id: "one", name: "Ana"), Person(id: "two", name: "Beto")]
        try JSONEncoder().encode(initial).write(to: file)
        let store = PeopleStore(fileURL: file)
        try store.linkPeople(["one"], to: "project")
        try store.linkPeople(["one"], to: "project")
        let saved = try JSONDecoder().decode([Person].self, from: Data(contentsOf: file))
        #expect(saved.first { $0.id == "one" }?.projectIds == ["project"])
        #expect(saved.first { $0.id == "two" }?.projectIds == [])
        #expect(throws: PeopleLinkError.self) { try store.linkPeople(["missing"], to: "project") }
        try Data("bad json".utf8).write(to: file)
        #expect(throws: (any Error).self) { try store.linkPeople(["one"], to: "other") }
        #expect(try String(contentsOf: file, encoding: .utf8) == "bad json")
    }

    @Test func repositoryLookupPagesAllAffiliationsAndFiltersUntrustedURLs() throws {
        var calls: [[String]] = []
        let pages = [
            #"{"data":{"viewer":{"repositories":{"nodes":[{"nameWithOwner":"team/arriela-app","url":"https://github.com/team/arriela-app","isPrivate":true},{"nameWithOwner":"team/evil","url":"https://evil.example/team/evil","isPrivate":false}],"pageInfo":{"hasNextPage":true,"endCursor":"cursor-one"}}}}}"#,
            #"{"data":{"viewer":{"repositories":{"nodes":[{"nameWithOwner":"org/arriela","url":"https://github.com/org/arriela","isPrivate":true},{"nameWithOwner":"team/arriela-app","url":"https://github.com/team/arriela-app","isPrivate":true}],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}"#,
        ]
        let lookup = SetupRepositoryLookup(executable: { "/fake/gh" }, run: { _, args in
            calls.append(args)
            return (0, Data(pages[calls.count - 1].utf8))
        })
        let result = try lookup.lookup()
        #expect(result.repositories.map(\.nameWithOwner) == ["team/arriela-app", "org/arriela"])
        #expect(SetupRepositoryLookup.visible(result.repositories, name: "Riela", aliases: "", search: "").count == 2)
        #expect(!result.truncated)
        #expect(calls.count == 2)
        #expect(Array(calls[0].prefix(5)) == ["api", "graphql", "--method", "POST", "-f"])
        #expect(calls[0][5].contains("affiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER]"))
        #expect(calls[0][5].contains("ownerAffiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER]"))
        #expect(!calls[0].contains("--paginate"))
        #expect(Array(calls[1].suffix(2)) == ["-f", "cursor=cursor-one"])
        #expect(SetupRepositoryLookup.visible(result.repositories, name: "Riela", aliases: "Arriela", search: "").count == 2)
        #expect(SetupRepositoryLookup.visible(result.repositories, name: "Other", aliases: "", search: "arriela").count == 2)
        #expect(throws: SetupRepositoryError.self) { try SetupRepositoryLookup(executable: { nil }).lookup() }
        #expect(throws: SetupRepositoryError.self) {
            try SetupRepositoryLookup(executable: { "/fake/gh" }, run: { _, _ in (1, Data("run gh auth login".utf8)) }).lookup()
        }
    }

    @Test func repositoryLookupBoundsPaginationAndFailsClosedOnBadResponses() throws {
        var count = 0
        let bounded = SetupRepositoryLookup(executable: { "/fake/gh" }, run: { _, _ in
            count += 1
            let json = "{\"data\":{\"viewer\":{\"repositories\":{\"nodes\":[],\"pageInfo\":{\"hasNextPage\":true,\"endCursor\":\"cursor-\(count)\"}}}}}"
            return (0, Data(json.utf8))
        })
        #expect(try bounded.lookup().truncated)
        #expect(count == 10)
        let malformed = [
            #"{"errors":[{"message":"denied"}],"data":{"viewer":{"repositories":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}"#,
            #"{"data":{"viewer":{"repositories":{"nodes":[],"pageInfo":{"hasNextPage":true,"endCursor":null}}}}}"#,
            "not-json",
        ]
        for fixture in malformed {
            let lookup = SetupRepositoryLookup(executable: { "/fake/gh" }, run: { _, _ in (0, Data(fixture.utf8)) })
            #expect(throws: SetupRepositoryError.self) { try lookup.lookup() }
        }
        let repeated = SetupRepositoryLookup(executable: { "/fake/gh" }, run: { _, _ in
            (0, Data(#"{"data":{"viewer":{"repositories":{"nodes":[],"pageInfo":{"hasNextPage":true,"endCursor":"same"}}}}}"#.utf8))
        })
        #expect(throws: SetupRepositoryError.self) { try repeated.lookup() }
    }

    @Test func repeatDiscoveryRequiresExplicitAccountScopedOptIn() throws {
        let suite = "halle-setup-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = SetupSuggestionPreferences(defaults: defaults)
        defaults.set(true, forKey: "project-setup.repositories.account-a") // list-only consent
        #expect(!preferences.repositories(scope: "account-a"))
        #expect(preferences.gmail(scope: "account-a") == nil)
        preferences.setRepositories(true, scope: "account-a")
        preferences.setGmail("one@example.test", scope: "account-a")
        #expect(preferences.repositories(scope: "account-a"))
        #expect(preferences.gmail(scope: "account-a") == "one@example.test")
        #expect(!preferences.repositories(scope: "account-b"))
        #expect(preferences.gmail(scope: "account-b") == nil)
        preferences.setRepositories(true, scope: "local")
        preferences.setGmail("local@example.test", scope: "local")
        #expect(!preferences.repositories(scope: "local"))
        #expect(preferences.gmail(scope: "local") == nil)
        preferences.setGmail(nil, scope: "account-a")
        #expect(preferences.gmail(scope: "account-a") == nil)
    }

    @Test func repositoryLinksPersistOnlyForChosenScopeAndProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SetupRepositoryStore(file: root.appendingPathComponent("repos.json"))
        let repo = SetupRepository(nameWithOwner: "team/arriela", url: "https://github.com/team/arriela", isPrivate: true)
        try store.add([repo], scope: "account-a", projectID: "project")
        try store.add([repo], scope: "account-a", projectID: "project")
        #expect(try store.links(scope: "account-a", projectID: "project").count == 1)
        #expect(try store.links(scope: "account-b", projectID: "project").isEmpty)
        #expect(try store.links(scope: "account-a", projectID: "another").isEmpty)
    }
    @Test func gmailScopeRequestPreservesExistingCalendarWrite() {
        let existing = GoogleOAuthClient.scope + " " + GoogleOAuthClient.writeScope
        let request = GoogleOAuthClient.gmailScopeRequest(existing: existing)
        #expect(request.contains(GoogleOAuthClient.scope))
        #expect(request.contains(GoogleOAuthClient.writeScope))
        #expect(request.contains(GoogleOAuthClient.gmailReadOnlyScope))
        let writing = GoogleOAuthClient.calendarWritingScopeRequest(existing: request.sorted().joined(separator: " "))
        #expect(writing.contains(GoogleOAuthClient.gmailReadOnlyScope))
        #expect(writing.contains(GoogleOAuthClient.writeScope))
    }

    @Test func gmailDiscoveryRequestsOnlyHeadersAndNeverReturnsOwnAddress() async throws {
        var requests: [URLRequest] = []
        let finder = GmailProjectPeople(fetch: { request in
            requests.append(request)
            let data: Data
            if request.url!.path.hasSuffix("/messages") {
                data = Data(#"{"messages":[{"id":"abc123"}]}"#.utf8)
            } else {
                data = Data(#"{"payload":{"headers":[{"name":"From","value":"Ana <ana@arriela.cl>"},{"name":"To","value":"Me <me@example.test>, Beto <beto@example.test>"},{"name":"Subject","value":"Arriela"}],"body":{"data":"SHOULD_NOT_BE_READ"}}}"#.utf8)
            }
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let people = try await finder.search(accessToken: "test-only", accountEmail: "me@example.test", name: "Riela", aliases: "Arriela")
        #expect(people.map(\.email) == ["ana@arriela.cl", "beto@example.test"])
        #expect(requests.count == 2)
        let list = try #require(URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false))
        #expect(list.queryItems?.first(where: { $0.name == "q" })?.value?.contains("subject:\"Arriela\"") == true)
        let detail = try #require(URLComponents(url: requests[1].url!, resolvingAgainstBaseURL: false))
        #expect(detail.queryItems?.first(where: { $0.name == "format" })?.value == "metadata")
        #expect(detail.queryItems?.first(where: { $0.name == "fields" })?.value == "id,payload(headers(name,value))")
        #expect(Set(detail.queryItems?.filter { $0.name == "metadataHeaders" }.compactMap(\.value) ?? []) == ["From", "To", "Cc"])
        #expect(GmailProjectPeople.searchQuery(name: #"bad" OR *"#, aliases: "") == nil)
    }

    @Test func gmailNearNameRequiresLocalRepositoryEvidenceAndNeverBroadensToOtherTerms() async throws {
        let query = try #require(GmailProjectPeople.searchQuery(name: "Riela", aliases: "",
            repositoryNames: ["synthetic-owner/arriela-app", "other/unrelated", "other/arrielaextra", "other/ri"]))
        #expect(query.contains(#"subject:"riela""#) || query.contains(#"subject:"Riela""#))
        #expect(query.contains(#"subject:"arriela""#))
        #expect(!query.contains("synthetic-owner") && !query.contains("unrelated") && !query.contains("arrielaextra"))
        #expect(GmailProjectPeople.searchQuery(name: "Rie", aliases: "", repositoryNames: ["owner/arriela"]) == nil)
        #expect(GmailProjectPeople.searchQuery(name: #"" OR *"#, aliases: "", repositoryNames: ["owner/arriela"]) == nil)
        let noEvidence = try #require(GmailProjectPeople.searchQuery(name: "Riela", aliases: ""))
        #expect(!noEvidence.lowercased().contains("arriela"))
        var checkedQuery = false
        let finder = GmailProjectPeople(fetch: { request in
            let url = try #require(request.url)
            if url.path.hasSuffix("/messages") {
                let sent = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
                checkedQuery = sent.contains(#"subject:"arriela""#)
                return (Data(checkedQuery ? #"{"messages":[{"id":"abc123"}]}"#.utf8 : #"{"messages":[]}"#.utf8),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            return (Data(#"{"payload":{"headers":[{"name":"From","value":"ana@arriela.test"}]}}"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let people = try await finder.search(accessToken: "synthetic", accountEmail: "me@example.test",
            name: "Riela", aliases: "", repositoryNames: ["owner/arriela-app"])
        #expect(checkedQuery && people.map(\.email) == ["ana@arriela.test"])
    }

    @Test func selectedMailPeopleRemainAccountPartitioned() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SetupMailStore(file: root.appendingPathComponent("mail.json"))
        let selected = GmailProjectPerson(email: "ana@example.test", name: "ana@example.test")
        try store.add([selected], scope: "a", projectID: "project")
        try store.add([selected], scope: "a", projectID: "project")
        #expect(try store.links(scope: "a", projectID: "project").map(\.person) == [selected])
        #expect(try store.links(scope: "b", projectID: "project").isEmpty)
        try store.add([selected], scope: "a", projectID: "other")
        try store.add([selected], scope: "b", projectID: "project")
        let link = try #require(try store.links(scope: "a", projectID: "project").first)
        try store.remove(link)
        try store.remove(link)
        #expect(try store.links(scope: "a", projectID: "project").isEmpty)
        #expect(try store.links(scope: "a", projectID: "other").count == 1)
        #expect(try store.links(scope: "b", projectID: "project").count == 1)
    }

    @Test func explicitlyLoadedRepositoryMetadataIsScopedRemovableAndAttributed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SetupRepositoryStore(file: root.appendingPathComponent("repos.json"))
        let repo = SetupRepository(nameWithOwner: "team/repo", url: "https://github.com/team/repo", isPrivate: true)
        try store.add([repo], scope: "account-a", projectID: "project")
        #expect(try store.links(scope: "account-a", projectID: "project").first?.metadata == nil)
        let lookup = SetupRepositoryMetadataLookup(executable: { "/fake/gh" }, run: { _, args in
            #expect(args == ["api", "--method", "GET", "repos/team/repo"])
            return (0, Data(#"{"full_name":"team/repo","html_url":"https://github.com/team/repo","description":"Synthetic project","default_branch":"main","language":"Swift"}"#.utf8))
        })
        let metadata = try lookup.fetch(repo, now: Date(timeIntervalSince1970: 0))
        try store.setMetadata(metadata, scope: "account-a", projectID: "project", repositoryID: repo.id)
        #expect(try store.links(scope: "account-b", projectID: "project").isEmpty)
        #expect(try store.links(scope: "account-a", projectID: "other").isEmpty)
        let links = try store.links(scope: "account-a", projectID: "project")
        let project = Project(id: "project", name: "Project", aliases: [])
        let builder = ProjectKnowledgeContextBuilder()
        func context(_ enabled: Bool) -> ProjectAssistantContext {
            builder.build(project: project, vaultDocuments: [], actions: [], meetings: [], sources: [],
                          sourceDocuments: [], includeRawTranscripts: false, includeExternalContent: enabled,
                          repositoryMetadata: links)
        }
        #expect(!context(false).markdown.contains("Synthetic project"))
        let allowed = context(true)
        #expect(allowed.markdown.contains("Synthetic project"))
        #expect(allowed.markdown.contains("https://github.com/team/repo"))
        #expect(allowed.citations.first?.sourceLabel == "GitHub repository metadata")
        try store.remove(scope: "account-a", projectID: "project", repositoryID: repo.id)
        #expect(try store.links(scope: "account-a", projectID: "project").isEmpty)
        #expect(throws: SetupRepositoryError.self) {
            try store.setMetadata(metadata, scope: "account-a", projectID: "project", repositoryID: repo.id)
        }
        let wrongRepo = SetupRepositoryMetadataLookup(executable: { "/fake/gh" }, run: { _, _ in
            (0, Data(#"{"full_name":"other/repo","html_url":"https://github.com/other/repo"}"#.utf8))
        })
        #expect(throws: SetupRepositoryError.self) { try wrongRepo.fetch(repo) }
    }

    @Test func discoverySavesDetailsOnlyForSelectedRepositoriesAndKeepsLegacyLinks() throws {
        let json = #"{"data":{"viewer":{"repositories":{"nodes":[{"nameWithOwner":"team/selected","url":"https://github.com/team/selected","isPrivate":true,"description":"Selected context","defaultBranchRef":{"name":"main"},"primaryLanguage":{"name":"Swift"}},{"nameWithOwner":"team/other","url":"https://github.com/team/other","isPrivate":true,"description":"Unselected"}],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}"#
        let lookup = SetupRepositoryLookup(executable: { "/fake/gh" }, run: { _, args in
            #expect(args[5].contains("defaultBranchRef"))
            return (0, Data(json.utf8))
        })
        let repos = try lookup.lookup().repositories
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("repos.json")
        try Data(#"[{"scope":"a","projectID":"p","repository":{"nameWithOwner":"team/legacy","url":"https://github.com/team/legacy","isPrivate":true}}]"#.utf8).write(to: file)
        let store = SetupRepositoryStore(file: file)
        try store.add([repos[0]], scope: "a", projectID: "p")
        let saved = try store.links(scope: "a", projectID: "p")
        #expect(saved.count == 2)
        #expect(saved.first { $0.repository.id == "team/legacy" }?.metadata == nil)
        #expect(saved.first { $0.repository.id == "team/selected" }?.metadata?.description == "Selected context")
        #expect(saved.first { $0.repository.id == "team/selected" }?.metadata?.defaultBranch == "main")
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("Unselected"))
    }

    @Test func selectedAssociationsAreIncludedOnlyWithExternalContentPermission() {
        let project = Project(id: "project", name: "Project", aliases: [])
        let builder = ProjectKnowledgeContextBuilder()
        let denied = builder.build(project: project, vaultDocuments: [], actions: [], meetings: [], sources: [],
                                   sourceDocuments: [], includeRawTranscripts: false, includeExternalContent: false,
                                   selectedPeople: ["ana@example.test"], selectedRepositories: ["team/repo"])
        #expect(!denied.markdown.contains("ana@example.test"))
        #expect(!denied.markdown.contains("team/repo"))
        let allowed = builder.build(project: project, vaultDocuments: [], actions: [], meetings: [], sources: [],
                                    sourceDocuments: [], includeRawTranscripts: false, includeExternalContent: true,
                                    selectedPeople: ["ana@example.test"], selectedRepositories: ["team/repo"])
        #expect(allowed.markdown.contains("ana@example.test"))
        #expect(allowed.markdown.contains("team/repo"))
        #expect(allowed.markdown.contains("not evidence of an invitation"))
    }

}
