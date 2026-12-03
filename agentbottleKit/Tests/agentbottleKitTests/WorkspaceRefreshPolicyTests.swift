import Foundation
import Testing
@testable import AgentBottleContracts

@Suite struct WorkspaceRefreshPolicyTests {
    @Test func reconciliationPreservesActiveValuesAndExistingOrder() {
        let activeID = UUID()
        let inactiveID = UUID()
        let active = makeWorkspace(id: activeID, name: "Active", state: .installing)
        let inactive = makeWorkspace(id: inactiveID, name: "Before", state: .stopped)
        let refreshedInactive = makeWorkspace(id: inactiveID, name: "After", state: .running)

        let reconciled = WorkspaceRefreshPolicy.reconcile(
            current: [active, inactive],
            persisted: [refreshedInactive],
            activeWorkspaceIDs: [activeID]
        )

        #expect(reconciled == [active, refreshedInactive])
    }

    @Test func reconciliationRemovesMissingInactiveAndAddsNewWorkspacesDeterministically() {
        let retained = makeWorkspace(name: "Retained")
        let removed = makeWorkspace(name: "Removed")
        let later = makeWorkspace(
            name: "Later",
            createdAt: Date(timeIntervalSinceReferenceDate: 20)
        )
        let earlier = makeWorkspace(
            name: "Earlier",
            createdAt: Date(timeIntervalSinceReferenceDate: 10)
        )

        let reconciled = WorkspaceRefreshPolicy.reconcile(
            current: [retained, removed],
            persisted: [retained, later, earlier],
            activeWorkspaceIDs: []
        )

        #expect(reconciled.map(\.name) == ["Retained", "Earlier", "Later"])
    }

    private func makeWorkspace(
        id: UUID = UUID(),
        name: String = "Workspace",
        state: Workspace.WorkspaceState = .stopped,
        createdAt: Date = Date()
    ) -> Workspace {
        Workspace(
            id: id,
            name: name,
            state: state,
            recipeID: "opencode",
            projectPath: URL(fileURLWithPath: "/tmp/project"),
            cpus: 1,
            memoryGB: 1,
            imageTag: "opencode:1.0.0",
            baseImage: "ubuntu:26.04",
            createdAt: createdAt
        )
    }
}
