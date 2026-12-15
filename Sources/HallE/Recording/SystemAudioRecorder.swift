import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation

/// Captures the explicitly selected output before it reaches the headphones
/// or speakers. Microphone input is handled by the separate microphone track.
@available(macOS 14.2, *)
final class SystemAudioRecorder {
    enum CaptureError: Error, LocalizedError {
        case processNotFound
        case osStatus(String, OSStatus)
        case badFormat
        var errorDescription: String? {
            switch self {
            case .processNotFound: "Target app has no capturable audio process."
            case .osStatus(let op, let s): "\(op) failed (OSStatus \(s))."
            case .badFormat: "Could not read the tap's audio format."
            }
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var writer: SystemAudioFileWriter?
    private let ioQueue = DispatchQueue(label: "cl.gabriel.hall-e.systemaudio")
    private let powerLock = NSLock()
    private var latestPowerDB: Float = -160
    private var latestPowerAt: TimeInterval = -.infinity
    private var firstFrameUptime: TimeInterval?
    private var lastAudibleFrameUptime: TimeInterval?
    private var failedWrite = false
    private var voiceMonitor: VoiceActivityMonitor?

    /// Start capturing only `targetBundleID`'s output to `url`.
    func start(targetBundleID: String, to url: URL) throws {
        try start(source: .application(targetBundleID), to: url)
    }

    func start(source: MeetingAudioSource, to url: URL) throws {
        let desc: CATapDescription
        switch source {
        case .application(let bundleID):
            let processes = Self.processObjects(forBundleID: bundleID)
            guard !processes.isEmpty else { throw CaptureError.processNotFound }
            desc = CATapDescription(stereoMixdownOfProcesses: processes)
        case .computer:
            // Keep Imba-Context's reminders and playback out of the recording.
            guard let ownProcess = Self.processObject(forPID: getpid()) else { throw CaptureError.processNotFound }
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
        case .microphoneOnly:
            throw CaptureError.processNotFound
        }
        try start(description: desc, to: url)
    }

    /// The diagnostic may receive only this instance of Imba-Context, even if
    /// another process with a related bundle identifier is running.
    func startOwnToneCheck(to url: URL) throws {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let process = Self.processObject(forPID: getpid()),
              Self.stringProperty(process, kAudioProcessPropertyBundleID) == bundleID else {
            throw CaptureError.processNotFound
        }
        try start(description: CATapDescription(stereoMixdownOfProcesses: [process]), to: url)
    }

    private func start(description desc: CATapDescription, to url: URL) throws {
        desc.uuid = UUID()
        desc.name = "Imba-Context capture"
        desc.muteBehavior = .unmuted
        desc.isPrivate = true

        do {
            var tap = AudioObjectID(kAudioObjectUnknown)
            try check("AudioHardwareCreateProcessTap", AudioHardwareCreateProcessTap(desc, &tap))
            guard tap != kAudioObjectUnknown else { throw CaptureError.processNotFound }
            tapID = tap

            // The process mixdown follows its sources across physical outputs.
            // Use a built-in output-only device as a stable clock when available;
            // adding a Bluetooth headset or USB interface here would introduce its
            // microphone channels and tie the capture to a removable device.
            var settings: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Imba-Context Capture",
                kAudioAggregateDeviceUIDKey: "cl.gabriel.hall-e.agg.\(desc.uuid.uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: Self.stringProperty(tap, kAudioTapPropertyUID) ?? desc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]],
            ]
            if let outUID = Self.resolveOutputClockUID() {
                settings[kAudioAggregateDeviceMainSubDeviceKey] = outUID
                settings[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outUID]]
            }
            var agg = AudioObjectID(kAudioObjectUnknown)
            try check("AudioHardwareCreateAggregateDevice",
                      AudioHardwareCreateAggregateDevice(settings as CFDictionary, &agg))
            aggregateID = agg

            // Read the aggregate's actual input layout and rate after drift
            // compensation, not the nominal format of the tap's source device.
            let format = try Self.inputFormat(of: agg)
            writer = try SystemAudioFileWriter(format: format, url: url)
            voiceMonitor = try? VoiceActivityMonitor(format: format)
            var newProcID: AudioDeviceIOProcID?
            let st = AudioDeviceCreateIOProcIDWithBlock(&newProcID, aggregateID, ioQueue) { [weak self] _, input, _, _, _ in
                guard let self, let writer = self.writer else { return }
                do {
                    let buffer = try writer.consume(input)
                    self.updatePower(from: buffer)
                    self.voiceMonitor?.consume(buffer)
                } catch {
                    self.powerLock.lock()
                    let firstFailure = !self.failedWrite
                    self.failedWrite = true
                    self.powerLock.unlock()
                    if firstFailure { Log.rec.error("writing the system audio track failed: \(error.localizedDescription, privacy: .public)") }
                }
            }
            try check("AudioDeviceCreateIOProcIDWithBlock", st)
            ioProcID = newProcID
            try check("AudioDeviceStart", AudioDeviceStart(aggregateID, newProcID))
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let proc = ioProcID {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
            ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown)
        }
        // The IOProc block reads `writer` on `ioQueue`; clear it there so any
        // in-flight callback finishes its write before the file closes.
        ioQueue.sync { writer = nil; voiceMonitor = nil }
        powerLock.lock(); latestPowerDB = -160; latestPowerAt = -.infinity; powerLock.unlock()
    }

    func currentPowerDB() -> Float {
        powerLock.lock(); defer { powerLock.unlock() }
        return ProcessInfo.processInfo.systemUptime - latestPowerAt > 1.5 ? .nan : latestPowerDB
    }

    func currentVoiceActivity() -> Bool? { voiceMonitor?.hasVoice }
    func invalidateVoiceActivity() { voiceMonitor?.invalidate() }

    private func updatePower(from buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frames > 0, channelCount > 0 else { return }
        var sum: Float = 0
        if buffer.format.isInterleaved {
            let samples = channels[0]
            for index in 0..<(frames * channelCount) { sum += samples[index] * samples[index] }
        } else {
            for channel in 0..<channelCount {
                let samples = channels[channel]
                for index in 0..<frames { sum += samples[index] * samples[index] }
            }
        }
        let rms = sqrt(sum / Float(frames * channelCount))
        let db = rms > 0 ? 20 * log10(rms) : -160
        powerLock.lock()
        latestPowerDB = db
        latestPowerAt = ProcessInfo.processInfo.systemUptime
        if firstFrameUptime == nil {
            firstFrameUptime = latestPowerAt - Double(frames) / buffer.format.sampleRate
        }
        if db > -85 { lastAudibleFrameUptime = latestPowerAt - Double(frames) / buffer.format.sampleRate }
        powerLock.unlock()
    }

    var captureHealth: (wroteFrames: Bool, heardOutput: Bool, writeFailed: Bool, firstFrameUptime: TimeInterval?, lastAudibleFrameUptime: TimeInterval?) {
        powerLock.lock(); defer { powerLock.unlock() }
        return (firstFrameUptime != nil, lastAudibleFrameUptime != nil, failedWrite, firstFrameUptime, lastAudibleFrameUptime)
    }

    deinit { stop() }

    // MARK: - Lookups

    private func check(_ op: String, _ status: OSStatus) throws {
        if status != noErr { throw CaptureError.osStatus(op, status) }
    }

    static func processObject(forBundleID bundleID: String) -> AudioObjectID? {
        for proc in allProcessObjects() {
            if stringProperty(proc, kAudioProcessPropertyBundleID) == bundleID { return proc }
        }
        return nil
    }

    /// Every audio process object in an app's bundle family: the exact bundle id
    /// plus any sub-bundle (e.g. `net.whatsapp.WhatsApp.*` helpers/extensions).
    /// Used for both the tap and mic-in-use detection so we don't miss the one
    /// process that happens to carry the call audio on a given build.
    static func processObjects(forBundleID bundleID: String) -> [AudioObjectID] {
        allProcessObjects().filter { proc in
            guard let bid = stringProperty(proc, kAudioProcessPropertyBundleID) else { return false }
            return bid == bundleID || bid.hasPrefix(bundleID + ".")
        }
    }

    /// Human-readable dump of active-audio / WhatsApp process objects. Reads only
    /// public properties (no capture) so it needs NO permission. Used by the
    /// `HALLE_DEBUG_AUDIO_PROCESSES=1` diagnostic to confirm, during a live call,
    /// which WhatsApp process is producing input/output.
    static func diagnostics() -> String {
        var lines: [String] = []
        for proc in allProcessObjects() {
            let bid = stringProperty(proc, kAudioProcessPropertyBundleID) ?? "(no bundle id)"
            let inp = isRunningInput(proc), out = isRunningOutput(proc)
            if inp || out || bid.lowercased().contains("whatsapp") {
                lines.append("obj \(proc)  in:\(inp ? "YES" : "no")  out:\(out ? "YES" : "no")  \(bid)")
            }
        }
        if lines.isEmpty { lines.append("(no active-audio or WhatsApp process objects found)") }
        return lines.joined(separator: "\n")
    }

    static func processObject(forPID pid: pid_t) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var inPID = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafeMutablePointer(to: &inPID) { p -> OSStatus in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<pid_t>.size), p, &size, &obj)
        }
        return st == noErr && obj != kAudioObjectUnknown ? obj : nil
    }

    static func allProcessObjects() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var procs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &procs) == noErr else { return [] }
        return procs
    }

    /// Is this process object currently rendering output (used by the detector)?
    static func isRunningOutput(_ proc: AudioObjectID) -> Bool {
        runningFlag(proc, kAudioProcessPropertyIsRunningOutput)
    }

    /// Is this process currently using the mic (used by the call auto-prompt)?
    static func isRunningInput(_ proc: AudioObjectID) -> Bool {
        runningFlag(proc, kAudioProcessPropertyIsRunningInput)
    }

    private static func runningFlag(_ proc: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(proc, &addr, 0, nil, &size, &value) == noErr else { return false }
        return value != 0
    }

    static func stringProperty(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var cf: Unmanaged<CFString>?
        let st = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cf)
        guard st == noErr, let cf else { return nil }
        return cf.takeRetainedValue() as String
    }

    static func currentOutputRoute() -> RecordingOutputRoute? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        var source: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyDataSource
        address.mScope = kAudioDevicePropertyScopeOutput
        let hasSource = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &source) == noErr
        var rate: Float64 = 0
        size = UInt32(MemoryLayout<Float64>.size)
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        address.mScope = kAudioObjectPropertyScopeGlobal
        let hasRate = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr
        return RecordingOutputRoute(device: device, dataSource: hasSource ? source : nil,
                                    sampleRate: hasRate && rate.isFinite && rate > 0 ? rate : nil)
    }

    /// Selects the clock subdevice UID for the aggregate tap: prefers a
    /// built-in output-only device, and safely falls back to the active
    /// default output device's UID on Macs without built-in speakers (e.g.
    /// Mac mini / Mac Studio).
    static func resolveOutputClockUID(builtInUID: String? = builtInOutputClockUID(),
                                      defaultOutputUID: String? = defaultOutputClockUID()) -> String? {
        if let builtInUID, !builtInUID.isEmpty { return builtInUID }
        if let defaultOutputUID, !defaultOutputUID.isEmpty { return defaultOutputUID }
        return nil
    }

    static func defaultOutputClockUID() -> String? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown,
              objectList(device, selector: kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput).isEmpty,
              !objectList(device, selector: kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput).isEmpty
        else { return nil }
        return stringProperty(device, kAudioDevicePropertyDeviceUID)
    }

    private static func builtInOutputClockUID() -> String? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        for device in objectList(system, selector: kAudioHardwarePropertyDevices) {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var transport: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr,
                  transport == kAudioDeviceTransportTypeBuiltIn,
                  objectList(device, selector: kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput).isEmpty,
                  !objectList(device, selector: kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput).isEmpty else { continue }
            if let uid = stringProperty(device, kAudioDevicePropertyDeviceUID) { return uid }
        }
        return nil
    }

    private static func objectList(_ id: AudioObjectID, selector: AudioObjectPropertySelector,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &values) == noErr else { return [] }
        return values
    }

    private static func inputFormat(of device: AudioObjectID) throws -> AVAudioFormat {
        let streams = objectList(device, selector: kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
        guard streams.count == 1, let stream = streams.first else { throw CaptureError.badFormat }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format) == noErr,
              let result = AVAudioFormat(streamDescription: &format) else { throw CaptureError.badFormat }
        return result
    }
}
