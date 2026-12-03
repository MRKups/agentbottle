import AppKit
import Foundation

@MainActor
final class PageSurfaceView: NSView {
    var isSelected: Bool {
        didSet {
            if isSelected != oldValue {
                needsDisplay = true
            }
        }
    }

    var isFocused: Bool = false {
        didSet {
            if isFocused != oldValue {
                needsDisplay = true
            }
        }
    }

    var isHovered = false {
        didSet {
            if isHovered != oldValue {
                needsDisplay = true
            }
        }
    }

    var hoverTint: NSColor? {
        didSet {
            needsDisplay = true
        }
    }

    private let contentHost = NSView()

    init(
        isSelected: Bool = false,
        hoverTint: NSColor? = nil,
        contentInsets: NSEdgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
    ) {
        self.isSelected = isSelected
        self.hoverTint = hoverTint
        super.init(frame: .zero)
        setupHost(contentInsets: contentInsets)
    }

    required init?(coder: NSCoder) {
        nil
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
        let surfacePath = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        NSColor.controlBackgroundColor.setFill()
        surfacePath.fill()

        if isSelected {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            surfacePath.fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.04).setFill()
            surfacePath.fill()

            if let hoverTint, !AccessibilityDisplayPreferences.shared.reduceTransparency,
               let gradient = NSGradient(colorsAndLocations:
                   (hoverTint.withAlphaComponent(0.15), 0),
                   (hoverTint.withAlphaComponent(0), 1)
               ) {
                NSGraphicsContext.saveGraphicsState()
                surfacePath.addClip()
                let center = NSPoint(x: bounds.width * 0.14, y: bounds.midY)
                gradient.draw(fromCenter: center, radius: 0, toCenter: center, radius: 220, options: [])
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        let borderRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: 12, yRadius: 12)
        let strokeColor: NSColor
        if isSelected || isFocused {
            strokeColor = .controlAccentColor
            borderPath.lineWidth = isFocused && !isSelected ? 1.5 : 1
        } else {
            strokeColor = .secondaryLabelColor.withAlphaComponent(isHovered ? 0.26 : 0.20)
            borderPath.lineWidth = 1
        }
        strokeColor.setStroke()
        borderPath.stroke()
    }

    @objc private func handleAccessibilityDisplayChange(_ notification: Notification) {
        needsDisplay = true
    }

    func setContentView(_ view: NSView) {
        contentHost.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: contentHost.topAnchor),
            view.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
        ])
    }

    private func setupHost(contentInsets: NSEdgeInsets) {
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentHost)

        NSLayoutConstraint.activate([
            contentHost.topAnchor.constraint(equalTo: topAnchor, constant: contentInsets.top),
            contentHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: contentInsets.left),
            trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: contentInsets.right),
            bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: contentInsets.bottom),
        ])
    }
}

@MainActor
final class PageSectionView: NSView {
    let titleLabel = NSTextField(labelWithString: "")
    let surfaceView = PageSurfaceView()

    private let stackView = NSStackView()
    private let footerContainer = NSView()
    private(set) var footerText: String?
    var hasFooter: Bool { !footerContainer.isHidden }

    init(title: String) {
        super.init(frame: .zero)
        titleLabel.stringValue = title
        setupViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setContentView(_ view: NSView) {
        surfaceView.setContentView(view)
    }

    func setFooterText(_ text: String?) {
        footerText = text
        guard let text, !text.isEmpty else {
            setFooterView(nil)
            return
        }
        setFooterView(AppKitControls.footnoteLabel(text))
    }

    func setFooterView(_ view: NSView?) {
        footerContainer.subviews.forEach { $0.removeFromSuperview() }
        guard let view else {
            footerText = nil
            footerContainer.isHidden = true
            return
        }
        footerContainer.isHidden = false
        view.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: footerContainer.topAnchor),
            view.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: footerContainer.bottomAnchor),
        ])
    }

    private func setupViews() {
        titleLabel.font = NSFont.preferredFont(forTextStyle: .headline)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        surfaceView.translatesAutoresizingMaskIntoConstraints = false

        footerContainer.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.isHidden = true

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 8
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(titleLabel)
        stackView.addArrangedSubview(surfaceView)
        stackView.addArrangedSubview(footerContainer)

        addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
            surfaceView.widthAnchor.constraint(equalTo: stackView.widthAnchor),
            footerContainer.widthAnchor.constraint(equalTo: stackView.widthAnchor),
        ])
    }
}

@MainActor
final class InsetSurfaceView: NSView {
    private let cornerRadius: CGFloat
    private let borderAlpha: CGFloat
    private let contentInsets: NSEdgeInsets
    private let minContentHeight: CGFloat?
    private let contentHost = NSView()

    init(
        cornerRadius: CGFloat = 11,
        borderAlpha: CGFloat = 0.18,
        contentInsets: NSEdgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14),
        minContentHeight: CGFloat? = nil,
        contentView: NSView? = nil
    ) {
        self.cornerRadius = cornerRadius
        self.borderAlpha = borderAlpha
        self.contentInsets = contentInsets
        self.minContentHeight = minContentHeight
        super.init(frame: .zero)
        setupHost()
        if let contentView {
            setContentView(contentView)
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius)
        NSColor.labelColor.withAlphaComponent(0.035).setFill()
        path.fill()

        let isHighContrast = effectiveAppearance.name.rawValue.localizedCaseInsensitiveContains("HighContrast")
        let borderRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: cornerRadius, yRadius: cornerRadius)
        borderPath.lineWidth = 1
        NSColor.secondaryLabelColor.withAlphaComponent(isHighContrast ? 0.75 : borderAlpha).setStroke()
        borderPath.stroke()
    }

    func setContentView(_ view: NSView) {
        contentHost.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: contentHost.topAnchor),
            view.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
        ])
    }

    private func setupHost() {
        translatesAutoresizingMaskIntoConstraints = false
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentHost)

        var constraints = [
            contentHost.topAnchor.constraint(equalTo: topAnchor, constant: contentInsets.top),
            bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: contentInsets.bottom),
            contentHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: contentInsets.left),
            trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: contentInsets.right),
        ]
        if let minContentHeight {
            constraints.append(contentHost.heightAnchor.constraint(greaterThanOrEqualToConstant: minContentHeight))
        }
        NSLayoutConstraint.activate(constraints)
    }
}
