import AppKit
import AuthenticationServices
import CryptoKit
import Foundation

// Sign-in as an account picker (ADR 0012 revision 3, I1).
//
// The browser flow is unchanged on the wire — `auth/browser/start` still hands
// back an authorization URL and a `pollToken`, and `auth/browser/finish` still
// takes that token plus the eight digits. What changes is who types the digits:
// with `returnTo:"mac"` the callback page redirects to
//
//     halle-auth://return?code=NNNNNNNN&ref=XXXXXXXXXXXXXXXX
//
// and `ASWebAuthenticationSession` hands that URL straight back to the app, so
// nobody copies a code. `ref` binds the callback to the attempt this Mac
// started: it is the first 16 characters of base64url(SHA-256(pollToken)), which
// the service can compute and a phisher who never saw our pollToken cannot. A
// callback whose `ref` does not match the pending attempt is dropped and the
// typed-code field stays on screen, which is also what happens when the session
// is cancelled or blocked.
//
// Nothing here registers a URL scheme in Info.plist: `ASWebAuthenticationSession`
// intercepts its own callback scheme, so the app never has to claim `halle-auth`
// system-wide — and so another app cannot deliver a callback to us.

/// The providers a browser sign-in can open an account picker for.
enum AccountSignInProvider: String, Sendable, CaseIterable {
    case google
    case microsoft

    /// The single authorization endpoint `auth/browser/start` is allowed to
    /// answer with for this provider. The old code pinned Google's; Microsoft
    /// gets the same treatment rather than a looser rule.
    var authorizationHost: String {
        switch self {
        case .google: return "accounts.google.com"
        case .microsoft: return "login.microsoftonline.com"
        }
    }

    var authorizationPath: String {
        switch self {
        case .google: return "/o/oauth2/v2/auth"
        case .microsoft: return "/common/oauth2/v2.0/authorize"
        }
    }

    /// `true` only for this provider's exact endpoint over HTTPS on the default
    /// port, with no credentials in the URL. A query string is the only part
    /// the service may choose.
    func accepts(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return c.scheme == "https" && c.host == authorizationHost && c.port == nil
            && c.user == nil && c.password == nil && c.path == authorizationPath
    }

    /// What the button says. Microsoft's own account picker covers Outlook,
    /// Hotmail and work or school accounts, so the button names the company.
    var buttonTitle: String {
        switch self {
        case .google: return PublicUICopy.text("Continue with Google", "Continuar con Google")
        case .microsoft: return PublicUICopy.text("Continue with Microsoft", "Continuar con Microsoft")
        }
    }

    var linkTitle: String {
        switch self {
        case .google: return PublicUICopy.text("Link Google", "Vincular Google")
        case .microsoft: return PublicUICopy.text("Link Microsoft", "Vincular Microsoft")
        }
    }
}

/// Parsing and verification of the `halle-auth://return` callback. Pure, so the
/// rule that decides whether a callback belongs to this Mac's attempt can be
/// tested without a browser.
enum AccountBrowserCallback {
    static let scheme = "halle-auth"
    static let host = "return"

    /// `ref` for an attempt: the first 16 characters of the base64url
    /// (unpadded) encoding of SHA-256 over the poll token.
    static func reference(for pollToken: String) -> String {
        let digest = SHA256.hash(data: Data(pollToken.utf8))
        let base64 = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return String(base64.prefix(16))
    }

    /// The eight digits when `url` is a callback for `pollToken`, and `nil` for
    /// anything else — a different attempt, a missing or mismatched `ref`, a
    /// malformed code. `nil` leaves the typed-code fallback on screen.
    static func code(from url: URL, pollToken: String) -> String? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == scheme, c.host?.lowercased() == host,
              let items = c.queryItems else { return nil }
        guard let code = items.first(where: { $0.name == "code" })?.value,
              code.range(of: "^[0-9]{8}$", options: .regularExpression) != nil,
              let ref = items.first(where: { $0.name == "ref" })?.value else { return nil }
        let expected = reference(for: pollToken)
        // Constant-time over equal lengths; a length mismatch is already a
        // mismatch and says nothing about the digest.
        guard ref.utf8.count == expected.utf8.count,
              zip(ref.utf8, expected.utf8).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else { return nil }
        return code
    }
}

/// The browser session, behind a protocol so the model can be driven in tests
/// without opening anything. `start` reports a callback URL, and reports a
/// failure for every other ending — cancelled, blocked, or finished in a way we
/// cannot read — because all of them mean the same thing to the UI: keep the
/// attempt and offer the typed code.
/// `start` answers whether the session opened at all. `false` means nothing is
/// on screen and no completion will arrive, so the caller falls back to the
/// system browser rather than asking for a code nobody was shown.
@MainActor
protocol AccountWebAuthenticating: AnyObject {
    func start(url: URL, callbackScheme: String, completion: @escaping @MainActor (URL?) -> Void) -> Bool
    func cancel()
}

/// `ASWebAuthenticationSession` with the browser's own cookies, so the user's
/// signed-in Google and Microsoft accounts appear in the picker. Ephemeral
/// would show an empty chooser and defeat the point of the slice.
@MainActor
final class AccountWebAuthentication: NSObject, AccountWebAuthenticating {
    private var session: ASWebAuthenticationSession?

    func start(url: URL, callbackScheme: String, completion: @escaping @MainActor (URL?) -> Void) -> Bool {
        cancel()
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { callback, _ in
            // The handler is not promised on the main thread, and everything it
            // touches is main-actor state.
            Task { @MainActor in completion(callback) }
        }
        session.prefersEphemeralWebBrowserSession = false
        session.presentationContextProvider = self
        self.session = session
        guard session.start() else {
            self.session = nil
            return false
        }
        return true
    }

    func cancel() {
        session?.cancel()
        session = nil
    }
}

extension AccountWebAuthentication: ASWebAuthenticationPresentationContextProviding {
    /// Imba-Context lives in the menu bar, so there is often no window at all. The
    /// workspace or Settings window when one is in front — the sign-in controls
    /// appear in both — and a detached anchor otherwise, which macOS accepts and
    /// which is better than refusing to sign in for want of a window.
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible } ?? ASPresentationAnchor()
    }
}
