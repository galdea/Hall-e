import AVFoundation

/// The selection the user consented to. An unavailable app must never expand
/// into a tap on all the Mac's output.
enum MeetingAudioSource: Hashable {
    case microphoneOnly
    case computer
    case application(String)

    var includesOutput: Bool { self != .microphoneOnly }
}

final class SystemAudioFileWriter {
    enum CaptureError: Error { case unsupportedFormat, invalidBuffer }

    let format: AVAudioFormat
    private let file: AVAudioFile

    init(format: AVAudioFormat, url: URL) throws {
        guard format.commonFormat == .pcmFormatFloat32,
              format.channelCount > 0, format.sampleRate.isFinite, format.sampleRate > 0 else {
            throw CaptureError.unsupportedFormat
        }
        self.format = format
        // Core Audio delivers PCM. .m4a requires a compatible on-disk codec;
        // preserve the tap's client layout when converting it to AAC.
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ], commonFormat: .pcmFormatFloat32, interleaved: format.isInterleaved)
    }

    static func hasDecodableFrames(at url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 256) else { return false }
        do {
            try file.read(into: buffer)
            return buffer.frameLength > 0
        } catch { return false }
    }

    /// IOProc owns the samples for this callback. Validate the layout before
    /// handing pointers to AVFoundation; a duplex device must never be
    /// mistaken for the tap or silently written as remote participants.
    func consume(_ input: UnsafePointer<AudioBufferList>) throws -> AVAudioPCMBuffer {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let channels = Int(format.channelCount)
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        let expectedBuffers = format.isInterleaved ? 1 : channels
        let channelsPerBuffer = format.isInterleaved ? channels : 1
        guard buffers.count == expectedBuffers, bytesPerFrame > 0,
              let first = buffers.first, first.mDataByteSize > 0,
              Int(first.mDataByteSize).isMultiple(of: bytesPerFrame),
              buffers.allSatisfy({ $0.mData != nil && $0.mNumberChannels == channelsPerBuffer &&
                                   $0.mDataByteSize == first.mDataByteSize }),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil)
        else { throw CaptureError.invalidBuffer }
        buffer.frameLength = AVAudioFrameCount(Int(first.mDataByteSize) / bytesPerFrame)
        try file.write(from: buffer)
        return buffer
    }
}
