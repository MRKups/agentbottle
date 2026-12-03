import Foundation
import Testing
@testable import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite struct KernelConfigurationRequirementTests {
    @Test func classifierDistinguishesTheKernelDiagnosticFromUnrelatedFailures() {
        let diagnostic = "Error: DEFAULT KERNEL NOT CONFIGURED FOR ARCHITECTURE arm64"

        #expect(
            KernelConfigurationRequirementClassifier.error(for: diagnostic)
                == .kernelConfigurationRequired(reason: diagnostic)
        )
        #expect(KernelConfigurationRequirementClassifier.error(for: "container daemon is not running") == nil)
    }

    @Test func createPreservesMountAndMemoryAndClassifiesKernelFailure() async throws {
        let diagnostic = "default kernel not configured for architecture arm64"
        let memory = try #require(MemoryQuantity(megabytes: 1_536))
        let id = UUID()
        let name = "\(AppConstants.containerNamePrefix)\(id.uuidString.prefix(8))"
        let folder = URL.temporaryDirectory.appending(path: "Project with spaces \(UUID())")
        await confirmation("Runs one persistent create command") { ranCreate in
            let runtime: any ContainerRuntimePort = ContainerService(
                containerPath: "/tmp/container",
                processExecutor: ProcessExecutor { _, arguments, _, _, _ in
                    ranCreate()
                    let labelPrefix = "\(AppConstants.containerInstanceLabel)="
                    let label = arguments.first(where: { $0.hasPrefix(labelPrefix) }) ?? ""
                    let instance = String(label.dropFirst(labelPrefix.count))
                    #expect(UUID(uuidString: instance) != nil)
                    #expect(arguments == [
                        "create", "-d",
                        "-v", "\(folder.path):/projects/example",
                        "--name", name,
                        "--label", "\(AppConstants.workspaceIDLabel)=\(id.uuidString.lowercased())",
                        "--label", "\(labelPrefix)\(instance)",
                        "--env", "AGENTBOTTLE_INSTANCE_ID=\(instance)",
                        "--cpus", "2",
                        "--memory", "1536M",
                        "example:latest",
                        "sleep", "infinity",
                    ])
                    return ProcessRunner.ProcessResult(
                        stdout: diagnostic,
                        stderr: "",
                        exitCode: 1,
                        terminationReason: .exit
                    )
                }
            )

            await #expect(throws: Workspace.WorkspaceError.kernelConfigurationRequired(reason: diagnostic)) {
                try await runtime.create(
                    name: name,
                    workspaceID: id,
                    projectPath: folder.path,
                    mountPoint: "/projects/example",
                    cpus: 2,
                    memory: memory,
                    image: "example:latest"
                )
            }
        }
    }

    @Test func startClassifiesKernelDiagnosticFromStdoutWhenStderrIsEmpty() async throws {
        let diagnostic = "default kernel not configured for architecture arm64"
        let service = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                ProcessRunner.ProcessResult(
                    stdout: diagnostic,
                    stderr: "",
                    exitCode: 1,
                    terminationReason: .exit
                )
            }
        )

        await #expect(throws: Workspace.WorkspaceError.kernelConfigurationRequired(reason: diagnostic)) {
            try await service.start(name: "agentbottle-12345678")
        }
    }

    @Test(arguments: ["", "builder failed"])
    func buildTranscriptClassifiesKernelDiagnosticFromStdout(stderr: String) {
        let diagnostic = "default kernel not configured for architecture arm64"
        let transcript = BuildTranscript(
            stdout: diagnostic,
            stderr: stderr,
            exitCode: 1,
            timedOut: false
        )

        let expectedReason = stderr.isEmpty ? diagnostic : "\(stderr)\n\(diagnostic)"
        #expect(transcript.failureError == .kernelConfigurationRequired(reason: expectedReason))
    }

    @Test func kernelConfigurationRequirementRoundTripsAndProvidesRecovery() throws {
        let error = Workspace.WorkspaceError.kernelConfigurationRequired(reason: "default kernel not configured for architecture arm64")
        let decoded = try JSONDecoder().decode(Workspace.WorkspaceError.self, from: JSONEncoder().encode(error))

        #expect(decoded == error)
        #expect(decoded.failureReason != nil)
        #expect(decoded.recoverySuggestion?.contains("container system kernel set") == true)
    }
}
