import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class TerminalsViewController: ObservingViewController {
    private enum DefaultNoticeState: Equatable {
        case standard
        case unavailable(TerminalType)
    }

    private let appSettings: AppSettings
    private let installedTerminalsProvider: @MainActor () -> Set<TerminalType>
    private let terminalIconProvider: @MainActor (TerminalType) -> NSImage?

    private let pageScrollView = PageScrollView(hasToolbar: false)
    private let noticeLabel = AppKitControls.footnoteLabel("")
    private let gridView = TwoColumnCardGridView()

    private var installedTerminals: Set<TerminalType> = []
    private var renderedInstalledTerminals: Set<TerminalType>?
    private var lastNoticeState: DefaultNoticeState?
    private var cardViewsByTerminal: [TerminalType: TerminalCardView] = [:]
    private(set) var renderedTerminalCardViews: [NSView] = []

    static func iconAssetName(for terminal: TerminalType) -> String {
        "terminal-icon-\(terminal.rawValue)"
    }

    static func defaultIcon(for terminal: TerminalType) -> NSImage? {
        NSImage(named: NSImage.Name(iconAssetName(for: terminal)))
    }

    init(
        appSettings: AppSettings,
        installedTerminalsProvider: @escaping @MainActor () -> Set<TerminalType> = {
            MacTerminalDetector.installedTerminals()
        },
        terminalIconProvider: @escaping @MainActor (TerminalType) -> NSImage? = { terminal in
            TerminalsViewController.defaultIcon(for: terminal)
        }
    ) {
        self.appSettings = appSettings
        self.installedTerminalsProvider = installedTerminalsProvider
        self.terminalIconProvider = terminalIconProvider
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        pageScrollView.setHeader(
            PageTitleView(
                title: "Terminals",
                subtitle: "Choose an installed terminal to open your Workspaces in."
            )
        )

        noticeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noticeLabel.isHidden = true

        let contentSection = NSStackView()
        contentSection.orientation = .vertical
        contentSection.alignment = .leading
        contentSection.spacing = 10
        contentSection.translatesAutoresizingMaskIntoConstraints = false
        contentSection.addArrangedSubview(noticeLabel)
        contentSection.addArrangedSubview(gridView)
        noticeLabel.widthAnchor.constraint(lessThanOrEqualTo: contentSection.widthAnchor).isActive = true
        gridView.widthAnchor.constraint(equalTo: contentSection.widthAnchor).isActive = true

        pageScrollView.setContentViews([contentSection])

        view = pageScrollView
    }

    override func viewDidLoad() {
        installedTerminals = installedTerminalsProvider()
        super.viewDidLoad()
    }

    override func viewWillAppear() {
        installedTerminals = installedTerminalsProvider()
        super.viewWillAppear()
        render()
    }

    override func renderObservedState() {
        render()
    }

    private func render() {
        let configuredDefault = appSettings.defaultTerminal
        let effectiveDefault = TerminalResolver.resolve(
            oneOffTerminal: nil,
            workspaceOverride: nil,
            appDefault: configuredDefault,
            installedTerminals: installedTerminals
        ).terminal

        let isUnavailable = configuredDefault != .terminal && !installedTerminals.contains(configuredDefault)
        let desiredNoticeState: DefaultNoticeState = if isUnavailable {
            .unavailable(configuredDefault)
        } else {
            .standard
        }
        if lastNoticeState != desiredNoticeState {
            lastNoticeState = desiredNoticeState
            switch desiredNoticeState {
            case .unavailable(let terminal):
                noticeLabel.stringValue = "\(terminal.displayName) is unavailable. Terminal.app will be used until you choose an installed terminal."
                noticeLabel.textColor = .systemOrange
                noticeLabel.isHidden = false
            case .standard:
                noticeLabel.stringValue = ""
                noticeLabel.isHidden = true
            }
        }

        if renderedInstalledTerminals != installedTerminals {
            renderedInstalledTerminals = installedTerminals
            var nextMap: [TerminalType: TerminalCardView] = [:]
            var cards: [TerminalCardView] = []
            for terminal in TerminalType.allCases {
                let isInstalled = installedTerminals.contains(terminal)
                let onSelect: (@MainActor () -> Void)?
                if isInstalled {
                    onSelect = { [weak self] in
                        self?.appSettings.defaultTerminal = terminal
                    }
                } else {
                    onSelect = nil
                }
                let card = TerminalCardView(
                    terminal: terminal,
                    icon: terminalIconProvider(terminal),
                    isInstalled: isInstalled,
                    isDefault: terminal == effectiveDefault,
                    onSelect: onSelect
                )
                nextMap[terminal] = card
                cards.append(card)
            }
            cardViewsByTerminal = nextMap
            renderedTerminalCardViews = cards
            gridView.setCards(cards)
        } else {
            for terminal in TerminalType.allCases {
                cardViewsByTerminal[terminal]?.setDefault(terminal == effectiveDefault)
            }
        }
    }
}

@MainActor
private final class TerminalCardView: NSView {
    private let terminal: TerminalType
    private let isInstalled: Bool
    private let onSelect: (@MainActor () -> Void)?
    private let surface: PageSurfaceView
    private let defaultLabel = NSTextField(labelWithString: "Default")
    private var trackingArea: NSTrackingArea?

    init(
        terminal: TerminalType,
        icon: NSImage?,
        isInstalled: Bool,
        isDefault: Bool,
        onSelect: (@MainActor () -> Void)?
    ) {
        self.terminal = terminal
        self.isInstalled = isInstalled
        self.onSelect = onSelect
        self.surface = PageSurfaceView(
            isSelected: isDefault,
            contentInsets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        )
        super.init(frame: .zero)
        setupViews(icon: icon)
        setDefault(isDefault)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { isInstalled }

    override func becomeFirstResponder() -> Bool {
        guard isInstalled else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted {
            surface.isFocused = true
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            surface.isFocused = false
        }
        return resigned
    }

    override func resetCursorRects() {
        if isInstalled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        guard isInstalled else {
            trackingArea = nil
            return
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
        if isInstalled {
            surface.isHovered = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        surface.isHovered = false
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        guard isInstalled else { return }
        let location = convert(event.locationInWindow, from: nil)
        if bounds.contains(location) {
            window?.makeFirstResponder(self)
            onSelect?()
        }
    }

    override func keyDown(with event: NSEvent) {
        guard isInstalled else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 36, 76, 49:
            onSelect?()
        default:
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isInstalled else { return false }
        onSelect?()
        return true
    }

    func setDefault(_ isDefault: Bool) {
        surface.isSelected = isDefault
        defaultLabel.isHidden = !isDefault

        let defaultSuffix = isDefault ? ", Default" : ""
        setAccessibilityLabel("\(terminal.displayName), \(isInstalled ? "Installed" : "Not installed")\(defaultSuffix)")
        setAccessibilityHelp(isInstalled ? "Sets \(terminal.displayName) as the default terminal" : nil)
    }

    private func setupViews(icon: NSImage?) {
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .none
        setContentHuggingPriority(.required, for: .vertical)

        let iconBox = TerminalAppIconView(icon: icon, fallbackSymbolName: terminal.iconName)

        let nameLabel = NSTextField(labelWithString: terminal.displayName)
        nameLabel.font = NSFont.preferredFont(forTextStyle: .headline)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail

        let statusImage = NSImageView()
        statusImage.translatesAutoresizingMaskIntoConstraints = false
        let symbolName = isInstalled ? "checkmark.circle.fill" : "minus.circle"
        statusImage.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        statusImage.contentTintColor = isInstalled ? .systemGreen : .secondaryLabelColor

        let statusLabel = NSTextField(labelWithString: isInstalled ? "Installed" : "Not installed")
        statusLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        statusLabel.textColor = isInstalled ? .systemGreen : .secondaryLabelColor

        let statusRow = NSStackView()
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 5
        statusRow.addArrangedSubview(statusImage)
        statusRow.addArrangedSubview(statusLabel)

        let textColumn = NSStackView()
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 4
        textColumn.translatesAutoresizingMaskIntoConstraints = false
        textColumn.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textColumn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textColumn.addArrangedSubview(nameLabel)
        textColumn.addArrangedSubview(statusRow)

        let calloutSize = NSFont.preferredFont(forTextStyle: .callout).pointSize
        defaultLabel.font = NSFont.systemFont(ofSize: calloutSize, weight: .medium)
        defaultLabel.textColor = .controlAccentColor
        defaultLabel.translatesAutoresizingMaskIntoConstraints = false
        defaultLabel.setContentHuggingPriority(.required, for: .horizontal)
        defaultLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(iconBox)
        row.addSubview(textColumn)
        row.addSubview(defaultLabel)

        surface.setContentView(row)
        surface.translatesAutoresizingMaskIntoConstraints = false
        surface.setContentHuggingPriority(.required, for: .vertical)
        addSubview(surface)

        let preferredCardHeight = heightAnchor.constraint(equalToConstant: 72)
        preferredCardHeight.priority = NSLayoutConstraint.Priority(251)

        let preferredRowHeight = row.heightAnchor.constraint(equalToConstant: 0)
        preferredRowHeight.priority = NSLayoutConstraint.Priority(251)

        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 72),
            preferredCardHeight,
            preferredRowHeight,

            iconBox.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            iconBox.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            iconBox.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            iconBox.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),

            textColumn.leadingAnchor.constraint(equalTo: iconBox.trailingAnchor, constant: 13),
            textColumn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            textColumn.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            textColumn.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),

            defaultLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            defaultLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            defaultLabel.leadingAnchor.constraint(greaterThanOrEqualTo: textColumn.trailingAnchor, constant: 10),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(isInstalled ? .button : .group)
    }
}

@MainActor
private final class TerminalAppIconView: NSView {
    private let imageView = NSImageView()
    private let usesFallbackWell: Bool

    init(icon: NSImage?, fallbackSymbolName: String) {
        self.usesFallbackWell = (icon == nil)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setAccessibilityHidden(true)

        imageView.translatesAutoresizingMaskIntoConstraints = false
        if let icon {
            imageView.image = icon
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.contentTintColor = nil
            imageView.alphaValue = 1
            addSubview(imageView)

            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: 44),
                heightAnchor.constraint(equalToConstant: 44),
                imageView.topAnchor.constraint(equalTo: topAnchor),
                imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
                imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
        } else {
            imageView.image = NSImage(systemSymbolName: fallbackSymbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 20, weight: .regular))
            imageView.contentTintColor = .secondaryLabelColor
            addSubview(imageView)

            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: 44),
                heightAnchor.constraint(equalToConstant: 44),
                imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
                imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if usesFallbackWell {
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard usesFallbackWell else { return }

        let fillPath = NSBezierPath(roundedRect: bounds, xRadius: 11, yRadius: 11)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        fillPath.fill()

        let strokeRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let strokePath = NSBezierPath(roundedRect: strokeRect, xRadius: 11, yRadius: 11)
        strokePath.lineWidth = 1
        NSColor.secondaryLabelColor.withAlphaComponent(0.20).setStroke()
        strokePath.stroke()
    }
}
