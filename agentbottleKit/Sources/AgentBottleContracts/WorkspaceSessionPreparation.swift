import Foundation

public enum WorkspaceSessionKind: Sendable, Hashable {
    case agent
    case shell
}

public struct PreparedWorkspaceSession: Sendable, Equatable {
    public let workspace: Workspace
    public let displayName: String
    public let command: [String]
    public let containerIdentity: ContainerInstanceIdentity

    public init(workspace: Workspace, displayName: String, command: [String], containerIdentity: ContainerInstanceIdentity) {
        self.workspace = workspace
        self.displayName = displayName
        self.command = command
        self.containerIdentity = containerIdentity
    }
}

public enum WorkspaceSessionPreparationError: Error, LocalizedError, Sendable, Equatable {
    case workspaceNotRunning

    public var errorDescription: String? {
        switch self {
        case .workspaceNotRunning:
            "The Workspace is not running. Start it before launching a terminal."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .workspaceNotRunning:
            "Click Start next to the Workspace, then try launching again."
        }
    }
}
