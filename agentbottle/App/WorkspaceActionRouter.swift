import Foundation
import Observation
import AgentBottleContracts

@MainActor
protocol WorkspaceActionExecuting: AnyObject {
    func execute(_ action: WorkspaceAction) async throws -> WorkspaceActionExecution
}

enum WorkspaceActionExecution {
    case completed
    case showWorkspaces
    case showWorkspace(Workspace.ID)
}

@MainActor
@Observable
final class WorkspaceActionRouter {
    struct Request: Identifiable {
        let id: UUID
        let action: WorkspaceAction
    }

    struct RecoveryRecord: Identifiable, Hashable {
        let recovery: WorkspaceLifecycleRecovery

        var id: UUID { recovery.operationID }
    }

    struct CreateWorkspacePresentation: Identifiable, Equatable {
        let recipe: BuildRecipe

        var id: String { recipe.id }
    }

    struct CreationFailure: Equatable, Sendable {
        let requestID: UUID
        let workspaceID: Workspace.ID
        let message: String
        let recoverySuggestion: String?
    }

    enum SheetPresentation: Identifiable, Equatable {
        case create(CreateWorkspacePresentation)
        case recovery(RecoveryRecord)

        var id: String {
            switch self {
            case .create(let presentation):
                "create-\(presentation.id)"
            case .recovery(let record):
                "recovery-\(record.id.uuidString)"
            }
        }
    }

    enum NavigationRequest: Equatable {
        case workspaces
        case workspaceDetail(Workspace.ID)
        case system
    }

    private(set) var activeRequests: [Request] = []
    private(set) var recoveries: [RecoveryRecord] = []
    var errorAlert: AlertableError?
    private(set) var creationFailure: CreationFailure?
    private(set) var navigationRequest: NavigationRequest?
    private(set) var presentedSheet: SheetPresentation?
    private(set) var acceptsNewActions = true
    private var isRecoveryPresentationSuspended = false

    var presentedRecovery: RecoveryRecord? {
        guard case .recovery(let record) = presentedSheet else { return nil }
        return record
    }

    @discardableResult
    func submit(_ action: WorkspaceAction) -> UUID {
        let request = Request(id: UUID(), action: action)
        guard acceptsNewActions else {
            errorAlert = AlertableError(
                message: "The app is preparing to quit. Wait for the current work to finish or cancel quitting."
            )
            return request.id
        }
        guard validateRecoveryAction(action) else { return request.id }
        if let workspaceID = action.operationWorkspaceID,
           let existing = activeRequests.first(where: { $0.action.operationWorkspaceID == workspaceID }) {
            return existing.id
        }
        switch action {
        case .create:
            creationFailure = nil
        case .retryStart:
            if case .create = presentedSheet {
                creationFailure = nil
            }
        default:
            break
        }
        activeRequests.append(request)
        return request.id
    }

    func clearCreationFailure() {
        creationFailure = nil
    }

    func closeAdmissionForTermination() {
        acceptsNewActions = false
    }

    func reopenAdmissionAfterCancelledTermination() {
        acceptsNewActions = true
    }

    func isRecoveryActionActive(for recovery: WorkspaceLifecycleRecovery) -> Bool {
        activeRequests.contains { request in
            switch request.action {
            case .retryReadiness(let activeRecovery),
                 .recreate(let activeRecovery),
                 .cancelReadinessRecovery(let activeRecovery):
                activeRecovery.workspaceID == recovery.workspaceID && activeRecovery.operationID == recovery.operationID
            default:
                false
            }
        }
    }

    func synchronizeRecoveries(_ incoming: [WorkspaceLifecycleRecovery]) {
        var current: [RecoveryRecord] = []
        for recovery in incoming {
            current.removeAll { $0.recovery.workspaceID == recovery.workspaceID }
            current.append(RecoveryRecord(recovery: recovery))
        }
        recoveries = current
        if current.first != nil {
            presentPendingRecovery()
        } else if case .recovery = presentedSheet {
            presentedSheet = nil
        }
    }

    func presentCreateWorkspace(for recipe: BuildRecipe) {
        guard acceptsNewActions else {
            errorAlert = AlertableError(
                message: "The app is preparing to quit. Wait for the current work to finish or cancel quitting."
            )
            return
        }
        guard presentedRecovery == nil else { return }
        creationFailure = nil
        presentedSheet = .create(CreateWorkspacePresentation(recipe: recipe))
    }

    func dismissCreateWorkspace() {
        guard case .create = presentedSheet else { return }
        creationFailure = nil
        presentedSheet = nil
        presentPendingRecovery()
    }

    func consumeNavigationRequest(_ request: NavigationRequest) {
        guard navigationRequest == request else { return }
        navigationRequest = nil
    }

    func openSystemForRuntimePreflight() {
        if errorAlert?.kind == .runtimePreflight { errorAlert = nil }
        isRecoveryPresentationSuspended = !recoveries.isEmpty
        dismissCreateWorkspace()
        if case .recovery = presentedSheet { presentedSheet = nil }
        navigationRequest = .system
    }

    func resumeRecoveryIfSuspended() {
        guard isRecoveryPresentationSuspended else { return }
        isRecoveryPresentationSuspended = false
        presentPendingRecovery()
    }

    func perform(_ request: Request, executor: some WorkspaceActionExecuting) async {
        guard activeRequests.contains(where: { $0.id == request.id }) else { return }
        let isCreateSheetFlow: Bool
        let createFlowWorkspaceID: Workspace.ID?
        switch request.action {
        case .create(let input):
            isCreateSheetFlow = true
            createFlowWorkspaceID = input.workspaceID
        case .retryStart(let workspaceID) where isCreateSheetPresented:
            isCreateSheetFlow = true
            createFlowWorkspaceID = workspaceID
        default:
            isCreateSheetFlow = false
            createFlowWorkspaceID = nil
        }

        defer {
            activeRequests.removeAll { $0.id == request.id }
            if isCreateSheetFlow {
                presentPendingRecovery(replacingCreateSheet: true)
            }
        }

        do {
            switch try await executor.execute(request.action) {
            case .completed:
                if case .retryStart(let workspaceID) = request.action,
                   isCreateSheetPresented,
                   !recoveries.contains(where: { $0.recovery.workspaceID == workspaceID }) {
                    dismissCreateWorkspace()
                    navigationRequest = .workspaceDetail(workspaceID)
                }
            case .showWorkspaces:
                navigationRequest = .workspaces
            case .showWorkspace(let workspaceID):
                dismissCreateWorkspace()
                navigationRequest = .workspaceDetail(workspaceID)
            }
        } catch is CancellationError {
            return
        } catch is WorkspaceLifecyclePreflightError {
            errorAlert = .runtimePreflight
        } catch {
            if let failedWorkspaceID = createFlowWorkspaceID {
                creationFailure = CreationFailure(
                    requestID: request.id,
                    workspaceID: failedWorkspaceID,
                    message: error.localizedDescription,
                    recoverySuggestion: (error as? LocalizedError)?.recoverySuggestion
                )
                if !isCreateSheetPresented {
                    errorAlert = AlertableError(message: error.localizedDescription)
                }
            } else {
                errorAlert = AlertableError(message: error.localizedDescription)
            }
        }
    }

    private var isCreateSheetPresented: Bool {
        if case .create = presentedSheet { return true }
        return false
    }

    private func validateRecoveryAction(_ action: WorkspaceAction) -> Bool {
        let recovery: WorkspaceLifecycleRecovery
        switch action {
        case .retryReadiness(let value), .recreate(let value), .cancelReadinessRecovery(let value):
            recovery = value
        default:
            return true
        }

        guard recoveries.contains(where: { $0.recovery == recovery }) else {
            errorAlert = AlertableError(
                message: "This recovery action is no longer current. Review the Workspace status and try again."
            )
            return false
        }
        guard !isRecoveryActionActive(for: recovery) else {
            errorAlert = AlertableError(
                message: "This recovery action is already in progress."
            )
            return false
        }
        if case .recreate = action, !recovery.canRecreate {
            errorAlert = AlertableError(
                message: "This Workspace cannot be recreated because its incomplete creation is no longer available."
            )
            return false
        }
        return true
    }

    private func presentPendingRecovery(replacingCreateSheet: Bool = false) {
        guard !isRecoveryPresentationSuspended, let record = recoveries.first else { return }
        if case .create = presentedSheet, !replacingCreateSheet {
            return
        }
        presentedSheet = .recovery(record)
    }

}

extension WorkspaceActionRouter: GracefulQuitActionManaging {
    var hasActiveRequests: Bool {
        !activeRequests.isEmpty
    }
}
