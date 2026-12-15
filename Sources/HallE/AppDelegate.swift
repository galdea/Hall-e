import AppKit
import AVFoundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var accountSyncTask: Task<Void, Never>?
    private var accountForegroundTimer: Timer?
    private var accountWindowObservers: [NSObjectProtocol] = []
    private var statusItemController: StatusItemController?

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        // Operator driver for the Deepgram migration gates. Runs one step and
        // exits without installing the status item or starting a calendar sync:
        // `HALLE_DEEPGRAM_OP=status` on a debug-configuration build.
        // Debug builds only: its `store-key` and `grant-consent` steps write the
        // Deepgram key and the cloud-audio consent straight from the environment,
        // which a shipped build must never do. In a release build Settings →
        // Transcription stores the primary key (same app-owned Keychain ACL) and
        // records the consent; see docs/operations/MEETING_PIPELINE.md for the
        // steps that have no Settings equivalent.
        #if DEBUG
        if let operation = DeepgramMigrationOps.requestedOperation {
            Task { @MainActor in
                await DeepgramMigrationOps.run(operation)
                exit(0)
            }
            return
        }
        #endif

        #if !MAC_APP_STORE
        // Diagnostic: print WhatsApp/active audio process objects and exit. Reads
        // public properties only (no capture, no permission). Run during a live
        // call: `HALLE_DEBUG_AUDIO_PROCESSES=1 /Applications/Imba-Context.app/Contents/MacOS/Imba-Context`
        if ProcessInfo.processInfo.environment["HALLE_DEBUG_AUDIO_PROCESSES"] == "1" {
            if #available(macOS 14.2, *) {
                FileHandle.standardOutput.write(Data((SystemAudioRecorder.diagnostics() + "\n").utf8))
            } else {
                FileHandle.standardOutput.write(Data("requires macOS 14.2+\n".utf8))
            }
            exit(0)
        }

        // Diagnostic: actually run the WhatsApp tap for N seconds (default 8) and
        // report captured bytes/frames. This is the path that triggers the
        // "System Audio Recording" permission — run it DURING a live call:
        // `HALLE_DEBUG_CAPTURE_WHATSAPP=8 /Applications/Imba-Context.app/Contents/MacOS/Imba-Context`
        if let secStr = ProcessInfo.processInfo.environment["HALLE_DEBUG_CAPTURE_WHATSAPP"] {
            let seconds = Double(secStr) ?? 8
            let out = FileHandle.standardOutput
            if #available(macOS 14.2, *) {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("halle-whatsapp-test.m4a")
                try? FileManager.default.removeItem(at: url)
                let rec = SystemAudioRecorder()
                do {
                    try rec.start(targetBundleID: "net.whatsapp.WhatsApp", to: url)
                    out.write(Data("capturing WhatsApp for \(seconds)s → \(url.path)\n".utf8))
                    Thread.sleep(forTimeInterval: seconds)
                    rec.stop()
                    let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
                    var report = "stopped. file: \(size) bytes"
                    if let f = try? AVAudioFile(forReading: url) {
                        report += ", \(f.length) frames @ \(Int(f.processingFormat.sampleRate))Hz"
                    }
                    report += size > 2000 ? "  → CAPTURED (play the file to hear the other party)\n"
                                          : "  → EMPTY (permission denied, or zero-samples: try during an ACTIVE call)\n"
                    out.write(Data(report.utf8))
                } catch {
                    out.write(Data("capture failed: \(error.localizedDescription)\n".utf8))
                }
            } else {
                out.write(Data("requires macOS 14.2+\n".utf8))
            }
            exit(0)
        }

        #endif

        Log.app.info("Imba-Context launching, bundle \(Bundle.main.bundleIdentifier ?? "nil", privacy: .public)")
        // Earlier builds reached providers through URLSession.shared, whose
        // on-disk cache kept transcript and calendar response bodies under
        // ~/Library/Caches. Nothing caches now; this clears what they left.
        PrivateHTTP.purgeSharedResponseCache()
        installMainMenu()
        // Menu titles and actions are baked in at install time, so rebuild them
        // when the language changes instead of waiting for the next launch.
        NotificationCenter.default.addObserver(
            forName: .halleAppLanguageChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.installMainMenu() }
        }
        // Recording state moves one item, so only that item is touched.
        // `.halleRecordingChanged` fires for every library change — renames,
        // prunes, imports, deletions and every screen-clip state change — and
        // replacing `NSApp.mainMenu` on each of them would also replace the
        // Edit menu that routes ⌘X/⌘C/⌘V to whatever text field is focused.
        NotificationCenter.default.addObserver(
            forName: .halleRecordingChanged, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                // The item keeps whichever target the menu was installed with,
                // so this closure needs no capture at all.
                let item = AppDelegate.recordingItem(in: NSApp.mainMenu)
                AppDelegate.applyRecordingState(to: item,
                                                isRecording: RecordingService.shared.isRecording,
                                                target: item?.target)
            }
        }
        DebugFixtures.loadIfRequested()
        AppState.shared.startObserving()
        if DebugFixtures.isActive {
            // Only the explicitly pinned local account fixture can run the account refresh loop.
            if DebugFixtures.accountFlow, AccountAgendaModel.shared.permitsAutomaticRefresh { startAccountRefresh() }
            statusItemController = StatusItemController()
            WorkspaceWindowController.shared.show()
            if ProcessInfo.processInfo.environment["HALLE_DEBUG_SHOW_POPOVER"] == "1" {
                statusItemController?.showPopover()
            }
            return
        }
        NotificationScheduler.shared.configure()
        if AppPreferences.notificationsEnabled {
            // Adopt the existing decision only. The macOS prompt belongs to the
            // moment the user turns reminders on, not to a quiet launch.
            Task { await NotificationScheduler.shared.adoptExistingAuthorization() }
        }
        // Runs before the recovery passes so those see each recording at its
        // final path and re-save it there.
        RecordingLibrary.migrateFlatLayoutOnce()
        // After the layout migration, so it reads every recording, and before
        // the passes that queue work: phantom spend blocks a queued job at the
        // spend guard before it can reach a provider at all.
        CloudTranscriptionSpendLedger.repairStaleReservationsOnce()
        RecordingStore.reconcileStaleTranscripts()
        RecordingStore.enqueueLegacyFailuresForRetryOnce()
        RecordingStore.enqueueAppleSpeechFallbacksForRetryOnce()
        RecordingRecovery.reconcileInterruptedCaptures()
        // The one shared screen-recording controller for the app, with the real
        // capture engine behind it (ADR 0011 D2). Nothing is presented and no
        // permission is asked for here — the quiet-launch rule still holds.
        ScreenRecorderCenter.installLive()
        Log.rec.info("transcription recovery startup: \(RecordingStore.queuedSessions().count, privacy: .public) queued job(s)")
        // Resume durable jobs without replacing user-selected providers.
        Task { @MainActor in
            Log.rec.info("transcription recovery task started")
            // Clips first: the pipeline below saves whole-session copies, so a
            // clip written into `session.json` after it starts could be lost
            // (ADR 0011 D5).
            await RecordingRecovery.reconcileScreenClips()
            await RecordingCoordinator.resumeQueuedJobsWhenIdle()
            _ = TranscriptMarkdownMaterializer.materializeMissingCompletedSessions()
            Log.rec.info("transcription recovery task finished")
        }
        if ObsidianVaultConfig.load() != nil {
            Task { await VaultIndex.shared.reindex() }
        }
        #if !MAC_APP_STORE
        Task { await ProjectSourceImportCoordinator.shared.refreshLinkedCodexSources() }
        #endif
        statusItemController = StatusItemController()
        startAccountRefresh()

        // Imba-Context starts in the menu bar. Only the first ever launch opens a
        // window by itself, so a launch at login — or any later launch — stays
        // out of the way; the workspace opens on an explicit reopen.
        if ProcessInfo.processInfo.environment["HALLE_DEBUG_FIXTURES"] != "1" {
            switch OnboardingState.launchPresentation(onboardingCompleted: AppPreferences.onboardingCompleted) {
            case .onboarding: WorkspaceWindowController.shared.show()
            case .menuBarOnly: break
            }
        }

        NotificationCenter.default.addObserver(
            forName: .halleManualRefresh, object: nil, queue: .main
        ) { _ in
            Task { await SyncCoordinator.shared.syncAll() }
        }
        NotificationCenter.default.addObserver(
            forName: .halleShowPopover, object: nil, queue: .main
        ) { [weak self] _ in
            self?.statusItemController?.showPopover()
        }
        NotificationCenter.default.addObserver(
            forName: .halleProjectKnowledgeChanged, object: nil, queue: .main
        ) { note in
            if let projectId = note.userInfo?["projectId"] as? String {
                Task { await ProjectIntelligenceService.shared.scheduleRefresh(projectId: projectId) }
            } else {
                Task { await ProjectIntelligenceService.shared.scheduleRefreshAll() }
            }
        }

        // Periodic + event-based syncing (timer, wake, network). Skipped under
        // fixtures so directly-inserted sample data isn't rebuilt away.
        if ProcessInfo.processInfo.environment["HALLE_DEBUG_FIXTURES"] != "1" {
            RefreshScheduler.shared.start()
            #if !MAC_APP_STORE
            CallDetectionCoordinator.shared.start()
            #endif
        }

        // Debug hooks for headless verification (no effect unless env var set):
        // useful when the menu-bar icon is hidden behind the notch on a full bar.
        let env = ProcessInfo.processInfo.environment
        if env["HALLE_DEBUG_SHOW_SETTINGS"] == "1" {
            SettingsWindowController.shared.show()
        }
        if env["HALLE_DEBUG_SHOW_POPOVER"] == "1" {
            statusItemController?.showPopover()
        }
        if env["HALLE_DEBUG_SHOW_WORKSPACE"] == "1" {
            WorkspaceWindowController.shared.show()
        }
    }

    @MainActor private func startAccountRefresh() {
        accountSyncTask = Task { await AccountAgendaModel.shared.periodicSync { WorkspaceWindowController.shared.isForeground } }
        let center = NotificationCenter.default
        accountWindowObservers.append(center.addObserver(forName: .halleTranscriptFinalized, object: nil, queue: .main) { _ in
            Task { @MainActor in await AccountAgendaModel.shared.completedMacTranscriptDidChange() }
        })
        for notification in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                             NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            accountWindowObservers.append(center.addObserver(forName: notification, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor in
                    self?.updateAccountForegroundTimer()
                    if note.name == NSApplication.didBecomeActiveNotification || note.name == NSWindow.didBecomeKeyNotification {
                        await AccountAgendaModel.shared.wakeAndSyncNow()
                    }
                }
            })
        }
        accountWindowObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    await AccountAgendaModel.shared.wakeAndSyncNow()
                }
            }
        )
        updateAccountForegroundTimer()
    }

    @MainActor private func updateAccountForegroundTimer() {
        guard WorkspaceWindowController.shared.isForeground else {
            accountForegroundTimer?.invalidate()
            accountForegroundTimer = nil
            return
        }
        guard accountForegroundTimer == nil else { return }
        Task { await Self.pollForegroundAgenda() }
        let timer = Timer(timeInterval: 5, repeats: true) { _ in Task { await Self.pollForegroundAgenda() } }
        accountForegroundTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor private static func pollForegroundAgenda() async {
        guard WorkspaceWindowController.shared.isForeground else { return }
        await AccountAgendaModel.shared.automaticRefresh(maintenance: false, foreground: true)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            // halle://invite only ever shows a card. Joining takes the person pressing "Unirme" in
            // it: a link opened from a web page must not be able to put anyone inside a project.
            switch ProjectInvitationLink.route(for: url) {
            case .invitation(let token):
                NSApp.activate(ignoringOtherApps: true)
                InvitationLinkWindowController.shared.show(token: token)
                continue
            case .broken:
                NSApp.activate(ignoringOtherApps: true)
                InvitationLinkWindowController.shared.showBrokenLink()
                continue
            case .notAnInvitation:
                break
            }
            // halle://mcp-consent only ever shows a sheet; approving takes the person pressing "Allow".
            switch AccountMCPConsentLink.route(for: url) {
            case .consent(let requestId):
                NSApp.activate(ignoringOtherApps: true)
                MCPConsentWindowController.shared.show(requestId: requestId)
                continue
            case .broken:
                NSApp.activate(ignoringOtherApps: true)
                MCPConsentWindowController.shared.showBrokenLink()
                continue
            case .notMCPConsent:
                break
            }
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.scheme == "halle", components.host == "pair",
                  components.path.isEmpty, components.fragment == nil,
                  let items = components.queryItems, items.count == 1,
                  items[0].name == "payload", let payload = items[0].value, !payload.isEmpty,
                  (try? SharedMeetingCoordinator.parseInvitation(url.absoluteString)) != nil else {
                continue
            }
            NSApp.activate(ignoringOtherApps: true)
            SharedMeetingWindowController.shared.show(invitation: url.absoluteString)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        OnboardingWindowController.shared.noteTerminationWhileOpen()
        accountSyncTask?.cancel()
        accountForegroundTimer?.invalidate()
        for observer in accountWindowObservers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        VaultAccess.stopAccessingVault()
    }

    /// ADR 0011 D8: the app must not quit while a clip's file is still being
    /// written or closed. The audio case already waited; it now covers the clip
    /// too, because `RecordingService`'s finalize path awaits the screen gate
    /// before it sends the termination reply. The third case is a clip running
    /// without an audio capture to hang the wait on — it cannot happen through
    /// the UI (D3), but a picker left up while the meeting ended lands here.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let recorder = RecordingService.shared
        switch ScreenRecorderCenter.terminationPlan(
            audioBusy: recorder.state == .preparing || recorder.isRecording || recorder.state == .stopping,
            screenBusy: ScreenRecorderCenter.isBusy) {
        case .now:
            return .terminateNow
        case .waitForAudio:
            recorder.finishBeforeTermination { sender.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        case .waitForScreen:
            Task { @MainActor in
                await ScreenRecorderCenter.settleBeforeFinalizingAudio()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    /// Install a minimal main menu. An LSUIElement app has none by default, so the
    /// standard text-editing key equivalents (⌘X/⌘C/⌘V/⌘A, undo/redo) never reach
    /// text fields. The menu isn't shown for an accessory app, but NSApplication
    /// still uses it to route key equivalents to the focused field.
    @MainActor
    private func installMainMenu() {
        NSApp.mainMenu = Self.makeMainMenu(target: self, isRecording: RecordingService.shared.isRecording)
    }

    /// How the File menu's record item is found again without rebuilding the
    /// menu around it.
    static let recordingMenuItemTag = 7_011

    static func recordingItem(in menu: NSMenu?) -> NSMenuItem? {
        menu?.items.lazy.compactMap { $0.submenu?.item(withTag: recordingMenuItemTag) }.first
    }

    /// The one item that follows the recorder: its title and its selector.
    /// ⇧⌘R is one keystroke for both halves, so only these two move.
    static func applyRecordingState(to item: NSMenuItem?, isRecording: Bool, target: AnyObject?) {
        guard let item else { return }
        item.title = isRecording ? MainMenuCopy.stopRecording : MainMenuCopy.startRecording
        item.action = isRecording ? #selector(stopRecordingFromMenu(_:)) : #selector(startRecordingFromMenu(_:))
        item.target = target
    }

    /// Builds the main menu from the current language. `target` is nil only in
    /// tests, which assert the titles without an NSApplication.
    static func makeMainMenu(target: AnyObject?, isRecording: Bool = false) -> NSMenu {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: MainMenuCopy.quit, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // Not drawn while Imba-Context runs as an accessory app; it still routes ⇧⌘I.
        // The workspace toolbar and the status menu are the visible entries.
        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: MainMenuCopy.file)
        // Recording is what the app is for and it had no key equivalent at all
        // — no global hotkey, no menu item. The title follows the state, so the
        // menu is rebuilt when a recording starts or stops, the same way it is
        // rebuilt when the language changes.
        let recordItem = fileMenu.addItem(withTitle: "", action: nil, keyEquivalent: "r")
        recordItem.keyEquivalentModifierMask = [.command, .shift]
        recordItem.tag = Self.recordingMenuItemTag
        applyRecordingState(to: recordItem, isRecording: isRecording, target: target)
        let importItem = fileMenu.addItem(withTitle: MainMenuCopy.importAudioFiles,
                                          action: #selector(importAudioFiles(_:)), keyEquivalent: "i")
        importItem.keyEquivalentModifierMask = [.command, .shift]
        importItem.target = target
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: MainMenuCopy.edit)
        editMenu.addItem(withTitle: MainMenuCopy.undo, action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: MainMenuCopy.redo, action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: MainMenuCopy.cut, action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: MainMenuCopy.copy, action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: MainMenuCopy.paste, action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: MainMenuCopy.selectAll, action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        // ⌘F for the workspace search field. A key equivalent on the menu
        // reaches the app whatever SwiftUI does with focus inside a toolbar,
        // which a shortcut attached to a toolbar button does not guarantee.
        editMenu.addItem(.separator())
        let find = editMenu.addItem(withTitle: MainMenuCopy.find,
                                    action: #selector(findInWorkspace(_:)), keyEquivalent: "f")
        find.target = target
        editItem.submenu = editMenu

        return mainMenu
    }

    @MainActor @objc private func startRecordingFromMenu(_ sender: Any?) {
        WorkspaceNavigation.startRecording()
    }

    @MainActor @objc private func stopRecordingFromMenu(_ sender: Any?) {
        // Through the centre: a running screen clip is finalized first, or the
        // pipeline's copy of the session loses it (ADR 0011 D3).
        ScreenRecordingCenter.stopMeetingRecording()
    }

    @MainActor @objc private func importAudioFiles(_ sender: Any?) {
        guard DebugFixtures.bypassSignIn || AccountAgendaModel.shared.partition != nil else { WorkspaceWindowController.shared.show(); return }
        AudioImportCenter.shared.chooseFiles()
    }

    @MainActor @objc private func findInWorkspace(_ sender: Any?) {
        WorkspaceWindowController.shared.focusSearch()
    }

    /// Re-opening the app (Finder/Spotlight/`open`) shows the workspace — a reliable
    /// way in even when the menu-bar icon is hidden behind the notch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if OnboardingWindowController.shared.window?.isVisible == true {
            OnboardingWindowController.shared.show()
        } else {
            WorkspaceWindowController.shared.show()
        }
        return true
    }
}
