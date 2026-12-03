import AgentBottleContracts
import Foundation
import OSLog

/// Builds and removes container images generated for Workspace recipes.
public final class ContainerImageBuilder: ImageBuilderPort, Sendable {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "ContainerImageBuilder")
    private let cli: ContainerCLIAdapter

    public init(cli: ContainerCLIAdapter) {
        self.cli = cli
    }

    public func build(
        tag: String,
        dockerfilePath: String,
        contextDir: String,
        buildArguments: [String: String] = [:],
        timeout: TimeInterval = WorkspaceBuildPolicy.timeout,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> BuildTranscript {
        let args = Self.buildArguments(
            tag: tag,
            dockerfilePath: dockerfilePath,
            contextDir: contextDir,
            buildArguments: buildArguments
        )
        logger.info("[cli] app: container \(args.joined(separator: " "))")

        let result = try await cli.processExecutor.run(
            executableURL: URL(fileURLWithPath: cli.containerPath),
            arguments: args,
            timeout: timeout,
            label: "app",
            onProgress: onProgress
        )
        let transcript = BuildTranscript(
            stdout: result.stdout,
            stderr: result.stderr,
            exitCode: result.exitCode,
            timedOut: result.timedOut,
            timeout: timeout,
            stderrTruncated: result.stderrTruncated
        )

        if transcript.succeeded {
            logger.info("[cli] app: container build ok (tag: \(tag))")
        } else {
            let reason = transcript.failureReason
            logger.error("[cli] app: container build failed: \(reason)")
        }
        return transcript
    }

    /// Deletes one app-owned build tag. The CLI's force flag ignores a missing tag.
    public func deleteGeneratedImage(reference: String) async throws -> ContainerImageDeleteResult {
        logger.info("[cli] app: container image delete --force \(reference)")
        let stdout: String
        let stderr: String
        let exitCode: Int32
        do {
            (stdout, stderr, exitCode) = try await cli.run(
                ["image", "delete", "--force", reference]
            )
        } catch let error as Workspace.WorkspaceError {
            throw Workspace.WorkspaceError.imageCleanupFailed(reason: error.localizedDescription)
        }

        if exitCode == 0 {
            logger.info("[cli] app: container image delete --force ok")
            return .deleted
        }

        let reason = ContainerCLIAdapter.failureDiagnostic(stderr: stderr, stdout: stdout, exitCode: exitCode)
        logger.error("[cli] app: container image delete --force failed: \(reason)")
        throw Workspace.WorkspaceError.imageCleanupFailed(reason: reason)
    }

    public static func buildArguments(
        tag: String,
        dockerfilePath: String,
        contextDir: String,
        buildArguments: [String: String] = [:]
    ) -> [String] {
        var arguments = ["build", "-t", tag, "-f", dockerfilePath]

        for name in buildArguments.keys.sorted() {
            guard let value = buildArguments[name] else { continue }
            arguments.append(contentsOf: ["--build-arg", "\(name)=\(value)"])
        }

        arguments.append(contextDir)
        return arguments
    }
}
