import AgentBottleContracts
import AppKit
import Foundation

extension Workspace {
    var fallbackToolName: String {
        recipeID.hasPrefix("local-") ? "Local build recipe" : recipeID
    }
}

struct RecipeVisualStyle {
    let tint: NSColor

    init(recipe: BuildRecipe) {
        tint = Self.color(hex: recipe.metadata.iconTint) ?? .controlAccentColor
    }

    private static func color(hex: String?) -> NSColor? {
        guard let hex, hex.count == 7, hex.first == "#", let value = UInt64(hex.dropFirst(), radix: 16) else {
            return nil
        }
        return NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}

@MainActor
final class RecipeTileView: NSView {
    private var style: RecipeVisualStyle
    private let size: CGFloat
    private let imageView = NSImageView()
    private var currentReference: String
    private var currentIconTint: String?
    private var currentIcon: NSImage?
    private var reduceTransparencyOverride: Bool?

    var reduceTransparency: Bool {
        get {
            reduceTransparencyOverride ?? AccessibilityDisplayPreferences.shared.reduceTransparency
        }
        set {
            let old = reduceTransparency
            reduceTransparencyOverride = newValue
            if old != newValue {
                needsDisplay = true
                updateShadow()
            }
        }
    }

    init(recipe: BuildRecipe, icon: NSImage?, size: CGFloat) {
        self.style = RecipeVisualStyle(recipe: recipe)
        self.size = size
        self.currentReference = recipe.id
        self.currentIconTint = recipe.metadata.iconTint
        self.currentIcon = icon
        super.init(frame: .zero)
        setupHierarchy(icon: icon)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: size, height: size)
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
            updateShadow()
        }
    }

    func configure(recipe: BuildRecipe, icon: NSImage?) {
        guard currentReference != recipe.id
            || currentIconTint != recipe.metadata.iconTint
            || currentIcon !== icon else {
            return
        }

        currentReference = recipe.id
        currentIconTint = recipe.metadata.iconTint
        currentIcon = icon
        style = RecipeVisualStyle(recipe: recipe)
        applyIcon(icon)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = size * 0.255
        let shape = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)

        let topColor = style.tint.blended(withFraction: 0.12, of: .white) ?? style.tint
        let bottomColor = style.tint.blended(withFraction: 0.14, of: .black) ?? style.tint
        if let gradient = NSGradient(starting: topColor, ending: bottomColor) {
            gradient.draw(in: shape, angle: -90)
        } else {
            style.tint.setFill()
            shape.fill()
        }

        if !reduceTransparency,
           let highlight = NSGradient(colorsAndLocations:
               (NSColor.white.withAlphaComponent(0.38), 0),
               (NSColor.white.withAlphaComponent(0), 1)
           ) {
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            let center = NSPoint(x: bounds.width * 0.3, y: bounds.height * 1.15)
            highlight.draw(fromCenter: center, radius: 0, toCenter: center, radius: size * 0.9, options: [])
            NSGraphicsContext.restoreGraphicsState()
        }

        let isHighContrast = effectiveAppearance.name.rawValue.localizedCaseInsensitiveContains("HighContrast")
        let borderRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: radius, yRadius: radius)
        borderPath.lineWidth = 1
        NSColor.white.withAlphaComponent(isHighContrast ? 0.78 : 0.32).setStroke()
        borderPath.stroke()
    }

    private func setupHierarchy(icon: NSImage?) {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        applyIcon(icon)

        let dimension = size * 0.62
        addSubview(imageView)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(lessThanOrEqualToConstant: dimension),
            imageView.heightAnchor.constraint(lessThanOrEqualToConstant: dimension),
        ])

        updateShadow()
        setAccessibilityHidden(true)
    }

    private func applyIcon(_ icon: NSImage?) {
        if let icon {
            imageView.image = icon
            imageView.contentTintColor = nil
        } else {
            let symbol = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size * 0.42, weight: .medium))
            imageView.image = symbol
            imageView.contentTintColor = .white
        }
    }

    private func updateShadow() {
        if reduceTransparency {
            shadow = nil
        } else {
            let dropShadow = NSShadow()
            dropShadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
            dropShadow.shadowBlurRadius = size * 0.08
            dropShadow.shadowOffset = NSSize(width: 0, height: -size * 0.04)
            shadow = dropShadow
        }
    }

    @objc private func handleAccessibilityDisplayChange(_ notification: Notification) {
        needsDisplay = true
        updateShadow()
    }
}

@MainActor
enum RecipeProviderNotice {
    static let message = "agentBottle uses its own setup definitions to prepare these third-party tools in a Workspace. Tool-specific documentation and support come from each provider."

    static func makeLabel() -> NSTextField {
        AppKitControls.footnoteLabel(message)
    }
}

func memoryDisplayText(_ megabytes: Int) -> String {
    if megabytes.isMultiple(of: 1_024) {
        return "\(megabytes / 1_024) GB"
    }
    return "\(megabytes) MB"
}
