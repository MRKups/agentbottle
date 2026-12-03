import AppKit
import Foundation

@MainActor
final class EmptyStateView: NSView {
    init(
        symbolName: String,
        title: String,
        description: String,
        buttonTitle: String? = nil,
        onAction: (@MainActor () -> Void)? = nil,
        iconPointSize: CGFloat = 36,
        titleStyle: NSFont.TextStyle = .title2,
        descriptionStyle: NSFont.TextStyle = .body,
        maxDescriptionWidth: CGFloat? = 440,
        centerVertically: Bool = false,
        topInset: CGFloat = 60,
        bottomInset: CGFloat = 40
    ) {
        super.init(frame: .zero)
        setupViews(
            symbolName: symbolName,
            title: title,
            description: description,
            buttonTitle: buttonTitle,
            onAction: onAction,
            iconPointSize: iconPointSize,
            titleStyle: titleStyle,
            descriptionStyle: descriptionStyle,
            maxDescriptionWidth: maxDescriptionWidth,
            centerVertically: centerVertically,
            topInset: topInset,
            bottomInset: bottomInset
        )
    }

    required init?(coder: NSCoder) {
        nil
    }

    private func setupViews(
        symbolName: String,
        title: String,
        description: String,
        buttonTitle: String?,
        onAction: (@MainActor () -> Void)?,
        iconPointSize: CGFloat,
        titleStyle: NSFont.TextStyle,
        descriptionStyle: NSFont.TextStyle,
        maxDescriptionWidth: CGFloat?,
        centerVertically: Bool,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) {
        let iconView = NSImageView()
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: iconPointSize, weight: .regular))
        iconView.contentTintColor = .secondaryLabelColor

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.preferredFont(forTextStyle: titleStyle)
        titleLabel.alignment = .center

        let descriptionLabel = AppKitControls.wrappingLabel(description)
        descriptionLabel.font = NSFont.preferredFont(forTextStyle: descriptionStyle)
        descriptionLabel.textColor = .secondaryLabelColor
        descriptionLabel.alignment = .center
        descriptionLabel.maximumNumberOfLines = 0
        descriptionLabel.translatesAutoresizingMaskIntoConstraints = false
        if let maxDescriptionWidth {
            descriptionLabel.widthAnchor.constraint(lessThanOrEqualToConstant: maxDescriptionWidth).isActive = true
        }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = centerVertically ? 8 : 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(descriptionLabel)

        if let buttonTitle, let onAction {
            stack.addArrangedSubview(ActionButton.push(title: buttonTitle, onClick: onAction))
        }

        addSubview(stack)

        var constraints = [
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
        ]
        if centerVertically {
            constraints.append(stack.centerYAnchor.constraint(equalTo: centerYAnchor))
            constraints.append(stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 16))
            constraints.append(stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -16))
        } else {
            constraints.append(stack.topAnchor.constraint(equalTo: topAnchor, constant: topInset))
            constraints.append(stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottomInset))
        }
        NSLayoutConstraint.activate(constraints)
    }
}
