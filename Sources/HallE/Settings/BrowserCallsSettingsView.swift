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
                         detail: PublicUICopy.text("Best-effort prompt when Zoom uses the microphone",
                                                   "Aviso sin garantía cuando Zoom usa el micrófono"))
            sourceToggle(PublicUICopy.text("WhatsApp desktop calls", "Llamadas de WhatsApp de escritorio"), source: "whatsapp",
                         detail: PublicUICopy.text("Best-effort prompt when WhatsApp uses the microphone",
                                                   "Aviso sin garantía cuando WhatsApp usa el micrófono"))
            Text(PublicUICopy.text("Every detected call asks before recording. A detection never records automatically, and browser messages never contain page content or audio.",
                                   "Cada llamada detectada pregunta antes de grabar. Una detección nunca graba automáticamente, y los mensajes del navegador nunca contienen el contenido de la página ni audio."))
                .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(PublicUICopy.text("Browser and desktop-call detection are unavailable in the Mac App Store edition. Recordings capture microphone input only; direct downloads retain the optional call integrations.",
                                       "La detección de llamadas del navegador y de escritorio no está disponible en la edición de la Mac App Store. Las grabaciones capturan solo la entrada del micrófono; las descargas directas conservan las integraciones de llamadas opcionales."))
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
            Text(PublicUICopy.text("1. In Chrome, open chrome://extensions and enable Developer mode. 2. Choose Load unpacked and select the folder above. 3. Copy the extension ID Chrome shows, paste it below, then connect it to Hall-e.",
                                   "1. En Chrome, abre chrome://extensions y activa el modo de desarrollador. 2. Elige Cargar descomprimida y selecciona la carpeta de arriba. 3. Copia el ID de extensión que muestra Chrome, pégalo abajo y conéctalo a Hall-e."))
                .font(.caption).foregroundStyle(.secondary)
            TextField(PublicUICopy.text("Chrome extension ID", "ID de la extensión de Chrome"), text: $extensionID)
                .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
            HStack {
                Button(PublicUICopy.text("Connect extension", "Conectar la extensión")) { connectExtension() }
                    .disabled(extensionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if FileManager.default.fileExists(atPath: ChromeNativeHostInstaller.chromeManifestURL.path) {
                    Text(PublicUICopy.text("Native host installed", "Host nativo instalado")).font(.caption).foregroundStyle(.green)
                }
            }
            Text(PublicUICopy.text("The native host accepts messages only from this exact extension ID and queues them locally for Hall-e. It has no network access and never receives audio.",
                                   "El host nativo acepta mensajes solo de este ID de extensión exacto y los pone en cola localmente para Hall-e. No tiene acceso a la red y nunca recibe audio."))
                .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(PublicUICopy.text("Chrome extension and native messaging setup are available in the standard direct-download edition.",
                                       "La extensión de Chrome y la configuración de mensajería nativa están disponibles en la edición estándar de descarga directa."))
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
        Section(PublicUICopy.text("Permission health", "Estado de los permisos")) {
            permissionRow(PublicUICopy.text("Microphone", "Micrófono"), granted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                          detail: PublicUICopy.text("Required for every recording", "Necesario para cada grabación"))
            if DistributionCapabilities.supportsSystemAudioCapture {
            HStack {
                Image(systemName: "questionmark.circle.fill").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(PublicUICopy.text("System audio", "Audio del sistema"))
                    Text(PublicUICopy.text("macOS asks when Chrome, Zoom, or WhatsApp audio capture first starts",
                                           "macOS pregunta la primera vez que empieza la captura de audio de Chrome, Zoom o WhatsApp")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(PublicUICopy.text("If app-audio capture is denied or unavailable, Hall-e keeps recording your microphone and marks that limitation on the session.",
                                   "Si la captura de audio de las apps se deniega o no está disponible, Hall-e sigue grabando tu micrófono y marca esa limitación en la sesión."))
                .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(PublicUICopy.text("This edition records microphone audio only. Per-app system audio capture has not been validated for App Sandbox.",
                                       "Esta edición graba solo el audio del micrófono. La captura de audio del sistema por app no se ha validado para App Sandbox."))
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
        PublicUICopy.text("Connected: Chrome can now send local call signals to Hall-e.",
                          "Conectado: Chrome ya puede enviar señales locales de llamadas a Hall-e.")
    }

    /// The English prefixes are kept exactly as they were; the Spanish ones are
    /// the first words of the two messages above.
    static func isSuccessStatus(_ message: String) -> Bool {
        ["Ready", "Connected", "Listo", "Conectado"].contains { message.hasPrefix($0) }
    }
}
