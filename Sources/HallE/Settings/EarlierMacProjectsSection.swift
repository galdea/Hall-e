import SwiftUI

struct EarlierMacProjectsSection: View {
    let model: AccountAgendaModel
    let profile: URL
    @State private var selection: EarlierMacProjects.Review?
    @State private var confirming = false
    @State private var importing = false
    @State private var notice: String?

    private func text(_ english: String, _ spanish: String) -> String { PublicUICopy.text(english, spanish) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let selection, model.partition == selection.owner,
               let email = model.account?.credentials.email ?? model.cache.ownerEmail {
                if !selection.projects.isEmpty {
                    Button(text("Import earlier projects (\(selection.projects.count))…",
                                "Importar proyectos anteriores (\(selection.projects.count))…")) { confirming = true }
                        .disabled(model.busy || importing)
                        .alert(text("Import these projects for \(email)?", "¿Importar estos proyectos para \(email)?"),
                               isPresented: $confirming) {
                            Button(text("Import projects", "Importar proyectos")) { Task { await adopt(selection) } }
                            Button(text("Cancel", "Cancelar"), role: .cancel) {}
                        } message: {
                            Text(text("Their names and aliases will be available to this Imba-Context account on this Mac. If you enabled project sync, project names will also sync with this account.",
                                      "Esta cuenta de Imba-Context podrá usar sus nombres y alias en este Mac. Si activaste la sincronización de proyectos, sus nombres también se sincronizarán con esta cuenta."))
                        }
                }
                if selection.conflicts > 0 {
                    Text(text("Kept in the earlier library because of conflicting names or IDs: \(selection.conflicts).",
                              "Se conservan en la biblioteca anterior por conflictos de nombre o ID: \(selection.conflicts)."))
                        .font(.callout)
                }
                if selection.projects.isEmpty, selection.conflicts == 0 {
                    Text(text("No earlier projects to import.", "No hay proyectos anteriores por importar.")).font(.callout)
                }
            }
            if let notice { Text(notice).font(.callout) }
        }
        .task(id: model.partition) {
            notice = nil
            await refresh()
        }
    }

    private func refresh() async {
        selection = nil
        guard let owner = model.partition, let directory = model.directory else { return }
        do {
            let result = try await Task.detached { [profile] in try directory.reviewEarlierProjects(profile: profile, owner: owner) }.value
            if !Task.isCancelled, model.partition == owner { selection = result }
        } catch {
            if !Task.isCancelled, model.partition == owner { notice = error.localizedDescription }
        }
    }

    private func adopt(_ review: EarlierMacProjects.Review) async {
        guard !importing, model.partition == review.owner, let directory = model.directory else { return }
        importing = true
        defer { importing = false }
        do {
            try await Task.detached { [profile] in try directory.adoptEarlierProjects(review, profile: profile) }.value
            guard model.partition == review.owner else { return }
            model.directoryRevision += 1
            notice = text("Your earlier projects are available in this account.", "Tus proyectos anteriores están disponibles en esta cuenta.")
        } catch {
            guard model.partition == review.owner else { return }
            notice = error.localizedDescription
        }
        await refresh()
    }
}
