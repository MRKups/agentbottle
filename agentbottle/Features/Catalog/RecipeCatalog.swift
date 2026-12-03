import AgentBottleContracts
import AgentBottleRecipes
import Foundation
import Observation
import OSLog

@MainActor @Observable
final class RecipeCatalog {
    private let localStore: LocalRecipeStore
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "RecipeCatalog")

    private(set) var recipes: [BuildRecipe]
    private(set) var isLoading: Bool
    private(set) var loadWarning: String?

    init(recipes: [BuildRecipe] = [], localStore: LocalRecipeStore = LocalRecipeStore()) {
        self.recipes = recipes
        self.localStore = localStore
        isLoading = recipes.isEmpty
    }

    func load() async {
        logger.info("[app] app: loading Catalog recipes")
        var loaded: [BuildRecipe] = []
        var warnings: [String] = []
        do {
            loaded = try await Self.loadBundledRecipes()
        } catch {
            logger.error("[app] app: could not load bundled recipes: \(error.localizedDescription)")
            warnings.append("Could not read the built-in recipes. Rebuild or reinstall agentBottle.")
        }
        guard !Task.isCancelled else { return }
        do {
            let report = try await localStore.loadReport()
            loaded += report.recipes
            if report.unreadableCount > 0 {
                warnings.append("Some local recipes could not be read. Check the Recipes folder in agentBottle’s Application Support folder.")
            }
        } catch {
            warnings.append(error.localizedDescription)
            if let recovery = error.recoverySuggestion { warnings.append(recovery) }
        }
        guard !Task.isCancelled else { return }
        recipes = loaded.sorted(by: Self.byName)
        loadWarning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
        isLoading = false
        logger.info("[app] app: loaded \(loaded.count) Catalog recipes")
    }

    func recipe(id: String) -> BuildRecipe? {
        recipes.first { $0.id == id }
    }

    func readScript(at url: URL) async throws(LocalRecipeStore.StoreError) -> String {
        try await localStore.readScript(at: url)
    }

    func add(_ draft: LocalRecipeDraft) async throws(LocalRecipeStore.StoreError) -> BuildRecipe {
        let recipe = try await localStore.add(draft)
        recipes = (recipes + [recipe]).sorted(by: Self.byName)
        return recipe
    }

    func remove(id: String) async throws(LocalRecipeStore.StoreError) {
        try await localStore.remove(id: id)
        recipes.removeAll { $0.id == id }
    }

    @concurrent
    private nonisolated static func loadBundledRecipes() async throws -> [BuildRecipe] {
        try BundledRecipes.load()
    }

    private static func byName(_ lhs: BuildRecipe, _ rhs: BuildRecipe) -> Bool {
        lhs.metadata.name.localizedCaseInsensitiveCompare(rhs.metadata.name) == .orderedAscending
    }
}
