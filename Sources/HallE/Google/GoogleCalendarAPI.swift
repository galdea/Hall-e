import Foundation

/// Stateless REST client for the Google Calendar API v3 over URLSession.
/// Access tokens come from `TokenStore`; handles one 401-refresh-retry and
/// surfaces rate-limit info for the caller's backoff.
struct GoogleCalendarAPI {
    let email: String
    let tokenStore: TokenStore

    enum APIError: Error, LocalizedError {
        case http(Int, String)
        case rateLimited(retryAfter: TimeInterval?)
        case apiNotEnabled(String)
        case forbidden(String)
        case decoding(String)
        case network(String)

        var errorDescription: String? {
            switch self {
            case .http(let c, let m): "Calendar API HTTP \(c): \(m)"
            case .rateLimited: "Calendar API rate limited — try again in a moment."
            case .apiNotEnabled:
                "Google Calendar API isn't enabled on this OAuth client's project. Enable it in Google Cloud Console (APIs & Services → Library → Google Calendar API → Enable), wait ~1 minute, then Add Account again."
            case .forbidden(let m): "Access denied by Google: \(m)"
            case .decoding(let m): "Failed to decode calendar response: \(m)"
            case .network(let m): "Network error: \(m)"
            }
        }
    }

    /// Extract Google's `error.message` and first `error.errors[].reason`.
    static func parseError(_ data: Data) -> (message: String, reason: String?) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let err = obj["error"] as? [String: Any] else {
            return (String(data: data, encoding: .utf8)?.prefix(200).description ?? "unknown", nil)
        }
        let message = err["message"] as? String ?? "unknown"
        let reason = (err["errors"] as? [[String: Any]])?.first?["reason"] as? String
            ?? (err["status"] as? String)
        return (message, reason)
    }

    private let base = "https://www.googleapis.com/calendar/v3"

    // MARK: - Endpoints

    func calendarList(includeHidden: Bool = false) async throws -> [CalendarListEntry] {
        var entries: [CalendarListEntry] = []
        var pageToken: String?
        repeat {
            var comps = URLComponents(string: "\(base)/users/me/calendarList")!
            comps.queryItems = [.init(name: "maxResults", value: "250")]
            if includeHidden { comps.queryItems?.append(.init(name: "showHidden", value: "true")) }
            if let pageToken { comps.queryItems?.append(.init(name: "pageToken", value: pageToken)) }
            let resp: CalendarListResponse = try await get(comps.url!)
            entries.append(contentsOf: resp.items ?? [])
            pageToken = resp.nextPageToken
        } while pageToken != nil
        return entries
    }

    func hasChanges(since: Date) async throws -> Bool {
        var components = URLComponents(string: "\(base)/calendars/primary/events")!
        components.queryItems = [
            .init(name: "updatedMin", value: ISO8601DateFormatter().string(from: since)),
            .init(name: "showDeleted", value: "true"),
            .init(name: "maxResults", value: "1"),
            .init(name: "fields", value: "items(id),nextPageToken")
        ]
        let page: EventsResponse = try await get(components.url!)
        return page.items?.isEmpty == false || page.nextPageToken != nil
    }

    /// Windowed events for one calendar, expanded to single instances.
    func events(calendarId: String, timeMin: Date, timeMax: Date) async throws -> [GEvent] {
        var events: [GEvent] = []
        var pageToken: String?
        let iso = ISO8601DateFormatter()
        repeat {
            var comps = URLComponents(string: "\(base)/calendars/\(calendarId.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? calendarId)/events")!
            comps.queryItems = [
                .init(name: "singleEvents", value: "true"),
                .init(name: "orderBy", value: "startTime"),
                .init(name: "timeMin", value: iso.string(from: timeMin)),
                .init(name: "timeMax", value: iso.string(from: timeMax)),
                .init(name: "maxResults", value: "250"),
                .init(name: "showDeleted", value: "false"),
            ]
            if let pageToken { comps.queryItems?.append(.init(name: "pageToken", value: pageToken)) }
            let resp: EventsResponse = try await get(comps.url!)
            events.append(contentsOf: resp.items ?? [])
            pageToken = resp.nextPageToken
        } while pageToken != nil
        return events
    }

    func bookingEvent(calendarID: String, eventID: String) async throws -> GEvent {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let cal = calendarID.addingPercentEncoding(withAllowedCharacters: allowed),
              let id = eventID.addingPercentEncoding(withAllowedCharacters: allowed) else { throw AccountAgendaError.invalidResponse }
        return try await get(URL(string: "\(base)/calendars/\(cal)/events/\(id)")!)
    }

    func confirmFree(ids: [String], from start: Date, to end: Date) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "timeMin": AccountMeeting.timestamp(start), "timeMax": AccountMeeting.timestamp(end),
            "items": ids.map { ["id": $0] }
        ])
        let result: GoogleBusyResponse = try await get(URL(string: "\(base)/freeBusy")!, body: body)
        try result.confirm(ids, start: start, end: end)
    }

    // MARK: - Transport

    private func get<T: Decodable>(_ url: URL, retryOn401: Bool = true, body: Data? = nil) async throws -> T {
        let token = try await tokenStore.accessToken(for: email)
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 30
        if let body {
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let data: Data, response: URLResponse
        do {
            (data, response) = try await PrivateHTTP.session.data(for: req)
        } catch {
            throw APIError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network("No HTTP response")
        }
        switch http.statusCode {
        case 200:
            do { return try JSONDecoder().decode(T.self, from: data) }
            catch { throw APIError.decoding(error.localizedDescription) }
        case 401 where retryOn401:
            await tokenStore.invalidate(email)
            return try await get(url, retryOn401: false, body: body)
        case 429:
            let retryAfter = (http.value(forHTTPHeaderField: "Retry-After")).flatMap { TimeInterval($0) }
            throw APIError.rateLimited(retryAfter: retryAfter)
        case 403:
            // 403 is usually "API not enabled" or a permission issue — NOT a rate
            // limit. Only treat the genuine rate-limit reasons as such.
            let (message, reason) = Self.parseError(data)
            switch reason {
            case "rateLimitExceeded", "userRateLimitExceeded", "dailyLimitExceeded":
                let retryAfter = (http.value(forHTTPHeaderField: "Retry-After")).flatMap { TimeInterval($0) }
                throw APIError.rateLimited(retryAfter: retryAfter)
            case "accessNotConfigured", "SERVICE_DISABLED":
                throw APIError.apiNotEnabled(message)
            default:
                throw APIError.forbidden(message)
            }
        default:
            let (message, _) = Self.parseError(data)
            throw APIError.http(http.statusCode, message)
        }
    }
}
