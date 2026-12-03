import AgentBottleContracts
import Foundation
import OSLog

/// Resolves the absolute path of a Workspace's captured executable in a running Workspace.
public struct InstalledToolPathLookup: Sendable {
    public typealias Executor = @Sendable (_ containerName: String, _ command: [String]) async throws -> String

    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "InstalledToolPathLookup")
    private let execute: Executor

    public init(containerService: any ContainerRuntimePort) {
        self.init { containerName, command in
            try await containerService.exec(name: containerName, command: command, timeout: 3)
        }
    }

    public init(execute: @escaping Executor) {
        self.execute = execute
    }

    public func path(for workspace: Workspace, template: CapturedWorkspaceTemplate) async throws -> String {
        guard workspace.state == .running else {
            throw InstalledToolPathLookupError.workspaceNotRunning
        }
        guard let check = template.toolCheck, !check.executable.isEmpty else {
            throw InstalledToolPathLookupError.shellCommandUnavailable
        }

        logger.info("[guest] \(workspace.containerName): resolving installed tool path")
        do {
            let output = try await execute(
                workspace.containerName,
                check.lookupArguments
            )
            let path = output.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !path.isEmpty else {
                logger.error("[guest] \(workspace.containerName): installed tool path lookup failed: command returned no output")
                throw InstalledToolPathLookupError.emptyOutput
            }
            guard path.first == "/", path.rangeOfCharacter(from: .newlines) == nil else {
                logger.error("[guest] \(workspace.containerName): installed tool path lookup failed: command returned malformed output")
                throw InstalledToolPathLookupError.malformedOutput
            }

            logger.info("[guest] \(workspace.containerName): resolved installed tool path")
            return path
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as InstalledToolPathLookupError {
            throw error
        } catch {
            logger.error("[guest] \(workspace.containerName): installed tool path lookup failed: \(error.localizedDescription)")
            throw InstalledToolPathLookupError.commandFailed(reason: error.localizedDescription)
        }
    }
}
