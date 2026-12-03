import AgentBottleContracts
import Foundation
import OSLog

/// Orchestrates workspace readiness retry, timeout cancellation, recreation, and resume recovery.
struct WorkspaceRecoveryFlow: Sendable {
    private let support: WorkspaceLifecycleSupport
    private let provisioning: WorkspaceProvisioningFlow

    init(
        support: WorkspaceLifecycleSupport,
        provisioning: WorkspaceProvisioningFlow
    ) {
        self.support = support
        self.provisioning = provisioning
    }

    func retryReadiness(
        workspaceID: Workspace.ID,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        let operationID = UUID()
        let startedAt = Date()
        var workspace = try await support.storedWorkspace(for: workspaceID)
        let template = try await support.store.capturedTemplate(for: workspaceID)
        try WorkspaceProjectFolder.verify(workspace)
        let attempt = try await support.store.incompleteCreationAttempt(for: workspace.id)
        var containerIsRunning = false

        do {
            if let attempt {
                try await support.removeStagedReplacement(for: workspace, attempt: attempt)
            }
            guard let container = try await support.runtimeContainer(for: workspace) else {
                throw Workspace.WorkspaceError.containerStartFailed(reason: "The Workspace container is missing.")
            }
            containerIsRunning = container.state == .running
            let needsStart = !containerIsRunning
            if needsStart {
                try WorkspaceProjectFolder.verify(workspace)
                try await support.runtime.start(name: workspace.containerName)
                containerIsRunning = true
            }
            if workspace.state != .starting && workspace.state != .running {
                try workspace.transition(to: .starting)
                await support.emit(.workspaceUpdated(workspace), to: onEvent)
            }
            if needsStart { await support.clearStaleSessionMarkers(for: workspace.containerName) }

            workspace = try await support.waitForReadiness(
                workspace,
                template: template,
                operationID: operationID,
                startedAt: startedAt,
                onEvent: onEvent
            )
            if let attempt {
                try await support.store.completeInitialCreation(workspace, attemptToken: attempt.token)
                await support.recordStage(
                    workspace: workspace, operationID: operationID, stage: .ready,
                    message: "Workspace is ready after retry", outcome: .succeeded
                )
            } else {
                try await support.store.save(workspace)
            }
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            return workspace
        } catch let error as Workspace.WorkspaceError where support.isReadinessTimeout(error) {
            if attempt != nil {
                await support.recordFailure(
                    workspace: workspace, operationID: operationID, message: "Workspace readiness timed out", error: error
                )
            }
            await support.emitRecovery(
                workspace: workspace,
                operationID: operationID,
                context: .readinessRetry,
                error: error,
                to: onEvent
            )
            throw error
        } catch is CancellationError {
            let cancellation = Workspace.WorkspaceError.containerCommandFailed(
                command: "retryReadiness",
                reason: "Workspace readiness check was cancelled."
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

    func cancelReadinessRecovery(
        workspaceID: Workspace.ID,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        var workspace = try await support.storedWorkspace(for: workspaceID)
        let timeout = Workspace.WorkspaceError.readinessTimedOut(reason: "readiness timeout")
        try workspace.transition(to: .error(timeout))
        do {
            if try await support.runtimeContainer(for: workspace)?.state == .running {
                workspace.hasRunningContainerAfterFailure = true
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            support.logger.warning("[lifecycle] \(workspace.containerName): could not check runtime after closing readiness recovery")
        }
        support.logger.info("[lifecycle] \(workspace.containerName): readiness timeout recorded")
        try await support.store.save(workspace)
        await support.emit(.workspaceUpdated(workspace), to: onEvent)
        return workspace
    }

    func recreate(
        workspaceID: Workspace.ID,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        let workspace = try await support.storedWorkspace(for: workspaceID)
        guard let attempt = try await support.store.incompleteCreationAttempt(for: workspaceID) else {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "recreate",
                reason: "Only an incomplete Workspace creation can be recreated."
            )
        }
        return try await recreateClaimedWorkspace(
            workspace,
            attempt: attempt,
            operationID: UUID(),
            forceRebuild: true,
            onEvent: onEvent
        )
    }

    func recreateClaimedWorkspace(
        _ initialWorkspace: Workspace,
        attempt: WorkspaceCreationAttempt,
        operationID: UUID,
        forceRebuild: Bool = false,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        let startedAt = Date()
        var workspace = initialWorkspace
        let containerName = workspace.containerName
        support.logger.info("[action] \(containerName): recreating incomplete creation")
        try WorkspaceProjectFolder.verify(workspace)
        if workspace.projectFolderIdentity == nil {
            workspace.projectFolderIdentity = try WorkspaceProjectFolder.identity(of: workspace.projectPath)
        }
        let inventory = try await support.runtime.list(timeout: 10)
        let existingContainer = try support.runtimeContainer(for: workspace, in: inventory)
        // A previous process may have stopped after creating a staged guest but before
        // selecting it. The durable attempt still points to the original guest.
        try await support.removeStagedReplacement(for: workspace, attempt: attempt, inventory: inventory)
        if let existingContainer, !forceRebuild {
            return try await resumeIncompleteCreation(
                workspace,
                attempt: attempt,
                operationID: operationID,
                startedAt: startedAt,
                isRunning: existingContainer.state == .running,
                onEvent: onEvent
            )
        }

        var originalIsRunning = existingContainer?.state == .running
        let isReplacingContainer = existingContainer != nil
        do {
            if workspace.state.requiresStartBeforeInstalling {
                try workspace.transition(to: .starting)
            }
            try workspace.transition(to: .installing)
            support.logger.info("[lifecycle] \(containerName): recreating with captured template")
            try await support.store.save(workspace)
            await support.emit(.workspaceUpdated(workspace), to: onEvent)

            do {
                let imageLease = try support.acquireImageLease(for: attempt.template.imageReference)
                defer { imageLease.release() }
                if existingContainer == nil {
                    try await support.cleanupGeneratedImage(template: attempt.template, workspace: workspace)
                }

                await support.recordStage(
                    workspace: workspace,
                    operationID: operationID,
                    stage: .buildingImage,
                    message: "Building tool environment"
                )
                await support.emitProgress(
                    workspaceID: workspace.id,
                    operationID: operationID,
                    stage: .buildingImage,
                    startedAt: startedAt,
                    to: onEvent
                )
                let provision = try await provisioning.provision(
                    template: attempt.template,
                    containerName: containerName,
                    workspace: workspace,
                    operationID: operationID,
                    onEvent: onEvent
                )
                guard provision.succeeded else {
                    throw provision.failureError
                }

                await support.recordStage(
                    workspace: workspace,
                    operationID: operationID,
                    stage: .creatingWorkspace,
                    message: "Creating Workspace"
                )
                await support.emitProgress(
                    workspaceID: workspace.id,
                    operationID: operationID,
                    stage: .creatingWorkspace,
                    startedAt: startedAt,
                    to: onEvent
                )
                try WorkspaceProjectFolder.verify(workspace)
                if let existingContainer {
                    workspace.runtimeContainerID = Workspace.containerID(for: attempt.token)
                    workspace.retiredContainer = existingContainer.identity
                    workspace.lastObservedKernelRelease = nil
                    workspace.lastObservedExecutablePath = nil
                    workspace.lastObservedToolVersion = nil
                }
                try await support.runtime.create(
                    name: workspace.containerName,
                    workspaceID: workspace.id,
                    projectPath: workspace.projectPath.path,
                    mountPoint: attempt.template.workspaceMountPoint,
                    cpus: attempt.template.resources.cpus,
                    memory: attempt.template.resources.memory,
                    image: attempt.template.imageReference
                )

                await support.recordStage(
                    workspace: workspace,
                    operationID: operationID,
                    stage: .startingWorkspace,
                    message: "Starting Workspace"
                )
                await support.emitProgress(
                    workspaceID: workspace.id,
                    operationID: operationID,
                    stage: .startingWorkspace,
                    startedAt: startedAt,
                    to: onEvent
                )
                try WorkspaceProjectFolder.verify(workspace)
                try await support.runtime.start(name: workspace.containerName)
                if !isReplacingContainer { originalIsRunning = true }
                try workspace.transition(to: .starting)
                await support.clearStaleSessionMarkers(for: workspace.containerName)
                try await support.cleanupGeneratedImage(template: attempt.template, workspace: workspace)
            }

            workspace = try await support.waitForReadiness(
                workspace,
                template: attempt.template,
                operationID: operationID,
                startedAt: startedAt,
                onEvent: onEvent
            )
            // The original guest remains recoverable until the replacement boots and
            // passes its tool checks. Stop it before publishing the switch to SQLite.
            if let existingContainer,
               try await support.runtimeContainer(for: initialWorkspace, matching: existingContainer.identity)?.state == .running {
                try await support.runtime.stop(name: containerName)
                originalIsRunning = false
            }
            try Task.checkCancellation()
            try await support.store.completeInitialCreation(workspace, attemptToken: attempt.token)
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            do {
                try await support.removeRetiredContainer(for: workspace)
            } catch {
                support.logger.warning("[lifecycle] \(containerName): retained previous container: \(error.localizedDescription)")
            }
            await support.recordStage(
                workspace: workspace,
                operationID: operationID,
                stage: .ready,
                message: "Workspace is ready",
                outcome: .succeeded
            )
            await support.emitProgress(
                workspaceID: workspace.id,
                operationID: operationID,
                stage: .ready,
                startedAt: startedAt,
                to: onEvent
            )
            support.logger.info("[action] \(containerName): recreated")
            return workspace
        } catch let error as Workspace.WorkspaceError where support.isReadinessTimeout(error) {
            await discardStagedReplacement(isReplacingContainer, workspace: initialWorkspace, attempt: attempt)
            await support.recordFailure(
                workspace: initialWorkspace, operationID: operationID, message: "Workspace readiness timed out", error: error
            )
            await support.emitRecovery(
                workspace: initialWorkspace,
                operationID: operationID,
                context: .recreation,
                error: error,
                to: onEvent
            )
            throw error
        } catch is CancellationError {
            let cancellation = Workspace.WorkspaceError.containerCommandFailed(
                command: "recreate",
                reason: "Workspace recreation was cancelled. You can retry the incomplete creation."
            )
            _ = await support.persistFailure(
                initialWorkspace, error: cancellation, containerIsRunning: originalIsRunning, onEvent: onEvent
            )
            await support.recordFailure(
                workspace: initialWorkspace, operationID: operationID, message: "Workspace recreation cancelled", error: cancellation
            )
            throw CancellationError()
        } catch {
            await discardStagedReplacement(isReplacingContainer, workspace: initialWorkspace, attempt: attempt)
            let failure = support.normalizedError(error, fallback: .containerCreateFailed(reason: error.localizedDescription))
            _ = await support.persistFailure(
                initialWorkspace, error: failure, containerIsRunning: originalIsRunning, onEvent: onEvent
            )
            await support.recordFailure(
                workspace: initialWorkspace, operationID: operationID, message: "Workspace recreation failed", error: failure
            )
            throw error
        }
    }

    private func discardStagedReplacement(
        _ isReplacingContainer: Bool,
        workspace: Workspace,
        attempt: WorkspaceCreationAttempt
    ) async {
        guard isReplacingContainer else { return }
        do {
            try await support.removeStagedReplacement(for: workspace, attempt: attempt)
        } catch {
            support.logger.warning("[lifecycle] \(workspace.containerName): cleaning up staged replacement failed: \(error.localizedDescription)")
        }
    }

    private func resumeIncompleteCreation(
        _ initialWorkspace: Workspace,
        attempt: WorkspaceCreationAttempt,
        operationID: UUID,
        startedAt: Date,
        isRunning: Bool,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        var workspace = initialWorkspace
        let containerName = workspace.containerName
        support.logger.info("[action] \(containerName): resuming incomplete creation")
        var containerIsRunning = isRunning

        do {
            await support.recordStage(
                workspace: workspace,
                operationID: operationID,
                stage: .startingWorkspace,
                message: "Starting Workspace"
            )
            await support.emitProgress(
                workspaceID: workspace.id,
                operationID: operationID,
                stage: .startingWorkspace,
                startedAt: startedAt,
                to: onEvent
            )
            if !isRunning {
                try WorkspaceProjectFolder.verify(workspace)
                try await support.runtime.start(name: containerName)
                containerIsRunning = true
            }
            let previousState = workspace.state
            try workspace.transition(to: .starting)
            support.logger.info("[lifecycle] \(containerName): \(String(describing: previousState)) -> starting")
            try await support.store.save(workspace)
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            if !isRunning {
                await support.clearStaleSessionMarkers(for: containerName)
            }
            if let imageReference = attempt.template.generatedImageReference(for: workspace.id) {
                let imageLease = try support.acquireImageLease(for: imageReference)
                defer { imageLease.release() }
                try await support.cleanupGeneratedImage(template: attempt.template, workspace: workspace)
            }

            workspace = try await support.waitForReadiness(
                workspace,
                template: attempt.template,
                operationID: operationID,
                startedAt: startedAt,
                onEvent: onEvent
            )
            try await support.store.completeInitialCreation(workspace, attemptToken: attempt.token)
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
            await support.recordStage(
                workspace: workspace, operationID: operationID, stage: .ready,
                message: "Workspace is ready after resuming", outcome: .succeeded
            )
            support.logger.info("[action] \(containerName): resumed incomplete creation")
            return workspace
        } catch let error as Workspace.WorkspaceError where support.isReadinessTimeout(error) {
            await support.recordFailure(
                workspace: workspace, operationID: operationID, message: "Workspace readiness timed out", error: error
            )
            await support.emitRecovery(
                workspace: workspace,
                operationID: operationID,
                context: .recreation,
                error: error,
                to: onEvent
            )
            throw error
        } catch is CancellationError {
            let cancellation = Workspace.WorkspaceError.containerCommandFailed(
                command: "resume",
                reason: "Workspace creation recovery was cancelled. You can retry the incomplete creation."
            )
            _ = await support.persistFailure(
                workspace, error: cancellation, containerIsRunning: containerIsRunning, onEvent: onEvent
            )
            await support.recordFailure(
                workspace: workspace, operationID: operationID, message: "Workspace recovery cancelled", error: cancellation
            )
            throw CancellationError()
        } catch {
            let failure = support.normalizedError(error, fallback: .containerStartFailed(reason: error.localizedDescription))
            _ = await support.persistFailure(
                workspace, error: failure, containerIsRunning: containerIsRunning, onEvent: onEvent
            )
            await support.recordFailure(
                workspace: workspace, operationID: operationID, message: "Workspace recovery failed", error: failure
            )
            throw error
        }
    }
}
