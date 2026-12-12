import Foundation
import Testing
@testable import HallE

@Suite("Explicit project creation invitations", .serialized)
struct ProjectCreationInviteTests {
    @MainActor private func makeDraft() -> ProjectCreationInviteDraft {
        ProjectCreationInviteDraft(scope: String(repeating: "a", count: 64), ownerUserID: "owner",
            project: Project(id: "atlas-new", name: "Atlas", aliases: []),
            accountProjectID: UUID().uuidString.lowercased(), peopleIDs: [], mailPeople: [], repositories: [],
            recipients: ["alex@example.test", "mara@example.test", "sam@example.test"].map { .init(email: $0) })
    }
    private func tempStore() throws -> (ProjectCreationInviteStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("invite-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (ProjectCreationInviteStore(root: dir), dir)
    }
    private func response(_ draft: ProjectCreationInviteDraft, _ email: String) -> SharedProjectInvitationResponse {
        .init(ok: true, invitationId: UUID().uuidString, token: "synthetic-only", ownerUserId: "owner",
              projectId: draft.accountProjectID, targetEmail: email, role: .member, historicalScope: .fromJoin,
              historyCutoffAt: nil, explicitItemIds: [], requiresApproval: false, expiresAt: 4_102_444_800_000)
    }
    private func record(_ draft: ProjectCreationInviteDraft) -> AccountProjectRecord {
        .init(id: draft.accountProjectID, name: draft.project.name, revision: 1, deleted: false, archived: false)
    }

    @Test @MainActor func offlineBeforeRegistryKeepsDraftAndExplicitRetrySendsOnlyThatProject() async throws {
        let (store, dir) = try tempStore(); defer { try? FileManager.default.removeItem(at: dir) }
        let draft = makeDraft(); try store.create(draft)
        var offline = true; var written: [String] = []; var sent: [String] = []; var local = 0
        let workflow = ProjectCreationInviteWorkflow(store: store, isCurrent: { true }, ensureRegistry: { d in
            written.append(d.accountProjectID)
            if offline { throw URLError(.notConnectedToInternet) }
            return record(d)
        }, saveLocal: { _, _ in local += 1 }, verifyRegistry: { _, _ in }, recipientAlreadyPresent: { _, _ in false },
           invite: { d, e in sent.append(e); return response(d, e) })
        do { _ = try await workflow.run(draft); Issue.record("offline must fail") } catch {}
        let parkedValue = try store.load(scope: draft.scope)
        let parked = try #require(parkedValue)
        #expect(parked.registryAttempted && parked.record == nil)
        #expect(sent.isEmpty && local == 0)
        offline = false
        let completed = try await workflow.run(parked)
        #expect(completed.isComplete && local == 1)
        #expect(written == [draft.accountProjectID, draft.accountProjectID])
        #expect(sent == draft.recipients.map(\.email))
        #expect(try store.load(scope: draft.scope) == nil)
    }

    @Test @MainActor func partialUnknownNeverRepeatsButUnsentRecipientsCanBeRetried() async throws {
        let (store, dir) = try tempStore(); defer { try? FileManager.default.removeItem(at: dir) }
        let draft = makeDraft(); try store.create(draft)
        var calls: [String] = []; var failSecond = true; var local = 0
        let workflow = ProjectCreationInviteWorkflow(store: store, isCurrent: { true }, ensureRegistry: { record($0) },
            saveLocal: { _, _ in local += 1 }, verifyRegistry: { _, _ in }, recipientAlreadyPresent: { _, _ in false },
            invite: { d, e in
                calls.append(e)
                if e == "mara@example.test" && failSecond { failSecond = false; throw URLError(.networkConnectionLost) }
                return response(d, e)
            })
        do { _ = try await workflow.run(draft); Issue.record("lost response must stop") } catch {}
        let parkedValue = try store.load(scope: draft.scope)
        let parked = try #require(parkedValue)
        #expect(parked.recipients.map(\.delivery) == [.confirmed, .sending, .pending])
        let resumed = try await workflow.run(parked)
        #expect(resumed.recipients.map(\.delivery) == [.confirmed, .sending, .confirmed])
        #expect(resumed.needsReview.map(\.email) == ["mara@example.test"])
        #expect(calls == ["alex@example.test", "mara@example.test", "sam@example.test"])
        #expect(local == 1)
        #expect(try store.load(scope: draft.scope) != nil)
    }

    @Test @MainActor func accountSwitchStopsBeforeNextRecipientAndKeepsUnknown() async throws {
        let (store, dir) = try tempStore(); defer { try? FileManager.default.removeItem(at: dir) }
        let draft = makeDraft(); try store.create(draft)
        var current = true; var calls = 0
        let workflow = ProjectCreationInviteWorkflow(store: store, isCurrent: { current }, ensureRegistry: { record($0) },
            saveLocal: { _, _ in }, verifyRegistry: { _, _ in }, recipientAlreadyPresent: { _, _ in false },
            invite: { d, e in calls += 1; current = false; return response(d, e) })
        do { _ = try await workflow.run(draft); Issue.record("account change must stop") } catch {}
        #expect(calls == 1)
        #expect(try store.load(scope: draft.scope)?.recipients.map(\.delivery) == [.sending, .pending, .pending])
        do { _ = try await workflow.run(draft); Issue.record("stale account must fail") } catch {}
        #expect(calls == 1)
    }

    @Test @MainActor func wrongOwnerReceiptStaysUncertainAndNeverStartsAnotherRecipient() async throws {
        let (store, dir) = try tempStore(); defer { try? FileManager.default.removeItem(at: dir) }
        let draft = makeDraft(); try store.create(draft)
        var calls = 0
        let workflow = ProjectCreationInviteWorkflow(store: store, isCurrent: { true }, ensureRegistry: { record($0) },
            saveLocal: { _, _ in }, verifyRegistry: { _, _ in }, recipientAlreadyPresent: { _, _ in false },
            invite: { d, e in
                calls += 1
                var reply = response(d, e); reply.ownerUserId = "different-owner"; return reply
            })
        do { _ = try await workflow.run(draft); Issue.record("wrong owner must fail") } catch {}
        #expect(calls == 1)
        #expect(try store.load(scope: draft.scope)?.recipients.map(\.delivery) == [.sending, .pending, .pending])
    }

    @Test @MainActor func changedRegistryRevisionBlocksAResumedBatch() async throws {
        let (store, dir) = try tempStore(); defer { try? FileManager.default.removeItem(at: dir) }
        let draft = makeDraft(); try store.create(draft)
        var revision = 1; var sent: [String] = []
        let workflow = ProjectCreationInviteWorkflow(store: store, isCurrent: { true }, ensureRegistry: { record($0) },
            saveLocal: { _, _ in }, verifyRegistry: { draft, original in
                var current = record(draft); current.revision = revision
                guard draft.matchesRegistry(current, original: original) else { throw ProjectCreationInviteError.registryMismatch }
            }, recipientAlreadyPresent: { _, _ in false }, invite: { d, e in
                sent.append(e)
                if sent.count == 2 { throw URLError(.networkConnectionLost) }
                return response(d, e)
            })
        do { _ = try await workflow.run(draft); Issue.record("lost response must stop") } catch {}
        let parkedValue = try store.load(scope: draft.scope)
        let parked = try #require(parkedValue)
        revision = 3 // A rename and later rename back have the same name, but a newer revision.
        do { _ = try await workflow.run(parked); Issue.record("changed revision must stop") } catch {}
        #expect(sent == ["alex@example.test", "mara@example.test"])
        #expect(try store.load(scope: draft.scope)?.recipients.map(\.delivery) == [.confirmed, .sending, .pending])
    }

    @Test @MainActor func inactiveInvitationConflictRequiresReviewInsteadOfRetry() async throws {
        let (store, dir) = try tempStore(); defer { try? FileManager.default.removeItem(at: dir) }
        let draft = makeDraft(); try store.create(draft)
        var calls = 0
        let workflow = ProjectCreationInviteWorkflow(store: store, isCurrent: { true }, ensureRegistry: { record($0) },
            saveLocal: { _, _ in }, verifyRegistry: { _, _ in }, recipientAlreadyPresent: { _, _ in false },
            invite: { d, e in
                calls += 1
                if calls == 1 { throw ProjectContextClientError.apiError(status: 409, code: "invitation_no_longer_active") }
                return response(d, e)
            })
        do { _ = try await workflow.run(draft); Issue.record("inactive invite must stop") } catch {}
        let parkedValue = try store.load(scope: draft.scope)
        let parked = try #require(parkedValue)
        #expect(parked.recipients.map(\.delivery) == [.review, .pending, .pending])
        let resumed = try await workflow.run(parked)
        #expect(resumed.recipients.map(\.delivery) == [.review, .confirmed, .confirmed])
        #expect(calls == 3)
    }

    @Test @MainActor func existingRecipientIsReviewedAndDefiniteRejectionCanBeRetried() async throws {
        let (store, dir) = try tempStore(); defer { try? FileManager.default.removeItem(at: dir) }
        let draft = makeDraft(); try store.create(draft)
        var calls: [String] = []; var reject = true
        let workflow = ProjectCreationInviteWorkflow(store: store, isCurrent: { true }, ensureRegistry: { record($0) },
            saveLocal: { _, _ in }, verifyRegistry: { _, _ in },
            recipientAlreadyPresent: { _, email in email == "alex@example.test" },
            invite: { d, e in
                calls.append(e)
                if reject { reject = false; throw ProjectContextClientError.apiError(status: 429, code: "busy") }
                return response(d, e)
            })
        do { _ = try await workflow.run(draft); Issue.record("rejection must stop") } catch {}
        let parkedValue = try store.load(scope: draft.scope)
        let parked = try #require(parkedValue)
        #expect(parked.recipients.map(\.delivery) == [.review, .rejected, .pending])
        let resumed = try await workflow.run(parked)
        #expect(resumed.recipients.map(\.delivery) == [.review, .confirmed, .confirmed])
        #expect(calls == ["mara@example.test", "mara@example.test", "sam@example.test"])
    }

    @Test func addressesAreExplicitDeduplicatedAndRejectInvalidOrOwner() throws {
        #expect(try ProjectCreationInviteDraft.addresses([" Alex@Example.Test ", "alex@example.test"], owner: "owner@example.test") == ["alex@example.test"])
        #expect(throws: ProjectCreationInviteError.self) { try ProjectCreationInviteDraft.addresses(["bad"], owner: nil) }
        #expect(throws: ProjectCreationInviteError.self) { try ProjectCreationInviteDraft.addresses(["owner@example.test"], owner: "OWNER@example.test") }
    }

    @Test func selectedLocalPersonWithOneAddressNeedsNoSecondSelection() {
        let people = [Person(id: "one", name: "One", emails: ["One@example.test"]),
                      Person(id: "many", name: "Many", emails: ["a@example.test", "b@example.test"]),
                      Person(id: "none", name: "None", emails: ["not-an-email"]),
                      Person(id: "hidden", name: "Hidden", emails: ["hidden@example.test"])]
        let chosen = ProjectCreationInviteDraft.selectedLocalEmails(people, selectedPeople: ["one", "many", "none"],
                                                                      chosenEmails: ["b@example.test"])
        #expect(chosen == ["one@example.test", "b@example.test"])
        #expect(ProjectCreationInviteDraft.selectedLocalEmails(people, selectedPeople: ["many"], chosenEmails: []).isEmpty)
    }

    @Test func oldServiceDoesNotAdvertiseInvitationRetrySafety() throws {
        let old = try JSONDecoder().decode(AccountFeatures.self, from: Data(#"{"sharedProjects":true}"#.utf8))
        let supported = try JSONDecoder().decode(AccountFeatures.self, from: Data(#"{"idempotentInvitations":true}"#.utf8))
        #expect(!old.idempotentInvitations)
        #expect(supported.idempotentInvitations)
    }
}
