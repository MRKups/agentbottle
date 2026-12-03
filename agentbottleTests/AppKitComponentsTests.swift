import AgentBottleContracts
import AppKit
import Observation
import Testing

@MainActor
@Observable
private final class TimeoutActionState {
    var isActive = false
}

@MainActor
@Observable
private final class MockCreationProgressSource: WorkspaceCreationProgressSource {
    var progressByWorkspaceID: [Workspace.ID: WorkspaceBuildProgress] = [:]
    var liveOutputByWorkspaceID: [Workspace.ID: [String]] = [:]
    var persistedWorkspaceIDs: Set<Workspace.ID> = []

    func progress(for workspaceID: Workspace.ID) -> WorkspaceBuildProgress? {
        progressByWorkspaceID[workspaceID]
    }

    func liveBuildOutput(for workspaceID: Workspace.ID) -> [String] {
        liveOutputByWorkspaceID[workspaceID] ?? []
    }

    func hasWorkspace(id: Workspace.ID) -> Bool {
        persistedWorkspaceIDs.contains(id)
    }
}

@MainActor
@Suite struct AppKitComponentsTests {
    @Test func appCopyIsNotSelectableWhileTechnicalValuesCanOptIn() throws {
        let section = PageSectionView(title: "Runtime")
        section.setContentView(KeyValueRowView(label: "Status", value: "Ready"))
        section.setFooterText("Runtime healthy.")
        let views: [NSView] = [
            PageTitleView(title: "System", subtitle: "Runtime status"),
            section,
            EmptyStateView(symbolName: "shippingbox", title: "Nothing here", description: "Choose a tool."),
            RecipeProviderNotice.makeLabel(),
        ]

        for view in views {
            let labels = collectViews(ofType: NSTextField.self, in: view)
            #expect(!labels.isEmpty)
            for label in labels {
                #expect(!label.isSelectable, "\(label.stringValue)")
            }
        }

        let pathRow = KeyValueRowView(label: "Binary", value: "/usr/local/bin/container", selectable: true)
        let valueLabel = try #require(pathRow.valueView as? NSTextField)
        #expect(valueLabel.isSelectable)
        #expect(!pathRow.titleLabel.isSelectable)
    }

    @Test func appAlertCopyIsNotSelectableButAnAccessoryCanOptIn() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 350),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let alert = NSAlert()
        alert.messageText = "Workspace not ready"
        alert.informativeText = "Wait for setup to finish."
        alert.addButton(withTitle: "OK")
        let accessory = AppKitControls.bodyLabel("/workspace", monospaced: true, selectable: true)
        alert.accessoryView = accessory

        AppAlertPresentation.beginSheet(alert, for: window) { _ in }
        defer { window.endSheet(alert.window) }

        let contentView = try #require(alert.window.contentView)
        let labels = collectViews(ofType: NSTextField.self, in: contentView).filter { $0 !== accessory }
        #expect(Set(labels.map(\.stringValue)) == [alert.messageText, alert.informativeText])
        #expect(labels.allSatisfy { !$0.isSelectable })
        #expect(accessory.isSelectable)
    }

    @Test func workspaceActionMenuBuilderMatchesCardDetailAndActiveRulesAndFiresClosures() {
        let workspace = Workspace(
            id: UUID(),
            name: "Menu Test",
            state: .running,
            recipeID: "claude-code",
            projectPath: URL(fileURLWithPath: "/tmp/menu-test"),
            imageTag: "agentbottle/claude-code:1",
            baseImage: "ubuntu:26.04"
        )

        var submittedActions: [WorkspaceAction] = []
        var openedDetails = 0
        var requestedDeletes = 0

        let cardMenu = WorkspaceActionMenuBuilder.makeMenu(
            for: workspace,
            isOperationActive: false,
            onSubmit: { submittedActions.append($0) },
            onOpenDetails: { openedDetails += 1 },
            onRequestDelete: { requestedDeletes += 1 }
        )
        let cardTitles = cardMenu.items.map { $0.isSeparatorItem ? "-" : $0.title }
        #expect(cardTitles == [
            "Stop Workspace",
            "Open agent",
            "Open shell",
            "-",
            "Workspace settings",
            "-",
            "Reveal in Finder",
            "Copy connect command",
            "-",
            "Delete Workspace",
        ])

        if let settingsItem = cardMenu.items.first(where: { $0.title == "Workspace settings" }),
           let action = settingsItem.action {
            _ = settingsItem.target?.perform(action, with: settingsItem)
        }
        if let deleteItem = cardMenu.items.first(where: { $0.title == "Delete Workspace" }),
           let action = deleteItem.action {
            _ = deleteItem.target?.perform(action, with: deleteItem)
        }
        if let stopItem = cardMenu.items.first(where: { $0.title == "Stop Workspace" }),
           let action = stopItem.action {
            _ = stopItem.target?.perform(action, with: stopItem)
        }

        #expect(openedDetails == 1)
        #expect(requestedDeletes == 1)
        #expect(submittedActions.count == 1)

        let detailMenu = WorkspaceActionMenuBuilder.makeMenu(
            for: workspace,
            isOperationActive: true,
            onSubmit: { _ in },
            onOpenDetails: nil,
            onRequestDelete: {}
        )
        let detailTitles = detailMenu.items.map { $0.isSeparatorItem ? "-" : $0.title }
        #expect(detailTitles == ["Reveal in Finder", "Copy connect command"])
    }

    @Test func timeoutSheetViewControllerRendersDiagnosticsHidesRecreateWhenUnavailableAndObservesActiveState() async {
        let actionState = TimeoutActionState()
        let diagnostic = ReadinessAttemptDiagnostic(
            phase: ReadinessPhase(
                attempt: 2,
                maxAttempts: 5,
                elapsed: 1.5,
                stage: .waitingForBoot,
                message: "VM booting"
            )
        )
        let recoveryWithRecreate = WorkspaceLifecycleRecovery(
            workspaceID: UUID(),
            operationID: UUID(),
            context: .creation,
            error: .readinessTimedOut(reason: "Timed out waiting for readiness"),
            canRecreate: true,
            readinessDiagnostics: [diagnostic]
        )

        var retried = 0
        var recreated = 0
        var cancelled = 0

        let sheet = TimeoutSheetViewController(
            recovery: recoveryWithRecreate,
            isActionActive: { actionState.isActive },
            onRetry: { retried += 1 },
            onRecreate: { recreated += 1 },
            onCancel: { cancelled += 1 }
        )
        sheet.loadViewIfNeeded()

        #expect(sheet.recreateButton.isHidden == false)
        #expect(sheet.diagnosticsTextView?.string == "Attempt 2/5, 1.5s: VM booting")
        #expect(sheet.retryButton.isEnabled == true)
        #expect(sheet.cancelButton.isEnabled == true)

        sheet.retryButton.performClick(nil)
        sheet.recreateButton.performClick(nil)
        sheet.cancelButton.performClick(nil)
        #expect(retried == 1)
        #expect(recreated == 1)
        #expect(cancelled == 1)

        sheet.stopObserving()

        let startRecovery = WorkspaceLifecycleRecovery(
            workspaceID: UUID(),
            operationID: UUID(),
            context: .start,
            error: .readinessTimedOut(reason: "Boot timed out"),
            canRecreate: false,
            readinessDiagnostics: []
        )
        let nonRecreateSheet = TimeoutSheetViewController(
            recovery: startRecovery,
            isActionActive: { actionState.isActive },
            onRetry: {},
            onRecreate: {},
            onCancel: {}
        )
        nonRecreateSheet.loadViewIfNeeded()
        #expect(nonRecreateSheet.recreateButton.isHidden == true)
        #expect(nonRecreateSheet.diagnosticsTextView == nil)
        nonRecreateSheet.stopObserving()
    }

    @Test func emptyStateViewRendersContentAndFiresAction() throws {
        var clicks = 0
        let empty = EmptyStateView(
            symbolName: "shippingbox",
            title: "Nothing Here",
            description: "Add something to get started.",
            buttonTitle: "Browse Catalog",
            onAction: { clicks += 1 }
        )
        empty.layoutSubtreeIfNeeded()

        let labels = collectLabels(in: empty)
        #expect(labels.contains("Nothing Here"))
        #expect(labels.contains("Add something to get started."))

        let button = try #require(collectButtons(in: empty).first { $0.title == "Browse Catalog" })
        button.performClick(nil)
        #expect(clicks == 1)

        let staticEmpty = EmptyStateView(
            symbolName: "shippingbox",
            title: "Static",
            description: "No action.",
            centerVertically: true
        )
        #expect(collectButtons(in: staticEmpty).isEmpty)
    }

    @Test func logTranscriptViewSetsMonospaceSelectableReadOnlyText() {
        let logView = LogTranscriptView(
            fontTextStyle: .caption1,
            borderType: .bezelBorder,
            drawsBackground: true
        )
        logView.setText("first line\nsecond line")

        #expect(logView.textView.isEditable == false)
        #expect(logView.textView.isSelectable == true)
        #expect(logView.textView.string == "first line\nsecond line")
        #expect(logView.scrollView.documentView === logView.textView)
    }

    @Test func savedBuildLogSimplifiesBuildKitOutputAndCopiesTheCapturedDetails() throws {
        let workspace = Workspace(
            id: UUID(),
            name: "Fixture",
            state: .stopped,
            recipeID: "opencode",
            projectPath: URL(fileURLWithPath: "/tmp/build-log-fixture"),
            imageTag: "agentbottle/opencode:fixture",
            baseImage: "ubuntu:26.04"
        )
        let operationID = UUID()
        let output = """
        #7 [internal] load .dockerignore
        #7 DONE 0.0s
        #8 0.043 #42 is part of the installer output
        #8 ERROR: npm install exited 1
        """
        let savedEntries = [
            BuildHistoryEntry(
                workspaceID: workspace.id,
                operationID: operationID,
                level: .info,
                category: .build,
                message: "#6 CACHED"
            ),
            BuildHistoryEntry(
                workspaceID: workspace.id,
                operationID: operationID,
                level: .error,
                category: .build,
                message: output
            ),
        ]
        var copiedText: String?
        let controller = WorkspaceBuildLogSheetController(
            workspace: workspace,
            initialEntries: savedEntries,
            loadHistory: { savedEntries },
            onCopyAll: { copiedText = $0 }
        )
        let log = try #require(collectViews(ofType: LogTranscriptView.self, in: controller.view).first)
        #expect(log.textView.string.split(separator: "\n").count == 2)
        #expect(log.textView.string.hasSuffix("#42 is part of the installer output\nERROR: npm install exited 1"))

        let copy = try #require(collectButtons(in: controller.view).first { $0.title == "Copy all" })
        copy.performClick(nil)
        #expect(copiedText?.contains("#6 CACHED") == true)
        #expect(copiedText?.contains(output) == true)
    }

    @Test func accessibilityDisplayPreferencesTracksProviderPostsNotificationAndStops() {
        @MainActor final class FlagBox {
            var enabled = false
        }

        @MainActor final class NotificationCounter: NSObject {
            var count = 0

            @objc func record(_ notification: Notification) {
                count += 1
            }
        }

        let box = FlagBox()
        let workspaceCenter = NotificationCenter()
        let appCenter = NotificationCenter()
        let counter = NotificationCounter()
        appCenter.addObserver(
            counter,
            selector: #selector(NotificationCounter.record(_:)),
            name: AccessibilityDisplayPreferences.didChangeNotification,
            object: nil
        )
        defer { appCenter.removeObserver(counter) }

        let prefs = AccessibilityDisplayPreferences(
            provider: { box.enabled },
            workspaceNotificationCenter: workspaceCenter,
            appNotificationCenter: appCenter
        )
        defer { prefs.stop() }

        #expect(prefs.reduceTransparency == false)
        prefs.refresh()
        #expect(counter.count == 0)

        box.enabled = true
        prefs.refresh()
        #expect(prefs.reduceTransparency == true)
        #expect(counter.count == 1)

        prefs.refresh()
        #expect(counter.count == 1)
    }

    @Test func catalogCardAndLinkButtonSupportKeyboardActivationFocusAndShowsHostAccessibility() throws {
        let recipe = BuildRecipe(
            id: "claude-code",
            metadata: RecipeMetadata(
                name: "Claude Code",
                summary: "AI coding agent",
                iconTint: "#D97757",
                projectURL: "https://www.example.com/claude"
            ),
            build: RecipeBuild(script: ":\n"),
            launch: ["claude"]
        )

        var selectedCount = 0
        let card = CatalogRecipeCardView(recipe: recipe, icon: nil, onSelect: { selectedCount += 1 })
        #expect(card.acceptsFirstResponder == true)

        let returnEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        let spaceEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        ))

        card.keyDown(with: returnEvent)
        card.keyDown(with: spaceEvent)
        #expect(selectedCount == 2)

        let link = try #require(CatalogExternalLink.available(for: recipe).first)
        var openedURLs: [URL] = []
        let linkButton = CatalogExternalLinkButton(
            link: link,
            tint: .systemOrange,
            showsHost: true,
            onOpen: { openedURLs.append($0) }
        )
        #expect(linkButton.acceptsFirstResponder == true)
        #expect(linkButton.accessibilityLabel() == "Homepage example.com")

        linkButton.showsHost = false
        #expect(linkButton.accessibilityLabel() == "Homepage")

        linkButton.keyDown(with: returnEvent)
        linkButton.keyDown(with: spaceEvent)
        #expect(openedURLs == [link.destination, link.destination])
    }

    @Test func catalogRecipeCardHasOneMouseTarget() throws {
        let recipe = BuildRecipe(
            id: "claude-code",
            metadata: RecipeMetadata(name: "Claude Code", summary: "AI coding agent"),
            build: RecipeBuild(script: ":\n"),
            launch: ["claude"]
        )
        let card = CatalogRecipeCardView(recipe: recipe, icon: nil, onSelect: {})
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 100))
        card.frame = NSRect(x: 20, y: 14, width: 360, height: 72)
        host.addSubview(card)
        host.layoutSubtreeIfNeeded()

        let labels = collectViews(ofType: NSTextField.self, in: card)
        #expect(Set(labels.map(\.stringValue)) == [recipe.metadata.name, recipe.metadata.summary])
        #expect(labels.allSatisfy { !$0.isSelectable })

        let tile = try #require(collectViews(ofType: RecipeTileView.self, in: card).first)
        let content: [NSView] = [tile, card.chevronView] + labels
        for view in content {
            #expect(!view.bounds.isEmpty)
            let center = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
            #expect(host.hitTest(view.convert(center, to: host)) === card)
        }
        #expect(host.hitTest(NSPoint(x: card.frame.minX + 4, y: card.frame.midY)) === card)
        #expect(host.hitTest(NSPoint(x: card.frame.minX - 4, y: card.frame.midY)) === host)
    }

    @Test func wrapFlowViewWrapsMultipleLinkPillsWithoutStretching() throws {
        let codex = BuildRecipe(
            id: "codex",
            metadata: RecipeMetadata(
                name: "Codex CLI",
                summary: "OpenAI terminal coding agent",
                projectURL: "https://openai.com/codex/",
                sourceRepoURL: "https://github.com/openai/codex",
                docsURL: "https://developers.openai.com/codex/cli/"
            ),
            build: RecipeBuild(script: ":\n"),
            launch: ["codex"]
        )

        let buttons = CatalogExternalLink.available(for: codex).map { link in
            CatalogExternalLinkButton(link: link, tint: .controlAccentColor, showsHost: true, onOpen: { _ in })
        }
        #expect(buttons.count == 3)

        let flow = WrapFlowView(horizontalSpacing: 8, verticalSpacing: 8)
        flow.setViews(buttons)

        flow.frame = NSRect(x: 0, y: 0, width: 460, height: 120)
        flow.layoutSubtreeIfNeeded()
        let firstButtonHeight = try #require(buttons.first?.fittingSize.height)
        #expect(flow.intrinsicContentSize.height > firstButtonHeight * 1.5)
        for button in buttons {
            #expect(button.frame.width <= button.fittingSize.width + 1)
        }

        flow.frame = NSRect(x: 0, y: 0, width: 800, height: 120)
        flow.layoutSubtreeIfNeeded()
        #expect(flow.intrinsicContentSize.height <= firstButtonHeight + 1)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 240))
        window.contentView = host
        host.addSubview(flow)
        NSLayoutConstraint.activate([
            flow.topAnchor.constraint(equalTo: host.topAnchor),
            flow.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            flow.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        ])
        window.layoutIfNeeded()
        #expect(flow.intrinsicContentSize.height > firstButtonHeight * 1.5)
    }

    @Test(arguments: [false, true])
    func createWorkspaceSheetBuildsMemoryChoicesAndUnlocksAfterFailure(isLocal: Bool) async throws {
        let recipe = BuildRecipe(
            id: isLocal ? "local-00000000-0000-4000-8000-000000000000" : "codex",
            metadata: RecipeMetadata(name: "Test Agent", summary: "Test tool"),
            build: RecipeBuild(script: ":\n"),
            launch: ["example"]
        )
        let hostSnapshot = HostSystemSnapshot(
            hostname: "mac.local",
            username: "tester",
            osVersion: "macOS 26.5",
            cpuCount: 8,
            memoryGB: 48,
            usableWorkspaceMemoryMB: 32_768,
            appVersion: "1.0.0",
            buildNumber: "1",
            architecture: "Apple Silicon (ARM64)",
            appDataURL: nil
        )
        let desktopEffects = DesktopEffects(
            copyToClipboard: { _ in },
            openURL: { _ in },
            revealInFinder: { _ in },
            presentSheetAlert: { _, _, _, _, _ in },
            selectProjectFolder: { _, completion in
                completion(URL(fileURLWithPath: "/tmp/demo-project"))
            }
        )
        let actionRouter = WorkspaceActionRouter()
        let controller = CreateWorkspaceSheetViewController(
            recipe: recipe,
            recipeIconStore: RecipeIconStore(),
            actionRouter: actionRouter,
            desktopEffects: desktopEffects,
            hostSnapshot: hostSnapshot,
            onDismiss: {}
        )
        defer { controller.stopObserving() }

        let sheetWindow = NSWindow(contentViewController: controller)
        #expect(sheetWindow.canBecomeKey == true)
        #expect(sheetWindow.styleMask.contains(.titled))

        controller.loadViewIfNeeded()
        sheetWindow.layoutIfNeeded()

        let chooseButton = try #require(collectButtons(in: controller.view).first { $0.title == "Choose" })
        let cancelButton = try #require(collectButtons(in: controller.view).first { $0.title == "Cancel" })
        let createButton = try #require(collectButtons(in: controller.view).first { $0.title == "Create Workspace" })
        let memoryPopup = try #require(collectViews(ofType: NSPopUpButton.self, in: controller.view).first)

        let memoryTitles = memoryPopup.itemTitles
        #expect(memoryTitles.contains("2 GB"))
        #expect(memoryTitles.contains("4 GB"))
        #expect(memoryTitles.contains("8 GB"))
        #expect(memoryTitles.contains("16 GB"))
        #expect(cancelButton.isEnabled)
        #expect(!createButton.isEnabled)

        chooseButton.performClick(nil)
        let nameField = try #require(
            collectViews(ofType: NSTextField.self, in: controller.view).first { $0.isEditable }
        )
        #expect(nameField.stringValue == "demo-project")
        #expect(collectViews(ofType: NSTextField.self, in: controller.view).filter(\.isSelectable) == [nameField])
        #expect(createButton.isEnabled)

        actionRouter.presentCreateWorkspace(for: recipe)
        createButton.performClick(nil)
        #expect(controller.isCreating == true)
        sheetWindow.layoutIfNeeded()
        #expect(collectButtons(in: controller.view).first { $0.title == "Cancel" } == nil)
        #expect(collectButtons(in: controller.view).first { $0.title == "Create Workspace" } == nil)

        let request = try #require(actionRouter.activeRequests.first)
        if case .create(let input) = request.action {
            #expect(input.recipeID == recipe.id)
        } else {
            Issue.record("Expected the wizard to submit a create action")
        }
        await actionRouter.perform(
            request,
            executor: ThrowingCreateExecutor(error: Workspace.WorkspaceError.containerCreateFailed(reason: "Simulated create failure"))
        )

        await waitUntil {
            !controller.isCreating && collectButtons(in: controller.view).contains { $0.title == "Edit Settings" }
        }
        sheetWindow.layoutIfNeeded()

        #expect(controller.isCreating == false)
        #expect(actionRouter.errorAlert == nil)
        #expect(actionRouter.creationFailure?.message == "Failed to create Workspace: Simulated create failure")

        let editSettingsButton = try #require(
            collectButtons(in: controller.view).first { $0.title == "Edit Settings" }
        )
        editSettingsButton.performClick(nil)
        sheetWindow.layoutIfNeeded()

        let restoredCancel = try #require(collectButtons(in: controller.view).first { $0.title == "Cancel" })
        let restoredCreate = try #require(collectButtons(in: controller.view).first { $0.title == "Create Workspace" })
        #expect(restoredCancel.isEnabled == true)
        #expect(restoredCreate.isEnabled == true)
    }

    @Test func createWorkspaceSheetStreamsProgressStagesAndShowsDetailedFailureDiagnostics() async throws {
        let recipe = BuildRecipe(
            id: "opencode",
            metadata: RecipeMetadata(name: "OpenCode", summary: "Open source AI coding agent"),
            build: RecipeBuild(script: ":\n"),
            launch: ["opencode"]
        )
        let hostSnapshot = HostSystemSnapshot(
            hostname: "mac.local",
            username: "tester",
            osVersion: "macOS 26.5",
            cpuCount: 8,
            memoryGB: 48,
            usableWorkspaceMemoryMB: 32_768,
            appVersion: "1.0.0",
            buildNumber: "1",
            architecture: "Apple Silicon (ARM64)",
            appDataURL: nil
        )
        var copiedTexts: [String] = []
        let desktopEffects = DesktopEffects(
            copyToClipboard: { copiedTexts.append($0) },
            openURL: { _ in },
            revealInFinder: { _ in },
            presentSheetAlert: { _, _, _, _, _ in },
            selectProjectFolder: { _, completion in
                completion(URL(fileURLWithPath: "/tmp/live-progress-project"))
            }
        )
        let progressSource = MockCreationProgressSource()
        let actionRouter = WorkspaceActionRouter()
        actionRouter.presentCreateWorkspace(for: recipe)

        let controller = CreateWorkspaceSheetViewController(
            recipe: recipe,
            recipeIconStore: RecipeIconStore(),
            actionRouter: actionRouter,
            desktopEffects: desktopEffects,
            progressSource: progressSource,
            hostSnapshot: hostSnapshot,
            onDismiss: {}
        )
        defer { controller.stopObserving() }

        let sheetWindow = NSWindow(contentViewController: controller)
        controller.loadViewIfNeeded()
        sheetWindow.layoutIfNeeded()

        let chooseButton = try #require(collectButtons(in: controller.view).first { $0.title == "Choose" })
        chooseButton.performClick(nil)
        let createButton = try #require(collectButtons(in: controller.view).first { $0.title == "Create Workspace" })
        createButton.performClick(nil)
        sheetWindow.layoutIfNeeded()

        let initialRequest = try #require(actionRouter.activeRequests.first)
        guard case .create(let input) = initialRequest.action else {
            Issue.record("Expected create action")
            return
        }
        let workspaceID = input.workspaceID
        let operationID = UUID()

        let executor = GatedFailingExecutor(
            error: Workspace.WorkspaceError.containerCommandFailed(
                command: "container build",
                reason: "#1 [resolver] fetching image...ubuntu:26.04\n#2 ERROR: npm install exited 1"
            )
        )
        let performTask = Task {
            await actionRouter.perform(initialRequest, executor: executor)
        }
        await executor.waitForStart()

        progressSource.persistedWorkspaceIDs.insert(workspaceID)
        progressSource.progressByWorkspaceID[workspaceID] = WorkspaceBuildProgress(
            workspaceID: workspaceID,
            operationID: operationID,
            stage: .buildingImage
        )
        progressSource.liveOutputByWorkspaceID[workspaceID] = [
            "#1 [resolver] fetching image...ubuntu:26.04",
            "#1 DONE 0.0s",
            "#2 [linux/arm64 1/2] RUN npm install",
            "#2 0.042 npm ERR! code E404",
            "#2 0.043",
        ]

        let liveLog = try #require(collectViews(ofType: LogTranscriptView.self, in: controller.view).first)
        await waitUntil {
            liveLog.textView.string.contains("npm ERR! code E404")
                && collectLabels(in: controller.view).contains { $0.contains("Step 2 of 6") }
        }
        #expect(liveLog.textView.string == "[linux/arm64 1/2] RUN npm install\nnpm ERR! code E404")
        sheetWindow.layoutIfNeeded()

        let progressBar = try #require(
            collectViews(ofType: NSProgressIndicator.self, in: controller.view).first { $0.style == .bar }
        )
        #expect(abs(progressBar.doubleValue - WorkspaceBuildStage.buildingImage.fraction) < 0.001)
        #expect(collectLabels(in: controller.view).contains("Building tool environment..."))

        executor.failNow()
        await performTask.value

        await waitUntil {
            !controller.isCreating && collectButtons(in: controller.view).contains { $0.title == "Retry" }
        }
        sheetWindow.layoutIfNeeded()

        let visibleLabels = collectLabels(in: controller.view)
        #expect(visibleLabels.contains("Could not create live-progress-project"))
        #expect(visibleLabels.contains("Failed during Building tool environment"))
        #expect(visibleLabels.contains("Image build failed."))
        #expect(liveLog.textView.string.hasSuffix("Image build failed.\nERROR: npm install exited 1"))
        #expect(visibleLabels.contains { $0.contains("Stopped at step 2 of 6") })
        let selectableLabels = collectViews(ofType: NSTextField.self, in: controller.view).filter(\.isSelectable)
        #expect(selectableLabels.isEmpty)

        let copyButton = try #require(collectButtons(in: controller.view).first { $0.title == "Copy log" })
        copyButton.performClick(nil)
        #expect(copiedTexts.count == 1)
        #expect(copiedTexts[0].contains("Stage: Building tool environment"))
        #expect(copiedTexts[0].contains("Error: Command failed: #1 [resolver]"))
        #expect(copiedTexts[0].contains("#2 0.042 npm ERR! code E404"))

        // Retry with persisted workspace uses .retryStart(workspaceID).
        let retryButton = try #require(collectButtons(in: controller.view).first { $0.title == "Retry" })
        retryButton.performClick(nil)
        let retryRequest = try #require(actionRouter.activeRequests.first)
        if case .retryStart(let retriedID) = retryRequest.action {
            #expect(retriedID == workspaceID)
        } else {
            Issue.record("Expected .retryStart for persisted failed Workspace")
        }

        await actionRouter.perform(
            retryRequest,
            executor: ThrowingCreateExecutor(error: Workspace.WorkspaceError.containerCreateFailed(reason: "Second failure"))
        )
        await waitUntil {
            !controller.isCreating && collectButtons(in: controller.view).contains { $0.title == "Retry" }
        }

        // Removing workspace from persisted store causes next Retry to submit a fresh .create.
        progressSource.persistedWorkspaceIDs.remove(workspaceID)
        let secondRetryButton = try #require(collectButtons(in: controller.view).first { $0.title == "Retry" })
        secondRetryButton.performClick(nil)
        let recreateRequest = try #require(actionRouter.activeRequests.first)
        if case .create(let newInput) = recreateRequest.action {
            #expect(newInput.workspaceID != workspaceID)
        } else {
            Issue.record("Expected fresh .create when failed Workspace was not persisted")
        }
    }

    @Test func hostSystemSnapshotFormatsVersionWithGitCommitAndFallsBackToBuildNumber() {
        let withCommit = HostSystemSnapshot(
            hostname: "mac.local",
            username: "tester",
            osVersion: "macOS 26.5",
            cpuCount: 8,
            memoryGB: 48,
            usableWorkspaceMemoryMB: 32_768,
            appVersion: "1.0.0",
            buildNumber: "1",
            gitCommit: "2f84994",
            architecture: "Apple Silicon (ARM64)",
            appDataURL: nil
        )
        #expect(withCommit.versionSuffix == "2f84994")
        #expect(withCommit.formattedAppVersion == "1.0.0 (2f84994)")

        let withoutCommit = HostSystemSnapshot(
            hostname: "mac.local",
            username: "tester",
            osVersion: "macOS 26.5",
            cpuCount: 8,
            memoryGB: 48,
            usableWorkspaceMemoryMB: 32_768,
            appVersion: "1.0.0",
            buildNumber: "1",
            gitCommit: nil,
            architecture: "Apple Silicon (ARM64)",
            appDataURL: nil
        )
        #expect(withoutCommit.versionSuffix == "1")
        #expect(withoutCommit.formattedAppVersion == "1.0.0 (1)")

        let whitespaceCommit = HostSystemSnapshot(
            hostname: "mac.local",
            username: "tester",
            osVersion: "macOS 26.5",
            cpuCount: 8,
            memoryGB: 48,
            usableWorkspaceMemoryMB: 32_768,
            appVersion: "1.0.0",
            buildNumber: "1",
            gitCommit: "  \n ",
            architecture: "Apple Silicon (ARM64)",
            appDataURL: nil
        )
        #expect(whitespaceCommit.versionSuffix == "1")
        #expect(whitespaceCommit.formattedAppVersion == "1.0.0 (1)")
    }

    @Test func twoColumnCardGridViewCollapsesToSingleColumnWhenNarrowAndRestoresTwoColumnsWhenWide() {
        let grid = TwoColumnCardGridView()
        let first = NSView()
        let second = NSView()
        let third = NSView()
        for card in [first, second, third] {
            card.translatesAutoresizingMaskIntoConstraints = false
            card.heightAnchor.constraint(equalToConstant: 40).isActive = true
        }
        grid.setCards([first, second, third])

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1120, height: 300))
        window.contentView = host
        host.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: host.topAnchor),
            grid.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        ])

        window.layoutIfNeeded()
        window.layoutIfNeeded()
        #expect(grid.currentColumnCount == 2)
        #expect(grid.stackView.arrangedSubviews.count == 2)
        let firstFrame = first.convert(first.bounds, to: host)
        let secondFrame = second.convert(second.bounds, to: host)
        let thirdFrame = third.convert(third.bounds, to: host)
        #expect(secondFrame.minX > firstFrame.maxX)
        #expect(abs(thirdFrame.minX - firstFrame.minX) <= 1)
        #expect(thirdFrame.maxY < firstFrame.minY)
        for card in [first, second, third] {
            #expect(abs(card.frame.width - 360) <= 1)
        }

        window.setContentSize(NSSize(width: 760, height: 300))
        window.layoutIfNeeded()
        window.layoutIfNeeded()
        #expect(grid.currentColumnCount == 2)
        #expect(grid.stackView.arrangedSubviews.count == 2)
        for card in [first, second, third] {
            #expect(abs(card.frame.width - 360) <= 1)
        }

        window.setContentSize(NSSize(width: 600, height: 300))
        window.layoutIfNeeded()
        window.layoutIfNeeded()
        #expect(grid.currentColumnCount == 1)
        #expect(grid.stackView.arrangedSubviews.count == 3)
        #expect(grid.stackView.arrangedSubviews[0] === first)
        #expect(grid.stackView.arrangedSubviews[1] === second)
        #expect(grid.stackView.arrangedSubviews[2] === third)
        for card in [first, second, third] {
            #expect(abs(card.frame.width - 360) <= 1)
        }

        window.setContentSize(NSSize(width: 380, height: 300))
        window.layoutIfNeeded()
        window.layoutIfNeeded()
        #expect(grid.currentColumnCount == 1)
        for card in [first, second, third] {
            #expect(abs(card.frame.width - 360) <= 1)
        }

        window.setContentSize(NSSize(width: 760, height: 300))
        window.layoutIfNeeded()
        window.layoutIfNeeded()
        #expect(grid.currentColumnCount == 2)
        #expect(grid.stackView.arrangedSubviews.count == 2)
        let firstRow = grid.stackView.arrangedSubviews[0] as? NSStackView
        #expect(firstRow?.arrangedSubviews.first === first)
        #expect(firstRow?.arrangedSubviews.last === second)
        for card in [first, second, third] {
            #expect(abs(card.frame.width - 360) <= 1)
        }
    }

    @Test(arguments: [false, true])
    func keyValueRowKeepsItsValueVisibleWhileReflowing(isLoading: Bool) {
        let row = isLoading
            ? KeyValueRowView(label: "Linux kernel", labelWidth: 180, valueView: AppKitControls.smallSpinner())
            : KeyValueRowView(label: "Container binary", value: "/usr/local/bin/container", labelWidth: 180)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        window.contentView = host
        host.addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: host.topAnchor, constant: 12),
            row.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),
        ])

        window.layoutIfNeeded()
        #expect(row.titleLabel.frame.maxX < row.valueView.frame.minX)
        let wideValue = row.valueView.alignmentRect(forFrame: row.valueView.frame)
        #expect(!wideValue.isEmpty && row.bounds.contains(wideValue))

        window.setContentSize(NSSize(width: 340, height: 200))
        window.layoutIfNeeded()
        window.layoutIfNeeded()
        let title = row.titleLabel.alignmentRect(forFrame: row.titleLabel.frame)
        let value = row.valueView.alignmentRect(forFrame: row.valueView.frame)
        #expect(abs(title.minX - value.minX) <= 1)
        #expect(!title.intersects(value))
        #expect(!value.isEmpty && row.bounds.contains(value))
    }

    @Test func recipeDetailReflowsAndKeepsLinksUsable() throws {
        let recipe = BuildRecipe(
            id: "local-00000000-0000-4000-8000-000000000000",
            metadata: RecipeMetadata(
                name: "Codex CLI",
                summary: "OpenAI terminal coding agent",
                projectURL: "https://openai.com/codex/",
                sourceRepoURL: "https://github.com/openai/codex",
                docsURL: "https://learn.chatgpt.com/docs/codex/cli"
            ),
            build: RecipeBuild(script: ":\n"),
            launch: ["codex"]
        )

        let controller = RecipeDetailViewController(
            recipe: recipe,
            recipeIconStore: RecipeIconStore(),
            desktopEffects: DesktopEffects(
                copyToClipboard: { _ in },
                openURL: { _ in },
                revealInFinder: { _ in },
                presentSheetAlert: { _, _, _, _, _ in }
            )
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.loadViewIfNeeded()
        window.layoutIfNeeded()

        let labels = collectViews(ofType: NSTextField.self, in: controller.view)
        let name = try #require(labels.first { $0.stringValue == recipe.metadata.name })
        let summary = try #require(labels.first { $0.stringValue == recipe.metadata.summary })
        let linkButtons = collectViews(ofType: CatalogExternalLinkButton.self, in: controller.view)
        #expect(linkButtons.count == 3)
        let buttonTitles = collectButtons(in: controller.view).map(\.title)
        #expect(!buttonTitles.contains("Create Workspace"))
        #expect(!buttonTitles.contains("Remove Recipe…"))

        for width: CGFloat in [960, 420] {
            window.setContentSize(NSSize(width: width, height: 700))
            window.layoutIfNeeded()
            window.layoutIfNeeded()
            let nameFrame = name.convert(name.bounds, to: controller.view)
            let summaryFrame = summary.convert(summary.bounds, to: controller.view)
            if width == 420 {
                #expect(nameFrame.minY > summaryFrame.maxY)
            } else {
                #expect(nameFrame.maxX < summaryFrame.minX)
            }
            for button in linkButtons {
                let frame = button.convert(button.bounds, to: controller.view)
                #expect(!frame.isEmpty)
                #expect(abs(frame.height - button.fittingSize.height) <= 1)
                #expect(frame.minX >= 0 && frame.maxX <= width)
            }
        }
    }

    @Test func pageScrollViewUsesFluidMarginsAndKeepsTheFooterOutsideTheScroller() throws {
        let withToolbar = PageScrollView()
        #expect(!withToolbar.scrollView.automaticallyAdjustsContentInsets)
        #expect(withToolbar.scrollView.contentInsets.top == 50)

        let scroll = PageScrollView(hasToolbar: false)
        #expect(!scroll.scrollView.automaticallyAdjustsContentInsets)
        #expect(scroll.scrollView.contentInsets.top == 16)
        let document = try #require(scroll.scrollView.documentView)
        #expect(document.isFlipped)
        let header = PageTitleView(title: "Workspaces")
        scroll.setHeader(header)
        let section = PageSectionView(title: "Runtime")
        section.setContentView(KeyValueRowView(label: "Status", value: "Ready"))
        scroll.setContentViews([section])
        let footer = AppKitControls.footnoteLabel("Catalog information")
        scroll.setFooter(footer)
        #expect(header.isDescendant(of: document))
        #expect(section.isDescendant(of: document))
        #expect(footer.isDescendant(of: scroll))
        #expect(!footer.isDescendant(of: document))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 600))
        window.contentView = host
        scroll.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: host.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        ])

        for width in [CGFloat(1200), CGFloat(760), CGFloat(420)] {
            window.setContentSize(NSSize(width: width, height: 600))
            window.layoutIfNeeded()
            window.layoutIfNeeded()

            let viewportWidth = scroll.scrollView.contentView.bounds.width
            let canvasFrame = scroll.contentStack.convert(scroll.contentStack.bounds, to: scroll.scrollView.contentView)
            #expect(abs(canvasFrame.minX - 24) <= 1)
            #expect(abs(canvasFrame.width - (viewportWidth - 48)) <= 1)
            #expect(abs(canvasFrame.minX - (viewportWidth - canvasFrame.maxX)) <= 1)
        }

        scroll.setHeader(nil)
        scroll.setContentViews([])
        scroll.setFooter(nil)
        #expect(header.superview == nil)
        #expect(section.superview == nil)
        #expect(footer.superview == nil)
    }

    private func waitUntil(maxYields: Int = 200, condition: () -> Bool) async {
        for _ in 0..<maxYields {
            if condition() { return }
            await Task.yield()
        }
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

    private func collectLabels(in view: NSView) -> [String] {
        var result: [String] = []
        if let label = view as? NSTextField, !label.isHidden {
            result.append(label.stringValue)
        }
        for subview in view.subviews where !subview.isHidden {
            result.append(contentsOf: collectLabels(in: subview))
        }
        return result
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
}

@MainActor
private final class ThrowingCreateExecutor: WorkspaceActionExecuting {
    private let error: any Error

    init(error: any Error) {
        self.error = error
    }

    func execute(_ action: WorkspaceAction) async throws -> WorkspaceActionExecution {
        throw error
    }
}

@MainActor
private final class GatedFailingExecutor: WorkspaceActionExecuting {
    private let error: any Error
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeContinuation: CheckedContinuation<Void, Never>?

    init(error: any Error) {
        self.error = error
    }

    func execute(_ action: WorkspaceAction) async throws -> WorkspaceActionExecution {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            resumeContinuation = continuation
        }
        throw error
    }

    func waitForStart() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func failNow() {
        resumeContinuation?.resume()
        resumeContinuation = nil
    }
}
