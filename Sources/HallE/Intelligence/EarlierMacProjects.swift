import Darwin
import Foundation

/// Keep the old library intact and keep newly adopted project aliases out of the Mac-wide aliases.json.
struct EarlierMacProjects {
    struct Claim: Codable, Equatable {
        let owner: String
        var project: Project
    }

    struct Review: Equatable {
        let owner: String
        var projects: [Project] = []
        var conflicts = 0
    }

    enum Failure: LocalizedError {
        case changed, unavailable

        var errorDescription: String? {
            switch self {
            case .changed: PublicUICopy.text("The account or project directory changed. Review the import again.", "La cuenta o el directorio de proyectos cambió. Revisa la importación otra vez.")
            case .unavailable: PublicUICopy.text("Imba-Context could not read the project directory safely.", "Imba-Context no pudo leer el directorio de proyectos de forma segura.")
            }
        }
    }

    let file: URL

    private func read<T: Decodable>(_ type: [T].Type, from url: URL) throws -> [T] {
        let values: URLResourceValues
        do { values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.unavailable }
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    func claims() throws -> [Claim] { try read([Claim].self, from: file) }

    /// Every process checks the current ownership ledger under the same exclusive lock before publishing it.
    func transaction(_ update: (inout [Claim]) throws -> Void) throws -> [Claim] {
        let fd = open(file.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { _ = close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Failure.unavailable }
        defer { _ = flock(fd, LOCK_UN) }
        let original = try claims()
        var result = original
        try update(&result)
        if result != original { try JSONEncoder().encode(result).write(to: file, options: .atomic) }
        return result
    }

    /// IDs, visible names and historical project names all resolve project attachments in Imba-Context.
    static func keys(_ project: Project) -> Set<String> {
        Set(project.referenceNames.map {
            $0.precomposedStringWithCanonicalMapping
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        })
    }

    private static func safeComponent(_ text: String) -> Bool {
        let forbidden = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        return !text.isEmpty && !text.hasPrefix(".") && text.utf8.count <= 255 &&
            text == text.trimmingCharacters(in: .whitespacesAndNewlines) && text.rangeOfCharacter(from: forbidden) == nil
    }

    func sourceProjects(in profile: URL) throws -> [Project] {
        try read([Project].self, from: profile.appendingPathComponent("aliases.json"))
    }

    func review(source: [Project], direct: [Project], claims: [Claim], owner: String) -> Review {
        let occupied = Set((direct + claims.filter { $0.owner == owner }.map(\.project)).flatMap(Self.keys))
        var frequency = [String: Int]()
        for item in source {
            for key in Self.keys(item) { frequency[key, default: 0] += 1 }
        }
        var review = Review(owner: owner)
        let claimedIDs = Set(claims.map { $0.project.id })
        for project in source where !claimedIDs.contains(project.id) {
            let keys = Self.keys(project)
            // An equivalent existing record keeps its stable identity and needs no copy.
            if direct.contains(where: { $0.id == project.id && $0.name == project.name &&
                $0.isArchived == project.isArchived && Set($0.aliases) == Set(project.aliases) }) { continue }
            guard Self.safeComponent(project.id), Self.safeComponent(project.name),
                  !keys.contains(""), !keys.contains(where: { frequency[$0] != 1 }),
                  keys.isDisjoint(with: occupied) else {
                review.conflicts += 1
                continue
            }
            review.projects.append(project)
        }
        return review
    }
}
