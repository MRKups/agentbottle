import AgentBottleContracts
import AgentBottleRecipes
import AppKit
import Observation

@MainActor @Observable
final class RecipeIconStore {
    private var images: [URL: NSImage] = [:]
    private var missingURLs: Set<URL> = []

    func image(for recipe: BuildRecipe) -> NSImage? {
        guard let url = BundledRecipes.iconURL(for: recipe) else { return nil }
        if let image = images[url] { return image }
        guard !missingURLs.contains(url) else { return nil }

        guard let image = NSImage(contentsOf: url) else {
            missingURLs.insert(url)
            return nil
        }
        images[url] = image
        return image
    }
}
