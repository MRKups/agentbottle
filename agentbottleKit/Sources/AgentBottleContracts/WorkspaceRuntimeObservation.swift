import Foundation

public struct WorkspaceRuntimeObservationUpdate: Sendable, Equatable {
    public let kernelRelease: String?
    public let executablePath: String?
    public let toolVersion: String?

    public init(kernelRelease: String? = nil, executablePath: String? = nil, toolVersion: String? = nil) {
        self.kernelRelease = kernelRelease
        self.executablePath = executablePath
        self.toolVersion = toolVersion
    }

    public var hasValues: Bool {
        kernelRelease != nil || executablePath != nil || toolVersion != nil
    }
}

public struct WorkspaceRuntimeDetailsObservation: Sendable, Equatable {
    public enum Kernel: Sendable, Equatable {
        case available(String)
        case unavailable(WorkspaceKernelVersionLookupError)
    }

    public enum ExecutablePath: Sendable, Equatable {
        case available(String)
        case unavailable(InstalledToolPathLookupError)
    }

    public enum ToolVersion: Sendable, Equatable {
        case available(String)
        case notReported
        case unavailable(InstalledToolVersionLookupError)
    }

    public let kernel: Kernel
    public let executablePath: ExecutablePath
    public let toolVersion: ToolVersion

    public init(kernel: Kernel, executablePath: ExecutablePath, toolVersion: ToolVersion) {
        self.kernel = kernel
        self.executablePath = executablePath
        self.toolVersion = toolVersion
    }

    public var update: WorkspaceRuntimeObservationUpdate {
        WorkspaceRuntimeObservationUpdate(
            kernelRelease: value(from: kernel),
            executablePath: value(from: executablePath),
            toolVersion: value(from: toolVersion)
        )
    }

    private func value(from outcome: Kernel) -> String? {
        guard case .available(let value) = outcome else { return nil }
        return value
    }

    private func value(from outcome: ExecutablePath) -> String? {
        guard case .available(let value) = outcome else { return nil }
        return value
    }

    private func value(from outcome: ToolVersion) -> String? {
        guard case .available(let value) = outcome else { return nil }
        return value
    }
}

public enum InstalledToolPathLookupError: Error, LocalizedError, Sendable, Equatable {
    case workspaceNotFound
    case workspaceNotRunning
    case shellCommandUnavailable
    case emptyOutput
    case malformedOutput
    case commandFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case .workspaceNotFound:
            return "The Workspace is no longer available."
        case .workspaceNotRunning:
            return "The Workspace must be running to locate the installed tool."
        case .shellCommandUnavailable:
            return "This Workspace does not have a saved executable that can be located."
        case .emptyOutput:
            return "The executable lookup did not return a path."
        case .malformedOutput:
            return "The executable lookup returned an invalid path."
        case .commandFailed(let reason):
            return "The executable lookup failed: \(reason)"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .workspaceNotFound:
            return "Return to Workspaces and choose another Workspace."
        case .workspaceNotRunning:
            return "Start the Workspace, then try again."
        case .shellCommandUnavailable:
            return "Open a shell in the Workspace to locate the tool."
        case .emptyOutput, .malformedOutput:
            return "Check that the tool is installed and its launch command is correct, then try again."
        case .commandFailed:
            return "Check that the Workspace is still running and the tool is installed, then try again."
        }
    }
}

public enum InstalledToolVersionLookupError: Error, LocalizedError, Sendable, Equatable {
    case workspaceNotFound
    case workspaceNotRunning
    case versionCommandUnavailable
    case emptyOutput
    case malformedOutput
    case commandFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case .workspaceNotFound:
            return "The Workspace is no longer available."
        case .workspaceNotRunning:
            return "The Workspace must be running to check the installed version."
        case .versionCommandUnavailable:
            return "This Workspace does not have a version check command."
        case .emptyOutput:
            return "The version command did not return a version."
        case .malformedOutput:
            return "The version command returned an invalid version."
        case .commandFailed(let reason):
            return "The installed version check failed: \(reason)"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .workspaceNotFound:
            return "Return to Workspaces and choose another Workspace."
        case .workspaceNotRunning:
            return "Start the Workspace, then check the version again."
        case .versionCommandUnavailable:
            return "Open a shell in the Workspace to check the tool's version."
        case .emptyOutput, .malformedOutput:
            return "Check that the installed tool supports its declared version command, then refresh the version."
        case .commandFailed:
            return "Check that the Workspace is still running and the tool is installed, then refresh the version."
        }
    }
}

public enum WorkspaceKernelVersionLookupError: Error, LocalizedError, Sendable, Equatable {
    case workspaceNotRunning
    case emptyOutput
    case malformedOutput
    case commandFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case .workspaceNotRunning:
            return "The Workspace must be running to check its Linux kernel."
        case .emptyOutput:
            return "The Linux kernel command did not return a version."
        case .malformedOutput:
            return "The Linux kernel command returned an invalid version."
        case .commandFailed(let reason):
            return "The Linux kernel check failed: \(reason)"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .workspaceNotRunning:
            return "Start the Workspace, then check the Linux kernel again."
        case .emptyOutput, .malformedOutput, .commandFailed:
            return "Check that the Workspace is still running, then refresh the Linux kernel version."
        }
    }
}
