import Foundation
import Testing
@testable import HallE

@Suite("Account share links", .serialized)
struct AccountShareLinkTests {

    // MARK: - What the service says a link is

    @Test func timestampsDecodeFromISOStringsAndFromUnixMilliseconds() throws {
        func link(_ json: String) throws -> AccountShareLink {
            try JSONDecoder().decode(AccountShareLink.self, from: Data(json.utf8))
        }
        // The contract fixes the field names but not their type, and this API
        // already sends both shapes elsewhere.
        let iso = try link(#"{"shareId":"s1","createdAt":"2026-12-04T10:00:00Z","expiresAt":"2027-01-03T10:00:00Z"}"#)
        #expect(iso.createdAt == Date(timeIntervalSince1970: 1_796_378_400))
        #expect(iso.expiresAt == Date(timeIntervalSince1970: 1_798_970_400))
        #expect(iso.revokedAt == nil)

        let millis = try link(#"{"shareId":"s2","createdAt":1796378400000,"expiresAt":1798970400000}"#)
        #expect(millis.createdAt == iso.createdAt && millis.expiresAt == iso.expiresAt)

        // Fractional seconds, and a null, both survive.
        let fractional = try link(#"{"shareId":"s3","expiresAt":"2027-01-03T10:00:00.500Z","revokedAt":null}"#)
        #expect(fractional.expiresAt != nil && fractional.revokedAt == nil)
        // A shareId is the one field that must be there.
        #expect(throws: (any Error).self) { try link(#"{"expiresAt":1798970400000}"#) }
    }

    @Test func onlyUnrevokedAndUnexpiredLinksCountAsActive() {
        let now = Date(timeIntervalSince1970: 1_796_378_400)
        let live = AccountShareLink(shareId: "a", expiresAt: now.addingTimeInterval(60))
        let expired = AccountShareLink(shareId: "b", expiresAt: now.addingTimeInterval(-60))
        let revoked = AccountShareLink(shareId: "c", expiresAt: now.addingTimeInterval(60),
                                       revokedAt: now.addingTimeInterval(-1))
        let endless = AccountShareLink(shareId: "d")
        #expect(live.isActive(now: now))
        #expect(!expired.isActive(now: now))
        #expect(!revoked.isActive(now: now))
        // The service listed it and gave no expiry, so it is the service's word.
        #expect(endless.isActive(now: now))
    }

    @Test func aShareURLMustBeAnHTTPSPageWithNoCredentials() throws {
        func creation(_ url: String) throws -> AccountShareLinkCreation {
            let json = #"{"shareId":"s1","url":"\#(url)","expiresAt":1798970400000}"#
            return try JSONDecoder().decode(AccountShareLinkCreation.self, from: Data(json.utf8))
        }
        let good = try creation("https://halle.example.invalid/s/abcdef")
        #expect(good.url.absoluteString == "https://halle.example.invalid/s/abcdef")
        #expect(good.expiresAt == Date(timeIntervalSince1970: 1_798_970_400))
        for bad in ["http://halle.example.invalid/s/abcdef",
                    "javascript:alert(1)",
                    "https://user:secret@halle.example.invalid/s/abcdef",
                    "file:///etc/passwd"] {
            #expect(throws: (any Error).self, "accepted \(bad)") { _ = try creation(bad) }
        }
    }

    // MARK: - Keeping the URL the service shows only once

    @Test func theStoreKeepsURLsPerShareAndForgetsThemOnRevoke() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = URL(string: "https://halle.example.invalid")!
        let store = AccountShareLinkStore(root: root, origin: origin, userId: "user-1")
        let url = URL(string: "https://halle.example.invalid/s/token-one")!

        #expect(store.url(meetingId: "m1", recordingId: "r1", shareId: "s1") == nil)
        try store.remember(url, meetingId: "m1", recordingId: "r1", shareId: "s1")
        #expect(store.url(meetingId: "m1", recordingId: "r1", shareId: "s1") == url)
        // Each part of the triple selects; none of them is ignored.
        #expect(store.url(meetingId: "m2", recordingId: "r1", shareId: "s1") == nil)
        #expect(store.url(meetingId: "m1", recordingId: "r2", shareId: "s1") == nil)
        #expect(store.url(meetingId: "m1", recordingId: "r1", shareId: "s2") == nil)

        // A second link for the same recording does not displace the first.
        let other = URL(string: "https://halle.example.invalid/s/token-two")!
        try store.remember(other, meetingId: "m1", recordingId: "r1", shareId: "s2")
        #expect(store.url(meetingId: "m1", recordingId: "r1", shareId: "s1") == url)
        #expect(store.url(meetingId: "m1", recordingId: "r1", shareId: "s2") == other)

        store.forget(meetingId: "m1", recordingId: "r1", shareId: "s1")
        #expect(store.url(meetingId: "m1", recordingId: "r1", shareId: "s1") == nil)
        #expect(store.url(meetingId: "m1", recordingId: "r1", shareId: "s2") == other)

        // A bearer capability on disk: owner-only file in an owner-only folder,
        // and no server identifier written out verbatim.
        let mode = try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.int16Value == 0o600)
        let raw = String(decoding: try Data(contentsOf: store.file), as: UTF8.self)
        #expect(raw.contains("token-two"))
        // Keys are hashed, so no meeting, recording or share identifier is
        // written out as itself.
        #expect(!raw.contains("\"m1"), "meeting id written verbatim")
        #expect(!raw.contains("r1/") && !raw.contains("/s2"))
        #expect(raw.contains(AccountShareLinkStore.key(meetingId: "m1", recordingId: "r1", shareId: "s2")))

        store.removeAll()
        #expect(store.url(meetingId: "m1", recordingId: "r1", shareId: "s2") == nil)
    }

    @Test func storesForDifferentAccountsNeverSeeEachOther() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = URL(string: "https://halle.example.invalid")!
        let mine = AccountShareLinkStore(root: root, origin: origin, userId: "user-1")
        let theirs = AccountShareLinkStore(root: root, origin: origin, userId: "user-2")
        try mine.remember(URL(string: "https://halle.example.invalid/s/x")!,
                          meetingId: "m1", recordingId: "r1", shareId: "s1")
        #expect(theirs.url(meetingId: "m1", recordingId: "r1", shareId: "s1") == nil)
        #expect(mine.file != theirs.file)
    }

    // MARK: - Feature detection

    @Test func theThreeRevisionThreeFlagsDefaultOffAndDecodeWhenPresent() throws {
        func features(_ json: String) throws -> AccountFeatures {
            try JSONDecoder().decode(AccountFeatures.self, from: Data(json.utf8))
        }
        // Today's service names none of them.
        let old = try features(#"{"projectSync":true}"#)
        #expect(!old.shareLinks && !old.mcp && !old.meetingPhotos)
        #expect(old.projectSync)
        let new = try features(#"{"shareLinks":true,"mcp":true,"meetingPhotos":true}"#)
        #expect(new.shareLinks && new.mcp && new.meetingPhotos)
        // A flag with the wrong type is not a flag that is on.
        let wrong = try features(#"{"shareLinks":"yes","mcp":1}"#)
        #expect(!wrong.shareLinks && !wrong.mcp)
    }
}
