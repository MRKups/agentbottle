import Foundation
import Observation
import AgentBottleContracts

/// Owns startup storage recovery policy without opening repositories or containers.
@MainActor
@Observable
final class WorkspaceStorageRecoveryController {
    private(set) var error: WorkspaceRepositoryError?
    private(set) var resetFailureMessage: String?

    var canResetWorkspaceData: Bool {
        switch error {
        case .storageCorrupted, .storageIncompatible:
            true
        default:
            false
        }
    }

    var title: String {
        switch error {
        case .storageBusy:
            "Workspace Data Is In Use"
        case .storageCorrupted:
            "Workspace Data Is Damaged"
        case .storageUnreadable:
            "Workspace Data Cannot Be Opened"
        case .storageIncompatible:
            "Workspace Data Needs Attention"
        default:
            "Workspace Data Cannot Be Opened"
        }
    }

    var message: String {
        guard let error else { return "" }
        guard let resetFailureMessage else {
            return "\(error.localizedDescription)\n\n\(error.recoverySuggestion ?? "Try again.")"
        }
        return "The reset did not finish: \(resetFailureMessage)\n\nReview the details before trying again."
    }

    func present(_ incomingError: Error) {
        let repositoryError = incomingError as? WorkspaceRepositoryError
            ?? .databaseOpenFailed(incomingError.localizedDescription)
        if case .databaseResetFailed(let message) = repositoryError,
           canResetWorkspaceData {
            resetFailureMessage = message
            return
        }
        error = repositoryError
        resetFailureMessage = nil
    }

    func clear() {
        error = nil
        resetFailureMessage = nil
    }
}
