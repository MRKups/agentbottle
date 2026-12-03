import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class MainWindowToolbarController: NSObject, NSToolbarDelegate {
    enum ToolbarID {
        static let toolbar = NSToolbar.Identifier("AgentBottleMainToolbar")
        static let navigationBack = NSToolbarItem.Identifier("NavigationBack")
        static let newWorkspace = NSToolbarItem.Identifier("NewWorkspace")
        static let workspaceActivity = NSToolbarItem.Identifier("WorkspaceActivity")
        static let workspaceAgent = NSToolbarItem.Identifier("WorkspaceAgent")
        static let workspaceShell = NSToolbarItem.Identifier("WorkspaceShell")
        static let workspaceMore = NSToolbarItem.Identifier("WorkspaceMore")
        static let addRecipe = NSToolbarItem.Identifier("AddRecipe")
        static let importScript = NSToolbarItem.Identifier("ImportRecipeScript")
        static let saveRecipe = NSToolbarItem.Identifier("SaveRecipe")
        static let removeRecipe = NSToolbarItem.Identifier("RemoveRecipe")
        static let createWorkspace = NSToolbarItem.Identifier("CreateWorkspace")
        static let runSystemCheck = NSToolbarItem.Identifier("RunSystemCheck")
        static let checkKernel = NSToolbarItem.Identifier("CheckKernel")
    }

    enum ToolbarLayoutKind: Equatable {
        case none
        case backOnly
        case workspaces
        case workspaceDetailTransitional
        case workspaceDetailActions
        case catalog
        case recipeEditor
        case recipeDetail(isLocal: Bool)
        case system
    }

    enum RecipeAction {
        case add, importScript, save, remove
    }

    let toolbar = NSToolbar(identifier: ToolbarID.toolbar)

    private var currentToolbarKind: ToolbarLayoutKind = .none
    private var toolbarItems: [NSToolbarItem.Identifier: NSToolbarItem] = [:]

    private let onBack: @MainActor () -> Void
    private let onNewWorkspace: @MainActor () -> Void
    private let onLaunchAgent: @MainActor () -> Void
    private let onLaunchShell: @MainActor () -> Void
    private let onSubmitAction: @MainActor (WorkspaceAction) -> Void
    private let onRequestDelete: @MainActor (UUID) -> Void
    private let onRecipeAction: @MainActor (RecipeAction) -> Void
    private let onCreateWorkspace: @MainActor () -> Void
    private let onRunSystemCheck: @MainActor () -> Void
    private let onCheckKernel: @MainActor () -> Void

    init(
        onBack: @escaping @MainActor () -> Void,
        onNewWorkspace: @escaping @MainActor () -> Void,
        onLaunchAgent: @escaping @MainActor () -> Void,
        onLaunchShell: @escaping @MainActor () -> Void,
        onSubmitAction: @escaping @MainActor (WorkspaceAction) -> Void,
        onRequestDelete: @escaping @MainActor (UUID) -> Void,
        onRecipeAction: @escaping @MainActor (RecipeAction) -> Void,
        onCreateWorkspace: @escaping @MainActor () -> Void,
        onRunSystemCheck: @escaping @MainActor () -> Void,
        onCheckKernel: @escaping @MainActor () -> Void
    ) {
        self.onBack = onBack
        self.onNewWorkspace = onNewWorkspace
        self.onLaunchAgent = onLaunchAgent
        self.onLaunchShell = onLaunchShell
        self.onSubmitAction = onSubmitAction
        self.onRequestDelete = onRequestDelete
        self.onRecipeAction = onRecipeAction
        self.onCreateWorkspace = onCreateWorkspace
        self.onRunSystemCheck = onRunSystemCheck
        self.onCheckKernel = onCheckKernel
        super.init()

        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.delegate = self
    }

    var currentIdentifiers: [NSToolbarItem.Identifier] {
        identifiers(for: currentToolbarKind)
    }

    func item(for identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        toolbarItems[identifier]
    }

    func applyLayout(_ kind: ToolbarLayoutKind) {
        guard currentToolbarKind != kind else { return }
        currentToolbarKind = kind

        let desired = identifiers(for: kind)
        while !toolbar.items.isEmpty {
            toolbar.removeItem(at: toolbar.items.count - 1)
        }
        for (index, identifier) in desired.enumerated() {
            toolbar.insertItem(withItemIdentifier: identifier, at: index)
        }
    }

    func sync(
        route: Route,
        isShowingSplitShell: Bool,
        workspace: Workspace?,
        isOperationActive: Bool,
        recipe: BuildRecipe? = nil,
        isCatalogBusy: Bool = false,
        acceptsNewActions: Bool,
        prerequisiteState: PrerequisiteState
    ) {
        let kind = desiredLayoutKind(
            route: route,
            isShowingSplitShell: isShowingSplitShell,
            workspace: workspace,
            recipe: recipe
        )
        applyLayout(kind)

        guard isShowingSplitShell else { return }
        let canModifyCatalog = acceptsNewActions && !isCatalogBusy
        if kind != .none, let backItem = toolbarItems[ToolbarID.navigationBack] {
            let title = "Back to \(route.sidebarSelection.displayTitle)"
            backItem.toolTip = title
            backItem.label = title
        }

        switch route {
        case .workspaceDetail:
            guard let workspace else { return }
            let canLaunchSession = acceptsNewActions && !isOperationActive
                && (workspace.state == .running || workspace.state == .stopped)

            toolbarItems[ToolbarID.workspaceAgent]?.isEnabled = canLaunchSession
            toolbarItems[ToolbarID.workspaceShell]?.isEnabled = canLaunchSession
                || (acceptsNewActions && !isOperationActive && workspace.hasRunningContainer)
            if let moreItem = toolbarItems[ToolbarID.workspaceMore] as? NSMenuToolbarItem {
                moreItem.menu = WorkspaceActionMenuBuilder.makeMenu(
                    for: workspace,
                    isOperationActive: isOperationActive,
                    onSubmit: onSubmitAction,
                    onOpenDetails: nil,
                    onRequestDelete: { [onRequestDelete] in
                        onRequestDelete(workspace.id)
                    }
                )
            }

        case .catalog:
            toolbarItems[ToolbarID.addRecipe]?.isEnabled = canModifyCatalog

        case .recipeEditor:
            toolbarItems[ToolbarID.importScript]?.isEnabled = canModifyCatalog
            toolbarItems[ToolbarID.saveRecipe]?.isEnabled = canModifyCatalog

        case .recipeDetail:
            toolbarItems[ToolbarID.removeRecipe]?.isEnabled = canModifyCatalog
            toolbarItems[ToolbarID.createWorkspace]?.isEnabled = canModifyCatalog

        case .system:
            toolbarItems[ToolbarID.runSystemCheck]?.isEnabled = !prerequisiteState.isPerformingSystemOperation
            toolbarItems[ToolbarID.checkKernel]?.isEnabled = !prerequisiteState.isPerformingSystemOperation && prerequisiteState.allMet

        case .workspaces, .terminals, .settings:
            break
        }
    }

    func desiredLayoutKind(
        route: Route,
        isShowingSplitShell: Bool,
        workspace: Workspace?,
        recipe: BuildRecipe?
    ) -> ToolbarLayoutKind {
        guard isShowingSplitShell else { return .none }

        switch route {
        case .workspaces:
            return .workspaces
        case .workspaceDetail:
            guard let workspace else {
                return .backOnly
            }
            if workspace.state.isTransitional || workspace.state == .installing {
                return .workspaceDetailTransitional
            }
            return .workspaceDetailActions
        case .terminals, .settings:
            return .none
        case .catalog:
            return .catalog
        case .recipeEditor:
            return .recipeEditor
        case .recipeDetail:
            return recipe.map { .recipeDetail(isLocal: $0.isLocal) } ?? .backOnly
        case .system:
            return .system
        }
    }

    func identifiers(for kind: ToolbarLayoutKind) -> [NSToolbarItem.Identifier] {
        switch kind {
        case .none:
            []
        case .backOnly:
            [ToolbarID.navigationBack, .flexibleSpace]
        case .workspaces:
            [.flexibleSpace, ToolbarID.newWorkspace]
        case .workspaceDetailTransitional:
            [ToolbarID.navigationBack, .flexibleSpace, ToolbarID.workspaceActivity, ToolbarID.workspaceShell, ToolbarID.workspaceMore]
        case .workspaceDetailActions:
            [ToolbarID.navigationBack, .flexibleSpace, ToolbarID.workspaceAgent, ToolbarID.workspaceShell, ToolbarID.workspaceMore]
        case .catalog:
            [.flexibleSpace, ToolbarID.addRecipe]
        case .recipeEditor:
            [ToolbarID.navigationBack, .flexibleSpace, ToolbarID.importScript, ToolbarID.saveRecipe]
        case .recipeDetail(let isLocal):
            isLocal
                ? [ToolbarID.navigationBack, .flexibleSpace, ToolbarID.removeRecipe, ToolbarID.createWorkspace]
                : [ToolbarID.navigationBack, .flexibleSpace, ToolbarID.createWorkspace]
        case .system:
            [.flexibleSpace, ToolbarID.runSystemCheck, ToolbarID.checkKernel]
        }
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        identifiers(for: currentToolbarKind)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .flexibleSpace,
            ToolbarID.navigationBack,
            ToolbarID.newWorkspace,
            ToolbarID.workspaceActivity,
            ToolbarID.workspaceAgent,
            ToolbarID.workspaceShell,
            ToolbarID.workspaceMore,
            ToolbarID.addRecipe,
            ToolbarID.importScript,
            ToolbarID.saveRecipe,
            ToolbarID.removeRecipe,
            ToolbarID.createWorkspace,
            ToolbarID.runSystemCheck,
            ToolbarID.checkKernel,
        ]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        if let existing = toolbarItems[itemIdentifier] {
            return existing
        }

        let item: NSToolbarItem
        switch itemIdentifier {
        case ToolbarID.navigationBack:
            let back = NSToolbarItem(itemIdentifier: itemIdentifier)
            back.isNavigational = true
            back.isBordered = true
            back.autovalidates = false
            back.label = "Back"
            back.paletteLabel = "Back"
            back.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")
            back.target = self
            back.action = #selector(handleBack(_:))
            item = back

        case ToolbarID.newWorkspace:
            item = makeActionToolbarItem(
                identifier: itemIdentifier,
                title: "New Workspace",
                symbolName: "plus",
                action: #selector(handleNewWorkspace(_:))
            )

        case ToolbarID.workspaceActivity:
            let activity = NSToolbarItem(itemIdentifier: itemIdentifier)
            activity.isBordered = false
            activity.autovalidates = false
            activity.label = "Activity"
            activity.paletteLabel = "Activity"
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            activity.view = spinner
            item = activity

        case ToolbarID.workspaceAgent:
            let buttonItem = makeActionToolbarItem(
                identifier: itemIdentifier,
                title: "Agent",
                symbolName: "play.fill",
                action: #selector(handleAgent(_:))
            )
            if let tinted = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Agent")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(hierarchicalColor: .controlAccentColor)) {
                buttonItem.image = tinted
            }
            item = buttonItem

        case ToolbarID.workspaceShell:
            item = makeActionToolbarItem(
                identifier: itemIdentifier,
                title: "Shell",
                symbolName: "terminal",
                action: #selector(handleShell(_:))
            )

        case ToolbarID.workspaceMore:
            let menuItem = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            menuItem.isBordered = true
            menuItem.autovalidates = false
            menuItem.showsIndicator = false
            menuItem.label = "More actions"
            menuItem.paletteLabel = "More actions"
            menuItem.toolTip = "More actions"
            menuItem.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "More actions")
            item = menuItem

        case ToolbarID.addRecipe:
            item = makeActionToolbarItem(identifier: itemIdentifier, title: "Add Recipe…", action: #selector(handleAddRecipe(_:)))

        case ToolbarID.importScript:
            item = makeActionToolbarItem(identifier: itemIdentifier, title: "Import Script…", action: #selector(handleImportScript(_:)))

        case ToolbarID.saveRecipe:
            item = makeActionToolbarItem(identifier: itemIdentifier, title: "Save Recipe", action: #selector(handleSaveRecipe(_:)))
            item.visibilityPriority = .high

        case ToolbarID.removeRecipe:
            item = makeActionToolbarItem(identifier: itemIdentifier, title: "Remove Recipe…", action: #selector(handleRemoveRecipe(_:)))

        case ToolbarID.createWorkspace:
            item = makeActionToolbarItem(
                identifier: itemIdentifier, title: "Create Workspace", action: #selector(handleCreateWorkspace(_:))
            )
            item.style = .prominent
            item.visibilityPriority = .high

        case ToolbarID.runSystemCheck:
            item = makeActionToolbarItem(
                identifier: itemIdentifier,
                title: "Run System Check",
                symbolName: "arrow.trianglehead.clockwise",
                action: #selector(handleRunSystemCheck(_:))
            )

        case ToolbarID.checkKernel:
            item = makeActionToolbarItem(
                identifier: itemIdentifier,
                title: "Check Kernel",
                symbolName: "checkmark.seal",
                action: #selector(handleCheckKernel(_:))
            )

        default:
            return nil
        }

        toolbarItems[itemIdentifier] = item
        return item
    }

    private func makeActionToolbarItem(
        identifier: NSToolbarItem.Identifier,
        title: String,
        symbolName: String? = nil,
        action: Selector
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.isBordered = true
        item.autovalidates = false
        item.label = title
        item.paletteLabel = title
        item.title = title
        if let symbolName {
            item.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)
        }
        item.target = self
        item.action = action
        return item
    }

    @objc private func handleBack(_ sender: Any?) {
        onBack()
    }

    @objc private func handleNewWorkspace(_ sender: Any?) {
        onNewWorkspace()
    }

    @objc private func handleAgent(_ sender: Any?) {
        onLaunchAgent()
    }

    @objc private func handleShell(_ sender: Any?) {
        onLaunchShell()
    }

    @objc private func handleAddRecipe(_ sender: Any?) {
        onRecipeAction(.add)
    }

    @objc private func handleImportScript(_ sender: Any?) {
        onRecipeAction(.importScript)
    }

    @objc private func handleSaveRecipe(_ sender: Any?) {
        onRecipeAction(.save)
    }

    @objc private func handleRemoveRecipe(_ sender: Any?) {
        onRecipeAction(.remove)
    }

    @objc private func handleCreateWorkspace(_ sender: Any?) {
        onCreateWorkspace()
    }

    @objc private func handleRunSystemCheck(_ sender: Any?) {
        onRunSystemCheck()
    }

    @objc private func handleCheckKernel(_ sender: Any?) {
        onCheckKernel()
    }
}
