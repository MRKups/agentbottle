import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class WorkspacesListViewController: ObservingViewController {
    private let recipeCatalog: RecipeCatalog
    private let recipeIconStore: RecipeIconStore
    private let lifecycle: WorkspaceLifecycleService
    private let actionRouter: WorkspaceActionRouter
    private let desktopEffects: DesktopEffects
    private let onSelectWorkspace: @MainActor (Workspace.ID?) -> Void
    private let onAddWorkspace: @MainActor () -> Void
    private let onOpenDetail: @MainActor (Workspace.ID) -> Void

    private let pageScrollView = PageScrollView(hasToolbar: false)
    private let titleView = PageTitleView(title: "Workspaces", subtitle: "0 running · 0 total")
    private let gridView = TwoColumnCardGridView()

    private var selectedWorkspaceID: Workspace.ID?
    private var cardViewsByID: [Workspace.ID: WorkspaceCardView] = [:]
    private var renderedWorkspaceOrder: [Workspace.ID] = []
    private var emptyStateView: NSView?
    private var elapsedTimerTask: Task<Void, Never>?

    init(
        recipeCatalog: RecipeCatalog,
        recipeIconStore: RecipeIconStore,
        lifecycle: WorkspaceLifecycleService,
        actionRouter: WorkspaceActionRouter,
        desktopEffects: DesktopEffects,
        initialSelectedWorkspaceID: Workspace.ID?,
        onSelectWorkspace: @escaping @MainActor (Workspace.ID?) -> Void,
        onAddWorkspace: @escaping @MainActor () -> Void,
        onOpenDetail: @escaping @MainActor (Workspace.ID) -> Void
    ) {
        self.recipeCatalog = recipeCatalog
        self.recipeIconStore = recipeIconStore
        self.lifecycle = lifecycle
        self.actionRouter = actionRouter
        self.desktopEffects = desktopEffects
        self.selectedWorkspaceID = initialSelectedWorkspaceID
        self.onSelectWorkspace = onSelectWorkspace
        self.onAddWorkspace = onAddWorkspace
        self.onOpenDetail = onOpenDetail
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        pageScrollView.setHeader(titleView)
        pageScrollView.setFooter(nil)

        view = pageScrollView
    }

    override func stopObserving() {
        super.stopObserving()
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
    }

    override func renderObservedState() {
        render()
    }

    private func render() {
        let workspaces = lifecycle.workspaces
        let runningCount = workspaces.filter(\.hasRunningContainer).count
        titleView.update(
            title: "Workspaces",
            subtitle: "\(runningCount) running · \(workspaces.count) total"
        )

        if workspaces.isEmpty {
            cardViewsByID.removeAll()
            renderedWorkspaceOrder = []
            gridView.setCards([])
            let empty = makeEmptyStateView()
            pageScrollView.setContentViews([empty])
            syncElapsedTicker(needsTicker: false)
            return
        }

        emptyStateView = nil
        if pageScrollView.contentStack.arrangedSubviews != [gridView] {
            pageScrollView.setContentViews([gridView])
        }

        let currentIDs = Set(workspaces.map(\.id))
        for existingID in Array(cardViewsByID.keys) where !currentIDs.contains(existingID) {
            cardViewsByID.removeValue(forKey: existingID)
        }

        var hasInstalling = false
        var orderedCards: [WorkspaceCardView] = []
        orderedCards.reserveCapacity(workspaces.count)

        for workspace in workspaces {
            if workspace.state == .installing {
                hasInstalling = true
            }
            let recipe = recipeCatalog.recipe(id: workspace.recipeID)
            let icon = recipe.flatMap { recipeIconStore.image(for: $0) }
            let card = cardViewsByID[workspace.id] ?? WorkspaceCardView()
            cardViewsByID[workspace.id] = card

            card.configure(
                workspace: workspace,
                recipe: recipe,
                icon: icon,
                progress: lifecycle.progress(for: workspace.id),
                isOperationActive: lifecycle.isOperationActive(for: workspace.id),
                isSelected: selectedWorkspaceID == workspace.id,
                onSubmit: { [weak self] action in
                    self?.actionRouter.submit(action)
                },
                onSelect: { [weak self] in
                    self?.select(workspace.id, focusCard: false)
                },
                onOpenDetail: { [weak self] in
                    self?.select(workspace.id, focusCard: false)
                    self?.onOpenDetail(workspace.id)
                },
                onOpenLog: { [weak self] in
                    self?.presentBuildLog(for: workspace)
                },
                onRequestDelete: { [weak self] in
                    self?.confirmDelete(workspace: workspace)
                },
                onMove: { [weak self] direction in
                    self?.moveSelection(direction)
                }
            )
            orderedCards.append(card)
        }

        let orderedIDs = workspaces.map(\.id)
        if orderedIDs != renderedWorkspaceOrder {
            renderedWorkspaceOrder = orderedIDs
            gridView.setCards(orderedCards)
        }

        syncElapsedTicker(needsTicker: hasInstalling)
    }

    private func syncElapsedTicker(needsTicker: Bool) {
        if needsTicker {
            guard elapsedTimerTask == nil else { return }
            elapsedTimerTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch is CancellationError {
                        return
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    self?.render()
                }
            }
        } else {
            elapsedTimerTask?.cancel()
            elapsedTimerTask = nil
        }
    }

    private func select(_ workspaceID: Workspace.ID, focusCard: Bool) {
        if selectedWorkspaceID != workspaceID {
            selectedWorkspaceID = workspaceID
            onSelectWorkspace(workspaceID)
            render()
        }
        if focusCard, let card = cardViewsByID[workspaceID] {
            view.window?.makeFirstResponder(card)
        }
    }

    private func moveSelection(_ direction: WorkspaceMoveDirection) {
        let workspaces = lifecycle.workspaces
        guard !workspaces.isEmpty else { return }

        let currentIndex = selectedWorkspaceID.flatMap { id in workspaces.firstIndex { $0.id == id } }
        let targetIndex: Int
        switch direction {
        case .up:
            targetIndex = max((currentIndex ?? 1) - 1, 0)
        case .down:
            targetIndex = min((currentIndex ?? -1) + 1, workspaces.count - 1)
        }

        select(workspaces[targetIndex].id, focusCard: true)
    }

    private func confirmDelete(workspace: Workspace) {
        desktopEffects.presentDestructiveSheetAlert(
            "Delete Workspace?",
            "Delete Workspace \"\(workspace.name)\" and its installed content? Your project folder will not be deleted.",
            "Delete Workspace",
            "Cancel"
        ) { [weak actionRouter] in
            actionRouter?.submit(.delete(workspace.id))
        }
    }

    private func presentBuildLog(for workspace: Workspace) {
        let sheet = WorkspaceBuildLogSheetController(
            workspace: workspace,
            initialEntries: nil,
            loadHistory: { [lifecycle] in try await lifecycle.buildHistory(for: workspace.id) },
            liveOutput: { [lifecycle] in lifecycle.liveBuildOutput(for: workspace.id) },
            onCopyAll: { [desktopEffects] in desktopEffects.copyToClipboard($0) }
        )
        presentAsSheet(sheet)
    }

    private func makeEmptyStateView() -> NSView {
        if let emptyStateView {
            return emptyStateView
        }

        let empty = EmptyStateView(
            symbolName: "shippingbox",
            title: "Create your first workspace",
            description: "A Workspace is a persistent lightweight Linux VM that can access one project folder.",
            buttonTitle: "Browse catalog",
            onAction: onAddWorkspace
        )
        emptyStateView = empty
        return empty
    }
}
