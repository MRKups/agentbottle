import AgentBottleContracts
import Foundation
import OSLog

public final class SystemServiceChecker: SystemServiceCheckingPort, Sendable {
    public typealias DefaultKernelInspector = @Sendable (URL) -> DefaultKernelProbe

    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "SystemServiceChecker")
    private let systemRuntime: any SystemRuntimePort
    private let retryDelay: RetryDelay
    private let defaultKernelInspector: DefaultKernelInspector

    public init(
        systemRuntime: any SystemRuntimePort,
        retryDelay: RetryDelay = .live,
        defaultKernelInspector: DefaultKernelInspector? = nil
    ) {
        self.systemRuntime = systemRuntime
        self.retryDelay = retryDelay
        self.defaultKernelInspector = defaultKernelInspector ?? Self.inspectDefaultKernel
    }

    public convenience init(
        containerService: ContainerService,
        retryDelay: RetryDelay = .live,
        defaultKernelInspector: DefaultKernelInspector? = nil
    ) {
        self.init(
            systemRuntime: containerService,
            retryDelay: retryDelay,
            defaultKernelInspector: defaultKernelInspector
        )
    }

    /// Probes the CLI control plane only. A successful result does not prove VM,
    /// guest, or network readiness.
    public func probeControlPlane(
        logging: ControlPlaneProbeLogging = .standard
    ) async throws -> ContainerControlPlaneProbe {
        try await systemRuntime.probeControlPlane(timeout: 3, logging: logging)
    }

    public func updateContainerPath(_ path: String) {
        systemRuntime.updateContainerPath(path)
    }

    public var containerDataURL: URL? {
        systemRuntime.containerDataURL
    }

    public func configureKernel() async throws {
        logger.info("[app] app: configuring Linux kernel for arm64")
        try await systemRuntime.configureKernel()
        logger.info("[app] app: kernel configured")
    }

    public func probeDefaultKernel() async throws -> DefaultKernelProbe {
        logger.info("[app] app: checking default Linux kernel")

        let status: ContainerSystemStatus
        do {
            status = try await systemRuntime.systemStatus(timeout: 3)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let result = DefaultKernelProbe.unavailable(
                diagnostic: "Could not verify the Linux kernel: \(error.localizedDescription)"
            )
            logger.warning("[app] app: default Linux kernel could not be verified")
            return result
        }

        guard status.state == .running, let appRoot = status.appRoot else {
            let result = DefaultKernelProbe.unavailable(
                diagnostic: "The container service is not running, so its Linux kernel could not be checked."
            )
            logger.warning("[app] app: default Linux kernel could not be checked because the service is not running")
            return result
        }

        let result = defaultKernelInspector(appRoot)
        switch result {
        case .configured(let location):
            logger.info("[app] app: default Linux kernel configured at \(location.path)")
        case .configurationRequired:
            logger.warning("[app] app: default Linux kernel requires setup")
        case .unavailable:
            logger.warning("[app] app: default Linux kernel could not be verified")
        }
        return result
    }

    public func probeRecommendedKernel() async throws -> RecommendedKernelProbe {
        logger.info("[app] app: checking configured Linux kernel recommendation")

        let status: ContainerSystemStatus
        do {
            status = try await systemRuntime.systemStatus(timeout: 3)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning("[app] app: configured Linux kernel recommendation could not be checked")
            return .unavailable
        }

        guard status.state == .running, let appRoot = status.appRoot else {
            logger.warning("[app] app: configured Linux kernel recommendation could not be checked because the service is not running")
            return .unavailable
        }

        let defaultKernel = defaultKernelInspector(appRoot)
        guard case .configured(let location) = defaultKernel else {
            logger.warning("[app] app: configured Linux kernel recommendation could not be compared")
            return .unavailable
        }

        let properties: ContainerSystemProperties
        do {
            properties = try await systemRuntime.systemProperties(timeout: 3)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning("[app] app: configured Linux kernel recommendation could not be read")
            return .unavailable
        }

        let recommendedName = URL(fileURLWithPath: properties.kernelBinaryPath).lastPathComponent
        guard !recommendedName.isEmpty else {
            logger.warning("[app] app: configured Linux kernel recommendation was invalid")
            return .unavailable
        }

        if location.lastPathComponent == recommendedName {
            logger.info("[app] app: selected Linux kernel matches the configured recommendation")
            return .matches
        }

        logger.info("[app] app: selected Linux kernel differs from the configured recommendation")
        return .different
    }

    public func startService() async throws {
        let containerPath = systemRuntime.containerPath

        guard FileManager.default.isExecutableFile(atPath: containerPath) else {
            logger.error("[app] app: daemon start failed: CLI not found at \(containerPath)")
                throw Workspace.WorkspaceError.cliNotFound
        }

        logger.info("[app] app: starting container system daemon")
        try await systemRuntime.startSystem()

        for attempt in 1...15 {
            try Task.checkCancellation()
            do {
                let probe = try await probeControlPlane()
                if !probe.hasVersionSkew {
                    logger.info("[app] app: container control plane ready (~\((attempt - 1) * 2)s)")
                    return
                }
                logger.warning("[app] app: container control plane version skew (client \(probe.clientVersion), server \(probe.serverVersion))")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.debug("[app] app: container control plane not ready (attempt \(attempt)/15): \(error.localizedDescription)")
            }

            if attempt < 15 {
                try await retryDelay.sleep(for: 2)
            }
        }

        logger.error("[app] app: daemon start failed: control plane not ready within 30s")
        throw Workspace.WorkspaceError.containerCommandFailed(
            command: "container system start",
            reason: "Service started but its control plane did not become ready within 30 seconds"
        )
    }

    public static func inspectDefaultKernel(at appRoot: URL) -> DefaultKernelProbe {
        let fileManager = FileManager.default
        let selector = appRoot
            .appendingPathComponent("kernels", isDirectory: true)
            .appendingPathComponent("default.kernel-arm64")

        let target: String
        do {
            target = try fileManager.destinationOfSymbolicLink(atPath: selector.path)
        } catch {
            if Self.isMissingFileError(error) {
                return .configurationRequired(
                    diagnostic: "The default Linux kernel is not configured for Apple Silicon."
                )
            }
            return .unavailable(
                diagnostic: "Could not inspect the Linux kernel selector: \(error.localizedDescription)"
            )
        }

        let targetURL: URL
        if target.hasPrefix("/") {
            targetURL = URL(fileURLWithPath: target)
        } else {
            targetURL = selector.deletingLastPathComponent().appendingPathComponent(target)
        }
        let location = targetURL.resolvingSymlinksInPath()

        do {
            let attributes = try fileManager.attributesOfItem(atPath: location.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  fileManager.isReadableFile(atPath: location.path),
                  let size = attributes[.size] as? NSNumber,
                  size.int64Value > 0 else {
                return .unavailable(
                    diagnostic: "The default Linux kernel selector does not point to a usable kernel file."
                )
            }
            return .configured(location: location)
        } catch {
            if Self.isMissingFileError(error) {
                return .configurationRequired(
                    diagnostic: "The default Linux kernel selector does not point to an installed kernel."
                )
            }
            return .unavailable(
                diagnostic: "Could not inspect the Linux kernel file: \(error.localizedDescription)"
            )
        }
    }

    private static func isMissingFileError(_ error: Error) -> Bool {
        let code = (error as NSError).code
        return code == NSFileNoSuchFileError || code == NSFileReadNoSuchFileError
    }
}
