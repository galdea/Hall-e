import SwiftUI
import AVFoundation
#if os(iOS)
import UserNotifications
#endif

@MainActor final class Recorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published var records: [Meeting] = []
    @Published var started: Date?
    @Published var error: String?
    @Published var requesting = false
    @Published var silencePrompt = false
    @Published var pausedByInterruption = false
    @Published var permissionDenied = false
    private let library = Library(root: URL.applicationSupportDirectory.appendingPathComponent("Reuniones"))
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var silenceReminder = SilenceReminder()
    private var silenceTimer: Timer?
    private var lastRecorderTime: TimeInterval = 0
    private var activeProject = "Mis reuniones"
    private let silenceNotificationID = "imba-recording-silence"

    private func observeSilence() {
        guard let recorder, recorder.isRecording else {
            _ = silenceReminder.observe(at: Date(), power: nil)
            return
        }
        let clock = recorder.currentTime
        guard clock > lastRecorderTime else {
            _ = silenceReminder.observe(at: Date(), power: nil)
            return
        }
        lastRecorderTime = clock
        recorder.updateMeters()
        let shouldPrompt = silenceReminder.observe(at: Date(), power: recorder.averagePower(forChannel: 0))
        if !silenceReminder.prompted && silencePrompt {
            silencePrompt = false
            #if os(iOS)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [silenceNotificationID])
            #endif
        }
        guard shouldPrompt else { return }
        silencePrompt = true
        #if os(iOS)
        if UIApplication.shared.applicationState != .active {
            let content = UNMutableNotificationContent()
            content.title = "¿Sigues en la reunión?"
            content.body = "No detectamos sonido en el micrófono. Abre Imba Context para seguir o detener la grabación."
            content.interruptionLevel = .timeSensitive
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: silenceNotificationID, content: content, trigger: nil))
        }
        #endif
    }

    func keepRecordingAfterSilence() {
        silenceReminder.keepRecording()
        silencePrompt = false
        #if os(iOS)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [silenceNotificationID])
        #endif
    }

    override init() {
        super.init()
        #if os(iOS)
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterrupted(_:)),
                                               name: AVAudioSession.interruptionNotification, object: nil)
        #endif
    }

    #if os(iOS)
    private static func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    @objc nonisolated private func audioInterrupted(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        Task { @MainActor in
            switch type {
            case .began:
                guard let beganAt = self.started else { return }
                let elapsed = Self.formatElapsed(Date().timeIntervalSince(beganAt))
                self.finish(clearInterruption: false)
                self.pausedByInterruption = true
                self.error = "Una llamada o app interrumpió la grabación a los \(elapsed). Lo grabado está guardado."
                if UIApplication.shared.applicationState != .active {
                    let content = UNMutableNotificationContent()
                    content.title = "Grabación en pausa (\(elapsed))"
                    content.body = "Lo grabado está guardado en Imba Context. Abre la app para reanudar."
                    content.interruptionLevel = .timeSensitive
                    try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "imba-recording-interrupted", content: content, trigger: nil))
                }
            case .ended:
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                if options.contains(.shouldResume), self.pausedByInterruption, self.started == nil {
                    await self.resumeAfterInterruption()
                }
            @unknown default:
                break
            }
        }
    }

    func resumeAfterInterruption() async {
        pausedByInterruption = false
        await start(activeProject)
    }
    #endif

    func refresh() {
        do { records = try library.meetings() }
        catch { self.error = "No pudimos abrir tus reuniones. Revisa el almacenamiento." }
    }

    func listen(_ file: URL?) {
        player?.stop()
        guard let file, started == nil else { return }
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            #endif
            player = try AVAudioPlayer(contentsOf: file)
            guard player?.play() == true else { throw CocoaError(.fileReadCorruptFile) }
        } catch { self.error = "No pudimos reproducir el audio. Conservamos el archivo original." }
    }

    func start(_ project: String) async {
        guard !requesting, started == nil else { return }
        requesting = true
        error = nil
        permissionDenied = false
        pausedByInterruption = false
        activeProject = project.isEmpty ? "Mis reuniones" : project
        defer { requesting = false }
        listen(nil)
        do {
            let url = try library.destination(project: activeProject)
            #if os(iOS)
            guard await AVAudioApplication.requestRecordPermission() else {
                permissionDenied = true
                error = "Permite el acceso al micrófono en Ajustes para grabar."
                return
            }
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            #endif
            let audio = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96000
            ])
            audio.delegate = self
            audio.isMeteringEnabled = true
            guard audio.record() else { throw CocoaError(.fileWriteUnknown) }
            recorder = audio
            started = Date()
            silenceReminder = SilenceReminder()
            lastRecorderTime = 0
            silenceTimer?.invalidate()
            silenceTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.observeSilence() }
            }
            #if os(iOS)
            UIAccessibility.post(notification: .announcement, argument: "Grabación iniciada")
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
            #endif
        } catch {
            finish()
            self.error = "No pudimos grabar. Prueba un nombre corto sin barras y revisa el espacio disponible."
        }
    }

    func finish(clearInterruption: Bool = true) {
        let wasRecording = started != nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        silencePrompt = false
        if clearInterruption { pausedByInterruption = false }
        silenceReminder = SilenceReminder()
        #if os(iOS)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [silenceNotificationID])
        #endif
        recorder?.delegate = nil
        recorder?.stop()
        recorder = nil
        started = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if wasRecording && clearInterruption {
            UIAccessibility.post(notification: .announcement, argument: "Grabación guardada en \(activeProject)")
        }
        #endif
        refresh()
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let url = recorder.url
        Task { @MainActor in
            guard self.recorder?.url == url else { return }
            self.finish()
            if !flag { self.error = "La grabación se interrumpió. Revisa el audio guardado." }
        }
    }
}
