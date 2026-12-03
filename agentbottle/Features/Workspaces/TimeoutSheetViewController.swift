import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class TimeoutSheetViewController: ObservingViewController {
    private let recovery: WorkspaceLifecycleRecovery
    private let isActionActive: @MainActor () -> Bool
    private let onRetry: @MainActor () -> Void
    private let onRecreate: @MainActor () -> Void
    private let onCancel: @MainActor () -> Void

    private let stackView = NSStackView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "Workspace Not Ready")
    private let messageLabel = AppKitControls.wrappingLabel()
    private let suggestionLabel = AppKitControls.wrappingLabel()
    private(set) var diagnosticsTextView: NSTextView?

    let activityIndicator = AppKitControls.smallSpinner(startAnimating: false)
    let cancelButton = NSButton(title: "Close", target: nil, action: nil)
    let recreateButton = NSButton(title: "Recreate…", target: nil, action: nil)
    let retryButton = NSButton(title: "Retry", target: nil, action: nil)

    init(
        recovery: WorkspaceLifecycleRecovery,
        isActionActive: @escaping @MainActor () -> Bool,
        onRetry: @escaping @MainActor () -> Void,
        onRecreate: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        self.recovery = recovery
        self.isActionActive = isActionActive
        self.onRetry = onRetry
        self.onRecreate = onRecreate
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 36, weight: .regular))
        iconView.contentTintColor = .systemYellow

        titleLabel.font = NSFont.systemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize,
            weight: .semibold
        )
        titleLabel.alignment = .center

        messageLabel.stringValue = recovery.error.errorDescription ?? "The Workspace did not become ready in time."
        messageLabel.font = NSFont.preferredFont(forTextStyle: .body)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.alignment = .center
        messageLabel.maximumNumberOfLines = 0

        stackView.orientation = .vertical
        stackView.alignment = .centerX
        stackView.spacing = 16
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(iconView)
        stackView.addArrangedSubview(titleLabel)
        stackView.addArrangedSubview(messageLabel)
        let notice = AppKitControls.footnoteLabel("Closing this check does not stop the Workspace. Use Stop Workspace to end its sessions.")
        stackView.addArrangedSubview(notice)
        notice.widthAnchor.constraint(lessThanOrEqualToConstant: 372).isActive = true

        if let suggestion = recovery.error.recoverySuggestion, !suggestion.isEmpty {
            suggestionLabel.stringValue = suggestion
            suggestionLabel.font = NSFont.preferredFont(forTextStyle: .callout)
            suggestionLabel.textColor = .tertiaryLabelColor
            suggestionLabel.alignment = .center
            suggestionLabel.maximumNumberOfLines = 0
            stackView.addArrangedSubview(suggestionLabel)
            suggestionLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 372).isActive = true
        }

        if !recovery.readinessDiagnostics.isEmpty {
            let section = makeDiagnosticsSection(diagnostics: recovery.readinessDiagnostics)
            stackView.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
        }

        let buttonRow = makeButtonRow()
        stackView.addArrangedSubview(buttonRow)

        root.addSubview(stackView)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 420),
            stackView.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            stackView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stackView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stackView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -24),
            messageLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 372),
        ])

        view = root
    }

    override func renderObservedState() {
        syncActionState()
    }

    private func syncActionState() {
        let active = isActionActive()
        cancelButton.isEnabled = !active
        recreateButton.isEnabled = !active
        retryButton.isEnabled = !active

        if active {
            activityIndicator.isHidden = false
            activityIndicator.startAnimation(nil)
        } else {
            activityIndicator.stopAnimation(nil)
            activityIndicator.isHidden = true
        }
    }

    private func makeDiagnosticsSection(diagnostics: [ReadinessAttemptDiagnostic]) -> NSView {
        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 4
        container.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(labelWithString: "Readiness checks")
        heading.font = NSFont.preferredFont(forTextStyle: .headline)
        heading.textColor = .labelColor

        let logView = LogTranscriptView(
            fontTextStyle: .caption1,
            borderType: .bezelBorder,
            drawsBackground: true,
            textContainerInset: NSSize(width: 4, height: 6)
        )
        logView.setText(diagnostics.map(Self.formatDiagnostic).joined(separator: "\n"))
        self.diagnosticsTextView = logView.textView

        container.addArrangedSubview(heading)
        container.addArrangedSubview(logView)

        NSLayoutConstraint.activate([
            logView.widthAnchor.constraint(equalTo: container.widthAnchor),
            logView.heightAnchor.constraint(equalToConstant: 120),
        ])

        return container
    }

    private func makeButtonRow() -> NSStackView {
        activityIndicator.isHidden = true

        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(handleCancel(_:))
        cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true

        recreateButton.bezelStyle = .rounded
        recreateButton.target = self
        recreateButton.action = #selector(handleRecreate(_:))
        recreateButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        recreateButton.isHidden = !recovery.canRecreate

        retryButton.bezelStyle = .rounded
        retryButton.keyEquivalent = "\r"
        retryButton.bezelColor = .controlAccentColor
        retryButton.target = self
        retryButton.action = #selector(handleRetry(_:))
        retryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.addArrangedSubview(activityIndicator)
        row.addArrangedSubview(cancelButton)
        row.addArrangedSubview(recreateButton)
        row.addArrangedSubview(retryButton)
        return row
    }

    private static func formatDiagnostic(_ diagnostic: ReadinessAttemptDiagnostic) -> String {
        let elapsed = String(format: "%.1f", diagnostic.elapsed)
        return "Attempt \(diagnostic.attempt)/\(diagnostic.maxAttempts), \(elapsed)s: \(diagnostic.message)"
    }

    @objc private func handleCancel(_ sender: Any?) {
        onCancel()
    }

    @objc private func handleRecreate(_ sender: Any?) {
        onRecreate()
    }

    @objc private func handleRetry(_ sender: Any?) {
        onRetry()
    }
}
