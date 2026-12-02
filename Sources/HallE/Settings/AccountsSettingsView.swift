import SwiftUI
import UniformTypeIdentifiers

struct AccountsSettingsView: View {
    @State private var appState = AppState.shared
    @State private var isAuthorizing = false
    @State private var errorMessage: String?
    @State private var showImportHelp = false

    var body: some View {
        Form {
            MacCalendarSettingsSection()
            DisclosureGroup(PublicUICopy.text("Advanced: direct Google Calendar connection",
                                              "Avanzado: conexión directa con Google Calendar")) {
            Section {
                if appState.googleClientConfigured {
                    Label(PublicUICopy.text("Google OAuth client imported", "Cliente OAuth de Google importado"),
                          systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Button(PublicUICopy.text("Replace client JSON…", "Reemplazar el JSON del cliente…")) { importClientJSON() }
                } else {
                    Label(PublicUICopy.text("No Google OAuth client configured", "No hay un cliente OAuth de Google configurado"),
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(PublicUICopy.text("Import the Desktop OAuth client JSON you downloaded from Google Cloud Console.",
                                           "Importa el JSON del cliente OAuth de escritorio que descargaste de Google Cloud Console."))
                        .font(.callout).foregroundStyle(.secondary)
                    Button(PublicUICopy.text("Import client JSON…", "Importar el JSON del cliente…")) { importClientJSON() }
                    Button(PublicUICopy.text("How do I get this?", "¿Cómo obtengo esto?")) { showImportHelp.toggle() }
                        .buttonStyle(.link)
                    if showImportHelp {
                        Text(Self.setupHelp)
                            .font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text(PublicUICopy.text("Google OAuth Client", "Cliente OAuth de Google"))
            }

            Section(PublicUICopy.text("Connected Accounts", "Cuentas conectadas")) {
                if appState.accounts.filter({ $0.email != MacCalendarProvider.accountID }).isEmpty {
                    Text(PublicUICopy.text("No accounts connected yet.", "Aún no hay cuentas conectadas."))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.accounts.filter { $0.email != MacCalendarProvider.accountID }) { account in
                        HStack {
                            Circle().fill(Color(hex: account.colorHex) ?? .accentColor)
                                .frame(width: 10, height: 10)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(account.email)
                                if account.needsReauth {
                                    Label(PublicUICopy.text("Needs reconnect", "Requiere reconexión"),
                                          systemImage: "exclamationmark.arrow.circlepath")
                                        .font(.caption).foregroundStyle(.orange)
                                } else if let last = account.lastSyncAt {
                                    Text(PublicUICopy.text("Last synced \(last.formatted(date: .omitted, time: .shortened))",
                                                           "Última sincronización \(last.formatted(date: .omitted, time: .shortened))"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button(role: .destructive) {
                                GoogleAccountManager.removeAccount(account.email)
                            } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                Button {
                    Task { await addAccount() }
                } label: {
                    if isAuthorizing {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(PublicUICopy.text("Waiting for browser…", "Esperando al navegador…"))
                        }
                    } else {
                        Label(PublicUICopy.text("Add Google Account…", "Agregar cuenta de Google…"), systemImage: "plus")
                    }
                }
                .disabled(isAuthorizing || !appState.googleClientConfigured)
            }

            }

            if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(.red).font(.callout)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func addAccount() async {
        isAuthorizing = true
        errorMessage = nil
        defer { isAuthorizing = false }
        do {
            try await GoogleAccountManager.addAccount()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importClientJSON() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.message = PublicUICopy.text("Select the Google Desktop OAuth client JSON",
                                          "Elige el JSON del cliente OAuth de escritorio de Google")
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let data = try Data(contentsOf: url)
                _ = try GoogleClientConfig.importFromJSON(data)
                appState.refreshClientConfigured()
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Computed, not stored: a `static let` would freeze the language at first
    /// access and keep showing it after Settings switches.
    static var setupHelp: String {
        PublicUICopy.text("""
        1. Go to console.cloud.google.com → create a project named "Hall-e".
        2. APIs & Services → Library → enable "Google Calendar API".
        3. APIs & Services → OAuth consent screen → External → add your Gmail as a \
        test user (or set to In production so tokens don't expire in 7 days).
        4. Credentials → Create Credentials → OAuth client ID → Application type: \
        Desktop app → Download JSON. Import that file here.
        """, """
        1. Ve a console.cloud.google.com → crea un proyecto llamado "Hall-e".
        2. APIs y servicios → Biblioteca → habilita "Google Calendar API".
        3. APIs y servicios → Pantalla de consentimiento de OAuth → Externo → agrega \
        tu Gmail como usuario de prueba (o ponlo En producción para que los tokens no caduquen en 7 días).
        4. Credenciales → Crear credenciales → ID de cliente de OAuth → Tipo de aplicación: \
        Aplicación de escritorio → Descargar JSON. Importa ese archivo aquí.
        """)
    }
}

extension Color {
    /// Parse "#RRGGBB" (with or without leading #).
    init?(hex: String) {
        var s = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard s.count == 6, let v = UInt64(s, radix: 16) else { return nil }
        _ = s
        self.init(.sRGB,
                  red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255,
                  opacity: 1)
    }
}
