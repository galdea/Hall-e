import Foundation
import Testing
@testable import HallE

private final class InvitationsFixtureHTTP: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "invitations.example.invalid"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private func fixtureSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [InvitationsFixtureHTTP.self]
    return URLSession(configuration: config)
}

private func jsonBody(_ request: URLRequest) -> [String: Any] {
    var data = request.httpBody ?? Data()
    if data.isEmpty, let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
    }
    return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
}

private let goodToken = "0f8fad5b-d9cb-469f-a165-70867728950e-7c9e6679-7425-40de-944b-e07fc1f90ae7"

private func invitation(
    project: String? = "Atlas", inviterName: String? = "Nico", inviterEmail: String? = "nico@imba.example",
    requiresApproval: Bool = false
) -> PendingProjectInvitation {
    PendingProjectInvitation(
        invitationId: "inv-1", projectId: "p-1", projectName: project, ownerUserId: "u-owner",
        inviterEmail: inviterEmail, inviterName: inviterName, targetEmail: "ana@estudio.example",
        role: "member", requiresApproval: requiresApproval, createdAt: 1, expiresAt: 2
    )
}

private func inEnglish<T>(_ body: () -> T) -> T { PublicUICopy.$languageOverride.withValue("en", operation: body) }
private func inSpanish<T>(_ body: () -> T) -> T { PublicUICopy.$languageOverride.withValue("es", operation: body) }

@Suite("Project invitations · link and rules")
struct ProjectInvitationLinkTests {
    @Test func preservesLegacyInboxTokenCaseWithoutAcceptingPartialMatches() throws {
        let token = "Ab_-" + String(repeating: "q", count: 39)
        let url = try #require(URL(string: "halle://invite?t=\(token)"))
        #expect(ProjectInvitationLink.token(from: url) == token)
        #expect(ProjectInvitationLink.token(inPastedText: url.absoluteString) == token)
        #expect(ProjectInvitationLink.token(inPastedText: token + "x") == nil)
        #expect(ProjectInvitationLink.token(inPastedText: token + " " + goodToken) == nil)
    }

    /// The invitation says only what a member is handed today; meetings are not promised.
    @Test func theInvitationPromisesOnlyWhatAMemberCanRead() {
        for role in ["member", "admin", "guest"] {
            for language in ["en", "es"] {
                let texts = PublicUICopy.$languageOverride.withValue(language) {
                    [InvitationText.whatYouWillSee(role: role), InvitationText.whatTheyWillSee(role: role)]
                }
                for text in texts {
                    #expect(!text.lowercased().contains("meeting") && !text.lowercased().contains("reuni"), "\(text)")
                }
            }
        }
        let spanish = PublicUICopy.$languageOverride.withValue("es") {
            (InvitationText.whatYouWillSee(role: "member"), InvitationText.whatYouWillSee(role: "guest"),
             InvitationText.whatTheyWillSee(role: "member"))
        }
        #expect(spanish.0 == "Vas a ver el resumen, las tareas y los acuerdos del proyecto.")
        #expect(spanish.1 != spanish.0 && !spanish.1.contains("tareas"))
        #expect(spanish.2.contains("Nunca el audio ni el video"))
        #expect(PublicUICopy.$languageOverride.withValue("en") { InvitationText.whatYouWillSee(role: "member") }
            == "You will see the project's summary, tasks and agreements.")
    }

    @Test func aWellFormedLinkYieldsItsToken() throws {
        let url = try #require(URL(string: "halle://invite?t=\(goodToken)"))
        #expect(ProjectInvitationLink.token(from: url) == goodToken)
        #expect(ProjectInvitationLink.route(for: url) == .invitation(token: goodToken))
    }

    @Test(arguments: [
        "halle://invite",                                         // no token
        "halle://invite?t=",                                      // empty
        "halle://invite?t=abc",                                   // not a token
        "halle://invite?t=\(goodToken.uppercased())",             // wrong case
        "halle://invite?t=\(goodToken)x",                         // trailing junk
        "halle://invite?t=\(goodToken)&t=\(goodToken)",           // repeated
        "halle://invite?t=\(goodToken)&accept=1",                 // extra parameter
        "halle://invite?token=\(goodToken)",                      // wrong name
        "halle://invite/now?t=\(goodToken)",                      // a path
        "halle://invite?t=\(goodToken)#join",                     // a fragment
        "halle://user@invite?t=\(goodToken)",                     // credentials
        "halle://invite:80?t=\(goodToken)",                       // a port
        "halle://invite?t=\(goodToken)%0A",                       // encoded new line
        "halle://invite?t=..%2F..%2Fetc",                         // traversal-shaped
    ])
    func aDamagedInvitationLinkIsRefusedAndReportedAsBroken(_ raw: String) throws {
        let url = try #require(URL(string: raw))
        #expect(ProjectInvitationLink.token(from: url) == nil)
        #expect(ProjectInvitationLink.route(for: url) == .broken)
    }

    @Test(arguments: [
        "halle://pair?payload=abc",
        "halle://accept?t=\(goodToken)",
        "https://invite?t=\(goodToken)",
        "https://cuenta.example/i/\(goodToken)",
        "file:///tmp/invite",
    ])
    func otherLinksAreNotInvitations(_ raw: String) throws {
        let url = try #require(URL(string: raw))
        #expect(ProjectInvitationLink.token(from: url) == nil)
        #expect(ProjectInvitationLink.route(for: url) == .notAnInvitation)
    }

    @Test func aPastedCodeOrLinkYieldsItsToken() {
        #expect(ProjectInvitationLink.token(inPastedText: "  \(goodToken)\n") == goodToken)
        #expect(ProjectInvitationLink.token(inPastedText: "halle://invite?t=\(goodToken)") == goodToken)
        #expect(ProjectInvitationLink.token(inPastedText: "https://cuenta.example/i/\(goodToken)") == goodToken)
        #expect(ProjectInvitationLink.token(inPastedText: "hola") == nil)
        #expect(ProjectInvitationLink.token(inPastedText: "\(goodToken) \(goodToken)") == nil)
    }
}

@Suite("Project invitations · nobody joins without pressing Unirme")
struct InvitationLinkFlowTests {
    private typealias Event = InvitationLinkFlow.Event

    @Test func openingTheLinkSignedInOnlyAsksWhoInvites() {
        var flow = InvitationLinkFlow(token: goodToken)
        #expect(flow.handle(.arrived(signedIn: true)) == .loadPreview(token: goodToken))
        #expect(flow.state == .loading)
        #expect(flow.handle(.previewLoaded(invitation())) == .none)
        #expect(flow.state == .confirm(invitation()))
    }

    @Test func withoutASessionItAsksToSignInAndThenShowsTheSameCard() {
        var flow = InvitationLinkFlow(token: goodToken)
        #expect(flow.handle(.arrived(signedIn: false)) == .none)
        #expect(flow.state == .needsSignIn)
        #expect(flow.handle(.confirmPressed) == .none)
        #expect(flow.handle(.arrived(signedIn: true)) == .loadPreview(token: goodToken))
        _ = flow.handle(.previewLoaded(invitation()))
        #expect(flow.state == .confirm(invitation()))
    }

    @Test func onlyThePressOnTheConfirmCardJoins() {
        var flow = InvitationLinkFlow(token: goodToken)
        _ = flow.handle(.arrived(signedIn: true))
        _ = flow.handle(.previewLoaded(invitation()))
        #expect(flow.handle(.confirmPressed) == .accept(token: goodToken))
        #expect(flow.state == .joining(invitation()))
        // A second press, or the session being read again, does not join twice.
        #expect(flow.handle(.confirmPressed) == .none)
        #expect(flow.handle(.arrived(signedIn: true)) == .none)
        #expect(flow.handle(.acceptSucceeded(needsApproval: false)) == .none)
        #expect(flow.state == .joined(invitation(), needsApproval: false))
        #expect(flow.handle(.confirmPressed) == .none)
        #expect(flow.handle(.arrived(signedIn: true)) == .none)
    }

    /// Every sequence of up to five events that never includes the press: none may join.
    @Test func noSequenceWithoutThePressEverJoins() {
        let events: [Event] = [
            .arrived(signedIn: true), .arrived(signedIn: false), .previewLoaded(invitation()),
            .previewFailed(.offline("x")), .previewFailed(.otherEmail(signedInAs: "b@x.example")),
            .acceptSucceeded(needsApproval: false), .acceptFailed(.rateLimited), .retryPressed,
        ]
        var checked = 0
        func walk(_ flow: InvitationLinkFlow, depth: Int) {
            guard depth > 0 else { return }
            for event in events {
                var next = flow
                let effect = next.handle(event)
                checked += 1
                if case .accept = effect { Issue.record("\(event) joined without a press") }
                if case .joining = next.state { Issue.record("\(event) reached joining without a press") }
                if case .joined = next.state { Issue.record("\(event) reached joined without a press") }
                walk(next, depth: depth - 1)
            }
        }
        walk(InvitationLinkFlow(token: goodToken), depth: 5)
        #expect(checked > 30_000)
    }

    @Test func thePressDoesNothingUnlessTheInvitationIsOnScreen() {
        var flow = InvitationLinkFlow(token: goodToken)
        #expect(flow.handle(.confirmPressed) == .none)                    // still loading
        _ = flow.handle(.arrived(signedIn: true))
        #expect(flow.handle(.confirmPressed) == .none)                    // preview in flight
        _ = flow.handle(.previewFailed(.expired))
        #expect(flow.handle(.confirmPressed) == .none)                    // dead invitation
        #expect(flow.state == .failed(.expired))
    }

    @Test func anotherEmailIsSaidClearlyAndNeverJoins() {
        var flow = InvitationLinkFlow(token: goodToken)
        _ = flow.handle(.arrived(signedIn: true))
        _ = flow.handle(.previewFailed(.otherEmail(signedInAs: "otra@x.example")))
        #expect(flow.state == .failed(.otherEmail(signedInAs: "otra@x.example")))
        #expect(flow.handle(.retryPressed) == .none)
        #expect(flow.handle(.confirmPressed) == .none)
        // Signing in with the right account shows the card again.
        #expect(flow.handle(.arrived(signedIn: true)) == .loadPreview(token: goodToken))
    }

    @Test func aPassingFailureCanBeRetriedAndAFailedJoinNeedsANewPress() {
        var flow = InvitationLinkFlow(token: goodToken)
        _ = flow.handle(.arrived(signedIn: true))
        _ = flow.handle(.previewFailed(.offline("sin red")))
        #expect(flow.handle(.retryPressed) == .loadPreview(token: goodToken))
        _ = flow.handle(.previewLoaded(invitation()))
        _ = flow.handle(.confirmPressed)
        #expect(flow.handle(.acceptFailed(.rateLimited)) == .none)
        #expect(flow.state == .failed(.rateLimited))
        // Retrying shows the card again; it does not join by itself.
        #expect(flow.handle(.retryPressed) == .loadPreview(token: goodToken))
        _ = flow.handle(.previewLoaded(invitation()))
        #expect(flow.state == .confirm(invitation()))
    }

    @Test func aBrokenLinkShowsItsMessageAndAsksNothingOfTheService() {
        var flow = InvitationLinkFlow.brokenLink()
        #expect(flow.state == .failed(.noLongerValid))
        for event: Event in [.arrived(signedIn: true), .retryPressed, .confirmPressed, .previewLoaded(invitation())] {
            #expect(flow.handle(event) == .none)
        }
        #expect(flow.state == .failed(.noLongerValid))
    }

    @Test func aLateAnswerDoesNotOverwriteAnotherState() {
        var flow = InvitationLinkFlow(token: goodToken)
        _ = flow.handle(.arrived(signedIn: false))
        #expect(flow.handle(.previewLoaded(invitation())) == .none)
        #expect(flow.state == .needsSignIn)
        #expect(flow.handle(.acceptSucceeded(needsApproval: false)) == .none)
        #expect(flow.state == .needsSignIn)
    }
}

/// The driver the window uses, with the service replaced by counters.
@Suite("Project invitations · link card driver")
@MainActor
struct InvitationLinkModelTests {
    final class Calls { var previews = 0; var accepts = 0; var joined = 0; var opened: [String] = [] }

    private func services(
        _ calls: Calls, signedIn: Bool = true,
        signedInEmail: @escaping () -> String? = { "otra@x.example" },
        preview: Result<PendingProjectInvitation, ProjectContextClientError> = .success(invitation()),
        status: SharedProjectMembershipStatus = .active
    ) -> InvitationLinkServices {
        InvitationLinkServices(
            isSignedIn: { signedIn },
            signedInEmail: signedInEmail,
            preview: { _ in calls.previews += 1; return try preview.get() },
            accept: { _ in
                calls.accepts += 1
                return AcceptInvitationResponse(
                    ok: true, ownerUserId: "u-owner", projectId: "p-1", memberUserId: "u-me", role: .member,
                    status: status, historicalScope: .fromJoin, historyCutoffAt: nil, explicitItemIds: []
                )
            },
            joined: { _ in calls.joined += 1 },
            openProject: { calls.opened.append($0.ownerUserId + "/" + $0.projectId) }
        )
    }

    @Test func openingTheLinkPreviewsAndNeverAccepts() async {
        let calls = Calls()
        let model = InvitationLinkModel(flow: InvitationLinkFlow(token: goodToken), services: services(calls))
        model.arrive()
        await model.work?.value
        model.arrive()                      // the session is read again
        await model.work?.value
        model.retry()                       // nothing to retry
        #expect(model.state == .confirm(invitation()))
        #expect(calls.previews == 2)
        #expect(calls.accepts == 0)
        #expect(calls.joined == 0)
    }

    @Test func thePressAcceptsExactlyOnce() async {
        let calls = Calls()
        let model = InvitationLinkModel(flow: InvitationLinkFlow(token: goodToken), services: services(calls))
        model.arrive()
        await model.work?.value
        model.confirm()
        model.confirm()
        await model.work?.value
        model.confirm()
        #expect(calls.accepts == 1)
        #expect(calls.joined == 1)
        #expect(model.state == .joined(invitation(), needsApproval: false))
    }

    @Test func aJoinThatNeedsApprovalSaysSo() async {
        let calls = Calls()
        let model = InvitationLinkModel(flow: InvitationLinkFlow(token: goodToken),
                                        services: services(calls, status: .pendingApproval))
        model.arrive(); await model.work?.value
        model.confirm(); await model.work?.value
        #expect(model.state == .joined(invitation(), needsApproval: true))
    }

    @Test func withoutASessionNothingIsAskedOfTheService() async {
        let calls = Calls()
        let model = InvitationLinkModel(flow: InvitationLinkFlow(token: goodToken),
                                        services: services(calls, signedIn: false))
        model.arrive()
        model.confirm()
        await model.work?.value
        #expect(model.state == .needsSignIn)
        #expect(calls.previews == 0 && calls.accepts == 0)
    }

    /// The service is the one that says shared projects are off; the card reports it and never joins.
    @Test func sharedProjectsOffOnTheServiceIsSaidAndNeverJoins() async {
        let calls = Calls()
        let model = InvitationLinkModel(
            flow: InvitationLinkFlow(token: goodToken),
            services: services(calls, preview: .failure(.apiError(status: 403, code: "shared_projects_disabled")))
        )
        model.arrive(); await model.work?.value
        model.confirm()
        #expect(model.state == .failed(.featureOff))
        #expect(calls.accepts == 0)
        model.retry(); await model.work?.value
        #expect(calls.previews == 2 && calls.accepts == 0)
    }

    @Test func anotherEmailShowsTheSignedInAddressAndDoesNotAccept() async {
        let calls = Calls()
        let model = InvitationLinkModel(
            flow: InvitationLinkFlow(token: goodToken),
            services: services(calls, preview: .failure(.apiError(status: 403, code: "recipient_mismatch")))
        )
        model.arrive(); await model.work?.value
        model.confirm()
        #expect(model.state == .failed(.otherEmail(signedInAs: "otra@x.example")))
        #expect(calls.accepts == 0)
    }

    @Test func aBrokenLinkAsksNothing() async {
        let calls = Calls()
        let model = InvitationLinkModel(flow: .brokenLink(), services: services(calls))
        model.arrive(); model.confirm(); model.retry()
        await model.work?.value
        model.openJoinedProjectIfNeeded()
        #expect(model.state == .failed(.noLongerValid))
        #expect(calls.previews == 0 && calls.accepts == 0 && calls.opened.isEmpty)
    }

    @Test func closingOrOpeningAfterJoinFocusesProjectOnceAndGuardsAccountChange() async {
        let calls = Calls()
        var currentEmail: String? = "otra@x.example"
        let model = InvitationLinkModel(
            flow: InvitationLinkFlow(token: goodToken),
            services: services(calls, signedInEmail: { currentEmail })
        )
        model.arrive(); await model.work?.value
        model.openJoinedProjectIfNeeded()
        #expect(calls.opened.isEmpty)
        model.confirm(); await model.work?.value
        #expect(calls.joined == 1 && calls.opened.isEmpty)
        // Switching accounts before closing must not focus the old account's project.
        currentEmail = "distinta@x.example"
        model.openJoinedProjectIfNeeded()
        #expect(calls.opened.isEmpty)
        // Switching back allows focusing on close/open, and only once.
        currentEmail = "otra@x.example"
        model.openJoinedProjectIfNeeded()
        model.openJoinedProjectIfNeeded()
        #expect(calls.opened == ["u-owner/p-1"])
    }
}

@Suite("Project invitations · copy and untrusted text")
struct InvitationCopyTests {
    @Test func serverErrorsBecomeWhatThePersonCanDo() {
        func failure(_ status: Int, _ code: String) -> InvitationFailure {
            InvitationFailure(ProjectContextClientError.apiError(status: status, code: code), signedInAs: "yo@x.example")
        }
        #expect(failure(403, "recipient_mismatch") == .otherEmail(signedInAs: "yo@x.example"))
        #expect(failure(410, "invitation_expired") == .expired)
        #expect(failure(404, "invalid_invitation") == .noLongerValid)
        #expect(failure(403, "invitation_revoked") == .noLongerValid)
        #expect(failure(409, "invitation_already_consumed") == .noLongerValid)
        #expect(failure(409, "already_member") == .alreadyMember)
        #expect(failure(403, "shared_projects_disabled") == .featureOff)
        #expect(failure(429, "rate_limited") == .rateLimited)
        #expect(failure(401, "unauthorized") == .sessionExpired)
        #expect(InvitationFailure(ProjectContextClientError.membershipRevoked(projectId: "p", purgeCaches: false),
                                  signedInAs: nil) == .removedFromProject)
        if case .offline = InvitationFailure(URLError(.notConnectedToInternet), signedInAs: nil) {} else {
            Issue.record("a network error should read as offline")
        }
        if case .other = failure(500, "boom") {} else { Issue.record("an unknown error should still be shown") }
    }

    @Test func everyFailureHasATitleAndANextStepInBothLanguages() {
        let all: [InvitationFailure] = [
            .otherEmail(signedInAs: "yo@x.example"), .otherEmail(signedInAs: nil), .expired, .noLongerValid,
            .alreadyMember, .removedFromProject, .featureOff, .rateLimited, .sessionExpired,
            .offline("x"), .other("x"),
        ]
        for failure in all {
            let english = inEnglish { (failure.title, failure.detail) }
            let spanish = inSpanish { (failure.title, failure.detail) }
            #expect(!english.0.isEmpty && !english.1.isEmpty)
            #expect(!spanish.0.isEmpty && !spanish.1.isEmpty)
            #expect(english.0 != spanish.0, "title of \(failure) is not translated")
            #expect(english.1 != spanish.1, "detail of \(failure) is not translated")
        }
        let other = inSpanish { InvitationFailure.otherEmail(signedInAs: "yo@x.example").detail }
        #expect(other.contains("yo@x.example"))
        #expect(other.contains("No te uniste"))
    }

    @Test func invitationErrorCodesReadAsSentencesInBothLanguages() {
        let codes = [
            "invitation_not_found", "invitation_already_consumed", "invitation_revoked", "invitation_expired",
            "invalid_invitation", "recipient_mismatch", "already_member", "insufficient_role", "insufficient_scope",
            "invalid_target_email", "invalid_display_name", "invalid_cursor", "rate_limited", "project_not_found",
        ]
        for code in codes {
            let english = inEnglish { ProjectContextClientError.apiError(status: 400, code: code).localizedDescription }
            let spanish = inSpanish { ProjectContextClientError.apiError(status: 400, code: code).localizedDescription }
            #expect(!english.contains("HTTP") && !english.contains(code), "\(code) is shown raw")
            #expect(!spanish.contains("HTTP") && !spanish.contains(code), "\(code) is shown raw")
            #expect(english != spanish, "\(code) is not translated")
        }
        #expect(InvitationErrorCopy.message(forCode: "something_else") == nil)
        #expect(inEnglish { ProjectContextClientError.apiError(status: 500, code: "boom").localizedDescription }
            .contains("HTTP 500"))
    }

    @Test func theResultSaysTheTruthAboutEmail() {
        #expect(inSpanish { InviteResultCopy.created } == "Invitación creada. Copia el enlace y envíaselo.")
        for text in [inSpanish { InviteResultCopy.created }, inEnglish { InviteResultCopy.created },
                     inSpanish { InviteResultCopy.resent }, inEnglish { InviteResultCopy.resent }] {
            let lowered = text.lowercased()
            #expect(!lowered.contains("correo") && !lowered.contains("email") && !lowered.contains("enviada")
                && !lowered.contains("sent"))
        }
        let link = inSpanish { InviteResultCopy.copyable(url: "https://cuenta.example/i/\(goodToken)", token: goodToken) }
        #expect(link.value == "https://cuenta.example/i/\(goodToken)" && link.label == "Copiar enlace")
        for bad in [nil, "", "http://cuenta.example/i/x", "javascript:alert(1)", "no es un enlace"] as [String?] {
            let code = inSpanish { InviteResultCopy.copyable(url: bad, token: goodToken) }
            #expect(code.value == goodToken && code.label == "Copiar código")
        }
    }

    @Test func whoInvitesAlwaysShowsTheAddress() {
        #expect(inSpanish { InvitationText.headline(for: invitation()) } == "Nico (nico@imba.example) te invitó a Atlas")
        #expect(inEnglish { InvitationText.headline(for: invitation()) } == "Nico (nico@imba.example) invited you to Atlas")
        #expect(InvitationText.inviter(name: nil, email: "nico@imba.example") == "nico@imba.example")
        #expect(InvitationText.inviter(name: "   ", email: "nico@imba.example") == "nico@imba.example")
        // A name that is itself an address or a link is not shown as a name.
        #expect(InvitationText.inviter(name: "jefa@banco.example", email: "nico@imba.example") == "nico@imba.example")
        #expect(InvitationText.inviter(name: "ve a www.malo.example", email: "nico@imba.example") == "nico@imba.example")
        #expect(inSpanish { InvitationText.inviter(name: nil, email: nil) } == "Alguien")
    }

    @Test func textFromTheServiceIsOnePlainLineWithoutLinks() {
        #expect(InvitationText.line("Atlas\n\nurgente\t ya") == "Atlas urgente ya")
        #expect(InvitationText.line("Atlas\u{202E}sbl\u{200B}") == "Atlas sbl")
        #expect(InvitationText.line(String(repeating: "a", count: 500)).count == 120)
        #expect(InvitationText.line(nil) == "")
        #expect(inSpanish { InvitationText.projectName("Atlas") } == "Atlas")
        // Markdown is left as the characters it is; the views show it with Text(verbatim:).
        #expect(InvitationText.projectName("**Atlas** [x](y)") == "**Atlas** [x](y)")
        for hostile in ["Entra a https://malo.example", "paga en www.malo.example", "escribe a jefa@banco.example",
                        "ｗｗｗ．malo.example", "ww\u{200D}w.malo.example", "HTTP://MALO.EXAMPLE", nil, "", " \n "] {
            #expect(inSpanish { InvitationText.projectName(hostile) } == "un proyecto", "\(hostile ?? "nil")")
            #expect(inEnglish { InvitationText.projectName(hostile) } == "a project")
        }
        let hostile = invitation(project: "Atlas https://malo.example", inviterName: "x@y.example")
        #expect(inSpanish { InvitationText.headline(for: hostile) } == "nico@imba.example te invitó a un proyecto")
    }

    @Test func sentInvitationsReadPendingWithDaysLeftOrExpired() {
        let day: Double = 86_400_000
        let now: Double = 1_800_000_000_000
        func sent(_ status: ProjectInvitationStatus, expiresIn: Double) -> ProjectSentInvitation {
            ProjectSentInvitation(invitationId: "i", targetEmail: "ana@estudio.example", role: "member", status: status,
                                  createdAt: now - day, expiresAt: now + expiresIn, consumedAt: nil, revokedAt: nil)
        }
        func spanish(_ item: ProjectSentInvitation) -> String { inSpanish { SentInvitationStatusLabel.text(for: item, nowMs: now) } }
        func english(_ item: ProjectSentInvitation) -> String { inEnglish { SentInvitationStatusLabel.text(for: item, nowMs: now) } }
        #expect(spanish(sent(.live, expiresIn: 7 * day)) == "Pendiente · vence en 7 días")
        #expect(spanish(sent(.live, expiresIn: 2 * day + 1)) == "Pendiente · vence en 3 días")
        #expect(spanish(sent(.live, expiresIn: day)) == "Pendiente · vence en menos de un día")
        #expect(spanish(sent(.live, expiresIn: 60_000)) == "Pendiente · vence en menos de un día")
        #expect(english(sent(.live, expiresIn: 7 * day)) == "Pending · expires in 7 days")
        #expect(spanish(sent(.expired, expiresIn: -day)) == "Vencida")
        #expect(english(sent(.expired, expiresIn: -day)) == "Expired")
        // The service said live a while ago, but this Mac's clock has passed the expiry.
        let stale = sent(.live, expiresIn: -1)
        #expect(SentInvitationStatusLabel.effectiveStatus(stale, nowMs: now) == .expired)
        #expect(spanish(stale) == "Vencida")
        #expect(SentInvitationStatusLabel.isListed(sent(.live, expiresIn: day), nowMs: now))
        #expect(SentInvitationStatusLabel.isListed(sent(.expired, expiresIn: -day), nowMs: now))
        #expect(!SentInvitationStatusLabel.isListed(sent(.revoked, expiresIn: day), nowMs: now))
        #expect(!SentInvitationStatusLabel.isListed(sent(.consumed, expiresIn: day), nowMs: now))
        #expect(!SentInvitationStatusLabel.isListed(sent(.unknown, expiresIn: day), nowMs: now))
    }

    @Test func emailsAreSplitCleanedAndTheBadOnesReported() {
        let parsed = InviteEmailsInput.parse(" Ana@Estudio.example, beto@x.example;\n<caro@y.example> ana@estudio.example pepe, a@b ")
        #expect(parsed.valid == ["ana@estudio.example", "beto@x.example", "caro@y.example"])
        #expect(parsed.invalid == ["pepe", "a@b"])
        #expect(InviteEmailsInput.parse("  ,; ") == .init(valid: [], invalid: []))
    }
}

@Suite("Project invitations · client and decoding", .serialized)
struct ProjectInvitationsClientTests {
    private let origin = URL(string: "https://invitations.example.invalid")!

    private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private func createdJSON(_ extra: [String: Any] = [:]) -> [String: Any] {
        var base: [String: Any] = [
            "ok": true, "invitationId": "inv-1", "token": goodToken, "ownerUserId": "u-owner", "projectId": "p-1",
            "targetEmail": "ana@estudio.example", "role": "member", "historicalScope": "from_join",
            "historyCutoffAt": NSNull(), "explicitItemIds": [], "requiresApproval": false, "expiresAt": 1_800_000_000_000.0,
        ]
        extra.forEach { base[$0] = $1 }
        return base
    }

    private var pendingJSON: [String: Any] {
        [
            "invitationId": "inv-1", "projectId": "p-1", "projectName": "Atlas", "ownerUserId": "u-owner",
            "inviterEmail": "nico@imba.example", "inviterName": NSNull(), "targetEmail": "ana@estudio.example",
            "role": "member", "requiresApproval": true, "createdAt": 1.0, "expiresAt": 2.0,
        ]
    }

    @Test func createdInvitationDecodesWithAndWithoutLink() throws {
        let scope = SharedProjectHistoricalScope.fromJoin.rawValue
        let with = try JSONDecoder().decode(
            SharedProjectInvitationResponse.self,
            from: json(createdJSON(["historicalScope": scope, "url": "https://cuenta.example/i/\(goodToken)"]))
        )
        #expect(with.url == "https://cuenta.example/i/\(goodToken)")
        let without = try JSONDecoder().decode(SharedProjectInvitationResponse.self,
                                               from: json(createdJSON(["historicalScope": scope])))
        #expect(without.url == nil && without.token == goodToken)
    }

    @Test func sentListDecodesUnknownStatusesAndMissingCursor() throws {
        let data = json([
            "ok": true, "projectId": "p-1", "ownerUserId": "u-owner",
            "invitations": [
                ["invitationId": "a", "targetEmail": "a@x.example", "role": "member", "historicalScope": "from_join",
                 "requiresApproval": false, "status": "live", "createdAt": 1, "expiresAt": 2,
                 "consumedAt": NSNull(), "revokedAt": NSNull()],
                ["invitationId": "b", "targetEmail": "b@x.example", "role": "someday", "status": "paused",
                 "createdAt": 1, "expiresAt": 2, "revokedAt": 5],
            ],
        ])
        let page = try JSONDecoder().decode(ProjectSentInvitationsPage.self, from: data)
        #expect(page.nextCursor == nil)
        #expect(page.invitations.map(\.status) == [.live, .unknown])
        #expect(page.invitations[1].revokedAt == 5 && page.invitations[1].consumedAt == nil)
    }

    @Test func pendingPreviewRevokeAndNameDecode() throws {
        let page = try JSONDecoder().decode(PendingProjectInvitationsPage.self,
                                            from: json(["ok": true, "invitations": [pendingJSON], "nextCursor": "c1"]))
        #expect(page.nextCursor == "c1")
        #expect(page.invitations.first?.inviterName == nil && page.invitations.first?.requiresApproval == true)
        var nameless = pendingJSON
        nameless["projectName"] = NSNull()
        nameless.removeValue(forKey: "inviterEmail")
        let preview = try JSONDecoder().decode(ProjectInvitationPreviewResponse.self,
                                               from: json(["ok": true, "invitation": nameless]))
        #expect(preview.invitation.projectName == nil && preview.invitation.inviterEmail == nil)
        let revoked = try JSONDecoder().decode(
            RevokeProjectInvitationResponse.self,
            from: json(["ok": true, "projectId": "p-1", "ownerUserId": "u", "invitationId": "a", "status": "revoked", "revokedAt": 9])
        )
        #expect(revoked.status == .revoked)
        #expect(try JSONDecoder().decode(AccountDisplayNameResponse.self, from: json(["displayName": NSNull()])).displayName == nil)
        #expect(try JSONDecoder().decode(AccountDisplayNameResponse.self, from: json(["ok": true, "displayName": "Nico"])).displayName == "Nico")
    }

    @Test func createSendsTheSignInEmailAndFallsBackWhenItIsRefused() async throws {
        var bodies: [[String: Any]] = []
        let scope = SharedProjectHistoricalScope.fromJoin.rawValue
        InvitationsFixtureHTTP.handler = { request in
            let body = jsonBody(request)
            bodies.append(body)
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/account/v1/context/projects/p-1/invitations")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sesion")
            if body["inviterEmail"] != nil { return (400, self.json(["ok": false, "error": "invalid_inviter_email"])) }
            return (201, self.json(self.createdJSON(["historicalScope": scope, "url": "https://cuenta.example/i/\(goodToken)"])))
        }
        defer { InvitationsFixtureHTTP.handler = nil }
        let created = try await ProjectContextEngineClient.createInvitation(
            origin: origin, bearerToken: "sesion", projectId: "p-1",
            request: SharedProjectInvitationRequest(targetEmail: "Ana@Estudio.example", inviterEmail: " Nico@Imba.example "),
            session: fixtureSession()
        )
        #expect(created.url != nil)
        #expect(bodies.count == 2)
        #expect(bodies[0]["inviterEmail"] as? String == "nico@imba.example")
        #expect(bodies[0]["targetEmail"] as? String == "ana@estudio.example")
        #expect(bodies[1]["inviterEmail"] == nil)
    }

    @Test func createWithoutAKnownEmailSendsNoInviterAndOtherErrorsAreNotRetried() async throws {
        var count = 0
        InvitationsFixtureHTTP.handler = { request in
            count += 1
            #expect(jsonBody(request)["inviterEmail"] == nil)
            return (403, self.json(["ok": false, "error": "insufficient_scope"]))
        }
        defer { InvitationsFixtureHTTP.handler = nil }
        await #expect(throws: ProjectContextClientError.apiError(status: 403, code: "insufficient_scope")) {
            _ = try await ProjectContextEngineClient.createInvitation(
                origin: self.origin, bearerToken: "sesion", projectId: "p-1",
                request: SharedProjectInvitationRequest(targetEmail: "ana@estudio.example"), session: fixtureSession()
            )
        }
        #expect(count == 1)
    }

    @Test func listFollowsEveryPage() async throws {
        var cursors: [String?] = []
        InvitationsFixtureHTTP.handler = { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = items.first { $0.name == "cursor" }?.value
            cursors.append(cursor)
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/account/v1/context/projects/p-1/invitations")
            #expect(items.first { $0.name == "ownerUserId" }?.value == "u-owner")
            func row(_ id: String) -> [String: Any] {
                ["invitationId": id, "targetEmail": "\(id)@x.example", "role": "member", "status": "live",
                 "createdAt": 1, "expiresAt": 2]
            }
            let next: Any = cursor == nil ? "c1" as Any : (cursor == "c1" ? "c2" as Any : NSNull())
            return (200, self.json(["projectId": "p-1", "ownerUserId": "u-owner",
                                    "invitations": [row(cursor ?? "first")], "nextCursor": next]))
        }
        defer { InvitationsFixtureHTTP.handler = nil }
        let page = try await ProjectContextEngineClient.listInvitations(
            origin: origin, bearerToken: "sesion", projectId: "p-1", ownerUserId: "u-owner", session: fixtureSession()
        )
        #expect(cursors == [nil, "c1", "c2"])
        #expect(page.invitations.map(\.invitationId) == ["first", "c1", "c2"])
        #expect(page.nextCursor == nil)
    }

    @Test func aServiceThatNeverStopsPagingIsCutOff() async throws {
        var requests = 0
        InvitationsFixtureHTTP.handler = { _ in
            requests += 1
            return (200, self.json(["invitations": [], "nextCursor": "c\(requests)"]))
        }
        defer { InvitationsFixtureHTTP.handler = nil }
        let pending = try await ProjectContextEngineClient.pendingInvitations(
            origin: origin, bearerToken: "sesion", session: fixtureSession()
        )
        #expect(pending.isEmpty)
        #expect(requests == 20)
    }

    @Test func revokeResendPreviewAcceptAndNameUseTheirRoutes() async throws {
        var seen: [String] = []
        var bodies: [[String: Any]] = []
        let scope = SharedProjectHistoricalScope.fromJoin.rawValue
        InvitationsFixtureHTTP.handler = { request in
            let path = request.url!.path
            seen.append("\(request.httpMethod ?? "") \(path)")
            bodies.append(jsonBody(request))
            if path.hasSuffix("/resend") { return (200, self.json(self.createdJSON(["historicalScope": scope]))) }
            if path.hasSuffix("/invitations/inv-1") {
                return (200, self.json(["invitationId": "inv-1", "status": "revoked", "revokedAt": 3]))
            }
            if path.hasSuffix("/invitations/preview") { return (200, self.json(["ok": true, "invitation": self.pendingJSON])) }
            if path.hasSuffix("/invitations/accept") {
                return (200, self.json(["ok": true, "ownerUserId": "u-owner", "projectId": "p-1", "memberUserId": "u-me",
                                        "role": "member", "status": SharedProjectMembershipStatus.active.rawValue,
                                        "historicalScope": scope, "historyCutoffAt": NSNull(), "explicitItemIds": []]))
            }
            return (200, self.json(["ok": true, "displayName": request.httpMethod == "PUT" ? "Nico" as Any : NSNull()]))
        }
        defer { InvitationsFixtureHTTP.handler = nil }
        let session = fixtureSession()
        let revoked = try await ProjectContextEngineClient.revokeInvitation(
            origin: origin, bearerToken: "s", projectId: "p-1", invitationId: "inv-1", session: session)
        #expect(revoked.status == .revoked)
        _ = try await ProjectContextEngineClient.resendInvitation(
            origin: origin, bearerToken: "s", projectId: "p-1", invitationId: "inv-1", ownerUserId: "u-owner", session: session)
        let preview = try await ProjectContextEngineClient.previewInvitation(
            origin: origin, bearerToken: "s", token: goodToken, session: session)
        #expect(preview.projectName == "Atlas")
        let accepted = try await ProjectContextEngineClient.acceptInvitation(
            origin: origin, bearerToken: "s", invitationId: "inv-1", session: session)
        #expect(accepted.status == .active)
        #expect(try await ProjectContextEngineClient.displayName(origin: origin, bearerToken: "s", session: session) == nil)
        #expect(try await ProjectContextEngineClient.setDisplayName(
            origin: origin, bearerToken: "s", displayName: "Nico", session: session) == "Nico")
        #expect(seen == [
            "DELETE /account/v1/context/projects/p-1/invitations/inv-1",
            "POST /account/v1/context/projects/p-1/invitations/inv-1/resend",
            "POST /account/v1/context/invitations/preview",
            "POST /account/v1/context/invitations/accept",
            "GET /account/v1/context/profile/display-name",
            "PUT /account/v1/context/profile/display-name",
        ])
        #expect(bodies[1]["ownerUserId"] as? String == "u-owner")
        #expect(bodies[2]["token"] as? String == goodToken)
        #expect(bodies[3]["invitationId"] as? String == "inv-1" && bodies[3]["token"] == nil)
        #expect(bodies[5]["displayName"] as? String == "Nico")
    }

    @Test func aMalformedTokenOrIdNeverReachesTheService() async {
        var requests = 0
        InvitationsFixtureHTTP.handler = { _ in requests += 1; return (200, Data("{}".utf8)) }
        defer { InvitationsFixtureHTTP.handler = nil }
        let session = fixtureSession()
        await #expect(throws: ProjectContextClientError.apiError(status: 404, code: "invalid_invitation")) {
            _ = try await ProjectContextEngineClient.previewInvitation(
                origin: self.origin, bearerToken: "s", token: "../../accept", session: session)
        }
        await #expect(throws: ProjectContextClientError.self) {
            _ = try await ProjectContextEngineClient.acceptInvitation(
                origin: self.origin, bearerToken: "s", invitationId: "a/b", session: session)
        }
        await #expect(throws: ProjectContextClientError.self) {
            _ = try await ProjectContextEngineClient.revokeInvitation(
                origin: self.origin, bearerToken: "s", projectId: "p-1", invitationId: "../x", session: session)
        }
        #expect(requests == 0)
    }
}
