import Foundation

// Public API of this file — ADR 0011 D8's two disk floors, as pure arithmetic
// plus one filesystem reader.
//
//   enum ScreenRecorderDisk
//       static let startFloorBytes / stopFloorBytes
//       static func mayStartClip(freeBytes:) -> Bool
//       static func mustStopClip(freeBytes:) -> Bool
//       static func availableBytes(at:) -> Int64?
//       static var refuseToStartMessage / stoppedForDiskMessage: String
//
// The floors protect the **audio** file and the `session.json` writes, not the
// clip: a meeting whose microphone track is truncated by a full disk is a lost
// meeting, while a clip that stops early is a short clip. Nothing here ever
// stops the audio recording, and nothing here deletes anything.

enum ScreenRecorderDisk {
    /// Refuse to begin a clip below this. At Light's ≈ 11 MB/min that is still
    /// about three hours of video, so the floor costs the user nothing real.
    static let startFloorBytes: Int64 = 2 * 1_000_000_000
    /// Stop — finalizing, never discarding — a running clip below this.
    static let stopFloorBytes: Int64 = 1_000_000_000

    /// Unknown free space is treated as *enough*: a volume that will not report
    /// its capacity must not make the feature permanently unavailable. The
    /// running check below is the backstop.
    static func mayStartClip(freeBytes: Int64?) -> Bool {
        guard let freeBytes else { return true }
        return freeBytes >= startFloorBytes
    }

    /// Same reasoning in the other direction: a reading we could not take is
    /// not evidence that the disk is full, so it never stops a clip.
    static func mustStopClip(freeBytes: Int64?) -> Bool {
        guard let freeBytes else { return false }
        return freeBytes < stopFloorBytes
    }

    /// Free space on the volume holding `url`, in bytes. `importantUsage` is the
    /// figure macOS will actually let an app consume, which is what matters
    /// here; `nil` when the volume does not report it.
    static func availableBytes(at url: URL, fileManager: FileManager = .default) -> Int64? {
        let probe = fileManager.fileExists(atPath: url.path)
            ? url : url.deletingLastPathComponent()
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return Int64(capacity)
        }
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity {
            return Int64(capacity)
        }
        return nil
    }

    static var refuseToStartMessage: String {
        PublicUICopy.text("Not enough free disk space to record the screen. The meeting audio keeps recording.",
                          "No hay suficiente espacio libre en el disco para grabar la pantalla. El audio de la reunión sigue grabándose.")
    }

    static var stoppedForDiskMessage: String {
        PublicUICopy.text("The screen recording stopped because the disk is almost full. The meeting audio keeps recording.",
                          "La grabación de pantalla se detuvo porque el disco está casi lleno. El audio de la reunión sigue grabándose.")
    }
}
