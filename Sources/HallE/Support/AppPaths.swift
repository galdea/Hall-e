import Foundation

/// Well-known on-disk locations for Imba-Context, all under Application Support.
enum AppPaths {
    static let productionBundleID = "cl.gabriel.hall-e"
    static let stagingBundleID = "cl.gabriel.hall-e.staging"
    static let isStaging = isStaging(bundleIdentifier: Bundle.main.bundleIdentifier)
    static let bundleID = bundleID(isStaging: isStaging)

    /// Pure seams so staging/production isolation is testable without a staging bundle.
    static func isStaging(bundleIdentifier: String?) -> Bool { bundleIdentifier == stagingBundleID }
    static func bundleID(isStaging: Bool) -> String { isStaging ? stagingBundleID : productionBundleID }
    static func appSupportDirectory(base: URL, isStaging: Bool) -> URL {
        base.appendingPathComponent(isStaging ? "Hall-e Staging" : "Hall-e", isDirectory: true)
    }

    /// User Application Support/Hall-e (container-resolved by App Sandbox).
    static var appSupport: URL {
        #if DEBUG
        if ProcessInfo.processInfo.environment["HALLE_DEBUG_FIXTURES"] == "1" {
            let root = ProcessInfo.processInfo.environment["HALLE_DEBUG_DATA_DIR"]
                .map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("Imba-Context-Preview-\(ProcessInfo.processInfo.processIdentifier)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return root
        }
        #endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupportDirectory(base: base, isStaging: isStaging)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// SQLite database file (WAL mode).
    static var databaseFile: URL {
        appSupport.appendingPathComponent("halle.sqlite")
    }

    /// Imported Google Desktop OAuth client (installed.*), 0600.
    static var googleClientFile: URL {
        appSupport.appendingPathComponent("google-client.json")
    }

    /// Editable project aliases / rules.
    static var aliasesFile: URL {
        appSupport.appendingPathComponent("aliases.json")
    }

    /// People directory (name → projects, emails, phones).
    static var peopleFile: URL {
        appSupport.appendingPathComponent("people.json")
    }

    /// User classification pins (event-id / recurring-series → project).
    static var userRulesFile: URL {
        appSupport.appendingPathComponent("user-rules.json")
    }

    /// Raw recordings live outside the Obsidian vault by default.
    static var recordingsDir: URL {
        let dir = appSupport.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// Ready-to-open full-context Markdown files (`<Project or General>/YYYY-MM-DD Title.md`)
    /// automatically materialized whenever a transcript finishes or syncs onto this Mac.
    static var transcriptsDir: URL {
        let dir = appSupport.appendingPathComponent("Transcripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// Per-session durable pipeline checkpoints (`DurablePipelines/<uuid>/pipeline-checkpoint.json`).
    static var durablePipelineDir: URL {
        let dir = appSupport.appendingPathComponent("DurablePipelines", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    static var vaultIndexFile: URL {
        appSupport.appendingPathComponent("vault-index.json")
    }

    /// Kept at the original filename so existing spend reservations remain in
    /// force after the ledger becomes provider-labelled.
    static var cloudTranscriptionSpendLedgerFile: URL {
        appSupport.appendingPathComponent("deepgram-spend-ledger.json")
    }

    /// Successful Deepgram responses, keyed by audio digest + request options.
    /// ADR 0001 requires raw responses to be reusable so normalization can be
    /// repeated without paying for a second transcription. The A/B gate and the
    /// full backfill therefore transcribe the same audio only once.
    /// Meeting photos fetched from the account service (ADR 0012 P1). In
    /// Caches, not Application Support: every byte here can be fetched again,
    /// so the system is free to reclaim it. The not-yet-uploaded ones are the
    /// other half of that story and live beside the calendar cache instead.
    static var accountPhotoCacheDir: URL {
        let dir = cachesRoot().appendingPathComponent("AccountPhotos", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// `Caches/Hall-e` (or `Hall-e Staging`), container-resolved under the App
    /// Sandbox, and the fixtures' own directory under test.
    static func cachesRoot() -> URL {
        #if DEBUG
        if ProcessInfo.processInfo.environment["HALLE_DEBUG_FIXTURES"] == "1" {
            return appSupport.appendingPathComponent("Caches", isDirectory: true)
        }
        #endif
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupportDirectory(base: base, isStaging: isStaging)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    static var deepgramResponseCacheDir: URL {
        let dir = backfillDirectory.appendingPathComponent("RawResponses", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    static var speechmaticsResponseCacheDir: URL {
        let dir = backfillDirectory.appendingPathComponent("SpeechmaticsRawResponses", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    static var elevenLabsResponseCacheDir: URL {
        let dir = backfillDirectory.appendingPathComponent("ElevenLabsRawResponses", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// Non-promoting A/B sample output. Nothing here is an active artifact.
    static var deepgramSampleDirectory: URL {
        let dir = backfillDirectory.appendingPathComponent("Samples", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    static var backfillDirectory: URL {
        let dir = appSupport.appendingPathComponent("Backfill", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// One JSON file per native-message payload. Per-message files avoid a
    /// shared append race between Chrome's short-lived native hosts.
    static var callMessageQueueDirectory: URL {
        let dir = appSupport.appendingPathComponent("CallCapture/Incoming", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// A stable, user-loadable copy of the bundled Chrome extension. Keeping it
    /// in Application Support avoids Chrome losing the extension whenever a
    /// signed Imba-Context app bundle is replaced during an upgrade.
    static var browserExtensionDirectory: URL {
        let dir = appSupport.appendingPathComponent("BrowserExtension", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }
}
