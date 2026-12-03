import AgentBottleContracts
import AppKit
import Foundation

@MainActor
protocol WorkspaceDetailDataSource: AnyObject {
    var workspaces: [Workspace] { get }
    func isOperationActive(for id: Workspace.ID) -> Bool
    func buildHistory(for id: Workspace.ID) async throws -> [BuildHistoryEntry]
    func liveBuildOutput(for id: Workspace.ID) -> [String]
    func hasInstalledToolVersionCommand(for id: Workspace.ID) async -> Bool
    func observeRuntimeDetails(for id: Workspace.ID) async throws -> WorkspaceRuntimeDetailsObservation
    func copyContainerID(for workspace: Workspace)
    func copyBuildLog(for workspace: Workspace, transcript: String)
}

extension WorkspaceDetailDataSource {
    func liveBuildOutput(for id: Workspace.ID) -> [String] { [] }
}

@MainActor
final class WorkspaceDetailViewController: ObservingViewController {
    private enum RuntimeDetailsState: Equatable {
        case idle
        case loading
        case loaded(WorkspaceRuntimeDetailsObservation)
        case unavailable
    }

    private struct RuntimeDetailsRequest: Equatable {
        let workspaceID: Workspace.ID
        let workspaceState: Workspace.WorkspaceState
        let refreshID: UUID
    }

    private enum ContentMode: Equatable {
        case notFound
        case workspace(showsError: Bool)
    }

    private struct ErrorSectionSignature: Equatable {
        let error: Workspace.WorkspaceError
        let hasBuildLog: Bool
        let isStillRunning: Bool
    }

    private struct TerminalSectionSignature: Equatable {
        let installedTerminals: Set<TerminalType>
        let appDefault: TerminalType
        let savedOverride: String?
    }

    private struct RuntimeSectionSignature: Equatable {
        let containerName: String
        let imageTag: String
        let baseImage: String
        let state: Workspace.WorkspaceState
        let lastObservedKernelRelease: String?
        let runtimeDetailsState: RuntimeDetailsState
        let hasBuildLog: Bool
        let isOperationActive: Bool
    }

    private struct InstalledToolSectionSignature: Equatable {
        let toolName: String
        let state: Workspace.WorkspaceState
        let lastObservedExecutablePath: String?
        let lastObservedToolVersion: String?
        let hasCapturedVersionCommand: Bool
        let runtimeDetailsState: RuntimeDetailsState
    }

    private let workspaceID: Workspace.ID
    private let recipeCatalog: RecipeCatalog
    private let recipeIconStore: RecipeIconStore
    private let dataSource: any WorkspaceDetailDataSource
    private let appSettings: AppSettings
    private let actionRouter: WorkspaceActionRouter
    private let desktopEffects: DesktopEffects
    private let installedTerminalsProvider: @MainActor () -> Set<TerminalType>

    let pageScrollView = PageScrollView()

    private var installedTerminals = Set<TerminalType>()
    private var buildHistoryEntries: [BuildHistoryEntry]?
    private var hasCapturedVersionCommand = false
    private var runtimeDetailsState: RuntimeDetailsState = .idle
    private var runtimeDetailsRefreshID = UUID()

    private var initialLoadTask: Task<Void, Never>?
    private var runtimeDetailsTask: Task<Void, Never>?
    private var runtimeDetailsSuspended = false
    private var buildHistoryUnavailable = false
    private var lastRuntimeRequest: RuntimeDetailsRequest?
    private var currentWorkspace: Workspace?

    private var activeContentMode: ContentMode?
    private var lastErrorSignature: ErrorSectionSignature?
    private var lastTerminalSignature: TerminalSectionSignature?
    private var lastTerminalMenuTitles: [String] = []
    private var lastRuntimeSignature: RuntimeSectionSignature?
    private var lastInstalledToolSignature: InstalledToolSectionSignature?

    private let headerView = WorkspaceDetailHeaderView()
    private let notFoundTitleView = PageTitleView(title: "Workspace")
    private lazy var notFoundView = EmptyStateView(
        symbolName: "shippingbox",
        title: "Workspace not found",
        description: "Return to Workspaces and choose another workspace."
    )

    private let errorSection = PageSectionView(title: "Error")
    private let errorKeyValues = KeyValueSectionView()

    private let projectAccessSection = PageSectionView(title: "Project access")
    private let projectFolderLabel = AppKitControls.bodyLabel("", monospaced: true, selectable: true)
    private let mountPointLabel = AppKitControls.bodyLabel("", monospaced: true, selectable: true)

    private let resourcesSection = PageSectionView(title: "Resources")
    private let cpuValueLabel = AppKitControls.bodyLabel("", selectable: true)
    private let memoryValueLabel = AppKitControls.bodyLabel("", selectable: true)

    private let terminalSection = PageSectionView(title: "Terminal")
    private let terminalPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var terminalPopupOptions: [TerminalType?] = []
    private var isProgrammaticTerminalUpdate = false

    private let runtimeSection = PageSectionView(title: "Runtime")
    private let runtimeKeyValues = KeyValueSectionView()

    private let toolSection = PageSectionView(title: "Tool")
    private let toolNameLabel = AppKitControls.bodyLabel("", selectable: true)
    private let toolCreatedLabel = AppKitControls.bodyLabel("", selectable: true)

    private let installedToolSection = PageSectionView(title: "Installed Tool")
    private let installedToolKeyValues = KeyValueSectionView()

    private let deleteSection = PageSectionView(title: "Delete")

    init(
        workspaceID: Workspace.ID,
        recipeCatalog: RecipeCatalog,
        recipeIconStore: RecipeIconStore,
        dataSource: any WorkspaceDetailDataSource,
        appSettings: AppSettings,
        actionRouter: WorkspaceActionRouter,
        desktopEffects: DesktopEffects,
        installedTerminalsProvider: @escaping @MainActor () -> Set<TerminalType> = {
            MacTerminalDetector.installedTerminals()
        }
    ) {
        self.workspaceID = workspaceID
        self.recipeCatalog = recipeCatalog
        self.recipeIconStore = recipeIconStore
        self.dataSource = dataSource
        self.appSettings = appSettings
        self.actionRouter = actionRouter
        self.desktopEffects = desktopEffects
        self.installedTerminalsProvider = installedTerminalsProvider
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    var renderedSectionViews: [PageSectionView] {
        pageScrollView.contentStack.arrangedSubviews.compactMap { $0 as? PageSectionView }
    }

    func sectionView(titled title: String) -> PageSectionView? {
        renderedSectionViews.first { $0.titleLabel.stringValue == title }
    }

    override func loadView() {
        pageScrollView.setFooter(nil)
        configurePersistentSections()
        view = pageScrollView
    }

    override func viewDidLoad() {
        installedTerminals = installedTerminalsProvider()
        super.viewDidLoad()
        beginInitialLoad()
    }

    override func viewWillAppear() {
        installedTerminals = installedTerminalsProvider()
        super.viewWillAppear()
        if initialLoadTask == nil && buildHistoryEntries == nil {
            beginInitialLoad()
        }
    }

    override func stopObserving() {
        super.stopObserving()
        initialLoadTask?.cancel()
        initialLoadTask = nil
        runtimeDetailsTask?.cancel()
        runtimeDetailsTask = nil
        lastRuntimeRequest = nil
    }

    func setRuntimeDetailsSuspended(_ suspended: Bool) {
        runtimeDetailsSuspended = suspended
        if suspended {
            runtimeDetailsTask?.cancel()
            runtimeDetailsTask = nil
            lastRuntimeRequest = nil
        } else {
            render()
        }
    }

    override func renderObservedState() {
        render()
    }

    private var hasBuildLog: Bool {
        buildHistoryUnavailable || buildHistoryEntries?.isEmpty == false || !dataSource.liveBuildOutput(for: workspaceID).isEmpty
    }

    private func configurePersistentSections() {
        errorSection.setContentView(errorKeyValues)

        projectFolderLabel.lineBreakMode = .byTruncatingMiddle
        projectFolderLabel.maximumNumberOfLines = 1
        projectFolderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let revealButton = ActionButton.borderless(
            symbolName: "arrow.forward.circle",
            toolTip: "Reveal in Finder",
            accessibilityLabel: "Reveal in Finder",
            onClick: { [weak self] in
                guard let id = self?.currentWorkspace?.id else { return }
                self?.actionRouter.submit(.revealWorkspace(id))
            }
        )
        let projectAccessKeyValues = KeyValueSectionView()
        projectAccessKeyValues.setRows([
            KeyValueRowView(
                label: "Project folder",
                valueView: AppKitControls.horizontalRow(spacing: 8, views: [projectFolderLabel, revealButton])
            ),
            KeyValueRowView(label: "Mount point", valueView: mountPointLabel),
        ])
        projectAccessSection.setContentView(projectAccessKeyValues)
        projectAccessSection.setFooterText("Tools can read and change this project folder and connect to the network.")

        let resourcesKeyValues = KeyValueSectionView()
        resourcesKeyValues.setRows([
            KeyValueRowView(label: "CPU cores", valueView: cpuValueLabel),
            KeyValueRowView(label: "Memory", valueView: memoryValueLabel),
        ])
        resourcesSection.setContentView(resourcesKeyValues)

        terminalPopup.setContentHuggingPriority(.required, for: .horizontal)
        terminalPopup.setAccessibilityLabel("Open sessions in")
        terminalPopup.target = self
        terminalPopup.action = #selector(handleTerminalOverrideChanged(_:))
        let terminalKeyValues = KeyValueSectionView()
        terminalKeyValues.setRows([
            KeyValueRowView(label: "Open sessions in", valueView: AppKitControls.leadingAligned(terminalPopup)),
        ])
        terminalSection.setContentView(terminalKeyValues)

        runtimeSection.setContentView(runtimeKeyValues)

        let toolKeyValues = KeyValueSectionView()
        toolKeyValues.setRows([
            KeyValueRowView(label: "Name", valueView: toolNameLabel),
            KeyValueRowView(label: "Created", valueView: toolCreatedLabel),
        ])
        toolSection.setContentView(toolKeyValues)

        installedToolSection.setContentView(installedToolKeyValues)

        let deleteButton = ActionButton.push(
            title: "Delete Workspace",
            destructive: true,
            onClick: { [weak self] in
                guard let workspace = self?.currentWorkspace else { return }
                self?.confirmDelete(workspace: workspace)
            }
        )
        deleteSection.setContentView(AppKitControls.leadingAligned(deleteButton))
        deleteSection.setFooterText("Deleting removes the Workspace and everything installed inside it. Your project folder is untouched.")
    }

    private func beginInitialLoad() {
        initialLoadTask?.cancel()
        initialLoadTask = Task { [weak self] in
            guard let self else { return }
            installedTerminals = installedTerminalsProvider()
            do {
                let entries = try await dataSource.buildHistory(for: workspaceID)
                guard !Task.isCancelled else { return }
                buildHistoryEntries = entries
                buildHistoryUnavailable = false
            } catch {
                guard !Task.isCancelled else { return }
                buildHistoryUnavailable = true
            }
            initialLoadTask = nil
            render()
        }
    }

    private func triggerRuntimeDetailsIfNeeded(for workspace: Workspace) {
        guard !runtimeDetailsSuspended else { return }
        let request = RuntimeDetailsRequest(
            workspaceID: workspace.id,
            workspaceState: workspace.state,
            refreshID: runtimeDetailsRefreshID
        )
        guard lastRuntimeRequest != request else { return }
        lastRuntimeRequest = request

        runtimeDetailsTask?.cancel()
        runtimeDetailsTask = Task { [weak self] in
            guard let self else { return }
            let hasVersion = await dataSource.hasInstalledToolVersionCommand(for: workspace.id)
            guard !Task.isCancelled else { return }
            hasCapturedVersionCommand = hasVersion

            let currentWorkspace = dataSource.workspaces.first(where: { $0.id == workspaceID }) ?? workspace
            guard currentWorkspace.state == .running else {
                runtimeDetailsState = .idle
                applyWorkspacePresentation(for: currentWorkspace)
                runtimeDetailsTask = nil
                return
            }

            runtimeDetailsState = .loading
            applyWorkspacePresentation(for: currentWorkspace)

            do {
                let observationResult = try await dataSource.observeRuntimeDetails(for: workspace.id)
                guard !Task.isCancelled else { return }
                runtimeDetailsState = .loaded(observationResult)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                runtimeDetailsState = .unavailable
            }
            if let latestWorkspace = dataSource.workspaces.first(where: { $0.id == workspaceID }) {
                applyWorkspacePresentation(for: latestWorkspace)
            }
            runtimeDetailsTask = nil
        }
    }

    private func render() {
        guard let workspace = dataSource.workspaces.first(where: { $0.id == workspaceID }) else {
            currentWorkspace = nil
            lastRuntimeRequest = nil
            runtimeDetailsTask?.cancel()
            runtimeDetailsTask = nil
            if activeContentMode != .notFound {
                activeContentMode = .notFound
                pageScrollView.setHeader(notFoundTitleView)
                pageScrollView.setContentViews([notFoundView])
            }
            return
        }

        applyWorkspacePresentation(for: workspace)
        triggerRuntimeDetailsIfNeeded(for: workspace)
    }

    private func applyWorkspacePresentation(for workspace: Workspace) {
        currentWorkspace = workspace

        let recipe = recipeCatalog.recipe(id: workspace.recipeID)
        let appDefaultTerminal = appSettings.defaultTerminal
        let isOperationActive = dataSource.isOperationActive(for: workspace.id)

        let showsError: Bool
        if case .error = workspace.state {
            showsError = true
        } else {
            showsError = false
        }

        let desiredMode: ContentMode = .workspace(showsError: showsError)
        if activeContentMode != desiredMode {
            activeContentMode = desiredMode
            pageScrollView.setHeader(headerView)

            var sections: [NSView] = []
            if showsError {
                sections.append(errorSection)
            }
            sections.append(contentsOf: [
                projectAccessSection,
                resourcesSection,
                terminalSection,
                runtimeSection,
                toolSection,
                installedToolSection,
                deleteSection,
            ])
            pageScrollView.setContentViews(sections)
        }

        let icon = recipe.flatMap { recipeIconStore.image(for: $0) }
        headerView.update(workspace: workspace, recipe: recipe, icon: icon)

        if case .error(let workspaceError) = workspace.state {
            updateErrorSection(workspaceError: workspaceError, isStillRunning: workspace.hasRunningContainer)
        } else {
            lastErrorSignature = nil
        }

        updateProjectAccessAndResources(workspace: workspace)
        updateTerminalSection(workspace: workspace, appDefault: appDefaultTerminal)
        updateRuntimeSection(workspace: workspace, isOperationActive: isOperationActive)
        updateToolSection(workspace: workspace, recipe: recipe)
        updateInstalledToolSection(workspace: workspace, recipe: recipe)
    }

    private func updateErrorSection(workspaceError: Workspace.WorkspaceError, isStillRunning: Bool) {
        let signature = ErrorSectionSignature(error: workspaceError, hasBuildLog: hasBuildLog, isStillRunning: isStillRunning)
        guard lastErrorSignature != signature else { return }
        lastErrorSignature = signature

        let status = isStillRunning ? "Failed · Workspace still running" : "Failed"
        var views: [NSView] = [AppKitControls.bodyLabel(status, color: .systemRed)]
        if hasBuildLog {
            views.append(ActionButton.borderless(
                title: "View build log",
                tintColor: .controlAccentColor,
                font: NSFont.preferredFont(forTextStyle: .body),
                onClick: { [weak self] in
                    guard let self, let workspace = self.currentWorkspace else { return }
                    self.presentBuildLogSheet(for: workspace)
                }
            ))
        }

        errorKeyValues.setRows([
            KeyValueRowView(label: "Status", valueView: AppKitControls.horizontalRow(spacing: 8, views: views)),
        ])

        let reasonText = workspaceError.failureReason ?? workspaceError.errorDescription ?? "An error occurred."
        let footerStack = NSStackView()
        footerStack.orientation = .vertical
        footerStack.alignment = .leading
        footerStack.spacing = 4
        footerStack.addArrangedSubview(AppKitControls.footnoteLabel(reasonText))
        if let recovery = workspaceError.recoverySuggestion {
            footerStack.addArrangedSubview(AppKitControls.footnoteLabel(recovery))
        }
        errorSection.setFooterView(footerStack)
    }

    private func updateProjectAccessAndResources(workspace: Workspace) {
        let abbreviatedPath = abbreviatedHomePath(workspace.projectPath)
        if projectFolderLabel.stringValue != abbreviatedPath {
            projectFolderLabel.stringValue = abbreviatedPath
        }
        if projectFolderLabel.toolTip != workspace.projectPath.path {
            projectFolderLabel.toolTip = workspace.projectPath.path
        }
        if mountPointLabel.stringValue != workspace.mountPoint {
            mountPointLabel.stringValue = workspace.mountPoint
        }

        let cpuText = "\(workspace.cpus)"
        if cpuValueLabel.stringValue != cpuText {
            cpuValueLabel.stringValue = cpuText
        }
        let memoryText = memoryDisplayText(workspace.memoryMB)
        if memoryValueLabel.stringValue != memoryText {
            memoryValueLabel.stringValue = memoryText
        }
    }

    private func updateTerminalSection(workspace: Workspace, appDefault: TerminalType) {
        let signature = TerminalSectionSignature(
            installedTerminals: installedTerminals,
            appDefault: appDefault,
            savedOverride: workspace.terminalOverride
        )
        guard lastTerminalSignature != signature else { return }
        lastTerminalSignature = signature

        let savedTerminal = workspace.terminalOverride.flatMap(TerminalType.init(rawValue:))
        let resolved = TerminalResolver.resolve(
            oneOffTerminal: nil,
            workspaceOverride: workspace.terminalOverride,
            appDefault: appDefault,
            installedTerminals: installedTerminals
        )
        let savedIsUnavailable = savedTerminal.map { !installedTerminals.contains($0) } ?? false

        var options: [(title: String, value: TerminalType?)] = [
            ("Use app default (\(appDefault.displayName))", nil),
        ]
        for terminal in TerminalType.allCases where installedTerminals.contains(terminal) {
            options.append((terminal.displayName, terminal))
        }
        if savedIsUnavailable, let savedTerminal {
            options.append((savedTerminal.displayName, savedTerminal))
        }

        terminalPopupOptions = options.map(\.value)
        let menuTitles = options.map(\.title)
        if lastTerminalMenuTitles != menuTitles {
            lastTerminalMenuTitles = menuTitles
            isProgrammaticTerminalUpdate = true
            terminalPopup.removeAllItems()
            for title in menuTitles {
                terminalPopup.addItem(withTitle: title)
            }
            isProgrammaticTerminalUpdate = false
        }

        if let selectedIndex = terminalPopupOptions.firstIndex(of: savedTerminal),
           terminalPopup.indexOfSelectedItem != selectedIndex {
            isProgrammaticTerminalUpdate = true
            terminalPopup.selectItem(at: selectedIndex)
            isProgrammaticTerminalUpdate = false
        }

        if savedIsUnavailable {
            let warningLabel = AppKitControls.footnoteLabel(
                "\(savedTerminal?.displayName ?? "") is unavailable. \(resolved.terminal.displayName) will be used until you reinstall it.",
                color: .systemOrange
            )
            terminalSection.setFooterView(warningLabel)
        } else {
            terminalSection.setFooterView(nil)
        }
    }

    private func updateRuntimeSection(workspace: Workspace, isOperationActive: Bool) {
        let signature = RuntimeSectionSignature(
            containerName: workspace.containerName,
            imageTag: workspace.imageTag,
            baseImage: workspace.baseImage,
            state: workspace.state,
            lastObservedKernelRelease: workspace.lastObservedKernelRelease,
            runtimeDetailsState: runtimeDetailsState,
            hasBuildLog: hasBuildLog,
            isOperationActive: isOperationActive
        )
        guard lastRuntimeSignature != signature else { return }
        lastRuntimeSignature = signature

        let idLabel = AppKitControls.bodyLabel(workspace.containerName, color: .labelColor, monospaced: true, selectable: true)
        idLabel.lineBreakMode = .byTruncatingMiddle
        idLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        idLabel.toolTip = workspace.containerName
        let copyButton = ActionButton.borderless(
            symbolName: "doc.on.doc",
            toolTip: "Copy container ID",
            accessibilityLabel: "Copy container ID",
            onClick: { [weak self] in
                guard let self, let workspace = self.currentWorkspace else { return }
                self.dataSource.copyContainerID(for: workspace)
            }
        )

        var rows: [NSView] = [
            KeyValueRowView(
                label: "Container ID",
                valueView: AppKitControls.horizontalRow(spacing: 8, views: [idLabel, copyButton])
            ),
            KeyValueRowView(label: "Image", value: workspace.imageTag, monospaced: true, selectable: true),
            KeyValueRowView(label: "Base image", value: workspace.baseImage, monospaced: true, selectable: true),
            KeyValueRowView(label: "Linux kernel", valueView: makeKernelVersionView(for: workspace)),
        ]

        if workspace.state == .running {
            let refreshButton = ActionButton.borderless(
                title: "Refresh runtime details",
                tintColor: .controlAccentColor,
                font: NSFont.preferredFont(forTextStyle: .body),
                onClick: { [weak self] in
                    guard let self, let workspace = self.currentWorkspace else { return }
                    self.runtimeDetailsRefreshID = UUID()
                    self.triggerRuntimeDetailsIfNeeded(for: workspace)
                }
            )
            refreshButton.isEnabled = !isOperationActive
            rows.append(KeyValueRowView(label: "Observed values", valueView: refreshButton))
        }

        if !workspace.state.isError && hasBuildLog {
            let logButton = ActionButton.borderless(
                title: "View build log",
                tintColor: .controlAccentColor,
                font: NSFont.preferredFont(forTextStyle: .body),
                onClick: { [weak self] in
                    guard let self, let workspace = self.currentWorkspace else { return }
                    self.presentBuildLogSheet(for: workspace)
                }
            )
            rows.append(KeyValueRowView(label: "Build history", valueView: logButton))
        }

        runtimeKeyValues.setRows(rows)
    }

    private func updateToolSection(workspace: Workspace, recipe: BuildRecipe?) {
        let name = recipe?.metadata.name ?? workspace.fallbackToolName
        if toolNameLabel.stringValue != name {
            toolNameLabel.stringValue = name
        }
        let createdText = createdDateString(workspace.createdAt)
        if toolCreatedLabel.stringValue != createdText {
            toolCreatedLabel.stringValue = createdText
        }
    }

    private func updateInstalledToolSection(workspace: Workspace, recipe: BuildRecipe?) {
        let toolName = recipe?.metadata.name ?? workspace.fallbackToolName
        let signature = InstalledToolSectionSignature(
            toolName: toolName,
            state: workspace.state,
            lastObservedExecutablePath: workspace.lastObservedExecutablePath,
            lastObservedToolVersion: workspace.lastObservedToolVersion,
            hasCapturedVersionCommand: hasCapturedVersionCommand,
            runtimeDetailsState: runtimeDetailsState
        )
        guard lastInstalledToolSignature != signature else { return }
        lastInstalledToolSignature = signature

        var rows: [NSView] = [
            KeyValueRowView(label: "Name", value: toolName, selectable: true),
        ]

        if workspace.state == .running {
            let executableView: NSView
            switch runtimeDetailsState {
            case .idle, .loading:
                executableView = AppKitControls.smallSpinner()
            case .loaded(let observationResult):
                switch observationResult.executablePath {
                case .available(let path):
                    let pathLabel = AppKitControls.bodyLabel(path, color: .labelColor, monospaced: true, selectable: true)
                    pathLabel.lineBreakMode = .byTruncatingMiddle
                    pathLabel.maximumNumberOfLines = 1
                    pathLabel.toolTip = path
                    executableView = pathLabel
                case .unavailable:
                    executableView = AppKitControls.bodyLabel("Unavailable", color: .secondaryLabelColor)
                }
            case .unavailable:
                executableView = AppKitControls.bodyLabel("Unavailable", color: .secondaryLabelColor)
            }
            rows.append(KeyValueRowView(label: "Executable path", valueView: executableView))

            let versionView: NSView
            if hasCapturedVersionCommand {
                switch runtimeDetailsState {
                case .idle, .loading:
                    versionView = AppKitControls.smallSpinner()
                case .loaded(let observationResult):
                    switch observationResult.toolVersion {
                    case .available(let version):
                        versionView = AppKitControls.bodyLabel(version, color: .labelColor)
                    case .notReported:
                        versionView = AppKitControls.bodyLabel("Not reported", color: .secondaryLabelColor)
                    case .unavailable:
                        versionView = AppKitControls.bodyLabel("Unavailable", color: .secondaryLabelColor)
                    }
                case .unavailable:
                    versionView = AppKitControls.bodyLabel("Unavailable", color: .secondaryLabelColor)
                }
            } else {
                versionView = AppKitControls.bodyLabel("Not reported", color: .secondaryLabelColor)
            }
            rows.append(KeyValueRowView(label: "Version", valueView: versionView))
        } else {
            rows.append(KeyValueRowView(
                label: "Executable path",
                valueView: makeLastObservedView(workspace.lastObservedExecutablePath)
            ))
            let versionView: NSView = hasCapturedVersionCommand
                ? makeLastObservedView(workspace.lastObservedToolVersion)
                : AppKitControls.bodyLabel("Not reported", color: .secondaryLabelColor)
            rows.append(KeyValueRowView(label: "Version", valueView: versionView))
        }

        installedToolKeyValues.setRows(rows)
        configureInstalledToolFooter(section: installedToolSection, workspace: workspace, hasVersionCommand: hasCapturedVersionCommand)
    }

    private func makeKernelVersionView(for workspace: Workspace) -> NSView {
        if workspace.state == .running {
            switch runtimeDetailsState {
            case .idle, .loading:
                return AppKitControls.smallSpinner()
            case .loaded(let observationResult):
                switch observationResult.kernel {
                case .available(let release):
                    return AppKitControls.bodyLabel(release, color: .labelColor, monospaced: true, selectable: true)
                case .unavailable:
                    return AppKitControls.bodyLabel("Unavailable", color: .secondaryLabelColor)
                }
            case .unavailable:
                return AppKitControls.bodyLabel("Unavailable", color: .secondaryLabelColor)
            }
        } else if let release = workspace.lastObservedKernelRelease {
            return AppKitControls.bodyLabel("\(release) (Last Observed)", color: .labelColor, monospaced: true, selectable: true)
        } else {
            return AppKitControls.bodyLabel("Unavailable", color: .secondaryLabelColor)
        }
    }

    private func configureInstalledToolFooter(
        section: PageSectionView,
        workspace: Workspace,
        hasVersionCommand: Bool
    ) {
        switch workspace.state {
        case .running:
            if case .loaded(let observationResult) = runtimeDetailsState {
                var lines: [String] = []
                if case .unavailable(let error) = observationResult.executablePath {
                    lines.append("Executable path: \(error.localizedDescription) \(error.recoverySuggestion ?? "Refresh runtime details.")")
                }
                if hasVersionCommand, case .unavailable(let error) = observationResult.toolVersion {
                    lines.append("Version: \(error.localizedDescription) \(error.recoverySuggestion ?? "Refresh runtime details.")")
                }
                if lines.isEmpty {
                    section.setFooterView(nil)
                } else {
                    section.setFooterText(lines.joined(separator: "\n"))
                }
            } else if case .unavailable = runtimeDetailsState {
                section.setFooterText("Runtime details could not be checked. Confirm that the Workspace is running, then refresh runtime details.")
            } else {
                section.setFooterView(nil)
            }
        case .stopped:
            section.setFooterView(nil)
        case .creating, .starting, .stopping, .installing:
            section.setFooterText(
                hasVersionCommand
                    ? "The executable path and installed version will be available after the Workspace is running."
                    : "The executable path will be available after the Workspace is running."
            )
        case .error:
            section.setFooterText(
                hasVersionCommand
                    ? "Resolve the Workspace error and start it to locate the executable path and check the installed version."
                    : "Resolve the Workspace error and start it to locate the executable path."
            )
        }
    }

    private func makeLastObservedView(_ value: String?) -> NSView {
        guard let value else {
            return AppKitControls.bodyLabel("Unavailable", color: .secondaryLabelColor)
        }
        return AppKitControls.bodyLabel("\(value) (Last Observed)", color: .labelColor, monospaced: true, selectable: true)
    }

    private func presentBuildLogSheet(for workspace: Workspace) {
        let sheet = WorkspaceBuildLogSheetController(
            workspace: workspace,
            initialEntries: buildHistoryEntries,
            loadHistory: { [weak self] in
                guard let self else { return [] }
                let loaded = try await dataSource.buildHistory(for: workspace.id)
                buildHistoryEntries = loaded
                buildHistoryUnavailable = false
                return loaded
            },
            liveOutput: { [weak self] in self?.dataSource.liveBuildOutput(for: workspace.id) ?? [] },
            onCopyAll: { [weak self] transcript in
                self?.dataSource.copyBuildLog(for: workspace, transcript: transcript)
            }
        )
        presentAsSheet(sheet)
    }

    private func confirmDelete(workspace: Workspace) {
        desktopEffects.presentDestructiveSheetAlert(
            "Delete Workspace",
            "This will remove the Workspace and all installed content. Your project folder will not be affected.",
            "Delete Workspace",
            "Cancel"
        ) { [weak actionRouter] in
            actionRouter?.submit(.delete(workspace.id))
        }
    }

    @objc private func handleTerminalOverrideChanged(_ sender: Any?) {
        guard !isProgrammaticTerminalUpdate else { return }
        let selectedIndex = terminalPopup.indexOfSelectedItem
        guard terminalPopupOptions.indices.contains(selectedIndex) else { return }
        if let terminal = terminalPopupOptions[selectedIndex] {
            actionRouter.submit(.persistTerminal(workspaceID, terminal: terminal))
        } else {
            actionRouter.submit(.clearTerminal(workspaceID))
        }
    }

    private func createdDateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

@MainActor
private final class WorkspaceDetailHeaderView: NSView {
    private let tileView = WorkspaceRecipeTileView(
        recipe: nil,
        icon: nil,
        fallbackReference: "",
        state: nil,
        size: 40
    )
    private let nameLabel = NSTextField(labelWithString: "")
    private let stateLabel = NSTextField(labelWithString: "")
    private let refLabel = NSTextField(labelWithString: "")
    private let ageLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func update(workspace: Workspace, recipe: BuildRecipe?, icon: NSImage?) {
        tileView.update(
            recipe: recipe,
            icon: icon,
            fallbackReference: workspace.recipeID,
            state: workspace.state
        )

        if nameLabel.stringValue != workspace.name {
            nameLabel.stringValue = workspace.name
        }
        let stateText = workspace.state.displayName
        if stateLabel.stringValue != stateText {
            stateLabel.stringValue = stateText
        }
        if stateLabel.textColor != workspace.state.statusColor {
            stateLabel.textColor = workspace.state.statusColor
        }

        let refText = recipe?.metadata.name ?? workspace.fallbackToolName
        if refLabel.stringValue != refText {
            refLabel.stringValue = refText
        }

        let relativeAge = RelativeDateTimeFormatter().string(for: workspace.createdAt) ?? ""
        let ageText = "Created \(relativeAge)"
        if ageLabel.stringValue != ageText {
            ageLabel.stringValue = ageText
        }
    }

    private func setupViews() {
        nameLabel.font = NSFont.systemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize,
            weight: .medium
        )
        nameLabel.textColor = .labelColor

        stateLabel.font = NSFont.preferredFont(forTextStyle: .body)

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .firstBaseline
        topRow.spacing = 4
        topRow.addArrangedSubview(nameLabel)
        topRow.addArrangedSubview(AppKitControls.separatorDot())
        topRow.addArrangedSubview(stateLabel)

        let calloutFont = NSFont.preferredFont(forTextStyle: .callout)
        refLabel.font = calloutFont
        refLabel.textColor = .secondaryLabelColor

        ageLabel.font = calloutFont
        ageLabel.textColor = .tertiaryLabelColor

        let bottomRow = NSStackView()
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .firstBaseline
        bottomRow.spacing = 4
        bottomRow.addArrangedSubview(refLabel)
        bottomRow.addArrangedSubview(AppKitControls.separatorDot(font: calloutFont))
        bottomRow.addArrangedSubview(ageLabel)

        let textColumn = NSStackView()
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 4
        textColumn.addArrangedSubview(topRow)
        textColumn.addArrangedSubview(bottomRow)

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 16
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addArrangedSubview(tileView)
        header.addArrangedSubview(textColumn)

        addSubview(header)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.bottomAnchor.constraint(equalTo: bottomAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
}
