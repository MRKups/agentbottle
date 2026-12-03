import AgentBottleContracts
import Foundation
import OSLog

/// Probes control-plane liveness, daemon status, kernel configuration, and system startup.
public final class ContainerSystemAdapter: SystemRuntimePort, Sendable {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "ContainerSystemAdapter")
    private let cli: ContainerCLIAdapter

    public init(cli: ContainerCLIAdapter) {
        self.cli = cli
    }

    public var containerPath: String {
        cli.containerPath
    }

    public func updateContainerPath(_ path: String) {
        cli.updateContainerPath(path)
    }

    public var containerDataURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let url = appSupport.appendingPathComponent("com.apple.container")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    /// Checks whether the local CLI can list containers and agree with the control plane.
    /// This does not establish VM boot, guest readiness, or network availability.
    public func probeControlPlane(
        timeout: TimeInterval = 10,
        logging: ControlPlaneProbeLogging = .standard
    ) async throws -> ContainerControlPlaneProbe {
        try Task.checkCancellation()

        do {
            _ = try await cli.list(timeout: timeout, logging: logging)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ContainerControlPlaneProbeError.listFailed(reason: error.localizedDescription)
        }

        if logging == .standard {
            logger.info("[cli] app: container system version --format json")
        }
        let stdout: String
        do {
            let (output, stderr, exitCode) = try await cli.run(
                ["system", "version", "--format", "json"],
                timeout: timeout
            )
            guard exitCode == 0 else {
                let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw ContainerControlPlaneProbeError.systemVersionFailed(
                    reason: reason.isEmpty ? "Exited with code \(exitCode)" : reason
                )
            }
            stdout = output
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ContainerControlPlaneProbeError {
            throw error
        } catch {
            throw ContainerControlPlaneProbeError.systemVersionFailed(reason: error.localizedDescription)
        }

        let response: SystemVersionResponse
        do {
            response = try JSONDecoder().decode(SystemVersionResponse.self, from: Data(stdout.utf8))
        } catch {
            throw ContainerControlPlaneProbeError.invalidSystemVersionResponse(output: stdout)
        }

        guard let clientVersion = ContainerRuntimeVersion.parse(in: response.client.version),
              let serverVersion = ContainerRuntimeVersion.parse(in: response.server.version)
        else {
            throw ContainerControlPlaneProbeError.invalidSystemVersionResponse(output: stdout)
        }

        if logging == .standard {
            logger.info("[cli] app: container system version ok")
        }
        return ContainerControlPlaneProbe(clientVersion: clientVersion, serverVersion: serverVersion)
    }

    public func systemStatus(timeout: TimeInterval = 3) async throws -> ContainerSystemStatus {
        logger.info("[cli] app: container system status --format json")
        let (stdout, stderr, exitCode) = try await cli.run(
            ["system", "status", "--format", "json"],
            timeout: timeout
        )

        let response: SystemStatusResponse
        do {
            response = try JSONDecoder().decode(SystemStatusResponse.self, from: Data(stdout.utf8))
        } catch {
            logger.error("[cli] app: container system status failed: invalid JSON response: \(error.localizedDescription)")
            throw ContainerSystemStatusError.invalidResponse(output: stdout)
        }

        guard let state = ContainerSystemStatus.State(rawValue: response.status) else {
            logger.error("[cli] app: container system status failed: unknown status \(response.status)")
            throw ContainerSystemStatusError.invalidResponse(output: stdout)
        }

        if state == .running {
            guard exitCode == 0 else {
                let reason = ContainerCLIAdapter.failureDiagnostic(stderr: stderr, stdout: stdout, exitCode: exitCode)
                logger.error("[cli] app: container system status failed: \(reason)")
                throw ContainerSystemStatusError.commandFailed(reason: reason)
            }

            guard let appRoot = response.appRoot,
                  !appRoot.isEmpty,
                  appRoot.hasPrefix("/") else {
                logger.error("[cli] app: container system status failed: invalid app root")
                throw ContainerSystemStatusError.invalidResponse(output: stdout)
            }

            let status = ContainerSystemStatus(state: state, appRoot: URL(fileURLWithPath: appRoot, isDirectory: true))
            logger.info("[cli] app: container system status ok")
            return status
        }

        let status = ContainerSystemStatus(state: state, appRoot: nil)
        logger.info("[cli] app: container system status ok (\(state.rawValue))")
        return status
    }

    public func systemProperties(timeout: TimeInterval = 3) async throws -> ContainerSystemProperties {
        logger.info("[cli] app: container system property list --format json")
        let (stdout, stderr, exitCode) = try await cli.run(
            ["system", "property", "list", "--format", "json"],
            timeout: timeout
        )

        guard exitCode == 0 else {
            let reason = ContainerCLIAdapter.failureDiagnostic(stderr: stderr, stdout: stdout, exitCode: exitCode)
            logger.error("[cli] app: container system property list failed: \(reason)")
            throw ContainerSystemPropertiesError.commandFailed(reason: reason)
        }

        let response: SystemPropertiesResponse
        do {
            response = try JSONDecoder().decode(SystemPropertiesResponse.self, from: Data(stdout.utf8))
        } catch {
            logger.error("[cli] app: container system property list failed: invalid response")
            throw ContainerSystemPropertiesError.invalidResponse(output: stdout)
        }

        let binaryPath = response.kernel.binaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !binaryPath.isEmpty else {
            logger.error("[cli] app: container system property list failed: missing kernel binary path")
            throw ContainerSystemPropertiesError.invalidResponse(output: stdout)
        }

        logger.info("[cli] app: container system property list ok")
        return ContainerSystemProperties(kernelBinaryPath: binaryPath)
    }

    public func configureKernel() async throws {
        logger.info("[cli] app: container system kernel set --recommended --arch arm64 --force")
        let (_, stderr, exitCode) = try await cli.run(
            ["system", "kernel", "set", "--recommended", "--arch", "arm64", "--force"],
            timeout: 300
        )
        if exitCode != 0 {
            let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            logger.error("[cli] app: container system kernel set failed: \(reason)")
            throw Workspace.WorkspaceError.kernelNotConfigured(reason: reason)
        }
        logger.info("[cli] app: container system kernel set ok")
    }

    public func startSystem(timeout: TimeInterval = 120) async throws {
        logger.info("[cli] app: container system start --disable-kernel-install")
        let (stdout, stderr, exitCode) = try await cli.run(
            ["system", "start", "--disable-kernel-install"],
            timeout: timeout
        )
        guard exitCode == 0 else {
            let reason = ContainerCLIAdapter.failureDiagnostic(stderr: stderr, stdout: stdout, exitCode: exitCode)
            logger.error("[cli] app: container system start failed: \(reason)")
            throw Workspace.WorkspaceError.containerCommandFailed(
                command: "container system start",
                reason: reason
            )
        }
        logger.info("[cli] app: container system start ok")
    }
}

private struct SystemVersionResponse: Decodable {
    let client: Endpoint
    let server: Endpoint

    init(from decoder: any Decoder) throws {
        do {
            let keyedResponse = try KeyedResponse(from: decoder)
            client = keyedResponse.client
            server = keyedResponse.server
        } catch {
            // Fall back to Apple container CLI component-array output when object format is absent.
            let components = try [Component](from: decoder)
            guard let clientComponent = components.first(where: { $0.appName == "container" }),
                  let serverComponent = components.first(where: { $0.appName == "container-apiserver" }) else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing container CLI or API server version"
                ))
            }
            client = Endpoint(version: clientComponent.version)
            server = Endpoint(version: serverComponent.version)
        }
    }

    private struct KeyedResponse: Decodable {
        let client: Endpoint
        let server: Endpoint
    }

    private struct Component: Decodable {
        let appName: String
        let version: String
    }

    struct Endpoint: Decodable {
        let version: String
    }
}

private struct SystemStatusResponse: Decodable {
    let status: String
    let legacyAppRoot: String?
    let paths: Paths?

    var appRoot: String? {
        paths?.appRoot ?? legacyAppRoot
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case legacyAppRoot = "appRoot"
        case paths
    }

    struct Paths: Decodable {
        let appRoot: String?
    }
}

private struct SystemPropertiesResponse: Decodable {
    let kernel: Kernel

    struct Kernel: Decodable {
        let binaryPath: String
    }
}
