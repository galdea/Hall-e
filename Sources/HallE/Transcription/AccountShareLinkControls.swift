import AppKit
import SwiftUI

/// "Crear enlace" and the links already made, beside Copiar / Descargar /
/// Compartir (ADR 0012, S6a). Absent entirely when the service does not offer
/// share links, so an older coordinator shows the three exits it always had.
///
/// The sentence under the button is not decoration: a public link is the one
/// action here that hands a transcript to people the owner cannot name, and it
/// has to say so before the click, not after.
@MainActor
struct AccountShareLinkControls: View {
    let target: AccountShareTarget
    @State private var model = AccountAgendaModel.shared
    @State private var expanded = false
    @State private var links: [AccountShareLink] = []
    @State private var loading = false
    /// Two places can fail at once — the bar's own button and the manager —
    /// and one string would print the same sentence twice.
    @State private var barFailure: String?
    @State private var managerFailure: String?
    @State private var confirmedCopy = false
    @State private var revoking: AccountShareLink?

    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        if model.features.shareLinks, model.account != nil {
            Menu {
                ForEach(AccountShareLinkDuration.allCases) { duration in
                    Button(duration.title) { create(duration) }
                        .accessibilityLabel(t("Create a link valid for \(duration.days) days",
                                              "Crear un enlace válido por \(duration.days) días"))
                }
                Divider()
                Button(t("Manage links…", "Administrar enlaces…")) { expanded = true }
            } label: {
                Label(t("Create link", "Crear enlace"), systemImage: "link")
            } primaryAction: {
                create(.default)
            }
            .menuStyle(.borderlessButton).controlSize(.small).fixedSize()
            .disabled(model.busy)
            .accessibilityIdentifier("accountShare.create.\(target.recordingId)")
            .accessibilityLabel(t("Create a public link to this transcript",
                                  "Crear un enlace público a esta transcripción"))
            .help(t("Anyone with the link can read this transcript",
                    "Cualquiera con el enlace puede leer esta transcripción"))
            .popover(isPresented: $expanded, arrowEdge: .bottom) { manager }
            .onChange(of: expanded) { _, open in if open { reload() } }

            if confirmedCopy {
                Label(t("Link copied", "Enlace copiado"), systemImage: "checkmark")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let barFailure {
                Text(barFailure).font(.caption).foregroundStyle(HalleUI.warningText).lineLimit(2)
            }
        }
    }


    private var manager: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("Links to this transcript", "Enlaces a esta transcripción")).font(.headline)
            Text(t("Anyone with the link can read the transcript, until it expires or you turn it off.",
                   "Cualquiera con el enlace puede leer la transcripción, hasta que caduque o la desactives."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if loading {
                ProgressView().controlSize(.small)
            } else if active.isEmpty {
                Text(t("No active links.", "No hay enlaces activos.")).foregroundStyle(.secondary)
            } else {
                ForEach(active) { link in row(link) }
            }
            if let managerFailure { Text(managerFailure).font(.caption).foregroundStyle(HalleUI.warningText) }
            HStack {
                Button(t("Refresh", "Actualizar")) { reload() }
                Spacer()
                Button(t("Done", "Listo")) { expanded = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16).frame(width: 380)
        .confirmationDialog(t("Turn off this link?", "¿Desactivar este enlace?"),
                            isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            titleVisibility: .visible) {
            Button(t("Turn off", "Desactivar"), role: .destructive) {
                if let link = revoking { revoke(link) }
                revoking = nil
            }
            Button(t("Cancel", "Cancelar"), role: .cancel) { revoking = nil }
        } message: {
            Text(t("The link stops working immediately. It cannot be turned back on.",
                   "El enlace deja de funcionar de inmediato. No se puede volver a activar."))
        }
    }

    private var active: [AccountShareLink] { links.filter { $0.isActive() } }

    @ViewBuilder private func row(_ link: AccountShareLink) -> some View {
        let known = (try? model.shareLinkStore())?.url(meetingId: target.meetingId,
                                                       recordingId: target.recordingId, shareId: link.shareId)
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(expiry(link)).font(.callout)
                if known == nil {
                    // Only the hash is on the service, so a link made on another
                    // device can be turned off from here but never copied again.
                    Text(t("Created on another device — the link can’t be copied here.",
                           "Creado en otro dispositivo: aquí no se puede copiar el enlace."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if let known {
                Button(t("Copy link", "Copiar enlace")) { copy(known) }
                    .accessibilityLabel(t("Copy this link to the clipboard", "Copiar este enlace al portapapeles"))
            }
            Button(t("Turn off", "Desactivar"), role: .destructive) { revoking = link }
                .accessibilityLabel(t("Turn off this link", "Desactivar este enlace"))
        }
        .disabled(model.busy)
    }

    private func expiry(_ link: AccountShareLink) -> String {
        guard let expiresAt = link.expiresAt else { return t("No expiry date", "Sin fecha de caducidad") }
        let stamp = expiresAt.formatted(date: .abbreviated, time: .shortened)
        return t("Expires \(stamp)", "Caduca el \(stamp)")
    }

    private func create(_ duration: AccountShareLinkDuration) {
        Task {
            await model.run {
                do {
                    let created = try await model.createShareLink(meetingId: target.meetingId,
                                                                  recordingId: target.recordingId,
                                                                  duration: duration)
                    copy(created.url)
                    barFailure = nil
                    links = (try? await model.shareLinks(meetingId: target.meetingId,
                                                         recordingId: target.recordingId)) ?? links
                } catch {
                    barFailure = error.localizedDescription
                }
            }
        }
    }

    private func copy(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        confirmedCopy = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            confirmedCopy = false
        }
    }

    private func reload() {
        loading = true
        Task {
            await model.run {
                do {
                    links = try await model.shareLinks(meetingId: target.meetingId, recordingId: target.recordingId)
                    managerFailure = nil
                } catch {
                    managerFailure = error.localizedDescription
                }
            }
            loading = false
        }
    }

    private func revoke(_ link: AccountShareLink) {
        Task {
            await model.run {
                do {
                    try await model.revokeShareLink(meetingId: target.meetingId, recordingId: target.recordingId,
                                                    shareId: link.shareId)
                    links.removeAll { $0.shareId == link.shareId }
                    managerFailure = nil
                } catch {
                    managerFailure = error.localizedDescription
                }
            }
        }
    }
}

/// The sentence that has to be read before the click, not discovered after it.
/// Rendered under the bar rather than inside it, where it would stretch a row
/// of buttons across the window. Its own view, so it observes the model itself
/// rather than being read off a `AccountShareLinkControls` value that SwiftUI
/// never installed.
@MainActor
struct AccountShareLinkNotice: View {
    @State private var model = AccountAgendaModel.shared

    var body: some View {
        if model.features.shareLinks, model.account != nil {
            let line = PublicUICopy.text(
                "A link lets anyone who has it read this transcript, until it expires or you turn it off.",
                "Un enlace permite que cualquiera que lo tenga lea esta transcripción, hasta que caduque o lo desactives.")
            Text(line)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(line)
        }
    }
}
