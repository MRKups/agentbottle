import Foundation
import Testing
import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite struct WorkspaceKernelVersionLookupTests {
    @Test func stoppedWorkspaceObservationsDoNotInvokeTheRuntime() async throws {
        let workspace = makeWorkspace(state: .stopped)
        let memory = try #require(MemoryQuantity(gigabytes: 1))
        let template = CapturedWorkspaceTemplate(
            recipeID: workspace.recipeID,
            imageReference: workspace.imageTag,
            build: RecipeBuild(script: ":\n"),
            launch: ["example-tool"],
            versionCommand: ["example-tool", "--version"],
            workspaceMountPoint: "/workspace",
            resources: WorkspaceResourceAllocation(cpus: 1, memory: memory)
        )
        let runtime = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, arguments, _, _, _ in
                Issue.record("Unexpected runtime command: \(arguments)")
                return ProcessRunner.ProcessResult(stdout: "", stderr: "", exitCode: 1, terminationReason: .exit)
            }
        )
        let probe = ContainerGuestProbeAdapter(runtime: runtime)

        let observation = try await probe.observeRuntimeDetails(for: workspace, template: template)

        #expect(observation.kernel == .unavailable(.workspaceNotRunning))
        #expect(observation.executablePath == .unavailable(.workspaceNotRunning))
        #expect(observation.toolVersion == .unavailable(.workspaceNotRunning))
    }

    @Test(arguments: [
        (" \n", WorkspaceKernelVersionLookupError.emptyOutput),
        ("test kernel release", .malformedOutput),
        (String(repeating: "a", count: 65), .malformedOutput),
    ])
    func rejectsInvalidKernelReleaseOutput(output: String, expectedError: WorkspaceKernelVersionLookupError) async {
        let lookup = WorkspaceKernelVersionLookup { _, _ in output }

        await #expect(throws: expectedError) {
            try await lookup.version(for: makeWorkspace(state: .running))
        }
    }

    private func makeWorkspace(state: Workspace.WorkspaceState) -> Workspace {
        Workspace(
            name: "Example",
            state: state,
            recipeID: "example-tool",
            projectPath: URL(fileURLWithPath: "/tmp"),
            imageTag: "example-tool:latest",
            baseImage: "ubuntu:26.04"
        )
    }
}
