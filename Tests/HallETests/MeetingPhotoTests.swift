import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import HallE

/// Meeting photos (ADR 0012, P1). The fixtures are built here rather than
/// committed, so the repository carries no binaries and the GPS test proves
/// what it claims: the tag is asserted present before re-encoding and absent
/// after.
@Suite("Meeting photos")
struct MeetingPhotoTests {

    /// A JPEG carrying GPS, the capture date, a camera model and a sideways
    /// orientation — what a phone actually produces.
    private static func taggedPhoto(width: Int = 3200, height: Int = 2400,
                                    orientation: Int = 6) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        // Not a flat fill: a single colour compresses to a few hundred bytes and
        // would make the size assertions meaningless.
        for x in stride(from: 0, to: width, by: 8) {
            for y in stride(from: 0, to: height, by: 8) {
                context.setFillColor(red: Double((x &* 7) % 255) / 255, green: Double((y &* 13) % 255) / 255,
                                     blue: Double((x &+ y) % 255) / 255, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 8, height: 8))
            }
        }
        let image = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 33.4489, kCGImagePropertyGPSLatitudeRef: "S",
                kCGImagePropertyGPSLongitude: 70.6693, kCGImagePropertyGPSLongitudeRef: "W",
                kCGImagePropertyGPSTimeStamp: "12:00:00",
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:12:04 09:00:00",
                kCGImagePropertyExifUserComment: "notas de la reunión",
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Acme", kCGImagePropertyTIFFModel: "Acme Phone 12",
            ],
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// Two flat halves, left and right, under an orientation tag: which half
    /// ends up on top is the whole question.
    private static func halves(width: Int, height: Int, orientation: Int) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let image = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image,
                                   [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// The colour at a fraction of the way across and down the photograph as it
    /// is displayed. The image is drawn at its own size and merely shifted, so
    /// one stored pixel lands in the one-pixel context: no averaging.
    private static func colour(of data: Data, x: Double, y: Double) throws -> (Double, Double, Double) {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .none
        let width = Double(image.width), height = Double(image.height)
        // Core Graphics measures y upwards; `y` here is from the top.
        context.draw(image, in: CGRect(x: -width * x, y: -height * (1 - y), width: width, height: height))
        let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return (Double(pixel[0]) / 255, Double(pixel[1]) / 255, Double(pixel[2]) / 255)
    }

    /// A phone writes the photograph sideways and puts the right way up in a
    /// tag — the tag this upload strips. If the pixels are not turned first,
    /// every page of notes arrives on the phone lying on its side.
    @Test func anOrientationSixPhotoIsTurnedInItsPixelsBeforeTheTagIsDropped() throws {
        let source = try Self.halves(width: 400, height: 200, orientation: 6)
        let sourceImage = try #require(CGImageSourceCreateWithData(source as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(sourceImage, 0, nil) as? [CFString: Any])
        // The fixture is stored landscape, and only the tag says otherwise.
        #expect(properties[kCGImagePropertyOrientation] as? Int == 6)
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 400)
        #expect(properties[kCGImagePropertyPixelHeight] as? Int == 200)

        let encoded = try MeetingPhotoEncoder.encode(source)
        #expect(encoded.width == 200 && encoded.height == 400,
                "the upload is still landscape: \(encoded.width)×\(encoded.height)")
        // Orientation 6 is a quarter turn clockwise, so the left half of the
        // file is the top half of the photograph.
        let top = try Self.colour(of: encoded.data, x: 0.5, y: 0.25)
        let bottom = try Self.colour(of: encoded.data, x: 0.5, y: 0.75)
        #expect(top.0 > 0.6 && top.2 < 0.4, "the top of the photo is not its left-hand half: \(top)")
        #expect(bottom.2 > 0.6 && bottom.0 < 0.4, "the bottom of the photo is wrong: \(bottom)")
        // And the tag is gone, so nothing turns it a second time.
        #expect(!MeetingPhotoEncoder.metadataKeys(of: encoded.data).contains { $0.contains("Orientation") })

        // An upright photo is left exactly as it is.
        let upright = try MeetingPhotoEncoder.encode(try Self.halves(width: 400, height: 200, orientation: 1))
        #expect(upright.width == 400 && upright.height == 200)
        let left = try Self.colour(of: upright.data, x: 0.25, y: 0.5)
        #expect(left.0 > 0.6 && left.2 < 0.4, "an upright photo was turned anyway: \(left)")
    }

    @Test func reEncodingDropsGPSAndTheOtherIdentifyingTags() throws {
        let original = try Self.taggedPhoto()

        // The fixture really does carry what the test is about to assert is gone.
        let before = MeetingPhotoEncoder.metadataKeys(of: original)
        #expect(before.contains { $0.hasPrefix("{GPS}") || $0.contains("GPS") }, "fixture has no GPS: \(before)")
        #expect(before.contains { $0.contains("DateTimeOriginal") })
        #expect(before.contains { $0.contains("Model") })

        let encoded = try MeetingPhotoEncoder.encode(original)
        let after = MeetingPhotoEncoder.metadataKeys(of: encoded.data)
        #expect(!after.contains { $0.contains("GPS") }, "GPS survived: \(after)")
        #expect(!after.contains { $0.contains("DateTimeOriginal") }, "capture time survived: \(after)")
        #expect(!after.contains { $0.contains("UserComment") })
        // `ColorModel` is ImageIO's own description of the pixels and is not a
        // camera, so the camera tags are named exactly.
        #expect(!after.contains { $0.hasSuffix(".Make") || $0.hasSuffix(".Model") || $0 == "Make" || $0 == "Model" },
                "camera survived: \(after)")
        #expect(!after.contains { $0.hasPrefix("{TIFF}") }, "TIFF block survived: \(after)")
        // ImageIO writes its own JFIF block and colour model. Those say nothing
        // about where or when the photo was taken, and cannot be suppressed.
        #expect(after.contains("PixelWidth") && after.contains("PixelHeight"))
    }

    @Test func theLongEdgeIsCappedAndTheOrientationIsBakedIn() throws {
        // Orientation 6 means "rotate 90°": a 3200×2400 file is a 2400×3200
        // photograph. Dropping the tag without rotating would ship it sideways.
        let encoded = try MeetingPhotoEncoder.encode(try Self.taggedPhoto(width: 3200, height: 2400, orientation: 6))
        #expect(max(encoded.width, encoded.height) == MeetingPhotoEncoder.maximumPixelSize)
        #expect(encoded.height > encoded.width, "orientation was not applied: \(encoded.width)×\(encoded.height)")
        let after = MeetingPhotoEncoder.metadataKeys(of: encoded.data)
        #expect(!after.contains { $0.contains("Orientation") }, "orientation tag survived: \(after)")

        // An image already smaller than the cap is not blown up.
        let small = try MeetingPhotoEncoder.encode(try Self.taggedPhoto(width: 640, height: 480, orientation: 1))
        #expect(small.width == 640 && small.height == 480)
    }

    @Test func encodingStepsTheQualityDownUntilItFits() throws {
        let encoded = try MeetingPhotoEncoder.encode(try Self.taggedPhoto())
        #expect(encoded.data.count <= MeetingPhotoEncoder.maximumBytes)
        #expect(MeetingPhotoEncoder.qualities.contains(encoded.quality))
        #expect(encoded.contentType == "image/jpeg")
        // The ladder is the ADR's figure first, then two steps below it.
        #expect(MeetingPhotoEncoder.qualities == [0.85, 0.75, 0.65])
    }

    @Test func theQualityLadderIsWalkedDownAndThenThePhotoIsRefused() throws {
        let photo = try Self.taggedPhoto()
        let best = try MeetingPhotoEncoder.encode(photo, limit: Int.max)
        #expect(best.quality == 0.85, "the first rung is the ADR's own figure")

        // A limit just under what 0.85 produces forces the next rung, and so on
        // down: the photo attaches rather than being refused.
        let stepped = try MeetingPhotoEncoder.encode(photo, limit: best.data.count - 1)
        #expect(stepped.quality < best.quality)
        #expect(stepped.data.count <= best.data.count - 1)

        // Below the last rung there is nothing left to try, and the user is
        // told rather than left with a photo that silently never uploads.
        #expect(throws: MeetingPhotoEncodingError.self) {
            _ = try MeetingPhotoEncoder.encode(photo, limit: 64)
        }
        // Even then the pixels were still rotated and stripped; the refusal is
        // about size alone.
        #expect(MeetingPhotoEncoder.maximumBytes == 4 * 1024 * 1024)
    }

    @Test func somethingThatIsNotAnImageIsRefusedBeforeAnythingIsQueued() {
        #expect(throws: MeetingPhotoEncodingError.self) {
            _ = try MeetingPhotoEncoder.encode(Data("not an image".utf8))
        }
        #expect(throws: MeetingPhotoEncodingError.self) { _ = try MeetingPhotoEncoder.encode(Data()) }
    }

    // MARK: - Caching and the outbox

    @Test func cachedPhotosKeepAnExtensionAndAreHashedByMeetingAndPhoto() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = AccountPhotoCache(root: root, origin: URL(string: "https://a.invalid")!, userId: "u1")
        let jpeg = AccountMeetingPhoto(id: "p1", contentType: "image/jpeg", bytes: 3)
        let png = AccountMeetingPhoto(id: "p2", contentType: "image/png", bytes: 3)
        // Quick Look decides by extension; without one it has nothing to render.
        #expect(cache.file(meetingId: "m1", photo: jpeg).pathExtension == "jpg")
        #expect(cache.file(meetingId: "m1", photo: png).pathExtension == "png")
        // No server identifier becomes a path component.
        #expect(!cache.file(meetingId: "m1", photo: jpeg).lastPathComponent.contains("p1"))

        #expect(cache.load(meetingId: "m1", photo: jpeg) == nil)
        let saved = try cache.save(Data([1, 2, 3]), meetingId: "m1", photo: jpeg)
        #expect(cache.load(meetingId: "m1", photo: jpeg) == saved)
        // The same photo id under another meeting is another file.
        #expect(cache.load(meetingId: "m2", photo: jpeg) == nil)

        try cache.save(Data([4, 5, 6]), meetingId: "m1", photo: png)
        // A photo the service no longer lists leaves no bytes behind.
        cache.retain([(meetingId: "m1", photo: jpeg)])
        #expect(cache.load(meetingId: "m1", photo: jpeg) != nil)
        #expect(cache.load(meetingId: "m1", photo: png) == nil)

        cache.removeAll()
        #expect(cache.load(meetingId: "m1", photo: jpeg) == nil)
    }

    @Test func theOutboxKeepsOneIdPerPhotoSoARetryCannotDuplicateIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = URL(string: "https://a.invalid")!
        let outbox = AccountPhotoOutbox(root: root, origin: origin, userId: "u1")
        let pending = PendingMeetingPhoto(id: "11111111-2222-3333-4444-555555555555", meetingId: "m1",
                                          width: 2560, height: 1440, contentType: "image/jpeg",
                                          fileName: "IMG_0001.HEIC")
        try outbox.enqueue(pending, bytes: Data([9, 9, 9]))
        #expect(outbox.pending() == [pending])
        #expect(outbox.bytes(of: pending) == Data([9, 9, 9]))

        // A relaunch reads the same queue, with the same id: the retry
        // addresses the same `{p}` and the service's idempotency applies.
        let reopened = AccountPhotoOutbox(root: root, origin: origin, userId: "u1")
        #expect(reopened.pending().first?.id == pending.id)

        var failed = pending
        failed.attempts = 2
        failed.lastError = "network"
        reopened.update(failed)
        #expect(reopened.pending().first?.attempts == 2)
        // Enqueueing the same id again replaces it rather than listing it twice.
        try reopened.enqueue(failed, bytes: Data([9, 9, 9]))
        #expect(reopened.pending().count == 1)

        reopened.remove(pending.id)
        #expect(reopened.pending().isEmpty)
        #expect(reopened.bytes(of: pending) == nil)
    }

    // MARK: - What the .md says

    @Test func photosAppearInTheMarkdownAsNamesNotImages() {
        PublicUICopy.$languageOverride.withValue("es") {
            var document = TranscriptShareDocument(title: "Revisión", body: "Hola")
            // No photos, no section: never "Fotos adjuntas (0)".
            #expect(!TranscriptShareFormatter.markdown(document).contains("Fotos adjuntas"))

            document.photoFileNames = ["foto-01.jpg", "foto-02.png"]
            let markdown = TranscriptShareFormatter.markdown(document)
            #expect(markdown.contains("## Fotos adjuntas (2)"))
            #expect(markdown.contains("- foto-01.jpg\n- foto-02.png"))
            // Names only: a .md is text, and nothing embeds the images.
            #expect(!markdown.contains("!["))
            // Above the transcript, like the screen-recording notice.
            let photosAt = try? #require(markdown.range(of: "Fotos adjuntas"))
            let transcriptAt = try? #require(markdown.range(of: "## Transcripción"))
            if let photosAt, let transcriptAt { #expect(photosAt.lowerBound < transcriptAt.lowerBound) }
        }
    }

    @Test func derivedFileNamesAreOrderedAndMatchTheContentType() {
        let jpeg = AccountMeetingPhoto(id: "p1", contentType: "image/jpeg", bytes: 1)
        let png = AccountMeetingPhoto(id: "p2", contentType: "image/png", bytes: 1)
        #expect(AccountMeetingPhoto.fileName(index: 0, photo: jpeg) == "foto-01.jpg")
        #expect(AccountMeetingPhoto.fileName(index: 9, photo: png) == "foto-10.png")
    }

    /// `PUT meetings` answers with a serializer whose photo list defaults to
    /// empty, so taking the answer whole would empty the strip after a title
    /// edit. Photos move only through their own routes and `GET meetings`.
    @Test func editingAMeetingDoesNotEmptyItsPhotoStrip() throws {
        var cache = AccountCalendarCache()
        var meeting = AccountMeeting.draft(id: "11111111-1111-1111-1111-111111111111", title: "Antes")
        meeting.revision = 3
        meeting.photos = [AccountMeetingPhoto(id: "p1", contentType: "image/jpeg", bytes: 1234)]
        cache.meetings = [meeting]

        var edited = meeting
        edited.title = "Después"
        let mutation = AgendaMutation(meeting: edited, mutationId: "m-1")
        cache.pending = [mutation]

        // What the service actually answers: the edited meeting, no photos.
        var answer = edited
        answer.revision = 4
        answer.photos = []
        cache.acknowledge(mutation, result: answer)

        let stored = try #require(cache.meetings.first { $0.id == meeting.id })
        #expect(stored.title == "Después" && stored.revision == 4)
        #expect(stored.attachedPhotos.count == 1, "the edit emptied the photo strip")

        // A service that does send the list is believed, including when it says
        // the photos are gone.
        var withPhotos = answer
        withPhotos.photos = [AccountMeetingPhoto(id: "p2", contentType: "image/png", bytes: 9)]
        cache.pending = [mutation]
        cache.acknowledge(mutation, result: withPhotos)
        #expect(cache.meetings.first { $0.id == meeting.id }?.attachedPhotos.map(\.id) == ["p2"])
    }

    @Test func aMeetingWithoutPhotosDecodesAndListsNone() throws {
        let json = #"{"id":"m1","title":"x","startAt":"2026-12-04T10:00:00Z","endAt":"2026-12-04T11:00:00Z","revision":1,"deleted":false,"recordings":[]}"#
        let meeting = try JSONDecoder().decode(AccountMeeting.self, from: Data(json.utf8))
        #expect(meeting.photos == nil && meeting.attachedPhotos.isEmpty)

        let withPhotos = #"{"id":"m1","title":"x","startAt":"2026-12-04T10:00:00Z","endAt":"2026-12-04T11:00:00Z","revision":1,"deleted":false,"recordings":[],"photos":[{"id":"p1","contentType":"image/jpeg","bytes":1234,"width":2560,"height":1440,"source":"phone","createdAt":1796378400000}]}"#
        let listed = try JSONDecoder().decode(AccountMeeting.self, from: Data(withPhotos.utf8))
        #expect(listed.attachedPhotos.count == 1)
        #expect(listed.attachedPhotos[0].width == 2560 && listed.attachedPhotos[0].source == "phone")
        // The service sends `created_at` straight from D1: a number. Decoding
        // it as a string would fail the whole meetings page, not one photo.
        #expect(listed.attachedPhotos[0].createdAt == Date(timeIntervalSince1970: 1_796_378_400))
    }

    @Test func aPhotoDecodesFromEitherTimestampShapeAndSurvivesTheCacheFile() throws {
        func photo(_ createdAt: String) throws -> AccountMeetingPhoto {
            let json = #"{"id":"p1","contentType":"image/png","bytes":10,"width":4,"height":5,"source":"mac","createdAt":\#(createdAt)}"#
            return try JSONDecoder().decode(AccountMeetingPhoto.self, from: Data(json.utf8))
        }
        let expected = Date(timeIntervalSince1970: 1_796_378_400)
        #expect(try photo("1796378400000").createdAt == expected)
        #expect(try photo(#""2026-12-04T10:00:00Z""#).createdAt == expected)
        #expect(try photo("null").createdAt == nil)

        // The cache writes what it read, so a round trip cannot change the
        // shape the next decode sees.
        let original = try photo("1796378400000")
        let reread = try JSONDecoder().decode(AccountMeetingPhoto.self, from: JSONEncoder().encode(original))
        #expect(reread == original)

        // A service that omits the optional fields is not a decoding failure.
        let bare = try JSONDecoder().decode(AccountMeetingPhoto.self, from: Data(#"{"id":"p9"}"#.utf8))
        #expect(bare.id == "p9" && bare.bytes == 0 && bare.fileExtension == "jpg")
    }
}
