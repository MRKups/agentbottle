import Foundation

public struct AdvisoryLockError: Error, LocalizedError, Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case contended
        case unavailable
    }

    public let kind: Kind
    public let identity: String

    public init(kind: Kind, identity: String) {
        self.kind = kind
        self.identity = identity
    }

    public var errorDescription: String? {
        switch kind {
        case .contended:
            return "Another agentBottle process is already running this operation. Wait for it to finish, then try again."
        case .unavailable:
            return "agentBottle could not reserve this operation. Check that Application Support is writable, then try again."
        }
    }
}

public enum WorkspaceRepositoryError: LocalizedError, Sendable, Hashable {
    case storageURLUnavailable
    case storageBusy
    case storageCorrupted(String)
    case storageUnreadable(String)
    case storageIncompatible
    case databaseOpenFailed(String)
    case databaseOperationFailed(String)
    case databaseResetFailed(String)
    case creationAttemptNotFound
    case capturedTemplateNotFound
    case initialCreationMismatch

    public var errorDescription: String? {
        switch self {
        case .storageURLUnavailable:
            return "Cannot locate the Application Support directory."
        case .storageBusy:
            return "Workspace data is already in use by another agentBottle process."
        case .storageCorrupted:
            return "Workspace data is damaged. Nothing has been changed."
        case .storageUnreadable(let message):
            return "Workspace data cannot be opened: \(message)"
        case .storageIncompatible:
            return "Workspace data is incompatible with this version of agentBottle. Nothing has been changed."
        case .databaseOpenFailed(let message):
            return "Failed to open database: \(message)"
        case .databaseOperationFailed(let message):
            return "Database operation failed: \(message)"
        case .databaseResetFailed(let message):
            return "Failed to reset Workspace data: \(message)"
        case .creationAttemptNotFound:
            return "The Workspace creation attempt could not be found."
        case .capturedTemplateNotFound:
            return "The Workspace's saved creation setup could not be found."
        case .initialCreationMismatch:
            return "The Workspace creation data does not match its saved setup."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .storageURLUnavailable:
            return "Check that your user account has a valid home directory."
        case .storageBusy:
            return "Close the other agentBottle window or command-line session, then try again."
        case .storageCorrupted:
            return "Try again. If the problem remains, Reset Workspace List backs up the database and leaves containers in place."
        case .storageUnreadable:
            return "Check permissions on ~/Library/Application Support/agentBottle/ and try again."
        case .storageIncompatible:
            return "Reset Workspace List backs up the database and leaves containers in place."
        case .databaseOpenFailed:
            return "Check permissions on ~/Library/Application Support/agentBottle/ and restart the app."
        case .databaseOperationFailed:
            return "Restart the app. If the issue persists, review the Workspace data location before choosing any reset option."
        case .databaseResetFailed:
            return "Review the reset details before trying again. The reset does not delete containers."
        case .creationAttemptNotFound:
            return "Refresh the Workspace list and retry the operation."
        case .capturedTemplateNotFound:
            return "This Workspace's saved creation data is incomplete. Delete the Workspace and create it again."
        case .initialCreationMismatch:
            return "Create the Workspace again so its saved configuration is consistent."
        }
    }
}
