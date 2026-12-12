import SwiftUI

struct LegacyLibraryAdoptionSection: View {
    let model: AccountAgendaModel
    @State private var selection: LegacyLibraryAdoption.Selection?
    @State private var reviewedAccount: AccountConnection?
    @State private var confirming = false
    @State private var notice: String?

    private func text(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.allowsLocalLibraryAdoption, reviewedAccount == model.account, let email = model.account?.credentials.email ?? model.cache.ownerEmail,
               let selection, model.partition == selection.partition, !selection.isEmpty {
                Text(text("Existing Mac library", "Biblioteca existente del Mac")).font(.headline)
                Text(text("Recordings and transcripts: \(selection.recordings.count) · Local meetings: \(selection.meetings.count)",
                          "Grabaciones y sus transcripciones: \(selection.recordings.count) · Reuniones locales: \(selection.meetings.count)"))
                Button(text("Link existing library…", "Vincular la biblioteca existente…")) { confirming = true }
                    .disabled(model.busy)
                    .alert(text("Link this Mac library to \(email)?", "¿Vincular esta biblioteca del Mac a \(email)?"),
                           isPresented: $confirming) {
                        Button(text("Link library", "Vincular biblioteca")) { adopt(selection) }
                        Button(text("Cancel", "Cancelar"), role: .cancel) {}
                    } message: {
                        Text(text("These items will open under this Imba-Context account on this Mac. Their files, transcripts and project links stay in place. Turn on transcript sync to read completed transcripts on your other devices.",
                                  "Podrás abrir estos elementos con esta cuenta de Imba-Context en este Mac. Sus archivos, transcripciones y enlaces a proyectos se conservan en su ubicación. Activa la sincronización de transcripciones para leer las transcripciones completadas en tus otros dispositivos."))
                    }
            }
            if model.allowsLocalLibraryAdoption, let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            if model.allowsLocalLibraryAdoption, let owner = model.partition, EarlierMacLibrary.supportsEarlierInstallation {
                EarlierInstallationReview(model: model, owner: owner).id(owner)
            }
        }
        .task(id: model.allowsLocalLibraryAdoption ? model.account : nil) {
            notice = nil
            await refresh()
        }
    }

    private func refresh() async {
        selection = nil
        reviewedAccount = nil
        guard model.allowsLocalLibraryAdoption, let account = model.account, let partition = model.partition else { return }
        do {
            let result = try await Task.detached {
                try LegacyLibraryAdoption.preview(root: AppPaths.recordingsDir, database: .shared, partition: partition)
            }.value
            if model.allowsLocalLibraryAdoption, model.account == account { reviewedAccount = account; selection = result }
        } catch {
            if model.partition == partition { notice = error.localizedDescription }
        }
    }

    private func adopt(_ selection: LegacyLibraryAdoption.Selection) {
        let expected = reviewedAccount
        Task {
            await model.run {
                guard model.allowsLocalLibraryAdoption, model.account == expected, expected != nil,
                      model.canEdit, model.partition == selection.partition else { throw AccountAgendaError.session }
                do {
                    try await Task.detached {
                        let database = AppDatabase.shared
                        guard database.isPersistent else { throw LegacyLibraryError.storage }
                        try LegacyLibraryAdoption.adopt(selection, root: AppPaths.recordingsDir, database: database, partition: selection.partition)
                    }.value
                    AppState.shared.refreshRecordings()
                    notice = text("Your existing library is linked on this Mac.", "Tu biblioteca existente está vinculada en este Mac.")
                } catch { notice = error.localizedDescription }
                await refresh()
            }
        }
    }
}

private struct EarlierInstallationReview: View {
    let model: AccountAgendaModel
    let owner: String
    @State private var expanded = false
    @State private var searched = false
    @State private var library: EarlierMacLibrary?

    var body: some View {
        DisclosureGroup(PublicUICopy.text("Review an earlier installation", "Revisar una instalación anterior"), isExpanded: $expanded) {
            if expanded {
                if let library {
                    EarlierMacRecordingsSection(model: model, library: library)
                    EarlierMacProjectsSection(model: model, profile: library.source)
                } else if !searched {
                    ProgressView()
                } else {
                    Text(PublicUICopy.text("No accessible earlier library was found.", "No se encontró una biblioteca anterior accesible."))
                }
            }
        }
        .accessibilityIdentifier("accountReviewEarlierInstallation")
        .task(id: expanded) {
            library = nil
            searched = false
            guard expanded, model.partition == owner else { return }
            let result = await Task.detached {
                EarlierMacLibrary.sourceProfile.map { EarlierMacLibrary(source: $0, destination: AppPaths.appSupport, database: .shared) }
            }.value
            guard !Task.isCancelled, model.partition == owner else { return }
            library = result
            searched = true
        }
    }
}

private struct EarlierMacRecordingsSection: View {
    let model: AccountAgendaModel
    let library: EarlierMacLibrary
    @State private var review: EarlierMacLibrary.Review?
    @State private var reviewedAccount: AccountConnection?
    @State private var confirming = false
    @State private var notice: String?
    private func text(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.allowsLocalLibraryAdoption, reviewedAccount == model.account, let review, review.partition == model.partition,
               let email = model.account?.credentials.email ?? model.cache.ownerEmail {
                if !review.items.isEmpty {
                    Button(text("Import earlier recordings…", "Importar grabaciones anteriores…")) { confirming = true }
                        .disabled(model.busy)
                        .alert(text("Copy \(review.items.count) earlier recordings to \(email) on this Mac?",
                                    "¿Copiar \(review.items.count) grabaciones anteriores a \(email) en este Mac?"),
                               isPresented: $confirming) {
                            Button(text("Copy recordings", "Copiar grabaciones")) { submit(review) }
                            Button(text("Cancel", "Cancelar"), role: .cancel) {}
                        } message: {
                            Text(text("Imba-Context copies the audio, existing transcripts and recording notes from the earlier installation. Originals stay in place. Transcript sync includes completed transcripts once they are linked to this account.",
                                      "Imba-Context copia el audio, las transcripciones existentes y las notas de grabación de la instalación anterior. Los originales se conservan. La sincronización incluye las transcripciones completadas que vincules a esta cuenta."))
                        }
                }
                if review.conflicts > 0 {
                    Text(text("\(review.conflicts) earlier recordings need a manual review because the libraries contain conflicting copies.",
                              "\(review.conflicts) grabaciones anteriores requieren revisión porque hay copias en conflicto.")).font(.callout)
                }
                if review.items.isEmpty, review.conflicts == 0 {
                    Text(text("No earlier recordings to import.", "No hay grabaciones anteriores por importar.")).font(.callout)
                }
            }
            if model.allowsLocalLibraryAdoption, let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
        }
        .task(id: model.allowsLocalLibraryAdoption ? model.account : nil) { notice = nil; await refresh() }
    }

    private func refresh() async {
        review = nil
        reviewedAccount = nil
        guard model.allowsLocalLibraryAdoption, let account = model.account, let owner = model.partition else { return }
        do {
            let result = try await Task.detached { [library] in try library.review(partition: owner) }.value
            if !Task.isCancelled, model.allowsLocalLibraryAdoption, model.account == account { reviewedAccount = account; review = result }
        } catch {
            if owner == model.partition { notice = error.localizedDescription }
        }
    }

    private func submit(_ accepted: EarlierMacLibrary.Review) {
        let expected = reviewedAccount
        Task {
            await model.run {
                guard model.allowsLocalLibraryAdoption, model.account == expected, expected != nil,
                      let owner = model.partition, owner == accepted.partition, model.canEdit else { throw AccountAgendaError.session }
                do {
                    guard library.database.isPersistent else { throw LegacyLibraryError.storage }
                    try await Task.detached { [library] in try library.copy(accepted, partition: owner) }.value
                    notice = text("Earlier recordings are available in this Mac library.", "Las grabaciones anteriores están disponibles en esta biblioteca del Mac.")
                } catch { notice = error.localizedDescription }
                AppState.shared.refreshRecordings()
                await refresh()
            }
        }
    }
}
