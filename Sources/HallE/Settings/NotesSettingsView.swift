import SwiftUI
import AppKit

/// Notes live on this Mac, in Imba-Context's own folder, and always have. Obsidian is
/// one optional extra destination: a folder Imba-Context also writes Markdown into.
/// Turning the option off leaves the written notes exactly where they are.
@MainActor
struct NotesSettingsView: View {
    @State private var config = ObsidianVaultConfig.load()
    @State private var subfolder = ObsidianVaultConfig.load()?.subfolderName ?? "Imba-Context"
    @State private var reachable = VaultAccess.isReachable()
    @FocusState private var subfolderFocused: Bool

    private let myNotes = MeetingNotesStore().directory

    private func copy(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    /// Derived from the saved folder, never a second preference that could
    /// disagree with it: switching on opens the picker, and cancelling the
    /// picker leaves no folder, so the switch falls back off by itself.
    private var sendToObsidian: Binding<Bool> {
        Binding(get: { config != nil }, set: { wanted in
            if wanted { chooseFolder() } else { stopSending() }
        })
    }

    var body: some View {
        Form {
            Section(copy("My notes", "Mis notas")) {
                Text(copy("Imba-Context saves your meeting notes on this Mac as you type.",
                          "Imba-Context guarda tus notas de reunión en este Mac mientras escribes."))
                    .font(.callout).foregroundStyle(.secondary)
                pathRow(copy("Folder", "Carpeta"), myNotes.path)
                Button(copy("Show in Finder", "Mostrar en Finder")) {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: myNotes.path)
                }
            }

            Section {
                Toggle(copy("Also send notes to Obsidian", "Enviar también las notas a Obsidian"),
                       isOn: sendToObsidian)
                Text(copy("Imba-Context writes one note per meeting — transcript, summary, decisions and action items — into a folder you choose. An Obsidian vault, or any folder.",
                          "Imba-Context escribe una nota por reunión —transcripción, resumen, decisiones y tareas— en la carpeta que elijas. Un almacén de Obsidian o cualquier carpeta."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let config {
                Section(copy("Obsidian folder", "Carpeta de Obsidian")) {
                    pathRow(copy("Folder", "Carpeta"), config.vaultPath)
                    HStack {
                        Image(systemName: reachable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(reachable ? .green : .orange)
                        Text(reachable ? copy("Writable", "Se puede escribir")
                                       : copy("Missing or read-only", "No existe o es de solo lectura"))
                            .font(.callout)
                    }
                    if DistributionCapabilities.usesSecurityScopedVaultAccess && VaultAccess.needsReselection {
                        Text(copy("Access to this folder expired. Choose it again.",
                                  "El acceso a esta carpeta caducó. Elígela otra vez."))
                            .font(.caption).foregroundStyle(HalleUI.warningText)
                    }
                    HStack {
                        Text(copy("Subfolder", "Subcarpeta"))
                        // Saved on Return and also when the field loses focus or
                        // the pane closes, so a typed name is never silently lost.
                        TextField("Imba-Context", text: $subfolder)
                            .focused($subfolderFocused)
                            .onSubmit { saveSubfolder() }
                            .onChange(of: subfolderFocused) { _, focused in if !focused { saveSubfolder() } }
                    }
                    Text(copy("Notes go to \(subfolder)/Meetings, \(subfolder)/Projects, \(subfolder)/Daily, \(subfolder)/Inbox.",
                              "Las notas van a \(subfolder)/Meetings, \(subfolder)/Projects, \(subfolder)/Daily, \(subfolder)/Inbox."))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(copy("Change folder…", "Cambiar carpeta…")) { chooseFolder() }
                    Text(copy("Imba-Context only updates the parts it wrote; your own edits are never overwritten.",
                              "Imba-Context solo actualiza lo que escribió; tus propias ediciones nunca se sobrescriben."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear { saveSubfolder() }
        .onChange(of: NotesFolderAccounts.currentIndexKey) { _, _ in
            config = ObsidianVaultConfig.load()
            subfolder = config?.subfolderName ?? "Imba-Context"
            reachable = VaultAccess.isReachable()
        }
    }

    private func pathRow(_ label: String, _ path: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
            Text(path).font(.caption).foregroundStyle(.secondary)
                .truncationMode(.middle).lineLimit(1).textSelection(.enabled)
        }
    }

    private func chooseFolder() {
        guard let picked = VaultAccess.chooseVault() else { return }
        config = picked
        subfolder = picked.subfolderName
        reachable = VaultAccess.isReachable()
    }

    /// Stops writing to the extra folder. Nothing already written is touched.
    private func stopSending() {
        VaultAccess.stopAccessingVault()
        ObsidianVaultConfig.clear()
        config = nil
        reachable = false
    }

    private func saveSubfolder() {
        guard var updated = config else { return }
        let trimmed = subfolder.trimmingCharacters(in: .whitespaces)
        updated.subfolderName = trimmed.isEmpty ? "Imba-Context" : trimmed
        subfolder = updated.subfolderName
        guard updated.subfolderName != config?.subfolderName, updated.save() else { return }
        config = updated
        Task { await VaultIndex.shared.reindex() }
    }
}
