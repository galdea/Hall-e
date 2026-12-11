import Foundation
import AppKit

/// Hand-rolled Google OAuth 2.0 for native/desktop apps: PKCE + loopback
/// redirect. No Google SDK. Reads are the default. The editor can explicitly request event access.
struct GoogleOAuthClient {
    static let scope = "https://www.googleapis.com/auth/calendar.readonly"

    static let writeScope = "https://www.googleapis.com/auth/calendar.events"
    /// Opt-in incremental scope for selective project-context email digests (never requested by default).
    static let gmailReadOnlyScope = "https://www.googleapis.com/auth/gmail.readonly"

    static func hasReadAndWrite(_ granted: String?) -> Bool {
        let scopes = Set((granted ?? "").split(separator: " ").map(String.init))
        return scopes.contains(scope) && scopes.contains(writeScope)
    }

    static func hasGmailReadOnly(_ granted: String?) -> Bool {
        let scopes = Set((granted ?? "").split(separator: " ").map(String.init))
        return scopes.contains(gmailReadOnlyScope)
    }

    /// Installed-app OAuth requires a fresh request for the complete desired set.
    static func gmailScopeRequest(existing: String?) -> Set<String> {
        Set((existing ?? scope).split(separator: " ").map(String.init)).union([scope, gmailReadOnlyScope])
    }

    static func calendarWritingScopeRequest(existing: String?) -> Set<String> {
        Set((existing ?? scope).split(separator: " ").map(String.init)).union([scope, writeScope])
    }

    let config: GoogleClientConfig
    var requestedScopes: String = Self.scope
    var loginHint: String? = nil

    enum OAuthError: Error, LocalizedError {
        case stateMismatch
        case denied(String)
        case tokenExchangeFailed(String)
        case invalidGrant
        case network(String)

        var errorDescription: String? {
            switch self {
            case .stateMismatch: "Authorization state mismatch (possible tampering); try again."
            case .denied(let e): "Authorization was denied: \(e)."
            case .tokenExchangeFailed(let m): "Token exchange failed: \(m)."
            case .invalidGrant: "This account's authorization expired. Reconnect it."
            case .network(let m): "Network error: \(m)."
            }
        }
    }

    func buildAuthURL(pkce: PKCE, redirectURI: String) -> URL {
        var comps = URLComponents(string: config.authURI)!
        comps.queryItems = [
            .init(name: "client_id", value: config.clientId),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: requestedScopes),
            .init(name: "code_challenge", value: pkce.challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: pkce.state),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent select_account"),
        ]
        if let loginHint { comps.queryItems?.append(.init(name: "login_hint", value: loginHint)) }

        return comps.url!
    }

    /// Runs the full interactive add-account flow: open browser, await redirect,
    /// exchange the code. Returns the token response (with a refresh token).
    @MainActor
    func authorize() async throws -> TokenResponse {
        let pkce = PKCE()
        let server = LoopbackServer()
        defer { server.stop() }

        let port = try await server.start()
        let redirectURI = LoopbackServer.redirectURI(port: port)

        // Bridge the one-shot callback to async/await, with a 3-minute timeout.
        let result: LoopbackServer.CallbackResult = try await withCheckedThrowingContinuation { cont in
            let resumed = ResumeGuard()
            server.onCallback = { res in
                if resumed.tryResume() { cont.resume(returning: res) }
            }
            Task {
                try? await Task.sleep(nanoseconds: 180 * 1_000_000_000)
                if resumed.tryResume() {
                    cont.resume(throwing: OAuthError.denied("timed_out"))
                }
            }
            NSWorkspace.shared.open(buildAuthURL(pkce: pkce, redirectURI: redirectURI))
        }

        if let err = result.error { throw OAuthError.denied(err) }
        guard result.state == pkce.state else { throw OAuthError.stateMismatch }
        guard let code = result.code else { throw OAuthError.denied("no_code") }

        return try await exchangeCode(code, verifier: pkce.verifier, redirectURI: redirectURI)
    }

    func exchangeCode(_ code: String, verifier: String, redirectURI: String) async throws -> TokenResponse {
        try await postToken([
            "code": code,
            "client_id": config.clientId,
            "redirect_uri": redirectURI,
            "grant_type": "authorization_code",
            "code_verifier": verifier,
        ])
    }

    func refresh(refreshToken: String) async throws -> TokenResponse {
        try await postToken([
            "client_id": config.clientId,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token",
        ])
    }

    func tokenFields(_ grant: [String: String]) -> [String: String] {
        var fields = grant
        if !config.clientSecret.isEmpty { fields["client_secret"] = config.clientSecret }
        return fields
    }

    private func postToken(_ grant: [String: String]) async throws -> TokenResponse {
        let fields = tokenFields(grant)
        var req = URLRequest(url: URL(string: config.tokenURI)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? value)"
        }.joined(separator: "&").data(using: .utf8)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await PrivateHTTP.session.data(for: req)
        } catch {
            throw OAuthError.network(error.localizedDescription)
        }
        let http = response as? HTTPURLResponse
        if let http, http.statusCode == 200 {
            return try JSONDecoder().decode(TokenResponse.self, from: data)
        }
        if let oe = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data) {
            if oe.error == "invalid_grant" { throw OAuthError.invalidGrant }
            throw OAuthError.tokenExchangeFailed(oe.errorDescription ?? oe.error)
        }
        throw OAuthError.tokenExchangeFailed("HTTP \(http?.statusCode ?? -1)")
    }
}

extension CharacterSet {
    /// Allowed chars for an application/x-www-form-urlencoded value.
    static let urlQueryValueAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()
}

/// Ensures a checked continuation is resumed exactly once across the redirect
/// callback and the timeout task.
final class ResumeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func tryResume() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
