import AgentBottleContracts
import Foundation
import OSLog

/// Orchestrates initial Workspace creation and the recipe build.
struct WorkspaceProvisioningFlow: Sendable {
    private let support: WorkspaceLifecycleSupport
    private let recipeProvisioner: any RecipeProvisioningPort

    init(
        support: WorkspaceLifecycleSupport,
        recipeProvisioner: any RecipeProvisioningPort
    ) {
        self.support = support
        self.recipeProvisioner = recipeProvisioner
    }

    func create(
        workspace initialWorkspace: Workspace,
        template: CapturedWorkspaceTemplate,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        let operationID = UUID()
        let startedAt = Date()
        let containerName = initialWorkspace.containerName
        var workspace = initialWorkspace
        var attempt: WorkspaceCreationAttempt?
        var containerIsRunning = false

        support.logger.info("[action] \(containerName): creating")
        do {
            attempt = try await support.store.persistInitialCreation(workspace, template: template)
            await support.emit(.workspaceUpdated(workspace), to: onEvent)

            try workspace.transition(to: .installing)
            support.logger.info("[lifecycle] \(containerName): creating -> installing")
            try await support.store.save(workspace)
            await support.emit(.workspaceUpdated(workspace), to: onEvent)

            await support.recordStage(
                workspace: workspace,
                operationID: operationID,
                stage: .preparingBuild,
                message: "Preparing build"
            )
            await support.emitProgress(
                workspaceID: workspace.id,
                operationID: operationID,
                stage: .preparingBuild,
                startedAt: startedAt,
                to: onEvent
            )

            do {
                let imageLease = try support.acquireImageLease(for: template.imageReference)
                defer { imageLease.release() }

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

                let provisionResult = try await provision(
                    template: template,
                    containerName: containerName,
                    workspace: workspace,
                    operationID: operationID,
                    onEvent: onEvent
                )
                guard provisionResult.succeeded else {
                    throw provisionResult.failureError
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
                try await support.runtime.create(
                    name: containerName,
                    workspaceID: workspace.id,
                    projectPath: workspace.projectPath.path,
                    mountPoint: template.workspaceMountPoint,
                    cpus: template.resources.cpus,
                    memory: template.resources.memory,
                    image: template.imageReference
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
                try await support.runtime.start(name: containerName)
                containerIsRunning = true
                try workspace.transition(to: .starting)
                support.logger.info("[lifecycle] \(containerName): installing -> starting")
                try await support.store.save(workspace)
                await support.emit(.workspaceUpdated(workspace), to: onEvent)
                await support.clearStaleSessionMarkers(for: containerName)
                try await support.cleanupGeneratedImage(template: template, workspace: workspace)
            }

            let readyWorkspace = try await support.waitForReadiness(
                workspace,
                template: template,
                operationID: operationID,
                startedAt: startedAt,
                onEvent: onEvent
            )
            workspace = readyWorkspace
            guard let attempt else {
                throw Workspace.WorkspaceError.containerCommandFailed(
                    command: "creation persistence",
                    reason: "The initial creation record is no longer available."
                )
            }
            try await support.store.completeInitialCreation(workspace, attemptToken: attempt.token)
            await support.emit(.workspaceUpdated(workspace), to: onEvent)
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
            support.logger.info("[action] \(containerName): created")
            return workspace
        } catch let error as Workspace.WorkspaceError where support.isReadinessTimeout(error) {
            await support.recordFailure(
                workspace: workspace, operationID: operationID, message: "Workspace readiness timed out", error: error
            )
            await support.emitRecovery(
                workspace: workspace,
                operationID: operationID,
                context: .creation,
                error: error,
                to: onEvent
            )
            throw error
        } catch is CancellationError {
            if attempt != nil {
                let cancellation = Workspace.WorkspaceError.containerCommandFailed(
                    command: "create",
                    reason: "Workspace creation was cancelled. You can retry the incomplete creation."
                )
                let failed = await support.persistFailure(
                    workspace, error: cancellation, containerIsRunning: containerIsRunning, onEvent: onEvent
                )
                await support.recordFailure(
                    workspace: failed,
                    operationID: operationID,
                    message: "Workspace creation was cancelled",
                    error: cancellation
                )
            }
            throw CancellationError()
        } catch {
            if attempt != nil {
                let workspaceError = support.normalizedError(error, fallback: .containerCreateFailed(reason: error.localizedDescription))
                let failed = await support.persistFailure(
                    workspace, error: workspaceError, containerIsRunning: containerIsRunning, onEvent: onEvent
                )
                await support.recordFailure(
                    workspace: failed,
                    operationID: operationID,
                    message: "Workspace creation failed",
                    error: workspaceError
                )
            }
            support.logger.error("[action] \(containerName): creation failed: \(error.localizedDescription)")
            throw error
        }
    }

    func provision(
        template: CapturedWorkspaceTemplate,
        containerName: String,
        workspace: Workspace,
        operationID: UUID,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> BuildTranscript {
        let output = AsyncStream<String>.makeStream()
        let provisioner = recipeProvisioner

        return try await withThrowingTaskGroup(of: BuildTranscript.self) { group in
            group.addTask {
                defer { output.continuation.finish() }
                return try await provisioner.provision(
                    template: template,
                    containerName: containerName,
                    onProgress: { line in
                        output.continuation.yield(line)
                    }
                )
            }

            var receivedBuildOutput = false
            for await line in output.stream {
                try Task.checkCancellation()
                let entry = await support.recordBuildHistory(BuildHistoryEntry(
                    workspaceID: workspace.id,
                    operationID: operationID,
                    level: .info,
                    category: .build,
                    message: line
                ))
                await support.emit(.buildOutput(entry), to: onEvent)
                receivedBuildOutput = true
            }

            guard let result = try await group.next() else {
                throw Workspace.WorkspaceError.containerCommandFailed(
                    command: "container build",
                    reason: "The build operation ended without a result."
                )
            }
            try Task.checkCancellation()
            await recordBuildTranscript(
                result,
                workspace: workspace,
                operationID: operationID,
                includeStderr: !receivedBuildOutput || result.stderrTruncated
            )
            return result
        }
    }

    private func recordBuildTranscript(
        _ transcript: BuildTranscript,
        workspace: Workspace,
        operationID: UUID,
        includeStderr: Bool
    ) async {
        if !transcript.stdout.isEmpty {
            await support.recordBuildHistory(BuildHistoryEntry(
                workspaceID: workspace.id,
                operationID: operationID,
                level: .info,
                category: .build,
                message: transcript.stdout
            ))
        }
        if includeStderr, !transcript.stderr.isEmpty {
            await support.recordBuildHistory(BuildHistoryEntry(
                workspaceID: workspace.id,
                operationID: operationID,
                level: transcript.succeeded ? .warning : .error,
                category: .build,
                message: transcript.stderr
            ))
        }
    }
}
