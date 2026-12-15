import SwiftUI
import AppKit
import AVFoundation

struct BrowserCallsSettingsView: View {
    @State private var enabledSources = AppPreferences.enabledCallSources
    @State private var customDomains = AppPreferences.customCallDomains
    @State private var newDomain = ""
    @State private var extensionID = AppPreferences.chromeExtensionID ?? ""
    @State private var extensionFolder: URL?
    @State private var statusMessage: String?

    var body: some View {
        Form {
            detectionSection
            extensionSection
            if DistributionCapabilities.supportsChromeNativeMessaging { customDomainsSection }
            permissionSection
            statusSection
        }
        .formStyle(.grouped)
        .onAppear { if DistributionCapabilities.supportsChromeNativeMessaging { prepareExtension(reveal: false) } }
    }

    private var detectionSection: some View {
        Section(PublicUICopy.text("Call detection", "Detección de llamadas")) {
            if DistributionCapabilities.supportsSystemAudioCapture {
            sourceToggle(PublicUICopy.text("Chrome calls", "Llamadas de Chrome"), source: "chrome",
                         detail: PublicUICopy.text("Meet, Zoom, Teams, WhatsApp Web, Jitsi, Whereby, and approved custom domains",
                                                   "Meet, Zoom, Teams, WhatsApp Web, Jitsi, Whereby y los dominios personalizados aprobados"))
            sourceToggle(PublicUICopy.text("Zoom desktop calls", "Llamadas de Zoom de escritorio"), source: "zoom",
                         detail: PublicUICopy.text("Asks when Zoom starts using the microphone",
                                                   "Pregunta cuando Zoom empieza a usar el micrófono"))
            sourceToggle(PublicUICopy.text("WhatsApp desktop calls", "Llamadas de WhatsApp de escritorio"), source: "whatsapp",
                         detail: PublicUICopy.text("Asks when WhatsApp starts using the microphone",
                                                   "Pregunta cuando WhatsApp empieza a usar el micrófono"))
            Text(PublicUICopy.text("Every detected call asks before recording. A detection never records automatically, and browser messages never contain page content or audio.",
                                   "Cada llamada detectada pregunta antes de grabar. Una detección nunca graba automáticamente, y los mensajes del navegador nunca contienen el contenido de la página ni audio."))
                .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(PublicUICopy.text("Call detection isn’t available in the App Store edition. Recordings capture your microphone only.",
                                       "La detección de llamadas no está disponible en la edición de la App Store. Las grabaciones capturan solo tu micrófono."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var extensionSection: some View {
        Section(PublicUICopy.text("Chrome extension", "Extensión de Chrome")) {
            if DistributionCapabilities.supportsChromeNativeMessaging {
            LabeledContent(PublicUICopy.text("Status", "Estado")) {
                let connected = AppPreferences.chromeExtensionID != nil
                Text(connected ? PublicUICopy.text("Connected to Chrome extension", "Conectado a la extensión de Chrome")
                               : PublicUICopy.text("Not connected", "Sin conectar"))
                    .foregroundStyle(connected ? .green : .secondary)
            }
            Button(PublicUICopy.text("Prepare bundled extension…", "Preparar la extensión incluida…")) { prepareExtension(reveal: true) }
            if let extensionFolder { Text(extensionFolder.path).font(.caption.monospaced()).textSelection(.enabled) }
            Text(PublicUICopy.text("1. In Chrome, open chrome://extensions and enable Developer mode. 2. Choose Load unpacked and select the folder above. 3. Copy the extension ID Chrome shows, paste it below, then connect it to Imba-Context.",
                                   "1. En Chrome, abre chrome://extensions y activa el modo de desarrollador. 2. Elige Cargar descomprimida y selecciona la carpeta de arriba. 3. Copia el ID de extensión que muestra Chrome, pégalo abajo y conéctalo a Imba-Context."))
                .font(.caption).foregroundStyle(.secondary)
            TextField(PublicUICopy.text("Chrome extension ID", "ID de la extensión de Chrome"), text: $extensionID)
                .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
            Button(PublicUICopy.text("Connect extension", "Conectar la extensión")) { connectExtension() }
                .disabled(extensionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Text(PublicUICopy.text("Imba-Context accepts messages only from this exact extension ID. They never carry audio or page content.",
                                   "Imba-Context acepta mensajes solo de este ID de extensión exacto. Nunca llevan audio ni el contenido de la página."))
                .font(.caption).foregroundStyle(.secondary)
            Text(PublicUICopy.text("WhatsApp Web project linking is optional per project under Projects → Knowledge → Sources. It reads only the linked visible session, uses scoped searches in mixed DMs, and stores work facts only — never raw chat or attachments.",
                                   "La vinculación de WhatsApp Web por proyecto es opcional en Proyectos → Conocimiento → Fuentes. Lee solo la sesión visible vinculada, usa búsquedas acotadas en chats directos mixtos y guarda solo hechos de trabajo — nunca chats completos ni adjuntos."))
                .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(PublicUICopy.text("Available in the direct-download edition.",
                                       "Disponible en la edición de descarga directa."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var customDomainsSection: some View {
        Section(PublicUICopy.text("Custom browser domains", "Dominios personalizados del navegador")) {
            HStack {
                TextField("call.example.com", text: $newDomain).textFieldStyle(.roundedBorder)
                Button(PublicUICopy.text("Add", "Añadir")) { addDomain() }.disabled(normalizedDomain(newDomain) == nil)
            }
            if customDomains.isEmpty {
                Text(PublicUICopy.text("No custom domains approved.", "No hay dominios personalizados aprobados.")).foregroundStyle(.secondary)
            } else {
                ForEach(customDomains, id: \.self) { domain in
                    HStack { Text(domain); Spacer(); Button(PublicUICopy.text("Remove", "Quitar"), role: .destructive) { remove(domain) }.buttonStyle(.borderless) }
                }
            }
            Text(PublicUICopy.text("After adding a domain here, open the extension’s Options page in Chrome and approve the same exact domain there. Chrome shows its permission dialog before the extension can observe that domain.",
                                   "Después de añadir un dominio aquí, abre la página de opciones de la extensión en Chrome y aprueba ahí ese mismo dominio exacto. Chrome muestra su diálogo de permisos antes de que la extensión pueda observar ese dominio."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var permissionSection: some View {
        Section(PublicUICopy.text("Permissions", "Permisos")) {
            permissionRow(PublicUICopy.text("Microphone", "Micrófono"), granted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                          detail: PublicUICopy.text("Required for every recording", "Necesario para cada grabación"))
            if DistributionCapabilities.supportsSystemAudioCapture {
            HStack {
                Image(systemName: "questionmark.circle.fill").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(PublicUICopy.text("System audio", "Audio del sistema"))
                    Text(PublicUICopy.text("macOS asks for permission the first time you record audio from the Mac or a selected app",
                                           "macOS pide permiso la primera vez que grabas audio del Mac o de una app seleccionada")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(PublicUICopy.text("If a recording is missing audio, check the microphone and Mac audio indicators in the recording controls.",
                                   "Si falta audio en una grabación, revisa los indicadores de micrófono y de audio del Mac en los controles de grabación."))
                .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(PublicUICopy.text("This edition records microphone audio only.",
                                       "Esta edición graba solo el audio del micrófono."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var statusSection: some View {
        if let statusMessage {
            Section { Text(statusMessage).font(.caption).foregroundStyle(BrowserCallsCopy.isSuccessStatus(statusMessage) ? .green : .red) }
        }
    }

    private func sourceToggle(_ title: String, source: String, detail: String) -> some View {
        Toggle(title, isOn: Binding(get: { enabledSources.contains(source) }, set: { value in
            if value { enabledSources.insert(source) } else { enabledSources.remove(source) }
            AppPreferences.enabledCallSources = enabledSources
        }))
        .help(detail)
    }

    private func permissionRow(_ name: String, granted: Bool, detail: String) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 1) { Text(name); Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func prepareExtension(reveal: Bool) {
        guard DistributionCapabilities.supportsChromeNativeMessaging else { return }
        do {
            let folder = try ChromeNativeHostInstaller.prepareExtension()
            extensionFolder = folder
            statusMessage = BrowserCallsCopy.extensionReady
            if reveal { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
        } catch { statusMessage = error.localizedDescription }
    }

    private func connectExtension() {
        guard DistributionCapabilities.supportsChromeNativeMessaging else { return }
        do {
            _ = try ChromeNativeHostInstaller.prepareExtension()
            try ChromeNativeHostInstaller.install(extensionID: extensionID)
            extensionID = AppPreferences.chromeExtensionID ?? extensionID
            statusMessage = BrowserCallsCopy.extensionConnected
        } catch { statusMessage = error.localizedDescription }
    }

    private func addDomain() {
        guard let domain = normalizedDomain(newDomain), !customDomains.contains(domain) else { return }
        customDomains.append(domain); customDomains.sort()
        AppPreferences.customCallDomains = customDomains
        newDomain = ""
    }

    private func remove(_ domain: String) {
        customDomains.removeAll { $0 == domain }
        AppPreferences.customCallDomains = customDomains
    }

    private func normalizedDomain(_ value: String) -> String? {
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .split(separator: "/").first.map(String.init)?.lowercased() ?? ""
        guard cleaned.contains("."), !cleaned.contains("*"), !cleaned.contains("@") else { return nil }
        return cleaned
    }
}

/// The two outcomes the status line reports, and the rule that colours it. The
/// line is green only for those two, and everything else — a thrown error's
/// description — stays red, so the sentinel words have to be known in both
/// languages rather than only in English.
enum BrowserCallsCopy {
    static var extensionReady: String {
        PublicUICopy.text("Ready: load the local extension folder in Chrome.",
                          "Listo: carga la carpeta de la extensión local en Chrome.")
    }

    static var extensionConnected: String {
        PublicUICopy.text("Connected: Chrome can now tell Imba-Context when a call starts.",
                          "Conectado: Chrome ya puede avisar a Imba-Context cuando empieza una llamada.")
    }

    /// The English prefixes are kept exactly as they were; the Spanish ones are
    /// the first words of the two messages above.
    static func isSuccessStatus(_ message: String) -> Bool {
        ["Ready", "Connected", "Listo", "Conectado"].contains { message.hasPrefix($0) }
    }
}
