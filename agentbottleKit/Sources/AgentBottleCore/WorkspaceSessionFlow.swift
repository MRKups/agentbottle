import AgentBottleContracts
import Foundation
import OSLog

/// Orchestrates start, stop, retry, delete, graceful shutdown, and interactive session prep.
struct WorkspaceSessionFlow: Sendable {
    private let support: WorkspaceLifecycleSupport
    private let recovery: WorkspaceRecoveryFlow

    init(
        support: WorkspaceLifecycleSupport,
        recovery: WorkspaceRecoveryFlow
    ) {
        self.support = support
        self.recovery = recovery
    }

    func startClaimedWorkspace(
        _ initialWorkspace: Workspace,
        operationID: UUID,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        if let attempt = try await support.store.incompleteCreationAttempt(for: initialWorkspace.id) {
            return try await recovery.recreateClaimedWorkspace(
                initialWorkspace,
                attempt: attempt,
                operationID: operationID,
                onEvent: onEvent
            )
        }

        try WorkspaceProjectFolder.verify(initialWorkspace)
        let startedAt = Date()
        var workspace = initialWorkspace
        var containerIsRunning = false
        let containerName = workspace.containerName
        support.logger.info("[action] \(containerName): starting")

        do {
            await support.emitProgress(
                workspaceID: workspace.id,
                operationID: operationID,
                stage: .startingWorkspace,
                startedAt: startedAt,
                to: onEvent
            )
            guard let container = try await support.runtimeContainer(for: workspace) else {
                throw Workspace.WorkspaceError.containerStartFailed(reason: "The Workspace container is missing.")
            }
            let needsStart = container.state != .running
            if needsStart {
                try WorkspaceProjectFolder.verify(workspace)
                try await support.runtime.start(name: containerName)
            }
            containerIsRunning = true
            let previousState = workspace.state
            try workspace.transition(to: .starting)
            support.logger.info("[lifecycle] \(containerName): \(String(describing: previousState)) -> starting")
            try await support.store.save(workspace)
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            if needsStart { await support.clearStaleSessionMarkers(for: containerName) }

            workspace = try await support.waitForReadiness(
                workspace,
                template: try await support.store.capturedTemplate(for: workspace.id),
                operationID: operationID,
                startedAt: startedAt,
                onEvent: onEvent
            )
            try await support.store.save(workspace)
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            support.logger.info("[action] \(containerName): started")
            return workspace
        } catch let error as Workspace.WorkspaceError where support.isReadinessTimeout(error) {
            await support.emitRecovery(
                workspace: workspace,
                operationID: operationID,
                context: .start,
                error: error,
                to: onEvent
            )
            throw error
        } catch is CancellationError {
            let cancellation = Workspace.WorkspaceError.containerCommandFailed(
                command: "start",
                reason: "Workspace start was cancelled."
            )
            _ = await support.persistFailure(
                workspace, error: cancellation, containerIsRunning: containerIsRunning, onEvent: onEvent
            )
            throw CancellationError()
        } catch {
            let failure = support.normalizedError(error, fallback: .containerStartFailed(reason: error.localizedDescription))
            _ = await support.persistFailure(
                workspace, error: failure, containerIsRunning: containerIsRunning, onEvent: onEvent
            )
            throw error
        }
    }

    func retry(
        _ workspace: Workspace,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        let operationID = UUID()
        if let attempt = try await support.store.incompleteCreationAttempt(for: workspace.id) {
            return try await recovery.recreateClaimedWorkspace(
                workspace,
                attempt: attempt,
                operationID: operationID,
                onEvent: onEvent
            )
        }
        return try await startClaimedWorkspace(workspace, operationID: operationID, onEvent: onEvent)
    }

    func stop(
        workspaceID: Workspace.ID,
        policy: WorkspaceStopPolicy,
        deadline: ContinuousClock.Instant?,
        onStoppingConfirmed: @Sendable (Workspace.ID) async -> Void,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        var workspace = try await support.storedWorkspace(for: workspaceID)
        let lookupTimeout = min(10, try remainingStopTime(policy: policy, deadline: deadline))
        let inventory = try await support.runtime.list(timeout: lookupTimeout)
        let live = try support.runtimeContainer(for: workspace, in: inventory)
        if deadline != nil, let attempt = try await support.store.incompleteCreationAttempt(for: workspaceID) {
            let staged = try support.stagedReplacements(for: workspace, attempt: attempt, in: inventory)
            for container in staged where container.state == .running {
                try await support.runtime.stop(
                    name: container.name, timeout: remainingStopTime(policy: policy, deadline: deadline)
                )
            }
        }
        if let live, live.state.isError {
            throw Workspace.WorkspaceError.containerStopFailed(reason: "The Workspace's current status could not be verified.")
        }
        guard let container = live, container.state == .running else {
            guard deadline != nil else {
                throw Workspace.WorkspaceError.invalidStateTransition(description: "Only a running Workspace can be stopped.")
            }
            if workspace.state != .stopped && !workspace.state.isError {
                try workspace.transition(to: .stopped, reason: .reconciliation)
            }
            workspace.hasRunningContainerAfterFailure = nil
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            return workspace
        }
        workspace = try runningWorkspaceForStop(workspace)
        await onStoppingConfirmed(workspaceID)
        let containerName = workspace.containerName
        support.logger.info("[action] \(containerName): stopping")
        try workspace.transition(to: .stopping)
        support.logger.info("[lifecycle] \(containerName): running -> stopping")
        await support.emit(.workspaceUpdated(workspace), to: onEvent)

        var didStop = false
        do {
            let verifyTimeout = min(5, try remainingStopTime(policy: policy, deadline: deadline))
            if try await support.runtimeContainer(for: workspace, matching: container.identity, timeout: verifyTimeout)?.state == .running {
                try await support.runtime.stop(
                    name: containerName, timeout: remainingStopTime(policy: policy, deadline: deadline)
                )
            }
            didStop = true
            try workspace.transition(to: .stopped)
            support.logger.info("[lifecycle] \(containerName): stopping -> stopped")
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            try await support.store.save(workspace)
            support.logger.info("[action] \(containerName): stopped")
            return workspace
        } catch is CancellationError {
            if didStop { throw CancellationError() }
            try workspace.transition(to: .error(.containerStopFailed(reason: "The stop request was cancelled.")))
            workspace.hasRunningContainerAfterFailure = true
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            throw CancellationError()
        } catch {
            if didStop { throw error }
            let failure: Workspace.WorkspaceError = error as? Workspace.WorkspaceError == .containerOwnershipUnverified
                ? .containerOwnershipUnverified : .containerStopFailed(reason: error.localizedDescription)
            _ = await support.persistFailure(workspace, error: failure, containerIsRunning: true, onEvent: onEvent)
            support.logger.error("[action] \(containerName): stopping failed: \(error.localizedDescription)")
            throw failure
        }
    }

    func shutdownRunningWorkspaces(
        runningWorkspaces: @Sendable (TimeInterval) async throws -> [Workspace],
        stopWorkspace: @Sendable (Workspace.ID, ContinuousClock.Instant, WorkspaceLifecycleEventHandler?) async throws -> Workspace,
        policy: WorkspaceStopPolicy,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> WorkspaceShutdownReport {
        support.logger.info("[action] app: stopping running workspaces before quit")
        let deadline = ContinuousClock.now.advanced(by: .seconds(policy.runtimeTimeout))
        let workspaces = try await runningWorkspaces(min(10, policy.runtimeTimeout))
        var stoppedWorkspaceIDs: [Workspace.ID] = []
        var failures: [WorkspaceShutdownFailure] = []

        for workspace in workspaces {
            do {
                try Task.checkCancellation()
                let stopped = try await stopWorkspace(workspace.id, deadline, onEvent)
                stoppedWorkspaceIDs.append(stopped.id)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures.append(WorkspaceShutdownFailure(
                    workspaceID: workspace.id,
                    workspaceName: workspace.name,
                    error: support.normalizedError(error, fallback: .containerStopFailed(reason: error.localizedDescription))
                ))
            }
        }

        if failures.isEmpty {
            support.logger.info("[action] app: stopped \(stoppedWorkspaceIDs.count) running workspaces before quit")
        } else {
            support.logger.warning("[action] app: stopped \(stoppedWorkspaceIDs.count) running workspaces before quit; \(failures.count) failed")
        }
        return WorkspaceShutdownReport(stoppedWorkspaceIDs: stoppedWorkspaceIDs, failures: failures)
    }

    func delete(
        _ workspace: Workspace,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws {
        let containerName = workspace.containerName
        let incompleteAttempt = try await support.store.incompleteCreationAttempt(for: workspace.id)
        support.logger.info("[action] \(containerName): deleting")

        do {
            let inventory = try await support.runtime.list(timeout: 10)
            let live = try support.runtimeContainer(for: workspace, in: inventory)
            if let incompleteAttempt {
                try await support.removeStagedReplacement(for: workspace, attempt: incompleteAttempt, inventory: inventory)
            }
            try await support.removeRetiredContainer(for: workspace)
            if live != nil {
                _ = try await support.runtime.delete(name: containerName)
            }
            if let template = incompleteAttempt?.template,
               let imageReference = template.generatedImageReference(for: workspace.id) {
                let imageLease = try support.acquireImageLease(for: imageReference)
                defer { imageLease.release() }
                _ = try await support.imageBuilder.deleteGeneratedImage(reference: imageReference)
            }
            try await support.store.delete(workspace.id)
            await support.emit(.workspaceDeleted(workspace.id), to: onEvent)
            support.logger.info("[action] \(containerName): deleted")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let failure: Workspace.WorkspaceError
            if let imageError = error as? Workspace.WorkspaceError,
               case let .imageCleanupFailed(reason) = imageError {
                failure = .containerDeleteFailed(reason: reason)
            } else {
                failure = support.normalizedError(error, fallback: .containerDeleteFailed(reason: error.localizedDescription))
            }
            _ = await support.persistFailure(workspace, error: failure, onEvent: onEvent)
            support.logger.error("[action] \(containerName): deletion failed: \(error.localizedDescription)")
            throw failure
        }
    }

    func prepareSession(
        workspaceID: Workspace.ID,
        kind: WorkspaceSessionKind,
        onStarting: @Sendable (Workspace.ID) async -> Void,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> PreparedWorkspaceSession {
        var workspace = try await support.storedWorkspace(for: workspaceID)
        let kindLabel = kind == .agent ? "agent" : "shell"
        support.logger.info("[action] \(workspace.containerName): preparing \(kindLabel) session")
        try WorkspaceProjectFolder.verify(workspace)
        let live = try await support.runtimeContainer(for: workspace)
        let attempt = try await support.store.incompleteCreationAttempt(for: workspace.id)
        let expected: ContainerInstanceIdentity?
        let displayName: String
        let command: [String]

        switch kind {
        case .agent:
            guard !workspace.state.isError || workspace.state == .error(.containerOwnershipUnverified) else {
                throw WorkspaceSessionPreparationError.workspaceNotRunning
            }
            let template = try await support.store.capturedTemplate(for: workspaceID)
            if let live, live.state == .running, attempt == nil {
                expected = live.identity
                try await support.waitForTool(in: workspace, template: template)
            } else {
                await onStarting(workspaceID)
                workspace = try await startClaimedWorkspace(workspace, operationID: UUID(), onEvent: onEvent)
                expected = live?.identity
            }
            displayName = template.recipeID
            command = template.launch
        case .shell:
            if live == nil, attempt != nil {
                await onStarting(workspaceID)
                workspace = try await startClaimedWorkspace(workspace, operationID: UUID(), onEvent: onEvent)
            } else {
                guard let live else { throw WorkspaceSessionPreparationError.workspaceNotRunning }
                if live.state != .running {
                    try WorkspaceProjectFolder.verify(workspace)
                    try await support.runtime.start(name: workspace.containerName)
                    await support.clearStaleSessionMarkers(for: workspace.containerName)
                }
            }
            _ = try await support.runtime.waitForReady(name: workspace.containerName)
            if workspace.state.isError {
                workspace.hasRunningContainerAfterFailure = true
            } else if workspace.state != .running {
                if workspace.state == .stopped || workspace.state == .creating {
                    try workspace.transition(to: .starting)
                }
                try workspace.transition(to: .running)
            }
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            expected = live?.identity
            displayName = "Shell"
            command = WorkspaceShell.sessionArguments
        }
        guard let container = try await support.runtimeContainer(for: workspace, matching: expected),
              container.state == .running else {
            throw WorkspaceSessionPreparationError.workspaceNotRunning
        }
        support.logger.info("[action] \(workspace.containerName): prepared \(kindLabel) session")
        return PreparedWorkspaceSession(
            workspace: workspace, displayName: displayName, command: command, containerIdentity: container.identity
        )
    }

    private func remainingStopTime(policy: WorkspaceStopPolicy, deadline: ContinuousClock.Instant?) throws -> TimeInterval {
        guard let deadline else { return policy.runtimeTimeout }
        let components = ContinuousClock.now.duration(to: deadline).components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        guard seconds > 0 else {
            throw Workspace.WorkspaceError.containerStopFailed(reason: "The shutdown deadline expired.")
        }
        return seconds
    }

    private func runningWorkspaceForStop(_ initialWorkspace: Workspace) throws -> Workspace {
        var workspace = initialWorkspace
        // Runtime state is persisted as stopped after a process interruption. Re-enter the
        // normal state graph before stopping instead of using reconciliation as a bypass.
        switch workspace.state {
        case .running:
            break
        case .creating, .stopped, .error:
            try workspace.transition(to: .starting)
            try workspace.transition(to: .running)
        case .starting, .installing:
            try workspace.transition(to: .running)
        case .stopping:
            throw Workspace.WorkspaceError.invalidStateTransition(
                description: "A Workspace that is already stopping cannot be stopped again."
            )
        }
        return workspace
    }
}
