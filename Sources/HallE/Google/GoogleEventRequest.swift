import Foundation

enum GoogleCreationError: LocalizedError {
    case invalid(String), permission, rejected(String), uncertain
    var errorDescription: String? {
        switch self {
        case .invalid(let reason), .rejected(let reason): return reason
        case .permission: return "Check this calendar’s write access and authorize the selected Google account again."
        case .uncertain: return "Google could not confirm this save. Reopen the same organizer and check the saved request before creating another event."
        }
    }
}

struct GoogleEventRequest: Codable, Equatable {
    var id = UUID()
    var marker = UUID()
    var email: String
    var calendarID: String
    var title: String
    var start: Date
    var end: Date
    var timeZoneID: String
    var allDay: Bool
    var notes: String
    var guests: String

    var ownerPartition: String? = nil
    var acceptScheduleConflict: Bool? = nil
    var bookingEnd: Date {
        guard allDay, let zone = TimeZone(identifier: timeZoneID) else { return end }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(byAdding: .day, value: 1, to: end) ?? end
    }

    var eventID: String { id.uuidString.lowercased().replacingOccurrences(of: "-", with: "") }

    func guestAddresses() throws -> [String] {
        if guests.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
        let atom = #"[A-Za-z0-9!#$%&'*+/=?^_\x60{|}~-]+"#
        let label = #"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"#
        let pattern = #"^\#(atom)(?:\.\#(atom))*@\#(label)(?:\.\#(label))+$"#
        let items = guests.components(separatedBy: CharacterSet(charactersIn: ",;\n"))
        var seen = Set<String>(), addresses = [String]()
        for item in items {
            let email = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard email.utf8.count <= 254, (email.split(separator: "@").first?.utf8.count ?? 0) <= 64,
                  email.range(of: pattern, options: .regularExpression) != nil else {
                throw GoogleCreationError.invalid("Enter a valid email for each guest.")
            }
            if seen.insert(email.lowercased()).inserted { addresses.append(email) }
        }
        return addresses
    }

    func validated() throws -> GoogleEventRequest {
        var copy = self
        copy.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !copy.title.isEmpty else { throw GoogleCreationError.invalid("Enter an event title.") }
        guard copy.title.utf16.count <= 512 else { throw GoogleCreationError.invalid("Keep the event title to 512 characters or fewer.") }
        guard !email.isEmpty && !calendarID.isEmpty else { throw GoogleCreationError.permission }
        guard let zone = TimeZone(identifier: timeZoneID) else { throw GoogleCreationError.invalid("Choose a valid time zone.") }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        copy.start = allDay ? cal.startOfDay(for: start) : Date(timeIntervalSince1970: floor(start.timeIntervalSince1970))
        copy.end = allDay ? cal.startOfDay(for: end) : Date(timeIntervalSince1970: floor(end.timeIntervalSince1970))
        guard allDay ? copy.end >= copy.start : copy.end > copy.start else {
            throw GoogleCreationError.invalid("Check the end date and time.")
        }
        _ = try guestAddresses()
        return copy
    }

    func payload() throws -> Data {
        let draft = try validated()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: timeZoneID)!
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.calendar = cal
        fmt.timeZone = cal.timeZone
        fmt.dateFormat = allDay ? "yyyy-MM-dd" : "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        func bound(_ date: Date) -> [String: String] {
            allDay ? ["date": fmt.string(from: date)] : ["dateTime": fmt.string(from: date), "timeZone": timeZoneID]
        }
        let until = draft.bookingEnd
        var body: [String: Any] = ["id": eventID, "summary": draft.title, "start": bound(draft.start), "end": bound(until),
            "extendedProperties": ["private": ["halleRequest": marker.uuidString]]]
        if !notes.isEmpty { body["description"] = notes }
        let guests = try guestAddresses()
        if !guests.isEmpty { body["attendees"] = guests.map { ["email": $0] } }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
}

extension CalendarListEntry {
    var permitsNewEvent: Bool { ["owner", "writer", "writerWithoutPrivateAccess"].contains(accessRole ?? "") }
}

struct GoogleEventWriter {
    var token: (String) async throws -> String
    var invalidate: (String) async -> Void
    var transport: (URLRequest) async throws -> (Data, URLResponse) = { try await PrivateHTTP.session.data(for: $0) }
    private static func segment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~")))!
    }

    func create(_ draft: GoogleEventRequest, retry: Bool, lookupOnly: Bool = false,
                beforeInsert: () async throws -> Void = {}, checkIdentity: () async throws -> Void = {}) async throws -> GEvent {
        let payload = try draft.payload()
        let cal = Self.segment(draft.calendarID)
        let base = "https://www.googleapis.com/calendar/v3/"
        let events = base + "calendars/" + cal + "/events"
        func send(_ url: String, _ body: Data? = nil) async throws -> (Data, Int) {
            var req = URLRequest(url: URL(string: url)!)
            req.timeoutInterval = 30
            if let body {
                req.httpMethod = "POST"; req.httpBody = body
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            for attempt in 0...1 {
                let bearer: String
                do { bearer = try await token(draft.email) }
                catch GoogleOAuthClient.OAuthError.invalidGrant { throw GoogleCreationError.permission }
                try await checkIdentity()
                req.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
                let (data, response) = try await transport(req)
                guard let status = (response as? HTTPURLResponse)?.statusCode else { throw GoogleCreationError.uncertain }
                if status == 401 && attempt == 0 { await invalidate(draft.email); continue }
                return (data, status)
            }
            throw GoogleCreationError.permission
        }
        func check(_ status: Int, _ data: Data) throws {
            switch status {
            case 200...299: break
            case 401: throw GoogleCreationError.permission
            case 403:
                let (message, reason) = GoogleCalendarAPI.parseError(data)
                switch reason {
                case "rateLimitExceeded", "userRateLimitExceeded", "dailyLimitExceeded":
                    throw GoogleCreationError.rejected("Google's request limit was reached. Wait and try again.")
                case "insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT":
                    throw GoogleCreationError.permission
                default: throw GoogleCreationError.rejected("Google denied this action. " + message)
                }
            case 404: throw GoogleCreationError.rejected("The chosen calendar is no longer available.")
            case 400: throw GoogleCreationError.rejected("Google rejected the event. Check the dates and guest addresses.")
            case 429: throw GoogleCreationError.rejected("Google's request limit was reached. Wait and try again.")
            default: throw GoogleCreationError.uncertain
            }
        }
        func verify(_ bytes: Data) throws -> GEvent {
            let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
            let properties = object?["extendedProperties"] as? [String: [String: String]]
            guard properties?["private"]?["halleRequest"] == draft.marker.uuidString,
                  let event = try? JSONDecoder().decode(GEvent.self, from: bytes),
                  event.id == draft.eventID, event.status != "cancelled" else { throw GoogleCreationError.uncertain }
            return event
        }
        let resource = events + "/" + draft.eventID
        if retry {
            let (bytes, code) = try await send(resource)
            if code == 200 { return try verify(bytes) }
            if code != 404 { try check(code, bytes); throw GoogleCreationError.uncertain }
        }
        if lookupOnly { throw GoogleCreationError.uncertain }
        let (entry, status) = try await send(base + "users/me/calendarList/" + cal)
        try check(status, entry)
        let target = try JSONDecoder().decode(CalendarListEntry.self, from: entry)
        guard target.id == draft.calendarID && target.permitsNewEvent else {
            throw GoogleCreationError.rejected("This account can no longer write to the selected calendar.")
        }
        try await beforeInsert()
        let (response, code) = try await send(events + "?sendUpdates=all", payload)
        if code == 409 {
            let (existing, status) = try await send(resource)
            guard status == 200 else { throw GoogleCreationError.uncertain }
            return try verify(existing)
        }
        try check(code, response)
        return try verify(response)
    }
}
