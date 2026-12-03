import AgentBottleContracts
import Foundation
import OSLog

/// Resolves only known installation locations and verifies the selected CLI before use.
public struct ContainerRuntimeResolver: RuntimeResolvingPort, Sendable {
    public typealias IsExecutable = @Sendable (_ path: String) -> Bool
    public typealias ResolveSymlinks = @Sendable (_ path: String) -> String

    public static let candidatePaths = ContainerRuntime.supportedExecutablePaths

    private let candidatePaths: [String]
    private let isExecutable: IsExecutable
    private let resolveSymlinks: ResolveSymlinks
    private let processExecutor: ProcessExecutor
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "ContainerRuntimeResolver")

    public init(
        candidatePaths: [String] = Self.candidatePaths,
        isExecutable: @escaping IsExecutable = Self.isExecutable(at:),
        resolveSymlinks: @escaping ResolveSymlinks = { path in
            URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        },
        processExecutor: ProcessExecutor = .live
    ) {
        self.candidatePaths = candidatePaths
        self.isExecutable = isExecutable
        self.resolveSymlinks = resolveSymlinks
        self.processExecutor = processExecutor
    }

    public static func isExecutable(at path: String) -> Bool {
        var isDirectory: ObjCBool = false
        let files = FileManager.default
        return files.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && files.isExecutableFile(atPath: path)
    }

    public func resolve(timeout: TimeInterval = 10) async throws -> ContainerRuntime {
        try Task.checkCancellation()
        logger.info("[app] app: resolving container CLI from supported locations")

        let matchingPaths = candidatePaths.filter(isExecutable)
        guard let path = matchingPaths.first else {
            logger.error("[app] app: container CLI resolution failed: no supported executable found")
            throw ContainerRuntimeResolutionError.notFound(candidates: candidatePaths)
        }

        let primaryResolved = resolveSymlinks(path)
        var seenResolved: Set<String> = [primaryResolved]
        var alternateInstallations: [URL] = []
        for candidate in matchingPaths.dropFirst() {
            let resolvedCandidate = resolveSymlinks(candidate)
            if seenResolved.insert(resolvedCandidate).inserted {
                alternateInstallations.append(URL(fileURLWithPath: candidate))
            }
        }
        let installationSource = Self.detectInstallationSource(path: path, resolvedPath: primaryResolved)

        let result: ProcessRunner.ProcessResult
        do {
            result = try await processExecutor.run(
                executableURL: URL(fileURLWithPath: path),
                arguments: ["--version"],
                timeout: timeout,
                label: "app"
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("[app] app: container CLI resolution failed: \(error.localizedDescription)")
            throw error
        }

        if result.timedOut {
            logger.error("[app] app: container CLI resolution failed: version check timed out")
            throw ContainerRuntimeResolutionError.versionCommandFailed(
                path: path,
                reason: "Timed out after \(Int(timeout)) seconds"
            )
        }

        guard result.exitCode == 0 else {
            let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            logger.error("[app] app: container CLI resolution failed: version check exited \(result.exitCode)")
            throw ContainerRuntimeResolutionError.versionCommandFailed(
                path: path,
                reason: reason.isEmpty ? "Exited with code \(result.exitCode)" : reason
            )
        }

        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.stdoutTruncated, let version = Self.version(in: output) else {
            logger.error("[app] app: container CLI resolution failed: version format is invalid")
            throw ContainerRuntimeResolutionError.invalidVersion(path: path, output: output)
        }

        guard version >= .minimum else {
            logger.error("[app] app: container CLI resolution failed: version \(version) is below \(ContainerRuntimeVersion.minimum)")
            throw ContainerRuntimeResolutionError.unsupportedVersion(
                ContainerRuntimeUnsupportedVersion(
                    executableURL: URL(fileURLWithPath: path),
                    installedVersion: version,
                    minimumVersion: .minimum,
                    installationSource: installationSource,
                    alternateInstallations: alternateInstallations
                )
            )
        }

        logger.info("[app] app: resolved container CLI at \(path) (version \(version))")
        return ContainerRuntime(
            executableURL: URL(fileURLWithPath: path),
            version: version,
            installationSource: installationSource,
            alternateInstallations: alternateInstallations
        )
    }

    private static func detectInstallationSource(
        path: String,
        resolvedPath: String
    ) -> ContainerRuntimeInstallationSource {
        if path.hasPrefix("/opt/homebrew/")
            || path.hasPrefix("/usr/local/opt/container/")
            || resolvedPath.hasPrefix("/opt/homebrew/")
            || resolvedPath.contains("/Cellar/container/") {
            return .homebrew
        }

        if path == "/usr/local/bin/container" || resolvedPath == "/usr/local/bin/container" {
            return .installerPackage
        }

        return .unknown
    }

    static func version(in output: String) -> ContainerRuntimeVersion? {
        ContainerRuntimeVersion.parse(in: output)
    }
}
