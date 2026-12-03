import Foundation
import SQLite3
import Testing
import AgentBottleContracts
@testable import AgentBottleStorage

@Suite struct F93RepositoryTests {
    @Test func resetCannotReplaceTheDatabaseWhenBackupFails() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        try createIncompatibleDatabase(at: databaseURL)

        let original = try Data(contentsOf: databaseURL)
        try Data("backup folder unavailable".utf8).write(to: directory.appendingPathComponent("reset-backups"))
        let lockService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))

        await #expect {
            _ = try await WorkspaceRepository.resetAfterUserConfirmation(databaseURL: databaseURL, lockService: lockService)
        } throws: { error in
            guard let error = error as? WorkspaceRepositoryError, case .databaseResetFailed(let reason) = error else {
                return false
            }
            return reason.contains("Could not back up")
        }

        #expect(try Data(contentsOf: databaseURL) == original)
    }

    @Test func resetDoesNotTreatADirectoryAsADatabaseSidecar() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        try createIncompatibleDatabase(at: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let sidecar = URL(fileURLWithPath: "\(databaseURL.path)-wal", isDirectory: true)
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: false)
        let marker = sidecar.appendingPathComponent("fixture")
        let contents = Data("untouched".utf8)
        try contents.write(to: marker)
        let lockService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))

        await #expect {
            _ = try await WorkspaceRepository.resetAfterUserConfirmation(databaseURL: databaseURL, lockService: lockService)
        } throws: { error in
            guard let error = error as? WorkspaceRepositoryError, case .databaseResetFailed(let reason) = error else {
                return false
            }
            return reason.contains("not a regular file")
        }

        #expect(try Data(contentsOf: marker) == contents)
        #expect(try Data(contentsOf: databaseURL) == original)
    }

    @Test func independentlyOpenedRepositoriesKeepResetBlockedUntilBothClose() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        let lockDirectory = directory.appendingPathComponent("locks")
        let first = try await WorkspaceRepository.open(
            databaseURL: databaseURL,
            using: AdvisoryLockService(lockDirectory: lockDirectory)
        )
        let resetLocks = AdvisoryLockService(lockDirectory: lockDirectory)
        await expectStorageBusy {
            _ = try await WorkspaceRepository.resetAfterUserConfirmation(databaseURL: databaseURL, lockService: resetLocks)
        }

        let second = try await WorkspaceRepository.open(
            databaseURL: databaseURL,
            using: AdvisoryLockService(lockDirectory: lockDirectory)
        )
        let workspace = makeF93Workspace()
        try await first.save(workspace)
        #expect(try await second.load().map(\.id) == [workspace.id])

        try await first.close()
        await expectStorageBusy {
            _ = try await WorkspaceRepository.resetAfterUserConfirmation(databaseURL: databaseURL, lockService: resetLocks)
        }

        try await second.close()
        let reset = try await WorkspaceRepository.resetAfterUserConfirmation(databaseURL: databaseURL, lockService: resetLocks)
        try await reset.close()
    }

    @Test func resetBacksUpAndReplacesOnlyTheDatabase() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        let source = directory.appendingPathComponent("source.db")
        try copyIncompatibleDatabaseWithUncheckpointedWorkspace(from: source, to: databaseURL)
        let mainOnly = directory.appendingPathComponent("main-only.db")
        try FileManager.default.copyItem(at: databaseURL, to: mainOnly)
        try executeF93SQL("PRAGMA journal_mode=DELETE", at: mainOnly)
        #expect(try incompatibleWorkspaceCount(at: mainOnly) == 0)
        let untouchedFile = directory.appendingPathComponent("project-file")
        let projectData = Data("project fixture".utf8)
        try projectData.write(to: untouchedFile)
        let lockService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))

        let repository = try await WorkspaceRepository.resetAfterUserConfirmation(
            databaseURL: databaseURL,
            lockService: lockService
        )
        #expect(try await repository.load().isEmpty)
        #expect(try incompatibleWorkspaceCount(at: publishedResetBackup(for: databaseURL)) == 1)
        #expect(try Data(contentsOf: untouchedFile) == projectData)
        try await repository.close()
    }

    @Test func resetRefusesToReplaceDataChangedAfterConfirmationWasPrepared() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        try createIncompatibleDatabase(at: databaseURL)
        let locks = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let candidate = try #require(try await WorkspaceRepository.resetCandidate(databaseURL: databaseURL, using: locks))
        try executeF93SQL("INSERT INTO workspaces (id) VALUES ('later-workspace')", at: databaseURL)
        let changedDatabase = try Data(contentsOf: databaseURL)

        await #expect(throws: WorkspaceRepositoryError.databaseResetFailed(
            "Workspace data changed. Retry opening it before resetting."
        )) {
            _ = try await WorkspaceRepository.resetAfterUserConfirmation(
                databaseURL: databaseURL, lockService: locks, matching: candidate
            )
        }
        #expect(try Data(contentsOf: databaseURL) == changedDatabase)
    }

    @Test func newStorageCreationRequiresExclusiveLease() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        let lockService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let sharedLease = try lockService.acquireStorageSharedLease()

        await expectStorageBusy {
            _ = try await WorkspaceRepository.open(databaseURL: databaseURL, using: lockService)
        }
        #expect(!FileManager.default.fileExists(atPath: databaseURL.path))

        sharedLease.release()
        let repository = try await WorkspaceRepository.open(databaseURL: databaseURL, using: lockService)
        try await repository.close()
    }

    @Test func storageOpenClassifiesIncompatibleAndCorruptDatabasesWithoutChangingThem() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let lockService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let incompatibleURL = directory.appendingPathComponent("incompatible.db")
        try createIncompatibleDatabase(at: incompatibleURL)
        let incompatibleData = try Data(contentsOf: incompatibleURL)

        do {
            _ = try await WorkspaceRepository.open(databaseURL: incompatibleURL, using: lockService)
            Issue.record("Expected incompatible storage")
        } catch let error as WorkspaceRepositoryError {
            #expect(error == .storageIncompatible)
        }
        #expect(try Data(contentsOf: incompatibleURL) == incompatibleData)

        let corruptURL = directory.appendingPathComponent("corrupt.db")
        let corruptData = Data("not a SQLite database".utf8)
        try corruptData.write(to: corruptURL)
        do {
            _ = try await WorkspaceRepository.open(databaseURL: corruptURL, using: lockService)
            Issue.record("Expected corrupt storage")
        } catch let error as WorkspaceRepositoryError {
            let isCorrupted: Bool
            if case .storageCorrupted = error {
                isCorrupted = true
            } else {
                isCorrupted = false
            }
            #expect(isCorrupted)
        }
        #expect(try Data(contentsOf: corruptURL) == corruptData)
        #expect(!FileManager.default.fileExists(atPath: "\(incompatibleURL.path)-wal"))
        #expect(!FileManager.default.fileExists(atPath: "\(incompatibleURL.path)-shm"))
        #expect(!FileManager.default.fileExists(atPath: "\(corruptURL.path)-wal"))
        #expect(!FileManager.default.fileExists(atPath: "\(corruptURL.path)-shm"))
    }

    @Test func storageOpenChecksTheLeaseBeforeClassifyingOrphanedSidecars() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        let lockService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let resetLease = try lockService.acquireStorageExclusiveLease()
        defer { resetLease.release() }
        try Data().write(to: URL(fileURLWithPath: "\(databaseURL.path)-wal"))

        do {
            _ = try await WorkspaceRepository.open(databaseURL: databaseURL, using: lockService)
            Issue.record("Expected open to report storage in use")
        } catch let error as WorkspaceRepositoryError {
            #expect(error == .storageBusy)
        }
    }

    @Test func storageOpenClassifiesMalformedCurrentSchemaDataAsCorrupted() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        let lockService = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let repository = try await WorkspaceRepository.open(databaseURL: databaseURL, using: lockService)
        let workspace = makeF93Workspace()
        let memory = try #require(MemoryQuantity(megabytes: workspace.memoryMB))
        let template = makeTemplate(workspace: workspace, memory: memory)
        _ = try await repository.persistInitialCreation(workspace, template: template, attemptToken: UUID())
        try await repository.close()

        try executeF93SQL("UPDATE workspaces SET cpus = 0", at: databaseURL)
        await expectCorruptedStorage(databaseURL: databaseURL, lockService: lockService)

        try executeF93SQL("UPDATE workspaces SET cpus = 2", at: databaseURL)
        try executeF93SQL("UPDATE captured_workspace_templates SET template_json = '{}'", at: databaseURL)
        await expectCorruptedStorage(databaseURL: databaseURL, lockService: lockService)
    }

    @Test func initialCreationRecordIsAtomicAndRetainsExactTemplateMemory() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        let initialRepository = try WorkspaceRepository(databaseURL: databaseURL)
        let exactMemory = try #require(MemoryQuantity(megabytes: 1_536))
        let token = UUID()
        var workspace = makeF93Workspace(memoryMB: exactMemory.megabytes)
        workspace.runtimeContainerID = "agentbottle-\(workspace.id.uuidString.lowercased())"
        let firstWorkspace = workspace
        let template = makeTemplate(workspace: firstWorkspace, memory: exactMemory)

        let stored = try await initialRepository.persistInitialCreation(
            firstWorkspace,
            template: template,
            attemptToken: token
        )

        #expect(stored.workspaceID == firstWorkspace.id)
        #expect(stored.token == token)
        #expect(stored.template.resources.memory.megabytes == 1_536)
        try await initialRepository.close()
        let repository = try WorkspaceRepository(databaseURL: databaseURL)
        let store: any WorkspaceStorePort = repository
        #expect(try await store.load() == [firstWorkspace])
        #expect(try await store.incompleteCreationAttempt(for: firstWorkspace.id) == stored)
        #expect(try await store.capturedTemplate(for: firstWorkspace.id) == template)

        let secondWorkspace = makeF93Workspace(memoryMB: exactMemory.megabytes)
        await #expect(throws: WorkspaceRepositoryError.self) {
            _ = try await store.persistInitialCreation(
                secondWorkspace,
                template: makeTemplate(workspace: secondWorkspace, memory: exactMemory),
                attemptToken: token
            )
        }

        #expect(try await store.load() == [firstWorkspace])
        #expect(try await store.incompleteCreationAttempt(for: secondWorkspace.id) == nil)
        await #expect(throws: WorkspaceRepositoryError.capturedTemplateNotFound) {
            try await store.capturedTemplate(for: secondWorkspace.id)
        }

        var running = firstWorkspace
        try running.transition(to: .starting)
        try running.transition(to: .running)
        running.isProvisioned = true
        running.runtimeContainerID = "agentbottle-\(token.uuidString.lowercased())"
        running.retiredContainer = ContainerRuntimeInfo(
            name: firstWorkspace.containerName, state: .stopped, workspaceLabel: firstWorkspace.id.uuidString,
            incarnation: UUID().uuidString
        ).identity
        let completed = running

        await #expect(throws: WorkspaceRepositoryError.creationAttemptNotFound) {
            try await store.completeInitialCreation(completed, attemptToken: UUID())
        }
        #expect(try await store.load() == [firstWorkspace])
        #expect(try await store.incompleteCreationAttempt(for: firstWorkspace.id) == stored)

        try await store.completeInitialCreation(completed, attemptToken: token)
        let persisted = try await store.load()
        #expect(persisted == [completed.forPersistence()])
        #expect(persisted.first?.state == .stopped)
        #expect(try await store.incompleteCreationAttempt(for: firstWorkspace.id) == nil)
        #expect(try await store.capturedTemplate(for: firstWorkspace.id) == template)
        try await repository.close()
        let reopened = try WorkspaceRepository(databaseURL: databaseURL)
        #expect(try await reopened.load() == [completed.forPersistence()])
        try await reopened.close()
    }

    @Test func reopensTheContainerIDOfAnOlderReplacement() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let databaseURL = directory.appendingPathComponent("workspaces.db")
        let repository = try WorkspaceRepository(databaseURL: databaseURL)
        let workspace = makeF93Workspace()
        let memory = try #require(MemoryQuantity(megabytes: workspace.memoryMB))
        let attempt = try await repository.persistInitialCreation(
            workspace, template: makeTemplate(workspace: workspace, memory: memory)
        )
        try await repository.completeInitialCreation(workspace, attemptToken: attempt.token)
        try await repository.close()

        let oldGeneration = UUID()
        try executeF93SQL("""
            UPDATE captured_workspace_templates
            SET template_json = json_set(template_json, '$.storage.runtimeGeneration', '\(oldGeneration.uuidString)')
            """, at: databaseURL)
        let reopened = try WorkspaceRepository(databaseURL: databaseURL)
        let reloaded = try #require(try await reopened.load().first)
        #expect(reloaded.containerName == "agentbottle-\(workspace.id.uuidString.prefix(8))-\(oldGeneration.uuidString.lowercased())")
        try await reopened.close()
    }

    @Test func initialCreationRejectsWorkspaceTemplateMismatch() async throws {
        let directory = try makeF93TemporaryDirectory()
        defer { removeF93TemporaryDirectory(directory) }
        let repository = try WorkspaceRepository(databaseURL: directory.appendingPathComponent("workspaces.db"))
        guard let templateMemory = MemoryQuantity(megabytes: 1_536) else {
            Issue.record("Expected a positive memory quantity")
            return
        }

        let workspace = makeF93Workspace(memoryMB: 2_048)
        await #expect(throws: WorkspaceRepositoryError.initialCreationMismatch) {
            _ = try await repository.persistInitialCreation(
                workspace, template: makeTemplate(workspace: workspace, memory: templateMemory)
            )
        }

        #expect(try await repository.load().isEmpty)
    }
}

private func makeTemplate(workspace: Workspace, memory: MemoryQuantity) -> CapturedWorkspaceTemplate {
    CapturedWorkspaceTemplate(
        recipeID: "example-tool",
        imageReference: workspace.imageTag,
        build: RecipeBuild(script: "install-example\n", environment: [.init(name: "PATH", value: "/opt/example/bin:$PATH")]),
        launch: ["example-tool", "argument with spaces"],
        detectionCommand: "example-tool --version",
        versionCommand: ["example-tool", "--version"],
        workspaceMountPoint: "/workspace",
        resources: WorkspaceResourceAllocation(cpus: 2, memory: memory)
    )
}

private func makeF93Workspace(memoryMB: Int = 1_536) -> Workspace {
    let id = UUID()
    return Workspace(
        id: id,
        name: "Example",
        state: .creating,
        recipeID: "example-tool",
        projectPath: URL(fileURLWithPath: "/tmp/example"),
        mountPoint: "/workspace",
        cpus: 2,
        memoryMB: memoryMB,
        imageTag: CapturedWorkspaceTemplate.generatedImageReference(toolID: "example-tool", workspaceID: id),
        baseImage: "ubuntu:26.04",
        createdAt: Date(timeIntervalSinceReferenceDate: 1_000_000)
    )
}

private func makeF93TemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("agentbottle-f93-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func removeF93TemporaryDirectory(_ directory: URL) {
    do {
        try FileManager.default.removeItem(at: directory)
    } catch {
        Issue.record("Could not remove temporary directory: \(error.localizedDescription)")
    }
}

private func createIncompatibleDatabase(at url: URL) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
          let database else {
        throw F93FixtureError.databaseOpenFailed
    }
    defer { sqlite3_close_v2(database) }

    try executeF93SQL("CREATE TABLE workspaces (id TEXT PRIMARY KEY NOT NULL)", on: database)
    try executeF93SQL("INSERT INTO workspaces (id) VALUES ('incompatible-workspace')", on: database)
}

private func copyIncompatibleDatabaseWithUncheckpointedWorkspace(from source: URL, to destination: URL) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(source.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
          let database else {
        throw F93FixtureError.databaseOpenFailed
    }
    defer { sqlite3_close_v2(database) }

    try executeF93SQL("CREATE TABLE workspaces (id TEXT PRIMARY KEY NOT NULL)", on: database)
    try executeF93SQL("PRAGMA journal_mode=WAL", on: database)
    try executeF93SQL("INSERT INTO workspaces (id) VALUES ('uncheckpointed-workspace')", on: database)
    try FileManager.default.copyItem(at: source, to: destination)
    try FileManager.default.copyItem(
        at: URL(fileURLWithPath: "\(source.path)-wal"),
        to: URL(fileURLWithPath: "\(destination.path)-wal")
    )
}

private func publishedResetBackup(for databaseURL: URL) throws -> URL {
    let backups = try FileManager.default.contentsOfDirectory(
        at: databaseURL.deletingLastPathComponent().appendingPathComponent("reset-backups"),
        includingPropertiesForKeys: nil,
        options: .skipsHiddenFiles
    )
    #expect(backups.count == 1)
    let backupDirectory = try #require(backups.first)
    return backupDirectory.appendingPathComponent(databaseURL.lastPathComponent)
}

private func incompatibleWorkspaceCount(at url: URL) throws -> Int32 {
    try incompatibleDatabaseValue(at: url, sql: "SELECT COUNT(*) FROM workspaces")
}

private func incompatibleDatabaseValue(at url: URL, sql: String) throws -> Int32 {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let database else {
        throw F93FixtureError.databaseOpenFailed
    }
    defer { sqlite3_close_v2(database) }

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
        throw F93FixtureError.sqlFailed("\(url.lastPathComponent): \(SQLiteDatabaseEngine.errorMessage(from: database))")
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw F93FixtureError.sqlFailed("\(url.lastPathComponent): \(SQLiteDatabaseEngine.errorMessage(from: database))")
    }
    return sqlite3_column_int(statement, 0)
}

private func executeF93SQL(_ sql: String, on database: OpaquePointer) throws {
    var errorPointer: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(database, sql, nil, nil, &errorPointer) == SQLITE_OK else {
        let message = errorPointer.map { String(cString: $0) } ?? "unknown SQLite fixture error"
        if let errorPointer {
            sqlite3_free(errorPointer)
        }
        throw F93FixtureError.sqlFailed(message)
    }
}

private func executeF93SQL(_ sql: String, at url: URL) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
          let database else {
        throw F93FixtureError.databaseOpenFailed
    }
    defer { sqlite3_close_v2(database) }
    try executeF93SQL(sql, on: database)
}

private func expectCorruptedStorage(
    databaseURL: URL,
    lockService: AdvisoryLockService
) async {
    do {
        _ = try await WorkspaceRepository.open(databaseURL: databaseURL, using: lockService)
        Issue.record("Expected corrupted storage")
    } catch let error as WorkspaceRepositoryError {
        guard case .storageCorrupted = error else {
            Issue.record("Expected corrupted storage, got \(error.localizedDescription)")
            return
        }
    } catch {
        Issue.record("Expected a repository error, got \(error.localizedDescription)")
    }
}

private func expectStorageBusy(_ operation: () async throws -> Void) async {
    do {
        try await operation()
        Issue.record("Expected storage to be busy")
    } catch let error as WorkspaceRepositoryError {
        #expect(error == .storageBusy)
    } catch {
        Issue.record("Expected storage busy, got \(error.localizedDescription)")
    }
}

private enum F93FixtureError: Error {
    case databaseOpenFailed
    case queryFailed
    case sqlFailed(String)
}
