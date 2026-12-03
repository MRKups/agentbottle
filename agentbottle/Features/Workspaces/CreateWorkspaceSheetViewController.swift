import AgentBottleContracts
import AppKit
import Foundation

@MainActor
protocol WorkspaceCreationProgressSource: AnyObject {
    func progress(for workspaceID: Workspace.ID) -> WorkspaceBuildProgress?
    func liveBuildOutput(for workspaceID: Workspace.ID) -> [String]
    func hasWorkspace(id: Workspace.ID) -> Bool
}

@MainActor
final class CreateWorkspaceSheetViewController: ObservingViewController, NSTextFieldDelegate {
    private enum SheetMode: Equatable {
        case form
        case creating
        case failed(WorkspaceActionRouter.CreationFailure)
    }

    private static let creationStages: [WorkspaceBuildStage] = [
        .preparingBuild,
        .buildingImage,
        .creatingWorkspace,
        .startingWorkspace,
        .waitingForVM,
        .checkingTool,
    ]
    private static let sentinelWorkspaceID = UUID()

    private let recipe: BuildRecipe
    private let recipeIconStore: RecipeIconStore
    private let actionRouter: WorkspaceActionRouter
    private let desktopEffects: DesktopEffects
    private weak var progressSource: (any WorkspaceCreationProgressSource)?
    private let onDismiss: @MainActor () -> Void

    private let maxHostCPUs: Int
    private let maxHostMemoryMB: Int
    private var projectPath: URL?
    private var workspaceName = ""
    private var cpus: Int
    private var memoryMB: Int
    private var creationRequestID: UUID?
    private var creationWorkspaceID: Workspace.ID?
    private var creationStartedAt: Date?
    private var frozenElapsedSeconds: Int?
    private var activeStage: WorkspaceBuildStage = .preparingBuild
    private var stageStartedAt: [WorkspaceBuildStage: Date] = [:]
    private var completedStageDurations: [WorkspaceBuildStage: Int] = [:]
    private var observedBuildLines: [String] = []
    private var lastRenderedLogText: String?
    private var elapsedTimerTask: Task<Void, Never>?
    private var cpuChoices: [Int] = []
    private var memoryChoices: [Int] = []

    // Header views
    private let headerTitleLabel = NSTextField(labelWithString: "")
    private let headerSubtitleLabel = NSTextField(labelWithString: "")

    // Body switcher
    private let bodyContainer = NSView()
    private var formScrollView = NSScrollView()
    private var progressScrollView = NSScrollView()

    // Form views
    private let folderPathLabel = NSTextField(labelWithString: "Choose a project folder")
    private var chooseFolderButton: ActionButton?
    private let nameField = NSTextField()
    private let cpuSegmentedControl = NSSegmentedControl()
    private let memoryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let receiptView: CatalogCreationReceiptView

    // Progress and failure views
    private let statusHeaderSlot = NSView()
    private let progressBar = NSProgressIndicator()
    private let errorSummarySurface = InsetSurfaceView(
        cornerRadius: 10,
        borderAlpha: 0.28,
        contentInsets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
    )
    private let errorHeadlineLabel = AppKitControls.wrappingLabel()
    private let errorRecoveryLabel = AppKitControls.wrappingLabel()
    private var stageRows: [WorkspaceBuildStage: CreationStageRowView] = [:]
    private var copyLogButton: ActionButton?
    private let buildLogView = LogTranscriptView(
        fontTextStyle: .caption1,
        borderType: .noBorder,
        drawsBackground: false,
        textContainerInset: NSSize(width: 8, height: 8)
    )

    // Footer views
    private let formFooterRow = NSStackView()
    private let reasonLabel = AppKitControls.wrappingLabel()
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let createButton = NSButton(title: "Create Workspace", target: nil, action: nil)

    private let creatingFooterRow = NSStackView()
    private let creatingSpinner = AppKitControls.smallSpinner(startAnimating: false)
    private let creatingStageLabel = NSTextField(labelWithString: "")
    private let creatingStepAndElapsedLabel = NSTextField(labelWithString: "")

    private let failedFooterRow = NSStackView()
    private let failedFooterLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton(title: "Close", target: nil, action: nil)
    private let editSettingsButton = NSButton(title: "Edit Settings", target: nil, action: nil)
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)

    init(
        recipe: BuildRecipe,
        recipeIconStore: RecipeIconStore,
        actionRouter: WorkspaceActionRouter,
        desktopEffects: DesktopEffects,
        progressSource: (any WorkspaceCreationProgressSource)? = nil,
        hostSnapshot: HostSystemSnapshot = .current(),
        onDismiss: @escaping @MainActor () -> Void
    ) {
        self.recipe = recipe
        self.recipeIconStore = recipeIconStore
        self.actionRouter = actionRouter
        self.desktopEffects = desktopEffects
        self.progressSource = progressSource
        self.onDismiss = onDismiss

        let hostCPUs = hostSnapshot.usableWorkspaceCPUs
        let hostMemoryMB = max(Workspace.minMemoryGB * 1_024, hostSnapshot.usableWorkspaceMemoryMB)
        self.maxHostCPUs = hostCPUs
        self.maxHostMemoryMB = hostMemoryMB

        let cpuMaximum = min(recipe.resources.cpu.max, hostCPUs)
        let initialCPU = min(max(recipe.resources.cpu.defaultValue, recipe.resources.cpu.min), cpuMaximum)
        self.cpus = initialCPU

        let memoryDefault = recipe.resources.memory.defaultMemory?.megabytes ?? Workspace.defaultMemoryGB * 1_024
        let memoryMinimum = recipe.resources.memory.minimumMemory?.megabytes ?? Workspace.minMemoryGB * 1_024
        let memoryMaximum = min(
            recipe.resources.memory.maximumMemory?.megabytes ?? hostMemoryMB,
            hostMemoryMB
        )
        let initialMemory = min(max(memoryDefault, memoryMinimum), memoryMaximum)
        self.memoryMB = initialMemory
        self.receiptView = CatalogCreationReceiptView(recipe: recipe)

        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    var isCreating: Bool {
        let activeRequests = actionRouter.activeRequests
        guard let creationRequestID else { return false }
        return activeRequests.contains { $0.id == creationRequestID }
    }

    private var currentFailure: WorkspaceActionRouter.CreationFailure? {
        let failure = actionRouter.creationFailure
        guard let creationRequestID, let failure, failure.requestID == creationRequestID else {
            return nil
        }
        return failure
    }

    private var normalizedWorkspaceName: String? {
        Workspace.normalizedWorkspaceName(workspaceName)
    }

    private var cpuRange: ClosedRange<Int>? {
        let upperBound = min(recipe.resources.cpu.max, maxHostCPUs)
        guard recipe.resources.cpu.min <= upperBound else { return nil }
        return recipe.resources.cpu.min...upperBound
    }

    private var memoryRange: ClosedRange<Int>? {
        let lowerBound = recipe.resources.memory.minimumMemory?.megabytes ?? Workspace.minMemoryGB * 1_024
        let upperBound = min(
            recipe.resources.memory.maximumMemory?.megabytes ?? maxHostMemoryMB,
            maxHostMemoryMB
        )
        guard lowerBound <= upperBound else { return nil }
        return lowerBound...upperBound
    }

    private var isFormValid: Bool {
        projectPath != nil
            && normalizedWorkspaceName != nil
            && cpuRange?.contains(cpus) == true
            && memoryRange?.contains(memoryMB) == true
    }

    private var reason: String? {
        if cpuRange == nil || memoryRange == nil {
            "This Mac does not have enough capacity to run this tool."
        } else if projectPath == nil {
            "Choose a project folder to continue."
        } else if normalizedWorkspaceName == nil {
            "Enter a workspace name to continue."
        } else {
            nil
        }
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let header = makeHeaderView()
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        formScrollView = makeBodyScrollView()
        progressScrollView = makeProgressScrollView()
        bodyContainer.addSubview(formScrollView)
        bodyContainer.addSubview(progressScrollView)

        let divider = HairlineDivider.make()
        let footer = makeFooterView()

        root.addSubview(header)
        root.addSubview(bodyContainer)
        root.addSubview(divider)
        root.addSubview(footer)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: 620),
            root.widthAnchor.constraint(lessThanOrEqualToConstant: 720),
            root.heightAnchor.constraint(greaterThanOrEqualToConstant: 420),

            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            bodyContainer.topAnchor.constraint(equalTo: header.bottomAnchor),
            bodyContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bodyContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            formScrollView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            formScrollView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            formScrollView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            formScrollView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),

            progressScrollView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            progressScrollView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            progressScrollView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            progressScrollView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),

            divider.topAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            footer.topAnchor.constraint(equalTo: divider.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        let idealWidth = root.widthAnchor.constraint(equalToConstant: 660)
        idealWidth.priority = NSLayoutConstraint.Priority(750)
        idealWidth.isActive = true

        let idealHeight = root.heightAnchor.constraint(equalToConstant: 520)
        idealHeight.priority = NSLayoutConstraint.Priority(750)
        idealHeight.isActive = true

        view = root
        syncUIState()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        syncElapsedTicker(needsTicker: false)
    }

    override func stopObserving() {
        super.stopObserving()
        syncElapsedTicker(needsTicker: false)
    }

    override func renderObservedState() {
        syncUIState()
    }

    private func makeHeaderView() -> NSView {
        let tile = RecipeTileView(
            recipe: recipe,
            icon: recipeIconStore.image(for: recipe),
            size: 44
        )
        tile.setContentHuggingPriority(.required, for: .horizontal)
        tile.setContentCompressionResistancePriority(.required, for: .horizontal)

        headerTitleLabel.font = NSFont.preferredFont(forTextStyle: .headline)
        headerTitleLabel.textColor = .labelColor
        headerTitleLabel.lineBreakMode = .byTruncatingTail
        headerTitleLabel.maximumNumberOfLines = 1
        headerTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        headerSubtitleLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        headerSubtitleLabel.textColor = .secondaryLabelColor
        headerSubtitleLabel.lineBreakMode = .byTruncatingMiddle
        headerSubtitleLabel.maximumNumberOfLines = 1
        headerSubtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textColumn = NSStackView()
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 2
        textColumn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textColumn.addArrangedSubview(headerTitleLabel)
        textColumn.addArrangedSubview(headerSubtitleLabel)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(tile)
        row.addArrangedSubview(textColumn)

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            row.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),
        ])
        return container
    }

    private func makeBodyScrollView() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false

        let inputsColumn = makeInputsColumn()
        receiptView.translatesAutoresizingMaskIntoConstraints = false

        let bodyRow = NSStackView()
        bodyRow.orientation = .horizontal
        bodyRow.alignment = .top
        bodyRow.spacing = 20
        bodyRow.translatesAutoresizingMaskIntoConstraints = false
        bodyRow.addArrangedSubview(inputsColumn)
        bodyRow.addArrangedSubview(receiptView)

        document.addSubview(bodyRow)
        scroll.documentView = document

        let minDocumentHeight = document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor)
        minDocumentHeight.priority = .defaultLow

        NSLayoutConstraint.activate([
            inputsColumn.widthAnchor.constraint(greaterThanOrEqualToConstant: 310),
            receiptView.widthAnchor.constraint(equalToConstant: 250),

            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            minDocumentHeight,

            bodyRow.topAnchor.constraint(equalTo: document.topAnchor, constant: 4),
            bodyRow.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -18),
            bodyRow.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 20),
            bodyRow.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -20),
        ])

        return scroll
    }

    private func makeProgressScrollView() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.isHidden = true

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false

        configureProgressHeaderControls()
        let stageChecklistSurface = makeStageChecklistSurface()
        let buildOutputSection = makeBuildOutputSection()

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(statusHeaderSlot)
        contentStack.addArrangedSubview(stageChecklistSurface)
        contentStack.addArrangedSubview(buildOutputSection)

        NSLayoutConstraint.activate([
            statusHeaderSlot.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            stageChecklistSurface.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            buildOutputSection.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
        ])

        document.addSubview(contentStack)
        scroll.documentView = document

        let minDocumentHeight = document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor)
        minDocumentHeight.priority = .defaultLow

        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            minDocumentHeight,

            contentStack.topAnchor.constraint(equalTo: document.topAnchor, constant: 4),
            contentStack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -16),
            contentStack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -20),
        ])

        return scroll
    }

    private func configureProgressHeaderControls() {
        statusHeaderSlot.translatesAutoresizingMaskIntoConstraints = false

        progressBar.style = .bar
        progressBar.controlSize = .regular
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        errorHeadlineLabel.font = NSFont.systemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize,
            weight: .medium
        )
        errorHeadlineLabel.textColor = .labelColor
        errorHeadlineLabel.maximumNumberOfLines = 0
        errorHeadlineLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        errorRecoveryLabel.font = NSFont.preferredFont(forTextStyle: .footnote)
        errorRecoveryLabel.textColor = .secondaryLabelColor
        errorRecoveryLabel.maximumNumberOfLines = 0
        errorRecoveryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let errorStack = NSStackView()
        errorStack.orientation = .vertical
        errorStack.alignment = .leading
        errorStack.spacing = 4
        errorStack.detachesHiddenViews = false
        errorStack.addArrangedSubview(errorHeadlineLabel)
        errorStack.addArrangedSubview(errorRecoveryLabel)
        errorSummarySurface.setContentView(errorStack)
    }

    private func makeStageChecklistSurface() -> NSView {
        let stageStack = NSStackView()
        stageStack.orientation = .vertical
        stageStack.alignment = .leading
        stageStack.spacing = 6
        stageStack.translatesAutoresizingMaskIntoConstraints = false

        var createdRows: [CreationStageRowView] = []
        for stage in Self.creationStages {
            let row = CreationStageRowView(stage: stage)
            stageRows[stage] = row
            stageStack.addArrangedSubview(row)
            createdRows.append(row)
        }
        NSLayoutConstraint.activate(
            createdRows.map { $0.widthAnchor.constraint(equalTo: stageStack.widthAnchor) }
        )

        return InsetSurfaceView(
            cornerRadius: 10,
            borderAlpha: 0.18,
            contentInsets: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14),
            contentView: stageStack
        )
    }

    private func makeBuildOutputSection() -> NSView {
        let heading = makeFieldHeading("Build output")

        let copyButton = ActionButton.borderless(
            title: "Copy log",
            symbolName: "doc.on.doc",
            tintColor: .secondaryLabelColor,
            font: NSFont.preferredFont(forTextStyle: .footnote),
            toolTip: "Copy setup diagnostics and build output. Review it for private details before sharing.",
            accessibilityLabel: "Copy build log",
            onClick: { [weak self] in
                self?.handleCopyLog()
            }
        )
        copyButton.setContentHuggingPriority(.required, for: .horizontal)
        copyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.copyLogButton = copyButton

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.addArrangedSubview(heading)
        headerRow.addArrangedSubview(spacer)
        headerRow.addArrangedSubview(copyButton)

        let logSurface = InsetSurfaceView(
            cornerRadius: 8,
            borderAlpha: 0.18,
            contentInsets: NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6),
            contentView: buildLogView
        )
        buildLogView.heightAnchor.constraint(equalToConstant: 136).isActive = true

        let sectionStack = NSStackView()
        sectionStack.orientation = .vertical
        sectionStack.alignment = .leading
        sectionStack.spacing = 6
        sectionStack.translatesAutoresizingMaskIntoConstraints = false
        sectionStack.addArrangedSubview(headerRow)
        sectionStack.addArrangedSubview(logSurface)

        NSLayoutConstraint.activate([
            headerRow.widthAnchor.constraint(equalTo: sectionStack.widthAnchor),
            logSurface.widthAnchor.constraint(equalTo: sectionStack.widthAnchor),
        ])

        return sectionStack
    }

    private func makeInputsColumn() -> NSStackView {
        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 16
        column.translatesAutoresizingMaskIntoConstraints = false

        let folderGroup = makeProjectFolderGroup()
        let nameGroup = makeWorkspaceNameGroup()
        column.addArrangedSubview(folderGroup)
        column.addArrangedSubview(nameGroup)
        NSLayoutConstraint.activate([
            folderGroup.widthAnchor.constraint(equalTo: column.widthAnchor),
            nameGroup.widthAnchor.constraint(equalTo: column.widthAnchor),
        ])

        if let cpuRange, let memoryRange {
            column.addArrangedSubview(makeResourcesGroup(cpuRange: cpuRange, memoryRange: memoryRange))
        }

        return column
    }

    private func makeProjectFolderGroup() -> NSView {
        let heading = makeFieldHeading("Project folder")

        folderPathLabel.lineBreakMode = .byTruncatingMiddle
        folderPathLabel.maximumNumberOfLines = 1
        folderPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folderPathLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let button = ActionButton.push(
            title: "Choose",
            accessibilityLabel: "Project folder",
            onClick: { [weak self] in
                self?.openFolderPicker()
            }
        )
        button.setContentHuggingPriority(.required, for: .horizontal)
        self.chooseFolderButton = button

        let wellRow = NSStackView()
        wellRow.orientation = .horizontal
        wellRow.distribution = .fill
        wellRow.alignment = .centerY
        wellRow.spacing = 12
        wellRow.translatesAutoresizingMaskIntoConstraints = false
        wellRow.addArrangedSubview(folderPathLabel)
        wellRow.addArrangedSubview(button)

        let well = InsetSurfaceView(
            cornerRadius: 8,
            borderAlpha: 0.22,
            contentInsets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12),
            minContentHeight: 20,
            contentView: wellRow
        )

        let hint = makeProjectMountHintLabel()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(heading)
        stack.addArrangedSubview(well)
        stack.addArrangedSubview(hint)

        NSLayoutConstraint.activate([
            well.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return stack
    }

    private func makeProjectMountHintLabel() -> NSTextField {
        let footnoteFont = NSFont.preferredFont(forTextStyle: .footnote)
        let monoFont = NSFont.monospacedSystemFont(ofSize: footnoteFont.pointSize, weight: .regular)
        let prefix = "Tools can read and change this folder, available in the Workspace at "
        let suffix = ". Choose an individual project folder. Tools can reach the internet and services on your local network."
        let attributed = NSMutableAttributedString(
            string: prefix,
            attributes: [.font: footnoteFont, .foregroundColor: NSColor.secondaryLabelColor]
        )
        attributed.append(NSAttributedString(
            string: BuildRecipe.projectMountPoint,
            attributes: [.font: monoFont, .foregroundColor: NSColor.secondaryLabelColor]
        ))
        attributed.append(NSAttributedString(
            string: suffix,
            attributes: [.font: footnoteFont, .foregroundColor: NSColor.secondaryLabelColor]
        ))

        let label = AppKitControls.wrappingLabel()
        label.attributedStringValue = attributed
        label.maximumNumberOfLines = 0
        return label
    }

    private func makeWorkspaceNameGroup() -> NSView {
        let heading = makeFieldHeading("Workspace name")

        nameField.isBordered = false
        nameField.drawsBackground = false
        nameField.focusRingType = .default
        nameField.usesSingleLineMode = true
        nameField.cell?.isScrollable = true
        nameField.font = NSFont.preferredFont(forTextStyle: .body)
        nameField.placeholderString = "Workspace name"
        nameField.delegate = self
        nameField.setAccessibilityLabel("Workspace name")

        let well = InsetSurfaceView(
            cornerRadius: 8,
            borderAlpha: 0.22,
            contentInsets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12),
            minContentHeight: 20,
            contentView: nameField
        )

        let hint = AppKitControls.footnoteLabel("Up to 64 UTF-8 bytes. Display names do not need to be unique.")

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(heading)
        stack.addArrangedSubview(well)
        stack.addArrangedSubview(hint)

        NSLayoutConstraint.activate([
            well.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return stack
    }

    private func makeResourcesGroup(cpuRange: ClosedRange<Int>, memoryRange: ClosedRange<Int>) -> NSView {
        let heading = makeFieldHeading("Resources")

        cpuChoices = resourceChoices(
            in: cpuRange,
            defaultValue: recipe.resources.cpu.defaultValue,
            presets: [1, 2, 4, 8, 16]
        )
        cpuSegmentedControl.segmentStyle = .rounded
        cpuSegmentedControl.trackingMode = .selectOne
        cpuSegmentedControl.segmentCount = cpuChoices.count
        for (index, value) in cpuChoices.enumerated() {
            cpuSegmentedControl.setLabel("\(value)", forSegment: index)
        }
        if let selectedIndex = cpuChoices.firstIndex(of: cpus) {
            cpuSegmentedControl.selectedSegment = selectedIndex
        }
        cpuSegmentedControl.target = self
        cpuSegmentedControl.action = #selector(handleCPUSelectionChanged(_:))
        cpuSegmentedControl.setAccessibilityLabel("CPU")

        memoryChoices = resourceChoices(
            in: memoryRange,
            defaultValue: memoryMB,
            presets: [1, 2, 4, 8, 16, 32, 64].map { $0 * 1_024 }
        )
        memoryPopup.removeAllItems()
        for value in memoryChoices {
            memoryPopup.addItem(withTitle: memoryDisplayText(value))
        }
        if let selectedIndex = memoryChoices.firstIndex(of: memoryMB) {
            memoryPopup.selectItem(at: selectedIndex)
        }
        memoryPopup.target = self
        memoryPopup.action = #selector(handleMemorySelectionChanged(_:))
        memoryPopup.setAccessibilityLabel("Memory")
        memoryPopup.translatesAutoresizingMaskIntoConstraints = false
        memoryPopup.widthAnchor.constraint(equalToConstant: 110).isActive = true

        let controlsRow = NSStackView()
        controlsRow.orientation = .horizontal
        controlsRow.alignment = .centerY
        controlsRow.spacing = 8
        controlsRow.addArrangedSubview(cpuSegmentedControl)
        controlsRow.addArrangedSubview(memoryPopup)

        let hint = AppKitControls.footnoteLabel(
            "Choose CPU cores and memory for this Workspace. They cannot currently be changed after creation."
        )

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(heading)
        stack.addArrangedSubview(controlsRow)
        stack.addArrangedSubview(hint)
        return stack
    }

    private func makeFooterView() -> NSView {
        let container = FooterBackgroundView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true

        configureFormFooterRow()
        configureCreatingFooterRow()
        configureFailedFooterRow()

        container.addSubview(formFooterRow)
        container.addSubview(creatingFooterRow)
        container.addSubview(failedFooterRow)

        var constraints: [NSLayoutConstraint] = []
        for row in [formFooterRow, creatingFooterRow, failedFooterRow] {
            constraints.append(contentsOf: [
                row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
                row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
                row.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                row.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor, constant: 13),
                row.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -13),
            ])
        }
        NSLayoutConstraint.activate(constraints)
        return container
    }

    private func configureFormFooterRow() {
        let notice = recipe.isLocal
            ? AppKitControls.footnoteLabel("Only run a script you trust. The tool it installs can access the project folder you share.")
            : RecipeProviderNotice.makeLabel()
        notice.maximumNumberOfLines = 2
        notice.lineBreakMode = .byTruncatingTail
        notice.setContentHuggingPriority(.defaultLow, for: .horizontal)
        notice.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        reasonLabel.font = NSFont.preferredFont(forTextStyle: .footnote)
        reasonLabel.textColor = .secondaryLabelColor
        reasonLabel.alignment = .right
        reasonLabel.maximumNumberOfLines = 2
        reasonLabel.translatesAutoresizingMaskIntoConstraints = false
        reasonLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(handleCancel(_:))
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        createButton.bezelStyle = .rounded
        createButton.bezelColor = .controlAccentColor
        createButton.keyEquivalent = "\r"
        createButton.target = self
        createButton.action = #selector(handleCreate(_:))
        createButton.setContentHuggingPriority(.required, for: .horizontal)
        createButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        formFooterRow.orientation = .horizontal
        formFooterRow.distribution = .fill
        formFooterRow.alignment = .centerY
        formFooterRow.spacing = 12
        formFooterRow.translatesAutoresizingMaskIntoConstraints = false
        formFooterRow.addArrangedSubview(notice)
        formFooterRow.addArrangedSubview(reasonLabel)
        formFooterRow.addArrangedSubview(cancelButton)
        formFooterRow.addArrangedSubview(createButton)
    }

    private func configureCreatingFooterRow() {
        creatingStageLabel.font = NSFont.systemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize,
            weight: .medium
        )
        creatingStageLabel.textColor = .labelColor
        creatingStageLabel.lineBreakMode = .byTruncatingTail
        creatingStageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let calloutSize = NSFont.preferredFont(forTextStyle: .callout).pointSize
        creatingStepAndElapsedLabel.font = NSFont.monospacedDigitSystemFont(ofSize: calloutSize, weight: .regular)
        creatingStepAndElapsedLabel.textColor = .secondaryLabelColor
        creatingStepAndElapsedLabel.alignment = .right
        creatingStepAndElapsedLabel.setContentHuggingPriority(.required, for: .horizontal)
        creatingStepAndElapsedLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        creatingFooterRow.orientation = .horizontal
        creatingFooterRow.distribution = .fill
        creatingFooterRow.alignment = .centerY
        creatingFooterRow.spacing = 10
        creatingFooterRow.translatesAutoresizingMaskIntoConstraints = false
        creatingFooterRow.isHidden = true
        creatingFooterRow.addArrangedSubview(creatingSpinner)
        creatingFooterRow.addArrangedSubview(creatingStageLabel)
        creatingFooterRow.addArrangedSubview(spacer)
        creatingFooterRow.addArrangedSubview(creatingStepAndElapsedLabel)
    }

    private func configureFailedFooterRow() {
        let footnoteSize = NSFont.preferredFont(forTextStyle: .footnote).pointSize
        failedFooterLabel.font = NSFont.monospacedDigitSystemFont(ofSize: footnoteSize, weight: .regular)
        failedFooterLabel.textColor = .secondaryLabelColor
        failedFooterLabel.lineBreakMode = .byTruncatingTail
        failedFooterLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        closeButton.bezelStyle = .rounded
        closeButton.target = self
        closeButton.action = #selector(handleClose(_:))
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        editSettingsButton.bezelStyle = .rounded
        editSettingsButton.target = self
        editSettingsButton.action = #selector(handleEditSettings(_:))
        editSettingsButton.setContentHuggingPriority(.required, for: .horizontal)
        editSettingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        retryButton.bezelStyle = .rounded
        retryButton.bezelColor = .controlAccentColor
        retryButton.target = self
        retryButton.action = #selector(handleRetry(_:))
        retryButton.setContentHuggingPriority(.required, for: .horizontal)
        retryButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        failedFooterRow.orientation = .horizontal
        failedFooterRow.distribution = .fill
        failedFooterRow.alignment = .centerY
        failedFooterRow.spacing = 10
        failedFooterRow.translatesAutoresizingMaskIntoConstraints = false
        failedFooterRow.isHidden = true
        failedFooterRow.addArrangedSubview(failedFooterLabel)
        failedFooterRow.addArrangedSubview(spacer)
        failedFooterRow.addArrangedSubview(closeButton)
        failedFooterRow.addArrangedSubview(editSettingsButton)
        failedFooterRow.addArrangedSubview(retryButton)
    }

    private func makeFieldHeading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    private func syncUIState() {
        let creating = isCreating
        let failure = currentFailure
        let trackedWorkspaceID = creationWorkspaceID ?? Self.sentinelWorkspaceID
        let liveProgress = progressSource?.progress(for: trackedWorkspaceID)
        let liveLines = progressSource?.liveBuildOutput(for: trackedWorkspaceID) ?? []
        _ = progressSource?.hasWorkspace(id: trackedWorkspaceID)

        if creationWorkspaceID != nil {
            if let liveProgress,
               let newIndex = Self.creationStages.firstIndex(of: liveProgress.stage),
               let currentIndex = Self.creationStages.firstIndex(of: activeStage) {
                if creationStartedAt == nil {
                    creationStartedAt = liveProgress.startedAt
                }
                if newIndex > currentIndex {
                    let now = Date()
                    if let currentStart = stageStartedAt[activeStage] {
                        completedStageDurations[activeStage] = max(0, Int(now.timeIntervalSince(currentStart)))
                    }
                    stageStartedAt[liveProgress.stage] = now
                    activeStage = liveProgress.stage
                }
            }
            if !liveLines.isEmpty {
                observedBuildLines = liveLines
            }
        }

        let mode: SheetMode
        if creating {
            mode = .creating
        } else if let failure {
            mode = .failed(failure)
        } else {
            mode = .form
        }

        syncFormInputs(creating: creating)
        updateHeader(for: mode)
        updateBody(for: mode)
        updateFooter(for: mode)
        syncElapsedTicker(needsTicker: mode == .creating)
        updateElapsedDisplay()
    }

    private func syncFormInputs(creating: Bool) {
        if let projectPath {
            folderPathLabel.stringValue = abbreviatedHomePath(projectPath)
            folderPathLabel.font = NSFont.monospacedSystemFont(
                ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize,
                weight: .regular
            )
            folderPathLabel.textColor = .labelColor
            folderPathLabel.toolTip = projectPath.path
            chooseFolderButton?.title = "Change"
        } else {
            folderPathLabel.stringValue = "Choose a project folder"
            folderPathLabel.font = NSFont.preferredFont(forTextStyle: .body)
            folderPathLabel.textColor = .secondaryLabelColor
            folderPathLabel.toolTip = nil
            chooseFolderButton?.title = "Choose"
        }

        chooseFolderButton?.isEnabled = !creating
        nameField.isEditable = !creating
        nameField.isEnabled = !creating
        cpuSegmentedControl.isEnabled = !creating
        memoryPopup.isEnabled = !creating
        cancelButton.isEnabled = !creating
        createButton.isEnabled = isFormValid && !creating

        if let reason {
            reasonLabel.stringValue = reason
            reasonLabel.isHidden = false
        } else {
            reasonLabel.stringValue = ""
            reasonLabel.isHidden = true
        }

        receiptView.update(
            projectPath: projectPath,
            workspaceName: normalizedWorkspaceName,
            cpus: cpus,
            memoryMB: memoryMB
        )
    }

    private func updateHeader(for mode: SheetMode) {
        let displayWorkspaceName = normalizedWorkspaceName ?? "Workspace"
        switch mode {
        case .form:
            headerTitleLabel.stringValue = "New \(recipe.metadata.name) Workspace"
            headerSubtitleLabel.stringValue = "Choose a project folder and give the Workspace a name."
            headerSubtitleLabel.textColor = .secondaryLabelColor
        case .creating:
            if creationStartedAt == nil {
                creationStartedAt = Date()
            }
            headerTitleLabel.stringValue = "Creating \(displayWorkspaceName)"
            let folderSummary = projectPath.map(abbreviatedHomePath) ?? ""
            headerSubtitleLabel.stringValue = folderSummary.isEmpty
                ? "\(recipe.metadata.name) · \(cpus) CPU · \(memoryDisplayText(memoryMB))"
                : "\(recipe.metadata.name) · \(cpus) CPU · \(memoryDisplayText(memoryMB)) · \(folderSummary)"
            headerSubtitleLabel.textColor = .secondaryLabelColor
        case .failed:
            headerTitleLabel.stringValue = "Could not create \(displayWorkspaceName)"
            headerSubtitleLabel.stringValue = "Failed during \(activeStage.displayName)"
            headerSubtitleLabel.textColor = .systemRed
        }
    }

    private func updateBody(for mode: SheetMode) {
        let showsForm = mode == .form
        formScrollView.isHidden = !showsForm
        progressScrollView.isHidden = showsForm

        guard !showsForm else {
            updateStatusHeaderSlot(for: .form)
            return
        }

        updateStatusHeaderSlot(for: mode)

        let buildOutput = LogTranscriptView.readableBuildOutput(observedBuildLines.joined(separator: "\n"))
        switch mode {
        case .form:
            break
        case .creating:
            progressBar.doubleValue = activeStage.fraction
            updateBuildLogIfNeeded(buildOutput.isEmpty ? "Waiting for build output..." : buildOutput)
            copyLogButton?.isEnabled = !observedBuildLines.isEmpty
        case .failed(let failure):
            if frozenElapsedSeconds == nil {
                frozenElapsedSeconds = elapsedSeconds(until: Date())
            }
            let failureText = LogTranscriptView.readableBuildOutput(failure.message)
            let failureSummary = failureText.split(whereSeparator: \.isNewline).first
            errorHeadlineLabel.stringValue = failureSummary.map { String($0.prefix(160)) } ?? "Workspace creation failed."
            if let suggestion = failure.recoverySuggestion, !suggestion.isEmpty {
                errorRecoveryLabel.stringValue = suggestion
                errorRecoveryLabel.isHidden = false
            } else {
                errorRecoveryLabel.stringValue = ""
                errorRecoveryLabel.isHidden = true
            }
            let logText = buildOutput.isEmpty ? "No build output to display." : buildOutput
            updateBuildLogIfNeeded("\(logText)\n\n\(failureText)")
            copyLogButton?.isEnabled = true
        }
    }

    private func updateStatusHeaderSlot(for mode: SheetMode) {
        let targetView: NSView? = switch mode {
        case .form: nil
        case .creating: progressBar
        case .failed: errorSummarySurface
        }
        if let targetView, targetView.superview === statusHeaderSlot {
            return
        }
        statusHeaderSlot.subviews.forEach { $0.removeFromSuperview() }
        guard let targetView else { return }
        statusHeaderSlot.addSubview(targetView)
        NSLayoutConstraint.activate([
            targetView.topAnchor.constraint(equalTo: statusHeaderSlot.topAnchor),
            targetView.leadingAnchor.constraint(equalTo: statusHeaderSlot.leadingAnchor),
            targetView.trailingAnchor.constraint(equalTo: statusHeaderSlot.trailingAnchor),
            targetView.bottomAnchor.constraint(equalTo: statusHeaderSlot.bottomAnchor),
        ])
    }

    private func updateBuildLogIfNeeded(_ text: String) {
        guard lastRenderedLogText != text else { return }
        lastRenderedLogText = text
        buildLogView.setText(text, scrollToEnd: true)
    }

    private func updateFooter(for mode: SheetMode) {
        formFooterRow.isHidden = mode != .form
        creatingFooterRow.isHidden = mode != .creating
        failedFooterRow.isHidden = {
            if case .failed = mode { return false }
            return true
        }()

        switch mode {
        case .form:
            creatingSpinner.stopAnimation(nil)
            cancelButton.keyEquivalent = "\u{1b}"
            createButton.keyEquivalent = "\r"
            closeButton.keyEquivalent = ""
            retryButton.keyEquivalent = ""
        case .creating:
            creatingSpinner.startAnimation(nil)
            creatingStageLabel.stringValue = "\(activeStage.displayName)..."
            cancelButton.keyEquivalent = ""
            createButton.keyEquivalent = ""
            closeButton.keyEquivalent = ""
            retryButton.keyEquivalent = ""
        case .failed:
            creatingSpinner.stopAnimation(nil)
            cancelButton.keyEquivalent = ""
            createButton.keyEquivalent = ""
            closeButton.keyEquivalent = "\u{1b}"
            retryButton.keyEquivalent = "\r"
        }
    }

    private func syncElapsedTicker(needsTicker: Bool) {
        if needsTicker {
            guard elapsedTimerTask == nil else { return }
            elapsedTimerTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    self?.updateElapsedDisplay()
                }
            }
        } else {
            elapsedTimerTask?.cancel()
            elapsedTimerTask = nil
        }
    }

    private func updateElapsedDisplay() {
        let now = Date()
        let activeIndex = Self.creationStages.firstIndex(of: activeStage) ?? 0
        let totalSteps = Self.creationStages.count
        let failure = currentFailure

        if isCreating {
            let totalElapsed = elapsedSeconds(until: now)
            creatingStepAndElapsedLabel.stringValue = "Step \(activeIndex + 1) of \(totalSteps) · \(formatElapsed(totalElapsed))"
            for (index, stage) in Self.creationStages.enumerated() {
                guard let row = stageRows[stage] else { continue }
                if index < activeIndex {
                    row.update(state: .completed(elapsedSeconds: completedStageDurations[stage]))
                } else if index == activeIndex {
                    let stageElapsed = stageStartedAt[stage].map { max(0, Int(now.timeIntervalSince($0))) } ?? 0
                    row.update(state: .active(elapsedSeconds: stageElapsed))
                } else {
                    row.update(state: .pending(isAfterFailure: false))
                }
            }
        } else if failure != nil {
            let totalElapsed = frozenElapsedSeconds ?? elapsedSeconds(until: now)
            failedFooterLabel.stringValue = "Stopped at step \(activeIndex + 1) of \(totalSteps) · \(formatElapsed(totalElapsed))"
            for (index, stage) in Self.creationStages.enumerated() {
                guard let row = stageRows[stage] else { continue }
                if index < activeIndex {
                    row.update(state: .completed(elapsedSeconds: completedStageDurations[stage]))
                } else if index == activeIndex {
                    row.update(state: .failed)
                } else {
                    row.update(state: .pending(isAfterFailure: true))
                }
            }
        }
    }

    private func elapsedSeconds(until date: Date) -> Int {
        guard let creationStartedAt else { return 0 }
        return max(0, Int(date.timeIntervalSince(creationStartedAt)))
    }

    private func formatElapsed(_ seconds: Int) -> String {
        let minutes = seconds / 60
        let remaining = seconds % 60
        return String(format: "%d:%02d", minutes, remaining)
    }

    private func beginCreationTrackingState(workspaceID: Workspace.ID) {
        let now = Date()
        creationWorkspaceID = workspaceID
        creationStartedAt = now
        frozenElapsedSeconds = nil
        activeStage = .preparingBuild
        stageStartedAt = [.preparingBuild: now]
        completedStageDurations = [:]
        observedBuildLines = []
        lastRenderedLogText = nil
    }

    private func resetCreationTrackingState() {
        creationRequestID = nil
        creationWorkspaceID = nil
        creationStartedAt = nil
        frozenElapsedSeconds = nil
        activeStage = .preparingBuild
        stageStartedAt = [:]
        completedStageDurations = [:]
        observedBuildLines = []
        lastRenderedLogText = nil
    }

    private func openFolderPicker() {
        guard !isCreating else { return }
        desktopEffects.selectProjectFolder(view.window) { [weak self] url in
            guard let self, let url else { return }
            let isDifferentFolder = projectPath?.path != url.path
            projectPath = url
            if isDifferentFolder {
                workspaceName = url.lastPathComponent
                nameField.stringValue = workspaceName
            }
            syncUIState()
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard obj.object as AnyObject? === nameField else { return }
        workspaceName = nameField.stringValue
        syncUIState()
    }

    @objc private func handleCPUSelectionChanged(_ sender: Any?) {
        let index = cpuSegmentedControl.selectedSegment
        guard cpuChoices.indices.contains(index) else { return }
        cpus = cpuChoices[index]
        syncUIState()
    }

    @objc private func handleMemorySelectionChanged(_ sender: Any?) {
        let index = memoryPopup.indexOfSelectedItem
        guard memoryChoices.indices.contains(index) else { return }
        memoryMB = memoryChoices[index]
        syncUIState()
    }

    @objc private func handleCancel(_ sender: Any?) {
        guard !isCreating else { return }
        actionRouter.dismissCreateWorkspace()
        onDismiss()
    }

    @objc private func handleCreate(_ sender: Any?) {
        guard isFormValid, !isCreating else { return }
        guard let projectPath,
              let name = normalizedWorkspaceName,
              let memory = MemoryQuantity(megabytes: memoryMB) else {
            return
        }
        let workspaceID = UUID()
        actionRouter.clearCreationFailure()
        beginCreationTrackingState(workspaceID: workspaceID)
        creationRequestID = actionRouter.submit(.create(.init(
            workspaceID: workspaceID,
            name: name,
            recipeID: recipe.id,
            projectPath: projectPath,
            cpus: cpus,
            memory: memory
        )))
        syncUIState()
    }

    @objc private func handleEditSettings(_ sender: Any?) {
        guard !isCreating else { return }
        actionRouter.clearCreationFailure()
        resetCreationTrackingState()
        syncUIState()
    }

    @objc private func handleRetry(_ sender: Any?) {
        guard !isCreating else { return }
        actionRouter.clearCreationFailure()
        if let failedWorkspaceID = creationWorkspaceID,
           progressSource?.hasWorkspace(id: failedWorkspaceID) == true {
            beginCreationTrackingState(workspaceID: failedWorkspaceID)
            creationRequestID = actionRouter.submit(.retryStart(failedWorkspaceID))
            syncUIState()
            return
        }

        guard isFormValid,
              let projectPath,
              let name = normalizedWorkspaceName,
              let memory = MemoryQuantity(megabytes: memoryMB) else {
            resetCreationTrackingState()
            syncUIState()
            return
        }
        let workspaceID = UUID()
        beginCreationTrackingState(workspaceID: workspaceID)
        creationRequestID = actionRouter.submit(.create(.init(
            workspaceID: workspaceID,
            name: name,
            recipeID: recipe.id,
            projectPath: projectPath,
            cpus: cpus,
            memory: memory
        )))
        syncUIState()
    }

    @objc private func handleClose(_ sender: Any?) {
        guard !isCreating else { return }
        actionRouter.clearCreationFailure()
        actionRouter.dismissCreateWorkspace()
        onDismiss()
    }

    private func handleCopyLog() {
        var lines: [String] = [
            "Workspace: \(normalizedWorkspaceName ?? "Workspace")",
            "Tool: \(recipe.metadata.name)",
            "Stage: \(activeStage.displayName)",
        ]
        if let failure = currentFailure {
            lines.append("Error: \(failure.message)")
            if let suggestion = failure.recoverySuggestion, !suggestion.isEmpty {
                lines.append("Suggestion: \(suggestion)")
            }
        }
        lines.append("")
        lines.append("Build output:")
        if observedBuildLines.isEmpty {
            lines.append("(none)")
        } else {
            lines.append(contentsOf: observedBuildLines)
        }
        desktopEffects.copyToClipboard(LogTranscriptView.plainText(lines.joined(separator: "\n")))
    }

    private func resourceChoices(in range: ClosedRange<Int>, defaultValue: Int, presets: [Int]) -> [Int] {
        let candidates = ([range.lowerBound, defaultValue, range.upperBound] + presets).filter(range.contains)
        return Array(Set(candidates)).sorted()
    }
}

@MainActor
private final class CreationStageRowView: NSView {
    enum DisplayState: Equatable {
        case completed(elapsedSeconds: Int?)
        case active(elapsedSeconds: Int)
        case failed
        case pending(isAfterFailure: Bool)
    }

    private let statusSlot = NSView()
    private let statusIcon = NSImageView()
    private let statusSpinner = AppKitControls.smallSpinner(startAnimating: false)
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var currentState: DisplayState?

    init(stage: WorkspaceBuildStage) {
        super.init(frame: .zero)
        titleLabel.stringValue = stage.displayName
        setupViews()
        update(state: .pending(isAfterFailure: false))
    }

    required init?(coder: NSCoder) {
        nil
    }

    func update(state: DisplayState) {
        guard currentState != state else { return }
        currentState = state

        let footnoteSize = NSFont.preferredFont(forTextStyle: .footnote).pointSize
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: footnoteSize + 1, weight: .semibold)
        let calloutSize = NSFont.preferredFont(forTextStyle: .callout).pointSize

        switch state {
        case .completed(let elapsedSeconds):
            statusSpinner.stopAnimation(nil)
            statusSpinner.isHidden = true
            statusIcon.isHidden = false
            statusIcon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Completed")?
                .withSymbolConfiguration(symbolConfig)
            statusIcon.contentTintColor = .systemGreen
            titleLabel.font = NSFont.preferredFont(forTextStyle: .callout)
            titleLabel.textColor = .labelColor
            detailLabel.stringValue = elapsedSeconds.map { "Done · \($0)s" } ?? "Done"
            detailLabel.textColor = .secondaryLabelColor
        case .active(let elapsedSeconds):
            statusIcon.isHidden = true
            statusSpinner.isHidden = false
            statusSpinner.startAnimation(nil)
            titleLabel.font = NSFont.systemFont(ofSize: calloutSize, weight: .medium)
            titleLabel.textColor = .labelColor
            detailLabel.stringValue = "In progress · \(elapsedSeconds)s"
            detailLabel.textColor = .secondaryLabelColor
        case .failed:
            statusSpinner.stopAnimation(nil)
            statusSpinner.isHidden = true
            statusIcon.isHidden = false
            statusIcon.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Failed")?
                .withSymbolConfiguration(symbolConfig)
            statusIcon.contentTintColor = .systemRed
            titleLabel.font = NSFont.systemFont(ofSize: calloutSize, weight: .medium)
            titleLabel.textColor = .systemRed
            detailLabel.stringValue = "Failed"
            detailLabel.textColor = .systemRed
        case .pending(let isAfterFailure):
            statusSpinner.stopAnimation(nil)
            statusSpinner.isHidden = true
            statusIcon.isHidden = false
            statusIcon.image = NSImage(systemSymbolName: "circle", accessibilityDescription: "Pending")?
                .withSymbolConfiguration(symbolConfig)
            statusIcon.contentTintColor = .tertiaryLabelColor
            titleLabel.font = NSFont.preferredFont(forTextStyle: .callout)
            titleLabel.textColor = .secondaryLabelColor
            detailLabel.stringValue = isAfterFailure ? "Not run" : "Pending"
            detailLabel.textColor = .tertiaryLabelColor
        }
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false

        statusSlot.translatesAutoresizingMaskIntoConstraints = false
        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        statusSpinner.translatesAutoresizingMaskIntoConstraints = false
        statusSpinner.isHidden = true
        statusSlot.addSubview(statusIcon)
        statusSlot.addSubview(statusSpinner)

        titleLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let footnoteSize = NSFont.preferredFont(forTextStyle: .footnote).pointSize
        detailLabel.font = NSFont.monospacedDigitSystemFont(ofSize: footnoteSize, weight: .regular)
        detailLabel.alignment = .right
        detailLabel.setContentHuggingPriority(.required, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(statusSlot)
        row.addArrangedSubview(titleLabel)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(detailLabel)

        addSubview(row)
        NSLayoutConstraint.activate([
            statusSlot.widthAnchor.constraint(equalToConstant: 16),
            statusSlot.heightAnchor.constraint(equalToConstant: 16),

            statusIcon.centerXAnchor.constraint(equalTo: statusSlot.centerXAnchor),
            statusIcon.centerYAnchor.constraint(equalTo: statusSlot.centerYAnchor),

            statusSpinner.centerXAnchor.constraint(equalTo: statusSlot.centerXAnchor),
            statusSpinner.centerYAnchor.constraint(equalTo: statusSlot.centerYAnchor),

            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
}

@MainActor
private final class FooterBackgroundView: NSView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.025).setFill()
        bounds.fill()
    }
}

@MainActor
private final class CatalogCreationReceiptView: NSView {
    private let recipe: BuildRecipe
    private let surface = InsetSurfaceView(
        cornerRadius: 11,
        borderAlpha: 0.18,
        contentInsets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
    )
    private let stackView = NSStackView()

    private let line1Icon = NSImageView()
    private let line1Label = AppKitControls.wrappingLabel()
    private let line2Icon = NSImageView()
    private let line2Label = AppKitControls.wrappingLabel()
    private let line3Icon = NSImageView()
    private let line3Label = AppKitControls.wrappingLabel()
    private let line4Icon = NSImageView()
    private let line4Label = AppKitControls.wrappingLabel()
    private let line5Icon = NSImageView()
    private let line5Label = AppKitControls.wrappingLabel()

    init(recipe: BuildRecipe) {
        self.recipe = recipe
        super.init(frame: .zero)
        setupViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func update(projectPath: URL?, workspaceName: String?, cpus: Int, memoryMB: Int) {
        configureLine(
            iconView: line1Icon,
            label: line1Label,
            text: "\(recipe.metadata.name) ready to set up",
            resolved: true
        )
        configureLine(
            iconView: line2Icon,
            label: line2Label,
            text: workspaceName.map { "A persistent Workspace named \($0), running in a lightweight Linux VM" }
                ?? "A persistent Workspace running in a lightweight Linux VM, once you name it",
            resolved: workspaceName != nil
        )
        configureLine(
            iconView: line3Icon,
            label: line3Label,
            text: projectPath.map { "Share \(abbreviatedHomePath($0)) at \(BuildRecipe.projectMountPoint)" }
                ?? "Choose a project folder to share",
            resolved: projectPath != nil
        )
        configureLine(
            iconView: line4Icon,
            label: line4Label,
            text: "\(cpus) CPU cores and \(memoryDisplayText(memoryMB)) memory, chosen at creation",
            resolved: true
        )
        configureLine(
            iconView: line5Icon,
            label: line5Label,
            text: "Setup time depends on your connection and image cache",
            resolved: true
        )
    }

    private func setupViews() {
        let header = NSTextField(labelWithString: "YOU'LL GET")
        let footnoteSize = NSFont.preferredFont(forTextStyle: .footnote).pointSize
        header.font = NSFont.monospacedSystemFont(ofSize: footnoteSize, weight: .regular)
        header.textColor = .secondaryLabelColor

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 10
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(header)
        stackView.addArrangedSubview(makeLineRow(iconView: line1Icon, label: line1Label))
        stackView.addArrangedSubview(makeLineRow(iconView: line2Icon, label: line2Label))
        stackView.addArrangedSubview(makeLineRow(iconView: line3Icon, label: line3Label))
        stackView.addArrangedSubview(makeLineRow(iconView: line4Icon, label: line4Label))
        stackView.addArrangedSubview(makeLineRow(iconView: line5Icon, label: line5Label))

        surface.setContentView(stackView)
        addSubview(surface)
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    private func makeLineRow(iconView: NSImageView, label: NSTextField) -> NSStackView {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 14).isActive = true

        label.font = NSFont.preferredFont(forTextStyle: .callout)
        label.maximumNumberOfLines = 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 9
        row.addArrangedSubview(iconView)
        row.addArrangedSubview(label)
        return row
    }

    private func configureLine(iconView: NSImageView, label: NSTextField, text: String, resolved: Bool) {
        let footnoteSize = NSFont.preferredFont(forTextStyle: .footnote).pointSize
        let symbolName = resolved ? "checkmark" : "circle"
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: footnoteSize, weight: .semibold))
        iconView.contentTintColor = resolved ? .systemGreen : .secondaryLabelColor
        label.stringValue = text
        label.textColor = resolved ? .labelColor : .secondaryLabelColor
    }
}
