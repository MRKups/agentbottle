import AgentBottleContracts
import AgentBottleRecipes
import Foundation
import Testing

@Suite struct LocalRecipeStoreTests {
    @Test func importingOnlyReadsAndRemovingTheSavedCopyKeepsWorkspaceSettings() async throws {
        let folder = try makeTemporaryRecipeFolder()
        defer { removeTemporaryRecipeFolder(folder) }
        let storageURL = folder.appendingPathComponent("Recipes")
        let store = LocalRecipeStore(directory: storageURL)
        #expect(try await store.load().isEmpty)
        let scriptURL = folder.appendingPathComponent("my-agent.sh")
        let marker = folder.appendingPathComponent("import-must-not-run")
        let script = "#!/bin/bash\n: > '\(marker.path)'\n"
        let windowsScript = "\u{FEFF}" + script.replacingOccurrences(of: "\n", with: "\r\n")
        try windowsScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        let imported = try await store.readScript(at: scriptURL)
        #expect(imported == script)
        #expect(try await store.load().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        try ":\n".write(to: scriptURL, atomically: true, encoding: .utf8)
        let recipe = try await store.add(.init(name: " My Agent ", executable: "/usr/local/bin/my-agent", script: imported))
        #expect(recipe.isLocal)
        #expect(recipe.metadata.name == "My Agent")
        #expect(recipe.launch == ["/usr/local/bin/my-agent"])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        let memory = try #require(MemoryQuantity(gigabytes: 4))
        let plan = try WorkspaceCreationPolicy().resolve(
            recipe: recipe,
            hostCapacity: .init(cpus: 4, memory: memory),
            request: .init(name: "Local Workspace", projectPath: folder)
        )
        #expect(plan.template.build.script == script)
        #expect(plan.template.toolCheck == RecipeToolCheck(executable: "/usr/local/bin/my-agent"))

        let reopenedStore = LocalRecipeStore(directory: storageURL)
        #expect(try await reopenedStore.load() == [recipe])
        try await reopenedStore.remove(id: recipe.id)
        #expect(try await store.load().isEmpty)
        #expect(FileManager.default.fileExists(atPath: scriptURL.path))
        #expect(plan.template.isValid(for: plan.makeInitialWorkspace()))
    }

    @Test func savesEditedTextWithoutAnImportFile() async throws {
        let folder = try makeTemporaryRecipeFolder()
        defer { removeTemporaryRecipeFolder(folder) }
        let store = LocalRecipeStore(directory: folder)
        let script = "#!/bin/bash\n# My install steps\n:\n"
        let draft = LocalRecipeDraft(
            name: "My Tool", executable: "my-tool",
            script: script.replacingOccurrences(of: "\n", with: "\r\n"),
            detectionCommand: "  my-tool --version  "
        )
        let recipe = try await store.add(draft)
        #expect(recipe.build.script == script)
        #expect(recipe.detectionCommand == "my-tool --version")
        #expect(try await LocalRecipeStore(directory: folder).load() == [recipe])
    }

    @Test func keepsAValidRecipeVisibleAlongsideAnUnreadableRecord() async throws {
        let folder = try makeTemporaryRecipeFolder()
        defer { removeTemporaryRecipeFolder(folder) }
        let store = LocalRecipeStore(directory: folder)
        let valid = try await store.add(.init(name: "Example", executable: "tool", script: ":\n"))
        let bad = folder.appendingPathComponent("local-\(UUID().uuidString.lowercased()).json")
        try Data("invalid JSON".utf8).write(to: bad)

        let report = try await store.loadReport()
        #expect(report.recipes == [valid])
        #expect(report.unreadableCount == 1)
    }

    @Test func rejectsInvalidScriptFilesBeforeTheyReachTheEditor() async throws {
        let folder = try makeTemporaryRecipeFolder()
        defer { removeTemporaryRecipeFolder(folder) }
        let store = LocalRecipeStore(directory: folder.appendingPathComponent("Recipes"))
        let source = folder.appendingPathComponent("example.sh")
        try Data([0xFF, 0x61]).write(to: source)
        await #expect(throws: LocalRecipeStore.StoreError.invalidScriptFile) {
            try await store.readScript(at: source)
        }
        try Data(repeating: 0x61, count: RecipeBuild.maximumScriptBytes + 1).write(to: source)
        await #expect(throws: LocalRecipeStore.StoreError.invalidScriptFile) {
            try await store.readScript(at: source)
        }
        try " \n".write(to: source, atomically: true, encoding: .utf8)
        await #expect(throws: LocalRecipeStore.StoreError.invalidScriptFile) {
            try await store.readScript(at: source)
        }
        let link = folder.appendingPathComponent("alias.sh")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        try ":".write(to: source, atomically: true, encoding: .utf8)
        await #expect(throws: LocalRecipeStore.StoreError.invalidScriptFile) {
            try await store.readScript(at: link)
        }
        #expect(try await store.load().isEmpty)
    }

    @Test func rejectsInvalidDraftsAndLeavesTheStoreUnchanged() async throws {
        let folder = try makeTemporaryRecipeFolder()
        defer { removeTemporaryRecipeFolder(folder) }
        let store = LocalRecipeStore(directory: folder)
        await #expect(throws: LocalRecipeStore.StoreError.invalidName) {
            try await store.add(.init(name: " ", executable: "my-agent", script: ":\n"))
        }
        await #expect(throws: LocalRecipeStore.StoreError.invalidExecutable) {
            try await store.add(.init(name: "Example", executable: "my-agent --help", script: ":\n"))
        }
        await #expect(throws: LocalRecipeStore.StoreError.invalidScript) {
            try await store.add(.init(name: "Example", executable: "my-agent", script: " \n"))
        }
        await #expect(throws: LocalRecipeStore.StoreError.invalidDetectionCommand) {
            try await store.add(.init(name: "Example", executable: "my-agent", script: ":\n", detectionCommand: "one\ntwo"))
        }
        await #expect(throws: LocalRecipeStore.StoreError.couldNotRemove) {
            try await store.remove(id: "../example.sh")
        }
        #expect(try await store.load().isEmpty)
    }

    private func makeTemporaryRecipeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recipe-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func removeTemporaryRecipeFolder(_ folder: URL) {
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            Issue.record("Could not remove the recipe test folder: \(error.localizedDescription)")
        }
    }
}
