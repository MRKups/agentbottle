import Foundation

public struct WorkspaceLifecycleRecovery: Sendable, Hashable {
    public enum Context: Sendable, Hashable {
        case creation
        case start
        case recreation
        case readinessRetry
    }

    public let workspaceID: Workspace.ID
    public let operationID: UUID
    public let context: Context
    public let error: Workspace.WorkspaceError
    public let canRecreate: Bool
    public let readinessDiagnostics: [ReadinessAttemptDiagnostic]

    public init(
        workspaceID: Workspace.ID,
        operationID: UUID,
        context: Context,
        error: Workspace.WorkspaceError,
        canRecreate: Bool,
        readinessDiagnostics: [ReadinessAttemptDiagnostic] = []
    ) {
        self.workspaceID = workspaceID
        self.operationID = operationID
        self.context = context
        self.error = error
        self.canRecreate = canRecreate
        self.readinessDiagnostics = readinessDiagnostics
    }
}

public enum WorkspaceLifecycleEvent: Sendable {
    case workspaceUpdated(Workspace)
    case workspaceDeleted(Workspace.ID)
    case progress(WorkspaceBuildProgress)
    case buildOutput(BuildHistoryEntry)
    case recovery(WorkspaceLifecycleRecovery)
}

public typealias WorkspaceLifecycleEventHandler = @Sendable (WorkspaceLifecycleEvent) async -> Void

public struct WorkspaceStopPolicy: Sendable, Hashable {
    public let runtimeTimeout: TimeInterval

    public init(runtimeTimeout: TimeInterval) {
        self.runtimeTimeout = runtimeTimeout
    }

    public static let userInitiated = WorkspaceStopPolicy(runtimeTimeout: 120)
    public static let gracefulQuit = WorkspaceStopPolicy(runtimeTimeout: 30)
}

public struct WorkspaceShutdownFailure: Sendable, Hashable {
    public let workspaceID: Workspace.ID
    public let workspaceName: String
    public let error: Workspace.WorkspaceError

    public init(workspaceID: Workspace.ID, workspaceName: String, error: Workspace.WorkspaceError) {
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.error = error
    }
}

public struct WorkspaceShutdownReport: Sendable, Hashable {
    public let stoppedWorkspaceIDs: [Workspace.ID]
    public let failures: [WorkspaceShutdownFailure]

    public init(stoppedWorkspaceIDs: [Workspace.ID], failures: [WorkspaceShutdownFailure]) {
        self.stoppedWorkspaceIDs = stoppedWorkspaceIDs
        self.failures = failures
    }
}
