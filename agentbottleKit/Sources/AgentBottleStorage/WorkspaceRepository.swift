import AgentBottleContracts
import Foundation
import OSLog

/// Actor owning persistent SQLite workspace, template, creation-attempt, and build-history storage.
public actor WorkspaceRepository: WorkspaceStorePort {
    private static let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "WorkspaceRepository")

    private var db: OpaquePointer?
    private var storageLease: (any StorageLeaseToken)?

    public init(databaseURL: URL) throws {
        try self.init(
            databaseURL: databaseURL,
            storageLease: nil,
            mode: try SQLiteDatabaseEngine.databaseOpenMode(at: databaseURL)
        )
    }

    init(
        databaseURL: URL,
        storageLease: (any StorageLeaseToken)?,
        mode: SQLiteDatabaseEngine.DatabaseOpenMode,
        existingDatabaseWasValidated: Bool = false,
        useWAL: Bool? = nil
    ) throws {
        self.storageLease = storageLease
        let directory = databaseURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        db = try SQLiteDatabaseEngine.openDatabase(
            at: databaseURL,
            mode: mode,
            existingDatabaseWasValidated: existingDatabaseWasValidated,
            useWAL: useWAL
        )
        Self.logger.info("[io] app: database opened at \(databaseURL.path)")
    }

    /// Opens storage without modifying incompatible or unreadable existing data.
    public static func open(using lockService: any WorkspaceLockPort) async throws -> WorkspaceRepository {
        try await WorkspaceStorageSession.open(using: lockService)
    }

    public static func open(databaseURL: URL, using lockService: any WorkspaceLockPort) async throws -> WorkspaceRepository {
        try await WorkspaceStorageSession.open(databaseURL: databaseURL, using: lockService)
    }

    /// Replaces only the database, after user confirmation and a backup.
    public static func resetCandidate(
        databaseURL: URL,
        using lockService: any WorkspaceLockPort
    ) async throws -> WorkspaceDatabaseResetCandidate? {
        let lease: any StorageLeaseToken
        do {
            lease = try lockService.acquireStorageSharedLeaseToken()
        } catch {
            throw SQLiteDatabaseEngine.storageError(from: error)
        }
        defer { lease.release() }
        guard try !WorkspaceDatabaseReset.hasPendingReset(at: databaseURL) else {
            throw WorkspaceRepositoryError.storageBusy
        }
        do {
            if case .existing = try SQLiteDatabaseEngine.databaseOpenMode(at: databaseURL) {
                try SQLiteDatabaseEngine.validateExistingDatabase(at: databaseURL)
            }
            return nil
        } catch WorkspaceRepositoryError.storageIncompatible {
            return try WorkspaceDatabaseResetCandidate.capture(at: databaseURL)
        } catch WorkspaceRepositoryError.storageCorrupted {
            return try WorkspaceDatabaseResetCandidate.capture(at: databaseURL)
        }
    }

    public static func resetAfterUserConfirmation(
        lockService: any WorkspaceLockPort,
        matching candidate: WorkspaceDatabaseResetCandidate
    ) async throws -> WorkspaceRepository {
        try await WorkspaceStorageSession.resetAfterUserConfirmation(
            databaseURL: SQLiteDatabaseEngine.dbURL(),
            lockService: lockService,
            matching: candidate
        )
    }

    public static func resetAfterUserConfirmation(
        databaseURL: URL,
        lockService: any WorkspaceLockPort,
        matching candidate: WorkspaceDatabaseResetCandidate? = nil
    ) async throws -> WorkspaceRepository {
        try await WorkspaceStorageSession.resetAfterUserConfirmation(
            databaseURL: databaseURL, lockService: lockService, matching: candidate
        )
    }

    public static func storageURL() throws -> URL {
        try SQLiteDatabaseEngine.dbURL()
    }

    public static func storageDirectory() throws -> URL {
        try storageURL().deletingLastPathComponent()
    }

    public func load() async throws -> [Workspace] {
        Self.logger.info("[io] app: loading Workspaces from database")
        let workspaces = try SQLiteWorkspaceQueries.queryAll(from: db)
        Self.logger.info("[io] app: loaded \(workspaces.count) Workspaces")
        return workspaces
    }

    /// Releases the database handle and its storage-wide shared lease.
    public func close() throws {
        guard let db else {
            storageLease?.release()
            storageLease = nil
            return
        }
        defer {
            storageLease?.release()
            storageLease = nil
        }
        try SQLiteDatabaseEngine.close(db)
        self.db = nil
        Self.logger.info("[io] app: database closed")
    }

    public func save(_ workspace: Workspace) async throws {
        Self.logger.info("[io] \(workspace.containerName): saving Workspace to database")
        let persisted = workspace.forPersistence()
        try SQLiteWorkspaceQueries.upsert(persisted, on: db)
        Self.logger.info("[io] \(workspace.containerName): saved Workspace")
    }

    /// Updates only the terminal preference so it cannot overwrite concurrent lifecycle state.
    @discardableResult
    public func updateTerminalOverride(_ terminalOverride: String?, for workspaceID: UUID) async throws -> Bool {
        Self.logger.info("[io] \(workspaceID.uuidString): updating terminal preference")
        let updated = try SQLiteWorkspaceQueries.updateTerminalOverride(terminalOverride, for: workspaceID, on: db)
        Self.logger.info("[io] \(workspaceID.uuidString): updated terminal preference")
        return updated
    }

    /// Updates successful guest observations without overwriting concurrent lifecycle state.
    @discardableResult
    public func updateLastObservedRuntimeDetails(
        _ details: WorkspaceRuntimeObservationUpdate,
        for workspaceID: UUID
    ) async throws -> Bool {
        Self.logger.info("[io] \(workspaceID.uuidString): updating observed runtime details")
        let updated = try SQLiteWorkspaceQueries.updateLastObservedRuntimeDetails(details, for: workspaceID, on: db)
        Self.logger.info("[io] \(workspaceID.uuidString): updated observed runtime details")
        return updated
    }

    /// Clears all guest observations before replacing the Workspace runtime.
    @discardableResult
    public func clearLastObservedRuntimeDetails(for workspaceID: UUID) async throws -> Bool {
        Self.logger.info("[io] \(workspaceID.uuidString): clearing observed runtime details")
        let updated = try SQLiteWorkspaceQueries.clearLastObservedRuntimeDetails(for: workspaceID, on: db)
        Self.logger.info("[io] \(workspaceID.uuidString): cleared observed runtime details")
        return updated
    }

    /// Atomically stores the initial Workspace state, its immutable creation template, and an incomplete-attempt token.
    @discardableResult
    public func persistInitialCreation(
        _ workspace: Workspace,
        template: CapturedWorkspaceTemplate,
        attemptToken: UUID = UUID()
    ) async throws -> WorkspaceCreationAttempt {
        Self.logger.info("[io] \(workspace.containerName): saving initial Workspace creation")
        guard template.isValid(for: workspace) else {
            throw WorkspaceRepositoryError.initialCreationMismatch
        }
        let attempt = WorkspaceCreationAttempt(
            workspaceID: workspace.id,
            token: attemptToken,
            template: template
        )

        try SQLiteDatabaseEngine.execute(on: db, sql: "BEGIN IMMEDIATE TRANSACTION")
        do {
            try SQLiteWorkspaceQueries.upsert(workspace, on: db, allowsUpdate: false)
            try SQLiteCreationAndHistoryQueries.insertCapturedTemplate(template, for: workspace.id, on: db)
            try SQLiteWorkspaceQueries.storeMetadata(workspace, on: db)
            try SQLiteCreationAndHistoryQueries.insertCreationAttempt(attempt, on: db)
            try SQLiteDatabaseEngine.execute(on: db, sql: "COMMIT")
        } catch {
            do {
                try SQLiteDatabaseEngine.execute(on: db, sql: "ROLLBACK")
            } catch {
                Self.logger.error("[io] \(workspace.containerName): rolling back initial creation persistence failed: \(error.localizedDescription)")
            }
            throw error
        }

        Self.logger.info("[io] \(workspace.containerName): saved initial Workspace creation")
        return attempt
    }

    public func incompleteCreationAttempt(for workspaceID: UUID) async throws -> WorkspaceCreationAttempt? {
        Self.logger.info("[io] \(workspaceID.uuidString): loading incomplete creation attempt")
        let attempt = try SQLiteCreationAndHistoryQueries.queryCreationAttempt(workspaceID: workspaceID, on: db)
        if let attempt {
            let workspaces = try SQLiteWorkspaceQueries.queryAll(from: db)
            guard let workspace = workspaces.first(where: { $0.id == workspaceID }),
                  attempt.template.isValid(for: workspace) else {
                throw WorkspaceRepositoryError.storageCorrupted("Incomplete creation data does not match its Workspace")
            }
        }
        Self.logger.info("[io] \(workspaceID.uuidString): loaded incomplete creation attempt")
        return attempt
    }

    public func capturedTemplate(for workspaceID: UUID) async throws -> CapturedWorkspaceTemplate {
        Self.logger.info("[io] \(workspaceID.uuidString): loading captured Workspace template")
        let template = try SQLiteCreationAndHistoryQueries.queryCapturedTemplate(workspaceID: workspaceID, on: db)
        let workspaces = try SQLiteWorkspaceQueries.queryAll(from: db)
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }),
              template.isValid(for: workspace) else {
            throw WorkspaceRepositoryError.storageCorrupted("Captured Workspace setup does not match its Workspace")
        }
        Self.logger.info("[io] \(workspaceID.uuidString): loaded captured Workspace template")
        return template
    }

    /// Commits a terminal initial-creation state and removes its recovery marker together.
    public func completeInitialCreation(_ workspace: Workspace, attemptToken: UUID) async throws {
        Self.logger.info("[io] \(workspace.containerName): completing initial Workspace creation")
        try SQLiteDatabaseEngine.execute(on: db, sql: "BEGIN IMMEDIATE TRANSACTION")
        do {
            try SQLiteWorkspaceQueries.upsert(workspace.forPersistence(), on: db)
            try SQLiteWorkspaceQueries.storeMetadata(workspace, on: db)
            if workspace.retiredContainer != nil {
                _ = try SQLiteWorkspaceQueries.clearLastObservedRuntimeDetails(for: workspace.id, on: db)
            }
            try SQLiteCreationAndHistoryQueries.deleteCreationAttempt(workspaceID: workspace.id, token: attemptToken, on: db)
            try SQLiteDatabaseEngine.execute(on: db, sql: "COMMIT")
        } catch {
            do {
                try SQLiteDatabaseEngine.execute(on: db, sql: "ROLLBACK")
            } catch {
                Self.logger.error("[io] \(workspace.containerName): rolling back creation completion failed: \(error.localizedDescription)")
            }
            throw error
        }
        Self.logger.info("[io] \(workspace.containerName): completed initial Workspace creation")
    }

    public func delete(_ id: UUID) async throws {
        Self.logger.info("[io] app: deleting Workspace from database")
        try SQLiteWorkspaceQueries.deleteWorkspace(id: id, on: db)
        Self.logger.info("[io] app: removed Workspace")
    }

    @discardableResult
    public func appendBuildHistory(_ entry: BuildHistoryEntry) async throws -> BuildHistoryEntry {
        try SQLiteCreationAndHistoryQueries.appendBuildHistory(entry, on: db)
    }

    public func buildHistory(for workspaceID: UUID) async throws -> [BuildHistoryEntry] {
        Self.logger.info("[io] \(workspaceID.uuidString): loading build history")
        let entries = try SQLiteCreationAndHistoryQueries.queryBuildHistory(workspaceID: workspaceID, on: db)
        Self.logger.info("[io] \(workspaceID.uuidString): loaded \(entries.count) build history entries")
        return entries
    }

    public func incompleteBuildOperationWorkspaceIDs() async throws -> [UUID] {
        let operations = try SQLiteCreationAndHistoryQueries.queryIncompleteBuildOperations(on: db)
        var workspaceIDs: [UUID] = []
        for operation in operations where !workspaceIDs.contains(operation.workspaceID) {
            workspaceIDs.append(operation.workspaceID)
        }
        return workspaceIDs
    }

    public func finalizeInterruptedBuildOperations(for workspaceID: UUID) async throws {
        Self.logger.info("[io] \(workspaceID.uuidString): finalizing interrupted build operations")
        let operations = try SQLiteCreationAndHistoryQueries.queryIncompleteBuildOperations(on: db)
            .filter { $0.workspaceID == workspaceID }
        for operation in operations {
            _ = try SQLiteCreationAndHistoryQueries.appendBuildHistory(BuildHistoryEntry(
                workspaceID: operation.workspaceID,
                operationID: operation.operationID,
                level: .error,
                category: .lifecycle,
                message: "Build interrupted when the app closed",
                stage: .failed,
                outcome: .failed,
                failureReason: "The app closed before this build operation completed."
            ), on: db)
        }
        Self.logger.info("[io] \(workspaceID.uuidString): finalized \(operations.count) interrupted build operations")
    }
}
