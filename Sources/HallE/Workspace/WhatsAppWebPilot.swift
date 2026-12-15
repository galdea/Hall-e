import CryptoKit
import Foundation

enum WhatsAppChatKind: String, Codable, Equatable, Sendable {
    case group
    case directMessage = "dm"
}

enum WhatsAppSessionState: String, Codable, Equatable, Sendable {
    case active
    case sessionExpired = "session_expired"
    case domChanged = "dom_changed"
    case revoked
    case disabled
}

/// Ephemeral metadata for a visible WhatsApp Web chat in the current browser session.
struct WhatsAppVisibleChat: Identifiable, Codable, Equatable, Sendable {
    var chatId: String
    var title: String
    var kind: WhatsAppChatKind
    var memberNames: [String] = []
    var memberEmails: [String] = []
    var isVisibleInSession: Bool = true
    var hasAttachments: Bool = false

    var id: String { chatId }
}

/// Ephemeral visible message inspected in memory only. Never persisted raw.
struct WhatsAppVisibleMessage: Equatable, Sendable {
    var id: String
    var observedAt: Date
    var text: String
    var hasAttachment: Bool = false
    var personal: Bool = false
    var workRelevant: Bool = false
}

struct WhatsAppChatSuggestion: Identifiable, Equatable, Sendable {
    var chat: WhatsAppVisibleChat
    var score: Int
    var reasons: [String]

    var id: String { chat.chatId }
}

struct WhatsAppPilotCoverage: Codable, Equatable, Sendable {
    var observedFrom: Date
    var observedTo: Date
    var partialCoverage: Bool
    var readOnly: Bool
    var sessionState: WhatsAppSessionState
    var scannedVisibleCount: Int
    var storedFactCount: Int
    var skippedPersonalOrPrivateCount: Int
    var skippedAttachmentCount: Int
    var scopedQueryTerms: [String]?

    func coverageSummary(locale: Locale = .current) -> String {
        let range = CalendarFormat.dateTimeRange(observedFrom, observedTo, locale: locale)
        let scopeNote: String
        if let terms = scopedQueryTerms, !terms.isEmpty {
            let joined = terms.joined(separator: ", ")
            scopeNote = PublicUICopy.text(" · Scoped search: \(joined)", " · Búsqueda acotada: \(joined)")
        } else {
            scopeNote = ""
        }
        return PublicUICopy.text(
            "Visible session only (partial coverage) · \(range) · \(storedFactCount) work facts\(scopeNote)",
            "Solo sesión visible (cobertura parcial) · \(range) · \(storedFactCount) hechos de trabajo\(scopeNote)"
        )
    }

    @MainActor var coverageSummary: String {
        coverageSummary(locale: AppLanguageStore.shared.locale)
    }
}

/// Explicit opt-in binding for one visible WhatsApp Web chat per project and account scope.
struct WhatsAppChatLinkBinding: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var projectId: String
    var accountScope: String
    var linkedChatId: String
    var chatTitle: String
    var chatKind: WhatsAppChatKind
    var scopedSearchQuery: String?
    var confirmedAt: Date
    var revokedAt: Date? = nil
    var stoppedState: WhatsAppSessionState? = nil
    var lastCoverage: WhatsAppPilotCoverage? = nil
    var lastError: String? = nil

    var isActive: Bool {
        revokedAt == nil && (stoppedState == nil || stoppedState == .active)
    }
}

struct WhatsAppWorkFact: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var finding: String
    var observedAt: Date
    var opaqueSourceRef: String
    var dedupFingerprint: String
    var chatId: String
    var chatTitle: String
    var scopedQuery: String?
}

struct WhatsAppPilotSyncResult: Equatable, Sendable {
    var binding: WhatsAppChatLinkBinding
    var facts: [WhatsAppWorkFact]
    var coverage: WhatsAppPilotCoverage
}

enum WhatsAppPilotError: LocalizedError, Equatable {
    case notLinked
    case chatMismatch
    case chatNotVisible
    case scopedSearchRequired
    case pilotStopped(WhatsAppSessionState)
    case serviceDisabled(String?)

    var errorDescription: String? {
        switch self {
        case .notLinked:
            PublicUICopy.text("Confirm a WhatsApp Web chat link for this project first.",
                              "Confirma primero el vínculo a un chat de WhatsApp Web para este proyecto.")
        case .chatMismatch:
            PublicUICopy.text("Stopped: WhatsApp Web tried to read a chat that is not linked to this project.",
                              "Detenido: WhatsApp Web intentó leer un chat que no está vinculado a este proyecto.")
        case .chatNotVisible:
            PublicUICopy.text("Open the linked chat in the visible WhatsApp Web session to read work facts.",
                              "Abre el chat vinculado en la sesión visible de WhatsApp Web para leer hechos de trabajo.")
        case .scopedSearchRequired:
            PublicUICopy.text("Mixed 1:1 DMs require a project-scoped search term (at least 3 characters).",
                              "Los mensajes directos mixtos requieren un término de búsqueda del proyecto (al menos 3 caracteres).")
        case .pilotStopped(let state):
            switch state {
            case .sessionExpired:
                PublicUICopy.text("WhatsApp Web session expired. The pilot stopped; sign in again and re-run manually.",
                                  "La sesión de WhatsApp Web venció. El piloto se detuvo; inicia sesión de nuevo y reintenta manualmente.")
            case .domChanged:
                PublicUICopy.text("WhatsApp Web layout changed. The pilot stopped safely without reading unverified content.",
                                  "Cambió la vista de WhatsApp Web. El piloto se detuvo de forma segura sin leer contenido sin verificar.")
            case .revoked:
                PublicUICopy.text("WhatsApp Web link was revoked. Confirm a new link to resume.",
                                  "Se revocó el vínculo de WhatsApp Web. Confirma un vínculo nuevo para continuar.")
            case .disabled:
                PublicUICopy.text("WhatsApp Web pilot is disabled on this account.",
                                  "El piloto de WhatsApp Web está desactivado en esta cuenta.")
            case .active:
                PublicUICopy.text("WhatsApp Web pilot stopped.", "El piloto de WhatsApp Web se detuvo.")
            }
        case .serviceDisabled:
            PublicUICopy.text("WhatsApp Web pilot is disabled on this account service.",
                              "El piloto de WhatsApp Web está desactivado en este servicio de cuenta.")
        }
    }
}

enum WhatsAppWebPilot {
    private static let personalTerms = [
        "cena", "almuerzo", "cumpleaños", "familia", "médico", "medico",
        "cuenta personal", "banco", "dinner", "lunch", "birthday",
        "family", "doctor", "bank", "personal account"
    ]

    private static let workTerms = [
        "deploy", "entrega", "reunión", "reunion", "contrato", "repo",
        "sprint", "cliente", "proyecto", "github", "pr", "deadline",
        "release", "meeting", "deliverable", "invoice", "factura", "presupuesto"
    ]

    /// Suggests visible chats by matching project name/aliases and project members.
    /// Never auto-links or reads message history.
    static func suggestChats(
        from visibleChats: [WhatsAppVisibleChat],
        project: Project,
        memberNames: [String] = [],
        memberEmails: [String] = []
    ) -> [WhatsAppChatSuggestion] {
        let projectTerms = Self.terms(from: [project.name] + project.aliases.map(\.text))
        let normalizedMembers = Set(memberNames.map(Self.normalize).filter { $0.count >= 3 })
        let normalizedEmails = Set(memberEmails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })

        var results: [WhatsAppChatSuggestion] = []
        for chat in visibleChats where chat.isVisibleInSession {
            var score = 0
            var reasons: [String] = []
            let chatTitleTerms = Self.terms(from: [chat.title])
            if !projectTerms.isEmpty, ProjectSetupMatching.matches(projectTerms, chatTitleTerms) {
                score += 4
                reasons.append(PublicUICopy.text("Matches project name", "Coincide con el nombre del proyecto"))
            }

            let chatMemberMatches = chat.memberNames.filter { raw in
                let norm = Self.normalize(raw)
                return normalizedMembers.contains { norm.contains($0) || $0.contains(norm) }
            }
            let chatEmailMatches = chat.memberEmails.filter {
                normalizedEmails.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
            let memberMatchCount = Set(chatMemberMatches + chatEmailMatches).count
            if memberMatchCount > 0 {
                score += memberMatchCount * 2
                reasons.append(
                    memberMatchCount == 1
                        ? PublicUICopy.text("1 project member", "1 miembro del proyecto")
                        : PublicUICopy.text("\(memberMatchCount) project members", "\(memberMatchCount) miembros del proyecto")
                )
            }

            if score > 0 {
                results.append(WhatsAppChatSuggestion(chat: chat, score: score, reasons: reasons))
            }
        }

        return results.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.chat.title.localizedCaseInsensitiveCompare($1.chat.title) == .orderedAscending
        }
    }

    /// Resolves safe project-scoped search terms required for mixed 1:1 DMs.
    static func scopedTerms(query: String?, project: Project) -> [String] {
        let raw = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let candidate: String
        if !raw.isEmpty {
            candidate = raw
        } else {
            candidate = ([project.name] + project.aliases.map(\.text)).joined(separator: " ")
        }
        guard !candidate.contains("*"), !candidate.contains("?") else { return [] }
        return Array(Self.terms(from: [candidate])).sorted()
    }

    /// Reads ONLY the explicitly linked visible chat session and extracts sanitized work facts.
    /// Never persists raw chat transcripts, attachments, or private messages.
    static func extractWorkFacts(
        binding: WhatsAppChatLinkBinding,
        visibleChat: WhatsAppVisibleChat,
        messages: [WhatsAppVisibleMessage],
        observedWindow: Range<Date>,
        sessionState: WhatsAppSessionState,
        project: Project,
        scopedSearchQuery: String? = nil
    ) throws -> WhatsAppPilotSyncResult {
        guard binding.revokedAt == nil else {
            throw WhatsAppPilotError.pilotStopped(.revoked)
        }
        if let stopped = binding.stoppedState, stopped != .active {
            throw WhatsAppPilotError.pilotStopped(stopped)
        }
        guard sessionState == .active else {
            throw WhatsAppPilotError.pilotStopped(sessionState)
        }
        guard visibleChat.chatId == binding.linkedChatId else {
            throw WhatsAppPilotError.chatMismatch
        }
        guard visibleChat.isVisibleInSession else {
            throw WhatsAppPilotError.chatNotVisible
        }

        let effectiveQuery = scopedSearchQuery ?? binding.scopedSearchQuery
        var dmTerms: [String]? = nil
        if binding.chatKind == .directMessage {
            let terms = Self.scopedTerms(query: effectiveQuery, project: project)
            guard !terms.isEmpty else { throw WhatsAppPilotError.scopedSearchRequired }
            dmTerms = terms
        }

        var facts: [WhatsAppWorkFact] = []
        var seenFingerprints = Set<String>()
        var skippedPersonal = 0
        var skippedAttachments = 0

        for msg in messages {
            if msg.hasAttachment {
                skippedAttachments += 1
            }
            let sanitized = Self.sanitizeText(msg.text)
            guard !sanitized.isEmpty else { continue }

            // Mixed DMs are strictly restricted to project-scoped search matches.
            if let dmTerms {
                let messageTerms = Self.terms(from: [sanitized])
                guard ProjectSetupMatching.matches(Set(dmTerms), messageTerms) else {
                    skippedPersonal += 1
                    continue
                }
            }

            if msg.personal || Self.looksPersonalOrSecret(sanitized) {
                skippedPersonal += 1
                continue
            }

            guard msg.workRelevant || Self.hasWorkSignal(sanitized) else {
                skippedPersonal += 1
                continue
            }

            let sourceRef = "wa-ref:" + Self.sha256Hex(msg.id.isEmpty ? sanitized : msg.id).prefix(12)
            let observedISO = AccountMeeting.timestamp(msg.observedAt)
            let fingerprint = String(Self.sha256Hex("\(observedISO)|\(sanitized)").prefix(24))
            guard seenFingerprints.insert(fingerprint).inserted else { continue }

            facts.append(WhatsAppWorkFact(
                id: fingerprint,
                finding: sanitized,
                observedAt: msg.observedAt,
                opaqueSourceRef: String(sourceRef),
                dedupFingerprint: fingerprint,
                chatId: binding.linkedChatId,
                chatTitle: binding.chatTitle,
                scopedQuery: dmTerms?.joined(separator: " ")
            ))
        }

        let coverage = WhatsAppPilotCoverage(
            observedFrom: observedWindow.lowerBound,
            observedTo: observedWindow.upperBound,
            partialCoverage: true,
            readOnly: true,
            sessionState: .active,
            scannedVisibleCount: messages.count,
            storedFactCount: facts.count,
            skippedPersonalOrPrivateCount: skippedPersonal,
            skippedAttachmentCount: skippedAttachments,
            scopedQueryTerms: dmTerms
        )
        var updatedBinding = binding
        updatedBinding.scopedSearchQuery = dmTerms?.joined(separator: " ") ?? binding.scopedSearchQuery
        updatedBinding.lastCoverage = coverage
        updatedBinding.lastError = nil
        updatedBinding.stoppedState = .active
        return WhatsAppPilotSyncResult(binding: updatedBinding, facts: facts, coverage: coverage)
    }

    static func normalizedDocuments(from result: WhatsAppPilotSyncResult, locale: Locale = .current) -> [NormalizedProjectDocument] {
        var lines = [
            "WhatsApp Web pilot · \(result.binding.chatTitle)",
            result.coverage.coverageSummary(locale: locale),
            "",
        ]
        if result.facts.isEmpty {
            lines.append("_No work facts matched in the visible session window._")
        } else {
            for fact in result.facts.sorted(by: { $0.observedAt < $1.observedAt }) {
                let ts = AccountMeeting.timestamp(fact.observedAt)
                lines.append("- [\(ts)] (\(fact.opaqueSourceRef)) \(fact.finding)")
            }
        }
        return [
            NormalizedProjectDocument(
                externalId: "wa-pilot:\(result.binding.linkedChatId)",
                title: "WhatsApp Web · \(result.binding.chatTitle)",
                author: "WhatsApp Web (read-only pilot)",
                occurredAt: result.coverage.observedTo,
                body: lines.joined(separator: "\n"),
                metadata: [
                    "source": "whatsapp_web_pilot",
                    "binding_id": result.binding.id,
                    "chat_id": result.binding.linkedChatId,
                    "partial_coverage": "true",
                    "read_only": "true",
                    "observed_from": AccountMeeting.timestamp(result.coverage.observedFrom),
                    "observed_to": AccountMeeting.timestamp(result.coverage.observedTo),
                    "fact_count": String(result.facts.count),
                ]
            )
        ]
    }

    static func sanitizeText(_ raw: String, limit: Int = 500) -> String {
        let filteredScalars = raw.unicodeScalars.filter {
            $0 == "\t" || $0 == "\n" || !($0.properties.generalCategory == .control || $0.properties.generalCategory == .format)
        }
        let collapsed = String(String.UnicodeScalarView(filteredScalars))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(limit))
    }

    private static func looksPersonalOrSecret(_ text: String) -> Bool {
        let lower = normalize(text)
        if personalTerms.contains(where: { lower.range(of: "\\b" + NSRegularExpression.escapedPattern(for: normalize($0)) + "\\b", options: .regularExpression) != nil }) {
            return true
        }
        if lower.contains("-----begin ") || lower.contains("bearer ") || lower.contains("halle_at_") {
            return true
        }
        return false
    }

    private static func hasWorkSignal(_ text: String) -> Bool {
        let lower = normalize(text)
        return workTerms.contains(where: {
            lower.range(of: "\\b" + NSRegularExpression.escapedPattern(for: normalize($0)) + "\\b", options: .regularExpression) != nil
        })
    }

    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func terms(from values: [String]) -> Set<String> {
        let joined = values.map(normalize).joined(separator: " ")
        return Set(joined.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 3 })
    }

    private static func sha256Hex(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Persists explicit opt-in WhatsApp chat bindings (never raw chat messages or attachments).
struct WhatsAppLinkStore {
    var file: URL = AppPaths.appSupport.appendingPathComponent("whatsapp-pilot-links.json")
    private static let lock = NSLock()

    func binding(projectId: String, scope: String) throws -> WhatsAppChatLinkBinding? {
        try Self.lock.withLock {
            try read().first { $0.projectId == projectId && $0.accountScope == scope }
        }
    }

    @discardableResult
    func confirmLink(
        projectId: String,
        scope: String,
        chat: WhatsAppVisibleChat,
        scopedSearchQuery: String? = nil,
        now: Date = Date()
    ) throws -> WhatsAppChatLinkBinding {
        try Self.lock.withLock {
            var rows = try read()
            rows.removeAll { $0.projectId == projectId && $0.accountScope == scope }
            let binding = WhatsAppChatLinkBinding(
                id: "wa-" + UUID().uuidString.lowercased(),
                projectId: projectId,
                accountScope: scope,
                linkedChatId: chat.chatId,
                chatTitle: WhatsAppWebPilot.sanitizeText(chat.title, limit: 120),
                chatKind: chat.kind,
                scopedSearchQuery: scopedSearchQuery?.trimmingCharacters(in: .whitespacesAndNewlines),
                confirmedAt: now
            )
            rows.append(binding)
            try write(rows)
            return binding
        }
    }

    func update(_ binding: WhatsAppChatLinkBinding) throws {
        try Self.lock.withLock {
            var rows = try read()
            if let idx = rows.firstIndex(where: { $0.projectId == binding.projectId && $0.accountScope == binding.accountScope }) {
                rows[idx] = binding
            } else {
                rows.append(binding)
            }
            try write(rows)
        }
    }

    @discardableResult
    func stop(projectId: String, scope: String, state: WhatsAppSessionState, error: String?, now: Date = Date()) throws -> WhatsAppChatLinkBinding? {
        try Self.lock.withLock {
            var rows = try read()
            guard let idx = rows.firstIndex(where: { $0.projectId == projectId && $0.accountScope == scope }) else { return nil }
            rows[idx].stoppedState = state
            rows[idx].lastError = error
            if state == .revoked {
                rows[idx].revokedAt = now
            }
            let updated = rows[idx]
            try write(rows)
            return updated
        }
    }

    @discardableResult
    func revoke(projectId: String, scope: String, now: Date = Date()) throws -> WhatsAppChatLinkBinding? {
        try stop(projectId: projectId, scope: scope, state: .revoked,
                 error: WhatsAppPilotError.pilotStopped(.revoked).localizedDescription, now: now)
    }

    func remove(projectId: String, scope: String) throws {
        try Self.lock.withLock {
            var rows = try read()
            rows.removeAll { $0.projectId == projectId && $0.accountScope == scope }
            try write(rows)
        }
    }

    private func read() throws -> [WhatsAppChatLinkBinding] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([WhatsAppChatLinkBinding].self, from: Data(contentsOf: file))
    }

    private func write(_ rows: [WhatsAppChatLinkBinding]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(rows).write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
