import Foundation
import Testing
@testable import AgentBottleContracts

@Suite("Graceful quit workflow")
@MainActor
struct GracefulQuitWorkflowTests {
    @Test("active work times out without waiting for its completion")
    func activeWorkTimeoutReopensAdmission() async {
        let actions = TestActionManager(hasActiveRequests: true)
        let shutdown = TestShutdownExecutor(report: .init(stoppedWorkspaceIDs: [], failures: []))
        var prompts: [GracefulQuitPrompt] = []
        let workflow = GracefulQuitWorkflow(policy: .init(quiescenceTimeout: .zero, pollingInterval: .zero))

        let shouldTerminate = await workflow.run(actions: actions, shutdown: shutdown) { prompt in
            prompts.append(prompt)
            return .cancel
        }

        #expect(!shouldTerminate)
        #expect(actions.closedAdmission)
        #expect(actions.reopenedAdmission)
        #expect(shutdown.shutdownCallCount == 0)
        guard prompts.count == 1, case .activeWork = prompts.first else {
            Issue.record("Expected one active-work prompt")
            return
        }
    }

    @Test("partial shutdown failure requires a quit decision")
    func partialFailureCanBeCancelled() async {
        let actions = TestActionManager(hasActiveRequests: false)
        let shutdown = TestShutdownExecutor(report: .init(
            stoppedWorkspaceIDs: [UUID()],
            failures: [failure()]
        ), runningWorkspaceCount: 1)
        var prompts: [GracefulQuitPrompt] = []

        let shouldTerminate = await GracefulQuitWorkflow().run(actions: actions, shutdown: shutdown) { prompt in
            if case .runningWorkspaces = prompt {
                #expect(shutdown.shutdownCallCount == 0)
                return .stopAndQuit
            }
            prompts.append(prompt)
            return .cancel
        }

        #expect(!shouldTerminate)
        #expect(actions.reopenedAdmission)
        #expect(shutdown.shutdownCallCount == 1)
        guard prompts.count == 1, case .shutdownFailures(let report) = prompts.first else {
            Issue.record("Expected one partial shutdown report")
            return
        }
        #expect(report.stoppedWorkspaceIDs == shutdown.report.stoppedWorkspaceIDs)
        #expect(report.failures == shutdown.report.failures)
    }

    @Test("live workspaces require a decision before quitting", arguments: [false, true])
    func liveWorkspacesCanBeLeftRunningOrCancelQuit(quitAnyway: Bool) async {
        let actions = TestActionManager(hasActiveRequests: false)
        let shutdown = TestShutdownExecutor(
            report: .init(stoppedWorkspaceIDs: [], failures: []),
            runningWorkspaceCount: 1
        )

        var promptedCounts: [Int] = []
        let shouldTerminate = await GracefulQuitWorkflow().run(actions: actions, shutdown: shutdown) { prompt in
            guard case .runningWorkspaces(let count) = prompt else {
                Issue.record("Expected a live Workspace prompt")
                return .cancel
            }
            promptedCounts.append(count)
            return quitAnyway ? .quitAnyway : .cancel
        }

        #expect(promptedCounts == [1])
        #expect(shouldTerminate == quitAnyway)
        #expect(shutdown.shutdownCallCount == 0)
        #expect(actions.reopenedAdmission == !quitAnyway)
    }

    @Test("a stale completion cannot answer or overwrite a newer termination request")
    func staleCompletionCannotAffectNewRequest() {
        var replies: [Bool] = []
        let controller = AppTerminationController { replies.append($0) }

        #expect(controller.beginGracefulQuit())
        let firstRequestID = controller.gracefulQuitRequestID ?? UUID()
        controller.complete(requestID: firstRequestID, shouldTerminate: false)
        #expect(controller.beginGracefulQuit())
        let secondRequestID = controller.gracefulQuitRequestID ?? UUID()

        controller.complete(requestID: firstRequestID, shouldTerminate: true)

        #expect(controller.isTerminationInProgress)
        #expect(replies == [false])

        controller.complete(requestID: secondRequestID, shouldTerminate: true)
        controller.complete(requestID: secondRequestID, shouldTerminate: false)

        #expect(replies == [false, true])
        #expect(!controller.isTerminationInProgress)
    }

    @Test("a Workspace data reset excludes duplicate resets and graceful quit")
    func workspaceDataResetExcludesOtherAppOperations() {
        let controller = AppTerminationController()

        guard let resetRequestID = controller.beginWorkspaceDataReset() else {
            Issue.record("Expected reset operation to begin")
            return
        }
        #expect(controller.isWorkspaceDataResetInProgress)
        #expect(controller.beginWorkspaceDataReset() == nil)
        #expect(!controller.beginGracefulQuit())

        controller.completeWorkspaceDataReset(requestID: UUID())
        #expect(controller.isWorkspaceDataResetInProgress)

        controller.completeWorkspaceDataReset(requestID: resetRequestID)
        #expect(!controller.isWorkspaceDataResetInProgress)
        #expect(controller.beginGracefulQuit())
    }

    private func failure() -> WorkspaceShutdownFailure {
        WorkspaceShutdownFailure(
            workspaceID: UUID(),
            workspaceName: "Example",
            error: .containerStopFailed(reason: "Timed out")
        )
    }

}

@MainActor
private final class TestActionManager: GracefulQuitActionManaging {
    let hasActiveRequests: Bool
    private(set) var closedAdmission = false
    private(set) var reopenedAdmission = false

    init(hasActiveRequests: Bool) {
        self.hasActiveRequests = hasActiveRequests
    }

    func closeAdmissionForTermination() {
        closedAdmission = true
    }

    func reopenAdmissionAfterCancelledTermination() {
        reopenedAdmission = true
    }
}

@MainActor
private final class TestShutdownExecutor: GracefulShutdownExecuting {
    let report: WorkspaceShutdownReport
    let runningWorkspaceCount: Int
    private(set) var shutdownCallCount = 0

    init(report: WorkspaceShutdownReport, runningWorkspaceCount: Int = 0) {
        self.report = report
        self.runningWorkspaceCount = runningWorkspaceCount
    }

    func runningWorkspacesForShutdown() async throws -> [Workspace] {
        (0..<runningWorkspaceCount).map { _ in
            Workspace(
                name: "Test",
                state: .running,
                recipeID: "test",
                projectPath: URL(fileURLWithPath: "/tmp/test"),
                mountPoint: "/workspace",
                cpus: 1,
                memoryMB: 512,
                imageTag: "test:latest",
                baseImage: "ubuntu:26.04"
            )
        }
    }

    func gracefulShutdown() async throws -> WorkspaceShutdownReport {
        shutdownCallCount += 1
        return report
    }
}
