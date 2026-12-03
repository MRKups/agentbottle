import AgentBottleContracts
import Foundation
import SQLite3

/// SQL queries and row mappers for the `workspaces` table.
enum SQLiteWorkspaceQueries {
    static func queryAll(from db: OpaquePointer?) throws -> [Workspace] {
        let sql = """
            SELECT id, name, recipe_id, terminal_override,
                   project_path, mount_point, cpus, memory_mb, image_tag,
                   base_image, state, state_error, is_provisioned, created_at,
                   last_observed_kernel_release, last_observed_executable_path,
                   last_observed_tool_version, json_extract(template_json, '$.storage')
            FROM workspaces
            LEFT JOIN captured_workspace_templates ON workspace_id = id
            ORDER BY created_at DESC
            """
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        if prepareResult == SQLITE_ERROR { throw WorkspaceRepositoryError.storageIncompatible }
        guard prepareResult == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "queryAll prepare")
        }
        defer { sqlite3_finalize(statement) }

        var workspaces: [Workspace] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                workspaces.append(try mapRowToWorkspace(statement))
            case SQLITE_DONE:
                return workspaces
            default:
                throw SQLiteDatabaseEngine.dbError(from: db, context: "queryAll step")
            }
        }
    }

    /// Optional workspace metadata shares the existing setup record. Older records omit it.
    private struct StorageMetadata: Codable {
        let projectFolderIdentity: WorkspaceFolderIdentity?
        let runtimeContainerID: String?
        // Earlier builds stored only the suffix of a replacement container ID.
        let runtimeGeneration: UUID?
        let retiredContainer: ContainerInstanceIdentity?
    }

    static func storeMetadata(_ workspace: Workspace, on db: OpaquePointer?) throws {
        guard workspace.projectFolderIdentity != nil || workspace.runtimeContainerID != nil else { return }
        let metadata = StorageMetadata(
            projectFolderIdentity: workspace.projectFolderIdentity,
            runtimeContainerID: workspace.runtimeContainerID,
            runtimeGeneration: nil,
            retiredContainer: workspace.retiredContainer
        )
        let json = String(decoding: try JSONEncoder().encode(metadata), as: UTF8.self)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "UPDATE captured_workspace_templates SET template_json = json_set(template_json, '$.storage', json(?)) WHERE workspace_id = ?",
            -1, &statement, nil
        ) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "workspace metadata update prepare")
        }
        defer { sqlite3_finalize(statement) }
        SQLiteDatabaseEngine.bind(statement, index: 1, text: json)
        SQLiteDatabaseEngine.bind(statement, index: 2, text: workspace.id.uuidString)
        guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "workspace metadata update step")
        }
    }

    static func upsert(
        _ workspace: Workspace,
        on db: OpaquePointer?,
        allowsUpdate: Bool = true
    ) throws {
        let conflictClause = allowsUpdate ? """
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                project_path = excluded.project_path,
                mount_point = excluded.mount_point,
                state = excluded.state,
                state_error = excluded.state_error,
                is_provisioned = excluded.is_provisioned
            """ : ""
        let sql = """
            INSERT INTO workspaces (
                id, name, recipe_id, terminal_override,
                project_path, mount_point, cpus, memory_mb, image_tag, base_image,
                state, state_error, is_provisioned, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            \(conflictClause)
            """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "upsert prepare")
        }
        defer { sqlite3_finalize(statement) }

        SQLiteDatabaseEngine.bind(statement, index: 1, text: workspace.id.uuidString)
        SQLiteDatabaseEngine.bind(statement, index: 2, text: workspace.name)
        SQLiteDatabaseEngine.bind(statement, index: 3, text: workspace.recipeID)
        SQLiteDatabaseEngine.bind(statement, index: 4, text: workspace.terminalOverride)
        SQLiteDatabaseEngine.bind(statement, index: 5, text: workspace.projectPath.path)
        SQLiteDatabaseEngine.bind(statement, index: 6, text: workspace.mountPoint)
        SQLiteDatabaseEngine.bind(statement, index: 7, int: Int32(workspace.cpus))
        SQLiteDatabaseEngine.bind(statement, index: 8, int: Int32(workspace.memoryMB))
        SQLiteDatabaseEngine.bind(statement, index: 9, text: workspace.imageTag)
        SQLiteDatabaseEngine.bind(statement, index: 10, text: workspace.baseImage)
        SQLiteDatabaseEngine.bind(statement, index: 11, text: stateKind(workspace.state))

        if case .error(let error) = workspace.state {
            let encodedError = try JSONEncoder().encode(error)
            SQLiteDatabaseEngine.bind(statement, index: 12, text: String(decoding: encodedError, as: UTF8.self))
        } else {
            sqlite3_bind_null(statement, 12)
        }

        SQLiteDatabaseEngine.bind(statement, index: 13, int: workspace.isProvisioned ? 1 : 0)
        SQLiteDatabaseEngine.bind(statement, index: 14, text: ISO8601DateFormatter().string(from: workspace.createdAt))

        if sqlite3_step(statement) != SQLITE_DONE {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "upsert step")
        }
    }

    static func updateTerminalOverride(
        _ terminalOverride: String?,
        for workspaceID: UUID,
        on db: OpaquePointer?
    ) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "UPDATE workspaces SET terminal_override = ? WHERE id = ?",
            -1,
            &statement,
            nil
        ) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "terminal preference update prepare")
        }
        defer { sqlite3_finalize(statement) }
        SQLiteDatabaseEngine.bind(statement, index: 1, text: terminalOverride)
        SQLiteDatabaseEngine.bind(statement, index: 2, text: workspaceID.uuidString)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "terminal preference update step")
        }
        return sqlite3_changes(db) == 1
    }

    static func updateLastObservedRuntimeDetails(
        _ details: WorkspaceRuntimeObservationUpdate,
        for workspaceID: UUID,
        on db: OpaquePointer?
    ) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            """
            UPDATE workspaces SET
                last_observed_kernel_release = CASE WHEN ? THEN ? ELSE last_observed_kernel_release END,
                last_observed_executable_path = CASE WHEN ? THEN ? ELSE last_observed_executable_path END,
                last_observed_tool_version = CASE WHEN ? THEN ? ELSE last_observed_tool_version END
            WHERE id = ?
            """,
            -1,
            &statement,
            nil
        ) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "runtime details update prepare")
        }
        defer { sqlite3_finalize(statement) }
        SQLiteDatabaseEngine.bind(statement, index: 1, int: details.kernelRelease == nil ? 0 : 1)
        SQLiteDatabaseEngine.bind(statement, index: 2, text: details.kernelRelease)
        SQLiteDatabaseEngine.bind(statement, index: 3, int: details.executablePath == nil ? 0 : 1)
        SQLiteDatabaseEngine.bind(statement, index: 4, text: details.executablePath)
        SQLiteDatabaseEngine.bind(statement, index: 5, int: details.toolVersion == nil ? 0 : 1)
        SQLiteDatabaseEngine.bind(statement, index: 6, text: details.toolVersion)
        SQLiteDatabaseEngine.bind(statement, index: 7, text: workspaceID.uuidString)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "runtime details update step")
        }
        return sqlite3_changes(db) == 1
    }

    static func clearLastObservedRuntimeDetails(
        for workspaceID: UUID,
        on db: OpaquePointer?
    ) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            """
            UPDATE workspaces SET
                last_observed_kernel_release = NULL,
                last_observed_executable_path = NULL,
                last_observed_tool_version = NULL
            WHERE id = ?
            """,
            -1,
            &statement,
            nil
        ) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "runtime details clear prepare")
        }
        defer { sqlite3_finalize(statement) }
        SQLiteDatabaseEngine.bind(statement, index: 1, text: workspaceID.uuidString)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "runtime details clear step")
        }
        return sqlite3_changes(db) == 1
    }

    static func deleteWorkspace(id: UUID, on db: OpaquePointer?) throws {
        let sql = "DELETE FROM workspaces WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "delete prepare")
        }
        defer { sqlite3_finalize(statement) }

        SQLiteDatabaseEngine.bind(statement, index: 1, text: id.uuidString)

        if sqlite3_step(statement) != SQLITE_DONE {
            throw SQLiteDatabaseEngine.dbError(from: db, context: "delete step")
        }
    }

    private static func mapRowToWorkspace(_ statement: OpaquePointer?) throws -> Workspace {
        guard let statement else {
            throw WorkspaceRepositoryError.storageCorrupted("Workspace data row could not be read")
        }

        guard let idString = SQLiteDatabaseEngine.textColumn(statement, index: 0),
              let id = UUID(uuidString: idString),
              let name = SQLiteDatabaseEngine.textColumn(statement, index: 1),
               let recipeID = SQLiteDatabaseEngine.textColumn(statement, index: 2),
               BuildRecipe.isValidID(recipeID),
               let projectPath = SQLiteDatabaseEngine.textColumn(statement, index: 4),
               let mountPoint = SQLiteDatabaseEngine.textColumn(statement, index: 5),
               let imageTag = SQLiteDatabaseEngine.textColumn(statement, index: 8),
               let baseImage = SQLiteDatabaseEngine.textColumn(statement, index: 9),
               let stateRaw = SQLiteDatabaseEngine.textColumn(statement, index: 10),
               let createdAtString = SQLiteDatabaseEngine.textColumn(statement, index: 13),
              let createdAt = ISO8601DateFormatter().date(from: createdAtString) else {
            throw WorkspaceRepositoryError.storageCorrupted("Workspace data contains an invalid required value")
        }

        let rawCPUs = sqlite3_column_int64(statement, 6)
        let rawMemoryMB = sqlite3_column_int64(statement, 7)
        guard Workspace.isValidName(name),
              rawCPUs >= Int64(Workspace.minCPUs),
              rawCPUs <= Int64(Workspace.maxSupportedCPUs),
              rawMemoryMB > 0,
              rawMemoryMB <= Int64(Workspace.maxSupportedMemoryMB) else {
            throw WorkspaceRepositoryError.storageCorrupted("Workspace data contains invalid resource limits")
        }
        let cpus = Int(rawCPUs)
        let memoryMB = Int(rawMemoryMB)
        let stateError = SQLiteDatabaseEngine.textColumn(statement, index: 11)
        let provisioning = sqlite3_column_int(statement, 12) != 0

        var workspace = Workspace(
            id: id,
            name: name,
            state: try decodeState(kind: stateRaw, errorPayload: stateError),
            recipeID: recipeID,
            terminalOverride: SQLiteDatabaseEngine.textColumn(statement, index: 3),
            projectPath: URL(fileURLWithPath: projectPath),
            mountPoint: mountPoint,
            cpus: cpus,
            memoryMB: memoryMB,
            imageTag: imageTag,
            baseImage: baseImage,
            lastObservedKernelRelease: SQLiteDatabaseEngine.textColumn(statement, index: 14),
            lastObservedExecutablePath: SQLiteDatabaseEngine.textColumn(statement, index: 15),
            lastObservedToolVersion: SQLiteDatabaseEngine.textColumn(statement, index: 16),
            isProvisioned: provisioning,
            createdAt: createdAt
        )
        if let json = SQLiteDatabaseEngine.textColumn(statement, index: 17) {
            let metadata = try JSONDecoder().decode(StorageMetadata.self, from: Data(json.utf8))
            workspace.projectFolderIdentity = metadata.projectFolderIdentity
            workspace.runtimeContainerID = metadata.runtimeContainerID
                ?? metadata.runtimeGeneration.map { workspace.legacyReplacementContainerID(for: $0) }
            workspace.retiredContainer = metadata.retiredContainer
        }
        return workspace
    }

    private static func decodeState(kind: String, errorPayload: String?) throws -> Workspace.WorkspaceState {
        switch kind {
        case "creating": return .creating
        case "stopped": return .stopped
        case "starting": return .starting
        case "stopping": return .stopping
        case "running": return .running
        case "installing": return .installing
        case "error":
            guard let errorPayload else { throw WorkspaceRepositoryError.storageCorrupted("Workspace error is missing") }
            do {
                let decodedError = try JSONDecoder().decode(Workspace.WorkspaceError.self, from: Data(errorPayload.utf8))
                return .error(decodedError)
            } catch {
                throw WorkspaceRepositoryError.storageCorrupted("Workspace error is invalid")
            }
        default:
            throw WorkspaceRepositoryError.storageCorrupted("Workspace state is invalid")
        }
    }

    private static func stateKind(_ state: Workspace.WorkspaceState) -> String {
        switch state {
        case .creating: return "creating"
        case .stopped: return "stopped"
        case .starting: return "starting"
        case .stopping: return "stopping"
        case .running: return "running"
        case .installing: return "installing"
        case .error: return "error"
        }
    }
}
