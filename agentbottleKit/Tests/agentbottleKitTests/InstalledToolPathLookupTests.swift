import Foundation
import Testing
import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite struct InstalledToolPathLookupTests {
    @Test(arguments: ["example-tool", "example-tool; another command"])
    func resolvesFirstExecArgumentThroughFixedShellScript(executable: String) async throws {
        let recorder = CommandRecorder()
        let lookup = InstalledToolPathLookup { containerName, command in
            await recorder.record(containerName: containerName, command: command)
            return "  /usr/local/bin/example-tool\n"
        }
        let workspace = runningWorkspace()

        let path = try await lookup.path(for: workspace, template: try executableTemplate(arguments: [executable, "serve"]))
        let calls = await recorder.calls

        #expect(path == "/usr/local/bin/example-tool")
        #expect(calls.map(\.containerName) == [workspace.containerName])
        let command = try #require(calls.first?.command)
        try #require(command.count == 5)
        #expect(command.starts(with: ["/bin/bash", "-c"]))
        #expect(command[2].contains(#""$1""#))
        #expect(!command[2].contains(executable))
        #expect(command.last == executable)
    }

    @Test(arguments: [
        (" \n ", InstalledToolPathLookupError.emptyOutput),
        ("example-tool", .malformedOutput),
        ("/usr/local/bin/example-tool\n/usr/bin/example-tool", .malformedOutput),
    ])
    func rejectsInvalidOutput(output: String, expectedError: InstalledToolPathLookupError) async throws {
        let lookup = InstalledToolPathLookup { _, _ in output }

        await #expect(throws: expectedError) {
            try await lookup.path(for: runningWorkspace(), template: try executableTemplate(arguments: ["example-tool"]))
        }
    }

    @Test func wrapsExecutionFailure() async throws {
        let lookup = InstalledToolPathLookup { _, _ in
            throw PathLookupTestError.unavailable
        }

        await #expect(throws: InstalledToolPathLookupError.commandFailed(reason: "The command is unavailable.")) {
            try await lookup.path(for: runningWorkspace(), template: try executableTemplate(arguments: ["example-tool"]))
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

    private func executableTemplate(arguments: [String]) throws -> CapturedWorkspaceTemplate {
        guard let memory = MemoryQuantity(gigabytes: 1) else {
            throw TemplateFixtureError.invalidMemory
        }
        return CapturedWorkspaceTemplate(
            recipeID: "example-tool",
            imageReference: "example-tool:latest",
            build: RecipeBuild(script: ":\n"),
            launch: arguments,
            versionCommand: nil,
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

private enum PathLookupTestError: Error, LocalizedError {
    case unavailable

    var errorDescription: String? {
        "The command is unavailable."
    }
}
