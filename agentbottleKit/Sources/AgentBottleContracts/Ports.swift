import Foundation

public protocol ContainerRuntimePort: Sendable {
    var containerPath: String { get }

    func create(
        name: String,
        workspaceID: UUID,
        projectPath: String,
        mountPoint: String,
        cpus: Int,
        memory: MemoryQuantity,
        image: String
    ) async throws
    func start(name: String) async throws
    func stop(name: String, timeout: TimeInterval) async throws
    func delete(name: String) async throws -> ContainerDeleteResult
    func list(timeout: TimeInterval, logging: ControlPlaneProbeLogging) async throws -> [ContainerRuntimeInfo]
    func exec(name: String, command: [String], timeout: TimeInterval) async throws -> String
    func isContainerRunning(name: String) async throws -> Bool
    func waitForReady(
        name: String,
        maxRetries: Int,
        onProgress: (@Sendable (ReadinessPhase) async -> Void)?
    ) async throws -> [String]
    func waitForTool(name: String, check: RecipeToolCheck) async throws
    func waitForSessionMarker(name: String, sessionID: String) async throws -> Bool
}

public extension ContainerRuntimePort {
    func stop(name: String) async throws {
        try await stop(name: name, timeout: 120)
    }

    func list() async throws -> [ContainerRuntimeInfo] {
        try await list(timeout: 120, logging: .standard)
    }

    func list(timeout: TimeInterval) async throws -> [ContainerRuntimeInfo] {
        try await list(timeout: timeout, logging: .standard)
    }

    func exec(name: String, command: [String]) async throws -> String {
        try await exec(name: name, command: command, timeout: 120)
    }

    func waitForReady(
        name: String,
        onProgress: (@Sendable (ReadinessPhase) async -> Void)? = nil
    ) async throws -> [String] {
        try await waitForReady(name: name, maxRetries: 15, onProgress: onProgress)
    }
}

public protocol ImageBuilderPort: Sendable {
    func build(
        tag: String,
        dockerfilePath: String,
        contextDir: String,
        buildArguments: [String: String],
        timeout: TimeInterval,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> BuildTranscript

    func deleteGeneratedImage(reference: String) async throws -> ContainerImageDeleteResult
}

public protocol SystemRuntimePort: Sendable {
    var containerPath: String { get }
    var containerDataURL: URL? { get }

    func updateContainerPath(_ path: String)
    func probeControlPlane(timeout: TimeInterval, logging: ControlPlaneProbeLogging) async throws -> ContainerControlPlaneProbe
    func systemStatus(timeout: TimeInterval) async throws -> ContainerSystemStatus
    func systemProperties(timeout: TimeInterval) async throws -> ContainerSystemProperties
    func configureKernel() async throws
    func startSystem(timeout: TimeInterval) async throws
}

public extension SystemRuntimePort {
    func probeControlPlane(logging: ControlPlaneProbeLogging = .standard) async throws -> ContainerControlPlaneProbe {
        try await probeControlPlane(timeout: 10, logging: logging)
    }

    func systemStatus() async throws -> ContainerSystemStatus {
        try await systemStatus(timeout: 3)
    }

    func systemProperties() async throws -> ContainerSystemProperties {
        try await systemProperties(timeout: 3)
    }

    func startSystem() async throws {
        try await startSystem(timeout: 120)
    }
}

public protocol RuntimeResolvingPort: Sendable {
    func resolve(timeout: TimeInterval) async throws -> ContainerRuntime
}

public protocol RuntimeReleaseCheckingPort: Sendable {
    func checkForUpdate(installedVersion: ContainerRuntimeVersion) async -> ContainerRuntimeReleaseCheckResult
}

public protocol SystemServiceCheckingPort: Sendable {
    var containerDataURL: URL? { get }

    func updateContainerPath(_ path: String)
    func probeControlPlane(logging: ControlPlaneProbeLogging) async throws -> ContainerControlPlaneProbe
    func probeDefaultKernel() async throws -> DefaultKernelProbe
    func probeRecommendedKernel() async throws -> RecommendedKernelProbe
    func configureKernel() async throws
    func startService() async throws
}

public extension SystemServiceCheckingPort {
    func probeControlPlane() async throws -> ContainerControlPlaneProbe {
        try await probeControlPlane(logging: .standard)
    }
}

public protocol GuestProbePort: Sendable {
    func observeRuntimeDetails(
        for workspace: Workspace,
        template: CapturedWorkspaceTemplate
    ) async throws -> WorkspaceRuntimeDetailsObservation
}

public protocol RecipeProvisioningPort: Sendable {
    func provision(
        template: CapturedWorkspaceTemplate,
        containerName: String,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> BuildTranscript
}

public protocol WorkspaceStorePort: Sendable {
    func load() async throws -> [Workspace]
    func save(_ workspace: Workspace) async throws
    @discardableResult
    func updateTerminalOverride(_ terminalOverride: String?, for workspaceID: UUID) async throws -> Bool
    @discardableResult
    func updateLastObservedRuntimeDetails(_ details: WorkspaceRuntimeObservationUpdate, for workspaceID: UUID) async throws -> Bool
    @discardableResult
    func clearLastObservedRuntimeDetails(for workspaceID: UUID) async throws -> Bool
    @discardableResult
    func persistInitialCreation(
        _ workspace: Workspace,
        template: CapturedWorkspaceTemplate,
        attemptToken: UUID
    ) async throws -> WorkspaceCreationAttempt
    func incompleteCreationAttempt(for workspaceID: UUID) async throws -> WorkspaceCreationAttempt?
    func capturedTemplate(for workspaceID: UUID) async throws -> CapturedWorkspaceTemplate
    func completeInitialCreation(_ workspace: Workspace, attemptToken: UUID) async throws
    func delete(_ id: UUID) async throws
    @discardableResult
    func appendBuildHistory(_ entry: BuildHistoryEntry) async throws -> BuildHistoryEntry
    func buildHistory(for workspaceID: UUID) async throws -> [BuildHistoryEntry]
    func incompleteBuildOperationWorkspaceIDs() async throws -> [UUID]
    func finalizeInterruptedBuildOperations(for workspaceID: UUID) async throws
}

public extension WorkspaceStorePort {
    @discardableResult
    func persistInitialCreation(
        _ workspace: Workspace,
        template: CapturedWorkspaceTemplate
    ) async throws -> WorkspaceCreationAttempt {
        try await persistInitialCreation(workspace, template: template, attemptToken: UUID())
    }
}

public protocol WorkspaceLeaseToken: Sendable {
    func release()
}

public protocol StorageLeaseToken: Sendable {
    func downgradeToShared() throws
    func release()
}

public protocol WorkspaceLockPort: Sendable {
    func acquireWorkspaceLeaseToken(for workspaceID: UUID) throws -> any WorkspaceLeaseToken
    func acquireImageLeaseToken(for imageReference: String) throws -> any WorkspaceLeaseToken
    func acquireStorageSharedLeaseToken() throws -> any StorageLeaseToken
    func acquireStorageExclusiveLeaseToken() throws -> any StorageLeaseToken
}
