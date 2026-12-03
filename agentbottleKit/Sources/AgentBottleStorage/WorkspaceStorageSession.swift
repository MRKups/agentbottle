import AgentBottleContracts
import Foundation
import OSLog

/// Coordinates storage-wide advisory lease acquisition, validation, downgrade, and reset.
enum WorkspaceStorageSession {
    private static let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "WorkspaceStorageSession")

    static func open(using lockService: any WorkspaceLockPort) async throws -> WorkspaceRepository {
        try await open(databaseURL: SQLiteDatabaseEngine.dbURL(), using: lockService)
    }

    static func open(
        databaseURL: URL,
        using lockService: any WorkspaceLockPort
    ) async throws -> WorkspaceRepository {
        var storageLease: (any StorageLeaseToken)?
        do {
            storageLease = try lockService.acquireStorageExclusiveLeaseToken()
        } catch let error as AdvisoryLockError where error.kind == .contended {
            return try openExistingDatabase(at: databaseURL, using: lockService)
        } catch {
            throw SQLiteDatabaseEngine.storageError(from: error)
        }

        do {
            try WorkspaceDatabaseReset.finishInterruptedReset(at: databaseURL)
            let mode = try SQLiteDatabaseEngine.databaseOpenMode(at: databaseURL)
            if case .existing = mode {
                try SQLiteDatabaseEngine.validateExistingDatabase(at: databaseURL)
            }
            if case .existing = mode {
                try storageLease?.downgradeToShared()
            }
            let repository = try WorkspaceRepository(
                databaseURL: databaseURL,
                storageLease: storageLease,
                mode: mode,
                existingDatabaseWasValidated: true
            )
            if case .create = mode {
                do {
                    try storageLease?.downgradeToShared()
                } catch {
                    logger.warning("[io] app: retaining exclusive storage lease after downgrade failed: \(error.localizedDescription)")
                }
            }
            storageLease = nil
            return repository
        } catch let error as AdvisoryLockError {
            storageLease?.release()
            throw SQLiteDatabaseEngine.storageError(from: error)
        } catch {
            storageLease?.release()
            throw error
        }
    }

    private static func openExistingDatabase(
        at databaseURL: URL,
        using lockService: any WorkspaceLockPort
    ) throws -> WorkspaceRepository {
        var storageLease: (any StorageLeaseToken)?
        do {
            storageLease = try lockService.acquireStorageSharedLeaseToken()
            guard try !WorkspaceDatabaseReset.hasPendingReset(at: databaseURL),
                  case .existing = try SQLiteDatabaseEngine.databaseOpenMode(at: databaseURL) else {
                throw WorkspaceRepositoryError.storageBusy
            }
            try SQLiteDatabaseEngine.validateExistingDatabase(at: databaseURL)
            let repository = try WorkspaceRepository(
                databaseURL: databaseURL,
                storageLease: storageLease,
                mode: .existing,
                existingDatabaseWasValidated: true
            )
            storageLease = nil
            return repository
        } catch let error as AdvisoryLockError {
            storageLease?.release()
            throw SQLiteDatabaseEngine.storageError(from: error)
        } catch {
            storageLease?.release()
            throw error
        }
    }

    static func resetAfterUserConfirmation(
        databaseURL: URL,
        lockService: any WorkspaceLockPort,
        matching expected: WorkspaceDatabaseResetCandidate?
    ) async throws -> WorkspaceRepository {
        var storageLease: (any StorageLeaseToken)?
        do {
            storageLease = try lockService.acquireStorageExclusiveLeaseToken()
        } catch {
            throw SQLiteDatabaseEngine.storageError(from: error)
        }

        logger.warning("[io] app: resetting Workspace storage after user confirmation")
        do {
            try Task.checkCancellation()
            try WorkspaceDatabaseReset.finishInterruptedReset(at: databaseURL)
            let candidate = try expected ?? WorkspaceDatabaseResetCandidate.capture(at: databaseURL)
            try WorkspaceDatabaseReset.replaceDatabase(at: databaseURL, matching: candidate)
            let repository = try WorkspaceRepository(
                databaseURL: databaseURL,
                storageLease: storageLease,
                mode: .existing,
                existingDatabaseWasValidated: true,
                useWAL: true
            )
            do {
                try storageLease?.downgradeToShared()
            } catch {
                logger.warning("[io] app: retaining exclusive storage lease after reset downgrade failed: \(error.localizedDescription)")
            }
            storageLease = nil
            logger.info("[io] app: reset Workspace storage after user confirmation")
            return repository
        } catch is CancellationError {
            storageLease?.release()
            throw CancellationError()
        } catch let error as WorkspaceRepositoryError {
            storageLease?.release()
            if case .databaseResetFailed = error { throw error }
            throw WorkspaceRepositoryError.databaseResetFailed(error.localizedDescription)
        } catch {
            storageLease?.release()
            logger.error("[io] app: resetting Workspace storage failed: \(error.localizedDescription)")
            throw WorkspaceRepositoryError.databaseResetFailed(error.localizedDescription)
        }
    }
}
