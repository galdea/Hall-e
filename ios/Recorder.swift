import SwiftUI
import AVFoundation
#if os(iOS)
import UserNotifications
#endif

@MainActor final class Recorder: NSObject, ObservableObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
    @Published var records: [Meeting] = []
    /// Timer anchor for the current session. After a resume it is shifted back by the time already
    /// recorded, so `Text(started, style: .timer)` keeps counting from the session total.
    @Published var started: Date?
    /// Recording and library failures (start, resume, rename, delete, list). Shown once, then consumed.
    @Published var error: String?
    /// Playback failures stay in the recording detail and never reach the Home alert.
    @Published var playbackError: String?
    /// Why the session is paused when it wasn't a call or another app (e.g. a lost audio route).
    @Published private(set) var pauseNotice: String?
    @Published var requesting = false
    @Published var silencePrompt = false
    @Published var pausedByInterruption = false
    /// Session time recorded before the interruption; shown while paused.
    @Published private(set) var pausedElapsed: TimeInterval?
    @Published var permissionDenied = false
    @Published var routeNotice: String?
    @Published var activeInputName: String?
    @Published private(set) var activeProject = Library.defaultProject
    // Playback state for the recording detail.
    @Published private(set) var playing: URL?
    @Published private(set) var isPlaying = false
    @Published private(set) var playbackTime: TimeInterval = 0
    @Published private(set) var playbackDuration: TimeInterval = 0
    private let library = Library(root: URL.applicationSupportDirectory.appendingPathComponent("Reuniones"))
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var playbackTimer: Timer?
    private var resumePlaybackAfterInterruption = false
    private var silenceReminder = SilenceReminder()
    private var silenceTimer: Timer?
    private var lastRecorderTime: TimeInterval = 0
    private var routeNoticeTask: Task<Void, Never>?
    // A session can span several files when an interruption finalizes the current one.
    private var sessionStart: Date?
    private var sessionParts: [URL] = []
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
            content.title = tr("¿Sigues en la reunión?", "Still in the meeting?")
            content.body = tr("No detectamos sonido en el micrófono. Abre Imba Context para seguir o detener la grabación.",
                              "We can't hear anything on the microphone. Open Imba Context to keep recording or stop.")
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
        NotificationCenter.default.addObserver(self, selector: #selector(audioRouteChanged(_:)),
                                               name: AVAudioSession.routeChangeNotification, object: nil)
        #endif
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    static func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    #if os(iOS)
    @objc nonisolated private func audioInterrupted(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        Task { @MainActor in
            switch type {
            case .began:
                // Playback is handled on its own: iOS already paused the player, so mirror that state.
                self.pausePlaybackForInterruption()
                guard self.started != nil else { return }
                await self.pauseSession(notice: nil)
            case .ended:
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                if options.contains(.shouldResume), self.pausedByInterruption, self.started == nil {
                    await self.resumeAfterInterruption()
                } else if options.contains(.shouldResume), self.resumePlaybackAfterInterruption, self.started == nil {
                    self.resumePlaybackAfterInterruption = false
                    self.resumePlayback()
                } else {
                    self.resumePlaybackAfterInterruption = false
                }
            @unknown default:
                break
            }
        }
    }

    /// Finalizes the current file and leaves the session paused and resumable. Nothing recorded is lost.
    /// `notice` explains a pause that wasn't caused by a call or another app.
    private func pauseSession(notice: String?) async {
        guard let beganAt = started else { return }
        let seconds = Date().timeIntervalSince(beganAt)
        let elapsed = Self.formatElapsed(seconds)
        // Finalize the current file so the audio survives if iOS suspends the app.
        finish(clearInterruption: false)
        pausedElapsed = seconds
        pausedByInterruption = true
        pauseNotice = notice
        // The home screen shows the paused state and a "Resume" button; no alert on top of it.
        let spoken = tr("Grabación en pausa a los \(elapsed). Lo grabado está guardado.",
                        "Recording paused at \(elapsed). What was recorded is saved.")
        UIAccessibility.post(notification: .announcement, argument: notice.map { $0 + " " + spoken } ?? spoken)
        if UIApplication.shared.applicationState != .active {
            let content = UNMutableNotificationContent()
            content.title = tr("Grabación en pausa (\(elapsed))", "Recording paused (\(elapsed))")
            content.body = (notice.map { $0 + " " } ?? "") + tr("Lo grabado está guardado en Imba Context. Abre la app para reanudar.",
                                                               "What was recorded is saved in Imba Context. Open the app to resume.")
            content.interruptionLevel = .timeSensitive
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "imba-recording-interrupted", content: content, trigger: nil))
        }
    }

    private static func displayName(for port: AVAudioSessionPortDescription?) -> String {
        if let name = port?.portName.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return tr("micrófono del iPhone", "iPhone microphone")
    }

    @discardableResult
    private func selectPreferredInput(in session: AVAudioSession) -> AVAudioSessionPortDescription? {
        let inputs = session.availableInputs ?? []
        let priority: [AVAudioSession.Port] = [.headsetMic, .bluetoothHFP, .usbAudio, .builtInMic]
        let preferred = priority.compactMap { portType in
            inputs.first { $0.portType == portType }
        }.first ?? inputs.first
        try? session.setPreferredInput(preferred)
        return session.currentRoute.inputs.first ?? preferred
    }

    @objc nonisolated private func audioRouteChanged(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        guard reason == .oldDeviceUnavailable || reason == .newDeviceAvailable else { return }
        Task { @MainActor in
            guard self.started != nil else {
                // Unplugged headphones must not keep playing out loud through the speaker.
                if reason == .oldDeviceUnavailable, let player = self.player, player.isPlaying { player.pause() }
                self.syncPlaybackState()
                return
            }
            let session = AVAudioSession.sharedInstance()
            var configured = true
            do {
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
                try session.setActive(true)
            } catch {
                configured = false
            }
            let activePort = configured ? self.selectPreferredInput(in: session) : session.currentRoute.inputs.first
            var stillRecording = self.recorder?.isRecording ?? false
            if !stillRecording, configured, let activeRecorder = self.recorder {
                stillRecording = activeRecorder.record() && activeRecorder.isRecording
            }
            guard stillRecording else {
                // The new route couldn't be used: keep what was recorded and offer to resume.
                await self.pauseSession(notice: tr("No pudimos seguir grabando con el nuevo audio.",
                                                   "We couldn't keep recording with the new audio device."))
                return
            }
            let inputName = Self.displayName(for: activePort)
            self.activeInputName = inputName
            let notice = reason == .oldDeviceUnavailable
                ? tr("Audífonos desconectados. Grabando con \(inputName).", "Headphones disconnected. Recording with \(inputName).")
                : tr("Audio conectado. Grabando con \(inputName).", "Audio connected. Recording with \(inputName).")
            self.showRouteNotice(notice)
            UIAccessibility.post(notification: .announcement, argument: notice)
        }
    }
    #endif

    /// Shows a route change briefly; it hides itself after a few seconds or when dismissed.
    private func showRouteNotice(_ notice: String) {
        routeNoticeTask?.cancel()
        routeNotice = notice
        routeNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.routeNotice = nil
        }
    }

    func dismissRouteNotice() {
        routeNoticeTask?.cancel()
        routeNoticeTask = nil
        routeNotice = nil
    }

    /// Continues the paused session in the same folder, keeping the session time.
    func resumeAfterInterruption() async {
        guard pausedByInterruption, started == nil else { return }
        await start(activeProject, resuming: true)
    }

    /// Ends a paused session without recording more. Everything recorded is already saved.
    func endPausedSession() {
        guard pausedByInterruption else { return }
        pausedByInterruption = false
        pausedElapsed = nil
        pauseNotice = nil
        sessionStart = nil
        sessionParts = []
        #if os(iOS)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["imba-recording-interrupted"])
        UIAccessibility.post(notification: .announcement, argument: tr("Grabación guardada en \(folderLabel(activeProject))",
                                                                       "Recording saved in \(folderLabel(activeProject))"))
        #endif
    }

    func refresh() {
        do { records = try library.meetings() }
        catch { self.error = tr("No pudimos abrir tus reuniones. Revisa el almacenamiento.",
                                "We couldn't open your meetings. Check your storage.") }
    }

    /// Clears a recording/library error once it has been shown (alert, banner or detail).
    func consumeError() {
        error = nil
        permissionDenied = false
    }

    // MARK: Playback

    /// Stops playback when `file` is nil; otherwise starts playing it from the beginning.
    func listen(_ file: URL?) {
        stopPlayback()
        playbackError = nil
        guard let file else { return }
        togglePlayback(file)
    }

    private static let playbackFailure = tr("No pudimos reproducir el audio. Conservamos el archivo original.",
                                            "We couldn't play the audio. The original file is kept.")

    private func activatePlaybackSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        #endif
    }

    /// Play/pause for one recording. A different file stops the current one first.
    func togglePlayback(_ file: URL) {
        guard started == nil else { return }
        playbackError = nil
        resumePlaybackAfterInterruption = false
        if playing == file, let player {
            if player.isPlaying { player.pause(); syncPlaybackState() }
            else { resumePlayback() }
            return
        }
        stopPlayback()
        do {
            try activatePlaybackSession()
            let next = try AVAudioPlayer(contentsOf: file)
            next.delegate = self
            guard next.play() else { throw CocoaError(.fileReadCorruptFile) }
            player = next
            playing = file
            playbackDuration = next.duration
            playbackTime = 0
            syncPlaybackState()
        } catch {
            playbackError = Self.playbackFailure
        }
    }

    /// Resumes the current player, reactivating the audio session that an interruption may have ended.
    private func resumePlayback() {
        guard started == nil, let player else { return }
        do {
            try activatePlaybackSession()
            guard player.play() else { throw CocoaError(.fileReadUnknown) }
        } catch {
            playbackError = Self.playbackFailure
        }
        syncPlaybackState()
    }

    private func pausePlaybackForInterruption() {
        guard let player else { return }
        // iOS pauses the player itself; remember whether it was playing so `.shouldResume` can continue.
        resumePlaybackAfterInterruption = isPlaying || player.isPlaying
        player.pause()
        syncPlaybackState()
    }

    /// `isPlaying` always mirrors the real player, whatever paused it (interruption, route, end of file).
    private func syncPlaybackState() {
        let active = player?.isPlaying ?? false
        if isPlaying != active { isPlaying = active }
        if let player { playbackTime = player.currentTime }
        if active { if playbackTimer == nil { startPlaybackTimer() } } else { stopPlaybackTimer() }
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(0, time), player.duration)
        playbackTime = player.currentTime
    }

    private func stopPlayback() {
        player?.stop()
        player?.delegate = nil
        player = nil
        playing = nil
        isPlaying = false
        playbackTime = 0
        playbackDuration = 0
        resumePlaybackAfterInterruption = false
        stopPlaybackTimer()
    }

    private func startPlaybackTimer() {
        stopPlaybackTimer()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.syncPlaybackState()
            }
        }
    }

    private func stopPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let url = player.url
        Task { @MainActor in
            guard self.playing == url else { return }
            self.resumePlaybackAfterInterruption = false
            self.isPlaying = false
            self.playbackTime = 0
            self.player?.currentTime = 0
            self.stopPlaybackTimer()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let url = player.url
        Task { @MainActor in
            guard self.playing == url else { return }
            self.player?.stop()
            self.syncPlaybackState()
            self.playbackError = Self.playbackFailure
        }
    }

    // MARK: Manage recordings

    func rename(_ meeting: Meeting, to title: String) {
        do {
            try library.rename(meeting, to: title)
            refresh()
        } catch {
            self.error = tr("No pudimos cambiar el nombre. La grabación no cambió.",
                            "We couldn't rename it. The recording is unchanged.")
        }
    }

    /// Deletes a recording and its local transcript, participants and pending job. Returns true on success.
    @discardableResult
    func delete(_ meeting: Meeting) -> Bool {
        guard started == nil, !requesting else { return false }
        if playing == meeting.id { stopPlayback() }
        do {
            try library.delete(meeting)
            sessionParts.removeAll { $0 == meeting.id }
            refresh()
            return true
        } catch {
            refresh()
            self.error = tr("No pudimos eliminar la grabación por completo. Revisa la lista.",
                            "We couldn't fully delete the recording. Check the list.")
            return false
        }
    }

    // MARK: Recording

    func start(_ project: String, resuming: Bool = false) async {
        guard !requesting, started == nil else { return }
        requesting = true
        error = nil
        permissionDenied = false
        let resumeElapsed = resuming ? (pausedElapsed ?? 0) : nil
        dismissRouteNotice()
        activeInputName = nil
        activeProject = project.isEmpty ? Library.defaultProject : project
        defer { requesting = false }
        stopPlayback()
        do {
            let url = try library.destination(project: activeProject)
            #if os(iOS)
            guard await AVAudioApplication.requestRecordPermission() else {
                permissionDenied = true
                error = tr("Permite el acceso al micrófono en Ajustes para grabar.",
                           "Allow microphone access in Settings to record.")
                return
            }
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            activeInputName = Self.displayName(for: selectPreferredInput(in: session))
            #endif
            let audio = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96000
            ])
            audio.delegate = self
            audio.isMeteringEnabled = true
            guard audio.record() else { throw CocoaError(.fileWriteUnknown) }
            recorder = audio
            started = Date().addingTimeInterval(-(resumeElapsed ?? 0))
            pausedByInterruption = false
            pausedElapsed = nil
            pauseNotice = nil
            if resuming, let first = sessionParts.first, let base = sessionStart {
                labelSessionParts(first: first, base: base, newPart: url)
            } else {
                sessionStart = Date()
                sessionParts = []
            }
            sessionParts.append(url)
            silenceReminder = SilenceReminder()
            lastRecorderTime = 0
            silenceTimer?.invalidate()
            silenceTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.observeSilence() }
            }
            #if os(iOS)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["imba-recording-interrupted"])
            UIAccessibility.post(notification: .announcement,
                                 argument: resuming ? tr("Grabación reanudada", "Recording resumed") : tr("Grabación iniciada", "Recording started"))
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
            #endif
        } catch {
            finish(clearInterruption: resumeElapsed == nil)
            self.error = tr("No pudimos grabar. Prueba un nombre corto sin barras y revisa el espacio disponible.",
                            "We couldn't record. Try a short name without slashes and check the available space.")
        }
        // A failed resume keeps the session paused so the person can try again or end it.
        if let resumeElapsed, started == nil {
            pausedByInterruption = true
            pausedElapsed = resumeElapsed
        }
    }

    /// Names every file of an interrupted session "<start> · part N" so the list shows they belong together.
    /// Files the person already renamed keep their name.
    private func labelSessionParts(first: URL, base: Date, newPart: URL) {
        let stamp = base.formatted(date: .abbreviated, time: .shortened)
        let all = sessionParts + [newPart]
        for (index, file) in all.enumerated() {
            let meeting = Meeting(id: file, date: base)
            guard !FileManager.default.fileExists(atPath: meeting.titleFile.path) else { continue }
            try? library.rename(meeting, to: tr("\(stamp) · parte \(index + 1)", "\(stamp) · part \(index + 1)"))
        }
    }

    func finish(clearInterruption: Bool = true) {
        let wasRecording = started != nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        silencePrompt = false
        dismissRouteNotice()
        activeInputName = nil
        if clearInterruption {
            pausedByInterruption = false
            pausedElapsed = nil
            pauseNotice = nil
            sessionStart = nil
            sessionParts = []
        }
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
            UIAccessibility.post(notification: .announcement, argument: tr("Grabación guardada en \(folderLabel(activeProject))",
                                                                           "Recording saved in \(folderLabel(activeProject))"))
        }
        #endif
        refresh()
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let url = recorder.url
        Task { @MainActor in
            guard self.recorder?.url == url else { return }
            self.finish()
            if !flag { self.error = tr("La grabación se interrumpió. Revisa el audio guardado.",
                                       "The recording stopped unexpectedly. Check the saved audio.") }
        }
    }
}
