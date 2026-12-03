import Foundation
import Testing
@testable import AgentBottleContracts
@testable import AgentBottleStorage

@Suite struct BuildHistoryTests {
    @Test func recordsRoundTripWithStageOutcomeAndFailureReason() async throws {
        let directory = try makeHistoryTemporaryDirectory()
        defer { removeHistoryTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeHistoryWorkspace()
        try await repository.save(workspace)

        let operationID = UUID()
        let entry = BuildHistoryEntry(
            workspaceID: workspace.id,
            operationID: operationID,
            timestamp: Date(timeIntervalSinceReferenceDate: 100),
            level: .error,
            category: .build,
            message: "Build failed",
            stage: .failed,
            outcome: .failed,
            failureReason: "Network unavailable"
        )

        let stored = try await repository.appendBuildHistory(entry)
        let history = try await repository.buildHistory(for: workspace.id)

        #expect(history == [stored])
        let persisted = try #require(history.first)
        #expect(persisted.stage == entry.stage)
        #expect(persisted.outcome == entry.outcome)
        #expect(persisted.failureReason == entry.failureReason)
    }

    @Test func historyIsIsolatedByWorkspaceIDIncludingWhenDeleting() async throws {
        let directory = try makeHistoryTemporaryDirectory()
        defer { removeHistoryTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let firstWorkspace = makeHistoryWorkspace()
        let secondWorkspace = makeHistoryWorkspace()
        try await repository.save(firstWorkspace)
        try await repository.save(secondWorkspace)

        try await repository.appendBuildHistory(historyEntry(workspaceID: firstWorkspace.id, message: "first"))
        try await repository.appendBuildHistory(historyEntry(workspaceID: secondWorkspace.id, message: "second"))

        let firstHistory = try await repository.buildHistory(for: firstWorkspace.id)
        let secondHistory = try await repository.buildHistory(for: secondWorkspace.id)

        #expect(firstHistory.map(\.message) == ["first"])
        #expect(secondHistory.map(\.message) == ["second"])

        try await repository.delete(firstWorkspace.id)
        #expect(try await repository.load().map(\.id) == [secondWorkspace.id])
        #expect(try await repository.buildHistory(for: firstWorkspace.id).isEmpty)
        #expect(try await repository.buildHistory(for: secondWorkspace.id) == secondHistory)
    }

    @Test func retentionKeepsNewestFiveHundredEntries() async throws {
        let directory = try makeHistoryTemporaryDirectory()
        defer { removeHistoryTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeHistoryWorkspace()
        try await repository.save(workspace)
        let timestamp = Date(timeIntervalSinceReferenceDate: 1_000)

        for index in 0...500 {
            try await repository.appendBuildHistory(historyEntry(
                workspaceID: workspace.id,
                timestamp: timestamp.addingTimeInterval(Double(index)),
                message: "entry-\(index)"
            ))
        }

        let history = try await repository.buildHistory(for: workspace.id)
        #expect(history.count == 500)
        #expect(history.first?.message == "entry-500")
        #expect(history.last?.message == "entry-1")
    }

    @Test func byteRetentionKeepsTheNewestEntriesWithinTheCap() async throws {
        let directory = try makeHistoryTemporaryDirectory()
        defer { removeHistoryTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeHistoryWorkspace()
        try await repository.save(workspace)
        let message = String(repeating: "x", count: BuildHistoryEntry.maximumMessageUTF8Bytes - 1_024)

        for index in 0..<10 {
            try await repository.appendBuildHistory(historyEntry(
                workspaceID: workspace.id,
                timestamp: Date(timeIntervalSinceReferenceDate: Double(index)),
                message: "\(index)-\(message)"
            ))
        }

        let payloadCap = 2 * 1024 * 1024
        let entryBytes = historyEntry(workspaceID: workspace.id, message: "0-\(message)").logicalPayloadBytes
        let retainedCount = payloadCap / entryBytes
        let history = try await repository.buildHistory(for: workspace.id)
        let retainedIndexes = history.compactMap { Int($0.message.prefix { $0 != "-" }) }

        #expect(retainedIndexes == Array((10 - retainedCount..<10).reversed()))
        #expect(history.reduce(0) { $0 + $1.logicalPayloadBytes } <= payloadCap)
    }

    @Test func historyUsesInsertionOrderRegardlessOfTimestamps() async throws {
        let directory = try makeHistoryTemporaryDirectory()
        defer { removeHistoryTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeHistoryWorkspace()
        try await repository.save(workspace)

        try await repository.appendBuildHistory(historyEntry(
            workspaceID: workspace.id,
            timestamp: Date(timeIntervalSinceReferenceDate: 1_000),
            message: "first"
        ))
        try await repository.appendBuildHistory(historyEntry(
            workspaceID: workspace.id,
            timestamp: Date(timeIntervalSinceReferenceDate: 1),
            message: "second"
        ))

        try await repository.appendBuildHistory(historyEntry(
            workspaceID: workspace.id,
            timestamp: Date(timeIntervalSinceReferenceDate: 1),
            message: "third"
        ))

        #expect(try await repository.buildHistory(for: workspace.id).map(\.message) == ["third", "second", "first"])
    }

    @Test func finalizingInterruptedOperationsOnlyUpdatesTheSelectedWorkspaceOnce() async throws {
        let directory = try makeHistoryTemporaryDirectory()
        defer { removeHistoryTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let store: any WorkspaceStorePort = repository
        let workspace = makeHistoryWorkspace()
        let otherWorkspace = makeHistoryWorkspace()
        try await store.save(workspace)
        try await store.save(otherWorkspace)
        let interruptedOperationID = UUID()
        let completedOperationID = UUID()
        let timestamp = Date(timeIntervalSinceReferenceDate: 1_000)

        try await store.appendBuildHistory(BuildHistoryEntry(
            workspaceID: workspace.id,
            operationID: interruptedOperationID,
            level: .info,
            category: .build,
            message: "Building tool environment",
            stage: .buildingImage
        ))
        let completed = try await store.appendBuildHistory(BuildHistoryEntry(
            workspaceID: workspace.id,
            operationID: completedOperationID,
            timestamp: timestamp,
            level: .info,
            category: .lifecycle,
            message: "Workspace is ready",
            stage: .ready,
            outcome: .succeeded
        ))
        let otherEntry = try await store.appendBuildHistory(historyEntry(
            workspaceID: otherWorkspace.id,
            timestamp: timestamp,
            message: "Another build is still in progress"
        ))

        #expect(Set(try await store.incompleteBuildOperationWorkspaceIDs()) == Set([workspace.id, otherWorkspace.id]))

        try await store.finalizeInterruptedBuildOperations(for: workspace.id)
        try await store.finalizeInterruptedBuildOperations(for: workspace.id)

        #expect(try await store.incompleteBuildOperationWorkspaceIDs() == [otherWorkspace.id])
        #expect(try await store.buildHistory(for: otherWorkspace.id) == [otherEntry])
        let history = try await store.buildHistory(for: workspace.id)
        let interruptedEntries = history.filter { $0.operationID == interruptedOperationID }
        let completedEntries = history.filter { $0.operationID == completedOperationID }
        let terminalEntries = interruptedEntries.filter { $0.outcome != nil }

        #expect(interruptedEntries.count == 2)
        #expect(terminalEntries.count == 1)
        let failure = try #require(terminalEntries.first)
        #expect(failure.level == .error)
        #expect(failure.stage == .failed)
        #expect(failure.outcome == .failed)
        #expect(failure.failureReason?.isEmpty == false)
        #expect(completedEntries == [completed])
        try await repository.close()
    }

    @Test func oversizedMessagesAreNormalizedAtUTF8Boundaries() {
        let suffix = BuildHistoryEntry.truncationSuffix
        let budget = BuildHistoryEntry.maximumMessageUTF8Bytes - suffix.utf8.count
        let fits = (budget - 1) / "🙂".utf8.count
        let message = "x" + String(repeating: "🙂", count: fits + 10)
        let entry = BuildHistoryEntry(
            workspaceID: UUID(),
            operationID: UUID(),
            level: .info,
            category: .build,
            message: message
        )

        #expect(entry.message.utf8.count <= BuildHistoryEntry.maximumMessageUTF8Bytes)
        #expect(entry.message == "x" + String(repeating: "🙂", count: fits) + suffix)
    }
}

private func historyEntry(
    workspaceID: UUID,
    timestamp: Date = Date(),
    message: String
) -> BuildHistoryEntry {
    BuildHistoryEntry(
        workspaceID: workspaceID,
        operationID: UUID(),
        timestamp: timestamp,
        level: .info,
        category: .lifecycle,
        message: message
    )
}

private func makeHistoryWorkspace() -> Workspace {
    Workspace(
        name: "history",
        state: .stopped,
        recipeID: "claude-code",
        projectPath: URL(fileURLWithPath: "/Users/example/Projects/history"),
        cpus: 2,
        memoryGB: 4,
        imageTag: "claude-code:1.0.0",
        baseImage: "ubuntu:26.04"
    )
}

private func makeHistoryTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("agentbottle-history-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func removeHistoryTemporaryDirectory(_ directory: URL) {
    do {
        try FileManager.default.removeItem(at: directory)
    } catch {
        Issue.record("Could not remove build history test directory: \(error.localizedDescription)")
    }
}
