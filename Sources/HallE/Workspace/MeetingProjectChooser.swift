import SwiftUI

struct MeetingProjectChooser: View {
    let event: UnifiedEvent
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedID: String?
    @State private var createNew = false
    @State private var rememberFuture = false
    @State private var recurring = false
    @State private var saving = false
    @State private var error: String?

    init(event: UnifiedEvent, onSave: @escaping () -> Void) {
        self.event = event
        self.onSave = onSave
        _selectedID = State(initialValue: AliasStore.shared.projectID(for: event.projectId) ?? "")
    }

    private var matches: [Project] {
        AliasStore.shared.projects.filter {
            !$0.isArchived && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(PublicUICopy.text("Assign project", "Asignar proyecto")).font(.title2.bold())
            Text(event.title).foregroundStyle(.secondary)
            TextField(createNew ? PublicUICopy.text("New project name", "Nombre del nuevo proyecto")
                                : PublicUICopy.text("Search projects", "Buscar proyectos"), text: $query)
            Toggle(PublicUICopy.text("New project", "Nuevo proyecto"), isOn: $createNew)
            if !createNew {
                List(selection: $selectedID) {
                    Text(PublicUICopy.text("Unclassified", "Sin clasificar")).tag("")
                    ForEach(matches) { Text($0.name).tag($0.id) }
                }.frame(height: 200)
            }
            if recurring {
                Toggle(PublicUICopy.text("Also assign future meetings in this recurring series",
                                         "Asignar también las próximas reuniones de esta serie"), isOn: $rememberFuture)
                Text(PublicUICopy.text("Existing choices for individual meetings take priority.",
                                       "Las elecciones ya hechas para reuniones concretas tienen prioridad.")).font(.caption).foregroundStyle(.secondary)
            }
            Text(rememberFuture ? PublicUICopy.text("Applies to this meeting and future occurrences.",
                                                    "Se aplica a esta reunión y a las próximas.")
                                : PublicUICopy.text("Applies only to this meeting.", "Se aplica solo a esta reunión.")).font(.caption)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button(PublicUICopy.text("Cancel", "Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(createNew ? PublicUICopy.text("Create and assign", "Crear y asignar")
                                 : PublicUICopy.text("Assign", "Asignar")) { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(createNew && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 480).disabled(saving)
        .interactiveDismissDisabled(saving)
        .task {
            do { recurring = try await ProjectAssignmentStore.shared.isRecurring(event) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func save() {
        saving = true
        error = nil
        Task { @MainActor in
            do {
                let id: String?
                if createNew {
                    let project = try AliasStore.shared.createProject(named: query)
                    id = project.id
                    selectedID = project.id
                    createNew = false
                    query = ""
                    onSave()
                } else { id = selectedID.flatMap { $0.isEmpty ? nil : $0 } }
                try await ProjectAssignmentStore.shared.assign(projectID: id, to: event, rememberFuture: rememberFuture)
                onSave()
                dismiss()
            } catch { self.error = error.localizedDescription }
            saving = false
        }
    }
}

struct MeetingProjectSuggestionRow: View {
    let event: UnifiedEvent
    let suggestion: LocalProjectSuggestion
    @State private var isRecurring = false
    @State private var rememberFuture = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(PublicUICopy.text("Suggested project: " + suggestion.name, "Proyecto sugerido: " + suggestion.name))
                .font(.callout.weight(.semibold))
            switch suggestion.evidence {
            case .confirmedOccurrences(let count):
                Text(PublicUICopy.text("You chose it for \(count) earlier meeting(s) with this title.",
                                       "Lo elegiste en \(count) reunión(es) anteriores con este título."))
                    .font(.caption)
            case .rule:
                // The engine's own reason ("title: Accurate (shared×2)") is
                // English-only scoring notation, so it says this in words.
                // "Rules", not "keywords": `RulesEngine` also matches on the
                // attendee email, domain, organizer and meeting link.
                Text(PublicUICopy.text("It matches this project's rules.",
                                       "Coincide con las reglas de este proyecto.")).font(.caption)
            }
            if isRecurring {
                Toggle(PublicUICopy.text("Also apply to future occurrences of this series", "Aplicar también a las próximas reuniones de esta serie"),
                       isOn: $rememberFuture)
            }
            Button(PublicUICopy.text("Confirm project", "Confirmar proyecto")) {
                saving = true
                error = nil
                Task {
                    defer { saving = false }
                    do {
                        try await ProjectAssignmentStore.shared.confirm(suggestion, for: event, rememberFuture: rememberFuture,
                                                                        classificationProjects: AliasStore.shared.classificationProjects(),
                                                                        recordingIndex: AppState.shared.recordingIndex.withSnapshot)
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .disabled(saving)
        .task(id: event.iCalUID) {
            rememberFuture = false
            isRecurring = (try? await ProjectAssignmentStore.shared.isRecurring(event)) == true
        }
    }
}
