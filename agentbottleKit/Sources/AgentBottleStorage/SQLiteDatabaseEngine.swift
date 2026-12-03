import AgentBottleContracts
import Darwin
import Foundation
import OSLog
import SQLite3

/// Manages SQLite database handles, schema creation, readonly verification, and backup/removal.
enum SQLiteDatabaseEngine {
    static let dbFilename = "workspaces.db"

    private static let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "SQLiteDatabaseEngine")

    enum DatabaseOpenMode {
        case create
        case existing
    }

    static func dbURL() throws -> URL {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw WorkspaceRepositoryError.storageURLUnavailable
        }
        return appSupport
            .appendingPathComponent(AppConstants.appSupportDirectoryName)
            .appendingPathComponent(dbFilename)
    }

    static func databaseOpenMode(at databaseURL: URL) throws -> DatabaseOpenMode {
        let present = try regularDatabaseFiles(at: databaseURL)
        if present.contains(databaseURL) { return .existing }
        if !present.isEmpty { throw WorkspaceRepositoryError.storageIncompatible }
        return .create
    }

    static func openDatabase(
        at databaseURL: URL,
        mode: DatabaseOpenMode,
        existingDatabaseWasValidated: Bool,
        useWAL: Bool? = nil
    ) throws -> OpaquePointer {
        switch mode {
        case .create:
            let handle = try openHandle(
                at: databaseURL,
                flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
            )
            do {
                try configure(handle, useWAL: useWAL ?? true)
                try createSchema(on: handle)
                return handle
            } catch {
                closeAfterFailure(handle)
                removeIncompleteCreatedDatabase(at: databaseURL)
                throw error
            }
        case .existing:
            if !existingDatabaseWasValidated {
                try validateExistingDatabase(at: databaseURL)
            }
            let handle = try openHandle(at: databaseURL, flags: SQLITE_OPEN_READWRITE)
            do {
                try configure(handle, useWAL: useWAL ?? false)
                return handle
            } catch {
                closeAfterFailure(handle)
                throw error
            }
        }
    }

    static func validateExistingDatabase(at databaseURL: URL) throws {
        let handle = try openHandle(at: databaseURL, flags: SQLITE_OPEN_READONLY)
        defer { closeAfterFailure(handle) }

        do {
            guard sqlite3_busy_timeout(handle, 2_000) == SQLITE_OK else {
                throw dbError(from: handle, context: "database validation configuration")
            }
            try execute(on: handle, sql: "BEGIN")
            let workspaces = try SQLiteWorkspaceQueries.queryAll(from: handle)
            try SQLiteCreationAndHistoryQueries.validateCapturedTemplates(for: workspaces, on: handle)
            try execute(on: handle, sql: "SELECT workspace_id, attempt_token FROM workspace_creation_attempts LIMIT 0")
            try execute(on: handle, sql: """
                SELECT id, workspace_id, operation_id, timestamp, level, category,
                       message, stage, outcome, failure_reason, payload_bytes
                FROM build_history LIMIT 0
                """)
            try execute(on: handle, sql: "COMMIT")
        } catch let error as WorkspaceRepositoryError {
            rollbackValidation(on: handle)
            switch error {
            case .storageBusy, .storageCorrupted, .storageUnreadable, .storageIncompatible:
                throw error
            default:
                throw WorkspaceRepositoryError.storageCorrupted(error.localizedDescription)
            }
        } catch {
            rollbackValidation(on: handle)
            throw WorkspaceRepositoryError.storageCorrupted(error.localizedDescription)
        }
    }

    static func rollbackValidation(on handle: OpaquePointer) {
        do {
            try execute(on: handle, sql: "ROLLBACK")
        } catch {
            logger.error("[io] app: rolling back database validation failed: \(error.localizedDescription)")
        }
    }

    static func openHandle(at databaseURL: URL, flags: Int32) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard result == SQLITE_OK, let handle else {
            let message = errorMessage(from: handle)
            if let handle {
                sqlite3_close_v2(handle)
            }
            logger.error("[io] app: failed to open database: \(message)")
            throw storageError(code: result, message: message, fallback: .databaseOpenFailed(message))
        }
        return handle
    }

    static func close(_ handle: OpaquePointer) throws {
        guard sqlite3_close_v2(handle) == SQLITE_OK else {
            throw dbError(from: handle, context: "database close")
        }
    }

    static func closeAfterFailure(_ handle: OpaquePointer) {
        if sqlite3_close_v2(handle) != SQLITE_OK {
            logger.error("[io] app: closing database after failure failed")
        }
    }

    static func configure(_ db: OpaquePointer, useWAL: Bool) throws {
        guard sqlite3_busy_timeout(db, 2_000) == SQLITE_OK else {
            throw dbError(from: db, context: "database configuration")
        }
        if useWAL {
            try execute(on: db, sql: "PRAGMA journal_mode=WAL")
        }
        try execute(on: db, sql: "PRAGMA foreign_keys=ON")
    }

    static func backupDatabaseFiles(at databaseURL: URL) throws {
        let fileManager = FileManager.default
        let storageDirectory = databaseURL.deletingLastPathComponent()
        let timestamp = ISO8601DateFormatter()
            .string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let backupDirectory = storageDirectory
            .appendingPathComponent("reset-backups", isDirectory: true)
            .appendingPathComponent("workspaces-\(timestamp)-\(UUID().uuidString.lowercased())", isDirectory: true)
        let temporaryDirectory = backupDirectory
            .deletingLastPathComponent()
            .appendingPathComponent(".\(backupDirectory.lastPathComponent).tmp", isDirectory: true)

        do {
            let sources = try regularDatabaseFiles(at: databaseURL)
            try fileManager.createDirectory(
                at: temporaryDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            for source in sources {
                try fileManager.copyItem(at: source, to: temporaryDirectory.appendingPathComponent(source.lastPathComponent))
            }
            try fileManager.moveItem(at: temporaryDirectory, to: backupDirectory)
        } catch {
            if fileManager.fileExists(atPath: temporaryDirectory.path) {
                do {
                    try fileManager.removeItem(at: temporaryDirectory)
                } catch {
                    logger.error("[io] app: removing incomplete reset backup failed: \(error.localizedDescription)")
                }
            }
            throw WorkspaceRepositoryError.databaseResetFailed("Could not back up Workspace data: \(error.localizedDescription)")
        }
    }

    private static func regularDatabaseFiles(at databaseURL: URL) throws -> [URL] {
        try databaseFiles(at: databaseURL).filter { url in
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink == false else {
                    throw WorkspaceRepositoryError.storageUnreadable("A Workspace database path is not a regular file.")
                }
                return true
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return false
            }
        }
    }

    static func databaseFiles(at databaseURL: URL) -> [URL] {
        [
            databaseURL,
            URL(fileURLWithPath: "\(databaseURL.path)-wal"),
            URL(fileURLWithPath: "\(databaseURL.path)-shm"),
            URL(fileURLWithPath: "\(databaseURL.path)-journal"),
        ]
    }

    static func createSchema(on db: OpaquePointer) throws {
        try execute(on: db, sql: "BEGIN IMMEDIATE TRANSACTION")
        do {
            try execute(on: db, sql: """
                CREATE TABLE workspaces (
                    id                      TEXT PRIMARY KEY NOT NULL,
                    name                    TEXT NOT NULL,
                    recipe_id               TEXT NOT NULL,
                    terminal_override       TEXT,
                    project_path            TEXT NOT NULL,
                    mount_point             TEXT NOT NULL,
                    cpus                    INTEGER NOT NULL,
                    memory_mb               INTEGER NOT NULL,
                    image_tag               TEXT NOT NULL,
                    base_image              TEXT NOT NULL,
                    last_observed_kernel_release TEXT,
                    last_observed_executable_path TEXT,
                    last_observed_tool_version TEXT,
                    state                   TEXT NOT NULL,
                    state_error             TEXT,
                    is_provisioned          INTEGER NOT NULL DEFAULT 0,
                    created_at              TEXT NOT NULL
                )
                """)
            try execute(on: db, sql: """
                CREATE TABLE build_history (
                    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
                    workspace_id        TEXT NOT NULL,
                    operation_id        TEXT NOT NULL,
                    timestamp           REAL NOT NULL,
                    level               TEXT NOT NULL,
                    category            TEXT NOT NULL,
                    message             TEXT NOT NULL,
                    stage               TEXT,
                    outcome             TEXT,
                    failure_reason      TEXT,
                    payload_bytes       INTEGER NOT NULL,
                    FOREIGN KEY (workspace_id) REFERENCES workspaces(id) ON DELETE CASCADE
                )
                """)
            try execute(on: db, sql: """
                CREATE INDEX build_history_workspace_order
                ON build_history (workspace_id, id DESC)
                """)
            try execute(on: db, sql: """
                CREATE TABLE workspace_creation_attempts (
                    workspace_id    TEXT PRIMARY KEY NOT NULL,
                    attempt_token   TEXT NOT NULL UNIQUE,
                    FOREIGN KEY (workspace_id) REFERENCES workspaces(id) ON DELETE CASCADE
                )
                """)
            try execute(on: db, sql: """
                CREATE TABLE captured_workspace_templates (
                    workspace_id    TEXT PRIMARY KEY NOT NULL,
                    template_json   TEXT NOT NULL,
                    FOREIGN KEY (workspace_id) REFERENCES workspaces(id) ON DELETE CASCADE
                )
                """)
            try execute(on: db, sql: "COMMIT")
        } catch {
            rollbackValidation(on: db)
            throw error
        }
    }

    private static func removeIncompleteCreatedDatabase(at databaseURL: URL) {
        let fileManager = FileManager.default
        for url in databaseFiles(at: databaseURL) where fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                logger.error("[io] app: removing incomplete database file failed: \(error.localizedDescription)")
            }
        }
    }

    static func textColumn(_ statement: OpaquePointer?, index: Int32) -> String? {
        guard let statement, let cString = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: cString)
    }

    static func bind(_ statement: OpaquePointer?, index: Int32, text: String?) {
        guard let text else {
            sqlite3_bind_null(statement, index)
            return
        }
        if text.isEmpty {
            sqlite3_bind_text(statement, index, "", 0, nil)
            return
        }
        if let buffer = strdup(text) {
            sqlite3_bind_text(statement, index, buffer, -1) { pointer in
                Darwin.free(pointer)
            }
        } else {
            sqlite3_bind_text(statement, index, "", 0, nil)
        }
    }

    static func bind(_ statement: OpaquePointer?, index: Int32, int: Int32) {
        sqlite3_bind_int(statement, index, int)
    }

    static func bind(_ statement: OpaquePointer?, index: Int32, int64: Int64) {
        sqlite3_bind_int64(statement, index, int64)
    }

    static func bind(_ statement: OpaquePointer?, index: Int32, double: Double) {
        sqlite3_bind_double(statement, index, double)
    }

    static func execute(on db: OpaquePointer?, sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? errorMessage(from: db)
            sqlite3_free(errorPointer)
            logger.error("[io] app: SQLite operation failed: \(message)")
            throw dbError(from: db, context: "SQL execution")
        }
    }

    static func dbError(from db: OpaquePointer?, context: String) -> WorkspaceRepositoryError {
        let message = errorMessage(from: db)
        logger.error("[io] app: database error (\(context)): \(message)")
        return storageError(
            code: db.map(sqlite3_extended_errcode) ?? SQLITE_ERROR,
            message: "\(context): \(message)",
            fallback: .databaseOperationFailed("\(context): \(message)")
        )
    }

    static func errorMessage(from db: OpaquePointer?) -> String {
        guard let db, let cString = sqlite3_errmsg(db) else { return "unknown error" }
        return String(cString: cString)
    }

    static func storageError(from error: Error) -> WorkspaceRepositoryError {
        guard let lockError = error as? AdvisoryLockError else {
            return .databaseOpenFailed(error.localizedDescription)
        }
        switch lockError.kind {
        case .contended:
            return .storageBusy
        case .unavailable:
            return .storageUnreadable(lockError.localizedDescription)
        }
    }

    static func storageError(
        code: Int32,
        message: String,
        fallback: WorkspaceRepositoryError
    ) -> WorkspaceRepositoryError {
        switch code & 0xFF {
        case SQLITE_BUSY, SQLITE_LOCKED:
            return .storageBusy
        case SQLITE_CORRUPT, SQLITE_NOTADB:
            return .storageCorrupted(message)
        case SQLITE_CANTOPEN, SQLITE_READONLY, SQLITE_PERM, SQLITE_IOERR:
            return .storageUnreadable(message)
        default:
            return fallback
        }
    }
}
