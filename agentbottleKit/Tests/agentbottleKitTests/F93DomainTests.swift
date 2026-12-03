import Foundation
import Testing
@testable import AgentBottleContracts

@Suite struct F93DomainTests {
    @Test func memoryQuantityRejectsNonpositivePersistedValues() {
        let data = Data("{\"megabytes\":0}".utf8)

        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(MemoryQuantity.self, from: data)
        }
    }

    @Test func workspaceRetainsPolicyValidSubGigabyteMemory() throws {
        guard let hostMemory = MemoryQuantity(megabytes: 512),
              let selectedMemory = MemoryQuantity(megabytes: 512) else {
            Issue.record("Expected valid memory quantities")
            return
        }

        let plan = try WorkspaceCreationPolicy().resolve(
            recipe: makeRecipe(),
            hostCapacity: WorkspaceHostCapacity(cpus: 4, memory: hostMemory),
            request: WorkspaceCreationRequest(
                name: "Small workspace",
                projectPath: URL(fileURLWithPath: "/tmp/project"),
                memory: selectedMemory
            )
        )
        let workspace = plan.makeInitialWorkspace()

        #expect(workspace.memoryMB == 512)
        #expect(workspace.memoryGB == 1)
    }

    @Test(arguments: [
        (8 as Int?, 2_000 as Int?, 3, 1_536),
        (nil, nil, 2, 1_024),
    ])
    func policyResolvesResourcesAndCapturesRecipeBehavior(
        requestedCPUs: Int?, requestedMemoryMB: Int?, expectedCPUs: Int, expectedMemoryMB: Int
    ) throws {
        let recipe = makeRecipe()
        let hostMemory = try #require(MemoryQuantity(megabytes: 1_536))
        let selectedMemory = try requestedMemoryMB.map { try #require(MemoryQuantity(megabytes: $0)) }
        let requestID = UUID()
        let plan = try WorkspaceCreationPolicy().resolve(
            recipe: recipe,
            hostCapacity: WorkspaceHostCapacity(cpus: 3, memory: hostMemory),
            request: WorkspaceCreationRequest(
                id: requestID,
                name: "  Project Workspace  ",
                projectPath: URL(fileURLWithPath: "/tmp/project"),
                cpus: requestedCPUs,
                memory: selectedMemory
            )
        )

        #expect(plan.id == requestID)
        #expect(plan.name == "Project Workspace")
        #expect(plan.resources.cpus == expectedCPUs)
        #expect(plan.resources.memory.megabytes == expectedMemoryMB)
        #expect(plan.template.recipeID == "example-tool")
        #expect(plan.template.build.script == recipe.build.script)
        #expect(plan.template.imageReference == "agentbottle/example-tool:\(requestID.uuidString.lowercased())")
        #expect(plan.template.build.baseImage == "ubuntu:26.04")
        #expect(plan.template.build.environment.map(\.name) == ["PATH"])
        #expect(plan.template.build.environment.map(\.value) == ["/opt/example/bin:$PATH"])
        #expect(plan.template.launch == ["example-tool", "--safe-mode"])
        #expect(plan.template.toolCheck == RecipeToolCheck(executable: "example-tool", detectionCommand: "example-tool --version"))
        #expect(plan.template.versionCommand == ["example-tool", "--version"])
        #expect(plan.template.workspaceMountPoint == "/workspace")
        #expect(plan.template.resources == plan.resources)
    }

    @Test func policyGeneratesDistinctOwnedImagesForDifferentWorkspaceIDs() throws {
        guard let hostMemory = MemoryQuantity(gigabytes: 4) else {
            Issue.record("Expected a valid host memory quantity")
            return
        }
        let recipe = makeRecipe()
        let firstID = try #require(UUID(uuidString: "a1b2c3d4-0000-4000-8000-000000000001"))
        let secondID = try #require(UUID(uuidString: "a1b2c3d4-0000-4000-8000-000000000002"))
        let path = URL(fileURLWithPath: "/tmp/project")
        let first = try WorkspaceCreationPolicy().resolve(
            recipe: recipe,
            hostCapacity: WorkspaceHostCapacity(cpus: 8, memory: hostMemory),
            request: WorkspaceCreationRequest(id: firstID, name: "Project", projectPath: path)
        )
        let second = try WorkspaceCreationPolicy().resolve(
            recipe: recipe,
            hostCapacity: WorkspaceHostCapacity(cpus: 8, memory: hostMemory),
            request: WorkspaceCreationRequest(id: secondID, name: "Project", projectPath: path)
        )

        #expect(first.template.imageReference != second.template.imageReference)
        #expect(first.template.generatedImageReference(for: firstID) == first.template.imageReference)
        #expect(second.template.generatedImageReference(for: secondID) == second.template.imageReference)
        #expect(first.template.generatedImageReference(for: secondID) == nil)
    }

    @Test func policyRejectsHostCapacityBelowRecipeMinimum() throws {
        guard let hostMemory = MemoryQuantity(megabytes: 256) else {
            Issue.record("Expected a valid host memory quantity")
            return
        }

        #expect(throws: WorkspaceCreationPolicyError.insufficientMemoryCapacity(requiredMB: 512, availableMB: 256)) {
            _ = try WorkspaceCreationPolicy().resolve(
                recipe: makeRecipe(),
                hostCapacity: WorkspaceHostCapacity(cpus: 8, memory: hostMemory),
                request: WorkspaceCreationRequest(
                    name: "Project",
                    projectPath: URL(fileURLWithPath: "/tmp/project")
                )
            )
        }
    }

    private func makeRecipe() -> BuildRecipe {
        BuildRecipe(
            id: "example-tool",
            metadata: RecipeMetadata(name: "Example Tool", summary: "Example summary"),
            build: RecipeBuild(
                script: "install-example\n",
                environment: [.init(name: "PATH", value: "/opt/example/bin:$PATH")]
            ),
            launch: ["example-tool", "--safe-mode"],
            resources: RecipeResources(
                cpu: .init(default: 2, min: 1, max: 8),
                memory: .init(unit: .mb, default: 1_024, min: 512, max: 2_048)
            ),
            versionCommand: ["example-tool", "--version"],
            detectionCommand: "example-tool --version"
        )
    }
}
