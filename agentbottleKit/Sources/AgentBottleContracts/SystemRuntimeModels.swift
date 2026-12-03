import Foundation

public struct ContainerControlPlaneProbe: Sendable, Hashable {
    public let clientVersion: ContainerRuntimeVersion
    public let serverVersion: ContainerRuntimeVersion

    public init(clientVersion: ContainerRuntimeVersion, serverVersion: ContainerRuntimeVersion) {
        self.clientVersion = clientVersion
        self.serverVersion = serverVersion
    }

    public var hasVersionSkew: Bool {
        clientVersion != serverVersion
    }
}

public enum ContainerControlPlaneProbeError: Error, Sendable, Equatable {
    case listFailed(reason: String)
    case systemVersionFailed(reason: String)
    case invalidSystemVersionResponse(output: String)
}

public struct ContainerSystemStatus: Sendable, Hashable {
    public enum State: String, Sendable, Hashable {
        case running
        case unregistered
        case notRunning = "not running"
    }

    public let state: State
    public let appRoot: URL?

    public init(state: State, appRoot: URL?) {
        self.state = state
        self.appRoot = appRoot
    }
}

public enum ContainerSystemStatusError: Error, Sendable, Equatable, LocalizedError {
    case commandFailed(reason: String)
    case invalidResponse(output: String)

    public var errorDescription: String? {
        switch self {
        case .commandFailed(let reason):
            return "The container service status check failed: \(reason)"
        case .invalidResponse:
            return "The container service returned an invalid status response."
        }
    }
}

public struct ContainerSystemProperties: Sendable, Hashable {
    public let kernelBinaryPath: String

    public init(kernelBinaryPath: String) {
        self.kernelBinaryPath = kernelBinaryPath
    }
}

public enum ContainerSystemPropertiesError: Error, Sendable, Equatable, LocalizedError {
    case commandFailed(reason: String)
    case invalidResponse(output: String)

    public var errorDescription: String? {
        switch self {
        case .commandFailed(let reason):
            return "The container runtime configuration check failed: \(reason)"
        case .invalidResponse:
            return "The container runtime returned an invalid configuration response."
        }
    }
}

public enum ControlPlaneProbeLogging: Sendable, Equatable {
    case standard
    case silent
}

public struct WorkspaceBuildPolicy: Sendable, Hashable {
    public let timeout: TimeInterval

    public init(timeout: TimeInterval) {
        self.timeout = timeout
    }

    public static let standard = WorkspaceBuildPolicy(timeout: 30 * 60)
    public static let timeout = standard.timeout
}

public struct BuildTranscript: Sendable, Hashable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
    public let timedOut: Bool
    public let timeout: TimeInterval
    public let stderrTruncated: Bool

    public init(
        stdout: String,
        stderr: String,
        exitCode: Int32,
        timedOut: Bool,
        timeout: TimeInterval = WorkspaceBuildPolicy.timeout,
        stderrTruncated: Bool = false
    ) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.timeout = timeout
        self.stderrTruncated = stderrTruncated
    }

    public var succeeded: Bool {
        exitCode == 0 && !timedOut
    }

    public var failureReason: String {
        if timedOut {
            return "container build timed out after \(Int(timeout)) seconds"
        }

        let trimmedStderr = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedStdout = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let diagnostics = [trimmedStderr, trimmedStdout].filter { !$0.isEmpty }
        if !diagnostics.isEmpty {
            return diagnostics.joined(separator: "\n")
        }

        return "container build exited with code \(exitCode)"
    }

    public var failureError: Workspace.WorkspaceError {
        let reason = failureReason
        if let kernelError = KernelConfigurationRequirementClassifier.error(for: reason) { return kernelError }
        if !timedOut, let executable = RecipeToolCheck.missingExecutable(in: reason) {
            return .launchExecutableNotFound(executable: executable)
        }
        return .containerCommandFailed(command: "container build", reason: reason)
    }
}

public struct ReadinessPhase: Sendable, Hashable {
    public enum Stage: Sendable, Hashable {
        case waitingForBoot
        case waitingForAgent
        case ready
    }

    public let attempt: Int
    public let maxAttempts: Int
    public let elapsed: Double
    public let stage: Stage
    public let message: String

    public init(
        attempt: Int,
        maxAttempts: Int,
        elapsed: Double,
        stage: Stage,
        message: String
    ) {
        self.attempt = attempt
        self.maxAttempts = maxAttempts
        self.elapsed = elapsed
        self.stage = stage
        self.message = message
    }
}

public struct ReadinessAttemptDiagnostic: Sendable, Hashable {
    public let attempt: Int
    public let maxAttempts: Int
    public let elapsed: TimeInterval
    public let stage: ReadinessPhase.Stage
    public let message: String

    public init(phase: ReadinessPhase) {
        attempt = phase.attempt
        maxAttempts = phase.maxAttempts
        elapsed = phase.elapsed
        stage = phase.stage
        message = phase.message
    }
}

public enum DefaultKernelProbe: Sendable, Hashable {
    case configured(location: URL)
    case configurationRequired(diagnostic: String)
    case unavailable(diagnostic: String)
}

public enum RecommendedKernelProbe: Sendable, Hashable {
    case matches
    case different
    case unavailable
}

public struct SystemRuntimeBaselineReport: Sendable, Hashable {
    public enum RuntimeFailure: Sendable, Hashable {
        case notFound
        case unsupported(ContainerRuntimeUnsupportedVersion)
        case unavailable
    }

    public enum RuntimeStatus: Sendable, Hashable {
        case ready(ContainerRuntime)
        case unavailable(RuntimeFailure)
    }

    public enum ControlPlaneStatus: Sendable, Hashable {
        case notChecked
        case ready(ContainerControlPlaneProbe)
        case unavailable(SystemRuntimeControlPlaneFailure)
        case versionMismatch(ContainerControlPlaneProbe)
    }

    public enum KernelStatus: Sendable, Hashable {
        case notChecked
        case configured(URL)
        case configurationRequired
        case unavailable
    }

    public let runtime: RuntimeStatus
    public let controlPlane: ControlPlaneStatus
    public let kernel: KernelStatus

    public init(
        runtime: RuntimeStatus,
        controlPlane: ControlPlaneStatus,
        kernel: KernelStatus
    ) {
        self.runtime = runtime
        self.controlPlane = controlPlane
        self.kernel = kernel
    }

    public var isReady: Bool {
        guard case .ready = runtime,
              case .ready = controlPlane,
              case .configured = kernel else {
            return false
        }
        return true
    }
}

public enum SystemRuntimeControlPlaneFailure: Sendable, Hashable {
    case unavailable
    case versionUnavailable
}

public enum SystemRuntimeLiveness: Sendable, Hashable {
    case ready
    case unavailable(SystemRuntimeControlPlaneFailure)
    case versionMismatch(ContainerControlPlaneProbe)
}

public struct RetryDelay: Sendable {
    public typealias Sleep = @Sendable (_ interval: TimeInterval) async throws -> Void

    private let sleepOperation: Sleep

    public init(sleep: @escaping Sleep) {
        sleepOperation = sleep
    }

    public func sleep(for interval: TimeInterval) async throws {
        try await sleepOperation(interval)
    }

    public static let live = RetryDelay { interval in
        try await Task.sleep(for: .seconds(interval))
    }
}
