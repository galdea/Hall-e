import SwiftUI

struct EarlierMacProjectsSection: View {
    let model: AccountAgendaModel
    @State private var selection: EarlierMacProjects.Review?
    @State private var confirming = false
    @State private var notice: String?

    private func text(_ english: String, _ spanish: String) -> String { PublicUICopy.text(english, spanish) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let selection, model.partition == selection.owner,
               let email = model.account?.credentials.email ?? model.cache.ownerEmail {
                if !selection.projects.isEmpty {
                    Button(text("Import earlier projects (\(selection.projects.count))…",
                                "Importar proyectos anteriores (\(selection.projects.count))…")) { confirming = true }
                        .disabled(model.busy)
                        .alert(text("Import these projects for \(email)?", "¿Importar estos proyectos para \(email)?"),
                               isPresented: $confirming) {
                            Button(text("Import projects", "Importar proyectos")) { adopt(selection) }
                            Button(text("Cancel", "Cancelar"), role: .cancel) {}
                        } message: {
                            Text(text("Their names and aliases will be available to this Hall-e account on this Mac. If you enabled project sync, project names will also sync with this account.",
                                      "Esta cuenta de Hall-e podrá usar sus nombres y alias en este Mac. Si activaste la sincronización de proyectos, sus nombres también se sincronizarán con esta cuenta."))
                        }
                }
                if selection.conflicts > 0 {
                    Text(text("Kept in the earlier library because of conflicting names or IDs: \(selection.conflicts).",
                              "Se conservan en la biblioteca anterior por conflictos de nombre o ID: \(selection.conflicts)."))
                        .font(.callout)
                }
            }
            if let notice { Text(notice).font(.callout) }
        }
        .task(id: model.partition) {
            notice = nil
            refresh()
        }
    }

    private func refresh() {
        selection = nil
        guard let owner = model.partition, let directory = model.directory,
              let profile = EarlierMacLibrary.sourceProfile else { return }
        do { selection = try directory.reviewEarlierProjects(profile: profile, owner: owner) }
        catch { notice = error.localizedDescription }
    }

    private func adopt(_ review: EarlierMacProjects.Review) {
        guard model.partition == review.owner, let directory = model.directory,
              let profile = EarlierMacLibrary.sourceProfile else { return }
        do {
            try directory.adoptEarlierProjects(review, profile: profile)
            model.directoryRevision += 1
            notice = text("Your earlier projects are available in this account.", "Tus proyectos anteriores están disponibles en esta cuenta.")
        } catch { notice = error.localizedDescription }
        refresh()
    }
}
