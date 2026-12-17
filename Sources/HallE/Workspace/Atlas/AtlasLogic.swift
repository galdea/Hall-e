import Foundation
import CoreGraphics

/// Where a project sits around the person: by how recently it had activity.
enum AtlasRing: Int, CaseIterable, Comparable, Sendable {
    case now, recent, paused
    static func < (a: AtlasRing, b: AtlasRing) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .now: PublicUICopy.text("Now", "Ahora")
        case .recent: PublicUICopy.text("Recently", "Hace poco")
        case .paused: PublicUICopy.text("On hold", "En pausa")
        }
    }
}

/// What the map, the table and the project sheet show about one project.
struct AtlasProject: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var meetings = 0
    var transcripts = 0
    var openActions = 0
    var people = 0
    var documents = 0
    var next: Date?
    var last: Date?
    var ring: AtlasRing = .paused
    var area: String?

    /// Drives the size of the project's circle on the map.
    var weight: Double { Double(meetings) + Double(documents) / 3 }
}

struct AtlasEdge: Identifiable, Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case mentions(Int), people(Int), repositories(Int)
        var text: String {
            switch self {
            case .mentions(let n):
                n == 1 ? PublicUICopy.text("Mentioned together in 1 note", "Mencionados juntos en 1 nota")
                       : PublicUICopy.text("Mentioned together in \(n) notes", "Mencionados juntos en \(n) notas")
            case .people(let n):
                n == 1 ? PublicUICopy.text("1 person in common", "1 persona en común")
                       : PublicUICopy.text("\(n) people in common", "\(n) personas en común")
            case .repositories(let n):
                n == 1 ? PublicUICopy.text("They share a repository", "Comparten un repositorio")
                       : PublicUICopy.text("They share \(n) repositories", "Comparten \(n) repositorios")
            }
        }
    }
    var a: String
    var b: String
    var confirmed: Bool
    var reasons: [Reason]
    var id: String { AtlasLogic.pairKey(a, b) }
    func other(than id: String) -> String { a == id ? b : a }
    func touches(_ id: String) -> Bool { a == id || b == id }
}

enum AtlasLogic {
    static let nowWindow: TimeInterval = 30 * 86_400
    static let recentWindow: TimeInterval = 120 * 86_400

    /// Ahora: a meeting ahead, or activity in the last 30 days. Hace poco: in
    /// the last 120. En pausa: everything else, including never.
    static func ring(next: Date?, last: Date?, now: Date) -> AtlasRing {
        if let next, next > now { return .now }
        guard let last else { return .paused }
        let age = now.timeIntervalSince(last)
        if age <= nowWindow { return .now }
        if age <= recentWindow { return .recent }
        return .paused
    }

    static func pairKey(_ a: String, _ b: String) -> String { a < b ? a + "|" + b : b + "|" + a }
    static func pair(_ key: String) -> (String, String)? {
        let parts = key.components(separatedBy: "|")
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    // MARK: Suggested connections

    struct Reference: Sendable { var id: String; var names: [String] }
    struct Note: Sendable { var projectID: String; var text: String }

    static func normalize(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
    }

    /// Names that can be looked for in a note without guessing: four letters or
    /// more, and not part of another project's name ("Imba" inside "Imba
    /// Context") or of the app's own name, which shows up in every note.
    static func searchableNames(_ projects: [Reference], reserved: [String]) -> [String: [String]] {
        let all = projects.flatMap { project in project.names.map { (project.id, normalize($0)) } }
        let blocked = reserved.map(normalize)
        var result: [String: [String]] = [:]
        for (id, name) in all where name.count >= 4 && !blocked.contains(where: { $0.contains(name) }) {
            let ambiguous = all.contains { other in other.0 != id && other.1.contains(name) }
            if !ambiguous { result[id, default: []].append(name) }
        }
        return result
    }

    /// How many of each project's notes name another project, per pair.
    static func mentionCounts(projects: [Reference], notes: [Note], reserved: [String]) -> [String: Int] {
        let names = searchableNames(projects, reserved: reserved)
        var counts: [String: Int] = [:]
        for note in notes {
            let text = normalize(note.text)
            for (id, candidates) in names where id != note.projectID {
                if candidates.contains(where: { containsWord($0, in: text) }) {
                    counts[pairKey(note.projectID, id), default: 0] += 1
                }
            }
        }
        return counts
    }

    static func containsWord(_ word: String, in text: String) -> Bool {
        var range = text.startIndex..<text.endIndex
        while let found = text.range(of: word, range: range) {
            let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
            let boundary: (Character?) -> Bool = { $0.map { !$0.isLetter && !$0.isNumber } ?? true }
            if boundary(before) && boundary(after) { return true }
            range = found.upperBound..<text.endIndex
        }
        return false
    }

    /// Pairs of projects that have the same value (a person, a repository) in
    /// common. A value that most projects share — the person's own colleague
    /// on every invite — says nothing, so it is ignored.
    static func sharedCounts(_ valuesByProject: [String: Set<String>]) -> [String: Int] {
        var owners: [String: [String]] = [:]
        for (project, values) in valuesByProject { for value in values { owners[value, default: []].append(project) } }
        let limit = max(3, valuesByProject.count / 2)
        var counts: [String: Int] = [:]
        for (_, projects) in owners where projects.count >= 2 && projects.count <= limit {
            let sorted = projects.sorted()
            for i in 0..<sorted.count { for j in (i + 1)..<sorted.count { counts[pairKey(sorted[i], sorted[j]), default: 0] += 1 } }
        }
        return counts
    }

    /// Confirmed connections first, then suggestions that were not dismissed.
    static func edges(projectIDs: Set<String>, mentions: [String: Int], people: [String: Int],
                      repositories: [String: Int], confirmed: [String], dismissed: [String]) -> [AtlasEdge] {
        var reasons: [String: [AtlasEdge.Reason]] = [:]
        for (key, n) in mentions.sorted(by: { $0.key < $1.key }) { reasons[key, default: []].append(.mentions(n)) }
        for (key, n) in people.sorted(by: { $0.key < $1.key }) { reasons[key, default: []].append(.people(n)) }
        for (key, n) in repositories.sorted(by: { $0.key < $1.key }) { reasons[key, default: []].append(.repositories(n)) }
        let confirmedSet = Set(confirmed), dismissedSet = Set(dismissed)
        var result: [AtlasEdge] = []
        for key in Set(reasons.keys).union(confirmedSet).sorted() {
            guard let (a, b) = pair(key), a != b, projectIDs.contains(a), projectIDs.contains(b) else { continue }
            let isConfirmed = confirmedSet.contains(key)
            if !isConfirmed && dismissedSet.contains(key) { continue }
            result.append(AtlasEdge(a: a, b: b, confirmed: isConfirmed, reasons: reasons[key] ?? []))
        }
        return result
    }

    // MARK: Layout

    /// Even spacing around a ring, starting at the top, for projects the person has not moved.
    static func defaultAngle(index: Int, count: Int) -> Double {
        -Double.pi / 2 + (Double(index) + 0.5) * 2 * Double.pi / Double(max(count, 1))
    }

    static func nodeRadius(weight: Double) -> CGFloat { 15 + CGFloat(min(11, sqrt(max(0, weight)) * 2.4)) }

    /// The scale and offset that put `focus` in the middle of `free` (the part
    /// of the map the sheet does not cover) while keeping `neighbours` in view.
    static func camera(focus: CGPoint, neighbours: [CGPoint], free: CGRect) -> (scale: CGFloat, offset: CGSize) {
        // Alone, a project only needs a gentle step forward, not a close-up.
        guard !neighbours.isEmpty else {
            return (1.12, CGSize(width: free.midX - focus.x * 1.12, height: free.midY - focus.y * 1.12))
        }
        var reach = CGSize(width: 90, height: 70)
        for point in neighbours {
            reach.width = max(reach.width, abs(point.x - focus.x) + 60)
            reach.height = max(reach.height, abs(point.y - focus.y) + 50)
        }
        let fit = min(free.width / 2 / reach.width, free.height / 2 / reach.height)
        let scale = min(1.35, max(0.9, fit))
        return (scale, CGSize(width: free.midX - focus.x * scale, height: free.midY - focus.y * scale))
    }

    // MARK: GitHub

    /// `github.com/owner/repo`, with or without scheme, `.git` or a trailing path.
    static func parseGitHub(_ input: String) -> (nameWithOwner: String, url: String)? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "www."] where value.lowercased().hasPrefix(prefix) { value.removeFirst(prefix.count) }
        guard value.lowercased().hasPrefix("github.com/") else { return nil }
        let parts = value.dropFirst("github.com/".count).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2 else { return nil }
        let owner = parts[0]
        var repo = parts[1]
        if repo.lowercased().hasSuffix(".git") { repo.removeLast(4) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard !owner.isEmpty, !repo.isEmpty, owner.count <= 39, repo.count <= 100,
              owner.unicodeScalars.allSatisfy(allowed.contains), repo.unicodeScalars.allSatisfy(allowed.contains),
              !owner.hasPrefix("."), repo != ".", repo != ".." else { return nil }
        return (owner + "/" + repo, "https://github.com/" + owner + "/" + repo)
    }
}
