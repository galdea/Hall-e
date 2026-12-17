import Foundation
import AppKit
import Observation

/// What the Workspace map adds on top of a project and that no other store
/// holds: its area, where the person left it on its ring, its logo, a one-line
/// description, and which connections were confirmed or dismissed.
///
/// Local to this Mac. It lives in its own file so account sync, which rewrites
/// `aliases.json`, never touches it; nothing here is uploaded or shared.
struct AtlasData: Codable, Equatable {
    struct Meta: Codable, Equatable {
        var area: String?
        /// Angle on the project's ring, in radians, once the person has moved it.
        var angle: Double?
        /// File name inside the logos folder.
        var logo: String?
        var phrase: String?
        var goal: String?
        var isEmpty: Bool { area == nil && angle == nil && logo == nil && phrase == nil && goal == nil }
    }
    var areas: [String] = []
    var projects: [String: Meta] = [:]
    /// Connections the person drew or accepted, as `AtlasLogic.pairKey`.
    var confirmed: [String] = []
    /// Suggestions the person said no to; they are not offered again.
    var dismissed: [String] = []
}

@MainActor @Observable
final class AtlasStore {
    static let shared = AtlasStore()

    private(set) var data: AtlasData
    private(set) var lastError: String?
    /// Bumped when a logo file changes, so views holding the image reload it.
    private(set) var logoRevision = 0
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let logosDirectory: URL
    @ObservationIgnored private var logoCache: [String: NSImage] = [:]

    init(file: URL = AppPaths.appSupport.appendingPathComponent("workspace-atlas.json"),
         logosDirectory: URL = AppPaths.appSupport.appendingPathComponent("workspace-logos", isDirectory: true)) {
        self.file = file
        self.logosDirectory = logosDirectory
        data = Self.read(file) ?? AtlasData()
    }

    private static func read(_ file: URL) -> AtlasData? {
        guard let raw = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(AtlasData.self, from: raw)
    }

    private func mutate(_ change: (inout AtlasData) -> Void) {
        var next = data
        change(&next)
        guard next != data else { return }
        data = next
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(next).write(to: file, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            lastError = nil
        } catch { lastError = error.localizedDescription }
    }

    func meta(_ projectID: String) -> AtlasData.Meta { data.projects[projectID] ?? .init() }

    private func update(_ projectID: String, _ change: (inout AtlasData.Meta) -> Void) {
        mutate { data in
            var meta = data.projects[projectID] ?? .init()
            change(&meta)
            data.projects[projectID] = meta.isEmpty ? nil : meta
        }
    }

    // MARK: Areas

    func setArea(_ area: String?, for projectID: String) {
        let clean = Self.clean(area)
        mutate { data in
            if let clean, !data.areas.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) { data.areas.append(clean) }
        }
        let stored = clean.flatMap { name in data.areas.first { $0.caseInsensitiveCompare(name) == .orderedSame } }
        update(projectID) { $0.area = stored }
    }

    @discardableResult func addArea(_ name: String) -> String? {
        guard let clean = Self.clean(name) else { return nil }
        if let existing = data.areas.first(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) { return existing }
        mutate { $0.areas.append(clean) }
        return clean
    }

    /// Removes the area; its projects go back to having none.
    func removeArea(_ name: String) {
        mutate { data in
            data.areas.removeAll { $0 == name }
            for (id, meta) in data.projects where meta.area == name {
                var copy = meta; copy.area = nil
                data.projects[id] = copy.isEmpty ? nil : copy
            }
        }
    }

    private static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return String(value.prefix(40))
    }

    // MARK: Position and text

    func setAngle(_ angle: Double?, for projectID: String) { update(projectID) { $0.angle = angle } }
    func setPhrase(_ phrase: String?, for projectID: String) { update(projectID) { $0.phrase = Self.cleanText(phrase) } }
    func setGoal(_ goal: String?, for projectID: String) { update(projectID) { $0.goal = Self.cleanText(goal) } }
    private static func cleanText(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return String(value.prefix(280))
    }

    // MARK: Connections

    func confirm(_ a: String, _ b: String) {
        let key = AtlasLogic.pairKey(a, b)
        mutate { data in
            data.dismissed.removeAll { $0 == key }
            if !data.confirmed.contains(key) { data.confirmed.append(key) }
        }
    }

    /// Removes a confirmed connection, or turns a suggestion down for good.
    func dismiss(_ a: String, _ b: String) {
        let key = AtlasLogic.pairKey(a, b)
        mutate { data in
            data.confirmed.removeAll { $0 == key }
            if !data.dismissed.contains(key) { data.dismissed.append(key) }
        }
    }

    // MARK: Logos

    func logo(for projectID: String) -> NSImage? {
        _ = logoRevision
        guard let name = meta(projectID).logo else { return nil }
        if let cached = logoCache[name] { return cached }
        guard let image = NSImage(contentsOf: logosDirectory.appendingPathComponent(name)) else { return nil }
        logoCache[name] = image
        return image
    }

    /// Stores a square PNG copy of the image, at most 256 px a side.
    func setLogo(_ image: NSImage, for projectID: String) throws {
        guard let png = Self.squarePNG(image, side: 256) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: logosDirectory, withIntermediateDirectories: true)
        let previous = meta(projectID).logo
        let name = UUID().uuidString.lowercased() + ".png"
        let url = logosDirectory.appendingPathComponent(name)
        try png.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        update(projectID) { $0.logo = name }
        removeLogoFile(previous)
        logoRevision += 1
    }

    func removeLogo(for projectID: String) {
        let previous = meta(projectID).logo
        update(projectID) { $0.logo = nil }
        removeLogoFile(previous)
        logoRevision += 1
    }

    private func removeLogoFile(_ name: String?) {
        guard let name, !name.contains("/") else { return }
        logoCache[name] = nil
        try? FileManager.default.removeItem(at: logosDirectory.appendingPathComponent(name))
    }

    static func squarePNG(_ image: NSImage, side: Int) -> Data? {
        guard image.size.width > 0, image.size.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        // Aspect-fill: crop the longer side around the centre.
        let scale = max(CGFloat(side) / image.size.width, CGFloat(side) / image.size.height)
        let drawn = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: NSRect(x: (CGFloat(side) - drawn.width) / 2, y: (CGFloat(side) - drawn.height) / 2,
                              width: drawn.width, height: drawn.height),
                   from: .zero, operation: .copy, fraction: 1)
        return rep.representation(using: .png, properties: [:])
    }
}
