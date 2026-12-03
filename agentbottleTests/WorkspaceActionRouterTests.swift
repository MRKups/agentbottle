import Foundation
import Testing
@testable import AgentBottleContracts

@Suite("Workspace action routing")
@MainActor
struct WorkspaceActionRouterTests {
    @Test("recoveries remain correlated by Workspace and operation")
    func recoveriesRemainCorrelated() {
        let router = WorkspaceActionRouter()
        let first = recovery(workspaceID: UUID(), operationID: UUID(), canRecreate: true)
        let superseded = recovery(workspaceID: first.workspaceID, operationID: UUID(), canRecreate: false)
        let second = recovery(workspaceID: UUID(), operationID: UUID(), canRecreate: false)

        router.synchronizeRecoveries([superseded, first, second])

        #expect(router.recoveries.map(\.recovery) == [first, second])
        #expect(router.presentedRecovery?.recovery == first)
        #expect(!router.isRecoveryActionActive(for: first))
        router.submit(.recreate(first))
        #expect(router.isRecoveryActionActive(for: first))
        #expect(!router.isRecoveryActionActive(for: second))
    }

    @Test("a recovery waits until an open creation sheet closes")
    func recoveryWaitsUntilOpenCreationSheetCloses() {
        let router = WorkspaceActionRouter()
        let recipe = sampleRecipe()
        let recovery = recovery(workspaceID: UUID(), operationID: UUID(), canRecreate: true)

        router.presentCreateWorkspace(for: recipe)
        router.synchronizeRecoveries([recovery])

        #expect(router.presentedRecovery == nil)
        router.dismissCreateWorkspace()
        #expect(router.presentedRecovery?.recovery == recovery)
    }

    @Test("stale, duplicate, and ineligible recovery actions are rejected before execution")
    func invalidRecoveryActionsDoNotStartRequests() {
        let router = WorkspaceActionRouter()
        let current = recovery(workspaceID: UUID(), operationID: UUID(), canRecreate: false)
        let stale = recovery(workspaceID: current.workspaceID, operationID: UUID(), canRecreate: true)

        router.synchronizeRecoveries([current])
        _ = router.submit(.retryReadiness(stale))
        _ = router.submit(.recreate(current))
        let activeID = router.submit(.retryReadiness(current))
        _ = router.submit(.cancelReadinessRecovery(current))

        #expect(router.activeRequests.map(\.id) == [activeID])
        #expect(router.isRecoveryActionActive(for: current))
    }

    @Test("completed creation opens the created Workspace")
    func completedCreationOpensCreatedWorkspace() async throws {
        let router = WorkspaceActionRouter()
        let workspaceID = UUID()
        let memory = try #require(MemoryQuantity(megabytes: 2_048))
        let executor = TestActionExecutor(result: .showWorkspace(workspaceID))
        router.presentCreateWorkspace(for: sampleRecipe())
        let requestID = router.submit(.create(.init(
            name: "example",
            recipeID: "opencode",
            projectPath: URL(fileURLWithPath: "/tmp/example"),
            cpus: 2,
            memory: memory
        )))
        let request = try #require(router.activeRequests.first { $0.id == requestID })

        await router.perform(request, executor: executor)

        #expect(router.activeRequests.isEmpty)
        #expect(router.navigationRequest == .workspaceDetail(workspaceID))
        #expect(router.presentedSheet == nil)
        #expect(executor.executionCount() == 1)
    }

    @Test("a creation failure raises an alert only when the sheet is closed")
    func presentsCreationFailureInSheetOrAlert() async throws {
        let workspaceID = UUID()
        let memory = try #require(MemoryQuantity(megabytes: 2_048))
        let action = WorkspaceAction.create(.init(
            workspaceID: workspaceID,
            name: "example",
            recipeID: "opencode",
            projectPath: URL(fileURLWithPath: "/tmp/example"),
            cpus: 2,
            memory: memory
        ))
        let error = Workspace.WorkspaceError.agentInstallationFailed(reason: "npm exited 1")

        for sheetIsOpen in [true, false] {
            let router = WorkspaceActionRouter()
            if sheetIsOpen {
                router.presentCreateWorkspace(for: sampleRecipe())
            }
            let requestID = router.submit(action)
            let request = try #require(router.activeRequests.first { $0.id == requestID })

            await router.perform(request, executor: ThrowingActionExecutor(error: error))

            #expect((router.presentedSheet != nil) == sheetIsOpen)
            #expect(router.creationFailure?.requestID == requestID)
            #expect(router.creationFailure?.workspaceID == workspaceID)
            #expect(router.creationFailure?.message == error.errorDescription)
            #expect(router.creationFailure?.recoverySuggestion != nil)
            #expect(router.errorAlert?.message == (sheetIsOpen ? nil : error.errorDescription))
        }
    }

    @Test("retryStart succeeding inside create sheet dismisses sheet and opens Workspace detail")
    func retryStartSucceedingWhileCreateSheetPresentedDismissesSheetAndOpensWorkspace() async throws {
        let router = WorkspaceActionRouter()
        let workspaceID = UUID()
        router.presentCreateWorkspace(for: sampleRecipe())

        let requestID = router.submit(.retryStart(workspaceID))
        let request = try #require(router.activeRequests.first { $0.id == requestID })

        await router.perform(request, executor: TestActionExecutor(result: .completed))

        #expect(router.presentedSheet == nil)
        #expect(router.navigationRequest == .workspaceDetail(workspaceID))
        #expect(router.creationFailure == nil)
    }

    @Test("runtime preflight preserves the recovery during Retry and Recreate")
    func runtimePreflightPreservesRecovery() async throws {
        let executor = ThrowingActionExecutor(error: WorkspaceLifecyclePreflightError.runtimeNotReady)
        for canRecreate in [false, true] {
            let router = WorkspaceActionRouter()
            let recovery = recovery(workspaceID: UUID(), operationID: UUID(), canRecreate: canRecreate)
            router.synchronizeRecoveries([recovery])
            let requestID = router.submit(canRecreate ? .recreate(recovery) : .retryReadiness(recovery))
            let request = try #require(router.activeRequests.first { $0.id == requestID })

            await router.perform(request, executor: executor)

            #expect(router.activeRequests.isEmpty)
            #expect(router.errorAlert?.kind == .runtimePreflight)
            #expect(router.recoveries.map(\.recovery) == [recovery])
            #expect(router.presentedRecovery?.recovery == recovery)
            #expect(!router.isRecoveryActionActive(for: recovery))
        }
    }

    @Test("runtime preflight recovery requests System navigation")
    func runtimePreflightRecoveryRequestsSystemNavigation() async throws {
        let router = WorkspaceActionRouter()
        router.presentCreateWorkspace(for: sampleRecipe())
        let requestID = router.submit(.stop(UUID()))
        let request = try #require(router.activeRequests.first { $0.id == requestID })
        await router.perform(
            request,
            executor: ThrowingActionExecutor(error: WorkspaceLifecyclePreflightError.runtimeNotReady)
        )
        #expect(router.activeRequests.isEmpty)
        #expect(router.errorAlert?.kind == .runtimePreflight)

        router.openSystemForRuntimePreflight()

        #expect(router.errorAlert == nil)
        #expect(router.navigationRequest == .system)
        #expect(router.presentedSheet == nil)
        router.consumeNavigationRequest(.system)
        #expect(router.navigationRequest == nil)
    }

    @Test("independent Workspace requests remain active until their own work completes")
    func independentRequestsCompleteWithoutReplacingEachOther() async throws {
        let router = WorkspaceActionRouter()
        let executor = GatedActionExecutor()
        let firstRequestID = router.submit(.stop(UUID()))
        let secondRequestID = router.submit(.retryStart(UUID()))
        let first = try #require(router.activeRequests.first { $0.id == firstRequestID })
        let second = try #require(router.activeRequests.first { $0.id == secondRequestID })

        async let firstWork: Void = router.perform(first, executor: executor)
        async let secondWork: Void = router.perform(second, executor: executor)
        await executor.waitForEntries(count: 2)

        #expect(router.activeRequests.map(\.id) == [firstRequestID, secondRequestID])
        executor.releaseAll()
        await firstWork
        await secondWork

        #expect(router.activeRequests.isEmpty)
        #expect(executor.executionCount() == 2)
    }

    @Test("a replaced recovery rejects its stale action while preserving active work")
    func replacedRecoveryRejectsStaleActionWithoutCancellingActiveWork() async throws {
        let router = WorkspaceActionRouter()
        let executor = GatedActionExecutor()
        let workspaceID = UUID()
        let firstRecovery = recovery(workspaceID: workspaceID, operationID: UUID(), canRecreate: true)
        let replacementRecovery = recovery(workspaceID: workspaceID, operationID: UUID(), canRecreate: true)
        router.synchronizeRecoveries([firstRecovery])
        let firstRequestID = router.submit(.retryReadiness(firstRecovery))
        let firstRequest = try #require(router.activeRequests.first { $0.id == firstRequestID })

        async let firstWork: Void = router.perform(firstRequest, executor: executor)
        await executor.waitForEntries(count: 1)
        router.synchronizeRecoveries([replacementRecovery])
        _ = router.submit(.retryReadiness(firstRecovery))
        let replacementRequestID = router.submit(.retryReadiness(replacementRecovery))
        let replacementRequest = try #require(router.activeRequests.first { $0.id == replacementRequestID })

        #expect(router.presentedRecovery?.recovery == replacementRecovery)
        #expect(router.activeRequests.map(\.id) == [firstRequestID, replacementRequestID])
        async let replacementWork: Void = router.perform(replacementRequest, executor: executor)
        await executor.waitForEntries(count: 2)
        executor.releaseAll()
        await firstWork
        await replacementWork

        #expect(router.activeRequests.isEmpty)
        #expect(executor.executionCount() == 2)
    }

    private func recovery(workspaceID: UUID, operationID: UUID, canRecreate: Bool) -> WorkspaceLifecycleRecovery {
        WorkspaceLifecycleRecovery(
            workspaceID: workspaceID,
            operationID: operationID,
            context: .creation,
            error: .readinessTimedOut(reason: "Timed out"),
            canRecreate: canRecreate
        )
    }

    private func sampleRecipe() -> BuildRecipe {
        BuildRecipe(
            id: "example",
            metadata: RecipeMetadata(name: "Example", summary: "Example tool"),
            build: RecipeBuild(script: ":\n"),
            launch: ["example"]
        )
    }
}

@MainActor
private final class TestActionExecutor: WorkspaceActionExecuting {
    private let result: WorkspaceActionExecution
    private var count = 0

    init(result: WorkspaceActionExecution) {
        self.result = result
    }

    func execute(_ action: WorkspaceAction) async throws -> WorkspaceActionExecution {
        count += 1
        return result
    }

    func executionCount() -> Int {
        count
    }
}

@MainActor
private final class GatedActionExecutor: WorkspaceActionExecuting {
    private var enteredCount = 0
    private var entryContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []

    func execute(_ action: WorkspaceAction) async throws -> WorkspaceActionExecution {
        enteredCount += 1
        resumeEntryWaiters()
        await withCheckedContinuation { continuation in
            releaseContinuations.append(continuation)
        }
        return .completed
    }

    func waitForEntries(count: Int) async {
        while enteredCount < count {
            await withCheckedContinuation { continuation in
                entryContinuations.append(continuation)
            }
        }
    }

    func releaseAll() {
        let continuations = releaseContinuations
        releaseContinuations.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    func executionCount() -> Int {
        enteredCount
    }

    private func resumeEntryWaiters() {
        let continuations = entryContinuations
        entryContinuations.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }
}

@MainActor
private final class ThrowingActionExecutor: WorkspaceActionExecuting {
    private let error: any Error

    init(error: any Error) {
        self.error = error
    }

    func execute(_ action: WorkspaceAction) async throws -> WorkspaceActionExecution {
        throw error
    }
}
