import SwiftUI

extension ProjectSyncStatus {
    var needsDecision: Bool {
        switch self {
        case .needsReconciliation, .needsAttention: true
        case .off, .pending, .synced: false
        }
    }
}

/// The visible state of project synchronisation in the Projects area (ADR 0009 section 3). It
/// renders nothing at all without a connected account on a service that offers the registry, so
/// the Mac looks exactly as it did before when no account is involved.
struct ProjectSyncStatusView: View {
    let model: AccountAgendaModel
    let onRefresh: () -> Void
    @State private var showingDetail = false

    private static func label(_ english: String, _ spanish: String) -> String {
        PublicUICopy.text(english, spanish)
    }

    var body: some View {
        let status = model.projectSyncStatus
        if status != .off {
            let description = summary(status)
            Group {
                if status.needsDecision {
                    Button { showingDetail = true } label: {
                        Image(systemName: symbol(status)).foregroundStyle(tone(status))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(status == .needsReconciliation
                        ? Self.label("Sync projects", "Sincronizar proyectos")
                        : Self.label("Review project issues", "Revisar problemas de proyectos"))
                    .accessibilityValue(description)
                } else {
                    Image(systemName: symbol(status)).foregroundStyle(tone(status))
                        .accessibilityLabel(description)
                }
            }
            .help(description)
            .onChange(of: status.needsDecision) { _, needed in
                if !needed { showingDetail = false }
            }
            .sheet(isPresented: $showingDetail) {
                ProjectSyncDetailView(model: model, onRefresh: onRefresh) { showingDetail = false }
            }
        }
    }

    private func symbol(_ status: ProjectSyncStatus) -> String {
        switch status {
        case .off, .synced: "arrow.triangle.2.circlepath"
        case .needsReconciliation, .needsAttention: "exclamationmark.triangle.fill"
        case .pending: "clock.arrow.circlepath"
        }
    }

    private func tone(_ status: ProjectSyncStatus) -> Color {
        switch status {
        case .needsReconciliation, .needsAttention: .orange
        case .pending: .secondary
        case .off, .synced: .secondary
        }
    }

    private func summary(_ status: ProjectSyncStatus) -> String {
        switch status {
        case .off: ""
        case .needsReconciliation:
            Self.label("Projects are not synced with your account yet.",
                       "Los proyectos aún no están sincronizados con tu cuenta.")
        case .pending(let count):
            Self.label("\(count) project change(s) waiting to sync.",
                       "\(count) cambio(s) de proyecto pendiente(s) de sincronizar.")
        case .needsAttention(let count):
            Self.label("\(count) project issue(s) need your attention.",
                       "\(count) asunto(s) de proyectos necesita(n) tu atención.")
        case .synced(let date):
            date.map { Self.label("Projects synced", "Proyectos sincronizados") + " · "
                       + CalendarFormat.time($0, locale: AppLanguageStore.shared.locale) }
                ?? Self.label("Projects synced", "Proyectos sincronizados")
        }
    }
}

/// The preview ADR 0009 section 3 requires before the first synchronisation writes anything, plus
/// the parked conflicts and the receipt that makes an adoption reversible.
struct ProjectSyncDetailView: View {
    let model: AccountAgendaModel
    let onRefresh: () -> Void
    let onClose: () -> Void
    @State private var feedback = ""

    private static func label(_ english: String, _ spanish: String) -> String {
        PublicUICopy.text(english, spanish)
    }

    var body: some View {
        let plan = model.projectPlan()
        let needsReconciliation = model.projectSyncStatus == .needsReconciliation
        VStack(alignment: .leading, spacing: 12) {
            Text(Self.label("Project sync", "Sincronización de proyectos")).font(.title3.weight(.semibold))
            if !plan.collisions.isEmpty {
                section(Self.label("Merge or rename these first", "Únelos o renómbralos primero")) {
                    ForEach(plan.collisions, id: \.self) { group in
                        Text(group.joined(separator: " · ")).font(.callout)
                    }
                    Text(ProjectSyncError.collision.localizedDescription).font(.caption).foregroundStyle(.secondary)
                }
            }
            if !plan.steps.isEmpty {
                section(needsReconciliation ? Self.label("What the first sync will do", "Qué hará la primera sincronización")
                                            : Self.label("Next sync", "Próxima sincronización")) {
                    ForEach(Array(plan.steps.enumerated()), id: \.offset) { _, step in
                        Text(describe(step)).font(.callout)
                    }
                }
            }
            if !plan.unnamed.isEmpty {
                Text(Self.label("\(plan.unnamed.count) project(s) in your account have no name and were skipped.",
                                "\(plan.unnamed.count) proyecto(s) de tu cuenta no tienen nombre y se omitieron."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.projectConflicts.isEmpty {
                section(Self.label("Needs your decision", "Necesita tu decisión")) {
                    ForEach(model.projectConflicts) { conflict in
                        HStack {
                            Text(describe(conflict)).font(.callout)
                            Spacer()
                            let gone = conflict.note == .deletedOnService
                            Button(gone ? Self.label("Leave it deleted", "Dejarlo eliminado")
                                        : Self.label("Keep the version in my account", "Conservar la versión de mi cuenta")) {
                                act { try model.resolveProjectConflict(conflict, keepServer: true) }
                            }
                            // A tombstone is never resurrected, so "again" here means a new project.
                            Button(gone ? Self.label("Create it again", "Volver a crearlo")
                                        : Self.label("Try again", "Reintentar")) {
                                act { try model.resolveProjectConflict(conflict, keepServer: false) }
                            }
                        }
                    }
                }
            }
            let adoptions = model.undoableAdoptions
            if !adoptions.isEmpty {
                section(Self.label("Adopted from your account", "Adoptados desde tu cuenta")) {
                    ForEach(adoptions) { entry in
                        HStack {
                            Text(entry.name).font(.callout)
                            Spacer()
                            Button(Self.label("Undo", "Deshacer")) {
                                act { try model.revertProjectAdoption(entry) }
                            }
                        }
                    }
                }
            }
            let held = model.projectsHoldingALocalName
            if !held.isEmpty {
                section(Self.label("Showing a different name on this Mac", "Con otro nombre en este Mac")) {
                    ForEach(held) { pair in
                        Text(Self.label("Your account calls this project “\(pair.name)”, but another project on this Mac already uses that name, so it is shown here as “\(pair.heldName ?? pair.localSlug)”. Rename it to something free and that name goes to your account.",
                                        "Tu cuenta llama «\(pair.name)» a este proyecto, pero otro proyecto de este Mac ya usa ese nombre, así que aquí aparece como «\(pair.heldName ?? pair.localSlug)». Renómbralo a uno libre y ese nombre irá a tu cuenta."))
                            .font(.callout)
                    }
                }
            }
            if !feedback.isEmpty { Text(feedback).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(L10n.text("common.cancel")) { onClose() }
                if needsReconciliation {
                    Button(Self.label("Sync projects", "Sincronizar proyectos")) {
                        Task {
                            await model.confirmProjectReconciliation()
                            onRefresh()
                            onClose()
                        }
                    }.buttonStyle(.borderedProminent).disabled(plan.isBlocked || model.busy)
                }
            }
        }.padding(20).frame(width: 540)
    }

    private func act(_ work: () throws -> Void) {
        do {
            try work()
            feedback = ""
            onRefresh()
        } catch { feedback = error.localizedDescription }
    }

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            content()
        }
    }

    private func describe(_ step: ProjectReconciliationPlan.Step) -> String {
        switch step {
        case .adoptExisting(_, _, let name, _):
            Self.label("Use your account's “\(name)”", "Usar «\(name)» de tu cuenta")
        case .bindDerived(_, _, let name):
            Self.label("Link “\(name)”, already in your account from this Mac",
                       "Vincular «\(name)», ya en tu cuenta desde este Mac")
        case .createLocally(_, _, let displayName, _):
            Self.label("Create “\(displayName)” on this Mac", "Crear «\(displayName)» en este Mac")
        case .createOnService(_, _, let name, _):
            Self.label("Send “\(name)” to your account", "Enviar «\(name)» a tu cuenta")
        case .archiveLocally(_, _, let name):
            Self.label("Archive “\(name)”, deleted on another device",
                       "Archivar «\(name)», eliminado en otro dispositivo")
        }
    }

    private func describe(_ conflict: ProjectMutation) -> String {
        let name = conflict.name ?? conflict.localSlug
        switch conflict.note {
        case .nameTaken:
            return Self.label("“\(name)” is already used by another project.",
                              "«\(name)» ya lo usa otro proyecto.")
        case .deletedOnService:
            return Self.label("“\(name)” was deleted on another device.",
                              "«\(name)» se eliminó en otro dispositivo.")
        case .inUse:
            return ProjectSyncError.projectInUse(conflict.meetings ?? 0).localizedDescription
        case .revisionConflict:
            return Self.label("“\(name)” changed on another device.", "«\(name)» cambió en otro dispositivo.")
        case .rejected, .none:
            return Self.label("Your account refused “\(name)”.",
                              "Tu cuenta rechazó «\(name)».")
        }
    }
}
