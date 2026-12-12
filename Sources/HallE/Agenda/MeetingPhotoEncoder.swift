import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Re-encoding before a photo leaves this Mac (ADR 0012, P1).
//
// A photo of a page of handwritten notes arrives from a phone carrying the
// place and time it was taken. The owner wants the writing, not the GPS fix, so
// the image is decoded and written out again from pixels alone: no metadata is
// copied, because none is read.
//
// `CGImageDestinationAddImageFromSource` would be the cheaper call and is the
// wrong one — it copies the source's metadata, GPS included. `AddImage` with a
// bare `CGImage` cannot, because a `CGImage` has no metadata to carry.
//
// `kCGImageSourceCreateThumbnailWithTransform` matters as much as the stripping
// does: a phone photo is usually stored sideways with an EXIF orientation that
// says which way is up. Dropping that tag without rotating the pixels would
// upload every one of them on its side.

enum MeetingPhotoEncodingError: LocalizedError {
    case unreadable
    case tooLargeAfterEncoding(Int)

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return PublicUICopy.text("That file isn’t an image Imba-Context can read.",
                                     "Ese archivo no es una imagen que Imba-Context pueda leer.")
        case .tooLargeAfterEncoding:
            return PublicUICopy.text("That photo is too large to attach, even after resizing.",
                                     "Esa foto es demasiado grande para adjuntarla, incluso después de reducirla.")
        }
    }
}

/// What gets uploaded: JPEG bytes and the dimensions they actually have, which
/// the headers report so the service never has to decode to find out.
struct EncodedMeetingPhoto: Equatable {
    let data: Data
    let width: Int
    let height: Int
    let quality: Double
    var contentType: String { "image/jpeg" }
}

enum MeetingPhotoEncoder {
    /// ADR 0012 P1: long edge ≤ 2560 px.
    static let maximumPixelSize = 2560
    /// Revision 3 addendum: ≤ 4 MiB on the wire.
    static let maximumBytes = 4 * 1024 * 1024
    /// Tried in order until one fits. 0.85 is the ADR's figure; the two below
    /// it exist so a dense photograph still attaches instead of being refused.
    static let qualities: [Double] = [0.85, 0.75, 0.65]

    static func encode(fileAt url: URL) throws -> EncodedMeetingPhoto {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            throw MeetingPhotoEncodingError.unreadable
        }
        return try encode(data)
    }

    /// `limit` is a parameter so the ladder and the refusal can be exercised
    /// without a fixture that is genuinely over 4 MiB.
    static func encode(_ source: Data, limit: Int = maximumBytes) throws -> EncodedMeetingPhoto {
        // Never consult the file for an image to be decoded from its own bytes:
        // `kCGImageSourceShouldCache` off keeps a large photo from being held
        // twice while the destination is written.
        guard let imageSource = CGImageSourceCreateWithData(source as CFData,
                                                            [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(imageSource) > 0 else {
            throw MeetingPhotoEncodingError.unreadable
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // Rotates the pixels, so dropping the orientation tag does not put
            // the photo on its side.
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) else {
            throw MeetingPhotoEncodingError.unreadable
        }
        var smallest: EncodedMeetingPhoto?
        for quality in qualities {
            guard let encoded = write(image, quality: quality) else { continue }
            smallest = encoded
            if encoded.data.count <= limit { return encoded }
        }
        guard let smallest else { throw MeetingPhotoEncodingError.unreadable }
        throw MeetingPhotoEncodingError.tooLargeAfterEncoding(smallest.data.count)
    }

    private static func write(_ image: CGImage, quality: Double) -> EncodedMeetingPhoto? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        // Only the compression quality. Nothing from the original is named
        // here, so nothing from the original can be written.
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return EncodedMeetingPhoto(data: output as Data, width: image.width, height: image.height, quality: quality)
    }

    /// Every metadata dictionary ImageIO can report for `data`. Used by the
    /// tests to assert what is gone; also the honest way to say what "stripped"
    /// means here — ImageIO still writes a JFIF block and the colour space,
    /// which carry nothing about where or when the photo was taken.
    static func metadataKeys(of data: Data) -> Set<String> {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { return [] }
        var keys: Set<String> = []
        func walk(_ object: Any, prefix: String) {
            guard let dictionary = object as? [String: Any] else { return }
            for (key, value) in dictionary {
                keys.insert(prefix.isEmpty ? key : prefix + "." + key)
                walk(value, prefix: prefix.isEmpty ? key : prefix + "." + key)
            }
        }
        walk(properties, prefix: "")
        return keys
    }
}
