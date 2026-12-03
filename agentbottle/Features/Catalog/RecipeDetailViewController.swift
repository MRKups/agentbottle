import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class RecipeDetailViewController: NSViewController {
    private let recipe: BuildRecipe
    private let recipeIconStore: RecipeIconStore
    private let desktopEffects: DesktopEffects

    private let pageScrollView = PageScrollView()
    private let linksFlowView = WrapFlowView(horizontalSpacing: 8, verticalSpacing: 8)

    init(
        recipe: BuildRecipe,
        recipeIconStore: RecipeIconStore,
        desktopEffects: DesktopEffects
    ) {
        self.recipe = recipe
        self.recipeIconStore = recipeIconStore
        self.desktopEffects = desktopEffects
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        pageScrollView.setHeader(nil)
        pageScrollView.setFooter(nil)

        let card = makeDetailCard()
        pageScrollView.setContentViews([card])
        view = pageScrollView
    }

    private func makeDetailCard() -> NSView {
        let style = RecipeVisualStyle(recipe: recipe)
        let card = RecipeDetailCardSurfaceView(tint: style.tint)

        let rail = makeIdentityRail()
        let body = makeBodyColumn(tint: style.tint)

        body.setContentHuggingPriority(.defaultLow, for: .horizontal)
        body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView()
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .top
        row.spacing = 28
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(rail)
        row.addArrangedSubview(body)

        card.addSubview(row)
        card.configureResponsiveLayout(stack: row, rail: rail, body: body)

        return card
    }

    private func makeIdentityRail() -> NSView {
        let tile = RecipeTileView(
            recipe: recipe,
            icon: recipeIconStore.image(for: recipe),
            size: 96
        )

        let nameLabel = NSTextField(labelWithString: recipe.metadata.name)
        nameLabel.font = NSFont.systemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize,
            weight: .medium
        )
        nameLabel.alignment = .center
        nameLabel.textColor = .labelColor

        let refLabel = AppKitControls.calloutLabel(recipe.isLocal ? "Local build recipe" : "Built-in build recipe")
        refLabel.textColor = .secondaryLabelColor
        refLabel.alignment = .center

        let rail = NSStackView()
        rail.orientation = .vertical
        rail.alignment = .centerX
        rail.spacing = 12
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.addArrangedSubview(tile)
        rail.addArrangedSubview(nameLabel)
        rail.addArrangedSubview(refLabel)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.widthAnchor.constraint(lessThanOrEqualTo: rail.widthAnchor).isActive = true

        return rail
    }

    private func makeBodyColumn(tint: NSColor) -> NSView {
        let descriptionLabel = AppKitControls.wrappingLabel(recipe.metadata.description ?? recipe.metadata.summary)
        descriptionLabel.font = NSFont.systemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .title3).pointSize,
            weight: .medium
        )
        descriptionLabel.textColor = .labelColor
        descriptionLabel.maximumNumberOfLines = 0
        descriptionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let isolationLabel = AppKitControls.wrappingLabel(
            "Tools in this Workspace can read and change the folder you share. They can also reach the internet and services on your local network."
        )
        isolationLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        isolationLabel.textColor = .secondaryLabelColor
        isolationLabel.maximumNumberOfLines = 0
        isolationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let factsPanel = CatalogFactsPanelView()
        let cpu = recipe.resources.cpu.defaultValue
        let memory = recipe.resources.memory.defaultMemory?.megabytes ?? Workspace.defaultMemoryGB * 1_024
        var facts: [(label: String, value: String, isMonospaced: Bool)] = [
            (label: "Base image", value: recipe.build.baseImage, isMonospaced: true),
            (label: "Project mount", value: BuildRecipe.projectMountPoint, isMonospaced: true),
            (label: "Resources", value: "\(cpu) CPU cores, \(memoryDisplayText(memory)) memory recommended", isMonospaced: false),
            (label: "Launch command", value: recipe.launch.joined(separator: " "), isMonospaced: true),
        ]
        if let detectionCommand = recipe.detectionCommand {
            facts.append((label: "Detection command", value: detectionCommand, isMonospaced: true))
        }
        factsPanel.setFacts(facts)

        let noticeLabel = recipe.isLocal
            ? AppKitControls.footnoteLabel("Only run a script you trust. The tool it installs will have access to the folder you share.")
            : RecipeProviderNotice.makeLabel()
        noticeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 16
        column.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(descriptionLabel)
        column.addArrangedSubview(isolationLabel)

        let links = CatalogExternalLink.available(for: recipe)
        if !links.isEmpty {
            let buttons = links.map { link in
                CatalogExternalLinkButton(link: link, tint: tint, showsHost: true) { [desktopEffects] url in
                    desktopEffects.openURL(url)
                }
            }
            linksFlowView.setViews(buttons)
            column.addArrangedSubview(linksFlowView)
            linksFlowView.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }

        column.addArrangedSubview(factsPanel)
        column.addArrangedSubview(noticeLabel)
        factsPanel.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true

        return column
    }
}

@MainActor
private final class RecipeDetailCardSurfaceView: NSView {
    private let tint: NSColor
    private var reduceTransparencyOverride: Bool?

    private weak var stack: NSStackView?
    private var edgeConstraints: [NSLayoutConstraint] = []
    private var wideConstraints: [NSLayoutConstraint] = []
    private var narrowConstraints: [NSLayoutConstraint] = []
    private var isCompact = false

    var reduceTransparency: Bool {
        get {
            reduceTransparencyOverride ?? AccessibilityDisplayPreferences.shared.reduceTransparency
        }
        set {
            let old = reduceTransparency
            reduceTransparencyOverride = newValue
            if old != newValue {
                needsDisplay = true
            }
        }
    }

    init(tint: NSColor) {
        self.tint = tint
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) {
        nil
    }

    func configureResponsiveLayout(
        stack: NSStackView,
        rail: NSView,
        body: NSView
    ) {
        self.stack = stack

        let top = stack.topAnchor.constraint(equalTo: topAnchor, constant: 28)
        let bottom = stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -28)
        let leading = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28)
        let trailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -28)
        edgeConstraints = [top, bottom, leading, trailing]

        wideConstraints = [
            rail.widthAnchor.constraint(equalToConstant: 210),
        ]
        narrowConstraints = [
            rail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            body.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ]
        // AppKit can still have horizontal stack constraints during a layout switch.
        for constraint in narrowConstraints {
            constraint.priority = NSLayoutConstraint.Priority(999)
        }
        NSLayoutConstraint.activate(edgeConstraints + wideConstraints)
    }

    override func layout() {
        if bounds.width > 0 {
            let shouldCompact = bounds.width < 600
            if shouldCompact != isCompact {
                isCompact = shouldCompact
                applyResponsiveLayout()
            }
        }
        super.layout()
    }

    private func applyResponsiveLayout() {
        guard let stack else { return }
        if isCompact {
            NSLayoutConstraint.deactivate(wideConstraints)
            stack.orientation = .vertical
            stack.alignment = .centerX
            stack.spacing = 20
            for constraint in edgeConstraints {
                constraint.constant = constraint.firstAttribute == .bottom || constraint.firstAttribute == .trailing ? -20 : 20
            }
            NSLayoutConstraint.activate(narrowConstraints)
        } else {
            NSLayoutConstraint.deactivate(narrowConstraints)
            stack.orientation = .horizontal
            stack.alignment = .top
            stack.spacing = 28
            for constraint in edgeConstraints {
                constraint.constant = constraint.firstAttribute == .bottom || constraint.firstAttribute == .trailing ? -28 : 28
            }
            NSLayoutConstraint.activate(wideConstraints)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(
            self,
            name: AccessibilityDisplayPreferences.didChangeNotification,
            object: nil
        )
        if window != nil {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleAccessibilityDisplayChange(_:)),
                name: AccessibilityDisplayPreferences.didChangeNotification,
                object: nil
            )
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14)

        NSColor.labelColor.withAlphaComponent(isDark ? 0.07 : 0.035).setFill()
        shape.fill()

        if !reduceTransparency,
           let gradient = NSGradient(colorsAndLocations:
               (tint.withAlphaComponent(isDark ? 0.34 : 0.20), 0),
               (tint.withAlphaComponent(0), 1)
           ) {
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            let center = NSPoint(x: bounds.width * 0.14, y: bounds.height)
            gradient.draw(fromCenter: center, radius: 0, toCenter: center, radius: 520, options: [])
            NSGraphicsContext.restoreGraphicsState()
        }

        let borderRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: 14, yRadius: 14)
        borderPath.lineWidth = 1
        NSColor.secondaryLabelColor.withAlphaComponent(isDark ? 0.24 : 0.16).setStroke()
        borderPath.stroke()
    }

    @objc private func handleAccessibilityDisplayChange(_ notification: Notification) {
        needsDisplay = true
    }
}
