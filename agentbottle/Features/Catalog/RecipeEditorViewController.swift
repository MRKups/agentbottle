import AgentBottleContracts
import AppKit

@MainActor
final class RecipeEditorViewController: NSViewController {
    private static let starter = LocalRecipeDraft(
        name: "Hello Workspace",
        executable: "hello-workspace",
        script: """
        #!/bin/bash
        set -euo pipefail

        # This runs in Linux before your project folder is shared.
        # Replace this example with install steps for Ubuntu on ARM64.
        # Set Launch command to the executable you install, without arguments.
        # Leave Detection command blank unless the tool needs an extra check.
        cat > /usr/local/bin/hello-workspace <<'EOF'
        #!/bin/bash
        echo "Hello from your Workspace!"
        EOF
        chmod +x /usr/local/bin/hello-workspace

        """
    )
    private static let buildNotice = "Only use scripts you trust. They run as root inside Linux. Don’t include passwords or tokens."

    private let nameField = NSTextField()
    private let executableField = NSTextField()
    private let detectionField = NSTextField()
    private let scriptView = NSTextView()
    private let noticeLabel = AppKitControls.footnoteLabel(RecipeEditorViewController.buildNotice)

    var draft: LocalRecipeDraft {
        loadViewIfNeeded()
        let detection = detectionField.currentEditor()?.string ?? detectionField.stringValue
        return LocalRecipeDraft(
            name: nameField.currentEditor()?.string ?? nameField.stringValue,
            executable: executableField.currentEditor()?.string ?? executableField.stringValue,
            script: scriptView.string,
            detectionCommand: detection.isEmpty ? nil : detection
        )
    }

    var hasChanges: Bool { draft != Self.starter }

    override func loadView() {
        let host = NSView()
        let header = PageTitleView(
            title: "Add Recipe",
            subtitle: "Edit this example or import a Bash .sh file. Saving adds the recipe to the Catalog without running it."
        )
        nameField.placeholderString = "My Tool"
        executableField.placeholderString = "my-tool or /usr/local/bin/my-tool"
        executableField.toolTip = "Enter the Linux executable name or full path, without arguments."
        detectionField.placeholderString = "Example: my-tool --version"
        detectionField.toolTip = "A read-only Bash check that exits with status 0 when the tool is ready. It can run more than once as root while the project folder is mounted."
        let fields = NSStackView(views: [
            makeField(nameField, label: "Recipe name"),
            makeField(executableField, label: "Launch command"),
        ])
        fields.orientation = .horizontal
        fields.alignment = .top
        fields.distribution = .fillEqually
        fields.spacing = 12
        nameField.nextKeyView = executableField
        executableField.nextKeyView = detectionField
        detectionField.nextKeyView = scriptView

        let detection = makeField(detectionField, label: "Detection command (optional)")
        let scriptLabel = NSTextField(labelWithString: "Build script")
        scriptLabel.font = NSFont.preferredFont(forTextStyle: .headline)
        let editor = makeScriptEditor()
        let content = NSStackView(views: [header, fields, detection, scriptLabel, editor, noticeLabel])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.setCustomSpacing(6, after: scriptLabel)
        content.setCustomSpacing(8, after: editor)
        content.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: host.safeAreaLayoutGuide.topAnchor, constant: 16),
            content.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -24),
            content.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -24),
            header.widthAnchor.constraint(equalTo: content.widthAnchor),
            fields.widthAnchor.constraint(equalTo: content.widthAnchor),
            detection.widthAnchor.constraint(equalTo: content.widthAnchor),
            editor.widthAnchor.constraint(equalTo: content.widthAnchor),
            noticeLabel.widthAnchor.constraint(equalTo: content.widthAnchor),
        ])
        apply(Self.starter)
        view = host
    }

    func loadImportedScript(_ script: String, suggestedName: String) {
        loadViewIfNeeded()
        if [nameField, executableField, detectionField].contains(where: { $0.currentEditor() != nil }) {
            view.window?.makeFirstResponder(nil)
        }
        apply(LocalRecipeDraft(name: suggestedName, executable: "", script: script))
    }

    func setOperationStatus(_ status: String?) {
        loadViewIfNeeded()
        nameField.isEnabled = status == nil
        executableField.isEnabled = status == nil
        detectionField.isEnabled = status == nil
        scriptView.isEditable = status == nil
        noticeLabel.stringValue = status ?? Self.buildNotice
    }

    private func apply(_ draft: LocalRecipeDraft) {
        nameField.stringValue = draft.name
        executableField.stringValue = draft.executable
        detectionField.stringValue = draft.detectionCommand ?? ""
        scriptView.string = draft.script
        let start = NSRange(location: 0, length: 0)
        scriptView.setSelectedRange(start)
        scriptView.scrollRangeToVisible(start)
    }

    private func makeField(_ field: NSTextField, label title: String) -> NSStackView {
        let label = AppKitControls.calloutLabel(title)
        field.setAccessibilityLabel(title)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [label, field])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func makeScriptEditor() -> NSScrollView {
        scriptView.isRichText = false
        scriptView.importsGraphics = false
        scriptView.allowsUndo = true
        scriptView.isAutomaticQuoteSubstitutionEnabled = false
        scriptView.isAutomaticDashSubstitutionEnabled = false
        scriptView.isAutomaticTextReplacementEnabled = false
        scriptView.isAutomaticSpellingCorrectionEnabled = false
        scriptView.isContinuousSpellCheckingEnabled = false
        scriptView.setAccessibilityLabel("Build script")
        scriptView.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        scriptView.textColor = .textColor
        scriptView.backgroundColor = .textBackgroundColor
        scriptView.textContainerInset = NSSize(width: 8, height: 8)
        scriptView.isVerticallyResizable = true
        scriptView.isHorizontallyResizable = false
        scriptView.autoresizingMask = [.width]
        scriptView.textContainer?.widthTracksTextView = true

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.backgroundColor = .textBackgroundColor
        scroll.documentView = scriptView
        return scroll
    }
}
