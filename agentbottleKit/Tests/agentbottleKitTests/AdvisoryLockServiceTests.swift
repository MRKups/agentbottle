import Foundation
import Testing
import AgentBottleContracts
@testable import AgentBottleRuntime
@testable import AgentBottleStorage

@Suite("Advisory lifecycle leases")
struct AdvisoryLockServiceTests {
    @Test("an image lease coordinates by mutable image reference")
    func imageLeaseCoordinatesByImageReference() throws {
        let directory = try makeLeaseTemporaryDirectory()
        defer { removeLeaseTemporaryDirectory(directory) }
        let service = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))

        let first = try service.acquireImageLease(for: "opencode:latest")
        #expect(throws: AdvisoryLockError.self) {
            _ = try service.acquireImageLease(for: "opencode:latest")
        }
        let unrelated = try service.acquireImageLease(for: "opencode:previous")

        unrelated.release()
        first.release()
    }

    @Test("releasing a copied lease cannot release a replacement holder")
    func copiedLeaseReleaseIsIdempotent() throws {
        let directory = try makeLeaseTemporaryDirectory()
        defer { removeLeaseTemporaryDirectory(directory) }
        let service = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))
        let workspaceID = UUID()

        let original = try service.acquireWorkspaceLease(for: workspaceID)
        let copy = original
        original.release()

        let replacement = try service.acquireWorkspaceLease(for: workspaceID)
        copy.release()

        #expect(throws: AdvisoryLockError.self) {
            _ = try service.acquireWorkspaceLease(for: workspaceID)
        }
        replacement.release()
    }

    @Test("storage shared leases coexist and block an exclusive reset lease")
    func storageSharedLeasesBlockExclusiveReset() throws {
        let directory = try makeLeaseTemporaryDirectory()
        defer { removeLeaseTemporaryDirectory(directory) }
        let service = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))

        let first = try service.acquireStorageSharedLease()
        let second = try service.acquireStorageSharedLease()
        #expect(throws: AdvisoryLockError.self) {
            _ = try service.acquireStorageExclusiveLease()
        }

        first.release()
        #expect(throws: AdvisoryLockError.self) {
            _ = try service.acquireStorageExclusiveLease()
        }

        second.release()
        let exclusive = try service.acquireStorageExclusiveLease()
        try exclusive.downgradeToShared()
        #expect(throws: AdvisoryLockError.self) {
            _ = try service.acquireStorageExclusiveLease()
        }
        let replacement = try service.acquireStorageSharedLease()
        replacement.release()
        exclusive.release()
    }

    @Test("a workspace lease rejects a separate process")
    func workspaceLeaseRejectsSeparateProcess() async throws {
        let directory = try makeLeaseTemporaryDirectory()
        defer { removeLeaseTemporaryDirectory(directory) }
        let lockDirectory = directory.appendingPathComponent("locks")
        let service = AdvisoryLockService(lockDirectory: lockDirectory)
        let workspaceID = UUID()
        let lease = try service.acquireWorkspaceLease(for: workspaceID)
        defer { lease.release() }

        let result = try await ProcessRunner.runProcess(
            executableURL: try lockTestHelperURL(),
            arguments: ["assert-contended", lockDirectory.path, workspaceID.uuidString],
            timeout: 5,
            label: "lock test"
        )

        #expect(result.exitCode == 17)
    }

    @Test("a workspace lease releases when its owning process exits")
    func workspaceLeaseReleasesWhenProcessExits() async throws {
        let directory = try makeLeaseTemporaryDirectory()
        defer { removeLeaseTemporaryDirectory(directory) }
        let lockDirectory = directory.appendingPathComponent("locks")
        let service = AdvisoryLockService(lockDirectory: lockDirectory)
        let workspaceID = UUID()

        let result = try await ProcessRunner.runProcess(
            executableURL: try lockTestHelperURL(),
            arguments: ["acquire-then-exit", lockDirectory.path, workspaceID.uuidString],
            timeout: 5,
            label: "lock test"
        )
        #expect(result.exitCode == 0)

        let replacement = try service.acquireWorkspaceLease(for: workspaceID)
        replacement.release()
    }

    @Test("a copied storage lease releases once after downgrade")
    func copiedStorageLeaseReleaseIsIdempotent() throws {
        let directory = try makeLeaseTemporaryDirectory()
        defer { removeLeaseTemporaryDirectory(directory) }
        let service = AdvisoryLockService(lockDirectory: directory.appendingPathComponent("locks"))

        let original = try service.acquireStorageExclusiveLease()
        let copy = original
        try original.downgradeToShared()
        original.release()

        let replacement = try service.acquireStorageSharedLease()
        copy.release()

        #expect(throws: AdvisoryLockError.self) {
            _ = try service.acquireStorageExclusiveLease()
        }
        replacement.release()
    }
}

private func makeLeaseTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("agentbottle-lease-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func removeLeaseTemporaryDirectory(_ directory: URL) {
    do {
        try FileManager.default.removeItem(at: directory)
    } catch {
        Issue.record("Could not remove lease test directory: \(error.localizedDescription)")
    }
}

private func lockTestHelperURL() throws -> URL {
    // The helper is built beside the test bundle, even when SwiftPM uses a custom scratch path.
    let helper = Bundle(for: LockTestBundleAnchor.self).bundleURL
        .deletingLastPathComponent()
        .appendingPathComponent("agentbottleKitLockTestHelper", isDirectory: false)
    guard FileManager.default.isExecutableFile(atPath: helper.path) else {
        throw LockTestFixtureError.helperNotFound
    }
    return helper
}

private final class LockTestBundleAnchor: NSObject {}

private enum LockTestFixtureError: Error, LocalizedError {
    case helperNotFound

    var errorDescription: String? {
        "The lock test helper was not built."
    }
}
