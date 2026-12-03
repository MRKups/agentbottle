import Foundation
import SQLite3
import Testing
@testable import AgentBottleContracts
@testable import AgentBottleStorage

@Suite struct WorkspaceRepositoryTests {
    @Test func workspaceRoundTripAndUpsertPreserveIdentityAndAllocation() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let createdAt = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let projectPath = URL(fileURLWithPath: "/tmp/payments-api")
        let workspace = makeWorkspace(
            name: "Client Portal",
            state: .stopping,
            terminalOverride: TerminalType.ghostty.rawValue,
            cpus: 4,
            memoryGB: 8,
            imageTag: "claude-code:2.0.0",
            baseImage: "ubuntu:26.04",
            projectPath: projectPath,
            createdAt: createdAt
        )

        try await repository.save(workspace)
        let loaded = try await repository.load()

        #expect(loaded.count == 1)
        let saved = try #require(loaded.first)
        #expect(saved.name == "Client Portal")
        #expect(saved.projectPath.path == projectPath.path)
        #expect(saved.state == .stopped)
        #expect(saved.recipeID == "claude-code")
        #expect(saved.terminalOverride == TerminalType.ghostty.rawValue)
        #expect(saved.cpus == 4)
        #expect(saved.memoryMB == 8_192)
        #expect(saved.imageTag == "claude-code:2.0.0")
        #expect(saved.baseImage == "ubuntu:26.04")
        #expect(saved.createdAt == createdAt)

        try await repository.save(makeWorkspace(id: workspace.id, name: "Portal", cpus: 8, memoryGB: 16))
        let updated = try await repository.load()
        let replacement = try #require(updated.first)
        #expect(updated.count == 1)
        #expect(replacement.id == workspace.id)
        #expect(replacement.name == "Portal")
        #expect(replacement.cpus == 4)
        #expect(replacement.memoryMB == 8_192)
    }

    @Test func terminalPreferenceDoesNotOverwriteNewerLifecycleState() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeWorkspace()
        try await repository.save(workspace)

        #expect(try await repository.updateTerminalOverride(TerminalType.ghostty.rawValue, for: workspace.id))

        var failed = workspace
        try failed.transition(to: .error(.containerStartFailed(reason: "runtime failed")))
        try await repository.save(failed)

        let loaded = try #require(await repository.load().first)
        #expect(loaded.terminalOverride == TerminalType.ghostty.rawValue)
        #expect(loaded.state == failed.state)
        #expect(try await repository.updateTerminalOverride(nil, for: workspace.id))
        let cleared = try #require(try await repository.load().first)
        #expect(cleared.terminalOverride == nil)
        #expect(cleared.state == failed.state)
        #expect(!(try await repository.updateTerminalOverride(nil, for: UUID())))
    }

    @Test func runtimeObservationsSurviveLifecycleSavesAndCanBeCleared() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let workspace = makeWorkspace()
        try await repository.save(workspace)

        #expect(try await repository.updateLastObservedRuntimeDetails(
            WorkspaceRuntimeObservationUpdate(
                kernelRelease: "test-kernel-release",
                executablePath: "/usr/local/bin/tool",
                toolVersion: "1.2.3"
            ),
            for: workspace.id
        ))
        var failedWorkspace = workspace
        try failedWorkspace.transition(to: .error(.containerStartFailed(reason: "runtime failed")))
        try await repository.save(failedWorkspace)
        #expect(try #require(await repository.load().first).lastObservedKernelRelease == "test-kernel-release")
        #expect(try #require(await repository.load().first).lastObservedExecutablePath == "/usr/local/bin/tool")
        #expect(try #require(await repository.load().first).lastObservedToolVersion == "1.2.3")

        #expect(try await repository.clearLastObservedRuntimeDetails(for: workspace.id))
        #expect(try #require(await repository.load().first).lastObservedKernelRelease == nil)
        #expect(try #require(await repository.load().first).lastObservedExecutablePath == nil)
        #expect(try #require(await repository.load().first).lastObservedToolVersion == nil)
        #expect(!(try await repository.updateLastObservedRuntimeDetails(
            WorkspaceRuntimeObservationUpdate(kernelRelease: "test-kernel-release"),
            for: UUID()
        )))
    }

    @Test func writeContentionSurfacesStorageBusyAndRecoversAfterTheLockClears() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        let repository = try WorkspaceRepository(databaseURL: databaseURL)
        try await repository.save(makeWorkspace())

        var lockHandle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &lockHandle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let lockHandle else {
            throw SQLiteFixtureError.openFailed
        }
        defer { sqlite3_close_v2(lockHandle) }
        try executeSQL("BEGIN IMMEDIATE", on: lockHandle)

        do {
            try await repository.save(makeWorkspace(id: UUID()))
            Issue.record("Expected the repository write to report storage contention")
        } catch let error as WorkspaceRepositoryError {
            #expect(error == .storageBusy)
        }

        try executeSQL("ROLLBACK", on: lockHandle)
        try await repository.save(makeWorkspace(id: UUID()))
        #expect(try await repository.load().count == 2)
    }

    @Test func errorStatesRoundTripForTheCorrectWorkspace() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        let errors: [Workspace.WorkspaceError] = [
            .readinessTimedOut(reason: "tool was not found"),
            .toolNotReady(tool: "opencode"),
            .launchExecutableNotFound(executable: "example-tool"),
            .containerCommandFailed(command: "exec", reason: "container unavailable"),
            .invalidWorkspaceName(reason: "too long"),
        ]

        var expectedStates: [Workspace.ID: Workspace.WorkspaceState] = [:]
        for error in errors {
            let workspace = makeWorkspace(id: UUID(), state: .error(error))
            expectedStates[workspace.id] = workspace.state
            try await repository.save(workspace)
        }

        let loaded = try await repository.load()
        #expect(loaded.count == expectedStates.count)
        for (id, state) in expectedStates {
            #expect(loaded.first { $0.id == id }?.state == state)
        }
    }

    @Test func rejectsMalformedErrorPayload() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let databaseURL = directory.appendingPathComponent("workspaces.db")
        let repository = try WorkspaceRepository(databaseURL: databaseURL)
        let workspace = makeWorkspace(state: .error(.toolNotReady(tool: "opencode")))
        try await repository.save(workspace)

        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let database else {
            throw SQLiteFixtureError.openFailed
        }
        defer { sqlite3_close_v2(database) }
        try executeSQL("UPDATE workspaces SET state_error = 'not JSON'", on: database)
        await #expect(throws: WorkspaceRepositoryError.storageCorrupted("Workspace error is invalid")) {
            try await repository.load()
        }
    }
}

private func makeWorkspace(
    id: UUID = UUID(),
    name: String = "demo",
    state: Workspace.WorkspaceState = .stopped,
    terminalOverride: String? = nil,
    cpus: Int = 2,
    memoryGB: Int = 4,
    imageTag: String = "claude-code:1.0.0",
    baseImage: String = "ubuntu:26.04",
    projectPath: URL = URL(fileURLWithPath: "/Users/example/Projects/demo"),
    createdAt: Date = Date(timeIntervalSinceReferenceDate: 1_000_000)
) -> Workspace {
    Workspace(
        id: id,
        name: name,
        state: state,
        recipeID: "claude-code",
        terminalOverride: terminalOverride,
        projectPath: projectPath,
        mountPoint: "/workspace",
        cpus: cpus,
        memoryGB: memoryGB,
        imageTag: imageTag,
        baseImage: baseImage,
        createdAt: createdAt
    )
}

private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("agentbottle-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func removeTemporaryDirectory(_ directory: URL) {
    do {
        try FileManager.default.removeItem(at: directory)
    } catch {
        Issue.record("Could not remove temporary directory: \(error.localizedDescription)")
    }
}

private func executeSQL(_ sql: String, on database: OpaquePointer) throws {
    var errorPointer: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(database, sql, nil, nil, &errorPointer) == SQLITE_OK else {
        let message = errorPointer.map { String(cString: $0) } ?? "unknown SQLite fixture error"
        if let errorPointer {
            sqlite3_free(errorPointer)
        }
        throw SQLiteFixtureError.executionFailed(message)
    }
}

private enum SQLiteFixtureError: Error {
    case openFailed
    case executionFailed(String)
}
