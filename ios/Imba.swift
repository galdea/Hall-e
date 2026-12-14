import SwiftUI
import Combine

extension Color {
    init(rgb value: Int) {
        self.init(red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
    static let graphite = Color(rgb: 0x33353a)
    static let panel = Color(rgb: 0x43464d)
    static let paper = Color(rgb: 0xf6f4f0)
}

#if os(iOS)
@main struct Imba: App {
    var body: some Scene {
        WindowGroup { Home().environment(\.locale, Locale(identifier: "es_CL")) }
    }
}
#endif

struct Home: View {
    @StateObject private var audio = Recorder()
    @StateObject private var account = PhoneAccount()
    @StateObject private var localProtection = LocalCalendarProtection()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingAccount = false
    @State private var project = ""
    @State private var editing = false
    @State private var selected: Meeting?
    @State private var draft = ""

    private var homeContent: some View {
        ScrollView {
            VStack(spacing: 22) {
                Text(Date.now, format: .dateTime.weekday(.wide).day().month(.wide))
                    .foregroundStyle(Color(rgb: 0xc3c7ce))
                Mark(recording: audio.started != nil).frame(maxWidth: 210).padding(.vertical, 22)
                if let date = audio.started {
                    Text(date, style: .timer).font(.largeTitle.monospacedDigit())
                        .accessibilityLabel("Tiempo de grabación")
                } else {
                    Text("¿Nos reunimos?").font(.title2.bold())
                }
                if audio.pausedByInterruption {
                    HStack(spacing: 12) {
                        Text("Grabación en pausa por interrupción")
                            .font(.subheadline.bold())
                        Spacer()
                        Button("Reanudar") {
                            Task { await audio.resumeAfterInterruption() }
                        }.buttonStyle(.borderedProminent)
                    }
                    .padding(12)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                }
                Button {
                    if audio.started != nil { audio.finish() }
                    else { Task { await audio.start(project.isEmpty ? "Mis reuniones" : project) } }
                } label: {
                    HStack {
                        Image(systemName: audio.started == nil ? "circle.fill" : "stop.fill")
                            .foregroundStyle(Color(rgb: 0xe53935))
                        Text(audio.started == nil ? "Grabar reunión" : "Detener y guardar").bold()
                    }.foregroundStyle(Color(rgb: 0x1d1a17)).padding(.vertical, 18)
                        .frame(maxWidth: .infinity).background(Color.paper, in: Capsule())
                }.disabled(audio.requesting)
                    .accessibilityLabel(audio.started == nil ? "Grabar reunión" : "Detener y guardar grabación")
                Button {
                    draft = project
                    editing = true
                } label: {
                    Label(project.isEmpty ? "Mis reuniones" : project, systemImage: "folder")
                        .padding(.horizontal, 18).padding(.vertical, 12).background(Color.panel, in: Capsule())
                }.disabled(audio.started != nil || audio.requesting)
                Text(audio.started == nil ? "El audio queda en este iPhone. Avisa a los demás antes de grabar." : "Grabando en este iPhone")
                    .foregroundStyle(Color(rgb: 0xc3c7ce)).font(.subheadline).multilineTextAlignment(.center)
                Button("Cuenta Imba") { showingAccount = true }.buttonStyle(.bordered)
                if !audio.records.isEmpty {
                    Text("Reuniones recientes").font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(audio.records) { meeting in
                        Button { selected = meeting } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(meeting.project).bold()
                                    Text(meeting.date.formatted(date: .abbreviated, time: .shortened)).font(.subheadline)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                            }.padding().background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                        }.disabled(audio.started != nil || audio.requesting)
                    }
                }
            }.padding(24).padding(.top, 18)
        }
        .background(LinearGradient(colors: [Color(rgb: 0x3b3e44), .graphite], startPoint: .top, endPoint: .center).ignoresSafeArea())
        .foregroundStyle(Color(rgb: 0xeef0f3)).buttonStyle(.plain)
        .font(.custom("ImbaContextSans-Regular", size: 18, relativeTo: .body))
        .preferredColorScheme(.dark)
    }

    private struct CalendarState: Equatable {
        let owner: String?
        let active: Bool
        let mode: String?
    }

    private var calendarState: CalendarState {
        CalendarState(owner: account.credentials?.userId, active: scenePhase == .active,
                      mode: account.calendarSyncStatus?.mode)
    }

    private func updateCalendars() async {
        let state = calendarState
        if state.active, state.owner != nil {
            do { try await account.refreshCalendarSync() }
            catch { return }
        }
        guard !Task.isCancelled, state.owner == account.credentials?.userId else { return }
        let mode = account.calendarSyncStatus?.mode ?? "off"
        await localProtection.configure(ownerID: state.owner, isActive: state.active,
                                        cloudProtectionActive: mode != "off")
    }

    private var calendarContent: some View {
        homeContent
        .onAppear { audio.refresh(); account.expireIfNeeded() }
        .task(id: calendarState) { await updateCalendars() }
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { _ in account.expireIfNeeded() }
    }

    var body: some View {
        calendarContent
        .sheet(isPresented: $showingAccount) { AccountView(audio: audio, account: account, localProtection: localProtection) }
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("¿Dónde guardamos el audio?").font(.title2.bold())
                    Spacer()
                    Button("Cancelar") { editing = false }
                }
                TextField("Nombre del proyecto, por ejemplo, Riela", text: $draft)
                    .textFieldStyle(.plain).padding().background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                Button("Usar este proyecto") {
                    project = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    editing = false
                }.buttonStyle(.borderedProminent).disabled(draft.contains("/") || draft.trimmingCharacters(in: .whitespaces).hasPrefix("."))
                ScrollView {
                    ForEach(Set(audio.records.map(\.project)).union(["Mis reuniones"]).sorted(), id: \.self) { name in
                        Button {
                            project = name
                            editing = false
                        } label: {
                            Text(name)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                    }
                }
            }.padding(24).background(Color.graphite).presentationDetents([.medium, .large])
        }
        .sheet(item: $selected, onDismiss: { audio.listen(nil) }) { meeting in
            Review(meeting: meeting, audio: audio, account: account)
        }
        .alert("¿Sigues en la reunión?", isPresented: $audio.silencePrompt) {
            Button("Seguir grabando") { audio.keepRecordingAfterSilence() }
            Button("Detener y guardar") { audio.finish() }
        } message: { Text("No detectamos sonido en el micrófono durante 20 segundos.") }
        .alert("Revisa la grabación", isPresented: Binding(get: { audio.error != nil && selected == nil && !showingAccount }, set: { if !$0 { audio.error = nil; audio.permissionDenied = false } })) {
            if audio.permissionDenied {
                Button("Abrir Ajustes") {
                    #if os(iOS)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                    #endif
                    audio.error = nil
                    audio.permissionDenied = false
                }
            }
            Button("Entendido", role: .cancel) {
                audio.error = nil
                audio.permissionDenied = false
            }
        } message: { Text(audio.error ?? "") }
    }
}

struct Review: View {
    let meeting: Meeting
    @ObservedObject var audio: Recorder
    @ObservedObject var account: PhoneAccount
    @State private var publishProject = ""
    @State private var confirmPublish = false
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var text = ""
    @State private var sending = false
    @State private var message = ""
    @State private var configuring = false
    @State private var region: Transcription.Region?
    @State private var trainingDisabled = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text(meeting.project).font(.title.bold())
                    Spacer()
                    Button("Listo") { dismiss() }.disabled(sending)
                }
                Text(meeting.date.formatted())
                HStack {
                    Button("Escuchar") { audio.listen(meeting.id) }
                    Button("Detener") { audio.listen(nil) }
                }.buttonStyle(.bordered)
                if let error = audio.error { Text(error) }
                ShareLink(item: meeting.id) { Label("Compartir audio", systemImage: "square.and.arrow.up") }
                if text.isEmpty {
                    Text("Transcribir la reunión").font(.title2.bold())
                    Text("Speechmatics reconoce español e inglés. Puede conservar el audio hasta siete días y cobrar por la transcripción.")
                    DisclosureGroup("Cuenta de Speechmatics", isExpanded: $configuring) {
                        SecureField("Clave de Speechmatics", text: $key).textContentType(.password).padding(.vertical)
                        Button("Olvidar clave") {
                            do { try Transcription.saveKey(""); key = "" }
                            catch { message = "No pudimos borrar la clave del llavero." }
                        }
                    }.disabled(sending)
                    Picker("Procesar el audio en", selection: $region) {
                        Text("Elegir región").tag(nil as Transcription.Region?)
                        Text("Estados Unidos").tag(Transcription.Region.us1 as Transcription.Region?)
                        Text("Europa").tag(Transcription.Region.eu1 as Transcription.Region?)
                    }.disabled(sending)
                    Toggle("Confirmo que desactivé el entrenamiento con mis audios en Speechmatics", isOn: $trainingDisabled)
                        .disabled(sending)
                    if sending { ProgressView("Transcribiendo…") }
                    else {
                        Button("Enviar audio y transcribir") {
                            guard let region, trainingDisabled else { return }
                            sending = true
                            message = ""
                            Task {
                                defer { sending = false }
                                do {
                                    try Transcription.saveKey(key)
                                    let result = try await Transcription.run(file: meeting.id, key: key, region: region, trainingDisabled: trainingDisabled)
                                    guard !result.isEmpty else { message = "No se detectó voz."; return }
                                    text = result
                                    try result.write(to: meeting.notes, atomically: true, encoding: .utf8)
                                } catch {
                                    message = text.isEmpty ? "\(error.localizedDescription) Tu audio sigue aquí." : "No se pudo guardar. Copia el texto antes de salir."
                                }
                            }
                        }.buttonStyle(.borderedProminent).disabled(region == nil || !trainingDisabled || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } else {
                    if account.credentials != nil {
                        Picker("Proyecto en tu cuenta", selection: $publishProject) {
                            Text("Sin proyecto").tag("")
                            ForEach(account.projects) { Text($0.name ?? "").tag($0.id) }
                        }
                        Button("Guardar transcripción en mi cuenta") { confirmPublish = true }
                            .confirmationDialog("La transcripción se guardará en tu cuenta Imba y estará disponible en tus dispositivos. El audio permanecerá en este iPhone.", isPresented: $confirmPublish) {
                                Button("Confirmar y guardar") { Task { await account.perform { try await account.publish(meeting, text: text, project: account.projects.first { $0.id == publishProject }) } } }
                            }
                        if !account.message.isEmpty { Text(account.message) }
                    }
                    ShareLink(item: text) { Label("Compartir texto", systemImage: "square.and.arrow.up") }
                    Text(text).textSelection(.enabled)
                }
                if !message.isEmpty { Text(message) }
                Divider()
                Participants(meeting: meeting)
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Color.graphite).interactiveDismissDisabled(sending)
        .onAppear {
            text = (try? String(contentsOf: meeting.notes, encoding: .utf8)) ?? ""
            key = Transcription.loadKey()
            configuring = key.isEmpty
        }
    }
}
