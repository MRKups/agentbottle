import AppKit
import Observation
import AgentBottleContracts

@MainActor
@Observable
final class AppTerminationController {
    private enum AppOperation: Equatable {
        case idle
        case resettingWorkspaceData(UUID)
        case quitting(UUID)
    }

    private var operation: AppOperation = .idle
    private let terminationReply: (Bool) -> Void

    init(terminationReply: @escaping (Bool) -> Void = { allowTermination in
        NSApplication.shared.reply(toApplicationShouldTerminate: allowTermination)
    }) {
        self.terminationReply = terminationReply
    }

    var isTerminationInProgress: Bool {
        gracefulQuitRequestID != nil
    }

    var gracefulQuitRequestID: UUID? {
        guard case .quitting(let requestID) = operation else { return nil }
        return requestID
    }

    var workspaceDataResetRequestID: UUID? {
        guard case .resettingWorkspaceData(let requestID) = operation else { return nil }
        return requestID
    }

    var isWorkspaceDataResetInProgress: Bool {
        workspaceDataResetRequestID != nil
    }

    func beginGracefulQuit() -> Bool {
        guard case .idle = operation else { return false }
        operation = .quitting(UUID())
        return true
    }

    func beginWorkspaceDataReset() -> UUID? {
        guard case .idle = operation else { return nil }
        let requestID = UUID()
        operation = .resettingWorkspaceData(requestID)
        return requestID
    }

    func completeWorkspaceDataReset(requestID: UUID) {
        guard workspaceDataResetRequestID == requestID else { return }
        operation = .idle
    }

    func presentResetInProgressQuitAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Workspace data is being reset."
        alert.informativeText = "Wait for the reset to finish before quitting."
        alert.addButton(withTitle: "OK")
        AppAlertPresentation.runModal(alert)
    }

    func presentQuitDecision(for prompt: GracefulQuitPrompt) -> GracefulQuitDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning

        switch prompt {
        case .runningWorkspaces(let count):
            alert.messageText = count == 1 ? "You have 1 running Workspace." : "You have \(count) running Workspaces."
            alert.informativeText = "What would you like to do?"
        case .activeWork:
            alert.messageText = "Workspace activity is still in progress."
            alert.informativeText = "Wait for the active Workspace activity to finish, or quit now and leave its current state unchanged."
        case .shutdownFailures(let report):
            alert.messageText = "Some Workspaces could not be stopped."
            alert.informativeText = report.failures.count == 1
                ? "1 Workspace could not be stopped. Quit now, or cancel and review its status."
                : "\(report.failures.count) Workspaces could not be stopped. Quit now, or cancel and review their status."
        case .shutdownError:
            alert.messageText = "Workspaces could not be prepared for shutdown."
            alert.informativeText = "Quit now, or cancel and review the Workspace status."
        }

        switch prompt {
        case .runningWorkspaces:
            alert.addButton(withTitle: "Stop Workspaces and Quit")
            alert.addButton(withTitle: "Quit Anyway")
            alert.addButton(withTitle: "Cancel")
            switch AppAlertPresentation.runModal(alert) {
            case .alertFirstButtonReturn: return .stopAndQuit
            case .alertSecondButtonReturn: return .quitAnyway
            default: return .cancel
            }
        case .activeWork, .shutdownFailures, .shutdownError:
            alert.addButton(withTitle: "Quit Anyway")
            alert.addButton(withTitle: "Cancel")
            return AppAlertPresentation.runModal(alert) == .alertFirstButtonReturn ? .quitAnyway : .cancel
        }
    }

    /// Completes one AppKit termination request exactly once and ignores stale workers.
    func complete(requestID: UUID, shouldTerminate: Bool) {
        guard gracefulQuitRequestID == requestID else { return }
        operation = .idle
        terminationReply(shouldTerminate)
    }
}
