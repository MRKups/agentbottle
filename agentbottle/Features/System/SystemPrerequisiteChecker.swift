import AgentBottleContracts
import AgentBottleCore
import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class SystemPrerequisiteChecker {
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "SystemPrerequisiteChecker")
    private let validator: SystemRuntimeValidator
    private let systemChecker: any SystemServiceCheckingPort
    private let releaseChecker: any RuntimeReleaseCheckingPort
    private var baselineGeneration = 0
    private var isLivenessPollInFlight = false
    private var lastLiveness: SystemRuntimeLiveness?

    let state = PrerequisiteState()

    init(
        runtimeResolver: any RuntimeResolvingPort,
        systemChecker: any SystemServiceCheckingPort,
        releaseChecker: any RuntimeReleaseCheckingPort
    ) {
        validator = SystemRuntimeValidator(
            runtimeResolver: runtimeResolver,
            systemChecker: systemChecker
        )
        self.systemChecker = systemChecker
        self.releaseChecker = releaseChecker
        state.containerDataURL = systemChecker.containerDataURL
    }

    /// Runs the full read-only validation requested at startup, after repair, or by the user.
    func checkAll() async {
        guard beginSystemOperation() else { return }
        defer { endSystemOperation() }

        logger.info("[app] app: checking container runtime, control plane, and Linux kernel")
        await validateBaseline()
    }

    func startService() async {
        guard state.containerRuntime.isMet, beginSystemOperation() else { return }
        defer { endSystemOperation() }

        logger.info("[app] app: starting container service")
        state.isStartingService = true
        defer { state.isStartingService = false }
        do {
            try await systemChecker.startService()
            logger.info("[app] app: container service started")
            await validateBaseline()
        } catch is CancellationError {
            logger.info("[app] app: container service start cancelled")
        } catch {
            logger.error("[app] app: container service start failed: \(error.localizedDescription)")
            // The command can fail after the daemon has already registered.
            await validateBaseline()
            if !Task.isCancelled, state.containerService == .failed(.serviceUnavailable) {
                state.containerService = .failed(.serviceStartFailed)
            }
        }
    }

    func configureKernel() async {
        guard state.canInstallDefaultKernel else { return }
        _ = await runKernelConfiguration(isUpdate: false)
    }

    func updateKernel() async -> Bool {
        guard state.linuxKernel.isMet else { return false }
        return await runKernelConfiguration(isUpdate: true)
    }

    func checkRecommendedKernel() async -> RecommendedKernelProbe? {
        guard beginSystemOperation() else { return nil }
        defer { endSystemOperation() }

        logger.info("[action] app: checking Linux kernel")
        state.isCheckingRecommendedKernel = true
        defer { state.isCheckingRecommendedKernel = false }

        do {
            let result = try await systemChecker.probeRecommendedKernel()
            logger.info("[action] app: checked Linux kernel")
            return result
        } catch is CancellationError {
            logger.info("[action] app: checking Linux kernel cancelled")
            return nil
        } catch {
            logger.error("[action] app: checking Linux kernel failed: \(error.localizedDescription)")
            return .unavailable
        }
    }

    func checkRuntimeUpdate() async {
        guard let installedVersion = state.runtimeVersion, !state.isCheckingRuntimeUpdate else { return }

        logger.info("[action] app: checking for container runtime update")
        state.isCheckingRuntimeUpdate = true
        state.runtimeUpdateState = .checking
        defer { state.isCheckingRuntimeUpdate = false }

        let result = await releaseChecker.checkForUpdate(installedVersion: installedVersion)
        if Task.isCancelled {
            state.runtimeUpdateState = .idle
            logger.info("[action] app: checking for container runtime update cancelled")
            return
        }

        guard state.runtimeVersion == installedVersion else {
            logger.info("[action] app: discarded container runtime update result after runtime change")
            return
        }

        switch result {
        case .upToDate(let info):
            state.runtimeUpdateState = .upToDate(info)
            logger.info("[action] app: checked for container runtime update")
        case .updateAvailable(let info):
            state.runtimeUpdateState = .updateAvailable(info)
            logger.info("[action] app: checked for container runtime update")
        case .unavailable:
            state.runtimeUpdateState = .unavailable
            logger.error("[action] app: checking for container runtime update failed")
        }
    }

    func recordKernelRequirement(_ error: Workspace.WorkspaceError) {
        guard case .kernelConfigurationRequired(let diagnostic) = error else { return }
        state.linuxKernel = .failed(.kernelConfigurationRequired)
        state.kernelLocation = nil
        logger.error("[app] app: Linux kernel configuration required: \(diagnostic)")
    }

    /// Confirms whether a failed Workspace command reflects a global runtime loss.
    func runtimeBecameUnavailable(after error: Workspace.WorkspaceError) async -> Bool {
        guard isRuntimeCommandFailure(error) else { return false }

        let liveness: SystemRuntimeLiveness
        do {
            liveness = try await validator.validateLiveness()
        } catch is CancellationError {
            return false
        } catch {
            return false
        }

        switch liveness {
        case .ready:
            return false
        case .unavailable(let failure):
            applyControlPlaneFailure(failure)
            return true
        case .versionMismatch(let probe):
            applyVersionMismatch(probe)
            return true
        }
    }

    /// Admits a runtime-dependent Workspace action using a current control-plane probe.
    func requireLiveRuntime(requiresKernel: Bool = true) async throws {
        guard state.containerRuntime.isMet else {
            throw WorkspaceLifecyclePreflightError.runtimeNotReady
        }

        let liveness: SystemRuntimeLiveness
        do {
            liveness = try await validator.validateLiveness()
        } catch is CancellationError {
            throw CancellationError()
        }

        switch liveness {
        case .ready:
            if needsBaselineAfterLivenessRecovery {
                await checkAll()
            }
            try Task.checkCancellation()
            guard requiresKernel else { return }
            guard state.allMet else {
                throw WorkspaceLifecyclePreflightError.runtimeNotReady
            }
        case .unavailable(let failure):
            applyControlPlaneFailure(failure)
            throw WorkspaceLifecyclePreflightError.runtimeNotReady
        case .versionMismatch(let probe):
            applyVersionMismatch(probe)
            throw WorkspaceLifecyclePreflightError.runtimeNotReady
        }
    }

    /// Runs one low-cost control-plane check without disturbing a healthy presentation state.
    func pollLiveness() async {
        guard state.containerRuntime.isMet, !state.isPerformingSystemOperation, !isLivenessPollInFlight else { return }
        isLivenessPollInFlight = true
        let generation = baselineGeneration
        defer { isLivenessPollInFlight = false }

        let liveness: SystemRuntimeLiveness
        do {
            liveness = try await validator.validateLiveness(logging: .silent)
        } catch is CancellationError {
            return
        } catch {
            return
        }

        // A full validation that began while this probe was suspended owns the newer report.
        guard generation == baselineGeneration, !state.isPerformingSystemOperation else { return }
        guard liveness != lastLiveness else { return }
        lastLiveness = liveness

        switch liveness {
        case .ready:
            if needsBaselineAfterLivenessRecovery {
                logger.info("[app] app: container control-plane health recovered")
                await checkAll()
            }
        case .unavailable(let failure):
            logger.error("[app] app: container control-plane health changed: unavailable")
            applyControlPlaneFailure(failure)
        case .versionMismatch(let probe):
            logger.error("[app] app: container control-plane health changed: version mismatch")
            applyVersionMismatch(probe)
        }
    }

    private func runKernelConfiguration(isUpdate: Bool) async -> Bool {
        guard beginSystemOperation() else { return false }
        defer { endSystemOperation() }

        let action = isUpdate ? "updating" : "configuring"
        let completion = isUpdate ? "updated" : "configured"
        logger.info("[action] app: \(action) Linux kernel")
        state.isConfiguringKernel = true
        defer { state.isConfiguringKernel = false }
        do {
            try await systemChecker.configureKernel()
            await validateBaseline()
            let didConfigure = state.linuxKernel.isMet
            if didConfigure {
                logger.info("[action] app: Linux kernel \(completion)")
            } else {
                logger.error("[action] app: \(action) Linux kernel failed: configured kernel could not be verified")
            }
            return didConfigure
        } catch is CancellationError {
            logger.info("[action] app: \(action) Linux kernel cancelled")
            return false
        } catch {
            if isUpdate {
                await validateBaseline()
            } else {
                state.linuxKernel = .failed(.kernelInstallationFailed)
                state.kernelLocation = nil
            }
            logger.error("[action] app: \(action) Linux kernel failed: \(error.localizedDescription)")
            return false
        }
    }

    private func validateBaseline() async {
        baselineGeneration += 1
        state.containerDataURL = systemChecker.containerDataURL
        do {
            let report = try await validator.validateBaseline()
            state.containerDataURL = systemChecker.containerDataURL
            apply(report)
            state.completedCheckID = UUID()
            if report.isReady {
                logger.info("[app] app: checked container runtime, control plane, and Linux kernel")
            } else {
                logger.error("[app] app: container runtime check failed")
            }
        } catch is CancellationError {
            logger.info("[app] app: container runtime check cancelled")
        } catch {
            lastLiveness = nil
            state.containerRuntime = .warning(.runtimeUnavailable)
            state.containerService = .warning(.runtimeUnavailable)
            state.linuxKernel = .warning(.runtimeUnavailable)
            state.runtimePath = nil
            state.runtimeVersion = nil
            state.runtimeInstallationSource = nil
            state.unsupportedRuntime = nil
            state.alternateRuntimePaths = []
            state.runtimeUpdateState = .idle
            state.kernelLocation = nil
            state.lastCheckedAt = Date()
            state.completedCheckID = UUID()
            logger.error("[app] app: container runtime check failed: \(error.localizedDescription)")
        }
    }

    private func apply(_ report: SystemRuntimeBaselineReport) {
        lastLiveness = liveness(for: report.controlPlane)
        state.lastCheckedAt = Date()
        state.serviceVersionSkew = nil

        switch report.runtime {
        case .ready(let runtime):
            if state.runtimeVersion != runtime.version {
                state.runtimeUpdateState = .idle
            }
            state.containerRuntime = .met
            state.unsupportedRuntime = nil
            state.runtimePath = runtime.executableURL.path
            state.runtimeVersion = runtime.version
            state.runtimeInstallationSource = runtime.installationSource
            state.alternateRuntimePaths = runtime.alternateInstallations.map(\.path)
        case .unavailable(let failure):
            switch failure {
            case .notFound:
                state.containerRuntime = .failed(.runtimeNotFound)
                state.unsupportedRuntime = nil
                state.runtimePath = nil
                state.runtimeVersion = nil
                state.runtimeInstallationSource = nil
                state.alternateRuntimePaths = []
                state.runtimeUpdateState = .idle
            case .unsupported(let details):
                if state.runtimeVersion != details.installedVersion {
                    state.runtimeUpdateState = .idle
                }
                state.containerRuntime = .failed(.runtimeUnsupported)
                state.unsupportedRuntime = details
                state.runtimePath = details.executableURL.path
                state.runtimeVersion = details.installedVersion
                state.runtimeInstallationSource = details.installationSource
                state.alternateRuntimePaths = details.alternateInstallations.map(\.path)
            case .unavailable:
                state.containerRuntime = .warning(.runtimeUnavailable)
                state.unsupportedRuntime = nil
                state.runtimePath = nil
                state.runtimeVersion = nil
                state.runtimeInstallationSource = nil
                state.alternateRuntimePaths = []
                state.runtimeUpdateState = .idle
            }
            state.containerService = .warning(.runtimeUnavailable)
            state.linuxKernel = .warning(.runtimeUnavailable)
            state.kernelLocation = nil
            return
        }

        switch report.controlPlane {
        case .notChecked:
            state.containerService = .warning(.runtimeUnavailable)
            state.linuxKernel = .warning(.runtimeUnavailable)
            state.kernelLocation = nil
        case .ready:
            state.containerService = .met
            applyKernel(report.kernel)
        case .unavailable(let failure):
            applyControlPlaneFailure(failure)
        case .versionMismatch(let probe):
            applyVersionMismatch(probe)
        }
    }

    private func liveness(
        for controlPlane: SystemRuntimeBaselineReport.ControlPlaneStatus
    ) -> SystemRuntimeLiveness? {
        switch controlPlane {
        case .notChecked:
            return nil
        case .ready:
            return .ready
        case .unavailable(let failure):
            return .unavailable(failure)
        case .versionMismatch(let probe):
            return .versionMismatch(probe)
        }
    }

    private func applyKernel(_ status: SystemRuntimeBaselineReport.KernelStatus) {
        switch status {
        case .notChecked:
            state.linuxKernel = .warning(.kernelUnavailable)
            state.kernelLocation = nil
        case .configured(let location):
            state.linuxKernel = .met
            state.kernelLocation = location
        case .configurationRequired:
            state.linuxKernel = .failed(.kernelConfigurationRequired)
            state.kernelLocation = nil
        case .unavailable:
            state.linuxKernel = .failed(.kernelUnavailable)
            state.kernelLocation = nil
        }
    }

    private func applyControlPlaneFailure(_ failure: SystemRuntimeControlPlaneFailure) {
        switch failure {
        case .unavailable:
            state.containerService = .failed(.serviceUnavailable)
            state.linuxKernel = .warning(.kernelWaitingForService)
        case .versionUnavailable:
            state.containerService = .warning(.serviceVersionUnavailable)
            state.linuxKernel = .warning(.kernelWaitingForVersionVerification)
        }
        state.serviceVersionSkew = nil
        state.kernelLocation = nil
    }

    private func applyVersionMismatch(_ probe: ContainerControlPlaneProbe) {
        state.containerService = .failed(.serviceVersionMismatch)
        state.serviceVersionSkew = probe
        state.linuxKernel = .warning(.kernelWaitingForVersionMatch)
        state.kernelLocation = nil
    }

    private var needsBaselineAfterLivenessRecovery: Bool {
        switch state.containerService {
        case .failed(.serviceUnavailable), .failed(.serviceStartFailed),
             .failed(.serviceVersionMismatch), .warning(.serviceVersionUnavailable):
            return true
        default:
            return false
        }
    }

    private func isRuntimeCommandFailure(_ error: Workspace.WorkspaceError) -> Bool {
        switch error {
        case .containerCreateFailed,
             .containerStartFailed,
             .containerStopFailed,
             .containerDeleteFailed,
             .imageCleanupFailed,
             .containerCommandFailed:
            return true
        case .cliNotFound,
             .readinessTimedOut,
             .agentInstallationFailed,
             .launchExecutableNotFound,
             .containerOwnershipUnverified,
             .kernelNotConfigured,
             .kernelConfigurationRequired,
             .invalidWorkspaceName,
             .invalidStateTransition,
             .toolNotReady:
            return false
        }
    }

    private func beginSystemOperation() -> Bool {
        guard !state.isPerformingSystemOperation else { return false }
        state.isPerformingSystemOperation = true
        return true
    }

    private func endSystemOperation() {
        state.isPerformingSystemOperation = false
    }
}
