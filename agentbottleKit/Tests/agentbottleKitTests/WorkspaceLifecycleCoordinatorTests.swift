import Foundation
import os
import Testing
import AgentBottleContracts
@testable import AgentBottleCore
@testable import AgentBottleRuntime
@testable import AgentBottleStorage
import agentbottleKit

@Suite struct WorkspaceLifecycleCoordinatorTests {
    @Test func runtimeObservationPersistsSuccessfulFields() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .stopped)
        _ = try await repository.persistInitialCreation(
            workspace,
            template: try makeCoordinatorTemplate(workspaceID: workspace.id, versionCommand: ["example-tool", "--version"])
        )

        let executor = ProcessExecutor { _, arguments, _, _, _ in
            switch arguments {
            case ["ls", "--all", "--format", "json"]:
                return coordinatorSuccess(stdout: runtimeList(for: [workspace]))
            case ["exec", workspace.containerName, "uname", "-r"]:
                return coordinatorSuccess(stdout: "6.16.0-test\n")
            case ["exec", workspace.containerName] + RecipeToolCheck(executable: "example-tool").lookupArguments:
                return coordinatorSuccess(stdout: "/usr/local/bin/example-tool\n")
            case ["exec", workspace.containerName, "example-tool", "--version"]:
                return coordinatorSuccess(stdout: "1.2.3\n")
            default:
                return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
            }
        }
        let containerService = ContainerService(containerPath: "/tmp/container", processExecutor: executor)
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        let observation = try await coordinator.observeRuntimeDetails(for: workspace.id)

        #expect(observation.kernel == .available("6.16.0-test"))
        #expect(observation.executablePath == .available("/usr/local/bin/example-tool"))
        #expect(observation.toolVersion == .available("1.2.3"))
        let persisted = try #require(await repository.load().first)
        #expect(persisted.lastObservedKernelRelease == "6.16.0-test")
        #expect(persisted.lastObservedExecutablePath == "/usr/local/bin/example-tool")
        #expect(persisted.lastObservedToolVersion == "1.2.3")
        #expect(persisted.state == .stopped)
    }

    @Test func stopPublishesStoppedOnlyAfterTheRuntimeStops() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .running)
        try await repository.save(workspace)

        let states = OSAllocatedUnfairLock(initialState: [Workspace.WorkspaceState]())
        let stopEntered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let allowStopToFinish = AsyncStream<Void>.makeStream()
        let executor = ProcessExecutor { _, arguments, _, _, _ in
            if arguments == ["ls", "--all", "--format", "json"] {
                return coordinatorSuccess(stdout: runtimeList(for: [workspace]))
            }
            if arguments == ["stop", workspace.containerName] {
                stopEntered.continuation.yield()
                for await _ in allowStopToFinish.stream {}
                return coordinatorSuccess()
            }
            return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
        }
        let containerService = ContainerService(containerPath: "/tmp/container", processExecutor: executor)
        let leaseService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: leaseService
        )

        async let stop = {
            defer { stopEntered.continuation.finish() }
            return try await coordinator.stop(workspaceID: workspace.id) { event in
                if case .workspaceUpdated(let updated) = event {
                    states.withLock { $0.append(updated.state) }
                }
            }
        }()
        var arrivals = stopEntered.stream.makeAsyncIterator()
        let entered: Void? = await arrivals.next()
        #expect(entered != nil)
        #expect(states.withLock { $0 } == [.stopping])
        allowStopToFinish.continuation.finish()
        let stopped = try await stop
        #expect(stopped.state == .stopped)
        #expect(states.withLock { $0 } == [.stopping, .stopped])
    }

    @Test func stopFailurePersistsATypedErrorAfterTheRuntimeFails() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .running)
        try await repository.save(workspace)

        let executor = ProcessExecutor { _, arguments, timeout, _, _ in
            if arguments == ["ls", "--all", "--format", "json"] {
                return coordinatorSuccess(stdout: runtimeList(for: [workspace]))
            }
            if arguments == ["stop", workspace.containerName] {
                #expect(timeout == 120)
                return coordinatorFailure("runtime refused stop")
            }
            return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
        }
        let containerService = ContainerService(containerPath: "/tmp/container", processExecutor: executor)
        let leaseService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: leaseService
        )

        let failure: Workspace.WorkspaceError
        do {
            _ = try await coordinator.stop(workspaceID: workspace.id)
            Issue.record("Expected the runtime stop refusal to reach the caller")
            return
        } catch let error as Workspace.WorkspaceError {
            failure = error
        }
        guard case .containerStopFailed(let reason) = failure else {
            Issue.record("Expected a typed container stop error")
            return
        }
        #expect(reason.contains("runtime refused stop"))
        let persisted = try #require(try await repository.load().first)
        #expect(persisted.state == .error(failure))
    }

    @Test func gracefulShutdownReconcilesThenContinuesAfterAnIndividualStopFailure() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let firstWorkspace = makeCoordinatorWorkspace(
            name: "First", state: .stopped, createdAt: Date(timeIntervalSince1970: 200)
        )
        let secondWorkspace = makeCoordinatorWorkspace(
            name: "Second", state: .running, createdAt: Date(timeIntervalSince1970: 100)
        )
        try await repository.save(firstWorkspace)
        try await repository.save(secondWorkspace)
        let timeline = CoordinatorTimeline()
        let executor = ProcessExecutor { _, arguments, timeout, _, _ in
            if arguments == ["ls", "--all", "--format", "json"] {
                await timeline.record("runtime:list")
                return coordinatorSuccess(stdout: runtimeList(for: [firstWorkspace, secondWorkspace]))
            }
            if arguments == ["stop", firstWorkspace.containerName] {
                await timeline.record("runtime:stop:first:\(timeout)")
                return coordinatorFailure("first stop failed")
            }
            if arguments == ["stop", secondWorkspace.containerName] {
                await timeline.record("runtime:stop:second:\(timeout)")
                return coordinatorSuccess()
            }
            return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
        }
        let containerService = ContainerService(containerPath: "/tmp/container", processExecutor: executor)
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        let report = try await coordinator.shutdownRunningWorkspaces()

        #expect(report.stoppedWorkspaceIDs == [secondWorkspace.id])
        #expect(report.failures.count == 1)
        #expect(report.failures.first?.workspaceID == firstWorkspace.id)
        let entries = await timeline.values()
        let initialList = try #require(entries.firstIndex(of: "runtime:list"))
        let firstStop = try #require(entries.firstIndex { $0.hasPrefix("runtime:stop:first:") })
        let secondStop = try #require(entries.firstIndex { $0.hasPrefix("runtime:stop:second:") })
        let firstTimeout = try #require(Double(entries[firstStop].dropFirst("runtime:stop:first:".count)))
        let secondTimeout = try #require(Double(entries[secondStop].dropFirst("runtime:stop:second:".count)))
        #expect(firstTimeout > 0 && firstTimeout <= 30)
        #expect(secondTimeout > 0 && secondTimeout < firstTimeout)
        #expect(initialList < firstStop)
        #expect(firstStop < secondStop)
    }

    @Test(arguments: [false, true])
    func lifecycleLeavesASameNameContainerWithDifferentOwnershipAlone(isRunning: Bool) async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .running)
        try await repository.save(workspace)
        let otherOwner = UUID()
        let state = isRunning ? "running" : "stopped"
        let response = """
        [{"id":"\(workspace.containerName)","status":{"state":"\(state)"},"configuration":{
        "labels":{"\(AppConstants.workspaceIDLabel)":"\(otherOwner)"},
        "image":{"reference":"docker.io/\(workspace.imageTag)"}}}]
        """
        await confirmation("No runtime mutation", expectedCount: 0) { mutated in
            let service = ContainerService(
                containerPath: "/tmp/container",
                processExecutor: ProcessExecutor { _, arguments, _, _, _ in
                    if arguments == ["ls", "--all", "--format", "json"] {
                        return coordinatorSuccess(stdout: response)
                    }
                    mutated()
                    return coordinatorSuccess()
                }
            )
            let coordinator = WorkspaceLifecycleCoordinator(
                containerService: service,
                repository: repository,
                leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
            )

            if isRunning {
                await #expect(throws: Workspace.WorkspaceError.containerOwnershipUnverified) {
                    _ = try await coordinator.stop(workspaceID: workspace.id)
                }
                await #expect(throws: Workspace.WorkspaceError.containerOwnershipUnverified) {
                    try await coordinator.delete(workspaceID: workspace.id)
                }
            } else {
                await #expect(throws: Workspace.WorkspaceError.containerOwnershipUnverified) {
                    _ = try await coordinator.start(workspaceID: workspace.id)
                }
            }
        }
        #expect(try await repository.load().map(\.id) == [workspace.id])
    }

    @Test func sharingResolvesLinksAndRejectsPrivateFoldersBeforeBuilding() throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let project = directory.appending(path: "Project with spaces", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let shortcut = directory.appending(path: "project-link")
        try FileManager.default.createSymbolicLink(at: shortcut, withDestinationURL: project)
        #expect(try WorkspaceProjectFolder.resolve(shortcut).path == project.resolvingSymlinksInPath().path)

        let privateLink = directory.appending(path: "private-link")
        try FileManager.default.createSymbolicLink(at: privateLink, withDestinationURL: URL(fileURLWithPath: "/"))
        #expect(throws: WorkspaceProjectFolderError.protectedFolder) {
            try WorkspaceProjectFolder.resolve(privateLink)
        }
        #expect(throws: WorkspaceProjectFolderError.protectedFolder) {
            try WorkspaceProjectFolder.resolve(FileManager.default.homeDirectoryForCurrentUser)
        }
        #expect(throws: WorkspaceProjectFolderError.unavailable) {
            try WorkspaceProjectFolder.resolve(directory.appending(path: "missing"))
        }
    }

    @Test func readinessTimeoutEmitsTypedStartRecovery() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .creating)
        let template = try makeCoordinatorTemplate(workspaceID: workspace.id)
        let attempt = try await repository.persistInitialCreation(workspace, template: template)
        var storedWorkspace = workspace
        try storedWorkspace.transition(to: .starting)
        try storedWorkspace.transition(to: .stopped)
        try await repository.completeInitialCreation(storedWorkspace, attemptToken: attempt.token)

        let script = ReadinessTimeoutScript(workspace: workspace)
        let executor = ProcessExecutor { _, arguments, _, _, _ in
            await script.execute(arguments)
        }
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: executor,
            retryDelay: RetryDelay { _ in }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )
        let recoveryRecorder = RecoveryRecorder()

        do {
            _ = try await coordinator.start(workspaceID: workspace.id) { event in
                if case .recovery(let recovery) = event {
                    await recoveryRecorder.record(recovery)
                }
            }
            Issue.record("Expected readiness to time out")
        } catch let error as Workspace.WorkspaceError {
            guard case .readinessTimedOut = error else {
                Issue.record("Expected readiness timeout, got \(error.localizedDescription)")
                return
            }
        }

        let recoveries = await recoveryRecorder.values()
        #expect(recoveries.count == 1)
        #expect(recoveries.first?.context == .start)
        #expect(recoveries.first?.workspaceID == workspace.id)
        #expect(recoveries.first?.canRecreate == false)
        #expect(!(recoveries.first?.readinessDiagnostics.isEmpty ?? true))

        let recovery = try #require(recoveries.first)
        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.cancelReadinessRecovery(
                workspaceID: workspace.id,
                recoveryOperationID: UUID()
            )
        }

        _ = try await coordinator.cancelReadinessRecovery(
            workspaceID: workspace.id,
            recoveryOperationID: recovery.operationID
        )
        let persisted = try await repository.load()
        guard case .error = persisted.first?.state else {
            Issue.record("Expected the matching recovery to transition the workspace to an error state")
            return
        }
    }

    @Test func readinessRetryRestartsAWorkspaceThatStoppedAfterTheOriginalAttempt() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .creating)
        let template = try makeCoordinatorTemplate(workspaceID: workspace.id)
        let attempt = try await repository.persistInitialCreation(workspace, template: template)
        var storedWorkspace = workspace
        try storedWorkspace.transition(to: .starting)
        try storedWorkspace.transition(to: .stopped)
        try await repository.completeInitialCreation(storedWorkspace, attemptToken: attempt.token)

        let script = ReadinessTimeoutScript(workspace: workspace)
        let executor = ProcessExecutor { _, arguments, _, _, _ in
            await script.execute(arguments)
        }
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: executor,
            retryDelay: RetryDelay { _ in }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )
        let recoveryRecorder = RecoveryRecorder()

        do {
            _ = try await coordinator.start(workspaceID: workspace.id) { event in
                if case .recovery(let recovery) = event {
                    await recoveryRecorder.record(recovery)
                }
            }
            Issue.record("Expected readiness to time out")
        } catch let error as Workspace.WorkspaceError {
            guard case .readinessTimedOut = error else {
                Issue.record("Expected readiness timeout, got \(error.localizedDescription)")
                return
            }
        }

        let recovery = try #require((await recoveryRecorder.values()).first)
        await script.stopForRetry()

        let retried = try await coordinator.retryReadiness(
            workspaceID: workspace.id,
            recoveryOperationID: recovery.operationID
        )

        #expect(retried.state == .running)
        #expect(await script.startCount() == 2)
    }

    @Test func sameWorkspaceOperationFailsWhileAnotherIsActive() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .running)
        try await repository.save(workspace)
        let gate = RuntimeGate()
        let executor = stopExecutor(workspaces: [workspace], gate: gate)
        let containerService = ContainerService(containerPath: "/tmp/container", processExecutor: executor)
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        async let firstStop = coordinator.stop(workspaceID: workspace.id)
        await gate.waitForArrival()

        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.stop(workspaceID: workspace.id)
        }

        #expect(await gate.maximumConcurrentOperations() == 1)
        #expect(await gate.arrivalCount() == 1)
        await gate.open()
        _ = try await firstStop
        #expect(!(await coordinator.isOperationActive(for: workspace.id)))
    }

    @Test func independentCoordinatorsRejectTheSameWorkspaceLease() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .running)
        try await repository.save(workspace)

        let gate = RuntimeGate()
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: stopExecutor(workspaces: [workspace], gate: gate)
        )
        let firstCoordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )
        let secondCoordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        async let firstStop = firstCoordinator.stop(workspaceID: workspace.id)
        await gate.waitForArrival()

        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await secondCoordinator.stop(workspaceID: workspace.id)
        }
        #expect(await gate.arrivalCount() == 1)

        await gate.open()
        _ = try await firstStop
    }

    @Test(arguments: [false, true])
    func cancelledCreationReleasesAdmissionAndRetainsItsAttempt(cancelTask: Bool) async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .creating)
        let template = try makeCoordinatorTemplate(workspaceID: workspace.id)
        let buildEntered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let allowBuildToFinish = AsyncStream<Void>.makeStream()
        let expectedID = "agentbottle-\(workspace.id.uuidString.lowercased())"
        let executor = ProcessExecutor { _, arguments, _, _, _ in
            if arguments.first == "build" {
                #expect(try await repository.load().first?.runtimeContainerID == expectedID)
                #expect(try await repository.incompleteCreationAttempt(for: workspace.id)?.template == template)
                if !cancelTask { throw CancellationError() }
                buildEntered.continuation.yield()
                for await _ in allowBuildToFinish.stream {}
                #expect(Task.isCancelled)
                try Task.checkCancellation()
                return coordinatorSuccess()
            }
            return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
        }
        let containerService = ContainerService(containerPath: "/tmp/container", processExecutor: executor)
        let leaseService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: leaseService
        )

        await #expect(throws: CancellationError.self) {
            if !cancelTask {
                _ = try await coordinator.create(workspace: workspace, template: template)
                return
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    defer { buildEntered.continuation.finish() }
                    _ = try await coordinator.create(workspace: workspace, template: template)
                }
                var arrivals = buildEntered.stream.makeAsyncIterator()
                let entered: Void? = await arrivals.next()
                #expect(entered != nil)
                #expect(throws: AdvisoryLockError.self) {
                    _ = try leaseService.acquireWorkspaceLease(for: workspace.id)
                }
                group.cancelAll()
                allowBuildToFinish.continuation.finish()
                try await group.waitForAll()
            }
        }

        #expect(try await repository.incompleteCreationAttempt(for: workspace.id) != nil)
        #expect(try await repository.load().first?.runtimeContainerID == expectedID)
        #expect(!(await coordinator.isOperationActive(for: workspace.id)))
        let replacementLease = try leaseService.acquireWorkspaceLease(for: workspace.id)
        replacementLease.release()
    }

    @Test func buildOutputIsPersistedAndEmittedInOrder() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .creating)
        let template = try makeCoordinatorTemplate(workspaceID: workspace.id)
        let script = SuccessfulCreationScript(workspace: workspace, buildLines: ["step one", "step two"])
        let executor = ProcessExecutor { _, arguments, _, _, onProgress in
            await script.execute(arguments, onProgress: onProgress)
        }
        let containerService = ContainerService(containerPath: "/tmp/container", processExecutor: executor)
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )
        let recorder = BuildOutputRecorder()

        _ = try await coordinator.create(workspace: workspace, template: template) { event in
            if case .buildOutput(let entry) = event {
                await recorder.record(entry)
            }
        }

        let entries = await recorder.values()
        #expect(entries.map { $0.message } == ["step one", "step two"])
        #expect(entries.allSatisfy { $0.recordID != nil })
        #expect(entries.allSatisfy { $0.workspaceID == workspace.id })
        let history = try await repository.buildHistory(for: workspace.id)
        let persistedLines = history.filter { ["step one", "step two"].contains($0.message) }
        #expect(persistedLines.map(\.message) == ["step two", "step one"])
        #expect(persistedLines.map(\.recordID) == Array(entries.map(\.recordID).reversed()))
    }

    @Test func retryResumesAnExistingIncompleteContainerWithoutRebuildingIt() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .creating)
        let template = try makeCoordinatorTemplate(workspaceID: workspace.id)
        _ = try await repository.persistInitialCreation(workspace, template: template)
        var failedWorkspace = workspace
        try failedWorkspace.transition(to: .error(.containerCreateFailed(reason: "interrupted")))
        try await repository.save(failedWorkspace)

        let script = SuccessfulCreationScript(workspace: workspace, buildLines: [])
        let executor = ProcessExecutor { _, arguments, _, _, onProgress in
            await script.execute(arguments, onProgress: onProgress)
        }
        let containerService = ContainerService(containerPath: "/tmp/container", processExecutor: executor)
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        _ = try await coordinator.retry(workspaceID: workspace.id)

        let commands = await script.arguments()
        #expect(commands.contains(["start", workspace.containerName]))
        #expect(!commands.contains { ["create", "rm", "build"].contains($0.first ?? "") })
        #expect(try await repository.incompleteCreationAttempt(for: workspace.id) == nil)
    }

    @Test func creationDeletesItsGeneratedImageAfterStartingAndBeforeReadiness() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspaceID = UUID()
        let template = try makeCoordinatorTemplate(workspaceID: workspaceID)
        let workspace = makeCoordinatorWorkspace(
            state: .creating,
            id: workspaceID,
            imageTag: template.imageReference
        )
        let script = SuccessfulCreationScript(workspace: workspace, buildLines: [])
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, arguments, _, _, onProgress in
                await script.execute(arguments, onProgress: onProgress)
            }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        _ = try await coordinator.create(workspace: workspace, template: template)

        let commands = await script.arguments()
        let containerID = "agentbottle-\(workspaceID.uuidString.lowercased())"
        let createIndex = try #require(commands.firstIndex { $0.first == "create" })
        let deleteIndex = try #require(commands.firstIndex(of: ["image", "delete", "--force", template.imageReference]))
        let startIndex = try #require(commands.firstIndex(of: ["start", containerID]))
        let readyIndex = try #require(commands.firstIndex(of: ["exec", containerID, "echo", "ready"]))
        #expect(createIndex < startIndex)
        #expect(startIndex < deleteIndex)
        #expect(deleteIndex < readyIndex)
    }

    @Test func imageCleanupFailurePreventsReadinessAndRetainsTheCreationAttempt() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspaceID = UUID()
        let template = try makeCoordinatorTemplate(workspaceID: workspaceID)
        let workspace = makeCoordinatorWorkspace(
            state: .creating,
            id: workspaceID,
            imageTag: template.imageReference
        )
        let commands = CoordinatorTimeline()
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, arguments, _, _, _ in
                await commands.record(arguments.joined(separator: " "))
                if arguments.first == "build" || arguments.first == "create" || arguments.first == "start" {
                    return coordinatorSuccess()
                }
                if arguments == ["image", "delete", "--force", template.imageReference] {
                    return coordinatorFailure("image is still in use")
                }
                return coordinatorFailure("unexpected command")
            }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.create(workspace: workspace, template: template)
        }

        let recorded = await commands.values()
        let containerID = "agentbottle-\(workspaceID.uuidString.lowercased())"
        let markerCleanup = (["exec", containerID] + WorkspaceLifecycleSupport.staleSessionMarkerCleanupCommand)
            .joined(separator: " ")
        #expect(recorded.contains("start \(containerID)"))
        #expect(!recorded.contains { $0.hasPrefix("exec ") && $0 != markerCleanup })
        #expect(try await repository.incompleteCreationAttempt(for: workspace.id) != nil)
        let persisted = try await repository.load()
        guard case .error(let error) = persisted.first?.state,
              case .imageCleanupFailed = error else {
            Issue.record("Expected image cleanup failure to be retained")
            return
        }
    }

    @Test func differentWorkspaceOperationsProceedConcurrently() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let firstWorkspace = makeCoordinatorWorkspace(name: "First", state: .running)
        let secondWorkspace = makeCoordinatorWorkspace(name: "Second", state: .running)
        try await repository.save(firstWorkspace)
        try await repository.save(secondWorkspace)
        let gate = RuntimeGate()
        let executor = stopExecutor(workspaces: [firstWorkspace, secondWorkspace], gate: gate)
        let containerService = ContainerService(containerPath: "/tmp/container", processExecutor: executor)
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try await coordinator.stop(workspaceID: firstWorkspace.id)
            }
            group.addTask {
                _ = try await coordinator.stop(workspaceID: secondWorkspace.id)
            }
            await gate.waitForArrival()
            await gate.waitForArrival()
            await gate.open()
            try await group.waitForAll()
        }

        #expect(await gate.maximumConcurrentOperations() == 2)
    }

    @Test func interruptedBuildFinalizationDefersWhenAnotherCoordinatorHoldsTheWorkspaceLease() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .stopped)
        try await repository.save(workspace)
        try await repository.appendBuildHistory(BuildHistoryEntry(
            workspaceID: workspace.id,
            operationID: UUID(),
            level: .info,
            category: .build,
            message: "Building tool environment",
            stage: .buildingImage
        ))

        let leaseService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let heldLease = try leaseService.acquireWorkspaceLease(for: workspace.id)
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, arguments, _, _, _ in
                guard arguments == ["ls", "--all", "--format", "json"] else {
                    return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
                }
                return coordinatorSuccess(stdout: "[]")
            }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: leaseService
        )

        _ = try await coordinator.loadAndReconcile()
        #expect(try await repository.buildHistory(for: workspace.id).count == 1)

        heldLease.release()
        _ = try await coordinator.loadAndReconcile()
        let history = try await repository.buildHistory(for: workspace.id)
        #expect(history.count == 2)
        #expect(history.first?.outcome == .failed)
    }

    @Test func startingAnIncompleteWorkspaceRequiresTheSharedImageLease() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .creating)
        let template = try makeCoordinatorTemplate(workspaceID: workspace.id)
        _ = try await repository.persistInitialCreation(workspace, template: template)
        var stoppedWorkspace = workspace
        try stoppedWorkspace.transition(to: .starting)
        try stoppedWorkspace.transition(to: .stopped)
        try await repository.save(stoppedWorkspace)

        let leaseService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let heldImageLease = try leaseService.acquireImageLease(for: template.imageReference)
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, arguments, _, _, _ in
                if arguments == ["ls", "--all", "--format", "json"] {
                    return coordinatorSuccess(stdout: "[]")
                }
                if arguments == ["rm", "-f", workspace.containerName] {
                    return coordinatorSuccess()
                }
                return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
            }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: leaseService
        )

        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.start(workspaceID: workspace.id)
        }

        heldImageLease.release()
    }

    @Test func deletingACompletedWorkspaceDoesNotTouchTheImageCache() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .creating)
        let template = try makeCoordinatorTemplate(workspaceID: workspace.id)
        let attempt = try await repository.persistInitialCreation(workspace, template: template)
        var stopped = workspace
        try stopped.transition(to: .starting)
        try stopped.transition(to: .stopped)
        try await repository.completeInitialCreation(stopped, attemptToken: attempt.token)
        let timeline = CoordinatorTimeline()
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, arguments, _, _, _ in
                await timeline.record(arguments.joined(separator: " "))
                if arguments == ["ls", "--all", "--format", "json"] {
                    return coordinatorSuccess(stdout: runtimeList(for: [workspace]))
                }
                if arguments == ["rm", "-f", workspace.containerName] {
                    return coordinatorSuccess()
                }
                return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
            }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        try await coordinator.delete(workspaceID: workspace.id)

        #expect(await timeline.values() == ["ls --all --format json", "rm -f \(workspace.containerName)"])
        #expect(try await repository.load().isEmpty)
    }

    @Test(arguments: [false, true])
    func deletingAnIncompleteWorkspaceTargetsItsGuestAndImage(retryAfterImageFailure: Bool) async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspaceID = UUID()
        let template = try makeCoordinatorTemplate(workspaceID: workspaceID)
        let workspace = makeCoordinatorWorkspace(state: .creating, id: workspaceID, imageTag: template.imageReference)
        _ = try await repository.persistInitialCreation(workspace, template: template)
        let imageReference = try #require(template.generatedImageReference(for: workspace.id))
        let script = DeletionRetryScript(
            workspace: workspace, imageReference: imageReference, failsFirstImageDelete: retryAfterImageFailure
        )
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, arguments, _, _, _ in
                await script.execute(arguments)
            }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        let imageDelete = "image delete --force \(imageReference)"
        var expectedMutations = ["rm -f \(workspace.containerName)", imageDelete]
        if retryAfterImageFailure {
            await #expect {
                try await coordinator.delete(workspaceID: workspace.id)
            } throws: { error in
                guard let error = error as? Workspace.WorkspaceError,
                      case .containerDeleteFailed(let reason) = error else { return false }
                return reason.contains("image cleanup failed")
            }
            let failedWorkspace = try #require(try await repository.load().first)
            guard case .error(.containerDeleteFailed(let reason)) = failedWorkspace.state else {
                Issue.record("Expected deletion failure to be persisted")
                return
            }
            #expect(reason.contains("image cleanup failed"))
            #expect(try await repository.incompleteCreationAttempt(for: workspace.id) != nil)
            expectedMutations.append(imageDelete)
        }

        try await coordinator.delete(workspaceID: workspace.id)

        #expect(await script.commands().filter { $0 != "ls --all --format json" } == expectedMutations)
        #expect(try await repository.load().isEmpty)
    }

    @Test func createFromRecipeResolvesPolicyAndCreatesWorkspace() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let requestID = UUID()
        let generatedImageReference = CapturedWorkspaceTemplate.generatedImageReference(
            toolID: "example-tool",
            workspaceID: requestID
        )
        let expectedWorkspace = makeCoordinatorWorkspace(
            state: .running,
            id: requestID,
            imageTag: generatedImageReference
        )
        let script = SuccessfulCreationScript(workspace: expectedWorkspace, buildLines: ["step 1"])
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, arguments, _, _, onProgress in
                await script.execute(arguments, onProgress: onProgress)
            }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        let recipe = BuildRecipe(
            id: "example-tool",
            metadata: RecipeMetadata(name: "Example Tool", summary: "Example"),
            build: RecipeBuild(script: "install-example\n"),
            launch: ["example-tool"],
            resources: RecipeResources(
                cpu: .init(default: 2, min: 1, max: 4),
                memory: .init(unit: .mb, default: 1_024, min: 512, max: 2_048)
            )
        )
        let hostMemory = try #require(MemoryQuantity(megabytes: 4_096))
        let created = try await coordinator.create(
            recipe: recipe,
            request: WorkspaceCreationRequest(
                id: requestID,
                name: "Example",
                 projectPath: URL.temporaryDirectory
            ),
            hostCapacity: WorkspaceHostCapacity(cpus: 4, memory: hostMemory),
            terminalOverride: "ghostty"
        )

        #expect(created.id == requestID)
        #expect(created.state == .running)
        #expect(created.terminalOverride == "ghostty")
        #expect(created.runtimeContainerID == "agentbottle-\(requestID.uuidString.lowercased())")
        #expect(try await coordinator.hasInstalledToolVersionCommand(for: created.id) == false)

        await #expect(throws: Workspace.WorkspaceError.self) {
            _ = try await coordinator.create(
                recipe: recipe,
                request: WorkspaceCreationRequest(
                    name: "   ",
                     projectPath: URL.temporaryDirectory
                ),
                hostCapacity: WorkspaceHostCapacity(cpus: 4, memory: hostMemory)
            )
        }

        var renamed = created
        renamed.name = "Renamed Workspace"
        try await repository.save(renamed)
        try await repository.close()
        let reopened = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let reloaded = try #require(try await reopened.load().first)
        #expect(reloaded.name == "Renamed Workspace")
        #expect(reloaded.containerName == "agentbottle-\(requestID.uuidString.lowercased())")
        try await reopened.close()
    }

    @Test func rejectsReplacingAProjectFolderAtTheSamePathDuringBuild() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let project = directory.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        var workspace = makeCoordinatorWorkspace(state: .creating)
        workspace.projectPath = project
        let template = try makeCoordinatorTemplate(workspaceID: workspace.id)
        let script = SuccessfulCreationScript(workspace: workspace, buildLines: [])
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: ContainerService(containerPath: "/tmp/container", processExecutor: ProcessExecutor {
                _, arguments, _, _, onProgress in await script.execute(arguments, onProgress: onProgress)
            }),
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )
        let request = workspace
        await #expect(throws: WorkspaceProjectFolderError.changed) {
            _ = try await coordinator.create(workspace: request, template: template) { event in
                guard case .progress(let progress) = event, progress.stage == .creatingWorkspace else { return }
                do {
                    try FileManager.default.moveItem(at: project, to: directory.appendingPathComponent("Original"))
                    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
                } catch {
                    Issue.record("Could not replace the test folder: \(error.localizedDescription)")
                }
            }
        }
        #expect(!(await script.arguments()).contains { $0.first == "create" })
        try await repository.close()
    }

    @Test func prepareSessionHandlesStoppedRunningAndErrorWorkspaces() async throws {
        let directory = try makeCoordinatorTemporaryDirectory()
        defer { removeCoordinatorTemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeCoordinatorWorkspace(state: .stopped)
        let template = try makeCoordinatorTemplate(workspaceID: workspace.id)
        _ = try await repository.persistInitialCreation(workspace, template: template)
        let script = SuccessfulCreationScript(workspace: workspace, buildLines: [])
        let containerService = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, arguments, _, _, onProgress in
                await script.execute(arguments, onProgress: onProgress)
            }
        )
        let coordinator = WorkspaceLifecycleCoordinator(
            containerService: containerService,
            repository: repository,
            leaseService: AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        )

        let agentSession = try await coordinator.prepareSession(workspaceID: workspace.id, kind: .agent)
        #expect(agentSession.workspace.state == .running)
        #expect(agentSession.displayName == "example-tool")
        #expect(agentSession.command == ["example-tool"])
        #expect(await script.buildArguments().isEmpty)

        let shellSession = try await coordinator.prepareSession(workspaceID: workspace.id, kind: .shell)
        #expect(shellSession.workspace.state == .running)
        #expect(shellSession.displayName == "Shell")
        #expect(shellSession.command == WorkspaceShell.sessionArguments)

        var errored = agentSession.workspace
        try errored.transition(to: .error(.containerStartFailed(reason: "failed")))
        try await repository.save(errored)

        await #expect(throws: WorkspaceSessionPreparationError.workspaceNotRunning) {
            _ = try await coordinator.prepareSession(workspaceID: workspace.id, kind: .agent)
        }
        let diagnosticShell = try await coordinator.prepareSession(workspaceID: workspace.id, kind: .shell)
        #expect(diagnosticShell.command == WorkspaceShell.sessionArguments)
        #expect(diagnosticShell.workspace.hasRunningContainer)
    }
}

private actor CoordinatorTimeline {
    private var entries: [String] = []

    func record(_ entry: String) {
        entries.append(entry)
    }

    func values() -> [String] {
        entries
    }
}

private actor RecoveryRecorder {
    private var recoveries: [WorkspaceLifecycleRecovery] = []

    func record(_ recovery: WorkspaceLifecycleRecovery) {
        recoveries.append(recovery)
    }

    func values() -> [WorkspaceLifecycleRecovery] {
        recoveries
    }
}

private actor BuildOutputRecorder {
    private var entries: [BuildHistoryEntry] = []

    func record(_ entry: BuildHistoryEntry) {
        entries.append(entry)
    }

    func values() -> [BuildHistoryEntry] {
        entries
    }
}

private actor DeletionRetryScript {
    private let workspace: Workspace
    private let imageReference: String
    private let failsFirstImageDelete: Bool
    private var containerDeletionAttempts = 0
    private var imageDeletionAttempts = 0
    private var recordedCommands: [String] = []

    init(workspace: Workspace, imageReference: String, failsFirstImageDelete: Bool) {
        self.workspace = workspace
        self.imageReference = imageReference
        self.failsFirstImageDelete = failsFirstImageDelete
    }

    func execute(_ arguments: [String]) -> ProcessRunner.ProcessResult {
        recordedCommands.append(arguments.joined(separator: " "))
        if arguments == ["ls", "--all", "--format", "json"] {
            return coordinatorSuccess(stdout: runtimeList(for: containerDeletionAttempts == 0 ? [workspace] : []))
        }
        if arguments == ["rm", "-f", workspace.containerName] {
            containerDeletionAttempts += 1
            if containerDeletionAttempts == 1 {
                return coordinatorSuccess()
            }
            return coordinatorFailure("container not found")
        }
        if arguments == ["image", "delete", "--force", imageReference] {
            imageDeletionAttempts += 1
            if failsFirstImageDelete && imageDeletionAttempts == 1 {
                return coordinatorFailure("image cleanup failed")
            }
            return coordinatorSuccess()
        }
        return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
    }

    func commands() -> [String] {
        recordedCommands
    }
}

private actor SuccessfulCreationScript {
    private var workspace: Workspace
    private let buildLines: [String]
    private var isRunning = false
    private var recordedBuildArguments: [String] = []
    private var deletedWorkspace = false
    private var receivedArguments: [[String]] = []

    init(workspace: Workspace, buildLines: [String]) {
        self.workspace = workspace
        self.buildLines = buildLines
    }

    func execute(
        _ arguments: [String],
        onProgress: (@Sendable (String) -> Void)?
    ) -> ProcessRunner.ProcessResult {
        receivedArguments.append(arguments)
        if arguments.first == "build" {
            recordedBuildArguments = arguments
            for line in buildLines {
                onProgress?(line)
            }
            return coordinatorSuccess()
        }
        if arguments == ["rm", "-f", workspace.containerName] {
            deletedWorkspace = true
            return coordinatorSuccess()
        }
        if arguments.first == "create" {
            guard let nameFlag = arguments.firstIndex(of: "--name"),
                  let name = arguments.dropFirst(nameFlag + 1).first else {
                return coordinatorFailure("missing container ID")
            }
            workspace.runtimeContainerID = name
            return coordinatorSuccess()
        }
        if arguments == ["image", "delete", "--force", workspace.imageTag] {
            return coordinatorSuccess()
        }
        if arguments == ["start", workspace.containerName] {
            isRunning = true
            return coordinatorSuccess()
        }
        if arguments == ["ls", "--all", "--format", "json"] {
            let state = isRunning ? "running" : "stopped"
            return coordinatorSuccess(stdout: runtimeList(for: deletedWorkspace ? [] : [workspace], state: state))
        }
        if arguments == ["exec", workspace.containerName] + WorkspaceLifecycleSupport.staleSessionMarkerCleanupCommand {
            return coordinatorSuccess()
        }
        if arguments == ["exec", workspace.containerName, "echo", "ready"] {
            return coordinatorSuccess(stdout: "ready")
        }
        if arguments == ["exec", workspace.containerName] + RecipeToolCheck(executable: "example-tool").readinessArguments {
            return coordinatorSuccess(stdout: "/usr/local/bin/example-tool")
        }
        return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
    }

    func buildArguments() -> [String] {
        recordedBuildArguments
    }

    func arguments() -> [[String]] {
        receivedArguments
    }
}

private actor ReadinessTimeoutScript {
    private let workspace: Workspace
    private var isRunning = false
    private var isReady = false
    private var starts = 0

    init(workspace: Workspace) {
        self.workspace = workspace
    }

    func execute(_ arguments: [String]) -> ProcessRunner.ProcessResult {
        if arguments == ["ls", "--all", "--format", "json"] {
            let state = isRunning ? "running" : "stopped"
            return coordinatorSuccess(stdout: runtimeList(for: [workspace], state: state))
        }
        if arguments == ["start", workspace.containerName] {
            isRunning = true
            starts += 1
            return coordinatorSuccess()
        }
        if arguments == ["exec", workspace.containerName] + WorkspaceLifecycleSupport.staleSessionMarkerCleanupCommand {
            return coordinatorSuccess()
        }
        if arguments == ["exec", workspace.containerName, "echo", "ready"] {
            if isReady {
                return coordinatorSuccess(stdout: "ready")
            }
            return coordinatorFailure("still starting")
        }
        if arguments == ["exec", workspace.containerName] + RecipeToolCheck(executable: "example-tool").readinessArguments {
            if isReady {
                return coordinatorSuccess(stdout: "/usr/local/bin/example-tool")
            }
            return coordinatorFailure("tool not ready")
        }
        return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
    }

    func stopForRetry() {
        isRunning = false
        isReady = true
    }

    func startCount() -> Int {
        starts
    }
}

private actor RuntimeGate {
    private var pendingArrivals = 0
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private var activeOperations = 0
    private var maximumActiveOperations = 0
    private var arrivalsRecorded = 0

    func enter() async {
        activeOperations += 1
        maximumActiveOperations = max(maximumActiveOperations, activeOperations)
        arrivalsRecorded += 1
        if arrivalWaiters.isEmpty {
            pendingArrivals += 1
        } else {
            arrivalWaiters.removeFirst().resume()
        }
        if !isOpen {
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        }
        activeOperations -= 1
    }

    func waitForArrival() async {
        if pendingArrivals > 0 {
            pendingArrivals -= 1
            return
        }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let waiting = continuations
        continuations.removeAll()
        for continuation in waiting {
            continuation.resume()
        }
    }

    func maximumConcurrentOperations() -> Int {
        maximumActiveOperations
    }

    func arrivalCount() -> Int {
        arrivalsRecorded
    }
}

private func stopExecutor(workspaces: [Workspace], gate: RuntimeGate) -> ProcessExecutor {
    ProcessExecutor { _, arguments, _, _, _ in
        if arguments == ["ls", "--all", "--format", "json"] {
            return coordinatorSuccess(stdout: runtimeList(for: workspaces))
        }
        if arguments.count == 2, arguments.first == "stop" {
            await gate.enter()
            return coordinatorSuccess()
        }
        return coordinatorFailure("unexpected command: \(arguments.joined(separator: " "))")
    }
}

private func makeCoordinatorTemplate(
    workspaceID: UUID,
    versionCommand: [String]? = nil
) throws -> CapturedWorkspaceTemplate {
    guard let memory = MemoryQuantity(megabytes: 1_024) else {
        throw CoordinatorFixtureError.invalidMemory
    }
    return CapturedWorkspaceTemplate(
        recipeID: "example-tool",
        imageReference: CapturedWorkspaceTemplate.generatedImageReference(toolID: "example-tool", workspaceID: workspaceID),
        build: RecipeBuild(script: "install-example\n"),
        launch: ["example-tool"],
        versionCommand: versionCommand,
        workspaceMountPoint: "/workspace",
        resources: WorkspaceResourceAllocation(cpus: 2, memory: memory)
    )
}

private func makeCoordinatorWorkspace(
    name: String = "Example",
    state: Workspace.WorkspaceState,
    id: UUID = UUID(),
    imageTag: String? = nil,
    createdAt: Date = Date()
) -> Workspace {
    Workspace(
        id: id,
        name: name,
        state: state,
        recipeID: "example-tool",
        projectPath: URL.temporaryDirectory,
        mountPoint: "/workspace",
        cpus: 2,
        memoryMB: 1_024,
        imageTag: imageTag ?? CapturedWorkspaceTemplate.generatedImageReference(toolID: "example-tool", workspaceID: id),
        baseImage: "ubuntu:26.04",
        createdAt: createdAt
    )
}

private func runtimeList(for workspaces: [Workspace], state: String = "running") -> String {
    let entries = workspaces.map {
        """
        {"id":"\($0.containerName)","status":{"state":"\(state)"},"configuration":{"image":{"reference":"docker.io/\($0.imageTag)"}}}
        """
    }
    return "[\(entries.joined(separator: ","))]"
}

private func coordinatorSuccess(stdout: String = "") -> ProcessRunner.ProcessResult {
    ProcessRunner.ProcessResult(stdout: stdout, stderr: "", exitCode: 0, terminationReason: .exit)
}

private func coordinatorFailure(_ stderr: String) -> ProcessRunner.ProcessResult {
    ProcessRunner.ProcessResult(stdout: "", stderr: stderr, exitCode: 1, terminationReason: .exit)
}

private func makeCoordinatorTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("agentbottle-lifecycle-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func removeCoordinatorTemporaryDirectory(_ directory: URL) {
    do {
        try FileManager.default.removeItem(at: directory)
    } catch {
        Issue.record("Could not remove temporary directory: \(error.localizedDescription)")
    }
}

private enum CoordinatorFixtureError: Error {
    case invalidMemory
}
