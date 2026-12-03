import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class WorkspaceRecipeTileView: NSView {
    private let size: CGFloat
    private let dotView = StatusDotBadgeView()
    private let contentHost = NSView()

    private var recipeTileView: RecipeTileView?
    private var fallbackTileView: FallbackRecipeTileView?
    private var fallbackReferenceRendered: String?

    var currentRecipeTileView: RecipeTileView? {
        recipeTileView
    }

    init(
        recipe: BuildRecipe?,
        icon: NSImage?,
        fallbackReference: String,
        state: Workspace.WorkspaceState?,
        size: CGFloat
    ) {
        self.size = size
        super.init(frame: .zero)
        setupViews()
        update(
            recipe: recipe,
            icon: icon,
            fallbackReference: fallbackReference,
            state: state
        )
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: size + 3, height: size + 3)
    }

    func update(
        recipe: BuildRecipe?,
        icon: NSImage?,
        fallbackReference: String,
        state: Workspace.WorkspaceState?
    ) {
        if let recipe {
            if let recipeTileView {
                recipeTileView.configure(recipe: recipe, icon: icon)
            } else {
                let tile = RecipeTileView(recipe: recipe, icon: icon, size: size)
                installContentChild(tile)
                recipeTileView = tile
                fallbackTileView = nil
                fallbackReferenceRendered = nil
            }
        } else if fallbackTileView == nil || fallbackReferenceRendered != fallbackReference {
            let fallback = FallbackRecipeTileView(size: size, toolID: fallbackReference)
            installContentChild(fallback)
            fallbackTileView = fallback
            recipeTileView = nil
            fallbackReferenceRendered = fallbackReference
        }

        if let state {
            dotView.isHidden = false
            dotView.dotColor = state.statusColor
            dotView.setAccessibilityLabel(state.displayName)
        } else {
            dotView.isHidden = true
        }
    }

    private func installContentChild(_ child: NSView) {
        contentHost.subviews.forEach { $0.removeFromSuperview() }
        child.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(child)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: contentHost.topAnchor),
            child.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            child.widthAnchor.constraint(equalToConstant: size),
            child.heightAnchor.constraint(equalToConstant: size),
        ])
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        dotView.translatesAutoresizingMaskIntoConstraints = false

        let dotDimension = size * 0.32
        addSubview(contentHost)
        addSubview(dotView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size + 3),
            heightAnchor.constraint(equalToConstant: size + 3),

            contentHost.topAnchor.constraint(equalTo: topAnchor),
            contentHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentHost.widthAnchor.constraint(equalToConstant: size),
            contentHost.heightAnchor.constraint(equalToConstant: size),

            dotView.widthAnchor.constraint(equalToConstant: dotDimension),
            dotView.heightAnchor.constraint(equalToConstant: dotDimension),
            dotView.trailingAnchor.constraint(equalTo: trailingAnchor),
            dotView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

@MainActor
private final class FallbackRecipeTileView: NSView {
    private let size: CGFloat

    init(size: CGFloat, toolID: String) {
        self.size = size
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size * 0.47, weight: .semibold))
        iconView.contentTintColor = .white
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityLabel(toolID)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = size * 0.23
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.secondaryLabelColor.setFill()
        path.fill()
    }
}

@MainActor
private final class StatusDotBadgeView: NSView {
    var dotColor: NSColor = .secondaryLabelColor {
        didSet {
            if dotColor != oldValue {
                needsDisplay = true
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let insetRect = bounds.insetBy(dx: 1, dy: 1)
        let circlePath = NSBezierPath(ovalIn: insetRect)
        dotColor.setFill()
        circlePath.fill()

        circlePath.lineWidth = 2
        NSColor.windowBackgroundColor.setStroke()
        circlePath.stroke()
    }
}
