import AgentBottleContracts
import Foundation

/// Composite facade over the focused container CLI, image builder, and system adapters.
public final class ContainerService: ContainerRuntimePort, ImageBuilderPort, SystemRuntimePort, Sendable {
    public typealias DeleteResult = ContainerDeleteResult
    public typealias ImageDeleteResult = ContainerImageDeleteResult

    public let cli: ContainerCLIAdapter
    public let imageBuilder: ContainerImageBuilder
    public let system: ContainerSystemAdapter

    public var containerPath: String {
        cli.containerPath
    }

    public func updateContainerPath(_ path: String) {
        cli.updateContainerPath(path)
    }

    public init() {
        let cliAdapter = ContainerCLIAdapter()
        self.cli = cliAdapter
        self.imageBuilder = ContainerImageBuilder(cli: cliAdapter)
        self.system = ContainerSystemAdapter(cli: cliAdapter)
    }

    public init(
        containerPath: String,
        processExecutor: ProcessExecutor = .live,
        retryDelay: RetryDelay = .live
    ) {
        let cliAdapter = ContainerCLIAdapter(
            containerPath: containerPath,
            processExecutor: processExecutor,
            retryDelay: retryDelay
        )
        self.cli = cliAdapter
        self.imageBuilder = ContainerImageBuilder(cli: cliAdapter)
        self.system = ContainerSystemAdapter(cli: cliAdapter)
    }

    public init(
        runtime: ContainerRuntime,
        processExecutor: ProcessExecutor = .live,
        retryDelay: RetryDelay = .live
    ) {
        let cliAdapter = ContainerCLIAdapter(
            containerPath: runtime.executableURL.path,
            processExecutor: processExecutor,
            retryDelay: retryDelay
        )
        self.cli = cliAdapter
        self.imageBuilder = ContainerImageBuilder(cli: cliAdapter)
        self.system = ContainerSystemAdapter(cli: cliAdapter)
    }

    public func create(
        name: String,
        workspaceID: UUID,
        projectPath: String,
        mountPoint: String,
        cpus: Int,
        memory: MemoryQuantity,
        image: String
    ) async throws {
        try await cli.create(
            name: name,
            workspaceID: workspaceID,
            projectPath: projectPath,
            mountPoint: mountPoint,
            cpus: cpus,
            memory: memory,
            image: image
        )
    }

    public func start(name: String) async throws {
        try await cli.start(name: name)
    }

    public func waitForReady(
        name: String,
        maxRetries: Int = 15,
        onProgress: (@Sendable (ReadinessPhase) async -> Void)? = nil
    ) async throws -> [String] {
        try await cli.waitForReady(name: name, maxRetries: maxRetries, onProgress: onProgress)
    }

    public func waitForTool(name: String, check: RecipeToolCheck) async throws {
        try await cli.waitForTool(name: name, check: check)
    }

    public func isContainerRunning(name: String) async throws -> Bool {
        try await cli.isContainerRunning(name: name)
    }

    public func stop(name: String, timeout: TimeInterval = 120) async throws {
        try await cli.stop(name: name, timeout: timeout)
    }

    public func delete(name: String) async throws -> DeleteResult {
        try await cli.delete(name: name)
    }

    public func deleteGeneratedImage(reference: String) async throws -> ImageDeleteResult {
        try await imageBuilder.deleteGeneratedImage(reference: reference)
    }

    public func exec(name: String, command: [String]) async throws -> String {
        try await cli.exec(name: name, command: command, timeout: 120)
    }

    public func exec(name: String, command: [String], timeout: TimeInterval) async throws -> String {
        try await cli.exec(name: name, command: command, timeout: timeout)
    }

    public func waitForSessionMarker(name: String, sessionID: String) async throws -> Bool {
        try await cli.waitForSessionMarker(name: name, sessionID: sessionID)
    }

    public func list(
        timeout: TimeInterval = 120,
        logging: ControlPlaneProbeLogging = .standard
    ) async throws -> [ContainerRuntimeInfo] {
        try await cli.list(timeout: timeout, logging: logging)
    }

    public func probeControlPlane(
        timeout: TimeInterval = 10,
        logging: ControlPlaneProbeLogging = .standard
    ) async throws -> ContainerControlPlaneProbe {
        try await system.probeControlPlane(timeout: timeout, logging: logging)
    }

    public var containerDataURL: URL? {
        system.containerDataURL
    }

    public func systemStatus(timeout: TimeInterval = 3) async throws -> ContainerSystemStatus {
        try await system.systemStatus(timeout: timeout)
    }

    public func systemProperties(timeout: TimeInterval = 3) async throws -> ContainerSystemProperties {
        try await system.systemProperties(timeout: timeout)
    }

    public func configureKernel() async throws {
        try await system.configureKernel()
    }

    public func startSystem(timeout: TimeInterval = 120) async throws {
        try await system.startSystem(timeout: timeout)
    }

    public func build(
        tag: String,
        dockerfilePath: String,
        contextDir: String,
        buildArguments: [String: String] = [:],
        timeout: TimeInterval = WorkspaceBuildPolicy.timeout,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> BuildTranscript {
        try await imageBuilder.build(
            tag: tag,
            dockerfilePath: dockerfilePath,
            contextDir: contextDir,
            buildArguments: buildArguments,
            timeout: timeout,
            onProgress: onProgress
        )
    }

    static func buildArguments(
        tag: String,
        dockerfilePath: String,
        contextDir: String,
        buildArguments: [String: String] = [:]
    ) -> [String] {
        ContainerImageBuilder.buildArguments(
            tag: tag,
            dockerfilePath: dockerfilePath,
            contextDir: contextDir,
            buildArguments: buildArguments
        )
    }
}
