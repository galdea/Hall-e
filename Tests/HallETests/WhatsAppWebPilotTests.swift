import Foundation
import Testing
import GRDB
@testable import HallE

@Suite("HAL-16 · WhatsApp Web Mac pilot")
struct WhatsAppWebPilotTests {
    private let project = Project(
        id: "atlas-1",
        name: "Atlas",
        aliases: [ProjectAlias("Proyecto Atlas", .keyword, .normal)]
    )

    @Test func suggestsChatsByProjectNameAndMembersWithoutAutoLinking() {
        let visible = [
            WhatsAppVisibleChat(chatId: "c-unrelated", title: "Familia", kind: .group, memberNames: ["Prima"]),
            WhatsAppVisibleChat(chatId: "c-member", title: "Dev Sync", kind: .group, memberNames: ["Ana Gomez"]),
            WhatsAppVisibleChat(chatId: "c-both", title: "Atlas Launch", kind: .group,
                                memberNames: ["Ana Gomez"], memberEmails: ["ana@example.test"]),
            WhatsAppVisibleChat(chatId: "c-hidden", title: "Atlas Secret", kind: .group, isVisibleInSession: false),
        ]

        let suggestions = WhatsAppWebPilot.suggestChats(
            from: visible,
            project: project,
            memberNames: ["Ana Gomez"],
            memberEmails: ["ana@example.test"]
        )
        #expect(suggestions.map(\.chat.chatId) == ["c-both", "c-member"])
        #expect(suggestions[0].reasons.count == 2)
        #expect(!suggestions.contains { $0.chat.chatId == "c-hidden" })
    }

    @Test func confirmsLinkOnceReadsOnlyLinkedVisibleSessionAndFiltersWorkFacts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wa-pilot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = WhatsAppLinkStore(file: root.appendingPathComponent("links.json"))
        let chat = WhatsAppVisibleChat(chatId: "c-atlas", title: "Atlas Launch", kind: .group, isVisibleInSession: true)
        let binding = try store.confirmLink(projectId: project.id, scope: "owner-a", chat: chat)
        #expect(try store.binding(projectId: project.id, scope: "owner-a")?.linkedChatId == "c-atlas")
        #expect(try store.binding(projectId: project.id, scope: "owner-b") == nil)

        let otherChat = WhatsAppVisibleChat(chatId: "c-other", title: "Other Chat", kind: .group, isVisibleInSession: true)
        let window = Date(timeIntervalSince1970: 1_800_000_000)..<Date(timeIntervalSince1970: 1_800_003_600)
        #expect(throws: WhatsAppPilotError.chatMismatch) {
            try WhatsAppWebPilot.extractWorkFacts(
                binding: binding,
                visibleChat: otherChat,
                messages: [],
                observedWindow: window,
                sessionState: .active,
                project: project
            )
        }

        let messages = [
            WhatsAppVisibleMessage(id: "m1", observedAt: window.lowerBound.addingTimeInterval(60),
                                   text: "Deploy del repo Atlas queda para el viernes", hasAttachment: false, personal: false, workRelevant: true),
            WhatsAppVisibleMessage(id: "m2", observedAt: window.lowerBound.addingTimeInterval(120),
                                   text: "Cenamos en familia a las 9?", hasAttachment: false, personal: true, workRelevant: false),
            WhatsAppVisibleMessage(id: "m3", observedAt: window.lowerBound.addingTimeInterval(180),
                                   text: "Entrega factura.pdf adjunta", hasAttachment: true, personal: false, workRelevant: false),
            WhatsAppVisibleMessage(id: "m4", observedAt: window.lowerBound.addingTimeInterval(240),
                                   text: "Bearer secret_token_do_not_store deploy", hasAttachment: false, personal: false, workRelevant: true),
        ]

        let synced = try WhatsAppWebPilot.extractWorkFacts(
            binding: binding,
            visibleChat: chat,
            messages: messages,
            observedWindow: window,
            sessionState: .active,
            project: project
        )
        #expect(synced.coverage.partialCoverage == true)
        #expect(synced.coverage.readOnly == true)
        #expect(synced.coverage.scannedVisibleCount == 4)
        #expect(synced.coverage.skippedAttachmentCount == 1)
        #expect(synced.facts.map(\.finding) == [
            "Deploy del repo Atlas queda para el viernes",
            "Entrega factura.pdf adjunta"
        ])
        #expect(synced.facts.allSatisfy { $0.opaqueSourceRef.hasPrefix("wa-ref:") })

        let docs = WhatsAppWebPilot.normalizedDocuments(from: synced)
        #expect(docs.count == 1)
        #expect(docs[0].body.contains("Deploy del repo Atlas"))
        #expect(!docs[0].body.contains("Cenamos en familia"))
        #expect(!docs[0].body.contains("secret_token_do_not_store"))
        #expect(docs[0].metadata["partial_coverage"] == "true")
    }

    @Test func mixedDirectMessagesRequireScopedSearchesOnly() throws {
        let dmChat = WhatsAppVisibleChat(chatId: "dm-ana", title: "Ana", kind: .directMessage, isVisibleInSession: true)
        let binding = WhatsAppChatLinkBinding(
            id: "b1", projectId: project.id, accountScope: "owner-a",
            linkedChatId: dmChat.chatId, chatTitle: dmChat.title,
            chatKind: .directMessage, scopedSearchQuery: nil, confirmedAt: Date()
        )
        let window = Date(timeIntervalSince1970: 1_800_000_000)..<Date(timeIntervalSince1970: 1_800_003_600)
        #expect(throws: WhatsAppPilotError.scopedSearchRequired) {
            try WhatsAppWebPilot.extractWorkFacts(
                binding: binding,
                visibleChat: dmChat,
                messages: [],
                observedWindow: window,
                sessionState: .active,
                project: project,
                scopedSearchQuery: "*"
            )
        }

        let dmMessages = [
            WhatsAppVisibleMessage(id: "d1", observedAt: window.lowerBound,
                                   text: "Sobre Atlas: el sprint cierra mañana", workRelevant: true),
            WhatsAppVisibleMessage(id: "d2", observedAt: window.lowerBound.addingTimeInterval(30),
                                   text: "Deploy de otro cliente distinto", workRelevant: true),
        ]
        let scoped = try WhatsAppWebPilot.extractWorkFacts(
            binding: binding,
            visibleChat: dmChat,
            messages: dmMessages,
            observedWindow: window,
            sessionState: .active,
            project: project,
            scopedSearchQuery: "Atlas"
        )
        #expect(scoped.facts.count == 1)
        #expect(scoped.facts[0].finding.contains("Atlas"))
        #expect(scoped.coverage.scopedQueryTerms == ["atlas"])
    }

    @Test func failureOrRevocationStopsPilotAndRemovesStoredFacts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wa-coord-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let db = try AppDatabase(path: root.appendingPathComponent("db.sqlite").path)
        let store = WhatsAppLinkStore(file: root.appendingPathComponent("links.json"))
        let chat = WhatsAppVisibleChat(chatId: "c-atlas", title: "Atlas Group", kind: .group, isVisibleInSession: true)
        let binding = try store.confirmLink(projectId: project.id, scope: "owner-a", chat: chat)
        let window = Date(timeIntervalSince1970: 1_800_000_000)..<Date(timeIntervalSince1970: 1_800_003_600)

        let synced = try await ProjectSourceImportCoordinator.shared.syncWhatsAppPilot(
            project: project,
            binding: binding,
            visibleChat: chat,
            messages: [
                WhatsAppVisibleMessage(id: "m1", observedAt: window.lowerBound,
                                       text: "Reunión de entrega Atlas confirmada", workRelevant: true),
                WhatsAppVisibleMessage(id: "m2", observedAt: window.lowerBound.addingTimeInterval(10),
                                       text: "Cumpleaños en familia", personal: true),
            ],
            observedWindow: window,
            sessionState: .active,
            scope: "owner-a",
            linkStore: store,
            database: db
        )
        #expect(synced.result.facts.count == 1)
        let storedDocs = try await db.dbQueue.read { try ProjectSourceDocument.fetchAll($0) }
        #expect(storedDocs.count == 1)
        #expect(!storedDocs[0].body.contains("Cumpleaños"))

        // Session expiration stops the pilot cleanly and records stoppedState.
        await #expect(throws: WhatsAppPilotError.pilotStopped(.sessionExpired)) {
            _ = try await ProjectSourceImportCoordinator.shared.syncWhatsAppPilot(
                project: project,
                binding: synced.result.binding,
                visibleChat: chat,
                messages: [],
                observedWindow: window,
                sessionState: .sessionExpired,
                scope: "owner-a",
                linkStore: store,
                database: db
            )
        }
        let stoppedBinding = try #require(try store.binding(projectId: project.id, scope: "owner-a"))
        #expect(!stoppedBinding.isActive)
        #expect(stoppedBinding.stoppedState == .sessionExpired)

        // Revocation removes stored source + documents and blocks any subsequent read.
        try await ProjectSourceImportCoordinator.shared.revokeWhatsAppPilot(
            projectId: project.id,
            scope: "owner-a",
            linkStore: store,
            database: db
        )
        #expect(try await db.dbQueue.read { try ProjectSourceRecord.fetchAll($0) }.isEmpty)
        #expect(try await db.dbQueue.read { try ProjectSourceDocument.fetchAll($0) }.isEmpty)
        let revokedBinding = try #require(try store.binding(projectId: project.id, scope: "owner-a"))
        #expect(revokedBinding.revokedAt != nil)
        #expect(throws: WhatsAppPilotError.pilotStopped(.revoked)) {
            _ = try WhatsAppWebPilot.extractWorkFacts(
                binding: revokedBinding,
                visibleChat: chat,
                messages: [],
                observedWindow: window,
                sessionState: .active,
                project: project
            )
        }
    }
}
