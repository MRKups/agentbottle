import Foundation
import Testing
import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite struct ContainerBuildArgumentsTests {
    @Test func generatedImageDeletionDoesNotMistakeMissingServiceForMissingImage() async throws {
        let service = ContainerService(
            containerPath: "/tmp/container",
            processExecutor: ProcessExecutor { _, _, _, _, _ in
                ProcessRunner.ProcessResult(
                    stdout: "",
                    stderr: "image service not found",
                    exitCode: 1,
                    terminationReason: .exit
                )
            }
        )

        await #expect(throws: Workspace.WorkspaceError.imageCleanupFailed(reason: "image service not found")) {
            try await service.deleteGeneratedImage(
                reference: "agentbottle/example-tool:00000000-0000-4000-8000-000000000000"
            )
        }
    }
}
