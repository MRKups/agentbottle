import AppKit
import Foundation

@MainActor
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
enum AppKitControls {
    static func leadingAligned(_ control: NSView) -> NSView {
        let container = NSView()
        control.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(control)
        NSLayoutConstraint.activate([
            control.topAnchor.constraint(equalTo: container.topAnchor),
            control.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            control.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            control.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor),
        ])
        return container
    }

    static func horizontalRow(
        spacing: CGFloat,
        alignment: NSLayoutConstraint.Attribute = .centerY,
        views: [NSView]
    ) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = alignment
        stack.spacing = spacing
        for view in views {
            stack.addArrangedSubview(view)
        }
        return stack
    }

    static func bodyLabel(
        _ text: String,
        color: NSColor = .labelColor,
        monospaced: Bool = false,
        selectable: Bool = false
    ) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        let size = NSFont.preferredFont(forTextStyle: .body).pointSize
        label.font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            : NSFont.preferredFont(forTextStyle: .body)
        label.textColor = color
        label.isSelectable = selectable
        return label
    }

    static func calloutLabel(
        _ text: String,
        color: NSColor = .secondaryLabelColor,
        monospaced: Bool = false,
        monospacedDigits: Bool = false,
        selectable: Bool = false
    ) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        let size = NSFont.preferredFont(forTextStyle: .callout).pointSize
        if monospaced {
            label.font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        } else if monospacedDigits {
            label.font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        } else {
            label.font = NSFont.preferredFont(forTextStyle: .callout)
        }
        label.textColor = color
        label.isSelectable = selectable
        return label
    }

    static func wrappingLabel(_ text: String = "") -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        // AppKit's wrapping label allows text selection by default.
        label.isSelectable = false
        return label
    }

    static func footnoteLabel(_ text: String, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let label = wrappingLabel(text)
        label.font = NSFont.preferredFont(forTextStyle: .footnote)
        label.textColor = color
        label.maximumNumberOfLines = 0
        return label
    }

    static func separatorDot(font: NSFont = NSFont.preferredFont(forTextStyle: .body)) -> NSTextField {
        let label = NSTextField(labelWithString: "\u{00B7}")
        label.font = font
        label.textColor = .tertiaryLabelColor
        return label
    }

    static func smallSpinner(startAnimating: Bool = true) -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        if startAnimating {
            spinner.startAnimation(nil)
        }
        return spinner
    }
}
