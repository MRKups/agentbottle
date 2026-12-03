import AppKit
import Foundation

@MainActor
enum HairlineDivider {
    static func make() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        box.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return box
    }
}

@MainActor
final class KeyValueRowView: NSView {
    private static let columnSpacing: CGFloat = 20

    let titleLabel = NSTextField(labelWithString: "")
    let valueView: NSView
    let labelWidth: CGFloat

    private(set) var isStacked = false
    private var horizontalConstraints: [NSLayoutConstraint] = []
    private var stackedConstraints: [NSLayoutConstraint] = []
    private let compactThreshold: CGFloat

    init(
        label: String,
        labelWidth: CGFloat = 200,
        valueView: NSView,
        minimumValueWidth: CGFloat = 0,
        valueBaselineView: NSView? = nil
    ) {
        self.valueView = valueView
        self.labelWidth = labelWidth
        compactThreshold = max(labelWidth + 120, 320, labelWidth + Self.columnSpacing + minimumValueWidth)
        super.init(frame: .zero)
        titleLabel.stringValue = label
        setupViews(valueBaselineView: valueBaselineView)
    }

    convenience init(
        label: String,
        value: String,
        labelWidth: CGFloat = 200,
        monospaced: Bool = false,
        selectable: Bool = false,
        secondary: Bool = false,
        middleTruncated: Bool = false,
        toolTip: String? = nil
    ) {
        let labelView = NSTextField(labelWithString: value)
        labelView.isSelectable = selectable
        labelView.textColor = secondary ? .secondaryLabelColor : .labelColor
        if monospaced {
            let size = NSFont.preferredFont(forTextStyle: .body).pointSize
            labelView.font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        } else {
            labelView.font = NSFont.preferredFont(forTextStyle: .body)
        }
        if middleTruncated {
            labelView.lineBreakMode = .byTruncatingMiddle
        } else {
            labelView.lineBreakMode = .byTruncatingTail
        }
        labelView.maximumNumberOfLines = 1
        labelView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let toolTip {
            labelView.toolTip = toolTip
        }
        self.init(label: label, labelWidth: labelWidth, valueView: labelView)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        if bounds.width > 0 {
            let shouldStack = bounds.width < compactThreshold
            if shouldStack != isStacked {
                isStacked = shouldStack
                applyLayoutMode()
            }
        }
        super.layout()
    }

    private func setupViews(valueBaselineView: NSView?) {
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = NSFont.preferredFont(forTextStyle: .body)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.alignment = .right
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        valueView.translatesAutoresizingMaskIntoConstraints = false
        valueView.setContentHuggingPriority(.defaultLow, for: .horizontal)

        addSubview(titleLabel)
        addSubview(valueView)

        let valueTop = valueView.topAnchor.constraint(equalTo: topAnchor)
        valueTop.priority = NSLayoutConstraint.Priority(749)
        let valueBottom = valueView.bottomAnchor.constraint(equalTo: bottomAnchor)
        valueBottom.priority = NSLayoutConstraint.Priority(749)

        let horizontalTrailing = valueView is WrapFlowView
            ? valueView.trailingAnchor.constraint(equalTo: trailingAnchor)
            : valueView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor)

        var horizontal = [
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            titleLabel.widthAnchor.constraint(equalToConstant: labelWidth),
            valueView.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: Self.columnSpacing),
            horizontalTrailing,
            valueView.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            valueView.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            valueTop,
            valueBottom,
            titleLabel.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            titleLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ]

        let defaultBaselineView = valueView is NSTextField || valueView is NSButton ? valueView : nil
        if let baselineView = valueBaselineView ?? defaultBaselineView {
            horizontal.append(titleLabel.firstBaselineAnchor.constraint(equalTo: baselineView.firstBaselineAnchor))
        } else {
            horizontal.append(titleLabel.centerYAnchor.constraint(equalTo: valueView.centerYAnchor))
        }

        let stackedTrailing = valueView is WrapFlowView
            ? valueView.trailingAnchor.constraint(equalTo: trailingAnchor)
            : valueView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor)

        let stacked = [
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            titleLabel.topAnchor.constraint(equalTo: topAnchor),
            valueView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackedTrailing,
            valueView.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            valueView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]

        horizontalConstraints = horizontal
        stackedConstraints = stacked
        NSLayoutConstraint.activate(horizontalConstraints)
    }

    private func applyLayoutMode() {
        if isStacked {
            NSLayoutConstraint.deactivate(horizontalConstraints)
            NSLayoutConstraint.activate(stackedConstraints)
            titleLabel.alignment = .left
            titleLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        } else {
            NSLayoutConstraint.deactivate(stackedConstraints)
            NSLayoutConstraint.activate(horizontalConstraints)
            titleLabel.alignment = .right
            titleLabel.font = NSFont.preferredFont(forTextStyle: .body)
        }
    }
}

@MainActor
final class KeyValueSectionView: NSView {
    let stackView = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setRows(_ rows: [NSView]) {
        for subview in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        for (index, row) in rows.enumerated() {
            if index > 0 {
                let divider = HairlineDivider.make()
                stackView.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
            }
            row.translatesAutoresizingMaskIntoConstraints = false
            stackView.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
        }
    }

    private func setupViews() {
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 12
        stackView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}
