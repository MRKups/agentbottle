import AgentBottleContracts
import Darwin
import Foundation
import OSLog

/// Identifies the database and sidecars the user was asked to reset.
public struct WorkspaceDatabaseResetCandidate: Equatable, Sendable {
    fileprivate let files: [FileIdentity]

    fileprivate struct FileIdentity: Equatable, Sendable {
        let url: URL
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    static func capture(at databaseURL: URL) throws -> Self {
        let files = try SQLiteDatabaseEngine.databaseFiles(at: databaseURL).compactMap { url -> FileIdentity? in
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw WorkspaceRepositoryError.storageUnreadable("A Workspace database file could not be checked.")
            }
            guard info.st_mode & S_IFMT == S_IFREG else {
                throw WorkspaceRepositoryError.storageUnreadable("A Workspace database path is not a regular file.")
            }
            return FileIdentity(
                url: url, device: info.st_dev, inode: info.st_ino, size: info.st_size,
                modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec
            )
        }
        return Self(files: files)
    }
}

enum WorkspaceDatabaseReset {
    private static let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "WorkspaceDatabaseReset")

    static func replaceDatabase(at databaseURL: URL, matching candidate: WorkspaceDatabaseResetCandidate) throws {
        let files = FileManager.default
        guard try WorkspaceDatabaseResetCandidate.capture(at: databaseURL) == candidate else {
            throw WorkspaceRepositoryError.databaseResetFailed("Workspace data changed. Retry opening it before resetting.")
        }
        let pending = pendingDirectory(for: databaseURL)
        let staging = pending.deletingLastPathComponent()
            .appendingPathComponent(".workspace-reset-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { removeStagingDirectory(staging) }

        let replacement = staging.appendingPathComponent(databaseURL.lastPathComponent)
        // The staged database must be self-contained. WAL is enabled only after
        // the validated file has been moved to the live path.
        let handle = try SQLiteDatabaseEngine.openDatabase(
            at: replacement, mode: .create, existingDatabaseWasValidated: false, useWAL: false
        )
        try SQLiteDatabaseEngine.close(handle)
        try SQLiteDatabaseEngine.validateExistingDatabase(at: replacement)
        guard try SQLiteDatabaseEngine.databaseFiles(at: replacement).dropFirst().allSatisfy({
            try !entryExists(at: $0)
        }) else {
            throw WorkspaceRepositoryError.databaseResetFailed("The replacement database did not close cleanly.")
        }

        guard try WorkspaceDatabaseResetCandidate.capture(at: databaseURL) == candidate else {
            throw WorkspaceRepositoryError.databaseResetFailed("Workspace data changed. Retry opening it before resetting.")
        }
        try SQLiteDatabaseEngine.backupDatabaseFiles(at: databaseURL)
        try Task.checkCancellation()
        guard try WorkspaceDatabaseResetCandidate.capture(at: databaseURL) == candidate else {
            throw WorkspaceRepositoryError.databaseResetFailed("Workspace data changed during the backup.")
        }

        // The presence of the staged database distinguishes rollback from a completed rename.
        // Keep sidecars next to it until that single atomic commit.
        try files.moveItem(at: staging, to: pending)
        do {
            for file in candidate.files where file.url != databaseURL {
                try files.moveItem(at: file.url, to: pending.appendingPathComponent(file.url.lastPathComponent))
            }
            let stagedDatabase = pending.appendingPathComponent(databaseURL.lastPathComponent)
            guard rename(stagedDatabase.path, databaseURL.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try finishInterruptedReset(at: databaseURL)
            throw error
        }
        removeStagingDirectory(pending)
    }

    static func hasPendingReset(at databaseURL: URL) throws -> Bool {
        try entryExists(at: pendingDirectory(for: databaseURL))
    }

    /// Called only with the exclusive storage lease, before SQLite can open the live path.
    static func finishInterruptedReset(at databaseURL: URL) throws {
        let pending = pendingDirectory(for: databaseURL)
        guard try entryExists(at: pending) else { return }
        let values = try pending.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
            throw WorkspaceRepositoryError.storageUnreadable("The pending Workspace reset directory is invalid.")
        }
        let stagedDatabase = pending.appendingPathComponent(databaseURL.lastPathComponent)
        if try entryExists(at: stagedDatabase) {
            for liveSidecar in SQLiteDatabaseEngine.databaseFiles(at: databaseURL).dropFirst() {
                let stagedSidecar = pending.appendingPathComponent(liveSidecar.lastPathComponent)
                if try entryExists(at: stagedSidecar) {
                    try FileManager.default.moveItem(at: stagedSidecar, to: liveSidecar)
                }
            }
        }
        try FileManager.default.removeItem(at: pending)
    }

    private static func pendingDirectory(for databaseURL: URL) -> URL {
        databaseURL.deletingLastPathComponent()
            .appendingPathComponent(".\(databaseURL.lastPathComponent)-reset-pending", isDirectory: true)
    }

    private static func entryExists(at url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func removeStagingDirectory(_ directory: URL) {
        do {
            if try entryExists(at: directory) {
                try FileManager.default.removeItem(at: directory)
            }
        } catch {
            logger.warning("[io] app: could not clean up reset staging: \(error.localizedDescription)")
        }
    }
}
