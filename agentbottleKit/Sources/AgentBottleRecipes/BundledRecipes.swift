import AgentBottleContracts
import Foundation

public enum BundledRecipes {
    public static func load() throws -> [BuildRecipe] {
        try tools.map { tool in
            guard let url = Bundle.module.url(forResource: tool.id, withExtension: "sh", subdirectory: "BuildRecipes") else {
                throw CocoaError(.fileNoSuchFile)
            }
            let script = try String(contentsOf: url, encoding: .utf8)
            let recipe = BuildRecipe(
                id: tool.id,
                metadata: tool.metadata,
                build: RecipeBuild(
                    script: script,
                    environment: tool.binPath.map { [.init(name: "PATH", value: "\($0):$PATH")] } ?? []
                ),
                launch: [tool.command],
                resources: .standard(memoryGB: tool.memoryGB),
                versionCommand: [tool.command, "--version"]
            )
            guard recipe.isValid else { throw CocoaError(.fileReadCorruptFile) }
            return recipe
        }
    }

    public static func iconURL(for recipe: BuildRecipe) -> URL? {
        guard !recipe.isLocal, let icon = recipe.metadata.icon else { return nil }
        return Bundle.module.url(forResource: "CatalogIcons", withExtension: nil)?
            .appendingPathComponent(recipe.id, isDirectory: true)
            .appendingPathComponent(icon)
    }

    private struct Tool {
        let id: String
        let command: String
        let binPath: String?
        let memoryGB: Int
        let metadata: RecipeMetadata

        init(
            _ id: String, _ name: String, _ command: String, _ summary: String,
            tint: String, project: String, source: String? = nil, docs: String,
            binPath: String? = nil, memoryGB: Int = 2, description: String? = nil
        ) {
            self.id = id
            self.command = command
            self.binPath = binPath
            self.memoryGB = memoryGB
            metadata = RecipeMetadata(
                name: name, summary: summary,
                description: description ?? "Runs \(name) in a persistent Linux Workspace.",
                icon: "\(id)-icon.png", iconTint: tint, projectURL: project, sourceRepoURL: source, docsURL: docs
            )
        }
    }

    private static let tools = [
        Tool("antigravity", "Antigravity CLI", "agy", "Google's terminal coding tool",
             tint: "#4285F4", project: "https://antigravity.google/product/antigravity-cli",
             source: "https://github.com/google-antigravity/antigravity-cli",
             docs: "https://antigravity.google/docs/overview?tab=cli", binPath: "/root/.local/bin"),
        Tool("claude-code", "Claude Code", "claude", "Anthropic's terminal coding agent",
             tint: "#D17340", project: "https://claude.com/product/claude-code",
             source: "https://github.com/anthropics/claude-code",
             docs: "https://code.claude.com/docs/en/overview", binPath: "/root/.local/bin", memoryGB: 4),
        Tool("codex", "Codex CLI", "codex", "OpenAI's terminal coding agent",
             tint: "#8398AA", project: "https://openai.com/codex/",
             source: "https://github.com/openai/codex", docs: "https://learn.chatgpt.com/docs/codex/cli",
             binPath: "/root/.local/bin"),
        Tool("cursor-cli", "Cursor CLI", "cursor-agent", "Legacy Cursor terminal agent",
             tint: "#7B848F", project: "https://grok.com/news/cursor-is-now-grok-build",
             docs: "https://grok.com/news/cursor-is-now-grok-build", binPath: "/root/.local/bin",
             description: "Installs the legacy cursor-agent command. Cursor's current CLI is called Grok Build and uses different setup instructions."),
        Tool("gemini-cli", "Gemini CLI", "gemini", "For enterprise accounts and paid API keys",
             tint: "#1A73E8", project: "https://geminicli.com/",
             source: "https://github.com/google-gemini/gemini-cli", docs: "https://geminicli.com/docs/",
             description: "Gemini CLI supports enterprise and Cloud users and paid API keys. For personal Google accounts, choose Antigravity CLI."),
        Tool("omp", "oh-my-pi", "omp", "Feature-rich terminal coding agent with TUI",
             tint: "#B66BC4", project: "https://omp.sh",
             source: "https://github.com/can1357/oh-my-pi", docs: "https://omp.sh/docs"),
        Tool("opencode", "OpenCode", "opencode", "Open-source terminal coding agent",
             tint: "#6F7C89", project: "https://opencode.ai",
             source: "https://github.com/anomalyco/opencode",
             docs: "https://opencode.ai/docs/", binPath: "/root/.opencode/bin"),
        Tool("pi", "Pi", "pi", "Open-source, extensible terminal coding agent",
             tint: "#8F96A8", project: "https://pi.dev",
             source: "https://github.com/earendil-works/pi", docs: "https://pi.dev/docs/latest"),
    ]
}
