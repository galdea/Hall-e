import CoreAudio
import Foundation

/// Observes CoreAudio's default input device so `RecordingService` hears
/// immediately when a microphone (for example, Bluetooth headphones or a USB
/// interface) connects or disconnects mid-recording, instead of waiting only
/// on passive clock drift (M2).
@MainActor
final class CoreAudioInputDeviceMonitor {
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var active = false

    /// Reads the current default input `AudioDeviceID` (or `kAudioObjectUnknown`).
    static func currentDefaultInputDevice() -> AudioDeviceID {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = defaultInputAddress()
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    func start(onChange: @escaping @MainActor (AudioDeviceID) -> Void) {
        stop()
        var address = Self.defaultInputAddress()
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            Task { @MainActor in
                onChange(Self.currentDefaultInputDevice())
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            listenerBlock = block
            active = true
        } else {
            Log.rec.warning("could not install default input device listener: OSStatus \(status, privacy: .public)")
        }
    }

    func stop() {
        guard active, let block = listenerBlock else { return }
        var address = Self.defaultInputAddress()
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        listenerBlock = nil
        active = false
    }

    private static func defaultInputAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}
