import Foundation
import Testing
import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite struct InstalledToolVersionLookupTests {
    @Test func executesCapturedArgumentsAndTrimsVersionOutput() async throws {
        let recorder = CommandRecorder()
        let lookup = InstalledToolVersionLookup { containerName, command in
            await recorder.record(containerName: containerName, command: command)
            return "  1.2.3\n"
        }
        let workspace = runningWorkspace()

        let version = try await lookup.version(for: workspace, template: try versionedTemplate())
        let calls = await recorder.calls

        #expect(version == "1.2.3")
        #expect(calls == [.init(containerName: workspace.containerName, command: ["/opt/example", "version", "argument with spaces"])])
    }

    @Test(arguments: [
        (" \n ", InstalledToolVersionLookupError.emptyOutput),
        ("1.2.3\u{2028}extra", .malformedOutput),
        ("1.2.3\u{1B}[0m", .malformedOutput),
        (String(repeating: "é", count: 129), .malformedOutput),
    ])
    func rejectsInvalidVersionOutput(output: String, expectedError: InstalledToolVersionLookupError) async throws {
        let lookup = InstalledToolVersionLookup { _, _ in output }

        await #expect(throws: expectedError) {
            try await lookup.version(for: runningWorkspace(), template: try versionedTemplate())
        }
    }

    private func runningWorkspace() -> Workspace {
        Workspace(
            name: "Example",
            state: .running,
            recipeID: "example-tool",
            projectPath: URL(fileURLWithPath: "/tmp"),
            imageTag: "example-tool:latest",
            baseImage: "ubuntu:26.04"
        )
    }

    private func versionedTemplate() throws -> CapturedWorkspaceTemplate {
        guard let memory = MemoryQuantity(gigabytes: 1) else {
            throw TemplateFixtureError.invalidMemory
        }
        return CapturedWorkspaceTemplate(
            recipeID: "example-tool",
            imageReference: "example-tool:latest",
            build: RecipeBuild(script: ":\n"),
            launch: ["example-tool"],
            versionCommand: ["/opt/example", "version", "argument with spaces"],
            workspaceMountPoint: "/workspace",
            resources: WorkspaceResourceAllocation(cpus: 1, memory: memory)
        )
    }
}

private enum TemplateFixtureError: Error {
    case invalidMemory
}

private actor CommandRecorder {
    struct Call: Equatable, Sendable {
        let containerName: String
        let command: [String]
    }

    private(set) var calls: [Call] = []

    func record(containerName: String, command: [String]) {
        calls.append(Call(containerName: containerName, command: command))
    }
}
