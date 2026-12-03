import AgentBottleContracts
import AgentBottleCore
import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class WorkspaceLifecycleService {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "WorkspaceLifecycleService")
    private let coordinator: WorkspaceLifecycleCoordinator
    private let recipeCatalog: RecipeCatalog
    private let terminalLauncher: MacTerminalLauncher
    private let appSettings: AppSettings
    private let prerequisiteState: PrerequisiteState
    private let systemChecker: SystemPrerequisiteChecker
    private let desktopEffects: DesktopEffects
    private let hostCapacityProvider: @MainActor () throws -> WorkspaceHostCapacity

    private static let maxLiveBuildOutputLines = 400

    var workspaces: [Workspace] = []
    private(set) var progressByWorkspaceID: [Workspace.ID: WorkspaceBuildProgress] = [:]
    private(set) var liveBuildOutputByWorkspaceID: [Workspace.ID: [String]] = [:]
    private(set) var recoveries: [WorkspaceLifecycleRecovery] = []
    private var activeOperationCounts: [Workspace.ID: Int] = [:]
    private var workspaceRevision = 0
    private var loadRequestID: UUID?

    var hasActiveShutdownWork: Bool { !activeOperationCounts.isEmpty }

    init(
        coordinator: WorkspaceLifecycleCoordinator,
        recipeCatalog: RecipeCatalog,
        terminalLauncher: MacTerminalLauncher,
        appSettings: AppSettings,
        prerequisiteState: PrerequisiteState,
        systemChecker: SystemPrerequisiteChecker,
        desktopEffects: DesktopEffects = .live,
        hostCapacityProvider: @escaping @MainActor () throws -> WorkspaceHostCapacity = {
            try HostSystemSnapshot.current().resolvedWorkspaceHostCapacity()
        }
    ) {
        self.coordinator = coordinator
        self.recipeCatalog = recipeCatalog
        self.terminalLauncher = terminalLauncher
        self.appSettings = appSettings
        self.prerequisiteState = prerequisiteState
        self.systemChecker = systemChecker
        self.desktopEffects = desktopEffects
        self.hostCapacityProvider = hostCapacityProvider
    }

    func loadWorkspaces() async {
        logger.info("[app] app: loading Workspaces")
        let requestID = UUID()
        loadRequestID = requestID
        let revision = workspaceRevision
        do {
            let merged = try await (prerequisiteState.controlPlaneReady
                ? coordinator.loadAndReconcile()
                : coordinator.loadPersisted())
            guard !Task.isCancelled, requestID == loadRequestID, revision == workspaceRevision else { return }
            workspaces = WorkspaceRefreshPolicy.reconcile(
                current: workspaces,
                persisted: merged,
                activeWorkspaceIDs: activeWorkspaceIDs
            )
            logger.info("[app] app: loaded \(merged.count) Workspaces")
        } catch {
            logger.error("[app] app: loading Workspaces failed: \(error.localizedDescription)")
        }
    }

    func refreshWorkspaces() async {
        logger.info("[app] app: refreshing Workspaces")
        let requestID = UUID()
        loadRequestID = requestID
        let revision = workspaceRevision
        do {
            let merged = try await (prerequisiteState.controlPlaneReady
                ? coordinator.reconcile()
                : coordinator.loadPersisted())
            guard !Task.isCancelled, requestID == loadRequestID, revision == workspaceRevision else { return }
            workspaces = WorkspaceRefreshPolicy.reconcile(
                current: workspaces,
                persisted: merged,
                activeWorkspaceIDs: activeWorkspaceIDs
            )
            logger.info("[app] app: refreshed \(self.workspaces.count) Workspaces")
        } catch {
            logger.error("[app] app: refreshing Workspaces failed: \(error.localizedDescription)")
        }
    }

    func progress(for workspaceID: Workspace.ID) -> WorkspaceBuildProgress? {
        progressByWorkspaceID[workspaceID]
    }

    func liveBuildOutput(for workspaceID: Workspace.ID) -> [String] {
        liveBuildOutputByWorkspaceID[workspaceID] ?? []
    }

    func hasWorkspace(id: Workspace.ID) -> Bool {
        workspaces.contains { $0.id == id }
    }

    func isOperationActive(for workspaceID: Workspace.ID) -> Bool {
        activeOperationCounts[workspaceID, default: 0] > 0
    }

    func hasInstalledToolVersionCommand(for workspaceID: Workspace.ID) async -> Bool {
        do {
            return try await coordinator.hasInstalledToolVersionCommand(for: workspaceID)
        } catch {
            logger.error("[io] \(workspaceID.uuidString): loading captured version command failed: \(error.localizedDescription)")
            return false
        }
    }

    func observeRuntimeDetails(for workspaceID: Workspace.ID) async throws -> WorkspaceRuntimeDetailsObservation {
        guard workspaces.contains(where: { $0.id == workspaceID }) else {
            throw WorkspaceKernelVersionLookupError.workspaceNotRunning
        }
        beginOperation(for: workspaceID)
        defer { finishOperation(for: workspaceID) }
        let observation = try await coordinator.observeRuntimeDetails(for: workspaceID)
        if let index = workspaces.firstIndex(where: { $0.id == workspaceID }) {
            if case .available(let release) = observation.kernel {
                workspaces[index].lastObservedKernelRelease = release
            }
            if case .available(let path) = observation.executablePath {
                workspaces[index].lastObservedExecutablePath = path
            }
            if case .available(let version) = observation.toolVersion {
                workspaces[index].lastObservedToolVersion = version
            }
        }
        return observation
    }

    func createWorkspace(
        id: Workspace.ID = UUID(),
        name: String,
        recipeID: String,
        terminalOverride: String?,
        projectPath: URL,
        cpus: Int,
        memory: MemoryQuantity
    ) async throws -> Workspace.ID? {
        try await requireRuntime()
        guard let recipe = recipeCatalog.recipe(id: recipeID) else {
            throw Workspace.WorkspaceError.containerCreateFailed(
                reason: "This recipe is no longer in the Catalog. Choose another recipe and try again."
            )
        }
        let hostCapacity = try hostCapacityProvider()
        let request = WorkspaceCreationRequest(
            id: id,
            name: name,
            projectPath: projectPath,
            cpus: cpus,
            memory: memory
        )

        beginOperation(for: request.id)
        defer { finishOperation(for: request.id) }
        do {
            let createdWorkspace = try await coordinator.create(
                recipe: recipe,
                request: request,
                hostCapacity: hostCapacity,
                terminalOverride: terminalOverride,
                onEvent: lifecycleEventHandler()
            )
            return createdWorkspace.id
        } catch let error as Workspace.WorkspaceError where isReadinessTimeout(error) {
            logger.warning("[action] \(request.name): creation awaiting readiness retry")
            return nil
        } catch let error as Workspace.WorkspaceError {
            systemChecker.recordKernelRequirement(error)
            if await systemChecker.runtimeBecameUnavailable(after: error) {
                throw WorkspaceLifecyclePreflightError.runtimeNotReady
            }
            throw error
        }
    }

    func execute(_ action: WorkspaceAction) async throws -> WorkspaceActionExecution {
        do {
            switch action {
        case .create(let input):
            return try await createWorkspace(
                id: input.workspaceID,
                name: input.name,
                recipeID: input.recipeID,
                terminalOverride: nil,
                projectPath: input.projectPath,
                cpus: input.cpus,
                memory: input.memory
            ).map(WorkspaceActionExecution.showWorkspace) ?? .completed
        case .launchAgent(let workspaceID, let terminal):
            try await launchAgent(for: try workspace(for: workspaceID), oneOffTerminal: terminal)
        case .launchShell(let workspaceID, let terminal):
            try await launchShell(for: try workspace(for: workspaceID), oneOffTerminal: terminal)
        case .stop(let workspaceID):
            try await stopWorkspace(try workspace(for: workspaceID))
        case .retryStart(let workspaceID):
            try await retryStart(for: try workspace(for: workspaceID))
        case .persistTerminal(let workspaceID, let terminal):
            try await persistTerminalOverride(terminal, for: workspaceID)
        case .clearTerminal(let workspaceID):
            try await clearTerminalOverride(for: workspaceID)
        case .revealWorkspace(let workspaceID):
            revealWorkspace(for: try workspace(for: workspaceID))
        case .copyConnectCommand(let workspaceID):
            try await requireRuntime(requiresKernel: false)
            try await terminalLauncher.copyConnectCommand(for: try workspace(for: workspaceID))
        case .delete(let workspaceID):
            try await deleteWorkspace(try workspace(for: workspaceID))
            return .showWorkspaces
        case .retryReadiness(let recovery):
            if try await retryReadiness(for: recovery), recovery.context == .creation {
                return .showWorkspace(recovery.workspaceID)
            }
        case .recreate(let recovery):
            if try await recreate(for: recovery) { return .showWorkspace(recovery.workspaceID) }
        case .cancelReadinessRecovery(let recovery):
            try await cancelReadinessRecovery(recovery)
            }
            return .completed
        } catch let error as Workspace.WorkspaceError {
            systemChecker.recordKernelRequirement(error)
            if await systemChecker.runtimeBecameUnavailable(after: error) {
                throw WorkspaceLifecyclePreflightError.runtimeNotReady
            }
            throw error
        }
    }

    func retryStart(for workspace: Workspace) async throws {
        try await requireRuntime()
        beginOperation(for: workspace.id)
        defer { finishOperation(for: workspace.id) }
        do {
            _ = try await coordinator.retry(workspaceID: workspace.id, onEvent: lifecycleEventHandler())
        } catch let error as Workspace.WorkspaceError where isReadinessTimeout(error) {
            logger.warning("[action] \(workspace.containerName): retry awaiting readiness")
        } catch let error as Workspace.WorkspaceError {
            systemChecker.recordKernelRequirement(error)
            if await systemChecker.runtimeBecameUnavailable(after: error) {
                throw WorkspaceLifecyclePreflightError.runtimeNotReady
            }
            throw error
        }
    }

    func stopWorkspace(_ workspace: Workspace) async throws {
        beginOperation(for: workspace.id)
        defer { finishOperation(for: workspace.id) }
        try await requireRuntime(requiresKernel: false)
        _ = try await coordinator.stop(workspaceID: workspace.id, onEvent: lifecycleEventHandler())
    }

    func gracefulShutdown() async throws -> WorkspaceShutdownReport {
        try await coordinator.shutdownRunningWorkspaces(onEvent: lifecycleEventHandler())
    }

    func runningWorkspacesForShutdown() async throws -> [Workspace] {
        try await coordinator.runningWorkspacesForShutdown()
    }

    func deleteWorkspace(_ workspace: Workspace) async throws {
        beginOperation(for: workspace.id)
        defer { finishOperation(for: workspace.id) }
        try await requireRuntime(requiresKernel: false)
        try await coordinator.delete(workspaceID: workspace.id, onEvent: lifecycleEventHandler())
    }

    func persistTerminalOverride(_ terminal: TerminalType, for workspaceID: Workspace.ID) async throws {
        guard workspaces.contains(where: { $0.id == workspaceID }) else {
            throw unavailableWorkspaceError()
        }
        beginOperation(for: workspaceID)
        defer { finishOperation(for: workspaceID) }
        guard try await coordinator.updateTerminalOverride(terminal.rawValue, for: workspaceID) else {
            throw unavailableWorkspaceError()
        }
        updateTerminalOverride(terminal.rawValue, for: workspaceID)
    }

    func clearTerminalOverride(for workspaceID: Workspace.ID) async throws {
        guard workspaces.contains(where: { $0.id == workspaceID }) else {
            throw unavailableWorkspaceError()
        }
        beginOperation(for: workspaceID)
        defer { finishOperation(for: workspaceID) }
        guard try await coordinator.updateTerminalOverride(nil, for: workspaceID) else {
            throw unavailableWorkspaceError()
        }
        updateTerminalOverride(nil, for: workspaceID)
    }

    func buildHistory(for workspaceID: Workspace.ID) async throws -> [BuildHistoryEntry] {
        do {
            return try await coordinator.buildHistory(for: workspaceID)
        } catch {
            logger.error("[io] \(workspaceID.uuidString): build history read failed: \(error.localizedDescription)")
            throw error
        }
    }

    func copyContainerID(for workspace: Workspace) {
        desktopEffects.copyToClipboard(workspace.containerName)
    }

    func copyBuildLog(for workspace: Workspace, transcript: String) {
        desktopEffects.copyToClipboard(transcript)
    }

    func revealWorkspace(for workspace: Workspace) {
        desktopEffects.revealInFinder(workspace.projectPath)
    }

    func launchAgent(for workspace: Workspace, oneOffTerminal: TerminalType? = nil) async throws {
        try await launchSession(for: workspace, kind: .agent, oneOffTerminal: oneOffTerminal)
    }

    func launchShell(for workspace: Workspace, oneOffTerminal: TerminalType? = nil) async throws {
        try await launchSession(for: workspace, kind: .shell, oneOffTerminal: oneOffTerminal)
    }

    func cancelReadinessRecovery(_ recovery: WorkspaceLifecycleRecovery) async throws {
        try validateRecovery(recovery)
        beginOperation(for: recovery.workspaceID)
        defer { finishOperation(for: recovery.workspaceID) }
        _ = try await coordinator.cancelReadinessRecovery(
            workspaceID: recovery.workspaceID,
            recoveryOperationID: recovery.operationID,
            onEvent: lifecycleEventHandler(preservingRecovery: true)
        )
        removeRecovery(recovery)
    }

    func retryReadiness(for recovery: WorkspaceLifecycleRecovery) async throws -> Bool {
        try validateRecovery(recovery)
        try await requireRuntime()
        beginOperation(for: recovery.workspaceID)
        defer { finishOperation(for: recovery.workspaceID) }
        do {
            _ = try await coordinator.retryReadiness(
                workspaceID: recovery.workspaceID,
                recoveryOperationID: recovery.operationID,
                onEvent: lifecycleEventHandler(preservingRecovery: true)
            )
            removeRecovery(recovery)
            return true
        } catch let error as Workspace.WorkspaceError where isReadinessTimeout(error) && !recoveries.contains(recovery) {
            logger.warning("[action] \(recovery.workspaceID.uuidString): readiness retry awaiting readiness")
            return false
        }
    }

    func recreate(for recovery: WorkspaceLifecycleRecovery) async throws -> Bool {
        try validateRecovery(recovery)
        guard recovery.canRecreate else {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "recreate",
                reason: "This Workspace does not have an incomplete creation attempt to recreate."
            )
        }
        try await requireRuntime()
        beginOperation(for: recovery.workspaceID)
        defer { finishOperation(for: recovery.workspaceID) }
        do {
            _ = try await coordinator.recreate(
                workspaceID: recovery.workspaceID,
                recoveryOperationID: recovery.operationID,
                onEvent: lifecycleEventHandler(preservingRecovery: true)
            )
            removeRecovery(recovery)
            return true
        } catch let error as Workspace.WorkspaceError where isReadinessTimeout(error) && !recoveries.contains(recovery) {
            logger.warning("[action] \(recovery.workspaceID.uuidString): recreation awaiting readiness")
            return false
        }
    }

    private func launchSession(
        for initialWorkspace: Workspace,
        kind: WorkspaceSessionKind,
        oneOffTerminal: TerminalType?
    ) async throws {
        beginOperation(for: initialWorkspace.id)
        defer { finishOperation(for: initialWorkspace.id) }
        try await requireRuntime(requiresKernel: kind == .agent)
        let kindLabel = kind == .agent ? "Agent" : "Shell"
        do {
            let prepared = try await coordinator.prepareSession(
                workspaceID: initialWorkspace.id,
                kind: kind,
                onEvent: lifecycleEventHandler()
            )
            let resolution = TerminalResolver.resolve(
                oneOffTerminal: oneOffTerminal,
                workspaceOverride: prepared.workspace.terminalOverride,
                appDefault: appSettings.defaultTerminal,
                installedTerminals: MacTerminalDetector.installedTerminals()
            )
            let outcome = try await terminalLauncher.launchTerminal(
                for: prepared.workspace,
                agentCommand: prepared.command,
                terminalType: resolution.terminal,
                identity: prepared.containerIdentity
            )
            switch outcome {
            case .attached:
                logger.info("[action] \(prepared.workspace.containerName): \(prepared.displayName) session opened")
            case .copiedCommand:
                logger.info("[action] \(prepared.workspace.containerName): copied \(prepared.displayName) connect command")
            }
        } catch let error as Workspace.WorkspaceError where isReadinessTimeout(error)
            && recoveries.contains(where: { $0.workspaceID == initialWorkspace.id }) {
            logger.warning("[action] \(initialWorkspace.containerName): \(kindLabel) awaiting readiness retry")
        } catch {
            if let error = error as? Workspace.WorkspaceError {
                systemChecker.recordKernelRequirement(error)
                if await systemChecker.runtimeBecameUnavailable(after: error) {
                    throw WorkspaceLifecyclePreflightError.runtimeNotReady
                }
            }
            logger.error("[action] \(initialWorkspace.containerName): \(kindLabel) launch failed: \(error.localizedDescription)")
            throw error
        }
    }

    private func lifecycleEventHandler(preservingRecovery: Bool = false) -> WorkspaceLifecycleEventHandler {
        { [weak self] event in
            await self?.consume(event, preservingRecovery: preservingRecovery)
        }
    }

    private func requireRuntime(requiresKernel: Bool = true) async throws {
        try await systemChecker.requireLiveRuntime(requiresKernel: requiresKernel)
    }

    private func consume(_ event: WorkspaceLifecycleEvent, preservingRecovery: Bool) {
        switch event {
        case .workspaceUpdated(let workspace):
            replaceWorkspace(workspace)
            workspaceRevision += 1
            if !preservingRecovery {
                recoveries.removeAll { $0.workspaceID == workspace.id }
            }
        case .workspaceDeleted(let workspaceID):
            workspaceRevision += 1
            workspaces.removeAll { $0.id == workspaceID }
            recoveries.removeAll { $0.workspaceID == workspaceID }
            progressByWorkspaceID[workspaceID] = nil
            liveBuildOutputByWorkspaceID[workspaceID] = nil
        case .progress(let progress):
            progressByWorkspaceID[progress.workspaceID] = progress
        case .buildOutput(let entry):
            let newLines = entry.message
                .split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
                .map(String.init)
            guard !newLines.isEmpty else { return }
            var buffered = liveBuildOutputByWorkspaceID[entry.workspaceID, default: []]
            buffered.append(contentsOf: newLines)
            if buffered.count > Self.maxLiveBuildOutputLines {
                buffered = Array(buffered.suffix(Self.maxLiveBuildOutputLines))
            }
            liveBuildOutputByWorkspaceID[entry.workspaceID] = buffered
        case .recovery(let recovery):
            recoveries.removeAll { $0.workspaceID == recovery.workspaceID }
            recoveries.append(recovery)
        }
    }

    private var activeWorkspaceIDs: Set<Workspace.ID> {
        Set(activeOperationCounts.compactMap { key, value in value > 0 ? key : nil })
    }

    private func beginOperation(for workspaceID: Workspace.ID) {
        if activeOperationCounts[workspaceID, default: 0] == 0 {
            liveBuildOutputByWorkspaceID[workspaceID] = nil
        }
        activeOperationCounts[workspaceID, default: 0] += 1
    }

    private func finishOperation(for workspaceID: Workspace.ID) {
        let remaining = activeOperationCounts[workspaceID, default: 0] - 1
        if remaining > 0 {
            activeOperationCounts[workspaceID] = remaining
        } else {
            activeOperationCounts[workspaceID] = nil
        }
        if activeOperationCounts[workspaceID] == nil {
            progressByWorkspaceID[workspaceID] = nil
        }
    }

    private func replaceWorkspace(_ workspace: Workspace) {
        if let index = workspaces.firstIndex(where: { $0.id == workspace.id }) {
            var updated = workspace
            updated.terminalOverride = workspaces[index].terminalOverride
            workspaces[index] = updated
        } else {
            workspaces.append(workspace)
        }
    }

    private func updateTerminalOverride(_ terminalOverride: String?, for workspaceID: Workspace.ID) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        workspaces[index].terminalOverride = terminalOverride
        workspaceRevision += 1
    }

    private func validateRecovery(_ recovery: WorkspaceLifecycleRecovery) throws {
        guard recoveries.contains(where: {
            $0.workspaceID == recovery.workspaceID && $0.operationID == recovery.operationID
        }) else {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "recovery",
                reason: "This recovery action is no longer current. Review the Workspace status and try again."
            )
        }
    }

    private func removeRecovery(_ recovery: WorkspaceLifecycleRecovery) {
        recoveries.removeAll {
            $0.workspaceID == recovery.workspaceID && $0.operationID == recovery.operationID
        }
    }

    private func unavailableWorkspaceError() -> Workspace.WorkspaceError {
        .containerCommandFailed(command: "lifecycle", reason: "The Workspace is no longer available.")
    }

    private func workspace(for workspaceID: Workspace.ID) throws -> Workspace {
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }) else {
            throw unavailableWorkspaceError()
        }
        return workspace
    }

    private func isReadinessTimeout(_ error: Workspace.WorkspaceError) -> Bool {
        if case .readinessTimedOut = error { return true }
        return false
    }
}

extension WorkspaceLifecycleService: GracefulShutdownExecuting {}

extension WorkspaceLifecycleService: WorkspaceActionExecuting {}

extension WorkspaceLifecycleService: WorkspaceDetailDataSource {}

extension WorkspaceLifecycleService: WorkspaceCreationProgressSource {}
