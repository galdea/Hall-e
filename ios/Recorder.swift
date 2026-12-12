import SwiftUI
import AVFoundation

@MainActor final class Recorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published var records: [Meeting] = []
    @Published var started: Date?
    @Published var error: String?
    @Published var requesting = false
    private let library = Library(root: URL.applicationSupportDirectory.appendingPathComponent("Reuniones"))
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?

    func refresh() {
        do { records = try library.meetings() }
        catch { self.error = "No pudimos abrir tus reuniones. Revisa el almacenamiento." }
    }

    func listen(_ file: URL?) {
        player?.stop()
        guard let file, started == nil else { return }
        do {
            player = try AVAudioPlayer(contentsOf: file)
            guard player?.play() == true else { throw CocoaError(.fileReadCorruptFile) }
        } catch { self.error = "No pudimos reproducir el audio. Conservamos el archivo original." }
    }

    func start(_ project: String) async {
        guard !requesting, started == nil else { return }
        requesting = true
        defer { requesting = false }
        listen(nil)
        do {
            let url = try library.destination(project: project)
            #if os(iOS)
            guard await AVAudioApplication.requestRecordPermission() else {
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
            guard audio.record() else { throw CocoaError(.fileWriteUnknown) }
            recorder = audio
            started = Date()
        } catch {
            finish()
            self.error = "No pudimos grabar. Prueba un nombre corto sin barras y revisa el espacio disponible."
        }
    }

    func finish() {
        recorder?.delegate = nil
        recorder?.stop()
        recorder = nil
        started = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
