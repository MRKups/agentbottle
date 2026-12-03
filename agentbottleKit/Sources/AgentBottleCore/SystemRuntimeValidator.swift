import AgentBottleContracts
import Foundation
import OSLog

/// Framework-independent validation of the local container runtime.
public struct SystemRuntimeValidator: Sendable {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "SystemRuntimeValidator")
    private let runtimeResolver: any RuntimeResolvingPort
    private let systemChecker: any SystemServiceCheckingPort

    public init(
        runtimeResolver: any RuntimeResolvingPort,
        systemChecker: any SystemServiceCheckingPort
    ) {
        self.runtimeResolver = runtimeResolver
        self.systemChecker = systemChecker
    }

    /// Verifies the runtime executable, control plane, and configured ARM64 kernel.
    public func validateBaseline() async throws -> SystemRuntimeBaselineReport {
        logger.info("[app] app: validating container runtime baseline")

        let runtime: ContainerRuntime
        do {
            runtime = try await runtimeResolver.resolve(timeout: 3)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let report = SystemRuntimeBaselineReport(
                runtime: .unavailable(Self.runtimeFailure(for: error)),
                controlPlane: .notChecked,
                kernel: .notChecked
            )
            logger.error("[app] app: container runtime baseline validation failed")
            return report
        }

        systemChecker.updateContainerPath(runtime.executableURL.path)

        let controlPlane: ContainerControlPlaneProbe
        do {
            controlPlane = try await systemChecker.probeControlPlane()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let report = SystemRuntimeBaselineReport(
                runtime: .ready(runtime),
                controlPlane: .unavailable(Self.controlPlaneFailure(for: error)),
                kernel: .notChecked
            )
            logger.error("[app] app: container runtime baseline validation failed")
            return report
        }

        if controlPlane.hasVersionSkew {
            let report = SystemRuntimeBaselineReport(
                runtime: .ready(runtime),
                controlPlane: .versionMismatch(controlPlane),
                kernel: .notChecked
            )
            logger.error("[app] app: container runtime baseline validation failed")
            return report
        }
        if controlPlane.clientVersion < .minimum {
            return SystemRuntimeBaselineReport(
                runtime: .unavailable(.unsupported(ContainerRuntimeUnsupportedVersion(
                    executableURL: runtime.executableURL,
                    installedVersion: controlPlane.clientVersion,
                    minimumVersion: .minimum,
                    installationSource: runtime.installationSource,
                    alternateInstallations: runtime.alternateInstallations
                ))),
                controlPlane: .notChecked,
                kernel: .notChecked
            )
        }

        let kernel: SystemRuntimeBaselineReport.KernelStatus
        do {
            switch try await systemChecker.probeDefaultKernel() {
            case .configured(let location):
                kernel = .configured(location)
            case .configurationRequired:
                kernel = .configurationRequired
            case .unavailable:
                kernel = .unavailable
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            kernel = .unavailable
        }

        let report = SystemRuntimeBaselineReport(
            runtime: .ready(runtime),
            controlPlane: .ready(controlPlane),
            kernel: kernel
        )
        if report.isReady {
            logger.info("[app] app: container runtime baseline validated")
        } else {
            logger.error("[app] app: container runtime baseline validation failed")
        }
        return report
    }

    /// Verifies only that the local CLI can reach a compatible control plane.
    public func validateLiveness(
        logging: ControlPlaneProbeLogging = .standard
    ) async throws -> SystemRuntimeLiveness {
        if logging == .standard {
            logger.info("[app] app: validating container control-plane liveness")
        }
        do {
            let controlPlane = try await systemChecker.probeControlPlane(logging: logging)
            if controlPlane.hasVersionSkew {
                if logging == .standard {
                    logger.error("[app] app: container control-plane liveness failed")
                }
                return .versionMismatch(controlPlane)
            }
            guard controlPlane.clientVersion >= .minimum else {
                return .unavailable(.versionUnavailable)
            }
            if logging == .standard {
                logger.info("[app] app: container control plane is live")
            }
            return .ready
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if logging == .standard {
                logger.error("[app] app: container control-plane liveness failed")
            }
            return .unavailable(Self.controlPlaneFailure(for: error))
        }
    }

    private static func runtimeFailure(for error: Error) -> SystemRuntimeBaselineReport.RuntimeFailure {
        guard let error = error as? ContainerRuntimeResolutionError else {
            return .unavailable
        }

        switch error {
        case .notFound:
            return .notFound
        case .unsupportedVersion(let details):
            return .unsupported(details)
        case .versionCommandFailed, .invalidVersion:
            return .unavailable
        }
    }

    private static func controlPlaneFailure(for error: Error) -> SystemRuntimeControlPlaneFailure {
        guard let error = error as? ContainerControlPlaneProbeError else {
            return .unavailable
        }

        switch error {
        case .listFailed:
            return .unavailable
        case .systemVersionFailed, .invalidSystemVersionResponse:
            return .versionUnavailable
        }
    }
}
