import Foundation
import Testing
@testable import HallE

@Suite("Offline archive dry run against a verified backup")
struct MacArchiveBackupDryRunTests {
    enum Failure: Error { case invalidBackup, duplicateManifest, unexpectedOwnership, unexpectedImportedCopy, invalidStructure, invalidParts }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["HALLE_PRIVATE_BACKUP_DRY_RUN"] != nil))
    func readOnlyArchiveSourceAndPortablePayload() throws {
        let location = ProcessInfo.processInfo.environment["HALLE_PRIVATE_BACKUP_DRY_RUN"] ?? ""
        let url = URL(fileURLWithPath: location, isDirectory: true).standardizedFileURL
        guard url.deletingLastPathComponent().lastPathComponent == "Hall-e Local Backups",
              url.lastPathComponent.hasPrefix("pre-account-migration-"),
              url.resolvingSymlinksInPath().path == url.path,
              let receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: url.appendingPathComponent("verification.json"))) as? [String: Any],
              receipt["verified"] as? Bool == true else { throw Failure.invalidBackup }
        var seen = Set<UUID>()
        var tally = [String: Int]()
        for profile in ["Mac-Direct", "Mac-Sandbox"] {
            let root = url.appendingPathComponent(profile).appendingPathComponent("Recordings")
            let sessions = RecordingStore.sessions(in: root)
            tally[profile + "_manifests"] = sessions.count
            for session in sessions {
                guard seen.insert(session.id).inserted else { throw Failure.duplicateManifest }
                guard session.captureOwnerPartition == nil, session.accountImport == nil else { throw Failure.unexpectedOwnership }
                guard let source = MacArchiveSource.load(for: session, in: root) else {
                    tally["withoutCompletedSource", default: 0] += 1
                    continue
                }
                guard !source.transcript.source.hasPrefix("account-service") else { throw Failure.unexpectedImportedCopy }
                let payload = try MacArchivePayload(source.transcript)
                guard let upload = MacArchiveParts(payload) else { throw Failure.invalidParts }
                var textBytes = Data()
                var structuredBytes = Data()
                for part in upload.parts {
                    let encoded = Data(part.data.utf8)
                    guard !encoded.isEmpty, encoded.count <= MacArchiveParts.limit else { throw Failure.invalidParts }
                    if part.type == "text" { textBytes.append(encoded) } else { structuredBytes.append(encoded) }
                    tally["uploadParts", default: 0] += 1
                    tally["largestUploadPart"] = max(tally["largestUploadPart", default: 0], encoded.count)
                }
                guard MacArchivePayload.digest(textBytes) == payload.digest,
                      MacArchivePayload.digest(structuredBytes) == payload.structuredDigest,
                      textBytes.elementsEqual(payload.text.utf8), structuredBytes.elementsEqual(payload.structure.utf8)
                else { throw Failure.invalidParts }
                if max(textBytes.count, structuredBytes.count) > MacArchiveParts.limit {
                    tally["candidatesAboveSinglePart", default: 0] += 1
                }
                tally["validatedTransferForms", default: 0] += 2
                guard let form = try JSONSerialization.jsonObject(with: Data(payload.structure.utf8)) as? [String: Any],
                      Set(form.keys).isSubset(of: ["version","localeUsed","segments","words"]),
                      source.transcript.sessionID == session.id else { throw Failure.invalidStructure }
                tally[profile + "_eligible", default: 0] += 1
                if source.recovered { tally["historicalFallback", default: 0] += 1 }
                if session.transcriptStatus != .completed { tally["finishedDespiteManifest", default: 0] += 1 }
                tally["renderedBytes", default: 0] += payload.text.utf8.count
                tally["structuredBytes", default: 0] += payload.structure.utf8.count
                tally["largestRenderedBytes"] = max(tally["largestRenderedBytes", default: 0], payload.text.utf8.count)
                tally["largestStructuredBytes"] = max(tally["largestStructuredBytes", default: 0], payload.structure.utf8.count)
                tally["wordCount", default: 0] += source.transcript.words?.count ?? 0
            }
        }
        let json = try JSONSerialization.data(withJSONObject: tally, options: [.sortedKeys])
        print("HALLE_PRIVATE_BACKUP_AGGREGATE " + String(decoding: json, as: UTF8.self))
        #expect(seen.count == 84)
        #expect(tally["Mac-Direct_eligible"] == 75)
        #expect(tally["Mac-Sandbox_eligible"] == 1)
        #expect(tally["historicalFallback"] == 1)
        #expect(tally["withoutCompletedSource"] == 8)
        #expect(tally["finishedDespiteManifest"] == 2)
        #expect(tally["wordCount"] == 354515)
        #expect(tally["renderedBytes"] == 2753163)
        #expect(tally["validatedTransferForms"] == 152)
    }
}
