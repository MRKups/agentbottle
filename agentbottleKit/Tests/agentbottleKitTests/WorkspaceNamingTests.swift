import Foundation
import Testing
@testable import AgentBottleContracts

@Suite struct WorkspaceNamingTests {
    @Test func normalizesNamesWithinTheUTF8ByteLimit() {
        let boundary = String(repeating: "é", count: 32)
        let examples: [(input: String, expected: String?)] = [
            ("My Project", "My Project"),
            ("\n Client Portal \t", "Client Portal"),
            ("", nil),
            (" \n ", nil),
            (boundary, boundary),
            (boundary + "a", nil),
        ]
        for (name, expected) in examples {
            #expect(Workspace.normalizedWorkspaceName(name) == expected)
            #expect(Workspace.isValidName(name) == (expected != nil))
        }
    }

    @Test func containerNameUsesTheWorkspaceIDAndSurvivesARename() throws {
        let id = try #require(UUID(uuidString: "12345678-0000-0000-0000-000000000000"))
        var workspace = Workspace(
            id: id,
            name: "test",
            state: .stopped,
            recipeID: "opencode",
            projectPath: URL(fileURLWithPath: "/tmp/test"),
            imageTag: "opencode:1.0.0",
            baseImage: "ubuntu:26.04"
        )
        #expect(workspace.containerName == "agentbottle-12345678")
        workspace.name = "Project renamed"
        #expect(workspace.containerName == "agentbottle-12345678")
    }
}
