import SwiftUI
import AppKit

/// When an agenda row offers playback and transcript controls for a recording.
enum MeetingArtifactAvailability {
    /// A finished capture is reachable immediately. Gating on the meeting's
    /// scheduled end hid recordings stopped early — the row looked exactly as
    /// it did before recording, which reads as the recording having been
    /// deleted. The event-end fallback keeps sessions that never stamped
    /// `endedAt` (a crash mid-recording, or a pre-`endedAt` build) reachable.
    static func showsArtifacts(session: RecordingSession, eventEnd: Date, now: Date) -> Bool {
        session.isFinished || eventEnd <= now
    }
}

/// What an agenda row says about itself, kept out of the view so the wording
/// is tested: the meta line under the title and the VoiceOver label.
enum EventRowText {
    /// Plain words joined by " · " — the project by *name*, then the reply when
    /// it is not a plain yes. These used to be coloured pills, three to a row.
    static func metaParts(projectName: String?, response: String?) -> [String] {
        var parts: [String] = []
        if let projectName, !projectName.isEmpty { parts.append(projectName) }
        if response == "tentative" { parts.append(CalendarCopy.tentative) }
        if response == "declined" { parts.append(CalendarCopy.declined) }
        return parts
    }

    static func transcriptState(_ status: TranscriptStatus) -> String {
        switch status {
        case .completed: PublicUICopy.text("Transcript ready", "Transcripción lista")
        case .failed: PublicUICopy.text("Transcription failed", "La transcripción falló")
        case .inProgress: PublicUICopy.text("Transcribing…", "Transcribiendo…")
        case .pending: PublicUICopy.text("Transcript pending", "Transcripción en espera")
        }
    }

    /// Everything the row draws, in words: the label replaces the button's
    /// content for VoiceOver, so what is not said here is not said at all.
    /// "Now" when it is running, the title, when, "Cancelled", the meta line
    /// (project, Tentative / Declined), the place, and — only when there is a
    /// recording — that it was recorded and where its transcript stands.
    static func accessibilityLabel(title: String, isAllDay: Bool, start: Date, end: Date,
                                   isRunning: Bool = false, isCancelled: Bool = false,
                                   meta: [String] = [], location: String? = nil,
                                   transcript: TranscriptStatus?, locale: Locale) -> String {
        var parts = isRunning ? [PopoverQuickActionCopy.now, title] : [title]
        parts.append(isAllDay ? L10n.text("agenda.allDay")
                              : CalendarFormat.timeRange(start, end, locale: locale))
        if isCancelled { parts.append(CalendarCopy.cancelled) }
        parts += meta
        if let location, !location.isEmpty { parts.append(location) }
        if let transcript {
            parts.append(CalendarCopy.recorded)
            parts.append(transcriptState(transcript))
        }
        return parts.joined(separator: ", ")
    }
}

struct EventRowView: View {
    let event: UnifiedEvent
    var emphasizesActions = false
    /// The popover's focus block already carries this meeting's Join and
    /// Record/Stop: the row then draws neither the inline buttons nor the
    /// trailing Join icon, so the same meeting is not offered twice.
    var suppressesActions = false
    /// The meeting open in the Workspace's detail column.
    var isSelected = false
    /// Whether the row is dimmed as "already over". The day lists say so
    /// (`AgendaDayList.past`), because only today's list has a past; `nil`
    /// (a row outside a day list) falls back to "ended earlier today".
    var isPast: Bool? = nil
    var onSelect: ((UnifiedEvent) -> Void)?
    @State private var hovering = false
    @State private var appState = AppState.shared
    @State private var playback = RecordingPlaybackService.shared
    @State private var artifactMode: MeetingArtifactMode?
    @State private var showRetranscriptionConfirmation = false
    @State private var retranscriptionSessionID: UUID?
    @State private var showProjectChooser = false
    @State private var clock = SharedClock.shared
    /// Read so the "…" menu's Start recording item can be disabled while
    /// another recording runs, exactly like the inline Record button.
    @State private var recorder = RecordingService.shared

    private static let timeColumnWidth: CGFloat = 68
    private static let columnSpacing: CGFloat = 10

    var body: some View {
        row(now: clock.now).readsSharedClock(clock)
    }

    private func row(now: Date) -> some View {
        let active = event.startTs <= now && now < event.endTs && !event.isAllDay
        let soon = event.startTs > now && event.startTs.timeIntervalSince(now) < 30 * 60
        // Dimmed, never hidden: what already happened today is still the day.
        let past = isPast ?? (!event.isAllDay && event.endTs <= now
                              && Calendar.current.isDate(event.endTs, inSameDayAs: now))
        let inline = !suppressesActions && (emphasizesActions || active || soon)
        let session = appState.recordingsByEvent[event.dedupKey]
        let locale = AppLanguageStore.shared.locale
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                // The open target is a real button — keyboard and VoiceOver can
                // reach it — and the actions are its siblings, never inside it.
                Button { onSelect?(event) } label: {
                    HStack(alignment: .top, spacing: Self.columnSpacing) {
                        timeColumn(past: past)
                        VStack(alignment: .leading, spacing: 2) {
                            titleRow(active: active, past: past)
                            metaRow
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(EventRowText.accessibilityLabel(
                    title: event.title, isAllDay: event.isAllDay, start: event.startTs, end: event.endTs,
                    isRunning: active, isCancelled: event.status == "cancelled",
                    meta: metaParts, location: shownLocation,
                    transcript: session?.transcriptStatus, locale: locale))
                trailingActions(now: now, session: session, showJoin: !suppressesActions && !inline)
            }
            if inline {
                MeetingActionButtons(event: event, compact: true)
                    .padding(.leading, Self.timeColumnWidth + Self.columnSpacing)
            }
            if let session, artifactMode != nil {
                MeetingArtifactPanel(session: session, mode: $artifactMode)
                    .padding(.leading, 58)
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 10)
        .background(background(active: active))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            if active { RoundedRectangle(cornerRadius: 2).fill(Grafito.accent).frame(width: 3).padding(.vertical, 4) }
        }
        .onHover { hovering = $0 }
        .confirmationDialog(PublicUICopy.text("Re-transcribe this recording?", "¿Volver a transcribir esta grabación?"),
                            isPresented: $showRetranscriptionConfirmation, titleVisibility: .visible) {
            Button(PublicUICopy.text("Re-transcribe", "Volver a transcribir"), role: .destructive) {
                if let id = retranscriptionSessionID {
                    RecordingCoordinator.requestTranscription(sessionID: id, confirmedRetranscription: true)
                }
            }
            Button(L10n.text("common.cancel"), role: .cancel) {}
        } message: {
            Text(PublicUICopy.text("The existing transcript will be replaced using the current engine and language settings.",
                                   "La transcripción existente se reemplazará usando el motor y el idioma actuales."))
        }
        .sheet(isPresented: $showProjectChooser) {
            MeetingProjectChooser(event: event) {}
        }
    }

    private func background(active: Bool) -> Color {
        if isSelected { return Grafito.selectedFill }
        if active { return Grafito.accent.opacity(0.14) }
        return hovering ? Grafito.hoverFill : .clear
    }

    private func timeColumn(past: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            if event.isAllDay {
                Text(L10n.text("agenda.allDay")).font(.caption).foregroundStyle(Grafito.muted)
            } else {
                Text(event.startTs, format: .dateTime.hour().minute()).font(.callout.monospacedDigit())
                    .foregroundStyle(past ? Grafito.muted : Grafito.text)
                Text(event.endTs, format: .dateTime.hour().minute()).font(.caption.monospacedDigit())
                    .foregroundStyle(Grafito.muted)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.85)
        .frame(width: Self.timeColumnWidth, alignment: .trailing)
    }

    /// One dot, in the calendar's colour: the event's own source first, then
    /// the calendar it came from, then neutral.
    private var dotColor: Color {
        let source = event.sources.first
        if let hex = source?.colorHex, let color = Color(hex: hex) { return color }
        if let source,
           let calendar = appState.calendarSources.first(where: {
               $0.accountEmail == source.accountEmail && $0.calendarId == source.calendarId
           }),
           let hex = calendar.colorHex, let color = Color(hex: hex) { return color }
        return Grafito.muted
    }

    private func titleRow(active: Bool, past: Bool) -> some View {
        let muted = past || event.status == "cancelled" || event.effectiveResponse == "declined"
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(dotColor).frame(width: 8, height: 8)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                .accessibilityHidden(true)
            Text(event.title)
                .font(.body).fontWeight(active ? .semibold : .regular)
                .strikethrough(event.status == "cancelled")
                .foregroundStyle(muted ? Grafito.muted : Grafito.text)
                .lineLimit(2).multilineTextAlignment(.leading)
        }
    }

    private var metaParts: [String] {
        EventRowText.metaParts(
            projectName: event.projectId.map { AliasStore.shared.projectName(for: $0) ?? $0 },
            response: event.effectiveResponse)
    }

    /// The place is only printed when there is no call link to join instead.
    private var shownLocation: String { event.meetingURL == nil ? (event.location ?? "") : "" }

    @ViewBuilder private var metaRow: some View {
        let parts = metaParts
        let location = shownLocation
        if !parts.isEmpty || !location.isEmpty {
            HStack(spacing: 4) {
                if !parts.isEmpty { Text(parts.joined(separator: " · ")) }
                if !location.isEmpty {
                    if !parts.isEmpty { Text("·") }
                    Image(systemName: "mappin.and.ellipse").imageScale(.small).accessibilityHidden(true)
                    Text(location)
                }
            }
            .font(.caption).foregroundStyle(Grafito.muted).lineLimit(1)
            // Level with the title, past the dot.
            .padding(.leading, 14)
        }
    }

    /// At most three controls: the transcript, Join, and the "…" menu. Play
    /// and "open the transcript file" used to be two more icons here; both are
    /// in the menu and in the panel the transcript button opens.
    private func trailingActions(now: Date, session: RecordingSession?, showJoin: Bool) -> some View {
        HStack(spacing: 6) {
            if let session, MeetingArtifactAvailability.showsArtifacts(
                session: session, eventEnd: event.endTs, now: now) {
                // Always tappable: an unfinished transcript still has to open the
                // panel, which reports progress and offers playback. A disabled
                // button here is indistinguishable from "there is no recording".
                Button { artifactMode = artifactMode == .transcript ? nil : .transcript } label: {
                    Image(systemName: session.transcriptStatus == .failed
                          ? "exclamationmark.bubble" : "text.quote")
                }
                .buttonStyle(.borderless)
                // The state is in the label and the symbol; red only marks the
                // one state that needs something done.
                .foregroundStyle(session.transcriptStatus == .failed ? Grafito.error : Grafito.muted)
                .help(EventRowText.transcriptState(session.transcriptStatus))
                .accessibilityLabel(PublicUICopy.text("Transcript", "Transcripción")
                                    + ", " + EventRowText.transcriptState(session.transcriptStatus))
            }
            if showJoin, let link = event.meetingURL, URL(string: link) != nil {
                Button { MeetingLauncher.join(event) } label: { Image(systemName: "video.fill") }
                    .buttonStyle(.borderless).foregroundStyle(Grafito.muted).help(L10n.text("meeting.join"))
                    .accessibilityLabel(L10n.text("meeting.join"))
            }
            Menu {
                if let session, session.hasPlayableAudio {
                    Button {
                        artifactMode = .recording
                        playback.toggle(session)
                    } label: {
                        Label(playback.activeSessionID == session.id && playback.isPlaying
                              ? PublicUICopy.text("Pause recording", "Pausar grabación")
                              : PublicUICopy.text("Play recording", "Reproducir grabación"),
                              systemImage: "play.circle")
                    }
                }
                Button {
                    artifactMode = artifactMode == .transcript ? nil : .transcript
                } label: {
                    Label(PublicUICopy.text("Transcript", "Transcripción"), systemImage: "text.quote")
                }.disabled(session == nil)
                if let session, session.transcriptStatus == .completed {
                    Button {
                        if let url = TranscriptMarkdownMaterializer.ensureMaterialized(for: session) {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Label(PublicUICopy.text("Open transcript file", "Abrir el archivo de la transcripción"), systemImage: "doc.text")
                    }
                    Button {
                        if let url = TranscriptMarkdownMaterializer.ensureMaterialized(for: session) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    } label: {
                        Label(PublicUICopy.text("Show transcript in Finder", "Mostrar transcripción en Finder"), systemImage: "folder")
                    }
                }
                transcriptionButton(session: session)
                Divider()
                if let link = event.htmlLink, let url = URL(string: link) {
                    Button(L10n.text("meeting.openCalendar")) { NSWorkspace.shared.open(url) }
                }
                let availability = MeetingActionAvailability()
                if availability.canPrepareNote {
                    Button(L10n.text("meeting.prepareNote")) { Features.current.prepareNote(for: event) }
                }
                Button(PublicUICopy.text("Assign project…", "Asignar proyecto…")) { showProjectChooser = true }
                if availability.canOpenProjectNote {
                    Button(L10n.text("meeting.openProjectNote")) { Features.current.openInObsidian(event) }
                }
                // Disabled while another recording runs, like the inline button
                // at the bottom of this row: `RecordingCoordinator.startRecording`
                // returns silently in that case, so the item used to be a click
                // that did nothing at all.
                Button(L10n.text("meeting.startRecording")) { Features.current.startRecording(for: event) }
                    .disabled(recorder.isRecording)
                if MeetingAudioPresentation.offersMacAudio {
                    // The choice the removed alert used to ask every time,
                    // kept as one explicit item for in-person meetings.
                    Button(MeetingAudioPresentation.recordMicrophoneOnly) {
                        guard !DebugFixtures.isActive else { return }
                        RecordingCoordinator.startRecording(for: event, microphoneOnly: true)
                    }
                    .disabled(recorder.isRecording)
                }
            } label: { Image(systemName: "ellipsis.circle").foregroundStyle(Grafito.muted) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(PublicUICopy.text("Meeting actions", "Acciones de la reunión"))
        }
    }

    private func transcriptionButton(session: RecordingSession?) -> some View {
        let action = MeetingTranscriptionAction.forSession(session,
            isProcessing: session.map { RecordingCoordinator.isProcessing(sessionID: $0.id) } ?? false)
        return Button {
            guard let session else { return }
            artifactMode = .transcript
            if action == .retranscribe {
                retranscriptionSessionID = session.id
                showRetranscriptionConfirmation = true
            } else {
                RecordingCoordinator.requestTranscription(sessionID: session.id)
            }
        } label: {
            Label(action.title, systemImage: "waveform")
        }
        .buttonStyle(.borderless)
        .disabled(!action.isEnabled)
        .help(action.help)
        .accessibilityLabel(action.title)
        .accessibilityHint(action.help)
    }
}

struct MeetingActionButtons: View {
    let event: UnifiedEvent
    /// The small icon pair under a row. Never prominent: a surface has one
    /// prominent control, and a row is never where it lives — the popover's is
    /// in the focus block, and a second near meeting used to add a prominent
    /// Join with the opposite meaning right under it.
    var compact = false
    @State private var recorder = RecordingService.shared

    var body: some View {
        HStack(spacing: 7) {
            if let link = event.meetingURL, URL(string: link) != nil {
                action(L10n.text("meeting.join"), "video.fill", prominent: !compact) { MeetingLauncher.join(event) }
            }
            if MeetingActionAvailability().canPrepareNote {
                action(L10n.text("meeting.note"), "note.text") { Features.current.prepareNote(for: event) }
            }
            if recorder.isRecording, recorder.currentSession?.eventDedupKey == event.dedupKey {
                // Through the center, never straight to the service: a running
                // screen clip has to be finalized first (ADR 0011 D3), and this
                // was the one manual Stop that skipped it.
                action(PublicUICopy.text("Stop", "Detener"), "stop.fill", tone: .red) {
                    ScreenRecordingCenter.stopMeetingRecording()
                }
            } else {
                action(L10n.text("meeting.record"), "record.circle", tone: .red) { Features.current.startRecording(for: event) }
                    .disabled(recorder.isRecording)
            }
        }
    }

    @ViewBuilder private func action(_ title: String, _ symbol: String, prominent: Bool = false,
                                     tone: Color? = nil, perform: @escaping () -> Void) -> some View {
        if prominent {
            actionButton(title, symbol, tone: tone, perform: perform).buttonStyle(.borderedProminent)
        } else {
            actionButton(title, symbol, tone: tone, perform: perform).buttonStyle(.bordered)
        }
    }

    private func actionButton(_ title: String, _ symbol: String, tone: Color?,
                              perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            if compact { Image(systemName: symbol) } else { Label(title, systemImage: symbol) }
        }
        .controlSize(compact ? .small : .regular).tint(tone).help(title).accessibilityLabel(title)
    }
}
