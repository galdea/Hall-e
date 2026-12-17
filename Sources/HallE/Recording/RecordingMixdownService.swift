import Foundation
import AVFoundation

/// What a mixdown attempt established about this recording's audio coverage.
/// The distinction matters because the cloud providers upload a single file:
/// when a second track holds speech and the mix is missing, that upload covers
/// one side of the call only.
enum RecordingMixdownOutcome: Equatable {
    /// There is nothing to mix — one track only, or a second track that holds
    /// no audio at all. The microphone file alone is the whole recording.
    case notNeeded
    case mixed(String)
    /// A second track holds audio and the mix could not be produced.
    case failed
}

enum RecordingMixdownService {
    private struct LoadedSegment {
        // AVAssetTrack holds only a weak reference to its parent AVURLAsset;
        // retaining the asset here prevents Release (-O) ARC from freeing it
        // before AVMutableCompositionTrack.insertTimeRange or AVAssetExportSession runs.
        let asset: AVURLAsset
        let track: AVAssetTrack
        let duration: CMTime
        let offsetSeconds: TimeInterval
    }

    static func makePlaybackMix(for session: RecordingSession,
                                in recordingsRoot: URL = AppPaths.recordingsDir) async -> RecordingMixdownOutcome {
        // Stated rather than left to the file checks below: a text-only session
        // has no tracks to mix, and must not have a `playback.m4a` written into
        // its folder on the way to finding that out.
        guard !session.isTextOnly else { return .notNeeded }

        let micDescriptors = session.allMicSegments(in: recordingsRoot)
            .filter { FileManager.default.fileExists(atPath: $0.url.path) }
        let systemDescriptors = session.allSystemAudioSegments(in: recordingsRoot)
            .filter { FileManager.default.fileExists(atPath: $0.url.path) }

        // Nothing to mix when there is at most one mic file and no system audio file on disk.
        guard !micDescriptors.isEmpty,
              !systemDescriptors.isEmpty || micDescriptors.count > 1
        else { return .notNeeded }

        let outputName = "playback.m4a"
        let folder = session.folderURL(in: recordingsRoot)
        let outputURL = folder.appendingPathComponent(outputName)
        let stagingURL = folder.appendingPathComponent("playback.staging-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: stagingURL) }

        do {
            let (micLoaded, micUnreadable) = await loadSegments(micDescriptors)
            let (systemLoaded, systemUnreadable) = await loadSegments(systemDescriptors)

            // An unreadable system file (e.g. corrupt bytes) must never be treated
            // as "nothing to mix" when no readable system segment replaced it.
            if systemLoaded.isEmpty && systemUnreadable > 0 {
                return .failed
            }

            // A system file that carries no audio — no track, or a track with
            // no samples — is the one case where a single microphone file really
            // is the complete recording, so it must not be reported as a failure.
            if systemLoaded.isEmpty && micLoaded.count <= 1 {
                return micUnreadable > 0 ? .failed : .notNeeded
            }

            // If we have system audio (or multiple mic segments) we need at least
            // one readable mic segment to build the combined playback file.
            guard !micLoaded.isEmpty else { return .failed }

            let retainedAssets = (micLoaded + systemLoaded).map(\.asset)
            let exported = await exportMixWithRetry(
                micLoaded: micLoaded,
                systemLoaded: systemLoaded,
                to: stagingURL
            )
            let rendered: Bool
            if exported {
                rendered = true
            } else {
                Log.rec.warning("AVAssetExportSession failed twice; falling back to streaming PCM mixdown")
                try? FileManager.default.removeItem(at: stagingURL)
                rendered = renderFallbackPCMMix(micLoaded: micLoaded, systemLoaded: systemLoaded, to: stagingURL)
            }
            // Keep parent AVURLAssets strongly referenced until every export/reader finishes.
            _ = retainedAssets.count
            guard rendered else { return .failed }

            if FileManager.default.fileExists(atPath: outputURL.path) {
                _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: stagingURL)
            } else {
                try FileManager.default.moveItem(at: stagingURL, to: outputURL)
            }
            return .mixed(outputName)
        } catch {
            Log.rec.error("recording mixdown failed: \(error, privacy: .public)")
            return .failed
        }
    }

    private static func exportMixWithRetry(
        micLoaded: [LoadedSegment],
        systemLoaded: [LoadedSegment],
        to stagingURL: URL
    ) async -> Bool {
        for attempt in 1...2 {
            try? FileManager.default.removeItem(at: stagingURL)
            if await runSingleExport(micLoaded: micLoaded, systemLoaded: systemLoaded, to: stagingURL) {
                return true
            }
            if attempt == 1 {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return false
    }

    private static func runSingleExport(
        micLoaded: [LoadedSegment],
        systemLoaded: [LoadedSegment],
        to stagingURL: URL
    ) async -> Bool {
        do {
            let composition = AVMutableComposition()
            guard let micTrack = composition.addMutableTrack(withMediaType: .audio,
                                                             preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return false }
            try insert(micLoaded, into: micTrack)

            if !systemLoaded.isEmpty {
                guard let systemTrack = composition.addMutableTrack(withMediaType: .audio,
                                                                    preferredTrackID: kCMPersistentTrackID_Invalid)
                else { return false }
                try insert(systemLoaded, into: systemTrack)
            }

            guard let exporter = AVAssetExportSession(asset: composition,
                                                       presetName: AVAssetExportPresetAppleM4A) else { return false }
            exporter.outputURL = stagingURL
            exporter.outputFileType = .m4a
            await exporter.export()
            if exporter.status == .completed {
                return true
            }
            let detail = exporter.error.map { String(describing: $0) } ?? "unknown"
            Log.rec.error("recording mixdown failed (status=\(exporter.status.rawValue, privacy: .public)): \(detail, privacy: .public)")
            return false
        } catch {
            Log.rec.error("recording mixdown composition failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Streams readable audio segments via AVAssetReader into a normalized 48 kHz
    /// stereo AAC file so AVAssetExportSession issues cannot strand multi-track audio.
    static func makeFallbackPlaybackMix(
        for session: RecordingSession,
        in recordingsRoot: URL = AppPaths.recordingsDir,
        to outputURL: URL
    ) async -> Bool {
        let micDescriptors = session.allMicSegments(in: recordingsRoot)
            .filter { FileManager.default.fileExists(atPath: $0.url.path) }
        let systemDescriptors = session.allSystemAudioSegments(in: recordingsRoot)
            .filter { FileManager.default.fileExists(atPath: $0.url.path) }
        let (micLoaded, _) = await loadSegments(micDescriptors)
        let (systemLoaded, _) = await loadSegments(systemDescriptors)
        guard !micLoaded.isEmpty else { return false }
        let retainedAssets = (micLoaded + systemLoaded).map(\.asset)
        let ok = renderFallbackPCMMix(micLoaded: micLoaded, systemLoaded: systemLoaded, to: outputURL)
        _ = retainedAssets.count
        return ok
    }

    private static func renderFallbackPCMMix(
        micLoaded: [LoadedSegment],
        systemLoaded: [LoadedSegment],
        to outputURL: URL
    ) -> Bool {
        let allSegments = micLoaded + systemLoaded
        guard !allSegments.isEmpty else { return false }

        let sampleRate = 48_000.0
        let channels: AVAudioChannelCount = 2
        guard let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        ) else { return false }

        let timelines = buildSegmentTimelines(micLoaded: micLoaded) + buildSegmentTimelines(micLoaded: systemLoaded)
        guard let totalSamples = timelines.map(\.endSample).max(), totalSamples > 0 else { return false }

        do {
            let outputFile = try AVAudioFile(
                forWriting: outputURL,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: channels,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                ],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )

            let chunkFrames = 48_000 * 4 // 4-second chunks (~1.5 MB RAM)
            guard let mixBuffer = AVAudioPCMBuffer(
                pcmFormat: pcmFormat,
                frameCapacity: AVAudioFrameCount(chunkFrames)
            ) else { return false }

            var states = timelines.map { SegmentReaderState(timeline: $0) }
            defer {
                for idx in states.indices {
                    states[idx].close()
                }
            }

            var chunkStartSample = 0
            while chunkStartSample < totalSamples {
                let frameCount = min(chunkFrames, totalSamples - chunkStartSample)
                let chunkEndSample = chunkStartSample + frameCount
                mixBuffer.frameLength = AVAudioFrameCount(frameCount)
                guard let channelData = mixBuffer.floatChannelData else { return false }
                for ch in 0..<Int(channels) {
                    channelData[ch].initialize(repeating: 0, count: frameCount)
                }

                for idx in states.indices {
                    let st = states[idx]
                    guard st.timeline.endSample > chunkStartSample,
                          st.timeline.startSample < chunkEndSample else {
                        if st.timeline.endSample <= chunkStartSample {
                            states[idx].close()
                        }
                        continue
                    }
                    if !states[idx].openIfNeeded(sampleRate: sampleRate) {
                        return false
                    }
                    if !states[idx].accumulateInto(
                        channelData: channelData,
                        chunkStartSample: chunkStartSample,
                        chunkFrameCount: frameCount
                    ) {
                        return false
                    }
                    if st.timeline.endSample <= chunkEndSample {
                        states[idx].close()
                    }
                }

                // Soft-clamp summed channels so two loud speakers never clip harshly.
                for ch in 0..<Int(channels) {
                    let ptr = channelData[ch]
                    for i in 0..<frameCount {
                        let s = ptr[i]
                        if s > 0.98 { ptr[i] = 0.98 }
                        else if s < -0.98 { ptr[i] = -0.98 }
                    }
                }
                try outputFile.write(from: mixBuffer)
                chunkStartSample = chunkEndSample
            }
            return FileManager.default.fileExists(atPath: outputURL.path)
        } catch {
            Log.rec.error("fallback PCM mixdown failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private struct SegmentTimeline {
        let segment: LoadedSegment
        let startSample: Int
        let endSample: Int
    }

    private static func buildSegmentTimelines(micLoaded segments: [LoadedSegment]) -> [SegmentTimeline] {
        var cursorSeconds: TimeInterval = 0
        var result: [SegmentTimeline] = []
        for segment in segments {
            let startSeconds = max(cursorSeconds, segment.offsetSeconds)
            let durationSeconds = max(0, CMTimeGetSeconds(segment.duration))
            let startSample = Int((startSeconds * 48_000.0).rounded())
            let sampleLen = max(1, Int((durationSeconds * 48_000.0).rounded()))
            result.append(SegmentTimeline(segment: segment, startSample: startSample, endSample: startSample + sampleLen))
            cursorSeconds = startSeconds + durationSeconds
        }
        return result
    }

    private struct SegmentReaderState {
        let timeline: SegmentTimeline
        private var reader: AVAssetReader?
        private var output: AVAssetReaderTrackOutput?
        private var nextFileSample: Int = 0
        private var pendingLeft: [Float] = []
        private var pendingRight: [Float] = []
        private var pendingCursor: Int = 0
        private var exhausted: Bool = false

        init(timeline: SegmentTimeline) {
            self.timeline = timeline
        }

        mutating func openIfNeeded(sampleRate: Double) -> Bool {
            if reader != nil || exhausted { return true }
            do {
                let assetReader = try AVAssetReader(asset: timeline.segment.asset)
                let trackOutput = AVAssetReaderTrackOutput(
                    track: timeline.segment.track,
                    outputSettings: [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: sampleRate,
                        AVNumberOfChannelsKey: 2,
                        AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: true,
                    ]
                )
                trackOutput.alwaysCopiesSampleData = false
                guard assetReader.canAdd(trackOutput) else { return false }
                assetReader.add(trackOutput)
                guard assetReader.startReading() else { return false }
                self.reader = assetReader
                self.output = trackOutput
                return true
            } catch {
                Log.rec.error("fallback reader open failed: \(String(describing: error), privacy: .public)")
                return false
            }
        }

        mutating func close() {
            reader?.cancelReading()
            reader = nil
            output = nil
            pendingLeft.removeAll(keepingCapacity: false)
            pendingRight.removeAll(keepingCapacity: false)
            pendingCursor = 0
        }

        mutating func accumulateInto(
            channelData: UnsafePointer<UnsafeMutablePointer<Float>>,
            chunkStartSample: Int,
            chunkFrameCount: Int
        ) -> Bool {
            let chunkEndSample = chunkStartSample + chunkFrameCount
            let segStart = timeline.startSample
            let segEnd = timeline.endSample
            let overlapStart = max(chunkStartSample, segStart)
            let overlapEnd = min(chunkEndSample, segEnd)
            guard overlapEnd > overlapStart else { return true }

            let neededFileSamples = overlapEnd - segStart
            while nextFileSample < neededFileSamples {
                if !consumePending(
                    channelData: channelData,
                    chunkStartSample: chunkStartSample,
                    segStart: segStart,
                    overlapStart: overlapStart,
                    overlapEnd: overlapEnd
                ) {
                    if !readNextSampleBuffer() {
                        exhausted = true
                        break
                    }
                }
            }
            _ = consumePending(
                channelData: channelData,
                chunkStartSample: chunkStartSample,
                segStart: segStart,
                overlapStart: overlapStart,
                overlapEnd: overlapEnd
            )
            return reader?.status != .failed
        }

        private mutating func consumePending(
            channelData: UnsafePointer<UnsafeMutablePointer<Float>>,
            chunkStartSample: Int,
            segStart: Int,
            overlapStart: Int,
            overlapEnd: Int
        ) -> Bool {
            let remaining = pendingLeft.count - pendingCursor
            guard remaining > 0 else { return false }

            let batchStartTimeline = segStart + nextFileSample
            let batchEndTimeline = batchStartTimeline + remaining
            let copyStart = max(batchStartTimeline, overlapStart)
            let copyEnd = min(batchEndTimeline, overlapEnd)

            if copyEnd > copyStart {
                let count = copyEnd - copyStart
                let localSrcOffset = pendingCursor + (copyStart - batchStartTimeline)
                let dstOffset = copyStart - chunkStartSample
                for i in 0..<count {
                    channelData[0][dstOffset + i] += pendingLeft[localSrcOffset + i]
                    channelData[1][dstOffset + i] += pendingRight[localSrcOffset + i]
                }
                let advance = copyEnd - batchStartTimeline
                pendingCursor += advance
                nextFileSample += advance
            } else if batchEndTimeline <= overlapStart {
                pendingCursor = pendingLeft.count
                nextFileSample += remaining
            } else {
                // Batch starts beyond overlapEnd; stop consuming this chunk.
                return true
            }

            if pendingCursor >= pendingLeft.count {
                pendingLeft.removeAll(keepingCapacity: true)
                pendingRight.removeAll(keepingCapacity: true)
                pendingCursor = 0
                return false
            }
            return nextFileSample < (overlapEnd - segStart)
        }

        private mutating func readNextSampleBuffer() -> Bool {
            guard let output, let sampleBuffer = output.copyNextSampleBuffer() else {
                return false
            }
            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            guard numSamples > 0 else { return true }
            // Allocate flexible AudioBufferList storage for non-interleaved 2ch PCM.
            let ablSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride
            let rawABL = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { rawABL.deallocate() }
            let ablPtr = rawABL.assumingMemoryBound(to: AudioBufferList.self)
            var blockBuffer: CMBlockBuffer?
            let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: ablPtr,
                bufferListSize: ablSize,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
            guard status == noErr else { return false }
            let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
            guard let ch0Data = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return false }
            let count0 = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let samples = min(numSamples, count0)
            pendingLeft.replaceSubrange(0..<pendingLeft.count, with: UnsafeBufferPointer(start: ch0Data, count: samples))
            if buffers.count > 1, let ch1Data = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                let count1 = Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size
                let samples1 = min(samples, count1)
                pendingRight.replaceSubrange(0..<pendingRight.count, with: UnsafeBufferPointer(start: ch1Data, count: samples1))
                if samples1 < samples {
                    pendingRight.append(contentsOf: repeatElement(0, count: samples - samples1))
                }
            } else {
                pendingRight = pendingLeft
            }
            pendingCursor = 0
            return true
        }
    }

    private static func loadSegments(_ descriptors: [(fileName: String, url: URL, offsetSeconds: TimeInterval)]) async -> (loaded: [LoadedSegment], unreadableCount: Int) {
        var loaded: [LoadedSegment] = []
        var unreadableCount = 0
        for descriptor in descriptors {
            let asset = AVURLAsset(url: descriptor.url)
            do {
                let duration = try await asset.load(.duration)
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                if let track = tracks.first, CMTimeGetSeconds(duration) > 0 {
                    loaded.append(LoadedSegment(asset: asset, track: track, duration: duration, offsetSeconds: descriptor.offsetSeconds))
                } else {
                    // Distinguish a genuinely 0-byte empty file from non-empty corrupt data.
                    let size = (try? descriptor.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if size > 0 { unreadableCount += 1 }
                }
            } catch {
                unreadableCount += 1
            }
        }
        return (loaded, unreadableCount)
    }

    private static func insert(_ segments: [LoadedSegment], into compositionTrack: AVMutableCompositionTrack) throws {
        var cursorSeconds: TimeInterval = 0
        for segment in segments {
            let insertAt = max(cursorSeconds, segment.offsetSeconds)
            let atTime = CMTime(seconds: insertAt, preferredTimescale: 600)
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: segment.duration),
                of: segment.track,
                at: atTime
            )
            cursorSeconds = insertAt + CMTimeGetSeconds(segment.duration)
        }
    }

    /// Runs the mix and records what it established on the session, so a
    /// failure is durable rather than a log line nobody sees. Returns the
    /// session as it now stands; it is saved only when something changed.
    static func refreshPlaybackMix(for session: RecordingSession,
                                   in recordingsRoot: URL = AppPaths.recordingsDir) async -> RecordingSession {
        var updated = session
        switch await makePlaybackMix(for: session, in: recordingsRoot) {
        case .mixed(let playback):
            updated.playbackFileName = playback
            updated.mixdownFailedAt = nil
        case .failed:
            updated.mixdownFailedAt = Date()
        case .notNeeded:
            // A recording that never needed a mix has full coverage, so a
            // stale failure from an earlier attempt must not keep blocking it.
            guard session.mixdownFailedAt != nil else { return session }
            updated.mixdownFailedAt = nil
        }
        updated.save(in: recordingsRoot)
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
        return updated
    }
}
