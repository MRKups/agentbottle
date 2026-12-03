import Foundation
import Testing
import AgentBottleContracts
@testable import AgentBottleCore

@Suite struct WorkspaceLifecycleCoreInMemoryTests {
    @Test func createTransitionsToRunningAndCompletesAttemptInMemory() async throws {
        let store = InMemoryWorkspaceStore()
        let runtime = InMemoryContainerRuntime()
        let builder = InMemoryImageBuilder()
        let recipeProvisioner = InMemoryRecipeProvisioner(builder: builder)
        let guestProbe = InMemoryGuestProbe()
        let locks = InMemoryWorkspaceLocks()

        let coordinator = WorkspaceLifecycleCoordinator(
            runtime: runtime,
            imageBuilder: builder,
            store: store,
            recipeProvisioner: recipeProvisioner,
            guestProbe: guestProbe,
            locks: locks
        )

        let recipe = makeRecipe()
        let requestedMemory = try #require(MemoryQuantity(gigabytes: 2))
        let hostMemory = try #require(MemoryQuantity(gigabytes: 16))
        let request = WorkspaceCreationRequest(
            id: try #require(UUID(uuidString: "a1b2c3d4-1000-4000-8000-000000000001")),
            name: "Core Test",
            projectPath: URL.temporaryDirectory,
            cpus: 2,
            memory: requestedMemory
        )
        let hostCapacity = WorkspaceHostCapacity(
            cpus: 8,
            memory: hostMemory
        )
        let events = EventRecorder()

        let created = try await coordinator.create(
            recipe: recipe,
            request: request,
            hostCapacity: hostCapacity
        ) { event in
            await events.record(event)
        }

        #expect(created.state == .running)
        #expect(created.isProvisioned)
        #expect(try await store.incompleteCreationAttempt(for: created.id) == nil)
        #expect(await builder.deletedImages() == [created.imageTag])
        #expect(await runtime.createdNames() == [created.containerName])
        #expect(await runtime.startedNames() == [created.containerName])
        #expect(try await store.buildHistory(for: created.id).contains { $0.stage == .ready && $0.outcome == .succeeded })
        #expect(await events.stages().contains(.ready))

        let second = try await coordinator.create(
            recipe: recipe,
            request: WorkspaceCreationRequest(
                id: try #require(UUID(uuidString: "a1b2c3d4-1000-4000-8000-000000000002")),
                name: request.name,
                projectPath: request.projectPath,
                cpus: request.cpus,
                memory: request.memory
            ),
            hostCapacity: hostCapacity
        )
        #expect(created.runtimeContainerID == "agentbottle-a1b2c3d4-1000-4000-8000-000000000001")
        #expect(second.runtimeContainerID == "agentbottle-a1b2c3d4-1000-4000-8000-000000000002")
        #expect(await runtime.createdNames() == [created.containerName, second.containerName])
        #expect(await runtime.startedNames() == [created.containerName, second.containerName])
        #expect(try await runtime.isContainerRunning(name: created.containerName))
        #expect(try await runtime.isContainerRunning(name: second.containerName))
    }

    @Test func readinessTimeoutEmitsRecoveryAndRetryCompletesCreation() async throws {
        let store = InMemoryWorkspaceStore()
        let runtime = InMemoryContainerRuntime()
        await runtime.setReadinessFailuresRemaining(1)
        let builder = InMemoryImageBuilder()
        let coordinator = WorkspaceLifecycleCoordinator(
            runtime: runtime,
            imageBuilder: builder,
            store: store,
            recipeProvisioner: InMemoryRecipeProvisioner(builder: builder),
            guestProbe: InMemoryGuestProbe(),
            locks: InMemoryWorkspaceLocks()
        )

        let template = try makeTemplate()
        let workspace = Workspace(
            id: UUID(),
            name: "Timeout Workspace",
            state: .creating,
            recipeID: template.recipeID,
            projectPath: URL.temporaryDirectory,
            mountPoint: template.workspaceMountPoint,
            cpus: template.resources.cpus,
            memoryMB: template.resources.memory.megabytes,
            imageTag: template.imageReference,
            baseImage: template.build.baseImage
        )
        let events = EventRecorder()

        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.create(workspace: workspace, template: template) { event in
                await events.record(event)
            }
        }

        let recovery = try #require(await events.recoveries().last)
        #expect(recovery.context == .creation)
        #expect(recovery.canRecreate == true)
        #expect(!recovery.readinessDiagnostics.isEmpty)

        // Stale recovery token must be rejected without mutating pending recovery.
        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.retryReadiness(
                workspaceID: workspace.id,
                recoveryOperationID: UUID()
            )
        }

        let recovered = try await coordinator.retryReadiness(
            workspaceID: workspace.id,
            recoveryOperationID: recovery.operationID
        )
        #expect(recovered.state == .running)
        #expect(try await store.incompleteCreationAttempt(for: workspace.id) == nil)
    }

    @Test func cancelReadinessAndRecreateHandleIncompleteCreation() async throws {
        let store = InMemoryWorkspaceStore()
        let runtime = InMemoryContainerRuntime()
        await runtime.setReadinessFailuresRemaining(1)
        let builder = InMemoryImageBuilder()
        let coordinator = WorkspaceLifecycleCoordinator(
            runtime: runtime,
            imageBuilder: builder,
            store: store,
            recipeProvisioner: InMemoryRecipeProvisioner(builder: builder),
            guestProbe: InMemoryGuestProbe(),
            locks: InMemoryWorkspaceLocks()
        )

        let template = try makeTemplate()
        let workspace = Workspace(
            id: UUID(),
            name: "Cancel Recovery",
            state: .creating,
            recipeID: template.recipeID,
            projectPath: URL.temporaryDirectory,
            mountPoint: template.workspaceMountPoint,
            cpus: template.resources.cpus,
            memoryMB: template.resources.memory.megabytes,
            imageTag: template.imageReference,
            baseImage: template.build.baseImage
        )
        let events = EventRecorder()
        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.create(workspace: workspace, template: template) { event in
                await events.record(event)
            }
        }
        let firstRecovery = try #require(await events.recoveries().last)
        let originalID = "agentbottle-\(workspace.id.uuidString.lowercased())"
        let attempt = try #require(try await store.incompleteCreationAttempt(for: workspace.id))
        let replacementID = "agentbottle-\(attempt.token.uuidString.lowercased())"
        let cancelled = try await coordinator.cancelReadinessRecovery(
            workspaceID: workspace.id,
            recoveryOperationID: firstRecovery.operationID
        )
        if case .error(.readinessTimedOut) = cancelled.state {} else {
            Issue.record("Expected readiness timeout error state after cancel")
        }

        // Now timeout again on start -> retry, then recreate cleanly.
        await runtime.setReadinessFailuresRemaining(1)
        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.retry(workspaceID: workspace.id) { event in
                await events.record(event)
            }
        }
        let recreateRecovery = try #require(await events.recoveries().last)
        await runtime.setReadinessFailuresRemaining(1)
        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.recreate(
                workspaceID: workspace.id,
                recoveryOperationID: recreateRecovery.operationID,
                onEvent: { event in await events.record(event) }
            )
        }
        let afterFailure = try #require(try await store.load().first)
        #expect(afterFailure.containerName == originalID)
        #expect(try await runtime.isContainerRunning(name: originalID))
        #expect(!(await runtime.deletedNames()).contains(originalID))
        let newRecovery = try #require(await events.recoveries().last)
        #expect(newRecovery.operationID != recreateRecovery.operationID)
        let recreated = try await coordinator.recreate(
            workspaceID: workspace.id,
            recoveryOperationID: newRecovery.operationID
        )
        #expect(recreated.state == .running)
        #expect(recreated.runtimeContainerID == replacementID)
        #expect(await runtime.createdNames() == [originalID, replacementID, replacementID])
        #expect(try await runtime.isContainerRunning(name: recreated.containerName))
        #expect(try await store.load().first?.containerName == recreated.containerName)
        #expect(await runtime.deletedNames().contains(originalID))
    }

    @Test(arguments: [false, true])
    func quitAndDeleteUseTheIDOfAnInterruptedReplacement(legacyID: Bool) async throws {
        let store = InMemoryWorkspaceStore()
        let runtime = InMemoryContainerRuntime()
        let builder = InMemoryImageBuilder()
        let coordinator = WorkspaceLifecycleCoordinator(
            runtime: runtime,
            imageBuilder: builder,
            store: store,
            recipeProvisioner: InMemoryRecipeProvisioner(builder: builder),
            guestProbe: InMemoryGuestProbe(),
            locks: InMemoryWorkspaceLocks()
        )

        var workspace = makeStoredWorkspace(name: "Interrupted Recreate", state: .stopped)
        if !legacyID {
            workspace.runtimeContainerID = "agentbottle-\(workspace.id.uuidString.lowercased())"
        }
        let attempt = try await store.persistInitialCreation(workspace, template: makeTemplate())
        var staged = workspace
        try staged.transition(to: .starting)
        try staged.transition(to: .running)
        staged.runtimeContainerID = legacyID
            ? "\(workspace.containerName)-\(attempt.token.uuidString.lowercased())"
            : "agentbottle-\(attempt.token.uuidString.lowercased())"
        await runtime.seed([workspace, staged])

        #expect(try await coordinator.runningWorkspacesForShutdown().map(\.id) == [workspace.id])
        let report = try await coordinator.shutdownRunningWorkspaces()
        #expect(report.stoppedWorkspaceIDs == [workspace.id])
        #expect(report.failures.isEmpty)
        #expect(try await !runtime.isContainerRunning(name: staged.containerName))

        try await coordinator.delete(workspaceID: workspace.id)
        #expect(await runtime.deletedNames() == [staged.containerName, workspace.containerName])
        #expect(try await store.load().isEmpty)
    }

    @Test func workspaceValidatedRejectsOutOfBoundsAndAcceptsValidBoundaries() throws {
        let projectURL = URL(fileURLWithPath: "/tmp/project")
        #expect(throws: Workspace.WorkspaceInvariantError.emptyName) {
            _ = try Workspace.validated(
                name: "   ",
                recipeID: "opencode",
                projectPath: projectURL,
                imageTag: "agentbottle/opencode:1",
                baseImage: "ubuntu:26.04"
            )
        }
        #expect(throws: Workspace.WorkspaceInvariantError.nameTooLong(utf8Bytes: 65)) {
            _ = try Workspace.validated(
                name: String(repeating: "a", count: 65),
                recipeID: "opencode",
                projectPath: projectURL,
                imageTag: "agentbottle/opencode:1",
                baseImage: "ubuntu:26.04"
            )
        }
        #expect(throws: Workspace.WorkspaceInvariantError.cpusOutOfRange(Workspace.maxSupportedCPUs + 1)) {
            _ = try Workspace.validated(
                name: "Bad CPU",
                recipeID: "opencode",
                projectPath: projectURL,
                cpus: Workspace.maxSupportedCPUs + 1,
                imageTag: "agentbottle/opencode:1",
                baseImage: "ubuntu:26.04"
            )
        }
        #expect(throws: Workspace.WorkspaceInvariantError.memoryOutOfRangeMB(0)) {
            _ = try Workspace.validated(
                name: "Bad Memory",
                recipeID: "opencode",
                projectPath: projectURL,
                memoryMB: 0,
                imageTag: "agentbottle/opencode:1",
                baseImage: "ubuntu:26.04"
            )
        }

        let valid = try Workspace.validated(
            name: String(repeating: "a", count: 64),
            recipeID: "opencode",
            projectPath: projectURL,
            cpus: Workspace.maxSupportedCPUs,
            memoryMB: Workspace.maxSupportedMemoryMB,
            imageTag: "agentbottle/opencode:1",
            baseImage: "ubuntu:26.04"
        )
        #expect(valid.hasValidInvariants)
    }

    @Test func persistInitialCreationFailureDoesNotInvokeSaveOrLeaveOrphanRecord() async throws {
        let store = InMemoryWorkspaceStore()
        await store.setFailPersistInitialCreation(true)
        let runtime = InMemoryContainerRuntime()
        let builder = InMemoryImageBuilder()
        let coordinator = WorkspaceLifecycleCoordinator(
            runtime: runtime,
            imageBuilder: builder,
            store: store,
            recipeProvisioner: InMemoryRecipeProvisioner(builder: builder),
            guestProbe: InMemoryGuestProbe(),
            locks: InMemoryWorkspaceLocks()
        )

        let template = try makeTemplate()
        let workspace = Workspace(
            id: UUID(),
            name: "Persist Fail",
            state: .creating,
            recipeID: template.recipeID,
            projectPath: URL.temporaryDirectory,
            mountPoint: template.workspaceMountPoint,
            cpus: template.resources.cpus,
            memoryMB: template.resources.memory.megabytes,
            imageTag: template.imageReference,
            baseImage: template.build.baseImage
        )

        await #expect(throws: WorkspaceRepositoryError.self) {
            _ = try await coordinator.create(workspace: workspace, template: template)
        }
        #expect(await store.recordedSavedIDs().isEmpty)
        #expect(try await store.load().isEmpty)
    }

    @Test func stopOnNonRunningWorkspacePreservesPendingReadinessRecovery() async throws {
        let store = InMemoryWorkspaceStore()
        let runtime = InMemoryContainerRuntime()
        await runtime.setReadinessFailuresRemaining(1)
        let builder = InMemoryImageBuilder()
        let coordinator = WorkspaceLifecycleCoordinator(
            runtime: runtime,
            imageBuilder: builder,
            store: store,
            recipeProvisioner: InMemoryRecipeProvisioner(builder: builder),
            guestProbe: InMemoryGuestProbe(),
            locks: InMemoryWorkspaceLocks()
        )

        let template = try makeTemplate()
        let workspace = Workspace(
            id: UUID(),
            name: "Stop Preserves Recovery",
            state: .creating,
            recipeID: template.recipeID,
            projectPath: URL.temporaryDirectory,
            mountPoint: template.workspaceMountPoint,
            cpus: template.resources.cpus,
            memoryMB: template.resources.memory.megabytes,
            imageTag: template.imageReference,
            baseImage: template.build.baseImage
        )
        let events = EventRecorder()

        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.create(workspace: workspace, template: template) { event in
                await events.record(event)
            }
        }
        let recovery = try #require(await events.recoveries().last)
        // Ensure the runtime container is no longer running so stop rejects without consuming recovery.
        let persisted = try #require(try await store.load().first)
        await runtime.seed([persisted])

        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.stop(workspaceID: workspace.id, policy: .userInitiated)
        }

        let recovered = try await coordinator.retryReadiness(
            workspaceID: workspace.id,
            recoveryOperationID: recovery.operationID
        )
        #expect(recovered.state == .running)
    }

    // MARK: - Fixtures

    private func makeRecipe() -> BuildRecipe {
        BuildRecipe(
            id: "example-tool",
            metadata: RecipeMetadata(name: "Example Tool", summary: "Example summary"),
            build: RecipeBuild(script: ":\n"),
            launch: ["example"],
            resources: RecipeResources(
                cpu: .init(default: 2, min: 1, max: 8),
                memory: .init(unit: .gb, default: 2, min: 1, max: 16)
            )
        )
    }

    private func makeTemplate() throws -> CapturedWorkspaceTemplate {
        let templateMemory = try #require(MemoryQuantity(gigabytes: 2))
        return CapturedWorkspaceTemplate(
            recipeID: "example-tool",
            imageReference: CapturedWorkspaceTemplate.generatedImageReference(
                toolID: "example-tool",
                workspaceID: UUID()
            ),
            build: RecipeBuild(script: ":\n"),
            launch: ["example"],
            versionCommand: nil,
            workspaceMountPoint: "/workspace",
            resources: WorkspaceResourceAllocation(cpus: 2, memory: templateMemory)
        )
    }

    private func makeStoredWorkspace(
        name: String,
        id: UUID = UUID(),
        state: Workspace.WorkspaceState
    ) -> Workspace {
        Workspace(
            id: id,
            name: name,
            state: state,
            recipeID: "example-tool",
            projectPath: URL.temporaryDirectory,
            imageTag: "agentbottle/example-tool:\(id.uuidString.lowercased())",
            baseImage: "ubuntu:26.04"
        )
    }
}

private actor InMemoryWorkspaceStore: WorkspaceStorePort {
    private var workspaces: [Workspace.ID: Workspace] = [:]
    private var templates: [Workspace.ID: CapturedWorkspaceTemplate] = [:]
    private var attempts: [Workspace.ID: WorkspaceCreationAttempt] = [:]
    private var history: [BuildHistoryEntry] = []
    private var nextRecordID: Int64 = 1
    private var failPersistInitialCreation = false
    private var savedIDs: [UUID] = []

    func setFailPersistInitialCreation(_ shouldFail: Bool) {
        failPersistInitialCreation = shouldFail
    }

    func recordedSavedIDs() -> [UUID] {
        savedIDs
    }

    func load() async throws -> [Workspace] {
        Array(workspaces.values)
    }

    func save(_ workspace: Workspace) async throws {
        savedIDs.append(workspace.id)
        workspaces[workspace.id] = workspace.forPersistence()
    }

    func updateTerminalOverride(_ terminalOverride: String?, for workspaceID: UUID) async throws -> Bool {
        guard var workspace = workspaces[workspaceID] else { return false }
        workspace.terminalOverride = terminalOverride
        workspaces[workspaceID] = workspace
        return true
    }

    func updateLastObservedRuntimeDetails(_ details: WorkspaceRuntimeObservationUpdate, for workspaceID: UUID) async throws -> Bool {
        guard var workspace = workspaces[workspaceID] else { return false }
        if let kernel = details.kernelRelease { workspace.lastObservedKernelRelease = kernel }
        if let path = details.executablePath { workspace.lastObservedExecutablePath = path }
        if let version = details.toolVersion { workspace.lastObservedToolVersion = version }
        workspaces[workspaceID] = workspace
        return true
    }

    func clearLastObservedRuntimeDetails(for workspaceID: UUID) async throws -> Bool {
        guard var workspace = workspaces[workspaceID] else { return false }
        workspace.lastObservedKernelRelease = nil
        workspace.lastObservedExecutablePath = nil
        workspace.lastObservedToolVersion = nil
        workspaces[workspaceID] = workspace
        return true
    }

    func persistInitialCreation(
        _ workspace: Workspace,
        template: CapturedWorkspaceTemplate,
        attemptToken: UUID
    ) async throws -> WorkspaceCreationAttempt {
        if failPersistInitialCreation {
            throw WorkspaceRepositoryError.databaseOperationFailed("simulated initial persistence failure")
        }
        let attempt = WorkspaceCreationAttempt(
            workspaceID: workspace.id,
            token: attemptToken,
            template: template
        )
        workspaces[workspace.id] = workspace
        templates[workspace.id] = template
        attempts[workspace.id] = attempt
        return attempt
    }

    func incompleteCreationAttempt(for workspaceID: UUID) async throws -> WorkspaceCreationAttempt? {
        attempts[workspaceID]
    }

    func capturedTemplate(for workspaceID: UUID) async throws -> CapturedWorkspaceTemplate {
        guard let template = templates[workspaceID] else {
            throw WorkspaceRepositoryError.capturedTemplateNotFound
        }
        return template
    }

    func completeInitialCreation(_ workspace: Workspace, attemptToken: UUID) async throws {
        guard attempts[workspace.id]?.token == attemptToken else {
            throw WorkspaceRepositoryError.creationAttemptNotFound
        }
        workspaces[workspace.id] = workspace.forPersistence()
        attempts[workspace.id] = nil
    }

    func delete(_ id: UUID) async throws {
        workspaces[id] = nil
        templates[id] = nil
        attempts[id] = nil
    }

    func appendBuildHistory(_ entry: BuildHistoryEntry) async throws -> BuildHistoryEntry {
        let stored = BuildHistoryEntry(
            recordID: nextRecordID,
            workspaceID: entry.workspaceID,
            operationID: entry.operationID,
            timestamp: entry.timestamp,
            level: entry.level,
            category: entry.category,
            message: entry.message,
            stage: entry.stage,
            outcome: entry.outcome,
            failureReason: entry.failureReason
        )
        nextRecordID += 1
        history.insert(stored, at: 0)
        return stored
    }

    func buildHistory(for workspaceID: UUID) async throws -> [BuildHistoryEntry] {
        history.filter { $0.workspaceID == workspaceID }
    }

    func incompleteBuildOperationWorkspaceIDs() async throws -> [UUID] { [] }
    func finalizeInterruptedBuildOperations(for workspaceID: UUID) async throws {}
}

private actor InMemoryContainerRuntime: ContainerRuntimePort {
    nonisolated var containerPath: String { "/tmp/container" }

    private var created: [String] = []
    private var started: [String] = []
    private var deleted: [String] = []
    private var running: Set<String> = []
    private var ownerByName: [String: UUID] = [:]
    private var readinessFailuresRemaining = 0

    func setReadinessFailuresRemaining(_ count: Int) {
        readinessFailuresRemaining = count
    }

    func seed(_ workspaces: [Workspace]) {
        running = Set(workspaces.filter(\.hasRunningContainer).map(\.containerName))
        for workspace in workspaces {
            ownerByName[workspace.containerName] = workspace.id
        }
    }

    func createdNames() -> [String] { created }
    func startedNames() -> [String] { started }
    func deletedNames() -> [String] { deleted }

    func create(
        name: String,
        workspaceID: UUID,
        projectPath: String,
        mountPoint: String,
        cpus: Int,
        memory: MemoryQuantity,
        image: String
    ) async throws {
        created.append(name)
        ownerByName[name] = workspaceID
    }

    func start(name: String) async throws {
        started.append(name)
        running.insert(name)
    }

    func stop(name: String, timeout: TimeInterval) async throws {
        running.remove(name)
    }

    func delete(name: String) async throws -> ContainerDeleteResult {
        deleted.append(name)
        running.remove(name)
        ownerByName[name] = nil
        return .deleted
    }

    func list(timeout: TimeInterval, logging: ControlPlaneProbeLogging) async throws -> [ContainerRuntimeInfo] {
        ownerByName.map { name, id in
            ContainerRuntimeInfo(name: name, state: running.contains(name) ? .running : .stopped, workspaceLabel: id.uuidString)
        }
    }

    func exec(name: String, command: [String], timeout: TimeInterval) async throws -> String {
        ""
    }

    func isContainerRunning(name: String) async throws -> Bool {
        running.contains(name)
    }

    func waitForReady(
        name: String,
        maxRetries: Int,
        onProgress: (@Sendable (ReadinessPhase) async -> Void)?
    ) async throws -> [String] {
        if readinessFailuresRemaining > 0 {
            readinessFailuresRemaining -= 1
            if let onProgress {
                await onProgress(ReadinessPhase(
                    attempt: 1,
                    maxAttempts: maxRetries,
                    elapsed: 0.5,
                    stage: .waitingForBoot,
                    message: "simulated timeout"
                ))
            }
            throw Workspace.WorkspaceError.readinessTimedOut(reason: "simulated readiness timeout")
        }
        return []
    }

    func waitForTool(name: String, check: RecipeToolCheck) async throws {}
    func waitForSessionMarker(name: String, sessionID: String) async throws -> Bool { true }
}

private actor InMemoryImageBuilder: ImageBuilderPort {
    private var deleted: [String] = []

    func deletedImages() -> [String] { deleted }

    func build(
        tag: String,
        dockerfilePath: String,
        contextDir: String,
        buildArguments: [String: String],
        timeout: TimeInterval,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> BuildTranscript {
        onProgress?("step 1")
        return BuildTranscript(stdout: "built", stderr: "", exitCode: 0, timedOut: false)
    }

    func deleteGeneratedImage(reference: String) async throws -> ContainerImageDeleteResult {
        deleted.append(reference)
        return .deleted
    }
}

private struct InMemoryRecipeProvisioner: RecipeProvisioningPort {
    let builder: InMemoryImageBuilder

    func provision(
        template: CapturedWorkspaceTemplate,
        containerName: String,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> BuildTranscript {
        try await builder.build(
            tag: template.imageReference,
            dockerfilePath: "/tmp/Dockerfile",
            contextDir: "/tmp",
            buildArguments: [:],
            timeout: 60,
            onProgress: onProgress
        )
    }
}

private struct InMemoryGuestProbe: GuestProbePort {
    func observeRuntimeDetails(
        for workspace: Workspace,
        template: CapturedWorkspaceTemplate
    ) async throws -> WorkspaceRuntimeDetailsObservation {
        WorkspaceRuntimeDetailsObservation(
            kernel: .available("6.16.0-in-memory"),
            executablePath: .available("/usr/local/bin/example"),
            toolVersion: .available("1.0.0")
        )
    }
}

private struct InMemoryLeaseToken: WorkspaceLeaseToken {
    func release() {}
}

private struct InMemoryStorageLeaseToken: StorageLeaseToken {
    func downgradeToShared() throws {}
    func release() {}
}

private struct InMemoryWorkspaceLocks: WorkspaceLockPort {
    func acquireWorkspaceLeaseToken(for workspaceID: UUID) throws -> any WorkspaceLeaseToken {
        InMemoryLeaseToken()
    }

    func acquireImageLeaseToken(for imageReference: String) throws -> any WorkspaceLeaseToken {
        InMemoryLeaseToken()
    }

    func acquireStorageSharedLeaseToken() throws -> any StorageLeaseToken {
        InMemoryStorageLeaseToken()
    }

    func acquireStorageExclusiveLeaseToken() throws -> any StorageLeaseToken {
        InMemoryStorageLeaseToken()
    }
}


private actor EventRecorder {
    private var events: [WorkspaceLifecycleEvent] = []

    func record(_ event: WorkspaceLifecycleEvent) {
        events.append(event)
    }

    func stages() -> [WorkspaceBuildStage] {
        events.compactMap {
            guard case .progress(let progress) = $0 else { return nil }
            return progress.stage
        }
    }

    func recoveries() -> [WorkspaceLifecycleRecovery] {
        events.compactMap {
            guard case .recovery(let recovery) = $0 else { return nil }
            return recovery
        }
    }
}
