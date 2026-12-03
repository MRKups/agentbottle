import Foundation
import OSLog

public struct WorkspaceStateMachine {

    public enum TransitionReason: Equatable, Sendable {
        case normal
        case reconciliation
    }

    private static let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "WorkspaceStateMachine")

    public static func validate(from old: Workspace.WorkspaceState, to new: Workspace.WorkspaceState, reason: TransitionReason, containerName: String = "unknown") throws {
        guard reason != .reconciliation else { return }

        if isValidTransition(from: old, to: new) { return }

        let description = "\(String(describing: old)) → \(String(describing: new))"
        logger.error("[lifecycle] \(containerName): invalid transition: \(description)")
        throw Workspace.WorkspaceError.invalidStateTransition(description: description)
    }

    private static func isValidTransition(from old: Workspace.WorkspaceState, to new: Workspace.WorkspaceState) -> Bool {
        switch (old, new) {
        case (.creating, .installing), (.creating, .starting), (.creating, .error):
            return true
        case (.stopped, .starting), (.stopped, .error):
            return true
        case (.starting, .running), (.starting, .installing), (.starting, .stopped), (.starting, .error):
            return true
        case (.installing, .starting), (.installing, .running), (.installing, .error):
            return true
        case (.running, .stopping), (.running, .error):
            return true
        case (.stopping, .stopped), (.stopping, .error):
            return true
        case (.error, .starting), (.error, .error):
            return true
        default:
            return false
        }
    }
}
