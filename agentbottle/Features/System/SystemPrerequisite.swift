import Foundation
import Observation
import AgentBottleContracts

enum PrerequisiteStatus: Equatable {
    case checking
    case met
    case warning(SystemPrerequisiteDiagnostic)
    case failed(SystemPrerequisiteDiagnostic)

    var isBlocking: Bool {
        if case .failed = self { return true }
        return false
    }

    var isMet: Bool {
        if case .met = self { return true }
        return false
    }

    var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }
}

/// The only diagnostics permitted in UI-bound prerequisite state.
/// Raw runtime output remains at the CLI logging boundary.
enum SystemPrerequisiteDiagnostic: Equatable {
    case runtimeNotFound
    case runtimeUnsupported
    case runtimeUnavailable
    case serviceUnavailable
    case serviceStartFailed
    case serviceVersionUnavailable
    case serviceVersionMismatch
    case kernelWaitingForService
    case kernelWaitingForVersionVerification
    case kernelWaitingForVersionMatch
    case kernelConfigurationRequired
    case kernelUnavailable
    case kernelInstallationFailed

    var message: String {
        switch self {
        case .runtimeNotFound:
            "Not found"
        case .runtimeUnsupported:
            "Update required"
        case .runtimeUnavailable:
            "Unavailable"
        case .serviceUnavailable:
            "Not responding"
        case .serviceStartFailed:
            "Start failed"
        case .serviceVersionUnavailable:
            "Version unavailable"
        case .serviceVersionMismatch:
            "Version mismatch"
        case .kernelWaitingForService:
            "Waiting for service"
        case .kernelWaitingForVersionVerification:
            "Waiting for version check"
        case .kernelWaitingForVersionMatch:
            "Waiting for matching service"
        case .kernelConfigurationRequired:
            "Not configured"
        case .kernelUnavailable:
            "Unavailable"
        case .kernelInstallationFailed:
            "Install failed"
        }
    }
}

enum RuntimeUpdateCheckState: Equatable {
    case idle
    case checking
    case upToDate(ContainerRuntimeReleaseInfo)
    case updateAvailable(ContainerRuntimeReleaseInfo)
    case unavailable
}

@MainActor
@Observable
final class PrerequisiteState {
    var containerRuntime: PrerequisiteStatus = .checking
    var containerService: PrerequisiteStatus = .checking
    var linuxKernel: PrerequisiteStatus = .checking
    var kernelLocation: URL?
    var runtimePath: String?
    var runtimeVersion: ContainerRuntimeVersion?
    var runtimeInstallationSource: ContainerRuntimeInstallationSource?
    var unsupportedRuntime: ContainerRuntimeUnsupportedVersion?
    var alternateRuntimePaths: [String] = []
    var serviceVersionSkew: ContainerControlPlaneProbe?
    var lastCheckedAt: Date?
    var isStartingService = false
    var isConfiguringKernel = false
    var isCheckingRecommendedKernel = false
    var isCheckingRuntimeUpdate = false
    var runtimeUpdateState: RuntimeUpdateCheckState = .idle
    var containerDataURL: URL?
    var isPerformingSystemOperation = false
    var completedCheckID: UUID?

    var allMet: Bool {
        let checks: [PrerequisiteStatus] = [containerRuntime, containerService, linuxKernel]
        return checks.allSatisfy(\.isMet)
    }

    var controlPlaneReady: Bool {
        containerRuntime.isMet && containerService.isMet
    }

    var canInstallDefaultKernel: Bool {
        linuxKernel == .failed(.kernelConfigurationRequired) || linuxKernel == .failed(.kernelInstallationFailed)
    }

    var isChecking: Bool {
        isCheckingRecommendedKernel || [containerRuntime, containerService, linuxKernel].contains(where: \.isChecking)
    }
}
