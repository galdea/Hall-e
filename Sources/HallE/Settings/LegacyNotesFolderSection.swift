import SwiftUI

/// A pre-account bookmark stays dormant until its user reconnects it on this Mac.
@MainActor struct LegacyNotesFolderSection: View {
    @State private var confirmationOwner: String?
    @State private var message: String?
    private let accounts = NotesFolderAccounts.shared
    private let model = AccountAgendaModel.shared
    private func text(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        if model.partition != nil && !model.allowsLocalLibraryAdoption {
            Section(text("Existing Mac library", "Biblioteca existente del Mac")) {
                Text(text("Sign in with the Imba-Context account selected for this Mac to link the earlier recordings and notes.",
                          "Inicia sesión con la cuenta de Imba-Context elegida para este Mac para vincular las grabaciones y notas anteriores."))
            }
        } else if let owner = model.partition, accounts.canAdopt(for: owner) {
            Section(text("Existing notes folder", "Carpeta de notas anterior")) {
                Text(text("Your previous Imba-Context installation linked a folder of meeting notes on this Mac.",
                          "La instalación anterior de Imba-Context tenía una carpeta de notas de reunión vinculada en este Mac."))
                Button(text("Reconnect notes folder…", "Volver a vincular la carpeta…")) {
                    confirmationOwner = owner
                }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            .alert(text("Reconnect your previous notes folder?", "¿Volver a vincular tu carpeta de notas?"),
                   isPresented: Binding(get: { confirmationOwner != nil }, set: { if !$0 { confirmationOwner = nil } }),
                   presenting: confirmationOwner) { confirmedOwner in
                Button(text("Reconnect folder", "Vincular carpeta")) {
                    guard confirmedOwner == model.partition, model.allowsLocalLibraryAdoption, accounts.adopt(for: confirmedOwner) else {
                        message = text("The account or folder changed. Open Account again.",
                                       "La cuenta o la carpeta cambió. Vuelve a abrir Cuenta.")
                        return
                    }
                    Task { await VaultIndex.shared.reindex() }
                }
                Button(text("Cancel", "Cancelar"), role: .cancel) {}
            } message: { _ in
                let name = model.cache.ownerEmail ?? model.account?.credentials.email ?? text("your Imba-Context account", "tu cuenta de Imba-Context")
                Text(text("Imba-Context will show these notes for \(name) on this Mac. The files stay in their original folder.",
                          "Imba-Context mostrará estas notas para \(name) en este Mac. Los archivos se conservan en su carpeta original."))
            }
        }
    }
}
