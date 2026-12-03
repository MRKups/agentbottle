import Foundation

public struct Workspace: Codable, Identifiable, Hashable, Sendable {

    public let id: UUID
    public var name: String
    public private(set) var state: WorkspaceState
    public let recipeID: String
    public var terminalOverride: String?
    public var projectPath: URL
    public var projectFolderIdentity: WorkspaceFolderIdentity?
    public var runtimeContainerID: String?
    public var retiredContainer: ContainerInstanceIdentity?
    public var mountPoint: String
    public let cpus: Int
    public let memoryMB: Int
    public var memoryGB: Int { max(1, memoryMB / 1_024) }
    public let imageTag: String
    public let baseImage: String
    public var lastObservedKernelRelease: String?
    public var lastObservedExecutablePath: String?
    public var lastObservedToolVersion: String?
    public var isProvisioned: Bool
    public let createdAt: Date
    public var hasRunningContainerAfterFailure: Bool?

    public var hasRunningContainer: Bool {
        state == .running || (state.isError && hasRunningContainerAfterFailure == true)
    }

    public static let defaultCPUs = 2
    public static let defaultMemoryGB = 2
    public static let minCPUs = 1
    public static let minMemoryGB = 1
    public static let maxSupportedCPUs = 256
    public static let maxSupportedMemoryGB = 512
    public static let maxSupportedMemoryMB = maxSupportedMemoryGB * 1_024

    public enum WorkspaceInvariantError: Error, LocalizedError, Equatable, Sendable {
        case emptyName
        case nameTooLong(utf8Bytes: Int)
        case cpusOutOfRange(Int)
        case memoryOutOfRangeMB(Int)

        public var errorDescription: String? {
            switch self {
            case .emptyName:
                return "Workspace name cannot be empty."
            case .nameTooLong(let utf8Bytes):
                return "Workspace name exceeds 64 UTF-8 bytes (\(utf8Bytes))."
            case .cpusOutOfRange(let cpus):
                return "Workspace CPU count (\(cpus)) must be between \(Workspace.minCPUs) and \(Workspace.maxSupportedCPUs)."
            case .memoryOutOfRangeMB(let memoryMB):
                return "Workspace memory (\(memoryMB) MB) must be between 1 MB and \(Workspace.maxSupportedMemoryMB) MB."
            }
        }

        public var recoverySuggestion: String? {
            switch self {
            case .emptyName, .nameTooLong:
                return "Enter a non-empty Workspace name of at most 64 UTF-8 bytes."
            case .cpusOutOfRange:
                return "Choose a CPU count within the supported range and try again."
            case .memoryOutOfRangeMB:
                return "Choose a memory allocation within the supported range and try again."
            }
        }
    }

    public var containerName: String {
        runtimeContainerID ?? legacyContainerName
    }

    package static func containerID(for id: UUID) -> String {
        "\(AppConstants.containerNamePrefix)\(id.uuidString.lowercased())"
    }

    private var legacyContainerName: String {
        "\(AppConstants.containerNamePrefix)\(id.uuidString.prefix(8))"
    }

    package func legacyReplacementContainerID(for token: UUID) -> String {
        "\(legacyContainerName)-\(token.uuidString.lowercased())"
    }

    public static func normalizedWorkspaceName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else { return nil }
        return trimmed
    }

    public static func isValidName(_ name: String) -> Bool {
        normalizedWorkspaceName(name) != nil
    }

    public mutating func transition(to newState: WorkspaceState, reason: WorkspaceStateMachine.TransitionReason = .normal) throws {
        try WorkspaceStateMachine.validate(from: state, to: newState, reason: reason, containerName: containerName)
        state = newState
        hasRunningContainerAfterFailure = nil
    }

    public func forPersistence() -> Workspace {
        var copy = self
        copy.hasRunningContainerAfterFailure = nil
        switch copy.state {
        case .creating, .starting, .stopping, .installing, .running:
            copy.state = .stopped
        case .stopped, .error:
            break
        }
        return copy
    }

    public init(
        id: UUID = UUID(),
        name: String,
        state: WorkspaceState = .creating,
        recipeID: String,
        terminalOverride: String? = nil,
        projectPath: URL,
        mountPoint: String = "/workspace",
        cpus: Int = defaultCPUs,
        memoryGB: Int = defaultMemoryGB,
        memoryMB: Int? = nil,
        imageTag: String,
        baseImage: String,
        lastObservedKernelRelease: String? = nil,
        lastObservedExecutablePath: String? = nil,
        lastObservedToolVersion: String? = nil,
        isProvisioned: Bool = false,
        createdAt: Date = Date()
    ) {
        let resolvedMemoryMB = memoryMB ?? memoryGB * 1_024

        self.id = id
        self.name = name
        self.state = state
        self.recipeID = recipeID
        self.terminalOverride = terminalOverride
        self.projectPath = projectPath
        self.mountPoint = mountPoint
        self.cpus = cpus
        self.memoryMB = resolvedMemoryMB
        self.imageTag = imageTag
        self.baseImage = baseImage
        self.lastObservedKernelRelease = lastObservedKernelRelease
        self.lastObservedExecutablePath = lastObservedExecutablePath
        self.lastObservedToolVersion = lastObservedToolVersion
        self.isProvisioned = isProvisioned
        self.createdAt = createdAt
    }

    public static func validated(
        id: UUID = UUID(),
        name: String,
        state: WorkspaceState = .creating,
        recipeID: String,
        terminalOverride: String? = nil,
        projectPath: URL,
        mountPoint: String = "/workspace",
        cpus: Int = defaultCPUs,
        memoryGB: Int = defaultMemoryGB,
        memoryMB: Int? = nil,
        imageTag: String,
        baseImage: String,
        lastObservedKernelRelease: String? = nil,
        lastObservedExecutablePath: String? = nil,
        lastObservedToolVersion: String? = nil,
        isProvisioned: Bool = false,
        createdAt: Date = Date()
    ) throws(WorkspaceInvariantError) -> Workspace {
        let workspace = Workspace(
            id: id,
            name: name,
            state: state,
            recipeID: recipeID,
            terminalOverride: terminalOverride,
            projectPath: projectPath,
            mountPoint: mountPoint,
            cpus: cpus,
            memoryGB: memoryGB,
            memoryMB: memoryMB,
            imageTag: imageTag,
            baseImage: baseImage,
            lastObservedKernelRelease: lastObservedKernelRelease,
            lastObservedExecutablePath: lastObservedExecutablePath,
            lastObservedToolVersion: lastObservedToolVersion,
            isProvisioned: isProvisioned,
            createdAt: createdAt
        )
        try workspace.validateInvariants()
        return workspace
    }

    public func validateInvariants() throws(WorkspaceInvariantError) {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw .emptyName
        }
        if name.utf8.count > 64 {
            throw .nameTooLong(utf8Bytes: name.utf8.count)
        }
        guard cpus >= Self.minCPUs, cpus <= Self.maxSupportedCPUs else {
            throw .cpusOutOfRange(cpus)
        }
        guard memoryMB > 0, memoryMB <= Self.maxSupportedMemoryMB else {
            throw .memoryOutOfRangeMB(memoryMB)
        }
    }

    public var hasValidInvariants: Bool {
        do {
            try validateInvariants()
            return true
        } catch {
            return false
        }
    }
}

// MARK: - WorkspaceState

extension Workspace {

    public enum WorkspaceState: Codable, Hashable, Sendable {
        case creating
        case stopped
        case starting
        case stopping
        case running
        case installing
        case error(WorkspaceError)

        public var displayName: String {
            switch self {
            case .creating:   return "Creating"
            case .stopped:    return "Stopped"
            case .starting:   return "Starting"
            case .stopping:   return "Stopping"
            case .running:    return "Running"
            case .installing: return "Building Image"
            case .error:      return "Error"
            }
        }

        public var isError: Bool {
            if case .error = self { return true }
            return false
        }

        public var isTransitional: Bool {
            switch self {
            case .creating, .starting, .stopping, .installing:
                return true
            case .stopped, .running, .error:
                return false
            }
        }

        /// An incomplete creation resumed after launch must enter starting before rebuilding.
        public var requiresStartBeforeInstalling: Bool {
            switch self {
            case .stopped, .error:
                return true
            case .creating, .starting, .stopping, .running, .installing:
                return false
            }
        }

        private enum CodingKeys: String, CodingKey {
            case kind, error
        }

        private enum Kind: String, Codable {
            case creating, stopped, starting, stopping, running, installing, error

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                let raw = try container.decode(String.self)
                self = Kind(rawValue: raw) ?? .error
            }
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(Kind.self, forKey: .kind) {
            case .creating:   self = .creating
            case .stopped:    self = .stopped
            case .starting:   self = .starting
            case .stopping:   self = .stopping
            case .running:    self = .running
            case .installing: self = .installing
            case .error:
                do {
                    let error = try container.decode(WorkspaceError.self, forKey: .error)
                    self = .error(error)
                } catch {
                    self = .error(.cliNotFound)
                }
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .creating:
                try container.encode(Kind.creating, forKey: .kind)
            case .stopped:
                try container.encode(Kind.stopped, forKey: .kind)
            case .starting:
                try container.encode(Kind.starting, forKey: .kind)
            case .stopping:
                try container.encode(Kind.stopping, forKey: .kind)
            case .running:
                try container.encode(Kind.running, forKey: .kind)
            case .installing:
                try container.encode(Kind.installing, forKey: .kind)
            case .error(let error):
                try container.encode(Kind.error, forKey: .kind)
                try container.encode(error, forKey: .error)
            }
        }
    }
}

// MARK: - WorkspaceError

extension Workspace {

    public enum WorkspaceError: Error, Codable, Hashable, Sendable {
        case cliNotFound
        case containerCreateFailed(reason: String)
        case containerStartFailed(reason: String)
        case readinessTimedOut(reason: String)
        case containerStopFailed(reason: String)
        case containerDeleteFailed(reason: String)
        case containerOwnershipUnverified
        case imageCleanupFailed(reason: String)
        case containerCommandFailed(command: String, reason: String)
        case agentInstallationFailed(reason: String)
        case launchExecutableNotFound(executable: String)
        case kernelNotConfigured(reason: String)
        case kernelConfigurationRequired(reason: String)
        case invalidWorkspaceName(reason: String)
        case invalidStateTransition(description: String)
        case toolNotReady(tool: String)
    }
}

extension Workspace.WorkspaceError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return "The container CLI was not found."
        case .containerCreateFailed(let reason):
            return "Failed to create Workspace: \(Self.sanitizeCLIError(reason))"
        case .containerStartFailed(let reason):
            return "Failed to start Workspace: \(Self.sanitizeCLIError(reason))"
        case .readinessTimedOut(let reason):
            return "Workspace did not become ready in time: \(Self.sanitizeCLIError(reason))"
        case .containerStopFailed(let reason):
            return "Failed to stop Workspace: \(Self.sanitizeCLIError(reason))"
        case .containerDeleteFailed(let reason):
            return "Failed to delete Workspace: \(Self.sanitizeCLIError(reason))"
        case .containerOwnershipUnverified:
            return "agentBottle could not verify that this container belongs to the Workspace."
        case .imageCleanupFailed(let reason):
            return "Failed to remove the temporary build image: \(Self.sanitizeCLIError(reason))"
        case .containerCommandFailed(_, let reason):
            return "Command failed: \(Self.sanitizeCLIError(reason))"
        case .agentInstallationFailed(let reason):
            return "Failed to install agent: \(Self.sanitizeCLIError(reason))"
        case .launchExecutableNotFound(let executable):
            return "The build did not install a runnable command named \(executable)."
        case .kernelNotConfigured(let reason):
            return "Failed to configure Linux kernel: \(Self.sanitizeCLIError(reason))"
        case .kernelConfigurationRequired(let reason):
            return "Linux kernel configuration is required: \(Self.sanitizeCLIError(reason))"
        case .invalidWorkspaceName(let reason):
            return "Invalid Workspace name: \(reason)"
        case .invalidStateTransition(let description):
            return "Invalid Workspace state transition: \(description)"
        case .toolNotReady(let tool):
            return "\(tool) did not pass its Workspace tool check."
        }
    }

    public var failureReason: String? {
        switch self {
        case .cliNotFound:
            return "The `container` command-line tool is not installed in a standard location."
        case .containerCreateFailed:
            return "The container runtime was unable to create the virtual machine."
        case .containerStartFailed:
            return "The container runtime was unable to start the virtual machine."
        case .readinessTimedOut:
            return "The virtual machine started but did not become ready before the timeout."
        case .containerStopFailed:
            return "The container runtime was unable to stop the virtual machine."
        case .containerDeleteFailed:
            return "The container runtime was unable to remove the virtual machine."
        case .containerOwnershipUnverified:
            return "A container with this name has different or missing ownership information."
        case .imageCleanupFailed:
            return "The container runtime was unable to remove the temporary build image."
        case .containerCommandFailed:
            return "The `container` command exited with an error."
        case .agentInstallationFailed:
            return "The agent package could not be installed inside the Workspace."
        case .launchExecutableNotFound:
            return "The launch executable is missing or not executable in the built image."
        case .kernelNotConfigured:
            return "The Linux kernel for ARM64 virtual machines is not configured."
        case .kernelConfigurationRequired:
            return "The container runtime requires the Linux kernel for ARM64 virtual machines to be configured."
        case .invalidWorkspaceName:
            return "The Workspace name must be non-empty and at most 64 characters."
        case .invalidStateTransition:
            return "The Workspace state machine detected an invalid state transition."
        case .toolNotReady:
            return "The launch executable is missing or the detection command did not succeed."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .cliNotFound:
            return "Install Apple's container runtime or use Homebrew, then run System Check again."
        case .containerCreateFailed:
            return "Check that the container daemon is running and the project path is accessible."
        case .containerStartFailed:
            return "Check that the Workspace has sufficient CPU and memory, and the container daemon is running."
        case .readinessTimedOut:
            return "Retry the readiness check. If the Workspace still does not become ready, recreate it."
        case .containerStopFailed:
            return "The Workspace may already be stopped. You can try refreshing the Workspace list."
        case .containerDeleteFailed:
            return "Retry deleting the Workspace. If the issue persists, restart agentBottle and try again."
        case .containerOwnershipUnverified:
            return "Inspect the container in Apple's runtime before making changes to it."
        case .imageCleanupFailed:
            return "Retry the Workspace setup. The Workspace will start after its temporary build image is removed."
        case .containerCommandFailed:
            return "Check that the container daemon is running and the Workspace is in the expected state."
        case .agentInstallationFailed:
            return "Check that the Workspace has network access and sufficient disk space. You can try recreating the Workspace."
        case .launchExecutableNotFound:
            return "Set Launch command to the Linux executable name or full path, not the package name."
        case .kernelNotConfigured:
            return "Run 'container system kernel set --recommended --arch arm64 --force' from Terminal, or use the Configure Kernel button in the System view."
        case .kernelConfigurationRequired:
            return "Run 'container system kernel set --recommended --arch arm64 --force' from Terminal, then retry the operation."
        case .invalidWorkspaceName:
            return "Enter a non-empty Workspace name of at most 64 characters."
        case .invalidStateTransition:
            return "This is an internal error. Please restart agentBottle. If the issue persists, report it."
        case .toolNotReady:
            return "Check the recipe’s Launch command and Detection command. Retry if the tool takes time to become ready."
        }
    }

    private static func sanitizeCLIError(_ raw: String) -> String {
        var text = raw

        if let causeRange = text.range(of: " (cause: ") {
            text = String(text[..<causeRange.lowerBound])
        }

        text = text
            .replacingOccurrences(of: "Error: internalError: \"", with: "")
            .replacingOccurrences(of: "Error: ", with: "")
            .replacingOccurrences(of: "internalError: \"", with: "")
            .replacingOccurrences(of: "\"", with: "")

        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if text.isEmpty {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }
}
