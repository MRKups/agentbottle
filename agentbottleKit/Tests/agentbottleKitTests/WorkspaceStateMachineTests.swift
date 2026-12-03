import AgentBottleContracts
import Testing

@Suite struct WorkspaceStateMachineTests {
    @Test("valid transitions are accepted", arguments: [
        (Workspace.WorkspaceState.creating, Workspace.WorkspaceState.starting),
        (.creating, .installing),
        (.stopped, .starting),
        (.stopped, .error(.containerStartFailed(reason: "boom"))),
        (.starting, .running),
        (.starting, .installing),
        (.starting, .stopped),
        (.installing, .starting),
        (.installing, .running),
        (.running, .stopping),
        (.stopping, .stopped),
        (.creating, .error(.containerStartFailed(reason: "boom"))),
        (.starting, .error(.containerStartFailed(reason: "boom"))),
        (.installing, .error(.containerStartFailed(reason: "boom"))),
        (.running, .error(.containerStartFailed(reason: "boom"))),
        (.stopping, .error(.containerStartFailed(reason: "boom"))),
        (.error(.containerStartFailed(reason: "boom")), .starting),
        (.error(.containerStartFailed(reason: "boom")), .error(.containerStartFailed(reason: "retry failed"))),
    ])
    func validTransitions(from: Workspace.WorkspaceState, to: Workspace.WorkspaceState) throws {
        try WorkspaceStateMachine.validate(from: from, to: to, reason: .normal)
    }

    @Test("invalid transitions throw", arguments: [
        (Workspace.WorkspaceState.stopped, Workspace.WorkspaceState.running),
        (.running, .creating),
        (.creating, .running),
        (.stopped, .installing),
        (.running, .starting),
        (.running, .stopped),
    ])
    func invalidTransitions(from: Workspace.WorkspaceState, to: Workspace.WorkspaceState) {
        #expect(throws: Workspace.WorkspaceError.self) {
            try WorkspaceStateMachine.validate(from: from, to: to, reason: .normal)
        }
    }

    @Test func reconciliationBypassesGate() throws {
        try WorkspaceStateMachine.validate(from: .stopped, to: .running, reason: .reconciliation)
    }
}

@Suite struct MemoryLimitTests {
    @Test func quantitiesKeepExactMegabytes() {
        let cases: [(RecipeResources.MemoryLimit, [Int])] = [
            (.init(unit: .gb, default: 2, min: 1, max: 16), [2_048, 1_024, 16_384]),
            (.init(unit: .mb, default: 512, min: 256, max: 1_536), [512, 256, 1_536]),
        ]
        for (limit, expected) in cases {
            #expect(limit.defaultMemory?.megabytes == expected[0])
            #expect(limit.minimumMemory?.megabytes == expected[1])
            #expect(limit.maximumMemory?.megabytes == expected[2])
        }
    }
}
