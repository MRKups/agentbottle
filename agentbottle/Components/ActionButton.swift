import AppKit
import Foundation

@MainActor
final class ActionButton: NSButton {
    private let onClick: @MainActor () -> Void

    private init(title: String, onClick: @escaping @MainActor () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        self.title = title
        self.target = self
        self.action = #selector(handleClick(_:))
    }

    required init?(coder: NSCoder) {
        nil
    }

    static func push(
        title: String,
        symbolName: String? = nil,
        prominent: Bool = false,
        destructive: Bool = false,
        controlSize: NSControl.ControlSize = .regular,
        toolTip: String? = nil,
        accessibilityLabel: String? = nil,
        onClick: @escaping @MainActor () -> Void
    ) -> ActionButton {
        let button = ActionButton(title: title, onClick: onClick)
        button.bezelStyle = .rounded
        button.controlSize = controlSize
        button.font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: controlSize))
        if prominent {
            button.bezelColor = .controlAccentColor
        }
        button.hasDestructiveAction = destructive
        if let symbolName {
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel ?? title)
            button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        button.toolTip = toolTip
        if let accessibilityLabel {
            button.setAccessibilityLabel(accessibilityLabel)
        }
        return button
    }

    static func borderless(
        title: String? = nil,
        symbolName: String? = nil,
        tintColor: NSColor? = nil,
        font: NSFont? = nil,
        toolTip: String? = nil,
        accessibilityLabel: String? = nil,
        onClick: @escaping @MainActor () -> Void
    ) -> ActionButton {
        let resolvedTitle = title ?? ""
        let button = ActionButton(title: resolvedTitle, onClick: onClick)
        button.isBordered = false
        button.setButtonType(.momentaryChange)
        if let font {
            button.font = font
        }
        if let tintColor {
            button.contentTintColor = tintColor
            if let title, !title.isEmpty {
                var attributes: [NSAttributedString.Key: Any] = [
                    .foregroundColor: tintColor,
                ]
                if let font {
                    attributes[.font] = font
                }
                button.attributedTitle = NSAttributedString(string: title, attributes: attributes)
            }
        }
        if let symbolName {
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel ?? title)
            button.imagePosition = resolvedTitle.isEmpty ? .imageOnly : .imageLeading
        }
        button.toolTip = toolTip
        if let accessibilityLabel {
            button.setAccessibilityLabel(accessibilityLabel)
        }
        return button
    }

    @objc private func handleClick(_ sender: Any?) {
        onClick()
    }
}
