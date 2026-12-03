import AppKit
import Foundation

@MainActor
final class StorageRecoveryViewController: ObservingViewController {
    private let storageRecovery: WorkspaceStorageRecoveryController
    private let terminationController: AppTerminationController
    private let onRetry: @MainActor () -> Void
    private let onRequestReset: @MainActor () -> Void

    private let stackView = NSStackView()
    private let spinner = NSProgressIndicator()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let messageLabel = AppKitControls.wrappingLabel()
    private let buttonRow = NSStackView()
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private let resetButton = NSButton(title: "Reset Workspace List…", target: nil, action: nil)

    init(
        storageRecovery: WorkspaceStorageRecoveryController,
        terminationController: AppTerminationController,
        onRetry: @escaping @MainActor () -> Void,
        onRequestReset: @escaping @MainActor () -> Void
    ) {
        self.storageRecovery = storageRecovery
        self.terminationController = terminationController
        self.onRetry = onRetry
        self.onRequestReset = onRequestReset
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        let root = NSView()

        spinner.style = .spinning
        spinner.controlSize = .regular

        iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 36, weight: .regular))
        iconView.contentTintColor = .secondaryLabelColor

        titleLabel.font = NSFont.preferredFont(forTextStyle: .title2)
        titleLabel.alignment = .center

        messageLabel.font = NSFont.preferredFont(forTextStyle: .body)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.alignment = .center
        messageLabel.maximumNumberOfLines = 0
        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true

        retryButton.bezelStyle = .rounded
        retryButton.target = self
        retryButton.action = #selector(handleRetry(_:))

        resetButton.bezelStyle = .rounded
        resetButton.target = self
        resetButton.action = #selector(handleReset(_:))

        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10
        buttonRow.alignment = .centerY
        buttonRow.addArrangedSubview(retryButton)
        buttonRow.addArrangedSubview(resetButton)

        stackView.orientation = .vertical
        stackView.alignment = .centerX
        stackView.spacing = 12
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(spinner)
        stackView.addArrangedSubview(iconView)
        stackView.addArrangedSubview(titleLabel)
        stackView.addArrangedSubview(messageLabel)
        stackView.addArrangedSubview(buttonRow)

        root.addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            stackView.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            stackView.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 24),
            stackView.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -24),
        ])

        view = root
    }

    override func renderObservedState() {
        render()
    }

    private func render() {
        if terminationController.isWorkspaceDataResetInProgress {
            spinner.isHidden = false
            spinner.startAnimation(nil)
            iconView.isHidden = true
            titleLabel.stringValue = "Resetting Workspace data..."
            titleLabel.isHidden = false
            messageLabel.isHidden = true
            buttonRow.isHidden = true
        } else if storageRecovery.error != nil {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            iconView.isHidden = false
            titleLabel.stringValue = storageRecovery.title
            titleLabel.isHidden = false
            messageLabel.stringValue = storageRecovery.message
            messageLabel.isHidden = false
            buttonRow.isHidden = false
            resetButton.isHidden = !storageRecovery.canResetWorkspaceData
        } else {
            spinner.isHidden = false
            spinner.startAnimation(nil)
            iconView.isHidden = true
            titleLabel.stringValue = "Opening Workspace data..."
            titleLabel.isHidden = false
            messageLabel.isHidden = true
            buttonRow.isHidden = true
        }
    }

    @objc private func handleRetry(_ sender: Any?) {
        onRetry()
    }

    @objc private func handleReset(_ sender: Any?) {
        onRequestReset()
    }
}
