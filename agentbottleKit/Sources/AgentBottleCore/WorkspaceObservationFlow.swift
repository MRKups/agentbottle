import AgentBottleContracts
import Foundation

/// Observes runtime details inside a running guest container and persists reported values.
struct WorkspaceObservationFlow: Sendable {
    private let runtime: any ContainerRuntimePort
    private let store: any WorkspaceStorePort
    private let guestProbe: any GuestProbePort

    init(
        runtime: any ContainerRuntimePort,
        store: any WorkspaceStorePort,
        guestProbe: any GuestProbePort
    ) {
        self.runtime = runtime
        self.store = store
        self.guestProbe = guestProbe
    }

    func observeRuntimeDetails(for workspaceID: Workspace.ID) async throws -> WorkspaceRuntimeDetailsObservation {
        let workspace = try await runningWorkspaceForRuntimeObservation(workspaceID)
        let template = try await store.capturedTemplate(for: workspaceID)
        let observation = try await guestProbe.observeRuntimeDetails(for: workspace, template: template)

        try Task.checkCancellation()
        if observation.update.hasValues {
            guard try await store.updateLastObservedRuntimeDetails(observation.update, for: workspaceID) else {
                throw Workspace.WorkspaceError.containerCommandFailed(
                    command: "runtime details check",
                    reason: "The Workspace is no longer available."
                )
            }
        }
        return observation
    }

    private func runningWorkspaceForRuntimeObservation(_ workspaceID: Workspace.ID) async throws -> Workspace {
        let workspaces = try await store.load()
        guard var workspace = workspaces.first(where: { $0.id == workspaceID }) else {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "lifecycle",
                reason: "The Workspace is no longer available."
            )
        }

        let liveContainers = try await runtime.list()
        guard let live = liveContainers.first(where: { $0.belongs(to: workspace) }),
              live.state == .running else {
            throw WorkspaceKernelVersionLookupError.workspaceNotRunning
        }

        switch workspace.state {
        case .running:
            break
        case .creating, .stopped, .error:
            try workspace.transition(to: .starting)
            try workspace.transition(to: .running)
        case .starting, .installing:
            try workspace.transition(to: .running)
        case .stopping:
            throw WorkspaceKernelVersionLookupError.workspaceNotRunning
        }
        return workspace
    }
}
