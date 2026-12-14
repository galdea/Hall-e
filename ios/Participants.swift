import SwiftUI
import EventKit

struct Participants: View {
    let meeting: Meeting
    @State private var candidates: [String: Int] = [:]
    @State private var selected = Set<String>()
    @State private var message = ""
    @State private var checking = false
    private var file: URL { meeting.id.deletingPathExtension().appendingPathExtension("json") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("¿Quién participó?").font(.headline)
            Text("Esta lista queda junto al audio. No se envían invitaciones ni se comparte la reunión.").font(.subheadline)
            ForEach(candidates.keys.sorted(), id: \.self) { email in
                Button {
                    if selected.contains(email) { selected.remove(email) } else { selected.insert(email) }
                    do {
                        try JSONEncoder().encode(selected.sorted()).write(to: file, options: .atomic)
                        message = "Lista guardada en este iPhone."
                    } catch {
                        restore()
                        message = "No se pudo guardar la lista."
                    }
                } label: {
                    Label(email, systemImage: selected.contains(email) ? "checkmark.square.fill" : "square")
                        .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 44)
                }.accessibilityValue(selected.contains(email) ? "Seleccionado" : "Sin seleccionar")
            }
                Button {
                    Task { await suggest() }
                } label: {
                    Text("Buscar en mi calendario").frame(minHeight: 44)
                }.disabled(checking)
                if EKEventStore.authorizationStatus(for: .event) == .denied {
                    Button("Abrir Ajustes") {
                        #if os(iOS)
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                        #endif
                    }
                }
            if !message.isEmpty { Text(message).font(.subheadline) }
        }.onAppear { restore() }
    }

    private func restore() {
        selected = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))) ?? []
        for email in selected { candidates[email] = 0 }
    }

    @MainActor private func suggest() async {
        checking = true
        defer { checking = false }
        let store = EKEventStore()
        guard (try? await store.requestFullAccessToEvents()) == true else {
            message = "Puedes permitir el acceso al calendario en Ajustes."
            return
        }
        let date = meeting.date
        let predicate = store.predicateForEvents(withStart: date.addingTimeInterval(-60 * 86400),
                                                  end: date.addingTimeInterval(900), calendars: nil)
        var matches = [String: Int]()
        for event in store.events(matching: predicate) where !event.isAllDay {
            let overlaps = event.startDate <= date.addingTimeInterval(900) && event.endDate >= date
            let related = meeting.project != "Mis reuniones" && meeting.project.count >= 3 &&
                (event.title ?? "").localizedStandardContains(meeting.project)
            guard overlaps || related else { continue }
            for person in event.attendees ?? [] where !person.isCurrentUser && person.participantStatus != .declined {
                guard person.url.scheme?.lowercased() == "mailto" else { continue }
                let address = String(person.url.absoluteString.dropFirst(7)).lowercased()
                guard address.contains("@"), !address.contains("?") else { continue }
                matches[address, default: 0] += 1
            }
        }
        candidates = matches
        restore()
        message = matches.isEmpty ? "No encontramos participantes para esta reunión." :
            "Revisa las personas que aparecen a esta hora o en reuniones de este proyecto."
    }
}
