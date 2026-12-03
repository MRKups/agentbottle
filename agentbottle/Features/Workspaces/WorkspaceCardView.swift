import AgentBottleContracts
import AppKit
import Foundation

@MainActor
enum WorkspaceMoveDirection {
    case up
    case down
}

@MainActor
final class WorkspaceCardView: NSView {
    private let surfaceView = PageSurfaceView(
        contentInsets: NSEdgeInsets(top: 14, left: 14, bottom: 12, right: 14)
    )
    private let tileView = WorkspaceRecipeTileView(
        recipe: nil,
        icon: nil,
        fallbackReference: "",
        state: nil,
        size: 44
    )
    private let nameLabel = NSTextField(labelWithString: "")
    let stateLabel = NSTextField(labelWithString: "")
    private let toolLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let leadingActionsStack = NSStackView()
    let moreButton = NSButton()

    private var currentWorkspace: Workspace?
    private var isOperationActive = false
    private var onSubmit: (@MainActor (WorkspaceAction) -> Void)?
    private var onSelect: (@MainActor () -> Void)?
    private var onOpenDetail: (@MainActor () -> Void)?
    private var onOpenLog: (@MainActor () -> Void)?
    private var onRequestDelete: (@MainActor () -> Void)?
    private var onMove: (@MainActor (WorkspaceMoveDirection) -> Void)?
    private var trackingArea: NSTrackingArea?
    private var lastActionsSignature: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        onSelect?()
        noteFocusRingMaskChanged()
        return true
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 10, yRadius: 10).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        surfaceView.isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        surfaceView.isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onSelect?()
        if event.clickCount == 2 {
            onOpenDetail?()
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76:
            onOpenDetail?()
        case 126, 123:
            onMove?(.up)
        case 125, 124:
            onMove?(.down)
        default:
            super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let currentWorkspace else { return nil }
        return WorkspaceActionMenuBuilder.makeMenu(
            for: currentWorkspace,
            isOperationActive: isOperationActive,
            onSubmit: { [weak self] action in
                self?.onSubmit?(action)
            },
            onOpenDetails: { [weak self] in
                self?.onOpenDetail?()
            },
            onRequestDelete: { [weak self] in
                self?.onRequestDelete?()
            }
        )
    }

    func configure(
        workspace: Workspace,
        recipe: BuildRecipe?,
        icon: NSImage?,
        progress: WorkspaceBuildProgress?,
        isOperationActive: Bool,
        isSelected: Bool,
        onSubmit: @escaping @MainActor (WorkspaceAction) -> Void,
        onSelect: @escaping @MainActor () -> Void,
        onOpenDetail: @escaping @MainActor () -> Void,
        onOpenLog: (@MainActor () -> Void)? = nil,
        onRequestDelete: @escaping @MainActor () -> Void,
        onMove: @escaping @MainActor (WorkspaceMoveDirection) -> Void
    ) {
        self.currentWorkspace = workspace
        self.isOperationActive = isOperationActive
        self.onSubmit = onSubmit
        self.onSelect = onSelect
        self.onOpenDetail = onOpenDetail
        self.onOpenLog = onOpenLog
        self.onRequestDelete = onRequestDelete
        self.onMove = onMove

        surfaceView.isSelected = isSelected
        surfaceView.hoverTint = recipe.map { RecipeVisualStyle(recipe: $0).tint }

        tileView.update(
            recipe: recipe,
            icon: icon,
            fallbackReference: workspace.recipeID,
            state: workspace.state
        )

        let stateText = Self.stateText(for: workspace, progress: progress)
        nameLabel.stringValue = workspace.name
        stateLabel.stringValue = stateText
        stateLabel.textColor = workspace.state.statusColor

        toolLabel.stringValue = recipe?.metadata.name ?? workspace.fallbackToolName
        pathLabel.stringValue = abbreviatedHomePath(workspace.projectPath)
        pathLabel.toolTip = workspace.projectPath.path

        setAccessibilityLabel("\(workspace.name), \(stateText)")

        updateActionBarIfNeeded(
            workspace: workspace,
            progress: progress,
            isOperationActive: isOperationActive
        )
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .exterior
        setContentHuggingPriority(.required, for: .vertical)

        nameLabel.font = NSFont.preferredFont(forTextStyle: .headline)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stateLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        stateLabel.lineBreakMode = .byTruncatingTail
        stateLabel.maximumNumberOfLines = 1
        stateLabel.translatesAutoresizingMaskIntoConstraints = false
        stateLabel.setContentHuggingPriority(.required, for: .horizontal)
        stateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let titleRow = NSView()
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addSubview(nameLabel)
        titleRow.addSubview(stateLabel)

        toolLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        toolLabel.textColor = .secondaryLabelColor
        toolLabel.lineBreakMode = .byTruncatingTail
        toolLabel.maximumNumberOfLines = 1

        let captionSize = NSFont.preferredFont(forTextStyle: .caption1).pointSize
        pathLabel.font = NSFont.monospacedSystemFont(ofSize: captionSize, weight: .regular)
        pathLabel.textColor = .tertiaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.maximumNumberOfLines = 1
        pathLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textColumn = NSStackView()
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 2
        textColumn.translatesAutoresizingMaskIntoConstraints = false
        textColumn.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textColumn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textColumn.addArrangedSubview(titleRow)
        textColumn.addArrangedSubview(toolLabel)
        textColumn.addArrangedSubview(pathLabel)

        tileView.setContentHuggingPriority(.required, for: .horizontal)
        tileView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let headerView = NSView()
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(tileView)
        headerView.addSubview(textColumn)

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        leadingActionsStack.orientation = .horizontal
        leadingActionsStack.alignment = .centerY
        leadingActionsStack.spacing = 8
        leadingActionsStack.translatesAutoresizingMaskIntoConstraints = false
        leadingActionsStack.setContentHuggingPriority(.required, for: .horizontal)
        leadingActionsStack.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        configureMoreButton()

        let actionBar = NSView()
        actionBar.translatesAutoresizingMaskIntoConstraints = false
        actionBar.addSubview(leadingActionsStack)
        actionBar.addSubview(moreButton)

        let cardStack = NSStackView()
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 12
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        cardStack.addArrangedSubview(headerView)
        cardStack.addArrangedSubview(divider)
        cardStack.addArrangedSubview(actionBar)

        surfaceView.setContentView(cardStack)
        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        surfaceView.setContentHuggingPriority(.required, for: .vertical)
        addSubview(surfaceView)

        let preferredActionBarHeight = actionBar.heightAnchor.constraint(equalToConstant: 28)
        preferredActionBarHeight.priority = NSLayoutConstraint.Priority(251)

        NSLayoutConstraint.activate([
            surfaceView.topAnchor.constraint(equalTo: topAnchor),
            surfaceView.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: bottomAnchor),

            headerView.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            actionBar.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            actionBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
            preferredActionBarHeight,

            tileView.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            tileView.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            tileView.topAnchor.constraint(greaterThanOrEqualTo: headerView.topAnchor),
            tileView.bottomAnchor.constraint(lessThanOrEqualTo: headerView.bottomAnchor),

            textColumn.leadingAnchor.constraint(equalTo: tileView.trailingAnchor, constant: 12),
            textColumn.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            textColumn.topAnchor.constraint(equalTo: headerView.topAnchor),
            textColumn.bottomAnchor.constraint(equalTo: headerView.bottomAnchor),

            titleRow.widthAnchor.constraint(equalTo: textColumn.widthAnchor),
            toolLabel.widthAnchor.constraint(lessThanOrEqualTo: textColumn.widthAnchor),
            pathLabel.widthAnchor.constraint(equalTo: textColumn.widthAnchor),

            nameLabel.leadingAnchor.constraint(equalTo: titleRow.leadingAnchor),
            nameLabel.topAnchor.constraint(equalTo: titleRow.topAnchor),
            nameLabel.bottomAnchor.constraint(equalTo: titleRow.bottomAnchor),
            stateLabel.trailingAnchor.constraint(equalTo: titleRow.trailingAnchor),
            stateLabel.firstBaselineAnchor.constraint(equalTo: nameLabel.firstBaselineAnchor),
            stateLabel.leadingAnchor.constraint(greaterThanOrEqualTo: nameLabel.trailingAnchor, constant: 8),

            leadingActionsStack.leadingAnchor.constraint(equalTo: actionBar.leadingAnchor),
            leadingActionsStack.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),
            leadingActionsStack.topAnchor.constraint(greaterThanOrEqualTo: actionBar.topAnchor),
            leadingActionsStack.bottomAnchor.constraint(lessThanOrEqualTo: actionBar.bottomAnchor),

            moreButton.trailingAnchor.constraint(equalTo: actionBar.trailingAnchor),
            moreButton.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),
            moreButton.topAnchor.constraint(greaterThanOrEqualTo: actionBar.topAnchor),
            moreButton.bottomAnchor.constraint(lessThanOrEqualTo: actionBar.bottomAnchor),
            moreButton.leadingAnchor.constraint(greaterThanOrEqualTo: leadingActionsStack.trailingAnchor, constant: 8),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    private func configureMoreButton() {
        moreButton.bezelStyle = .rounded
        moreButton.controlSize = .regular
        moreButton.title = ""
        moreButton.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "More actions")
        moreButton.imagePosition = .imageOnly
        moreButton.setAccessibilityLabel("More actions")
        moreButton.target = self
        moreButton.action = #selector(handleMoreClicked(_:))
        moreButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            moreButton.widthAnchor.constraint(equalToConstant: 28),
            moreButton.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    private func updateActionBarIfNeeded(
        workspace: Workspace,
        progress: WorkspaceBuildProgress?,
        isOperationActive: Bool
    ) {
        let signature = "\(workspace.id.uuidString)|\(workspace.state)|\(workspace.hasRunningContainer)|\(isOperationActive)|\(progress?.fraction ?? -1)"
        guard signature != lastActionsSignature else { return }
        lastActionsSignature = signature

        for view in leadingActionsStack.arrangedSubviews {
            leadingActionsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if workspace.state == .installing {
            let bar = NSProgressIndicator()
            bar.style = .bar
            bar.controlSize = .small
            bar.isIndeterminate = false
            bar.minValue = 0
            bar.maxValue = 1
            bar.doubleValue = progress?.fraction ?? WorkspaceBuildStage.buildingImage.fraction
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 96).isActive = true

            let logButton = ActionButton.push(
                title: "View log",
                controlSize: .small,
                onClick: { [weak self] in
                    self?.onOpenLog?()
                }
            )
            logButton.translatesAutoresizingMaskIntoConstraints = false
            logButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true

            leadingActionsStack.addArrangedSubview(bar)
            leadingActionsStack.addArrangedSubview(logButton)
        } else if workspace.state.isTransitional {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            spinner.translatesAutoresizingMaskIntoConstraints = false
            spinner.widthAnchor.constraint(equalToConstant: 16).isActive = true
            spinner.heightAnchor.constraint(equalToConstant: 16).isActive = true
            leadingActionsStack.addArrangedSubview(spinner)
        } else if workspace.state.isError {
            let title: String
            let retryAction: WorkspaceAction
            if case .error(.containerDeleteFailed) = workspace.state {
                title = "Retry deletion"
                retryAction = .delete(workspace.id)
            } else if case .error(.containerStopFailed) = workspace.state, workspace.hasRunningContainer {
                title = "Retry stop"
                retryAction = .stop(workspace.id)
            } else {
                title = "Retry"
                retryAction = .retryStart(workspace.id)
            }
            let retryButton = ActionButton.push(
                title: title,
                prominent: true,
                controlSize: .small,
                onClick: { [weak self] in
                    guard let self, !self.isOperationActive else { return }
                    if case .delete = retryAction {
                        self.onRequestDelete?()
                    } else {
                        self.onSubmit?(retryAction)
                    }
                }
            )
            retryButton.isEnabled = !isOperationActive
            retryButton.translatesAutoresizingMaskIntoConstraints = false
            retryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
            leadingActionsStack.addArrangedSubview(retryButton)
            if workspace.hasRunningContainer {
                let shell = ActionButton.push(title: "Shell", symbolName: "terminal", controlSize: .small) { [weak self] in
                    self?.onSubmit?(.launchShell(workspace.id, terminal: nil))
                }
                shell.isEnabled = !isOperationActive
                leadingActionsStack.addArrangedSubview(shell)
            }
        } else {
            let agentButton = ActionButton.push(
                title: "Agent",
                symbolName: "play.fill",
                controlSize: .regular,
                onClick: { [weak self] in
                    guard let self, !self.isOperationActive else { return }
                    self.onSubmit?(.launchAgent(workspace.id, terminal: nil))
                }
            )
            agentButton.isEnabled = !isOperationActive
            agentButton.translatesAutoresizingMaskIntoConstraints = false
            agentButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 82).isActive = true
            agentButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true

            let shellButton = ActionButton.push(
                title: "Shell",
                symbolName: "terminal",
                controlSize: .regular,
                onClick: { [weak self] in
                    guard let self, !self.isOperationActive else { return }
                    self.onSubmit?(.launchShell(workspace.id, terminal: nil))
                }
            )
            shellButton.isEnabled = !isOperationActive
            shellButton.translatesAutoresizingMaskIntoConstraints = false
            shellButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 78).isActive = true
            shellButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true

            leadingActionsStack.addArrangedSubview(agentButton)
            leadingActionsStack.addArrangedSubview(shellButton)
        }
    }

    @objc private func handleMoreClicked(_ sender: NSButton) {
        guard let currentWorkspace else { return }
        let menu = WorkspaceActionMenuBuilder.makeMenu(
            for: currentWorkspace,
            isOperationActive: isOperationActive,
            onSubmit: { [weak self] action in
                self?.onSubmit?(action)
            },
            onOpenDetails: { [weak self] in
                self?.onOpenDetail?()
            },
            onRequestDelete: { [weak self] in
                self?.onRequestDelete?()
            }
        )
        menu.popUp(
            positioning: nil,
            at: NSPoint(x: 0, y: sender.bounds.height + 4),
            in: sender
        )
    }

    private static func stateText(for workspace: Workspace, progress: WorkspaceBuildProgress?) -> String {
        switch workspace.state {
        case .running:
            return "Running"
        case .stopped:
            return "Stopped"
        case .starting:
            return "Starting..."
        case .stopping:
            return "Stopping..."
        case .creating:
            return "Creating..."
        case .installing:
            let elapsed = Int(Date().timeIntervalSince(progress?.startedAt ?? Date()))
            let minutes = elapsed / 60
            let seconds = elapsed % 60
            let formatted = minutes > 0 ? "\(minutes)m \(seconds)s" : "\(seconds)s"
            return "Building image, \(formatted)"
        case .error(let error):
            return error.failureReason ?? "Needs attention"
        }
    }
}
