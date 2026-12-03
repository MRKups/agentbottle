import AgentBottleContracts
import Foundation
import OSLog

/// Shared lifecycle helpers used across provisioning and session orchestration flows.
struct WorkspaceLifecycleSupport: Sendable {
    let logger: Logger
    let runtime: any ContainerRuntimePort
    let imageBuilder: any ImageBuilderPort
    let store: any WorkspaceStorePort
    let locks: any WorkspaceLockPort
    let onReadinessDiagnostic: @Sendable (UUID, ReadinessPhase) async -> Void
    let clearReadinessDiagnostics: @Sendable (UUID) async -> Void
    let consumeReadinessDiagnostics: @Sendable (UUID) async -> [ReadinessAttemptDiagnostic]
    let registerPendingRecovery: @Sendable (Workspace.ID, UUID) async -> Void

    func storedWorkspace(for workspaceID: Workspace.ID) async throws -> Workspace {
        let workspaces = try await store.load()
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }) else {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "lifecycle",
                reason: "The Workspace is no longer available."
            )
        }
        return workspace
    }

    func runtimeContainer(
        for workspace: Workspace,
        matching expected: ContainerInstanceIdentity? = nil,
        timeout: TimeInterval = 10
    ) async throws -> ContainerRuntimeInfo? {
        let containers = try await runtime.list(timeout: timeout)
        return try runtimeContainer(for: workspace, in: containers, matching: expected)
    }

    func runtimeContainer(
        for workspace: Workspace,
        in containers: [ContainerRuntimeInfo],
        named containerID: String? = nil,
        matching expected: ContainerInstanceIdentity? = nil
    ) throws -> ContainerRuntimeInfo? {
        let name = containerID ?? workspace.containerName
        guard let container = containers.first(where: { $0.name == name }) else { return nil }
        guard container.belongs(to: workspace, containerID: name), expected.map({ $0 == container.identity }) ?? true else {
            logger.error("[lifecycle] \(name): container ownership could not be verified")
            throw Workspace.WorkspaceError.containerOwnershipUnverified
        }
        return container
    }

    func removeStagedReplacement(
        for workspace: Workspace,
        attempt: WorkspaceCreationAttempt,
        inventory: [ContainerRuntimeInfo]? = nil
    ) async throws {
        let containers: [ContainerRuntimeInfo]
        if let inventory {
            containers = inventory
        } else {
            containers = try await runtime.list(timeout: 10)
        }
        for replacement in try stagedReplacements(for: workspace, attempt: attempt, in: containers) {
            _ = try await runtime.delete(name: replacement.name)
        }
    }

    func stagedReplacements(
        for workspace: Workspace,
        attempt: WorkspaceCreationAttempt,
        in containers: [ContainerRuntimeInfo]
    ) throws -> [ContainerRuntimeInfo] {
        var candidates = [Workspace.containerID(for: attempt.token)]
        if workspace.runtimeContainerID == nil {
            candidates.append(workspace.legacyReplacementContainerID(for: attempt.token))
        }
        return try candidates.filter { $0 != workspace.containerName }.compactMap { name in
            try runtimeContainer(for: workspace, in: containers, named: name)
        }
    }

    func removeRetiredContainer(for workspace: Workspace) async throws {
        guard let expected = workspace.retiredContainer, expected.name != workspace.containerName else { return }
        let containers = try await runtime.list(timeout: 10)
        if try runtimeContainer(for: workspace, in: containers, named: expected.name, matching: expected) != nil {
            _ = try await runtime.delete(name: expected.name)
        }
    }

    func acquireWorkspaceLease(for workspaceID: Workspace.ID) throws -> any WorkspaceLeaseToken {
        do {
            return try locks.acquireWorkspaceLeaseToken(for: workspaceID)
        } catch {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "lifecycle lease",
                reason: error.localizedDescription
            )
        }
    }

    func acquireImageLease(for imageReference: String) throws -> any WorkspaceLeaseToken {
        do {
            return try locks.acquireImageLeaseToken(for: imageReference)
        } catch {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "image build lease",
                reason: error.localizedDescription
            )
        }
    }

    func cleanupGeneratedImage(
        template: CapturedWorkspaceTemplate,
        workspace: Workspace
    ) async throws {
        guard let imageReference = template.generatedImageReference(for: workspace.id) else {
            return
        }
        _ = try await imageBuilder.deleteGeneratedImage(reference: imageReference)
    }

    func clearStaleSessionMarkers(for containerName: String) async {
        logger.info("[guest] \(containerName): clearing stale session markers")
        do {
            _ = try await runtime.exec(name: containerName, command: Self.staleSessionMarkerCleanupCommand)
            logger.info("[guest] \(containerName): cleared stale session markers")
        } catch {
            logger.warning("[guest] \(containerName): clearing stale session markers failed: \(error.localizedDescription)")
        }
    }

    static let staleSessionMarkerCleanupCommand = [
        "find", "/tmp", "-maxdepth", "1", "-regextype", "posix-extended",
        "-type", "d", "-empty", "-regex", "/tmp/\(AppConstants.sessionMarkerPrefix)[0-9a-f]{32}", "-delete",
    ]

    func waitForReadiness(
        _ initialWorkspace: Workspace,
        template: CapturedWorkspaceTemplate,
        operationID: UUID,
        startedAt: Date,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async throws -> Workspace {
        var workspace = initialWorkspace
        await clearReadinessDiagnostics(operationID)
        await emitProgress(
            workspaceID: workspace.id,
            operationID: operationID,
            stage: .waitingForVM,
            startedAt: startedAt,
            to: onEvent
        )
        do {
            _ = try await runtime.waitForReady(
                name: workspace.containerName,
                onProgress: { phase in
                    await onReadinessDiagnostic(operationID, phase)
                }
            )
            await emitProgress(
                workspaceID: workspace.id,
                operationID: operationID,
                stage: .checkingTool,
                startedAt: startedAt,
                to: onEvent
            )
            try await waitForTool(in: workspace, template: template)
        } catch let error as Workspace.WorkspaceError where isReadinessTimeout(error) {
            throw error
        } catch {
            await clearReadinessDiagnostics(operationID)
            throw error
        }
        workspace.isProvisioned = true
        if workspace.state != .running {
            try workspace.transition(to: .running)
            logger.info("[lifecycle] \(workspace.containerName): starting -> running")
        }
        await clearReadinessDiagnostics(operationID)
        return workspace
    }

    func waitForTool(in workspace: Workspace, template: CapturedWorkspaceTemplate) async throws {
        guard let check = template.toolCheck else {
            throw Workspace.WorkspaceError.agentInstallationFailed(reason: "The saved recipe has no launch command.")
        }
        try await runtime.waitForTool(name: workspace.containerName, check: check)
    }

    func persistFailure(
        _ workspace: Workspace,
        error: Workspace.WorkspaceError,
        containerIsRunning: Bool = false,
        onEvent: WorkspaceLifecycleEventHandler?
    ) async -> Workspace {
        var failed = workspace
        do {
            let previousState = failed.state
            try failed.transition(to: .error(error))
            if containerIsRunning { failed.hasRunningContainerAfterFailure = true }
            logger.error("[lifecycle] \(failed.containerName): \(String(describing: previousState)) -> error (\(error.localizedDescription))")
            try await store.save(failed)
            await emit(.workspaceUpdated(failed), to: onEvent)
        } catch {
            logger.error("[lifecycle] \(failed.containerName): recording failure state failed: \(error.localizedDescription)")
        }
        return failed
    }

    func emitRecovery(
        workspace: Workspace,
        operationID: UUID,
        context: WorkspaceLifecycleRecovery.Context,
        error: Workspace.WorkspaceError,
        to handler: WorkspaceLifecycleEventHandler?
    ) async {
        let diagnostics = await consumeReadinessDiagnostics(operationID)
        let canRecreate: Bool
        do {
            canRecreate = try await store.incompleteCreationAttempt(for: workspace.id) != nil
        } catch {
            logger.error("[io] \(workspace.containerName): checking incomplete creation during recovery failed: \(error.localizedDescription)")
            canRecreate = false
        }
        await registerPendingRecovery(workspace.id, operationID)
        await emit(
            .recovery(WorkspaceLifecycleRecovery(
                workspaceID: workspace.id,
                operationID: operationID,
                context: context,
                error: error,
                canRecreate: canRecreate,
                readinessDiagnostics: diagnostics
            )),
            to: handler
        )
    }

    func emitProgress(
        workspaceID: Workspace.ID,
        operationID: UUID,
        stage: WorkspaceBuildStage,
        startedAt: Date,
        to handler: WorkspaceLifecycleEventHandler?
    ) async {
        await emit(
            .progress(WorkspaceBuildProgress(
                workspaceID: workspaceID,
                operationID: operationID,
                stage: stage,
                startedAt: startedAt
            )),
            to: handler
        )
    }

    func emit(_ event: WorkspaceLifecycleEvent, to handler: WorkspaceLifecycleEventHandler?) async {
        guard let handler else { return }
        await handler(event)
    }

    func recordStage(
        workspace: Workspace,
        operationID: UUID,
        stage: WorkspaceBuildStage,
        message: String,
        outcome: BuildHistoryOutcome? = nil
    ) async {
        _ = await recordBuildHistory(BuildHistoryEntry(
            workspaceID: workspace.id,
            operationID: operationID,
            level: .info,
            category: .lifecycle,
            message: message,
            stage: stage,
            outcome: outcome
        ))
    }

    func recordFailure(
        workspace: Workspace,
        operationID: UUID,
        message: String,
        error: Workspace.WorkspaceError
    ) async {
        _ = await recordBuildHistory(BuildHistoryEntry(
            workspaceID: workspace.id,
            operationID: operationID,
            level: .error,
            category: .lifecycle,
            message: message,
            stage: .failed,
            outcome: .failed,
            failureReason: error.errorDescription
        ))
    }

    @discardableResult
    func recordBuildHistory(_ entry: BuildHistoryEntry) async -> BuildHistoryEntry {
        do {
            return try await store.appendBuildHistory(entry)
        } catch {
            logger.error("[io] \(entry.workspaceID.uuidString): recording build history failed: \(error.localizedDescription)")
            return entry
        }
    }

    func normalizedError(
        _ error: Error,
        fallback: @autoclosure () -> Workspace.WorkspaceError
    ) -> Workspace.WorkspaceError {
        if let workspaceError = error as? Workspace.WorkspaceError {
            return workspaceError
        }
        return fallback()
    }

    func isReadinessTimeout(_ error: Workspace.WorkspaceError) -> Bool {
        if case .readinessTimedOut = error { return true }
        return false
    }
}
