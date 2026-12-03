import AgentBottleContracts
import Foundation

/// Probes a running guest container for Linux kernel release, tool path, and tool version.
public struct ContainerGuestProbeAdapter: GuestProbePort, Sendable {
    private let kernelLookup: WorkspaceKernelVersionLookup
    private let pathLookup: InstalledToolPathLookup
    private let versionLookup: InstalledToolVersionLookup

    public init(runtime: any ContainerRuntimePort) {
        self.kernelLookup = WorkspaceKernelVersionLookup(containerService: runtime)
        self.pathLookup = InstalledToolPathLookup(containerService: runtime)
        self.versionLookup = InstalledToolVersionLookup(containerService: runtime)
    }

    public func observeRuntimeDetails(
        for workspace: Workspace,
        template: CapturedWorkspaceTemplate
    ) async throws -> WorkspaceRuntimeDetailsObservation {
        let kernel: WorkspaceRuntimeDetailsObservation.Kernel
        do {
            kernel = .available(try await kernelLookup.version(for: workspace))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as WorkspaceKernelVersionLookupError {
            kernel = .unavailable(error)
        } catch {
            kernel = .unavailable(.commandFailed(reason: error.localizedDescription))
        }

        try Task.checkCancellation()
        let executablePath: WorkspaceRuntimeDetailsObservation.ExecutablePath
        do {
            executablePath = .available(try await pathLookup.path(for: workspace, template: template))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as InstalledToolPathLookupError {
            executablePath = .unavailable(error)
        } catch {
            executablePath = .unavailable(.commandFailed(reason: error.localizedDescription))
        }

        try Task.checkCancellation()
        let toolVersion: WorkspaceRuntimeDetailsObservation.ToolVersion
        if template.versionCommand == nil {
            toolVersion = .notReported
        } else {
            do {
                toolVersion = .available(try await versionLookup.version(for: workspace, template: template))
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as InstalledToolVersionLookupError {
                toolVersion = .unavailable(error)
            } catch {
                toolVersion = .unavailable(.commandFailed(reason: error.localizedDescription))
            }
        }

        try Task.checkCancellation()
        return WorkspaceRuntimeDetailsObservation(
            kernel: kernel,
            executablePath: executablePath,
            toolVersion: toolVersion
        )
    }
}
