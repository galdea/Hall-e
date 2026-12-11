import SwiftUI

/// Read the active owner's account history without making another recording in the local library.
struct AccountTranscriptsView: View {
    let model: AccountAgendaModel
    let expected: AccountConnection
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var detailedRecording: TranscriptDeliveryKey?

    private func text(_ english: String, _ spanish: String) -> String { PublicUICopy.text(english, spanish) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(text("Account transcripts", "Transcripciones de mi cuenta")).font(.title2.bold())
                Spacer()
                Button(text("Done", "Listo")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if model.account == expected, !expected.expired {
                if let email = expected.credentials.email ?? model.cache.ownerEmail {
                    Text(email).foregroundStyle(.secondary)
                }
                HStack {
                    TextField(text("Find a meeting or project", "Buscar reunión o proyecto"), text: $query)
                        .accessibilityIdentifier("accountTranscriptSearch")
                    Button(text("Refresh", "Actualizar")) { Task { await refresh() } }.disabled(model.busy)
                }
                if !model.message.isEmpty { Text(model.message).font(.callout).foregroundStyle(.secondary) }
                if model.cacheReady {
                    let meetings = model.cache.visible.reversed().filter {
                        $0.recordings.contains(where: \.hasTranscript) &&
                        (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) ||
                            $0.project?.name.localizedCaseInsensitiveContains(query) == true)
                    }
                    if meetings.isEmpty {
                        Text(query.isEmpty ? text("No transcripts have synced to this account yet.", "Todavía no hay transcripciones sincronizadas en esta cuenta.") :
                                text("No matching transcripts.", "Ninguna transcripción coincide con la búsqueda."))
                            .foregroundStyle(.secondary)
                    } else {
                        List(meetings) { meeting in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(meeting.title).font(.headline)
                                HStack {
                                    if let date = AccountMeeting.date(meeting.startAt) {
                                        Text(CalendarFormat.dateTime(date, locale: AppLanguageStore.shared.locale))
                                    }
                                    if let project = meeting.project { Label(project.name, systemImage: "folder") }
                                }.font(.caption).foregroundStyle(.secondary)
                                let recordings = meeting.recordings.filter(\.hasTranscript)
                                ForEach(Array(recordings.enumerated()), id: \.element.id) { index, recording in
                                    let label = text("Transcript", "Transcripción")
                                    AccountTranscriptDisclosure(title: recordings.count == 1 ? label : "\(label) \(index + 1)",
                                                                meetingId: meeting.id, recording: recording, model: model)
                                    if recording.source == "mac-archive", recording.structuredSHA256 != nil {
                                        Button(text("Speakers and timing…", "Voces y tiempos…")) {
                                            detailedRecording = TranscriptDeliveryKey(meetingId: meeting.id, recordingId: recording.id)
                                        }.buttonStyle(.borderless)
                                    }
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                } else if model.busy {
                    ProgressView(text("Loading transcripts…", "Cargando transcripciones…"))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20).frame(minWidth: 480, minHeight: 400)
        .task { await refresh() }
        .sheet(isPresented: Binding(get: { detailedRecording != nil }, set: { if !$0 { detailedRecording = nil } })) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(text("Speakers and timing", "Voces y tiempos")).font(.title2.bold())
                    Spacer()
                    Button(text("Done", "Listo")) { detailedRecording = nil }.keyboardShortcut(.cancelAction)
                }
                if model.account == expected, !expected.expired, let key = detailedRecording,
                   let meeting = model.cache.visible.first(where: { $0.id == key.meetingId }),
                   let recording = meeting.recordings.first(where: { $0.id == key.recordingId }),
                   let digest = recording.structuredSHA256 {
                    Text(meeting.title).font(.headline)
                    Group {
                        switch model.transcriptState(meetingId: meeting.id, recording: recording, structured: true) {
                        case .loaded(let json):
                            ArchiveTimingView(json: json).id(digest)
                        case .loading, .idle:
                            ProgressView()
                        case .failed(let reason):
                            Text(reason)
                            Button(text("Try again", "Reintentar")) {
                                Task { await model.loadTranscript(meetingId: meeting.id, recording: recording, force: true, structured: true) }
                            }
                        }
                    }.task(id: digest) { await model.loadTranscript(meetingId: meeting.id, recording: recording, structured: true) }
                } else {
                    Text(text("This account copy is unavailable.", "Esta copia de la cuenta no está disponible."))
                }
                Spacer(minLength: 0)
            }.padding(20).frame(minWidth: 480, minHeight: 380)
        }
    }

    private func refresh() async {
        await model.run {
            guard model.account == expected, !expected.expired else { return }
            try await model.synchronize()
        }
    }
}

private struct ArchiveTimingView: View {
    let json: String
    @State private var structure: MacArchiveStructure?
    @State private var invalid = false
    @State private var showingWords = false

    var body: some View {
        Group {
            if let structure {
                if let words = structure.words, !words.isEmpty {
                    Picker(PublicUICopy.text("Timing", "Tiempos"), selection: $showingWords) {
                        Text(PublicUICopy.text("Segments", "Segmentos")).tag(false)
                        Text(PublicUICopy.text("Words", "Palabras")).tag(true)
                    }.pickerStyle(.segmented)
                }
                if showingWords, let words = structure.words {
                    List(words.indices, id: \.self) { index in
                        let word = words[index]
                        row(word.punctuatedWord ?? word.word, start: word.start, end: word.end, speaker: word.speaker)
                    }
                } else {
                    List(structure.segments.indices, id: \.self) { index in
                        let part = structure.segments[index]
                        row(part.text, start: part.start, end: part.start + part.duration, speaker: part.speaker)
                    }
                }
            } else if invalid {
                Text(PublicUICopy.text("This timing format could not be read. The transcript is available in the account list.",
                                       "No se pudo leer el formato de los tiempos. La transcripción está en la lista de la cuenta."))
            } else { ProgressView() }
        }
        .task {
            let data = await Task.detached { try? JSONDecoder().decode(MacArchiveStructure.self, from: Data(json.utf8)) }.value
            guard !Task.isCancelled else { return }
            if let data, data.version == 1 { structure = data } else { invalid = true }
        }
    }

    private func row(_ text: String, start: Double, end: Double, speaker: Int?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(String(format: "%.2f–%.2f s", start, end)).monospacedDigit()
                if let speaker, speaker >= 0, speaker < Int.max {
                    Text(PublicUICopy.text("Speaker \(speaker + 1)", "Voz \(speaker + 1)"))
                }
            }.font(.caption).foregroundStyle(.secondary)
            Text(text).textSelection(.enabled)
        }.padding(.vertical, 3)
    }
}
