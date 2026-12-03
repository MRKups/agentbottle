import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class CatalogRecipeCardView: NSView {
    private let onSelect: @MainActor () -> Void
    private let surfaceView: PageSurfaceView
    private var trackingArea: NSTrackingArea?
    let chevronView = NSImageView()

    init(recipe: BuildRecipe, icon: NSImage?, onSelect: @escaping @MainActor () -> Void) {
        self.onSelect = onSelect
        let style = RecipeVisualStyle(recipe: recipe)
        self.surfaceView = PageSurfaceView(
            hoverTint: style.tint,
            contentInsets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        )
        super.init(frame: .zero)
        setupViews(recipe: recipe, icon: icon)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            surfaceView.isFocused = true
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            surfaceView.isFocused = false
        }
        return resigned
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // The card's content is decorative, so the card handles every hit.
        super.hitTest(point) == nil ? nil : self
    }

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

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        let location = convert(event.locationInWindow, from: nil)
        if bounds.contains(location) {
            onSelect()
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76, 49:
            onSelect()
        default:
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect()
        return true
    }

    private func setupViews(recipe: BuildRecipe, icon: NSImage?) {
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .none

        let tile = RecipeTileView(recipe: recipe, icon: icon, size: 44)
        tile.setContentHuggingPriority(.required, for: .horizontal)
        tile.setContentCompressionResistancePriority(.required, for: .horizontal)

        let nameLabel = NSTextField(labelWithString: recipe.metadata.name)
        nameLabel.font = NSFont.preferredFont(forTextStyle: .headline)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let summaryLabel = AppKitControls.wrappingLabel(recipe.metadata.summary)
        summaryLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.maximumNumberOfLines = 2
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textColumn = NSStackView()
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 3
        textColumn.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textColumn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textColumn.addArrangedSubview(nameLabel)
        textColumn.addArrangedSubview(summaryLabel)

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        let pointSize = NSFont.preferredFont(forTextStyle: .footnote).pointSize
        chevronView.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold))
        chevronView.contentTintColor = .secondaryLabelColor
        chevronView.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView()
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = 13
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(tile)
        row.addArrangedSubview(textColumn)
        row.addArrangedSubview(chevronView)

        surfaceView.setContentView(row)
        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surfaceView)

        NSLayoutConstraint.activate([
            surfaceView.topAnchor.constraint(equalTo: topAnchor),
            surfaceView.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 72),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(recipe.metadata.name). \(recipe.metadata.summary)")
        setAccessibilityHelp("Opens tool details")
    }
}

struct CatalogExternalLink: Identifiable {
    enum Kind: String {
        case homepage
        case source
        case documentation

        var label: String {
            switch self {
            case .homepage: "Homepage"
            case .source: "Source"
            case .documentation: "Documentation"
            }
        }

        var systemImage: String {
            switch self {
            case .homepage: "globe"
            case .source: "chevron.left.forwardslash.chevron.right"
            case .documentation: "text.document"
            }
        }
    }

    let kind: Kind
    let destination: URL

    var id: String { kind.rawValue }

    static func available(for recipe: BuildRecipe) -> [CatalogExternalLink] {
        [
            (Kind.homepage, recipe.metadata.projectURL),
            (Kind.source, recipe.metadata.sourceRepoURL),
            (Kind.documentation, recipe.metadata.docsURL),
        ].compactMap { kind, value in
            guard let value, let destination = URL(string: value) else { return nil }
            return CatalogExternalLink(kind: kind, destination: destination)
        }
    }
}

@MainActor
final class CatalogExternalLinkButton: NSView {
    private let link: CatalogExternalLink
    private let tint: NSColor
    private let onOpen: @MainActor (URL) -> Void

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let hostLabel = NSTextField(labelWithString: "")
    private let arrowView = NSImageView()

    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet {
            if isHovered != oldValue {
                updateColors()
                needsDisplay = true
            }
        }
    }

    private var isFocused = false {
        didSet {
            if isFocused != oldValue {
                updateColors()
                needsDisplay = true
            }
        }
    }

    var showsHost: Bool {
        didSet {
            hostLabel.isHidden = !showsHost
            setAccessibilityLabel(showsHost ? "\(link.kind.label) \(hostLabel.stringValue)" : link.kind.label)
        }
    }

    init(
        link: CatalogExternalLink,
        tint: NSColor,
        showsHost: Bool,
        onOpen: @escaping @MainActor (URL) -> Void
    ) {
        self.link = link
        self.tint = tint
        self.showsHost = showsHost
        self.onOpen = onOpen
        super.init(frame: .zero)
        setupViews()
        updateColors()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            isFocused = true
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            isFocused = false
        }
        return resigned
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        needsDisplay = true
    }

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
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        let location = convert(event.locationInWindow, from: nil)
        if bounds.contains(location) {
            onOpen(link.destination)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76, 49:
            onOpen(link.destination)
        default:
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onOpen(link.destination)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let highlighted = isHovered || isFocused
        let radius = bounds.height / 2
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        let fillColor = highlighted
            ? tint.withAlphaComponent(0.12)
            : NSColor.labelColor.withAlphaComponent(0.06)
        fillColor.setFill()
        path.fill()

        let isHighContrast = effectiveAppearance.name.rawValue.localizedCaseInsensitiveContains("HighContrast")
        let borderColor = highlighted
            ? tint.withAlphaComponent(isHighContrast ? 0.95 : 0.62)
            : NSColor.secondaryLabelColor.withAlphaComponent(isHighContrast ? 0.75 : 0.18)
        let borderRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: radius, yRadius: radius)
        borderPath.lineWidth = isFocused ? 1.5 : (isHovered ? 1.25 : 1)
        borderColor.setStroke()
        borderPath.stroke()
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .none
        toolTip = link.destination.absoluteString
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        let bodyFont = NSFont.preferredFont(forTextStyle: .callout)
        iconView.image = NSImage(systemSymbolName: link.kind.systemImage, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: bodyFont.pointSize, weight: .regular))
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.stringValue = link.kind.label
        titleLabel.font = bodyFont
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let rawHost = link.destination.host ?? link.destination.absoluteString
        let displayHost = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        hostLabel.stringValue = displayHost
        hostLabel.font = bodyFont
        hostLabel.textColor = .secondaryLabelColor
        hostLabel.lineBreakMode = .byTruncatingTail
        hostLabel.isHidden = !showsHost
        hostLabel.setContentHuggingPriority(.required, for: .horizontal)
        hostLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let captionSize = NSFont.preferredFont(forTextStyle: .caption1).pointSize
        arrowView.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: captionSize, weight: .regular))
        arrowView.setContentHuggingPriority(.required, for: .horizontal)
        arrowView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView()
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = 7
        row.translatesAutoresizingMaskIntoConstraints = false
        row.setContentHuggingPriority(.required, for: .horizontal)
        row.setContentHuggingPriority(.required, for: .vertical)
        row.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(iconView)
        row.addArrangedSubview(titleLabel)
        row.addArrangedSubview(hostLabel)
        row.addArrangedSubview(arrowView)

        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.link)
        setAccessibilityLabel(showsHost ? "\(link.kind.label) \(hostLabel.stringValue)" : link.kind.label)
        setAccessibilityHelp("Opens \(link.kind.label.lowercased()) in your web browser")
    }

    private func updateColors() {
        let highlighted = isHovered || isFocused
        let foreground: NSColor = highlighted ? tint : .labelColor
        iconView.contentTintColor = foreground
        titleLabel.textColor = foreground
        arrowView.contentTintColor = highlighted ? tint : .secondaryLabelColor
    }
}

@MainActor
final class CatalogFactsPanelView: NSView {
    private let keyValues = KeyValueSectionView()
    private let surface = InsetSurfaceView(
        cornerRadius: 11,
        borderAlpha: 0.18,
        contentInsets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setFacts(_ facts: [(label: String, value: String, isMonospaced: Bool)]) {
        let rows = facts.map { fact in
            KeyValueRowView(
                label: fact.label,
                value: fact.value,
                labelWidth: 112,
                monospaced: fact.isMonospaced,
                selectable: true
            )
        }
        keyValues.setRows(rows)
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        surface.setContentView(keyValues)
        addSubview(surface)
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
}
