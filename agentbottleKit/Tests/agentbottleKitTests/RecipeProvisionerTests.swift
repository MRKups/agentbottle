import AgentBottleContracts
import AgentBottleRecipes
import Foundation
import Testing

@Suite struct RecipeProvisionerTests {
    @Test func reportsMissingLaunchExecutableFromBuildOutput() {
        let output = """
            #9 0.013 agentBottle: launch executable not found: example-package
            #9 ERROR: process exited with code 1
            """
        let transcript = BuildTranscript(stdout: "", stderr: output, exitCode: 1, timedOut: false)
        #expect(transcript.failureError == .launchExecutableNotFound(executable: "example-package"))
        #expect(transcript.failureError.recoverySuggestion?.contains("not the package name") == true)
    }

    @Test func stagesScriptsAsDataInAnIsolatedContextAndRunsARefreshedBuild() async throws {
        let script = """
            #!/bin/bash
            echo 'FROM not-a-dockerfile'
            echo 'COPY /host /guest'
            """
        let template = try makeTemplate(build: RecipeBuild(
            script: script,
            environment: [.init(name: "PATH", value: "/root/.local/bin:$PATH")]
        ))
        try await confirmation("one image build per provisioning", expectedCount: 2) { didBuild in
            let builder = RecordingRecipeBuilder { input in
                didBuild()
                #expect(input.files == ["Dockerfile", "recipe.sh"])
                #expect(input.script == script)
                #expect(!input.dockerfile.contains("not-a-dockerfile"))
                #expect(input.dockerfile.contains("FROM ubuntu:26.04"))
                #expect(input.dockerfile.contains("ENV PATH=\"/root/.local/bin:$PATH\""))
                #expect(input.dockerfile.contains("COPY recipe.sh /tmp/agentbottle-recipe.sh"))
                #expect(input.dockerfile.contains("/bin/bash -e -o pipefail /tmp/agentbottle-recipe.sh"))
                let launchCheck = try #require(template.toolCheck).launchCheckArguments
                let checkLine = try #require(input.dockerfile.split(separator: "\n").first { $0.hasPrefix("RUN [") })
                let decodedCheck = try JSONDecoder().decode([String].self, from: Data(checkLine.dropFirst(4).utf8))
                #expect(decodedCheck == launchCheck)
                #expect(!input.dockerfile.contains("example-tool --version"))
                let packages = try #require(input.dockerfile.range(of: "RUN apt-get"))
                let argument = try #require(input.dockerfile.range(of: "ARG \(RecipeProvisioner.buildTokenArgument)"))
                #expect(packages.lowerBound < argument.lowerBound)
                #expect(input.imageReference == template.imageReference)
            }
            let provisioner = RecipeProvisioner(imageBuilder: builder)
            for _ in 0..<2 {
                let result = try await provisioner.provision(template: template, containerName: "agentbottle-12345678")
                #expect(result.succeeded)
            }
            let builds = await builder.builds
            #expect(Set(builds.compactMap { $0.arguments[RecipeProvisioner.buildTokenArgument] }).count == 2)
            for build in builds {
                #expect(!FileManager.default.fileExists(atPath: build.directory))
            }
        }
    }

    @Test func invalidTemplateNeverInvokesBuilder() async throws {
        let template = try makeTemplate(build: RecipeBuild(script: ":\n", baseImage: "elsewhere:latest"))
        await confirmation("no build for invalid template", expectedCount: 0) { didBuild in
            let builder = RecordingRecipeBuilder { _ in didBuild() }
            await #expect(throws: Workspace.WorkspaceError.self) {
                try await RecipeProvisioner(imageBuilder: builder)
                    .provision(template: template, containerName: "agentbottle-12345678")
            }
        }
    }

    private func makeTemplate(build: RecipeBuild) throws -> CapturedWorkspaceTemplate {
        let ram = try #require(MemoryQuantity(gigabytes: 2))
        return CapturedWorkspaceTemplate(
            recipeID: "example-tool",
            imageReference: CapturedWorkspaceTemplate.generatedImageReference(toolID: "example-tool", workspaceID: UUID()),
            build: build,
            launch: ["example-tool"],
            detectionCommand: "example-tool --version",
            versionCommand: nil,
            workspaceMountPoint: "/workspace",
            resources: WorkspaceResourceAllocation(cpus: 2, memory: ram)
        )
    }
}

private actor RecordingRecipeBuilder: ImageBuilderPort {
    struct Input: Sendable {
        let imageReference: String
        let directory: String
        let arguments: [String: String]
        let files: [String]
        let dockerfile: String
        let script: String
    }

    private let observe: @Sendable (Input) throws -> Void
    private(set) var builds: [Input] = []

    init(observe: @escaping @Sendable (Input) throws -> Void) {
        self.observe = observe
    }

    func build(
        tag: String,
        dockerfilePath: String,
        contextDir: String,
        buildArguments: [String: String],
        timeout: TimeInterval,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> BuildTranscript {
        let context = URL(fileURLWithPath: contextDir)
        let input = try Input(
            imageReference: tag,
            directory: contextDir,
            arguments: buildArguments,
            files: FileManager.default.contentsOfDirectory(atPath: contextDir).sorted(),
            dockerfile: String(contentsOfFile: dockerfilePath, encoding: .utf8),
            script: String(contentsOf: context.appendingPathComponent("recipe.sh"), encoding: .utf8)
        )
        builds.append(input)
        try observe(input)
        return BuildTranscript(stdout: "", stderr: "", exitCode: 0, timedOut: false, timeout: timeout)
    }

    func deleteGeneratedImage(reference: String) async throws -> ContainerImageDeleteResult { .deleted }
}
