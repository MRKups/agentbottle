import AgentBottleContracts
import AgentBottleRecipes
import Foundation
import Testing

@Suite struct BundledRecipesTests {
    @Test func allEightToolsHaveInstallScriptsLaunchCommandsAndIcons() throws {
        let commands = [
            "antigravity": "agy", "claude-code": "claude", "codex": "codex", "cursor-cli": "cursor-agent",
            "gemini-cli": "gemini", "omp": "omp", "opencode": "opencode", "pi": "pi",
        ]
        let recipes = try BundledRecipes.load()
        #expect(recipes.map(\.id).sorted() == commands.keys.sorted())
        for recipe in recipes {
            let command = try #require(commands[recipe.id])
            #expect(recipe.isValid)
            #expect(recipe.launch == [command])
            #expect(recipe.versionCommand == [command, "--version"])
            #expect(recipe.build.script.hasPrefix("#!/bin/bash\n"))
            let icon = try #require(BundledRecipes.iconURL(for: recipe))
            #expect(FileManager.default.fileExists(atPath: icon.path))
        }
    }

    @Test func bundledInstallersRetainRequiredPathsAndResourceDefaults() throws {
        let recipes = try BundledRecipes.load()
        let claude = try #require(recipes.first { $0.id == "claude-code" })
        #expect(claude.resources.memory.defaultMemory?.megabytes == 4_096)
        #expect(claude.build.environment == [.init(name: "PATH", value: "/root/.local/bin:$PATH")])
        let opencode = try #require(recipes.first { $0.id == "opencode" })
        #expect(opencode.build.environment == [.init(name: "PATH", value: "/root/.opencode/bin:$PATH")])
        let gemini = try #require(recipes.first { $0.id == "gemini-cli" })
        #expect(gemini.build.script.contains("npm install -g @google/gemini-cli"))
        let pi = try #require(recipes.first { $0.id == "pi" })
        #expect(pi.build.script.contains("setup_24.x"))
        #expect(pi.build.script.contains("npm install -g --ignore-scripts @earendil-works/pi-coding-agent"))
    }
}
