import Foundation
import Testing
@testable import HallE

struct WorkspaceToolbarTests {
    @Test func syncOpensOnlyForDecisions() {
        for status in [ProjectSyncStatus.off, .synced(nil), .synced(Date()), .pending(2)] {
            #expect(!status.needsDecision)
        }
        #expect(ProjectSyncStatus.needsReconciliation.needsDecision)
        #expect(ProjectSyncStatus.needsAttention(1).needsDecision)
    }
}
