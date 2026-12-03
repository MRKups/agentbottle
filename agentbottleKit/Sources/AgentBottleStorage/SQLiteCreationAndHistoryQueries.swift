import AgentBottleContracts
import Foundation
import OSLog
import SQLite3

/// SQL queries for creation attempts, captured templates, and build history retention.
enum SQLiteCreationAndHistoryQueries {
    static let maximumBuildHistoryEntries = 500
    static let maximumBuildHistoryPayloadBytes = 2 * 1024 * 1024

    private static let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "SQLiteCreationAndHistoryQueries")

    struct BuildOperation {
        let workspaceID: UUID
        let operationID: UUID
    }

    static func insertCreationAttempt(_ attempt: WorkspaceCreationAttempt, on db: OpaquePointer?) throws {
        var statement: OpaquePointer?
        let sql = """
            INSERT INTO workspace_creation_attempts (workspace_id, attempt_token)
            VALUES (?, ?)
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "creation attempt insert prepare")
        }
        defer { sqlite3_finalize(statement) }

        SQLiteDatabaseEngine.bind(statement, index: 1, text: attempt.workspaceID.uuidString)
        SQLiteDatabaseEngine.bind(statement, index: 2, text: attempt.token.uuidString)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "creation attempt insert step")
        }
    }

    static func insertCapturedTemplate(
        _ template: CapturedWorkspaceTemplate,
        for workspaceID: UUID,
        on db: OpaquePointer?
    ) throws {
        let templateData: Data
        do {
            templateData = try JSONEncoder().encode(template)
        } catch {
            throw WorkspaceRepositoryError.databaseOperationFailed(
                "Could not encode captured Workspace setup: \(error.localizedDescription)"
            )
        }
        guard let templateJSON = String(data: templateData, encoding: .utf8) else {
            throw WorkspaceRepositoryError.databaseOperationFailed("Could not encode captured Workspace setup as UTF-8")
        }

        var statement: OpaquePointer?
        let sql = """
            INSERT INTO captured_workspace_templates (workspace_id, template_json)
            VALUES (?, ?)
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "captured template insert prepare")
        }
        defer { sqlite3_finalize(statement) }

        SQLiteDatabaseEngine.bind(statement, index: 1, text: workspaceID.uuidString)
        SQLiteDatabaseEngine.bind(statement, index: 2, text: templateJSON)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "captured template insert step")
        }
    }

    static func queryCreationAttempt(
        workspaceID: UUID,
        on db: OpaquePointer?
    ) throws -> WorkspaceCreationAttempt? {
        var statement: OpaquePointer?
        let sql = """
            SELECT attempt_token
            FROM workspace_creation_attempts
            WHERE workspace_id = ?
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "creation attempt query prepare")
        }
        defer { sqlite3_finalize(statement) }
        SQLiteDatabaseEngine.bind(statement, index: 1, text: workspaceID.uuidString)

        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            break
        case SQLITE_DONE:
            return nil
        default:
            throw SQLiteDatabaseEngine.dbError(from: db, context: "creation attempt query step")
        }
        guard let tokenString = SQLiteDatabaseEngine.textColumn(statement, index: 0),
              let token = UUID(uuidString: tokenString) else {
            throw WorkspaceRepositoryError.databaseOperationFailed("creation attempt query returned invalid data")
        }

        return WorkspaceCreationAttempt(
            workspaceID: workspaceID,
            token: token,
            template: try queryCapturedTemplate(workspaceID: workspaceID, on: db)
        )
    }

    static func queryCapturedTemplate(
        workspaceID: UUID,
        on db: OpaquePointer?
    ) throws -> CapturedWorkspaceTemplate {
        var statement: OpaquePointer?
        let sql = "SELECT template_json FROM captured_workspace_templates WHERE workspace_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "captured template query prepare")
        }
        defer { sqlite3_finalize(statement) }
        SQLiteDatabaseEngine.bind(statement, index: 1, text: workspaceID.uuidString)

        let stepResult = sqlite3_step(statement)
        guard stepResult == SQLITE_ROW else {
            if stepResult == SQLITE_DONE {
                throw WorkspaceRepositoryError.capturedTemplateNotFound
            }
            throw SQLiteDatabaseEngine.dbError(from: db, context: "captured template query step")
        }
        guard let templateJSON = SQLiteDatabaseEngine.textColumn(statement, index: 0),
              let templateData = templateJSON.data(using: .utf8) else {
            throw WorkspaceRepositoryError.capturedTemplateNotFound
        }

        do {
            return try JSONDecoder().decode(CapturedWorkspaceTemplate.self, from: templateData)
        } catch {
            throw WorkspaceRepositoryError.databaseOperationFailed(
                "Could not decode captured Workspace setup: \(error.localizedDescription)"
            )
        }
    }

    static func deleteCreationAttempt(
        workspaceID: UUID,
        token: UUID,
        on db: OpaquePointer?
    ) throws {
        var statement: OpaquePointer?
        let sql = "DELETE FROM workspace_creation_attempts WHERE workspace_id = ? AND attempt_token = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "creation attempt delete prepare")
        }
        defer { sqlite3_finalize(statement) }
        SQLiteDatabaseEngine.bind(statement, index: 1, text: workspaceID.uuidString)
        SQLiteDatabaseEngine.bind(statement, index: 2, text: token.uuidString)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "creation attempt delete step")
        }
        guard sqlite3_changes(db) == 1 else {
            throw WorkspaceRepositoryError.creationAttemptNotFound
        }
    }

    static func validateCapturedTemplates(for workspaces: [Workspace], on db: OpaquePointer?) throws {
        let sql = "SELECT workspace_id, template_json FROM captured_workspace_templates"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "captured template validation prepare")
        }
        defer { sqlite3_finalize(statement) }

        var workspacesByID: [UUID: Workspace] = [:]
        for workspace in workspaces {
            guard workspacesByID.updateValue(workspace, forKey: workspace.id) == nil else {
                throw WorkspaceRepositoryError.storageCorrupted("Workspace data contains duplicate identifiers")
            }
        }
        let workspaceIDs = Set(workspacesByID.keys)
        var templateWorkspaceIDs: Set<UUID> = []

        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let workspaceIDString = SQLiteDatabaseEngine.textColumn(statement, index: 0),
                      let workspaceID = UUID(uuidString: workspaceIDString),
                      let templateJSON = SQLiteDatabaseEngine.textColumn(statement, index: 1),
                      let templateData = templateJSON.data(using: .utf8) else {
                    throw WorkspaceRepositoryError.storageCorrupted("Captured Workspace setup contains an invalid required value")
                }
                do {
                    let template = try JSONDecoder().decode(CapturedWorkspaceTemplate.self, from: templateData)
                    guard let workspace = workspacesByID[workspaceID], template.isValid(for: workspace) else {
                        throw WorkspaceRepositoryError.storageCorrupted("Captured Workspace setup does not match its Workspace")
                    }
                } catch {
                    throw WorkspaceRepositoryError.storageCorrupted("Captured Workspace setup could not be decoded")
                }
                templateWorkspaceIDs.insert(workspaceID)
            case SQLITE_DONE:
                guard templateWorkspaceIDs == workspaceIDs else {
                    throw WorkspaceRepositoryError.storageCorrupted("Workspace data and saved setups do not match")
                }
                return
            default:
                throw SQLiteDatabaseEngine.dbError(from: db, context: "captured template validation step")
            }
        }
    }

    static func appendBuildHistory(_ entry: BuildHistoryEntry, on db: OpaquePointer?) throws -> BuildHistoryEntry {
        try SQLiteDatabaseEngine.execute(on: db, sql: "BEGIN IMMEDIATE TRANSACTION")

        do {
            let recordID = try insertBuildHistory(entry, on: db)
            try pruneBuildHistory(workspaceID: entry.workspaceID, on: db)
            try SQLiteDatabaseEngine.execute(on: db, sql: "COMMIT")

            return BuildHistoryEntry(
                recordID: recordID,
                workspaceID: entry.workspaceID,
                operationID: entry.operationID,
                timestamp: entry.timestamp,
                level: entry.level,
                category: entry.category,
                message: entry.message,
                stage: entry.stage,
                outcome: entry.outcome,
                failureReason: entry.failureReason
            )
        } catch {
            do {
                try SQLiteDatabaseEngine.execute(on: db, sql: "ROLLBACK")
            } catch {
                logger.error("[io] app: rolling back build history append failed: \(error.localizedDescription)")
            }
            throw error
        }
    }

    static func queryBuildHistory(workspaceID: UUID, on db: OpaquePointer?) throws -> [BuildHistoryEntry] {
        let sql = """
            SELECT id, workspace_id, operation_id, timestamp, level, category, message,
                   stage, outcome, failure_reason
            FROM build_history
            WHERE workspace_id = ?
            ORDER BY id DESC
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "build history query prepare")
        }
        defer { sqlite3_finalize(statement) }

        SQLiteDatabaseEngine.bind(statement, index: 1, text: workspaceID.uuidString)

        var entries: [BuildHistoryEntry] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let entry = mapRowToBuildHistory(statement) else { continue }
                entries.append(entry)
            case SQLITE_DONE:
                return entries
            default:
                throw SQLiteDatabaseEngine.dbError(from: db, context: "build history query step")
            }
        }
    }

    static func queryIncompleteBuildOperations(on db: OpaquePointer?) throws -> [BuildOperation] {
        let sql = """
            SELECT workspace_id, operation_id
            FROM build_history
            GROUP BY workspace_id, operation_id
            HAVING SUM(CASE WHEN outcome IS NOT NULL THEN 1 ELSE 0 END) = 0
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "incomplete build operations query prepare")
        }
        defer { sqlite3_finalize(statement) }

        var operations: [BuildOperation] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let workspaceIDString = SQLiteDatabaseEngine.textColumn(statement, index: 0),
                      let workspaceID = UUID(uuidString: workspaceIDString),
                      let operationIDString = SQLiteDatabaseEngine.textColumn(statement, index: 1),
                      let operationID = UUID(uuidString: operationIDString) else {
                    throw WorkspaceRepositoryError.databaseOperationFailed("incomplete build operations query returned invalid identifiers")
                }
                operations.append(BuildOperation(workspaceID: workspaceID, operationID: operationID))
            case SQLITE_DONE:
                return operations
            default:
                throw SQLiteDatabaseEngine.dbError(from: db, context: "incomplete build operations query step")
            }
        }
    }

    private static func insertBuildHistory(_ entry: BuildHistoryEntry, on db: OpaquePointer?) throws -> Int64 {
        let sql = """
            INSERT INTO build_history (
                workspace_id, operation_id, timestamp, level, category, message,
                stage, outcome, failure_reason, payload_bytes
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "build history insert prepare")
        }
        defer { sqlite3_finalize(statement) }

        SQLiteDatabaseEngine.bind(statement, index: 1, text: entry.workspaceID.uuidString)
        SQLiteDatabaseEngine.bind(statement, index: 2, text: entry.operationID.uuidString)
        SQLiteDatabaseEngine.bind(statement, index: 3, double: entry.timestamp.timeIntervalSince1970)
        SQLiteDatabaseEngine.bind(statement, index: 4, text: entry.level.rawValue)
        SQLiteDatabaseEngine.bind(statement, index: 5, text: entry.category.rawValue)
        SQLiteDatabaseEngine.bind(statement, index: 6, text: entry.message)
        SQLiteDatabaseEngine.bind(statement, index: 7, text: entry.stage?.rawValue)
        SQLiteDatabaseEngine.bind(statement, index: 8, text: entry.outcome?.rawValue)
        SQLiteDatabaseEngine.bind(statement, index: 9, text: entry.failureReason)
        SQLiteDatabaseEngine.bind(statement, index: 10, int64: Int64(entry.logicalPayloadBytes))

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "build history insert step")
        }
        return sqlite3_last_insert_rowid(db)
    }

    private static func pruneBuildHistory(workspaceID: UUID, on db: OpaquePointer?) throws {
        let sql = """
            SELECT id, payload_bytes
            FROM build_history
            WHERE workspace_id = ?
            ORDER BY id DESC
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "build history prune query prepare")
        }
        defer { sqlite3_finalize(statement) }

        SQLiteDatabaseEngine.bind(statement, index: 1, text: workspaceID.uuidString)

        var retainedEntryCount = 0
        var retainedPayloadBytes = 0
        var recordIDsToDelete: [Int64] = []

        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let recordID = sqlite3_column_int64(statement, 0)
                let payloadBytes = Int(sqlite3_column_int64(statement, 1))
                let retainsCount = retainedEntryCount < maximumBuildHistoryEntries
                let retainsPayload = retainedPayloadBytes + payloadBytes <= maximumBuildHistoryPayloadBytes

                if retainsCount && retainsPayload {
                    retainedEntryCount += 1
                    retainedPayloadBytes += payloadBytes
                } else {
                    recordIDsToDelete.append(recordID)
                }
            case SQLITE_DONE:
                break
            default:
                throw SQLiteDatabaseEngine.dbError(from: db, context: "build history prune query step")
            }
            if sqlite3_data_count(statement) == 0 { break }
        }

        for recordID in recordIDsToDelete {
            try deleteBuildHistory(recordID: recordID, on: db)
        }
    }

    private static func deleteBuildHistory(recordID: Int64, on db: OpaquePointer?) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM build_history WHERE id = ?", -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "build history prune delete prepare")
        }
        defer { sqlite3_finalize(statement) }

        SQLiteDatabaseEngine.bind(statement, index: 1, int64: recordID)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "build history prune delete step")
        }
    }

    private static func mapRowToBuildHistory(_ statement: OpaquePointer?) -> BuildHistoryEntry? {
        guard let statement,
              let workspaceIDString = SQLiteDatabaseEngine.textColumn(statement, index: 1),
              let workspaceID = UUID(uuidString: workspaceIDString),
              let operationIDString = SQLiteDatabaseEngine.textColumn(statement, index: 2),
              let operationID = UUID(uuidString: operationIDString),
              let levelRaw = SQLiteDatabaseEngine.textColumn(statement, index: 4),
              let level = BuildHistoryLevel(rawValue: levelRaw),
              let categoryRaw = SQLiteDatabaseEngine.textColumn(statement, index: 5),
              let category = BuildHistoryCategory(rawValue: categoryRaw),
              let message = SQLiteDatabaseEngine.textColumn(statement, index: 6) else {
            return nil
        }

        let stage = SQLiteDatabaseEngine.textColumn(statement, index: 7).flatMap(WorkspaceBuildStage.init(rawValue:))
        let outcome = SQLiteDatabaseEngine.textColumn(statement, index: 8).flatMap(BuildHistoryOutcome.init(rawValue:))

        return BuildHistoryEntry(
            recordID: sqlite3_column_int64(statement, 0),
            workspaceID: workspaceID,
            operationID: operationID,
            timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
            level: level,
            category: category,
            message: message,
            stage: stage,
            outcome: outcome,
            failureReason: SQLiteDatabaseEngine.textColumn(statement, index: 9)
        )
    }
}
