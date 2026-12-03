import AgentBottleContracts
import Foundation
import os
import OSLog

/// Executes container lifecycle CLI commands and parses container list output.
public final class ContainerCLIAdapter: ContainerRuntimePort, Sendable {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "ContainerCLIAdapter")
    private let containerPathLock: OSAllocatedUnfairLock<String>
    let processExecutor: ProcessExecutor
    let readinessProbes: ContainerReadinessProbes

    public var containerPath: String {
        containerPathLock.withLock { $0 }
    }

    public func updateContainerPath(_ path: String) {
        containerPathLock.withLock { $0 = path }
    }

    public init(
        processExecutor: ProcessExecutor = .live,
        retryDelay: RetryDelay = .live
    ) {
        self.processExecutor = processExecutor
        self.readinessProbes = ContainerReadinessProbes(retryDelay: retryDelay)

        for candidate in ContainerRuntimeResolver.candidatePaths {
            if ContainerRuntimeResolver.isExecutable(at: candidate) {
                containerPathLock = OSAllocatedUnfairLock(initialState: candidate)
                logger.info("[app] app: found container CLI at \(candidate)")
                return
            }
        }

        containerPathLock = OSAllocatedUnfairLock(initialState: "/opt/homebrew/bin/container")
        logger.warning("[app] app: container CLI not found in supported locations")
    }

    public init(
        containerPath: String,
        processExecutor: ProcessExecutor = .live,
        retryDelay: RetryDelay = .live
    ) {
        self.containerPathLock = OSAllocatedUnfairLock(initialState: containerPath)
        self.processExecutor = processExecutor
        self.readinessProbes = ContainerReadinessProbes(retryDelay: retryDelay)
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
        let memoryArg = memory.containerArgument
        let incarnation = UUID().uuidString.lowercased()
        logger.info("[cli] \(name): creating Workspace with \(cpus) CPUs and \(memoryArg) memory")
        let (stdout, stderr, exitCode) = try await run([
            "create", "-d",
            "-v", "\(projectPath):\(mountPoint)",
            "--name", name,
            "--label", "\(AppConstants.workspaceIDLabel)=\(workspaceID.uuidString.lowercased())",
            "--label", "\(AppConstants.containerInstanceLabel)=\(incarnation)",
            "--env", "AGENTBOTTLE_INSTANCE_ID=\(incarnation)",
            "--cpus", "\(cpus)",
            "--memory", memoryArg,
            image,
            "sleep", "infinity",
        ], label: name)

        if exitCode != 0 {
            let reason = Self.failureDiagnostic(stderr: stderr, stdout: stdout, exitCode: exitCode)
            logger.error("[cli] \(name): container create failed: \(reason)")
            throw (KernelConfigurationRequirementClassifier.error(for: reason)
                ?? .containerCreateFailed(reason: reason))
        }
        logger.info("[cli] \(name): container create ok")
    }

    public func start(name: String) async throws {
        logger.info("[cli] \(name): container start")
        let (stdout, stderr, exitCode) = try await run(["start", name], label: name)

        if exitCode != 0 {
            let reason = Self.failureDiagnostic(stderr: stderr, stdout: stdout, exitCode: exitCode)
            logger.error("[cli] \(name): container start failed: \(reason)")
            throw (KernelConfigurationRequirementClassifier.error(for: reason)
                ?? .containerStartFailed(reason: reason))
        }
        logger.info("[cli] \(name): container start ok")
    }

    public func waitForReady(
        name: String,
        maxRetries: Int = 15,
        onProgress: (@Sendable (ReadinessPhase) async -> Void)? = nil
    ) async throws -> [String] {
        try await readinessProbes.waitForReady(
            name: name,
            maxRetries: maxRetries,
            isRunning: { try await self.isContainerRunning(name: name) },
            execCommand: { command, timeout in
                try await self.exec(name: name, command: command, timeout: timeout)
            },
            onProgress: onProgress
        )
    }

    public func waitForTool(name: String, check: RecipeToolCheck) async throws {
        try await readinessProbes.waitForTool(
            name: name,
            check: check,
            isRunning: { try await self.isContainerRunning(name: name) },
            execCommand: { command, timeout in
                try await self.exec(name: name, command: command, timeout: timeout)
            }
        )
    }

    public func waitForSessionMarker(name: String, sessionID: String) async throws -> Bool {
        try await readinessProbes.waitForSessionMarker(
            name: name,
            sessionID: sessionID,
            execCommand: { command, timeout in
                try await self.exec(name: name, command: command, timeout: timeout)
            }
        )
    }

    public func isContainerRunning(name: String) async throws -> Bool {
        let infos = try await list(timeout: ContainerReadinessProbes.readinessProbeTimeout)
        guard let info = infos.first(where: { $0.name == name }) else { return false }
        if case .running = info.state { return true }
        return false
    }

    public func stop(name: String, timeout: TimeInterval = 120) async throws {
        logger.info("[cli] \(name): container stop")
        let (_, stderr, exitCode) = try await run(["stop", name], timeout: timeout, label: name)

        if exitCode != 0 {
            let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            logger.error("[cli] \(name): container stop failed: \(reason)")
            throw Workspace.WorkspaceError.containerStopFailed(reason: reason)
        }
        logger.info("[cli] \(name): container stop ok")
    }

    public func delete(name: String) async throws -> ContainerDeleteResult {
        logger.info("[cli] \(name): container rm -f")
        let (stdout, stderr, exitCode) = try await run(["rm", "-f", name], label: name)

        if exitCode == 0 {
            logger.info("[cli] \(name): container rm -f ok")
            return .deleted
        }

        let reason = Self.failureDiagnostic(stderr: stderr, stdout: stdout, exitCode: exitCode)
        if try await !list(timeout: 5).contains(where: { $0.name == name }) {
            logger.info("[cli] \(name): container rm -f already gone")
            return .alreadyGone
        }

        logger.error("[cli] \(name): container rm -f failed: \(reason)")
        throw Workspace.WorkspaceError.containerDeleteFailed(reason: reason)
    }

    public func exec(name: String, command: [String], timeout: TimeInterval = 120) async throws -> String {
        let fullCommand = "container exec \(name) \(command.joined(separator: " "))"
        var args = ["exec", name]
        args.append(contentsOf: command)

        logger.info("[cli] \(name): container exec \(command.joined(separator: " "))")
        let (stdout, stderr, exitCode) = try await run(args, timeout: timeout, label: name)

        if exitCode != 0 {
            let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            logger.error("[cli] \(name): container exec failed: \(reason)")
            throw Workspace.WorkspaceError.containerCommandFailed(command: fullCommand, reason: reason)
        }

        logger.info("[cli] \(name): container exec ok")
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func list(
        timeout: TimeInterval = 120,
        logging: ControlPlaneProbeLogging = .standard
    ) async throws -> [ContainerRuntimeInfo] {
        if logging == .standard {
            logger.info("[cli] app: container ls --all --format json")
        }
        let (stdout, stderr, exitCode) = try await run(
            ["ls", "--all", "--format", "json"],
            timeout: timeout
        )

        if exitCode != 0 {
            let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if logging == .standard {
                logger.error("[cli] app: container ls failed: \(reason)")
            }
            throw Workspace.WorkspaceError.containerCommandFailed(command: "container ls", reason: reason)
        }

        let entries: [ContainerInspection]
        do {
            entries = try JSONDecoder().decode([ContainerInspection].self, from: Data(stdout.utf8))
        } catch {
            if logging == .standard {
                logger.error("[cli] app: container ls JSON decode failed: \(error.localizedDescription)")
            }
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "container ls",
                reason: "The container list returned invalid JSON: \(error.localizedDescription)"
            )
        }

        var result: [ContainerRuntimeInfo] = []
        for entry in entries {
            guard entry.id.hasPrefix(AppConstants.containerNamePrefix) else {
                if logging == .standard {
                    logger.debug("[cli] app: skipping non-agentbottle container \(entry.id)")
                }
                continue
            }

            let identity = entry.identity
            result.append(ContainerRuntimeInfo(
                name: identity.name,
                state: Self.mapContainerState(entry.status.state),
                workspaceLabel: identity.workspaceLabel,
                imageReference: identity.imageReference,
                incarnation: identity.incarnation
            ))
        }
        return result
    }

    func run(
        _ arguments: [String],
        timeout: TimeInterval = 120,
        label: String = "app"
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let result = try await processExecutor.run(
            executableURL: URL(fileURLWithPath: containerPath),
            arguments: arguments,
            timeout: timeout,
            label: label
        )

        if result.timedOut {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "container",
                reason: "\(arguments.joined(separator: " ")) timed out after \(Int(timeout))s"
            )
        }
        if result.stdoutTruncated {
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "container",
                reason: "The command returned too much output."
            )
        }

        return (result.stdout, result.stderr, result.exitCode)
    }

    static func failureDiagnostic(stderr: String, stdout: String, exitCode: Int32) -> String {
        let trimmedStderr = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedStdout = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let diagnostics = [trimmedStderr, trimmedStdout].filter { !$0.isEmpty }
        if !diagnostics.isEmpty {
            return diagnostics.joined(separator: "\n")
        }

        return "exit code \(exitCode)"
    }

    private static func mapContainerState(_ raw: String) -> Workspace.WorkspaceState {
        switch raw.lowercased() {
        case "running": return .running
        case "stopped", "exited", "dead": return .stopped
        case "created": return .stopped
        case "paused": return .stopped
        default: return .error(.containerCommandFailed(command: "map state", reason: "unknown state: \(raw)"))
        }
    }
}
