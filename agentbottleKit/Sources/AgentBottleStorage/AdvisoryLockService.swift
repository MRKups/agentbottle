import AgentBottleContracts
import Darwin
import Foundation
import os

private final class AdvisoryLeaseStorage: Sendable {
    private let descriptor = OSAllocatedUnfairLock<Int32?>(initialState: nil)

    init(descriptor: Int32) {
        self.descriptor.withLock { $0 = descriptor }
    }

    deinit {
        release()
    }

    func release() {
        let descriptor = self.descriptor.withLock { value in
            let descriptor = value
            value = nil
            return descriptor
        }
        guard let descriptor else { return }
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
    }
}

public struct AdvisoryLease: WorkspaceLeaseToken, Sendable {
    private let storage: AdvisoryLeaseStorage

    fileprivate init(descriptor: Int32) {
        storage = AdvisoryLeaseStorage(descriptor: descriptor)
    }

    public func release() {
        storage.release()
    }
}

private final class StorageLeaseStorage: Sendable {
    private let descriptor = OSAllocatedUnfairLock<Int32?>(initialState: nil)

    init(descriptor: Int32) {
        self.descriptor.withLock { $0 = descriptor }
    }

    deinit {
        release()
    }

    func downgradeToShared() throws {
        try descriptor.withLock { descriptor in
            guard let descriptor, flock(descriptor, LOCK_SH) == 0 else {
                throw AdvisoryLockError(kind: .unavailable, identity: "workspace storage")
            }
        }
    }

    func release() {
        let descriptor = self.descriptor.withLock { value in
            let descriptor = value
            value = nil
            return descriptor
        }
        guard let descriptor else { return }
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
    }
}

/// A shared or exclusive storage-wide lease held independently of workspace and image leases.
public struct StorageLease: StorageLeaseToken, Sendable {
    private let storage: StorageLeaseStorage

    fileprivate init(descriptor: Int32) {
        storage = StorageLeaseStorage(descriptor: descriptor)
    }

    /// Converts an exclusive lease to shared ownership without an unlocked gap.
    public func downgradeToShared() throws {
        try storage.downgradeToShared()
    }

    public func release() {
        storage.release()
    }
}

/// OS-managed advisory locks protect lifecycle work across GUI and CLI processes.
public struct AdvisoryLockService: WorkspaceLockPort, Sendable {
    private let lockDirectory: URL

    public init(lockDirectory: URL) {
        self.lockDirectory = lockDirectory
    }

    public func acquireWorkspaceLeaseToken(for workspaceID: UUID) throws -> any WorkspaceLeaseToken {
        try acquireWorkspaceLease(for: workspaceID)
    }

    public func acquireImageLeaseToken(for imageReference: String) throws -> any WorkspaceLeaseToken {
        try acquireImageLease(for: imageReference)
    }

    public func acquireStorageSharedLeaseToken() throws -> any StorageLeaseToken {
        try acquireStorageSharedLease()
    }

    public func acquireStorageExclusiveLeaseToken() throws -> any StorageLeaseToken {
        try acquireStorageExclusiveLease()
    }

    public func acquireWorkspaceLease(for workspaceID: UUID) throws -> AdvisoryLease {
        try acquireLease(
            filename: "workspace-\(workspaceID.uuidString.lowercased()).lock",
            identity: workspaceID.uuidString
        )
    }

    public func acquireImageLease(for imageReference: String) throws -> AdvisoryLease {
        let encoded = Data(imageReference.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return try acquireLease(filename: "image-\(encoded).lock", identity: imageReference)
    }

    /// Holds shared storage ownership for the full lifetime of an open repository.
    public func acquireStorageSharedLease() throws -> StorageLease {
        try acquireStorageLease(operation: LOCK_SH)
    }

    /// Serializes destructive storage work, including backup and reset.
    public func acquireStorageExclusiveLease() throws -> StorageLease {
        try acquireStorageLease(operation: LOCK_EX)
    }

    private func acquireLease(filename: String, identity: String) throws -> AdvisoryLease {
        let descriptor = try openLockFile(filename: filename, identity: identity)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = lockError(identity: identity)
            _ = close(descriptor)
            throw error
        }
        return AdvisoryLease(descriptor: descriptor)
    }

    private func acquireStorageLease(operation: Int32) throws -> StorageLease {
        let descriptor = try openLockFile(filename: "storage.lock", identity: "workspace storage")
        guard flock(descriptor, operation | LOCK_NB) == 0 else {
            let error = lockError(identity: "workspace storage")
            _ = close(descriptor)
            throw error
        }
        return StorageLease(descriptor: descriptor)
    }

    private func lockError(identity: String) -> AdvisoryLockError {
        let errorCode = errno
        let kind: AdvisoryLockError.Kind
        if errorCode == EAGAIN || errorCode == EWOULDBLOCK {
            kind = .contended
        } else {
            kind = .unavailable
        }
        return AdvisoryLockError(kind: kind, identity: identity)
    }

    private func openLockFile(filename: String, identity: String) throws -> Int32 {
        do {
            try FileManager.default.createDirectory(
                at: lockDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw AdvisoryLockError(kind: .unavailable, identity: identity)
        }

        let path = lockDirectory.appendingPathComponent(filename).path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else {
            throw AdvisoryLockError(kind: .unavailable, identity: identity)
        }
        return descriptor
    }
}
