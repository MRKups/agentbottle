import AgentBottleContracts
import Foundation
import OSLog

/// Resolves the version reported by a Workspace's captured command in a running Workspace.
public struct InstalledToolVersionLookup: Sendable {
    public typealias Executor = @Sendable (_ containerName: String, _ command: [String]) async throws -> String

    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "InstalledToolVersionLookup")
    private let execute: Executor
    private static let maximumOutputBytes = 256

    public init(containerService: any ContainerRuntimePort) {
        self.init { containerName, command in
            try await containerService.exec(name: containerName, command: command, timeout: 3)
        }
    }

    public init(execute: @escaping Executor) {
        self.execute = execute
    }

    public func version(for workspace: Workspace, template: CapturedWorkspaceTemplate) async throws -> String {
        guard workspace.state == .running else {
            throw InstalledToolVersionLookupError.workspaceNotRunning
        }
        guard let command = template.versionCommand else {
            throw InstalledToolVersionLookupError.versionCommandUnavailable
        }

        logger.info("[guest] \(workspace.containerName): checking installed tool version")
        do {
            let output = try await execute(workspace.containerName, command)
            let version = output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !version.isEmpty else {
                logger.error("[guest] \(workspace.containerName): installed tool version check failed: command returned no output")
                throw InstalledToolVersionLookupError.emptyOutput
            }
            guard version.utf8.count <= Self.maximumOutputBytes,
                  version.rangeOfCharacter(from: .newlines) == nil,
                  version.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                logger.error("[guest] \(workspace.containerName): installed tool version check failed: command returned malformed output")
                throw InstalledToolVersionLookupError.malformedOutput
            }
            logger.info("[guest] \(workspace.containerName): checked installed tool version")
            return version
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as InstalledToolVersionLookupError {
            throw error
        } catch {
            logger.error("[guest] \(workspace.containerName): installed tool version check failed: \(error.localizedDescription)")
            throw InstalledToolVersionLookupError.commandFailed(reason: error.localizedDescription)
        }
    }
}
