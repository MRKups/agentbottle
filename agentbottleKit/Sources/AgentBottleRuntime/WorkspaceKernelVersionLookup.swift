import AgentBottleContracts
import Foundation
import OSLog

/// Reads the Linux release reported by a running Workspace.
public struct WorkspaceKernelVersionLookup: Sendable {
    public typealias Executor = @Sendable (_ containerName: String, _ command: [String]) async throws -> String

    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "WorkspaceKernelVersionLookup")
    private let execute: Executor

    public init(containerService: any ContainerRuntimePort) {
        self.init { containerName, command in
            try await containerService.exec(name: containerName, command: command, timeout: 3)
        }
    }

    public init(execute: @escaping Executor) {
        self.execute = execute
    }

    public func version(for workspace: Workspace) async throws -> String {
        guard workspace.state == .running else {
            throw WorkspaceKernelVersionLookupError.workspaceNotRunning
        }

        logger.info("[guest] \(workspace.containerName): checking Linux kernel version")
        do {
            let release = try await execute(workspace.containerName, ["uname", "-r"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !release.isEmpty else {
                logger.error("[guest] \(workspace.containerName): Linux kernel version check failed: command returned no output")
                throw WorkspaceKernelVersionLookupError.emptyOutput
            }
            guard release.utf8.count <= 64,
                  release.unicodeScalars.allSatisfy({ scalar in
                      scalar.isASCII && scalar.value >= 0x21 && scalar.value <= 0x7E
                  }) else {
                logger.error("[guest] \(workspace.containerName): Linux kernel version check failed: command returned malformed output")
                throw WorkspaceKernelVersionLookupError.malformedOutput
            }
            logger.info("[guest] \(workspace.containerName): checked Linux kernel version")
            return release
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as WorkspaceKernelVersionLookupError {
            throw error
        } catch {
            logger.error("[guest] \(workspace.containerName): Linux kernel version check failed: \(error.localizedDescription)")
            throw WorkspaceKernelVersionLookupError.commandFailed(reason: error.localizedDescription)
        }
    }
}
