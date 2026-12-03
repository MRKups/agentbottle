import AgentBottleContracts
import AgentBottleRecipes
import AppKit
import Foundation

private final class NonDismissibleSheetWindow: NSWindow {
    var canCancel: @MainActor () -> Bool = { false }

    override func cancelOperation(_ sender: Any?) {
        if canCancel() {
            super.cancelOperation(sender)
        }
    }
}

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    private static let sidebarSelectionDefaultsKey = "sidebarSelection"
    private static let windowAutosaveName = "MainWindow"
    private static let defaultContentSize = NSSize(width: 960, height: 700)
    private static let minimumContentSize = NSSize(width: 580, height: 520)
    private static let maximumContentSize = NSSize(width: 1040, height: 3000)

    private unowned let coordinator: AppCoordinator
    private let shellObservation = ObservationController()
    private let presentationObservation = ObservationController()
    private let toolbarObservation = ObservationController()
    private var toolbarController: MainWindowToolbarController?

    private var recoveryController: StorageRecoveryViewController?
    private var splitController: MainSplitViewController?
    private var activeDetailController: NSViewController?
    // Keep the draft when the user goes back or switches pages.
    private var recipeEditor: RecipeEditorViewController?
    private var recipeTask: Task<Void, Never>?

    private var route: Route
    private var renderedRoute: Route?
    private var selectedWorkspaceID: Workspace.ID?
    private var isShowingSplitShell = false

    private var activeSheetWindow: NSWindow?
    private var activeSheetID: String?
    private var activeRecoverySheetController: TimeoutSheetViewController?
    private var activeCreateSheetController: CreateWorkspaceSheetViewController?
    private var pendingSheet: WorkspaceActionRouter.SheetPresentation?
    private var isDismissingSheetProgrammatically = false
    private var activeAlertID: UUID?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator

        let savedRawValue = UserDefaults.standard.string(forKey: Self.sidebarSelectionDefaultsKey)
        let initialSelection = savedRawValue.flatMap(SidebarSelection.init(rawValue:)) ?? .workspaces
        self.route = initialSelection.route

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "agentBottle"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.minSize = Self.minimumContentSize
        window.contentMinSize = Self.minimumContentSize
        window.maxSize = Self.maximumContentSize
        window.contentMaxSize = Self.maximumContentSize
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.setFrameAutosaveName(Self.windowAutosaveName)
        if !window.setFrameUsingName(Self.windowAutosaveName) {
            window.setContentSize(Self.defaultContentSize)
            window.center()
        } else {
            let clampedWidth = min(max(window.frame.width, Self.minimumContentSize.width), Self.maximumContentSize.width)
            let clampedHeight = min(max(window.frame.height, Self.minimumContentSize.height), Self.maximumContentSize.height)
            if clampedWidth != window.frame.width || clampedHeight != window.frame.height {
                window.setContentSize(NSSize(width: clampedWidth, height: clampedHeight))
            }
        }

        super.init(window: window)
        window.delegate = self

        let toolbarController = MainWindowToolbarController(
            onBack: { [weak self] in
                self?.navigateBack()
            },
            onNewWorkspace: { [weak self] in
                self?.navigate(to: .catalog)
            },
            onLaunchAgent: { [weak self] in
                guard let self, case .workspaceDetail(let workspaceID) = route else { return }
                coordinator.actionRouter?.submit(.launchAgent(workspaceID, terminal: nil))
            },
            onLaunchShell: { [weak self] in
                guard let self, case .workspaceDetail(let workspaceID) = route else { return }
                coordinator.actionRouter?.submit(.launchShell(workspaceID, terminal: nil))
            },
            onSubmitAction: { [weak coordinator] action in
                coordinator?.actionRouter?.submit(action)
            },
            onRequestDelete: { [weak self] workspaceID in
                self?.presentDeleteWorkspaceConfirmation(workspaceID: workspaceID)
            },
            onRecipeAction: { [weak self] action in
                self?.handleRecipeAction(action)
            },
            onCreateWorkspace: { [weak self] in
                guard let self, !isCatalogBusy, case .recipeDetail(let id) = route,
                      let recipe = coordinator.recipeCatalog.recipe(id: id) else {
                    return
                }
                coordinator.actionRouter?.presentCreateWorkspace(for: recipe)
            },
            onRunSystemCheck: { [weak coordinator] in
                coordinator?.runSystemCheck()
            },
            onCheckKernel: { [weak coordinator] in
                coordinator?.runRecommendedKernelCheck()
            }
        )
        self.toolbarController = toolbarController
        window.toolbar = toolbarController.toolbar

        refreshRootPresentation()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func startObserving() {
        shellObservation.stop()
        shellObservation.observe { [weak self] in
            self?.refreshRootPresentation()
        }
        restartPresentationObservation()
        restartToolbarObservation()
    }

    func stopObserving() {
        shellObservation.stop()
        presentationObservation.stop()
        toolbarObservation.stop()
        splitController?.stopObservingWindowTransparency()
        activeRecoverySheetController?.stopObserving()
        activeCreateSheetController?.stopObserving()
        (activeDetailController as? any ObservableDetailController)?.stopObserving()
        recoveryController?.stopObserving()
        splitController?.sidebarController.stopObserving()
        recipeTask?.cancel()
        recipeTask = nil
        recipeEditor?.setOperationStatus(nil)
    }

    func navigate(to newRoute: Route) {
        if newRoute == .workspaces { coordinator.actionRouter?.resumeRecoveryIfSuspended() }
        guard route != newRoute || !isShowingSplitShell else { return }
        route = newRoute
        UserDefaults.standard.set(newRoute.sidebarSelection.rawValue, forKey: Self.sidebarSelectionDefaultsKey)
        splitController?.sidebarController.select(newRoute.sidebarSelection)
        renderRouteIfNeeded()
        restartToolbarObservation()
    }

    func setWorkspaceDetailsSuspended(_ suspended: Bool) {
        (activeDetailController as? WorkspaceDetailViewController)?.setRuntimeDetailsSuspended(suspended)
    }

    func handleServicesInstalled() {
        refreshRootPresentation(forceRestartObservations: true)
    }

    func refreshRootPresentation(forceRestartObservations: Bool = false) {
        let hasStorageError = coordinator.storageRecovery.error != nil
        let shouldShowSplit = !hasStorageError && coordinator.lifecycleService != nil && coordinator.actionRouter != nil

        if shouldShowSplit {
            installSplitShellIfNeeded()
            let becameVisible = !isShowingSplitShell
            if becameVisible, let splitController {
                installRootViewController(splitController)
                isShowingSplitShell = true
                renderedRoute = nil
            }
            renderRouteIfNeeded()
            if becameVisible {
                splitController?.startObservingWindowTransparency(settings: coordinator.appSettings)
            }
            if becameVisible || forceRestartObservations {
                restartPresentationObservation()
                restartToolbarObservation()
            }
        } else {
            installRecoveryShellIfNeeded()
            if isShowingSplitShell || window?.contentViewController !== recoveryController, let recoveryController {
                splitController?.stopObservingWindowTransparency()
                installRootViewController(recoveryController)
                isShowingSplitShell = false
                renderedRoute = nil
            }
            presentationObservation.stop()
            toolbarObservation.stop()
            syncPresentedSheet(nil)
            toolbarController?.applyLayout(.none)
        }
    }

    private func installRootViewController(_ controller: NSViewController) {
        guard let window else { return }
        var preservedFrame = window.frame
        preservedFrame.size.width = min(
            max(preservedFrame.width, Self.minimumContentSize.width),
            Self.maximumContentSize.width
        )
        preservedFrame.size.height = min(
            max(preservedFrame.height, Self.minimumContentSize.height),
            Self.maximumContentSize.height
        )
        window.contentViewController = controller
        window.minSize = Self.minimumContentSize
        window.contentMinSize = Self.minimumContentSize
        window.maxSize = Self.maximumContentSize
        window.contentMaxSize = Self.maximumContentSize
        window.setFrame(preservedFrame, display: true)
    }

    @objc func refreshCurrentRoute(_ sender: Any?) {
        guard isShowingSplitShell, route == .workspaces else { return }
        coordinator.refreshWorkspaces()
    }

    // MARK: - Observation & Presentation Sync

    private func restartPresentationObservation() {
        presentationObservation.stop()
        guard isShowingSplitShell, coordinator.actionRouter != nil else { return }
        presentationObservation.observe { [weak self] in
            self?.renderPresentationState()
        }
    }

    private func renderPresentationState() {
        guard let actionRouter = coordinator.actionRouter else {
            syncPresentedSheet(nil)
            return
        }
        consumePendingNavigationRequest()
        syncPresentedSheet(actionRouter.presentedSheet)
        syncErrorAlert(actionRouter.errorAlert)
    }

    private func restartToolbarObservation() {
        toolbarObservation.stop()
        guard isShowingSplitShell else { return }
        toolbarObservation.observe { [weak self] in
            self?.syncToolbar()
        }
    }

    private func installRecoveryShellIfNeeded() {
        guard recoveryController == nil else { return }
        recoveryController = StorageRecoveryViewController(
            storageRecovery: coordinator.storageRecovery,
            terminationController: coordinator.terminationController,
            onRetry: { [weak coordinator] in
                coordinator?.retryOpeningRepository()
            },
            onRequestReset: { [weak coordinator] in
                coordinator?.requestStorageReset()
            }
        )
    }

    private func installSplitShellIfNeeded() {
        guard coordinator.lifecycleService != nil,
              coordinator.actionRouter != nil else {
            return
        }

        guard splitController == nil else { return }
        let sidebarController = SidebarViewController(
            prerequisiteState: coordinator.prerequisiteChecker.state,
            initialSelection: route.sidebarSelection,
            onSelect: { [weak self] selection in
                self?.navigate(to: selection.route)
            }
        )
        splitController = MainSplitViewController(sidebarController: sidebarController)
    }

    private func renderRouteIfNeeded() {
        guard isShowingSplitShell,
              let splitController else {
            return
        }

        if renderedRoute != route {
            renderedRoute = route
            if let detailController = makeDetailController(for: route) {
                (activeDetailController as? any ObservableDetailController)?.stopObserving()
                activeDetailController = detailController
                splitController.setDetailViewController(detailController)
            }
        }
    }

    private func syncToolbar() {
        let workspace: Workspace?
        let isOperationActive: Bool
        if case .workspaceDetail(let workspaceID) = route {
            workspace = coordinator.lifecycleService?.workspaces.first(where: { $0.id == workspaceID })
            isOperationActive = workspace.map { coordinator.lifecycleService?.isOperationActive(for: $0.id) ?? false } ?? false
        } else {
            workspace = nil
            isOperationActive = false
        }

        let recipe: BuildRecipe?
        if case .recipeDetail(let id) = route {
            recipe = coordinator.recipeCatalog.recipe(id: id)
        } else {
            recipe = nil
        }

        toolbarController?.sync(
            route: route,
            isShowingSplitShell: isShowingSplitShell,
            workspace: workspace,
            isOperationActive: isOperationActive,
            recipe: recipe,
            isCatalogBusy: isCatalogBusy,
            acceptsNewActions: coordinator.actionRouter?.acceptsNewActions ?? false,
            prerequisiteState: coordinator.prerequisiteChecker.state
        )
    }

    private func makeDetailController(for route: Route) -> NSViewController? {
        switch route {
        case .workspaces:
            guard let lifecycle = coordinator.lifecycleService,
                  let actionRouter = coordinator.actionRouter else {
                return nil
            }
            return WorkspacesListViewController(
                recipeCatalog: coordinator.recipeCatalog,
                recipeIconStore: coordinator.recipeIconStore,
                lifecycle: lifecycle,
                actionRouter: actionRouter,
                desktopEffects: coordinator.desktopEffects,
                initialSelectedWorkspaceID: selectedWorkspaceID,
                onSelectWorkspace: { [weak self] workspaceID in
                    self?.selectedWorkspaceID = workspaceID
                },
                onAddWorkspace: { [weak self] in
                    self?.navigate(to: .catalog)
                },
                onOpenDetail: { [weak self] workspaceID in
                    self?.selectedWorkspaceID = workspaceID
                    self?.navigate(to: .workspaceDetail(workspaceID))
                }
            )
        case .workspaceDetail(let workspaceID):
            guard let lifecycle = coordinator.lifecycleService,
                  let actionRouter = coordinator.actionRouter else {
                return nil
            }
            return WorkspaceDetailViewController(
                workspaceID: workspaceID,
                recipeCatalog: coordinator.recipeCatalog,
                recipeIconStore: coordinator.recipeIconStore,
                dataSource: lifecycle,
                appSettings: coordinator.appSettings,
                actionRouter: actionRouter,
                desktopEffects: coordinator.desktopEffects
            )
        case .catalog:
            return CatalogViewController(
                recipeCatalog: coordinator.recipeCatalog,
                recipeIconStore: coordinator.recipeIconStore,
                onSelectRecipe: { [weak self] id in self?.navigate(to: .recipeDetail(id)) }
            )
        case .recipeEditor:
            if let recipeEditor { return recipeEditor }
            let editor = RecipeEditorViewController()
            recipeEditor = editor
            return editor
        case .recipeDetail(let id):
            if let recipe = coordinator.recipeCatalog.recipe(id: id) {
                return RecipeDetailViewController(
                    recipe: recipe,
                    recipeIconStore: coordinator.recipeIconStore,
                    desktopEffects: coordinator.desktopEffects
                )
            }
            return CatalogViewController(
                recipeCatalog: coordinator.recipeCatalog,
                recipeIconStore: coordinator.recipeIconStore,
                showsUnavailableRecipe: true,
                onSelectRecipe: { [weak self] nextID in self?.navigate(to: .recipeDetail(nextID)) }
            )
        case .terminals:
            return TerminalsViewController(appSettings: coordinator.appSettings)
        case .system:
            return SystemViewController(
                state: coordinator.prerequisiteChecker.state,
                checker: coordinator.prerequisiteChecker,
                desktopEffects: coordinator.desktopEffects
            )
        case .settings:
            return SettingsViewController(appSettings: coordinator.appSettings, desktopEffects: coordinator.desktopEffects)
        }
    }

    private func consumePendingNavigationRequest() {
        guard let actionRouter = coordinator.actionRouter,
              let request = actionRouter.navigationRequest else {
            return
        }

        actionRouter.consumeNavigationRequest(request)
        switch request {
        case .workspaces:
            navigate(to: .workspaces)
        case .workspaceDetail(let workspaceID):
            selectedWorkspaceID = workspaceID
            navigate(to: .workspaceDetail(workspaceID))
        case .system:
            navigate(to: .system)
        }
    }

    private func navigateBack() {
        switch route {
        case .workspaceDetail:
            navigate(to: .workspaces)
        case .recipeEditor, .recipeDetail:
            navigate(to: .catalog)
        case .workspaces, .catalog, .terminals, .system, .settings:
            break
        }
    }

    private func presentDeleteWorkspaceConfirmation(workspaceID id: UUID) {
        coordinator.desktopEffects.presentDestructiveSheetAlert(
            "Delete Workspace",
            "This will remove the Workspace and all installed content. Your project folder will not be affected.",
            "Delete Workspace",
            "Cancel"
        ) { [weak coordinator] in
            coordinator?.actionRouter?.submit(.delete(id))
        }
    }

    // MARK: - Recipe Actions

    private var isCatalogBusy: Bool {
        coordinator.recipeCatalog.isLoading || recipeTask != nil
    }

    private var canModifyCatalog: Bool {
        !isCatalogBusy && coordinator.actionRouter?.acceptsNewActions == true
    }

    private func handleRecipeAction(_ action: MainWindowToolbarController.RecipeAction) {
        guard isShowingSplitShell, canModifyCatalog, let window, window.attachedSheet == nil else { return }
        switch (route, action) {
        case (.catalog, .add):
            navigate(to: .recipeEditor)
        case (.recipeEditor, .importScript):
            selectRecipeScript(in: window)
        case (.recipeEditor, .save):
            saveRecipe()
        case (.recipeDetail(let id), .remove):
            guard coordinator.recipeCatalog.recipe(id: id)?.isLocal == true else { return }
            confirmRecipeRemoval(id: id)
        default:
            break
        }
    }

    private func selectRecipeScript(in window: NSWindow) {
        coordinator.desktopEffects.selectRecipeScript(window) { [weak self] url in
            guard let self, let url, route == .recipeEditor else { return }
            runRecipeTask(status: "Reading script…") { (catalog) async throws(LocalRecipeStore.StoreError) in
                try await catalog.readScript(at: url)
            } onSuccess: { [weak self] script in
                self?.applyImportedScript(script, suggestedName: url.deletingPathExtension().lastPathComponent)
            }
        }
    }

    private func applyImportedScript(_ script: String, suggestedName: String) {
        guard route == .recipeEditor, let recipeEditor else { return }
        let replaceDraft: @MainActor @Sendable () -> Void = { [weak self, weak recipeEditor] in
            guard let self, route == .recipeEditor, self.recipeEditor === recipeEditor else { return }
            recipeEditor?.loadImportedScript(script, suggestedName: suggestedName)
        }
        if recipeEditor.hasChanges {
            coordinator.desktopEffects.presentDestructiveSheetAlert(
                "Replace Recipe Draft?",
                "This replaces the unsaved recipe in the editor. It does not change the original file.",
                "Replace Draft",
                "Cancel",
                replaceDraft
            )
        } else {
            replaceDraft()
        }
    }

    private func saveRecipe() {
        guard let recipeEditor else { return }
        let draft = recipeEditor.draft
        runRecipeTask(status: "Saving recipe…") { (catalog) async throws(LocalRecipeStore.StoreError) in
            try await catalog.add(draft)
        } onSuccess: { [weak self] recipe in
            guard let self else { return }
            self.recipeEditor = nil
            if route == .recipeEditor { navigate(to: .recipeDetail(recipe.id)) }
        }
    }

    private func confirmRecipeRemoval(id: String) {
        coordinator.desktopEffects.presentDestructiveSheetAlert(
            "Remove Recipe?",
            "This removes the copy of the script from the Catalog. Your original script and existing Workspaces stay in place.",
            "Remove Recipe",
            "Cancel"
        ) { [weak self] in
            self?.runRecipeTask { (catalog) async throws(LocalRecipeStore.StoreError) in
                try await catalog.remove(id: id)
            } onSuccess: { [weak self] in
                if self?.route == .recipeDetail(id) { self?.navigate(to: .catalog) }
            }
        }
    }

    private func runRecipeTask<Value: Sendable>(
        status: String? = nil,
        _ operation: @escaping @MainActor (RecipeCatalog) async throws(LocalRecipeStore.StoreError) -> Value,
        onSuccess: @escaping @MainActor (Value) -> Void
    ) {
        guard canModifyCatalog else { return }
        recipeEditor?.setOperationStatus(status)
        recipeTask = Task { [weak self, catalog = coordinator.recipeCatalog] in
            guard !Task.isCancelled else { return }
            let result: Result<Value, LocalRecipeStore.StoreError>
            do throws(LocalRecipeStore.StoreError) {
                result = .success(try await operation(catalog))
            } catch {
                result = .failure(error)
            }
            guard let self, !Task.isCancelled else { return }
            recipeTask = nil
            recipeEditor?.setOperationStatus(nil)
            syncToolbar()
            switch result {
            case .success(let value):
                onSuccess(value)
            case .failure(let error):
                coordinator.desktopEffects.presentSheetAlert(error.localizedDescription, error.recoverySuggestion ?? "", "OK", nil, nil)
            }
        }
        syncToolbar()
    }

    // MARK: - Sheet and Alert Hosting

    private func syncPresentedSheet(_ presentation: WorkspaceActionRouter.SheetPresentation?) {
        guard activeSheetID != presentation?.id else { return }

        if let currentSheet = activeSheetWindow {
            pendingSheet = presentation
            if !isDismissingSheetProgrammatically {
                isDismissingSheetProgrammatically = true
                window?.endSheet(currentSheet)
            }
            return
        }

        pendingSheet = nil
        if let presentation {
            beginSheet(for: presentation)
        }
    }

    private func beginSheet(for presentation: WorkspaceActionRouter.SheetPresentation) {
        guard let window else { return }

        let sheetController: NSViewController
        let sheetWindow: NSWindow
        switch presentation {
        case .create(let create):
            guard let actionRouter = coordinator.actionRouter else { return }
            activeRecoverySheetController?.stopObserving()
            activeRecoverySheetController = nil
            activeCreateSheetController?.stopObserving()

            let createController = CreateWorkspaceSheetViewController(
                recipe: create.recipe,
                recipeIconStore: coordinator.recipeIconStore,
                actionRouter: actionRouter,
                desktopEffects: coordinator.desktopEffects,
                progressSource: coordinator.lifecycleService,
                onDismiss: { [weak self] in
                    guard let self,
                          let sheet = self.activeSheetWindow,
                          !self.isDismissingSheetProgrammatically else {
                        return
                    }
                    self.isDismissingSheetProgrammatically = true
                    self.window?.endSheet(sheet)
                }
            )
            let conditionalWindow = NonDismissibleSheetWindow(contentViewController: createController)
            conditionalWindow.canCancel = { [weak createController] in
                !(createController?.isCreating ?? false)
            }
            activeCreateSheetController = createController
            sheetController = createController
            sheetWindow = conditionalWindow
        case .recovery(let record):
            activeRecoverySheetController?.stopObserving()
            activeCreateSheetController?.stopObserving()
            activeCreateSheetController = nil
            let timeoutController = TimeoutSheetViewController(
                recovery: record.recovery,
                isActionActive: { [weak coordinator] in
                    coordinator?.actionRouter?.isRecoveryActionActive(for: record.recovery) ?? false
                },
                onRetry: { [weak coordinator] in
                    coordinator?.actionRouter?.submit(.retryReadiness(record.recovery))
                },
                onRecreate: { [weak self] in
                    self?.coordinator.desktopEffects.presentDestructiveSheetAlert(
                        "Recreate Workspace?",
                        "Once the replacement is ready, agentBottle will remove the old Workspace and its guest files. Your Mac project folder stays in place.",
                        "Recreate Workspace",
                        "Cancel"
                    ) { [weak self] in
                        self?.coordinator.actionRouter?.submit(.recreate(record.recovery))
                    }
                },
                onCancel: { [weak coordinator] in
                    coordinator?.actionRouter?.submit(.cancelReadinessRecovery(record.recovery))
                }
            )
            activeRecoverySheetController = timeoutController
            sheetController = timeoutController
            sheetWindow = NonDismissibleSheetWindow(contentViewController: sheetController)
        }

        let presentationID = presentation.id
        activeSheetWindow = sheetWindow
        activeSheetID = presentationID

        window.beginSheet(sheetWindow) { [weak self] _ in
            guard let self else { return }
            let wasProgrammatic = isDismissingSheetProgrammatically
            isDismissingSheetProgrammatically = false

            if activeSheetWindow === sheetWindow {
                activeSheetWindow = nil
                activeSheetID = nil
                activeRecoverySheetController?.stopObserving()
                activeRecoverySheetController = nil
                activeCreateSheetController?.stopObserving()
                activeCreateSheetController = nil
            }

            if !wasProgrammatic,
               case .create(let currentCreate) = coordinator.actionRouter?.presentedSheet,
               "create-\(currentCreate.id)" == presentationID {
                coordinator.actionRouter?.dismissCreateWorkspace()
            }

            if let next = pendingSheet,
               next.id == coordinator.actionRouter?.presentedSheet?.id {
                pendingSheet = nil
                beginSheet(for: next)
            } else {
                pendingSheet = nil
                if let current = coordinator.actionRouter?.presentedSheet,
                   activeSheetID != current.id {
                    beginSheet(for: current)
                }
            }
        }
    }

    private func syncErrorAlert(_ alertError: AlertableError?) {
        guard let alertError else { return }
        guard activeAlertID != alertError.id, let hostWindow = activeSheetWindow ?? window else { return }

        activeAlertID = alertError.id
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch alertError.kind {
        case .generic:
            alert.messageText = "Error"
            alert.informativeText = alertError.message
            alert.addButton(withTitle: "OK")
        case .runtimePreflight:
            alert.messageText = "Container Runtime Is Not Ready"
            alert.informativeText = alertError.message
            alert.addButton(withTitle: "Review System")
        }

        let capturedID = alertError.id
        let kind = alertError.kind
        AppAlertPresentation.beginSheet(alert, for: hostWindow) { [weak self] _ in
            guard let self else { return }
            if activeAlertID == capturedID {
                activeAlertID = nil
            }
            if coordinator.actionRouter?.errorAlert?.id == capturedID {
                coordinator.actionRouter?.errorAlert = nil
                if case .runtimePreflight = kind {
                    coordinator.actionRouter?.openSystemForRuntimePreflight()
                }
            }
        }
    }
}
