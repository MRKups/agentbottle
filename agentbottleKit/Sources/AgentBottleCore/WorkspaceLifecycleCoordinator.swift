import AgentBottleContracts
import Foundation
import OSLog

/// Shared owner of workspace lifecycle transactions. Host applications provide resolved
/// creation inputs and render events, while this actor owns runtime and persistence order.
public actor WorkspaceLifecycleCoordinator {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "WorkspaceLifecycleCoordinator")
    private let runtime: any ContainerRuntimePort
    private let imageBuilder: any ImageBuilderPort
    private let store: any WorkspaceStorePort
    private let recipeProvisioner: any RecipeProvisioningPort
    private let guestProbe: any GuestProbePort
    private let locks: any WorkspaceLockPort

    private var activeWorkspaceIDs = Set<Workspace.ID>()
    private var pendingRecoveryOperationIDs: [Workspace.ID: UUID] = [:]
    private var readinessDiagnosticsByOperationID: [UUID: [ReadinessAttemptDiagnostic]] = [:]

    public init(
        runtime: any ContainerRuntimePort,
        imageBuilder: any ImageBuilderPort,
        store: any WorkspaceStorePort,
        recipeProvisioner: any RecipeProvisioningPort,
        guestProbe: any GuestProbePort,
        locks: any WorkspaceLockPort
    ) {
        self.runtime = runtime
        self.imageBuilder = imageBuilder
        self.store = store
        self.recipeProvisioner = recipeProvisioner
        self.guestProbe = guestProbe
        self.locks = locks
    }

    public func loadAndReconcile() async throws -> [Workspace] {
        try await reconciler.loadAndReconcile(
            acquireIdleWorkspaceLease: { [self] workspaceID in
                try await self.acquireIdleLeaseIfNotActive(for: workspaceID)
            },
            activeWorkspaceIDs: { [self] in
                await self.currentActiveWorkspaceIDs()
            }
        )
    }

    /// Loads persisted workspaces without contacting the runtime. This keeps workspace
    /// records available while the container service is unavailable.
    public func loadPersisted() async throws -> [Workspace] {
        try await reconciler.loadPersisted { [self] workspaceID in
            try await self.acquireIdleLeaseIfNotActive(for: workspaceID)
        }
    }

    public func reconcile() async throws -> [Workspace] {
        try await reconciler.reconcile { [self] in
            await self.currentActiveWorkspaceIDs()
        }
    }

    public func create(
        workspace initialWorkspace: Workspace,
        template: CapturedWorkspaceTemplate,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> Workspace {
        try acquireOperation(for: initialWorkspace.id)
        defer { releaseOperation(for: initialWorkspace.id) }
        let workspaceLease = try support.acquireWorkspaceLease(for: initialWorkspace.id)
        defer { workspaceLease.release() }
        try Task.checkCancellation()
        invalidateRecovery(for: initialWorkspace.id)

        var workspace = initialWorkspace
        workspace.runtimeContainerID = Workspace.containerID(for: workspace.id)
        workspace.projectPath = try WorkspaceProjectFolder.resolve(workspace.projectPath)
        workspace.projectFolderIdentity = try WorkspaceProjectFolder.identity(of: workspace.projectPath)
        return try await provisioningFlow.create(
            workspace: workspace,
            template: template,
            onEvent: onEvent
        )
    }

    public func create(
        recipe: BuildRecipe,
        request: WorkspaceCreationRequest,
        hostCapacity: WorkspaceHostCapacity,
        terminalOverride: String? = nil,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> Workspace {
        let plan: WorkspaceCreationPlan
        do {
            plan = try WorkspaceCreationPolicy().resolve(
                recipe: recipe,
                hostCapacity: hostCapacity,
                request: request
            )
        } catch {
            throw Workspace.WorkspaceError.containerCreateFailed(reason: error.localizedDescription)
        }

        return try await create(
            workspace: plan.makeInitialWorkspace(terminalOverride: terminalOverride),
            template: plan.template,
            onEvent: onEvent
        )
    }

    public func start(
        workspaceID: Workspace.ID,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> Workspace {
        try acquireOperation(for: workspaceID)
        defer { releaseOperation(for: workspaceID) }
        let workspaceLease = try support.acquireWorkspaceLease(for: workspaceID)
        defer { workspaceLease.release() }
        try Task.checkCancellation()

        let workspace = try await support.storedWorkspace(for: workspaceID)
        guard workspace.state == .stopped || workspace.state == .creating || workspace.state.isError else {
            throw Workspace.WorkspaceError.invalidStateTransition(
                description: "Only a stopped Workspace can be started."
            )
        }
        invalidateRecovery(for: workspaceID)
        return try await sessionFlow.startClaimedWorkspace(workspace, operationID: UUID(), onEvent: onEvent)
    }

    public func retry(
        workspaceID: Workspace.ID,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> Workspace {
        try acquireOperation(for: workspaceID)
        defer { releaseOperation(for: workspaceID) }
        let workspaceLease = try support.acquireWorkspaceLease(for: workspaceID)
        defer { workspaceLease.release() }
        try Task.checkCancellation()

        let workspace = try await support.storedWorkspace(for: workspaceID)
        guard workspace.state.isError else {
            throw Workspace.WorkspaceError.invalidStateTransition(
                description: "Only a Workspace with an error can be retried."
            )
        }
        invalidateRecovery(for: workspaceID)
        return try await sessionFlow.retry(workspace, onEvent: onEvent)
    }

    public func stop(
        workspaceID: Workspace.ID,
        policy: WorkspaceStopPolicy = .userInitiated,
        deadline: ContinuousClock.Instant? = nil,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> Workspace {
        try acquireOperation(for: workspaceID)
        defer { releaseOperation(for: workspaceID) }
        let workspaceLease = try support.acquireWorkspaceLease(for: workspaceID)
        defer { workspaceLease.release() }
        try Task.checkCancellation()

        return try await sessionFlow.stop(
            workspaceID: workspaceID,
            policy: policy,
            deadline: deadline,
            onStoppingConfirmed: { [self] confirmedID in
                await self.invalidateRecovery(for: confirmedID)
            },
            onEvent: onEvent
        )
    }

    public func shutdownRunningWorkspaces(
        policy: WorkspaceStopPolicy = .gracefulQuit,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> WorkspaceShutdownReport {
        try await sessionFlow.shutdownRunningWorkspaces(
            runningWorkspaces: { [self] timeout in try await self.runningWorkspacesForShutdown(timeout: timeout) },
            stopWorkspace: { [self] id, deadline, handler in
                try await self.stop(workspaceID: id, policy: policy, deadline: deadline, onEvent: handler)
            },
            policy: policy,
            onEvent: onEvent
        )
    }

    public func runningWorkspacesForShutdown(timeout: TimeInterval = 10) async throws -> [Workspace] {
        let workspaces = try await store.load()
        guard !workspaces.isEmpty else { return [] }
        let running = try await runtime.list(timeout: timeout).filter { $0.state == .running }
        let liveWorkspaceIDs = Set(running.compactMap { $0.workspaceLabel.flatMap(UUID.init(uuidString:)) })
        var result: [Workspace] = []
        for workspace in workspaces {
            if running.contains(where: { $0.belongs(to: workspace) }) {
                result.append(workspace)
            } else if liveWorkspaceIDs.contains(workspace.id),
                      let attempt = try await store.incompleteCreationAttempt(for: workspace.id),
                      try !support.stagedReplacements(for: workspace, attempt: attempt, in: running).isEmpty {
                result.append(workspace)
            }
        }
        return result
    }

    public func delete(
        workspaceID: Workspace.ID,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws {
        try acquireOperation(for: workspaceID)
        defer { releaseOperation(for: workspaceID) }
        let workspaceLease = try support.acquireWorkspaceLease(for: workspaceID)
        defer { workspaceLease.release() }
        try Task.checkCancellation()

        let workspace = try await support.storedWorkspace(for: workspaceID)
        invalidateRecovery(for: workspaceID)
        try await sessionFlow.delete(workspace, onEvent: onEvent)
    }

    public func prepareSession(
        workspaceID: Workspace.ID,
        kind: WorkspaceSessionKind,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> PreparedWorkspaceSession {
        try acquireOperation(for: workspaceID)
        defer { releaseOperation(for: workspaceID) }
        let workspaceLease = try support.acquireWorkspaceLease(for: workspaceID)
        defer { workspaceLease.release() }
        try Task.checkCancellation()

        return try await sessionFlow.prepareSession(
            workspaceID: workspaceID,
            kind: kind,
            onStarting: { [self] startingID in
                await self.invalidateRecovery(for: startingID)
            },
            onEvent: onEvent
        )
    }

    public func updateTerminalOverride(
        _ terminalOverride: String?,
        for workspaceID: Workspace.ID
    ) async throws -> Bool {
        try await store.updateTerminalOverride(terminalOverride, for: workspaceID)
    }

    public func buildHistory(for workspaceID: Workspace.ID) async throws -> [BuildHistoryEntry] {
        try await store.buildHistory(for: workspaceID)
    }

    public func hasInstalledToolVersionCommand(for workspaceID: Workspace.ID) async throws -> Bool {
        try await store.capturedTemplate(for: workspaceID).versionCommand != nil
    }

    public func retryReadiness(
        workspaceID: Workspace.ID,
        recoveryOperationID: UUID,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> Workspace {
        try acquireOperation(for: workspaceID)
        defer { releaseOperation(for: workspaceID) }
        let workspaceLease = try support.acquireWorkspaceLease(for: workspaceID)
        defer { workspaceLease.release() }
        try Task.checkCancellation()
        try validateRecovery(for: workspaceID, matching: recoveryOperationID)
        let workspace = try await recoveryFlow.retryReadiness(workspaceID: workspaceID, onEvent: onEvent)
        invalidateRecovery(for: workspaceID)
        return workspace
    }

    public func cancelReadinessRecovery(
        workspaceID: Workspace.ID,
        recoveryOperationID: UUID,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> Workspace {
        try acquireOperation(for: workspaceID)
        defer { releaseOperation(for: workspaceID) }
        let workspaceLease = try support.acquireWorkspaceLease(for: workspaceID)
        defer { workspaceLease.release() }
        try validateRecovery(for: workspaceID, matching: recoveryOperationID)
        let workspace = try await recoveryFlow.cancelReadinessRecovery(workspaceID: workspaceID, onEvent: onEvent)
        invalidateRecovery(for: workspaceID)
        return workspace
    }

    public func recreate(
        workspaceID: Workspace.ID,
        recoveryOperationID: UUID,
        onEvent: WorkspaceLifecycleEventHandler? = nil
    ) async throws -> Workspace {
        try acquireOperation(for: workspaceID)
        defer { releaseOperation(for: workspaceID) }
        let workspaceLease = try support.acquireWorkspaceLease(for: workspaceID)
        defer { workspaceLease.release() }
        try Task.checkCancellation()
        try validateRecovery(for: workspaceID, matching: recoveryOperationID)
        let workspace = try await recoveryFlow.recreate(workspaceID: workspaceID, onEvent: onEvent)
        invalidateRecovery(for: workspaceID)
        return workspace
    }

    public func isOperationActive(for workspaceID: Workspace.ID) -> Bool {
        activeWorkspaceIDs.contains(workspaceID)
    }

    public func observeRuntimeDetails(for workspaceID: Workspace.ID) async throws -> WorkspaceRuntimeDetailsObservation {
        try acquireOperation(for: workspaceID)
        defer { releaseOperation(for: workspaceID) }
        let workspaceLease = try support.acquireWorkspaceLease(for: workspaceID)
        defer { workspaceLease.release() }
        try Task.checkCancellation()

        return try await observationFlow.observeRuntimeDetails(for: workspaceID)
    }

    // MARK: - Private Flow Wiring and Coordinator State

    private var reconciler: WorkspaceReconciler {
        WorkspaceReconciler(runtime: runtime, store: store)
    }

    private var observationFlow: WorkspaceObservationFlow {
        WorkspaceObservationFlow(runtime: runtime, store: store, guestProbe: guestProbe)
    }

    private var provisioningFlow: WorkspaceProvisioningFlow {
        WorkspaceProvisioningFlow(support: support, recipeProvisioner: recipeProvisioner)
    }

    private var recoveryFlow: WorkspaceRecoveryFlow {
        WorkspaceRecoveryFlow(support: support, provisioning: provisioningFlow)
    }

    private var sessionFlow: WorkspaceSessionFlow {
        WorkspaceSessionFlow(support: support, recovery: recoveryFlow)
    }

    private var support: WorkspaceLifecycleSupport {
        WorkspaceLifecycleSupport(
            logger: logger,
            runtime: runtime,
            imageBuilder: imageBuilder,
            store: store,
            locks: locks,
            onReadinessDiagnostic: { [self] operationID, phase in
                await self.recordReadinessDiagnostic(phase, operationID: operationID)
            },
            clearReadinessDiagnostics: { [self] operationID in
                await self.clearReadinessDiagnostics(operationID)
            },
            consumeReadinessDiagnostics: { [self] operationID in
                await self.consumeReadinessDiagnostics(operationID)
            },
            registerPendingRecovery: { [self] workspaceID, operationID in
                await self.setPendingRecovery(workspaceID: workspaceID, operationID: operationID)
            }
        )
    }

    private func currentActiveWorkspaceIDs() -> Set<Workspace.ID> {
        activeWorkspaceIDs
    }

    private func acquireIdleLeaseIfNotActive(for workspaceID: Workspace.ID) throws -> (any WorkspaceLeaseToken)? {
        guard !activeWorkspaceIDs.contains(workspaceID) else {
            logger.debug("[io] \(workspaceID.uuidString): deferring interrupted-build finalization for an active operation")
            return nil
        }

        do {
            return try locks.acquireWorkspaceLeaseToken(for: workspaceID)
        } catch let error as AdvisoryLockError where error.kind == .contended {
            logger.debug("[io] \(workspaceID.uuidString): deferring interrupted-build finalization because another process holds the lease")
            return nil
        } catch {
            throw error
        }
    }

    private func acquireOperation(for workspaceID: Workspace.ID) throws {
        guard activeWorkspaceIDs.insert(workspaceID).inserted else {
            logger.warning("[lifecycle] \(workspaceID.uuidString): operation rejected because another lifecycle operation is active")
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "lifecycle",
                reason: "Another operation is already in progress for this Workspace. Wait for it to finish, then try again."
            )
        }
    }

    private func releaseOperation(for workspaceID: Workspace.ID) {
        activeWorkspaceIDs.remove(workspaceID)
    }

    private func validateRecovery(for workspaceID: Workspace.ID, matching operationID: UUID) throws {
        guard pendingRecoveryOperationIDs[workspaceID] == operationID else {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "recovery",
                reason: "This recovery action is no longer current. Review the Workspace status and try again."
            )
        }
    }

    private func invalidateRecovery(for workspaceID: Workspace.ID) {
        pendingRecoveryOperationIDs[workspaceID] = nil
    }

    private func clearReadinessDiagnostics(_ operationID: UUID) {
        readinessDiagnosticsByOperationID[operationID] = nil
    }

    private func recordReadinessDiagnostic(_ phase: ReadinessPhase, operationID: UUID) {
        readinessDiagnosticsByOperationID[operationID, default: []].append(
            ReadinessAttemptDiagnostic(phase: phase)
        )
    }

    private func consumeReadinessDiagnostics(_ operationID: UUID) -> [ReadinessAttemptDiagnostic] {
        readinessDiagnosticsByOperationID.removeValue(forKey: operationID) ?? []
    }

    private func setPendingRecovery(workspaceID: Workspace.ID, operationID: UUID) {
        pendingRecoveryOperationIDs[workspaceID] = operationID
    }
}
