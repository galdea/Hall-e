import Foundation

/// Caches short-lived access tokens in memory (per account) and refreshes them
/// on demand using the Keychain-stored refresh token. Single-flight per account.
actor TokenStore {
    static let shared = TokenStore()

    private struct Entry {
        var accessToken: String
        var expiresAt: Date
    }

    private struct Refresh {
        let id = UUID()
        let task: Task<String, Error>
    }

    private var cache: [String: Entry] = [:]
    private var inFlight: [String: Refresh] = [:]
    private let exchange: (String) async throws -> TokenResponse

    init(exchange: @escaping (String) async throws -> TokenResponse = { refresh in
        guard let config = GoogleClientConfig.load() else { throw GoogleClientConfig.ConfigError.notImported }
        return try await GoogleOAuthClient(config: config).refresh(refreshToken: refresh)
    }) {
        self.exchange = exchange
    }

    func accessToken(for email: String) async throws -> String {
        if let e = cache[email], e.expiresAt.timeIntervalSinceNow > 60 {
            return e.accessToken
        }
        if let refresh = inFlight[email] { return try await refresh.task.value }
        let refresh = Refresh(task: Task { try await refreshToken(for: email) })
        inFlight[email] = refresh
        defer {
            if inFlight[email]?.id == refresh.id { inFlight[email] = nil }
        }
        return try await refresh.task.value
    }

    func seed(email: String, accessToken: String, expiresIn: Int?) {
        invalidate(email)
        let expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn ?? 3600))
        cache[email] = Entry(accessToken: accessToken, expiresAt: expiresAt)
    }

    func invalidate(_ email: String) {
        inFlight.removeValue(forKey: email)?.task.cancel()
        cache[email] = nil
    }

    private func refreshToken(for email: String) async throws -> String {
        let account = KeychainStore.googleRefreshAccount(email: email)
        guard let refresh = try await KeychainStore.getAsync(account: account) else {
            throw GoogleOAuthClient.OAuthError.invalidGrant
        }
        try Task.checkCancellation()
        let resp = try await exchange(refresh)
        try Task.checkCancellation()
        if let rotated = resp.refreshToken {
            // A removal or reauthorization may have replaced this secret while Google replied.
            guard try await KeychainStore.replaceAsync(rotated, account: account, expecting: refresh) else {
                throw GoogleOAuthClient.OAuthError.invalidGrant
            }
            try Task.checkCancellation()
        }
        let expiresAt = Date().addingTimeInterval(TimeInterval(resp.expiresIn ?? 3600))
        cache[email] = Entry(accessToken: resp.accessToken, expiresAt: expiresAt)
        return resp.accessToken
    }
}
