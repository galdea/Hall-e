import Foundation

/// Counts stay in memory. Only reviewed addresses enter a project or an invitation draft.
struct TeamSuggestion: Identifiable, Equatable {
    let email: String
    var name = ""
    var meetings = 0
    var accepted = 0
    var mail = false
    var sender = false
    var saved = false
    var id: String { email }
    var likely: Bool { accepted >= 2 && sender }

    static func suggestions(name: String, aliases: String, projectID: String?, agenda: [UnifiedEvent],
                            mail: GmailProjectPeople.Evidence, saved: [String], excluded: Set<String>,
                            now: Date = Date()) -> [Self] {
        func words(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
        }
        let phrases = ([name] + aliases.components(separatedBy: .newlines)).map(words).filter { $0.count >= 3 }
        let skip = Set(excluded.map { $0.lowercased() })
        var rows: [String: Self] = [:]
        func address(_ raw: String?) -> String? {
            guard let raw, let email = try? ProjectCreationInviteDraft.addresses([raw], owner: nil).first,
                  !skip.contains(email), !email.hasSuffix(".calendar.google.com"),
                  !["noreply", "no-reply", "mailer-daemon", "notifications"].contains(String(email.prefix { $0 != "@" }))
            else { return nil }
            return email
        }
        for raw in saved {
            if let email = address(raw) { rows[email, default: Self(email: email)].saved = true }
        }
        for person in mail.people {
            guard let email = address(person.email) else { continue }
            rows[email, default: Self(email: email)].mail = true
            rows[email]?.sender = mail.senders.contains(email)
        }
        var seen = Set<String>()
        for event in agenda where !event.isAllDay && event.status != "cancelled" && event.effectiveResponse != "declined" {
            if let assigned = event.projectId {
                guard assigned == projectID else { continue }
            } else {
                let title = " " + words(event.title) + " "
                guard phrases.contains(where: { title.contains(" " + $0 + " ") }) else { continue }
            }
            guard seen.insert(event.dedupKey).inserted else { continue }
            var counted = Set<String>()
            let attendees = event.attendees
            for attendee in attendees where !attendee.isSelf && attendee.responseStatus != "declined" {
                guard let email = address(attendee.email), email != event.winnerAccountEmail.lowercased(),
                      counted.insert(email).inserted else { continue }
                var row = rows[email, default: Self(email: email)]
                row.meetings += 1
                if event.endTs <= now && attendee.responseStatus == "accepted" && attendees.count <= 12 {
                    row.accepted += 1
                }
                if let label = attendee.name, label.lowercased() != email {
                    row.name = InvitationText.line(label, max: 64)
                }
                rows[email] = row
            }
        }
        return rows.values.sorted {
            if $0.likely != $1.likely { return $0.likely }
            if $0.meetings != $1.meetings { return $0.meetings > $1.meetings }
            if $0.saved != $1.saved { return $0.saved }
            return $0.email < $1.email
        }
    }

    /// Case- and diacritic-insensitive search across proposed contacts without disturbing `TeamChoice`.
    static func filter(_ rows: [Self], query: String) -> [Self] {
        let trimmed = query.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                    locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rows }
        return rows.filter { row in
            let name = row.name.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                        locale: Locale(identifier: "en_US_POSIX"))
            let email = row.email.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                          locale: Locale(identifier: "en_US_POSIX"))
            return name.contains(trimmed) || email.contains(trimmed)
        }
    }
}

struct TeamChoice: Equatable {
    var selected = Set<String>()
    var reviewed = false
    mutating func update(_ rows: [TeamSuggestion]) {
        selected.formIntersection(rows.map(\.email))
        // Once review begins, late results can never add recipients.
        if !reviewed { selected = Set(rows.filter(\.likely).map(\.email)) }
    }
    mutating func choose(_ email: String, _ enabled: Bool) {
        reviewed = true
        if enabled { selected.insert(email) } else { selected.remove(email) }
    }
}
