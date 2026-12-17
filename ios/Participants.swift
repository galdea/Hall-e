import SwiftUI
import EventKit

struct Participants: View {
    let meeting: Meeting
    @State private var candidates: [String: Int] = [:]
    @State private var selected = Set<String>()
    @State private var message = ""
    @State private var messageIsError = false
    @State private var checking = false
    private var file: URL { meeting.id.deletingPathExtension().appendingPathExtension("json") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("¿Quién participó?", "Who took part?")).font(.headline)
            Text(tr("Esta lista queda junto al audio. No se envían invitaciones ni se comparte la reunión.",
                    "This list stays with the audio. No invitations are sent and the meeting isn't shared.")).font(.subheadline)
            ForEach(candidates.keys.sorted(), id: \.self) { email in
                Button {
                    if selected.contains(email) { selected.remove(email) } else { selected.insert(email) }
                    do {
                        try JSONEncoder().encode(selected.sorted()).write(to: file, options: .atomic)
                        report(tr("Lista guardada en este iPhone.", "List saved on this iPhone."))
                    } catch {
                        restore()
                        report(tr("No se pudo guardar la lista.", "The list couldn't be saved."), isError: true)
                    }
                } label: {
                    Label {
                        Text(email)
                    } icon: {
                        SelectionCheckmarkIcon(isSelected: selected.contains(email), shape: .square)
                    }
                        .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 44)
                }.accessibilityValue(selected.contains(email) ? tr("Seleccionado", "Selected") : tr("Sin seleccionar", "Not selected"))
            }
                Button {
                    Task { await suggest() }
                } label: {
                    Text(tr("Buscar en mi calendario", "Search my calendar")).frame(minHeight: 44)
                }.disabled(checking)
                if EKEventStore.authorizationStatus(for: .event) == .denied {
                    Button(tr("Abrir Ajustes", "Open Settings")) {
                        #if os(iOS)
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                        #endif
                    }
                }
            if !message.isEmpty { StatusMessage(message, kind: messageIsError ? .error : .info) }
        }.onAppear { restore() }
    }

    private func report(_ text: String, isError: Bool = false) {
        message = text
        messageIsError = isError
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
            report(tr("No tenemos acceso al calendario. Puedes permitirlo en Ajustes.",
                      "We don't have access to your calendar. You can allow it in Settings."), isError: true)
            return
        }
        let date = meeting.date
        let predicate = store.predicateForEvents(withStart: date.addingTimeInterval(-60 * 86400),
                                                  end: date.addingTimeInterval(900), calendars: nil)
        var matches = [String: Int]()
        for event in store.events(matching: predicate) where !event.isAllDay {
            let overlaps = event.startDate <= date.addingTimeInterval(900) && event.endDate >= date
            let related = meeting.project != Library.defaultProject && meeting.project.count >= 3 &&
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
        report(matches.isEmpty
               ? tr("No encontramos participantes para esta reunión.", "We didn't find participants for this meeting.")
               : tr("Revisa las personas que aparecen a esta hora o en reuniones de este proyecto.",
                    "Check the people who appear at this time or in meetings for this project."))
    }
}
