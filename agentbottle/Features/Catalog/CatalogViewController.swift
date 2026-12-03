import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class CatalogViewController: ObservingViewController {
    private let recipeCatalog: RecipeCatalog
    private let recipeIconStore: RecipeIconStore
    private let onSelectRecipe: @MainActor (String) -> Void
    private let showsUnavailableRecipe: Bool

    private let pageScrollView = PageScrollView()

    init(
        recipeCatalog: RecipeCatalog,
        recipeIconStore: RecipeIconStore,
        showsUnavailableRecipe: Bool = false,
        onSelectRecipe: @escaping @MainActor (String) -> Void
    ) {
        self.recipeCatalog = recipeCatalog
        self.recipeIconStore = recipeIconStore
        self.onSelectRecipe = onSelectRecipe
        self.showsUnavailableRecipe = showsUnavailableRecipe
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        view = pageScrollView
    }

    override func renderObservedState() {
        if showsUnavailableRecipe {
            pageScrollView.setHeader(PageTitleView(title: "Catalog"))
            let emptyView = EmptyStateView(
                symbolName: "exclamationmark.triangle",
                title: "Recipe unavailable",
                description: "This recipe is no longer in the Catalog. Go back to choose another recipe."
            )
            pageScrollView.setContentViews([emptyView])
            pageScrollView.setFooter(nil)
            return
        }

        pageScrollView.setHeader(
            PageTitleView(
                title: "Catalog",
                subtitle: "Pick a tool to run in a persistent Workspace. Tools can read and change the project folder you share and connect to the network."
            )
        )
        if recipeCatalog.isLoading {
            pageScrollView.setContentViews([AppKitControls.bodyLabel("Loading recipes…", color: .secondaryLabelColor)])
            return
        }

        var content: [NSView] = []
        if let warning = recipeCatalog.loadWarning {
            content.append(AppKitControls.footnoteLabel(warning))
        }
        let recipes = recipeCatalog.recipes
        if recipes.isEmpty {
            content.append(EmptyStateView(
                symbolName: "brain", title: "No recipes available",
                description: "Add a local recipe to create a Workspace."
            ))
        } else {
            let cards = recipes.map { recipe in
                CatalogRecipeCardView(
                    recipe: recipe,
                    icon: recipeIconStore.image(for: recipe),
                    onSelect: { [onSelectRecipe] in
                        onSelectRecipe(recipe.id)
                    }
                )
            }
            let grid = TwoColumnCardGridView()
            grid.setCards(cards)
            content.append(grid)
        }
        pageScrollView.setContentViews(content)
        pageScrollView.setFooter(CatalogFooterView())
    }
}

@MainActor
private final class CatalogFooterView: NSView {
    private static let copy = "agentBottle prepares isolated local environments for third-party coding tools. These tools are developed and made available by their respective providers and maintainers. They are not part of agentBottle and remain subject to their own licenses, terms, pricing, and support policies. Tool names and trademarks belong to their respective owners. agentBottle is independent and not endorsed by the tool providers."

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }

    private func setupViews() {
        let label = AppKitControls.footnoteLabel(Self.copy)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
        ])
    }
}
