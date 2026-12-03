import AgentBottleContracts
@testable import AgentBottleRuntime
import AppKit
import Foundation
import Observation
import Testing

@MainActor
@Observable
private final class MockWorkspaceDetailDataSource: WorkspaceDetailDataSource {
    var workspaces: [Workspace]
    var activeOperationIDs: Set<Workspace.ID> = []
    var historyByID: [Workspace.ID: [BuildHistoryEntry]] = [:]
    var hasVersionCommand = false
    var runtimeObservationResult: Result<WorkspaceRuntimeDetailsObservation, Error> = .failure(
        WorkspaceKernelVersionLookupError.workspaceNotRunning
    )
    private(set) var observeCallCount = 0
    private(set) var copiedRuntimeNames: [String] = []
    private(set) var copiedTranscripts: [String] = []

    init(workspaces: [Workspace]) {
        self.workspaces = workspaces
    }

    func isOperationActive(for id: Workspace.ID) -> Bool {
        activeOperationIDs.contains(id)
    }

    func buildHistory(for id: Workspace.ID) async -> [BuildHistoryEntry] {
        historyByID[id] ?? []
    }

    func hasInstalledToolVersionCommand(for id: Workspace.ID) async -> Bool {
        hasVersionCommand
    }

    func observeRuntimeDetails(for id: Workspace.ID) async throws -> WorkspaceRuntimeDetailsObservation {
        observeCallCount += 1
        return try runtimeObservationResult.get()
    }

    func copyContainerID(for workspace: Workspace) {
        copiedRuntimeNames.append(workspace.containerName)
    }

    func copyBuildLog(for workspace: Workspace, transcript: String) {
        copiedTranscripts.append(transcript)
    }
}

@MainActor
@Suite struct WorkspaceDetailViewControllerTests {
    @Test(arguments: [false, true])
    func stoppedWorkspaceDistinguishesSavedAndUnavailableDetails(hasObservations: Bool) async throws {
        var workspace = Workspace(
            id: UUID(),
            name: "Stopped Claude",
            state: .stopped,
            recipeID: "claude-code",
            projectPath: URL(fileURLWithPath: "/tmp/stopped-claude"),
            cpus: 4,
            memoryMB: 4_096,
            imageTag: "agentbottle/claude-code:1",
            baseImage: "ubuntu:26.04",
            lastObservedKernelRelease: hasObservations ? "6.14.0-24-generic" : nil,
            lastObservedExecutablePath: hasObservations ? "/usr/local/bin/claude" : nil,
            lastObservedToolVersion: hasObservations ? "2.1.3" : nil
        )
        workspace.runtimeContainerID = "agentbottle-\(workspace.id.uuidString.lowercased())"
        let dataSource = MockWorkspaceDetailDataSource(workspaces: [workspace])
        dataSource.hasVersionCommand = hasObservations

        let controller = makeController(workspaceID: workspace.id, dataSource: dataSource)
        controller.loadViewIfNeeded()
        defer { controller.stopObserving() }

        let expectedVersion = hasObservations ? "2.1.3 (Last Observed)" : "Not reported"
        await waitUntil {
            collectLabels(in: controller.view).contains(expectedVersion)
        }

        let runtimeSection = try #require(controller.sectionView(titled: "Runtime"))
        let expectedKernel = hasObservations ? "6.14.0-24-generic (Last Observed)" : "Unavailable"
        let expectedPath = hasObservations ? "/usr/local/bin/claude (Last Observed)" : "Unavailable"
        #expect(collectLabels(in: runtimeSection).contains(expectedKernel))
        let toolSection = try #require(controller.sectionView(titled: "Installed Tool"))
        let toolLabels = collectLabels(in: toolSection)
        #expect(toolLabels.contains(expectedPath))
        #expect(toolLabels.contains(expectedVersion))
        #expect(toolSection.hasFooter == false)

        let copyID = try #require(collectButtons(in: runtimeSection).first {
            $0.accessibilityLabel() == "Copy container ID"
        })
        copyID.performClick(nil)
        #expect(dataSource.copiedRuntimeNames == [workspace.containerName])
    }

    @Test func erroredWorkspaceWithBuildHistoryShowsErrorSectionFirstAndBuildLogButton() async throws {
        let workspaceID = UUID()
        let error = Workspace.WorkspaceError.containerStartFailed(reason: "Failed to boot VM")
        let workspace = Workspace(
            id: workspaceID,
            name: "Broken Workspace",
            state: .error(error),
            recipeID: "claude-code",
            projectPath: URL(fileURLWithPath: "/tmp/broken"),
            imageTag: "agentbottle/claude-code:1",
            baseImage: "ubuntu:26.04"
        )
        let dataSource = MockWorkspaceDetailDataSource(workspaces: [workspace])
        dataSource.historyByID[workspaceID] = [
            BuildHistoryEntry(
                workspaceID: workspaceID,
                operationID: UUID(),
                level: .error,
                category: .lifecycle,
                message: "Start failed",
                stage: .failed,
                failureReason: "Failed to boot VM"
            ),
        ]

        let controller = makeController(workspaceID: workspaceID, dataSource: dataSource)
        controller.loadViewIfNeeded()

        await waitUntil {
            guard let errorSection = controller.sectionView(titled: "Error") else { return false }
            return collectButtonTitles(in: errorSection).contains("View build log")
        }

        let sectionTitles = controller.renderedSectionViews.map(\.titleLabel.stringValue)
        #expect(sectionTitles.first == "Error")

        let errorSection = try #require(controller.sectionView(titled: "Error"))
        #expect(collectButtonTitles(in: errorSection).contains("View build log"))
        let errorLabels = collectLabels(in: errorSection)
        #expect(errorLabels.contains("Failed"))
        if let failureReason = error.failureReason {
            #expect(errorLabels.contains(failureReason))
        }
        if let suggestion = error.recoverySuggestion {
            #expect(errorLabels.contains(suggestion))
        }

        controller.stopObserving()
    }

    @Test func runningWorkspaceObservesRuntimeDetailsAndShowsRefreshAction() async throws {
        let workspace = Workspace(
            id: UUID(),
            name: "Live Workspace",
            state: .running,
            recipeID: "claude-code",
            projectPath: URL(fileURLWithPath: "/tmp/live"),
            imageTag: "agentbottle/claude-code:1",
            baseImage: "ubuntu:26.04"
        )
        let dataSource = MockWorkspaceDetailDataSource(workspaces: [workspace])
        dataSource.hasVersionCommand = true
        dataSource.runtimeObservationResult = .success(
            WorkspaceRuntimeDetailsObservation(
                kernel: .available("6.14.0-live"),
                executablePath: .available("/opt/tools/claude"),
                toolVersion: .available("2.9.0")
            )
        )

        let controller = makeController(workspaceID: workspace.id, dataSource: dataSource)
        controller.loadViewIfNeeded()

        await waitUntil {
            collectLabels(in: controller.view).contains("6.14.0-live")
                && collectLabels(in: controller.view).contains("2.9.0")
        }

        #expect(dataSource.observeCallCount == 1)

        let runtimeSection = try #require(controller.sectionView(titled: "Runtime"))
        let runtimeLabels = collectLabels(in: runtimeSection)
        #expect(runtimeLabels.contains("6.14.0-live"))
        #expect(!runtimeLabels.contains { $0.contains("(Last Observed)") })
        let refresh = try #require(collectButtons(in: runtimeSection).first { $0.title == "Refresh runtime details" })

        let toolSection = try #require(controller.sectionView(titled: "Installed Tool"))
        let toolLabels = collectLabels(in: toolSection)
        #expect(toolLabels.contains("/opt/tools/claude"))
        #expect(toolLabels.contains("2.9.0"))
        #expect(!toolLabels.contains { $0.contains("(Last Observed)") })
        #expect(toolSection.hasFooter == false)

        dataSource.runtimeObservationResult = .success(
            WorkspaceRuntimeDetailsObservation(
                kernel: .available("6.15.0-live"),
                executablePath: .available("/opt/tools/claude"),
                toolVersion: .available("3.0.0")
            )
        )
        refresh.performClick(nil)
        await waitUntil {
            collectLabels(in: controller.view).contains("3.0.0")
        }
        #expect(dataSource.observeCallCount == 2)
        #expect(collectLabels(in: controller.view).contains("3.0.0"))
        #expect(collectLabels(in: controller.view).contains("6.15.0-live"))
        controller.stopObserving()
    }

    @Test func mainWindowToolbarControllerCoordinatesWorkspaceDetailGroupTransitionalActivityAndBackNavigation() throws {
        var backTapped = 0
        var launchAgentTapped = 0
        var launchShellTapped = 0

        let toolbarController = MainWindowToolbarController(
            onBack: { backTapped += 1 },
            onNewWorkspace: {},
            onLaunchAgent: { launchAgentTapped += 1 },
            onLaunchShell: { launchShellTapped += 1 },
            onSubmitAction: { _ in },
            onRequestDelete: { _ in },
            onRecipeAction: { _ in },
            onCreateWorkspace: {},
            onRunSystemCheck: {},
            onCheckKernel: {}
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.toolbar = toolbarController.toolbar

        let runningWorkspace = Workspace(
            id: UUID(),
            name: "Toolbar Test",
            state: .running,
            recipeID: "claude-code",
            projectPath: URL(fileURLWithPath: "/tmp/toolbar"),
            imageTag: "agentbottle/claude-code:1",
            baseImage: "ubuntu:26.04"
        )
        let prerequisiteState = PrerequisiteState()

        toolbarController.sync(
            route: .workspaceDetail(runningWorkspace.id),
            isShowingSplitShell: true,
            workspace: runningWorkspace,
            isOperationActive: false,
            acceptsNewActions: true,
            prerequisiteState: prerequisiteState
        )

        #expect(toolbarController.currentIdentifiers == [
            MainWindowToolbarController.ToolbarID.navigationBack,
            .flexibleSpace,
            MainWindowToolbarController.ToolbarID.workspaceAgent,
            MainWindowToolbarController.ToolbarID.workspaceShell,
            MainWindowToolbarController.ToolbarID.workspaceMore,
        ])

        let agentItem = try #require(toolbarController.item(for: MainWindowToolbarController.ToolbarID.workspaceAgent))
        let shellItem = try #require(toolbarController.item(for: MainWindowToolbarController.ToolbarID.workspaceShell))
        let backItem = try #require(toolbarController.item(for: MainWindowToolbarController.ToolbarID.navigationBack))
        let moreItem = try #require(
            toolbarController.item(for: MainWindowToolbarController.ToolbarID.workspaceMore) as? NSMenuToolbarItem
        )

        #expect(agentItem.isEnabled)
        #expect(shellItem.isEnabled)
        #expect(backItem.toolTip == "Back to Workspaces")

        let menuTitles = moreItem.menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
        #expect(menuTitles == [
            "Stop Workspace",
            "Open agent",
            "Open shell",
            "-",
            "Reveal in Finder",
            "Copy connect command",
            "-",
            "Delete Workspace",
        ])

        if let backAction = backItem.action {
            _ = backItem.target?.perform(backAction, with: backItem)
        }
        if let agentAction = agentItem.action {
            _ = agentItem.target?.perform(agentAction, with: agentItem)
        }
        if let shellAction = shellItem.action {
            _ = shellItem.target?.perform(shellAction, with: shellItem)
        }
        #expect(backTapped == 1)
        #expect(launchAgentTapped == 1)
        #expect(launchShellTapped == 1)

        toolbarController.sync(
            route: .workspaceDetail(runningWorkspace.id),
            isShowingSplitShell: true,
            workspace: runningWorkspace,
            isOperationActive: true,
            acceptsNewActions: true,
            prerequisiteState: prerequisiteState
        )
        #expect(!agentItem.isEnabled)
        #expect(!shellItem.isEnabled)

        var startingWorkspace = runningWorkspace
        try startingWorkspace.transition(to: .stopping)
        toolbarController.sync(
            route: .workspaceDetail(startingWorkspace.id),
            isShowingSplitShell: true,
            workspace: startingWorkspace,
            isOperationActive: false,
            acceptsNewActions: true,
            prerequisiteState: prerequisiteState
        )
        #expect(toolbarController.currentIdentifiers == [
            MainWindowToolbarController.ToolbarID.navigationBack,
            .flexibleSpace,
            MainWindowToolbarController.ToolbarID.workspaceActivity,
            MainWindowToolbarController.ToolbarID.workspaceShell,
            MainWindowToolbarController.ToolbarID.workspaceMore,
        ])
    }

    @Test func workspaceDetailPreservesSectionsAndTerminalPopupInPlaceWhenDefaultTerminalChanges() async throws {
        let workspace = Workspace(
            id: UUID(),
            name: "In-Place Detail",
            state: .running,
            recipeID: "claude-code",
            projectPath: URL(fileURLWithPath: "/tmp/in-place"),
            imageTag: "agentbottle/claude-code:1",
            baseImage: "ubuntu:26.04"
        )
        let dataSource = MockWorkspaceDetailDataSource(workspaces: [workspace])
        dataSource.hasVersionCommand = true
        dataSource.runtimeObservationResult = .success(
            WorkspaceRuntimeDetailsObservation(
                kernel: .available("6.14.0-live"),
                executablePath: .available("/opt/tools/claude"),
                toolVersion: .available("2.9.0")
            )
        )

        let suiteName = "WorkspaceDetailInPlaceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let settings = AppSettings(defaults: defaults)
        let controller = WorkspaceDetailViewController(
            workspaceID: workspace.id,
            recipeCatalog: RecipeCatalog(),
            recipeIconStore: RecipeIconStore(),
            dataSource: dataSource,
            appSettings: settings,
            actionRouter: WorkspaceActionRouter(),
            desktopEffects: DesktopEffects(
                copyToClipboard: { _ in },
                openURL: { _ in },
                revealInFinder: { _ in },
                presentSheetAlert: { _, _, _, _, _ in }
            ),
            installedTerminalsProvider: { [.terminal, .ghostty] }
        )
        controller.loadViewIfNeeded()

        await waitUntil {
            collectLabels(in: controller.view).contains("6.14.0-live")
        }

        let initialSections = controller.renderedSectionViews
        let terminalSection = try #require(controller.sectionView(titled: "Terminal"))
        let initialPopup = try #require(collectPopUps(in: terminalSection).first)

        settings.defaultTerminal = .ghostty
        await waitUntil {
            initialPopup.itemTitle(at: 0) == "Use app default (Ghostty)"
        }

        let updatedSections = controller.renderedSectionViews
        #expect(updatedSections.count == initialSections.count)
        for (before, after) in zip(initialSections, updatedSections) {
            #expect(before === after)
        }
        let updatedTerminalSection = try #require(controller.sectionView(titled: "Terminal"))
        let updatedPopup = try #require(collectPopUps(in: updatedTerminalSection).first)
        #expect(updatedPopup === initialPopup)
        #expect(updatedPopup.itemTitle(at: 0) == "Use app default (Ghostty)")

        controller.stopObserving()
    }

    @Test func terminalsViewControllerSelectsInstalledCardAndIgnoresUninstalledCard() async throws {
        let suiteName = "TerminalsSelectCardTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        let controller = TerminalsViewController(
            appSettings: settings,
            installedTerminalsProvider: { [.terminal, .ghostty] }
        )
        controller.loadViewIfNeeded()
        defer { controller.stopObserving() }
        let cards = controller.renderedTerminalCardViews
        try #require(cards.count == TerminalType.allCases.count)

        let terminalIndex = try #require(TerminalType.allCases.firstIndex(of: .terminal))
        let ghosttyIndex = try #require(TerminalType.allCases.firstIndex(of: .ghostty))
        let iterm2Index = try #require(TerminalType.allCases.firstIndex(of: .iterm2))

        let terminalCard = cards[terminalIndex]
        let ghosttyCard = cards[ghosttyIndex]
        let iterm2Card = cards[iterm2Index]

        #expect(terminalCard.accessibilityLabel()?.contains("Default") == true)
        #expect(ghosttyCard.accessibilityLabel()?.contains("Default") == false)
        #expect(collectLabels(in: terminalCard).contains("Default"))
        #expect(!collectLabels(in: ghosttyCard).contains("Default"))

        #expect(ghosttyCard.accessibilityPerformPress() == true)
        #expect(settings.defaultTerminal == .ghostty)

        await waitUntil {
            ghosttyCard.accessibilityLabel()?.contains("Default") == true
        }
        #expect(ghosttyCard.accessibilityLabel()?.contains("Default") == true)
        #expect(collectLabels(in: ghosttyCard).contains("Default"))
        #expect(!collectLabels(in: terminalCard).contains("Default"))

        #expect(iterm2Card.accessibilityPerformPress() == false)
        #expect(settings.defaultTerminal == .ghostty)

        settings.defaultTerminal = .iterm2
        let fallback = "iTerm2 is unavailable. Terminal.app will be used"
        await waitUntil {
            collectLabels(in: controller.view).contains { $0.contains(fallback) }
        }
        #expect(collectLabels(in: controller.view).contains { $0.contains(fallback) })
        #expect(terminalCard.accessibilityLabel()?.contains("Default") == true)
        #expect(collectLabels(in: terminalCard).contains("Default"))
    }

    @Test func workspaceCardViewDisplaysIdentityPathAndAvailableActions() throws {
        let workspace = Workspace(
            id: UUID(),
            name: "test-bottle-1",
            state: .running,
            recipeID: "opencode",
            projectPath: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("projects/bottleSpace"),
            imageTag: "agentbottle/opencode:test",
            baseImage: "ubuntu:26.04"
        )
        let recipe = BuildRecipe(
            id: "opencode",
            metadata: RecipeMetadata(name: "OpenCode", summary: "AI coding agent", iconTint: "#5B6CFF"),
            build: RecipeBuild(script: ":\n"),
            launch: ["opencode"]
        )

        let card = WorkspaceCardView()
        card.configure(
            workspace: workspace,
            recipe: recipe,
            icon: nil,
            progress: nil,
            isOperationActive: false,
            isSelected: false,
            onSubmit: { _ in },
            onSelect: {},
            onOpenDetail: {},
            onRequestDelete: {},
            onMove: { _ in }
        )
        card.frame = NSRect(x: 0, y: 0, width: 420, height: 120)
        card.layoutSubtreeIfNeeded()

        let labels = collectLabels(in: card)
        #expect(labels.contains("test-bottle-1"))
        #expect(labels.contains("Running"))
        #expect(labels.contains("OpenCode"))
        #expect(labels.contains("~/projects/bottleSpace"))

        let buttons = collectButtons(in: card)
        #expect(buttons.contains { $0.title == "Agent" })
        #expect(buttons.contains { $0.title == "Shell" })
        let moreButton = try #require(buttons.first { $0.accessibilityLabel() == "More actions" })
        let moreFrame = moreButton.convert(moreButton.bounds, to: card)
        let stateFrame = card.stateLabel.convert(card.stateLabel.bounds, to: card)
        #expect(card.bounds.contains(moreFrame) && !moreFrame.isEmpty)
        #expect(card.bounds.contains(stateFrame) && !stateFrame.isEmpty)
        #expect(!moreFrame.intersects(stateFrame))
    }

    @Test func terminalsViewControllerRendersResolvedIconsUntintedAtFullOpacity() throws {
        let suiteName = "TerminalsIconRenderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let settings = AppSettings(defaults: defaults)
        let iconsByTerminal = Dictionary(
            uniqueKeysWithValues: TerminalType.allCases.map { terminal in
                let image = NSImage(size: NSSize(width: 128, height: 128))
                return (terminal, image)
            }
        )
        let controller = TerminalsViewController(
            appSettings: settings,
            installedTerminalsProvider: { [.terminal, .ghostty] },
            terminalIconProvider: { terminal in iconsByTerminal[terminal] }
        )
        controller.loadViewIfNeeded()

        let cards = controller.renderedTerminalCardViews
        #expect(cards.count == TerminalType.allCases.count)

        for (terminal, card) in zip(TerminalType.allCases, cards) {
            let expectedImage = try #require(iconsByTerminal[terminal])
            let imageViews = collectImageViews(in: card)
            let iconImageView = try #require(imageViews.first { $0.image === expectedImage })
            #expect(iconImageView.contentTintColor == nil)
            #expect(iconImageView.alphaValue == 1)
        }

        controller.stopObserving()
    }

    @Test func terminalIconAssetsExistForAllTerminals() {
        let assetNames = TerminalType.allCases.map(TerminalsViewController.iconAssetName(for:))
        #expect(Set(assetNames).count == TerminalType.allCases.count)

        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let terminalIconsDirectory = repositoryRoot
            .appendingPathComponent(
                "agentbottleKit/Sources/AgentBottleRecipes/Artwork/Assets.xcassets/TerminalIcons",
                isDirectory: true
            )

        for terminal in TerminalType.allCases {
            let assetName = TerminalsViewController.iconAssetName(for: terminal)
            let imagesetURL = terminalIconsDirectory
                .appendingPathComponent("\(assetName).imageset", isDirectory: true)
            let contentsURL = imagesetURL.appendingPathComponent("Contents.json")
            let image1xURL = imagesetURL.appendingPathComponent("\(assetName).png")
            let image2xURL = imagesetURL.appendingPathComponent("\(assetName)@2x.png")

            #expect(FileManager.default.fileExists(atPath: contentsURL.path))
            #expect(FileManager.default.fileExists(atPath: image1xURL.path))
            #expect(FileManager.default.fileExists(atPath: image2xURL.path))
        }
    }

    @Test func systemViewControllerUpdatesCopiedButtonTitleInPlaceWithoutRebuildingRows() throws {
        let checker = SystemPrerequisiteChecker(
            runtimeResolver: ContainerRuntimeResolver(),
            systemChecker: SystemServiceChecker(containerService: ContainerService()),
            releaseChecker: ContainerRuntimeReleaseChecker()
        )
        checker.state.containerRuntime = .failed(.runtimeNotFound)
        checker.state.containerService = .warning(.runtimeUnavailable)
        checker.state.linuxKernel = .warning(.runtimeUnavailable)

        var copied: [String] = []
        let controller = SystemViewController(
            state: checker.state,
            checker: checker,
            desktopEffects: DesktopEffects(
                copyToClipboard: { copied.append($0) },
                openURL: { _ in },
                revealInFinder: { _ in },
                presentSheetAlert: { _, _, _, _, _ in }
            )
        )
        controller.loadViewIfNeeded()

        let initialRows = controller.runtimeSectionRows
        let copyButton = try #require(collectButtons(in: controller.view).first { $0.title == "Copy Homebrew Install" })

        copyButton.performClick(nil)

        #expect(copied == [ContainerRuntimeUpgradeGuidance.homebrewInstallCommand])
        #expect(copyButton.title == "Copied")
        let updatedRows = controller.runtimeSectionRows
        #expect(updatedRows.count == initialRows.count)
        for (before, after) in zip(initialRows, updatedRows) {
            #expect(before === after)
        }

        controller.stopObserving()
    }

    @Test func macTerminalDetectorRecognizesWezTermRexAndBuiltInTerminal() {
        let fakeAppURL = URL(fileURLWithPath: "/Applications/Fake.app")

        #expect(MacTerminalDetector.isInstalled(.terminal) { _ in nil })
        #expect(MacTerminalDetector.applicationURL(for: .terminal) { _ in nil }?.lastPathComponent == "Terminal.app")

        #expect(MacTerminalDetector.isInstalled(.wezterm) { $0 == "com.github.wez.wezterm" ? fakeAppURL : nil })
        #expect(!MacTerminalDetector.isInstalled(.wezterm) { _ in nil })

        #expect(MacTerminalDetector.isInstalled(.rex) { $0 == "com.superlogical.rex" ? fakeAppURL : nil })
        #expect(!MacTerminalDetector.isInstalled(.rex) { _ in nil })
    }

    @Test func terminalCardsReflowAndKeepLabelsReadable() throws {
        let suiteName = "WorkspaceDetailViewControllerTests.Terminals.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        settings.defaultTerminal = .ghostty
        let controller = TerminalsViewController(
            appSettings: settings,
            installedTerminalsProvider: { [.terminal, .ghostty, .rex] },
            terminalIconProvider: { _ in nil }
        )
        defer { controller.stopObserving() }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.loadViewIfNeeded()
        controller.viewWillAppear()

        let scrollView = try #require((controller.view as? PageScrollView)?.scrollView)
        let titleView = try #require(collectViews(ofType: PageTitleView.self, in: controller.view).first)
        let cards = controller.renderedTerminalCardViews
        try #require(cards.count == TerminalType.allCases.count && cards.count >= 2)

        for width: CGFloat in [960, 420] {
            window.setContentSize(NSSize(width: width, height: 640))
            window.layoutIfNeeded()
            window.layoutIfNeeded()
            let viewport = scrollView.contentView
            let title = titleView.convert(titleView.bounds, to: viewport)
            let first = cards[0].convert(cards[0].bounds, to: viewport)
            let second = cards[1].convert(cards[1].bounds, to: viewport)
            #expect(abs(first.minX - title.minX) <= 1)
            #expect(!first.intersects(second))
            if width == 420 {
                #expect(abs(first.minX - second.minX) <= 1)
            } else {
                #expect(first.maxX < second.minX)
            }
            for card in cards {
                let frame = card.convert(card.bounds, to: viewport)
                #expect(!frame.isEmpty && frame.minX >= 0 && frame.maxX <= viewport.bounds.width)
                for label in collectLabelViews(in: card) {
                    #expect(label.frame.height >= label.fittingSize.height - 1)
                }
            }
        }
    }

    private func makeController(
        workspaceID: Workspace.ID,
        dataSource: MockWorkspaceDetailDataSource
    ) -> WorkspaceDetailViewController {
        let suiteName = "WorkspaceDetailViewControllerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        return WorkspaceDetailViewController(
            workspaceID: workspaceID,
            recipeCatalog: RecipeCatalog(),
            recipeIconStore: RecipeIconStore(),
            dataSource: dataSource,
            appSettings: AppSettings(defaults: defaults),
            actionRouter: WorkspaceActionRouter(),
            desktopEffects: DesktopEffects(
                copyToClipboard: { _ in },
                openURL: { _ in },
                revealInFinder: { _ in },
                presentSheetAlert: { _, _, _, _, _ in }
            ),
            installedTerminalsProvider: { [.terminal] }
        )
    }

    private func waitUntil(maxYields: Int = 200, condition: () -> Bool) async {
        for _ in 0..<maxYields {
            if condition() { return }
            await Task.yield()
        }
    }

    private func collectLabels(in view: NSView) -> [String] {
        collectLabelViews(in: view).map(\.stringValue)
    }

    private func collectLabelViews(in view: NSView) -> [NSTextField] {
        var result: [NSTextField] = []
        if let label = view as? NSTextField, !label.isHidden {
            result.append(label)
        }
        for subview in view.subviews where !subview.isHidden {
            result.append(contentsOf: collectLabelViews(in: subview))
        }
        return result
    }

    private func collectButtonTitles(in view: NSView) -> [String] {
        collectButtons(in: view).map(\.title)
    }

    private func collectButtons(in view: NSView) -> [NSButton] {
        var result: [NSButton] = []
        if let button = view as? NSButton, !button.isHidden {
            result.append(button)
        }
        for subview in view.subviews where !subview.isHidden {
            result.append(contentsOf: collectButtons(in: subview))
        }
        return result
    }

    private func collectPopUps(in view: NSView) -> [NSPopUpButton] {
        var result: [NSPopUpButton] = []
        if let popup = view as? NSPopUpButton, !popup.isHidden {
            result.append(popup)
        }
        for subview in view.subviews where !subview.isHidden {
            result.append(contentsOf: collectPopUps(in: subview))
        }
        return result
    }

    private func collectImageViews(in view: NSView) -> [NSImageView] {
        var result: [NSImageView] = []
        if let imageView = view as? NSImageView, !imageView.isHidden {
            result.append(imageView)
        }
        for subview in view.subviews where !subview.isHidden {
            result.append(contentsOf: collectImageViews(in: subview))
        }
        return result
    }

    private func collectViews<T: NSView>(ofType type: T.Type, in view: NSView) -> [T] {
        var result: [T] = []
        if let typed = view as? T, !typed.isHidden {
            result.append(typed)
        }
        for subview in view.subviews where !subview.isHidden {
            result.append(contentsOf: collectViews(ofType: type, in: subview))
        }
        return result
    }
}
