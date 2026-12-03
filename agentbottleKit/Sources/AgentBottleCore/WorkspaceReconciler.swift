import AgentBottleContracts
import Foundation
import OSLog

/// Reconciles persisted workspace records with live container state and interrupted builds.
struct WorkspaceReconciler: Sendable {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "WorkspaceReconciler")
    private let runtime: any ContainerRuntimePort
    private let store: any WorkspaceStorePort

    init(
        runtime: any ContainerRuntimePort,
        store: any WorkspaceStorePort
    ) {
        self.runtime = runtime
        self.store = store
    }

    func loadAndReconcile(
        acquireIdleWorkspaceLease: @escaping @Sendable (Workspace.ID) async throws -> (any WorkspaceLeaseToken)?,
        activeWorkspaceIDs: @escaping @Sendable () async -> Set<Workspace.ID>
    ) async throws -> [Workspace] {
        try await finalizeInterruptedBuildOperations(acquireIdleWorkspaceLease: acquireIdleWorkspaceLease)
        return try await reconcile(activeWorkspaceIDs: activeWorkspaceIDs)
    }

    func loadPersisted(
        acquireIdleWorkspaceLease: @escaping @Sendable (Workspace.ID) async throws -> (any WorkspaceLeaseToken)?
    ) async throws -> [Workspace] {
        try await finalizeInterruptedBuildOperations(acquireIdleWorkspaceLease: acquireIdleWorkspaceLease)
        return try await store.load().map { saved in
            var workspace = saved
            if saved.state.isTransitional {
                try workspace.transition(to: .stopped, reason: .reconciliation)
            }
            return workspace
        }
    }

    func finalizeInterruptedBuildOperations(
        acquireIdleWorkspaceLease: @escaping @Sendable (Workspace.ID) async throws -> (any WorkspaceLeaseToken)?
    ) async throws {
        let workspaceIDs = try await store.incompleteBuildOperationWorkspaceIDs()

        for workspaceID in workspaceIDs {
            guard let workspaceLease = try await acquireIdleWorkspaceLease(workspaceID) else {
                continue
            }
            defer { workspaceLease.release() }

            try await store.finalizeInterruptedBuildOperations(for: workspaceID)
        }
    }

    func reconcile(activeWorkspaceIDs: @escaping @Sendable () async -> Set<Workspace.ID>) async throws -> [Workspace] {
        logger.info("[app] app: reconciling live container state")
        let persisted = try await store.load()
        let liveContainers = try await runtime.list()
        let activeIDs = await activeWorkspaceIDs()

        var merged: [Workspace] = []
        for var workspace in persisted {
            guard !activeIDs.contains(workspace.id) else {
                merged.append(workspace)
                continue
            }

            if let live = liveContainers.first(where: { $0.name == workspace.containerName }) {
                guard live.belongs(to: workspace) else {
                    try workspace.transition(to: .error(.containerOwnershipUnverified), reason: .reconciliation)
                    merged.append(workspace)
                    continue
                }
                if workspace.state.isError, workspace.state != .error(.containerOwnershipUnverified),
                   live.state == .running || live.state == .stopped {
                    workspace.hasRunningContainerAfterFailure = live.state == .running ? true : nil
                    merged.append(workspace)
                    continue
                }
                if live.state == .running, !workspace.isProvisioned,
                   try await store.incompleteCreationAttempt(for: workspace.id) != nil {
                    try workspace.transition(
                        to: .error(.containerStartFailed(reason: "Workspace setup did not finish.")),
                        reason: .reconciliation
                    )
                    workspace.hasRunningContainerAfterFailure = true
                    merged.append(workspace)
                    continue
                }
                let previousState = workspace.state
                try workspace.transition(to: live.state, reason: .reconciliation)
                logger.info("[lifecycle] \(workspace.containerName): \(String(describing: previousState)) -> \(String(describing: workspace.state)) (reconciled)")
            } else if case .error = workspace.state {
                logger.info("[lifecycle] \(workspace.containerName): error state preserved (no live container)")
            } else {
                let previousState = workspace.state
                try workspace.transition(to: .stopped, reason: .reconciliation)
                logger.info("[lifecycle] \(workspace.containerName): \(String(describing: previousState)) -> stopped (no live container)")
            }
            merged.append(workspace)
        }

        logger.info("[app] app: reconciled \(merged.count) workspaces")
        return merged
    }
}
