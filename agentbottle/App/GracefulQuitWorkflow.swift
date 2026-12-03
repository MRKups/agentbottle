import Foundation
import AgentBottleContracts

@MainActor
protocol GracefulQuitActionManaging: AnyObject {
    var hasActiveRequests: Bool { get }
    func closeAdmissionForTermination()
    func reopenAdmissionAfterCancelledTermination()
}

@MainActor
protocol GracefulShutdownExecuting: AnyObject {
    var hasActiveShutdownWork: Bool { get }
    func runningWorkspacesForShutdown() async throws -> [Workspace]
    func gracefulShutdown() async throws -> WorkspaceShutdownReport
}

extension GracefulShutdownExecuting {
    var hasActiveShutdownWork: Bool { false }
}

enum GracefulQuitPrompt {
    case runningWorkspaces(count: Int)
    case activeWork
    case shutdownFailures(WorkspaceShutdownReport)
    case shutdownError
}

enum GracefulQuitDecision {
    case stopAndQuit
    case quitAnyway
    case cancel
}

struct GracefulQuitPolicy {
    let quiescenceTimeout: Duration
    let pollingInterval: Duration

    static let gracefulShutdown = GracefulQuitPolicy(
        quiescenceTimeout: .seconds(30),
        pollingInterval: .milliseconds(100)
    )
}

/// Coordinates termination policy without owning AppKit presentation.
@MainActor
struct GracefulQuitWorkflow {
    let policy: GracefulQuitPolicy

    init(policy: GracefulQuitPolicy = .gracefulShutdown) {
        self.policy = policy
    }

    func run(
        actions: some GracefulQuitActionManaging,
        shutdown: some GracefulShutdownExecuting,
        prompt: (GracefulQuitPrompt) -> GracefulQuitDecision
    ) async -> Bool {
        actions.closeAdmissionForTermination()

        guard await quiescesWithinPolicy(isBusy: { actions.hasActiveRequests || shutdown.hasActiveShutdownWork }) else {
            return resolveDecision(.activeWork, actions: actions, prompt: prompt)
        }

        do {
            let runningWorkspaces = try await shutdown.runningWorkspacesForShutdown()
            guard !runningWorkspaces.isEmpty else { return true }

            switch prompt(.runningWorkspaces(count: runningWorkspaces.count)) {
            case .stopAndQuit:
                break
            case .quitAnyway:
                return true
            case .cancel:
                actions.reopenAdmissionAfterCancelledTermination()
                return false
            }

            let report = try await shutdown.gracefulShutdown()
            guard !report.failures.isEmpty else { return true }
            return resolveDecision(.shutdownFailures(report), actions: actions, prompt: prompt)
        } catch {
            return resolveDecision(.shutdownError, actions: actions, prompt: prompt)
        }
    }

    private func quiescesWithinPolicy(isBusy: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: policy.quiescenceTimeout)

        while isBusy() {
            guard !Task.isCancelled, clock.now < deadline else { return false }
            let remaining = clock.now.duration(to: deadline)
            let delay = min(policy.pollingInterval, remaining)

            do {
                try await clock.sleep(for: delay)
            } catch {
                return false
            }
        }

        return true
    }

    private func resolveDecision(
        _ promptKind: GracefulQuitPrompt,
        actions: some GracefulQuitActionManaging,
        prompt: (GracefulQuitPrompt) -> GracefulQuitDecision
    ) -> Bool {
        switch prompt(promptKind) {
        case .stopAndQuit, .quitAnyway:
            return true
        case .cancel:
            actions.reopenAdmissionAfterCancelledTermination()
            return false
        }
    }
}
