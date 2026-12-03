import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class WorkspaceBuildLogSheetController: NSViewController {
    private let workspace: Workspace
    private var entries: [BuildHistoryEntry]?
    private let loadHistory: @MainActor () async throws -> [BuildHistoryEntry]
    private let liveOutput: @MainActor () -> [String]
    private let onCopyAll: @MainActor (String) -> Void
    private let liveObservation = ObservationController()
    private let logView = LogTranscriptView()
    private var liveLines: [String] = []
    private var loadFailed = false

    private let titleLabel = NSTextField(labelWithString: "")
    private let copyAllButton = NSButton(title: "Copy all", target: nil, action: nil)
    private let doneButton = NSButton(title: "Done", target: nil, action: nil)
    private let bodyContainer = NSView()
    private var loadTask: Task<Void, Never>?

    init(
        workspace: Workspace,
        initialEntries: [BuildHistoryEntry]?,
        loadHistory: @escaping @MainActor () async throws -> [BuildHistoryEntry],
        liveOutput: @escaping @MainActor () -> [String] = { [] },
        onCopyAll: @escaping @MainActor (String) -> Void
    ) {
        self.workspace = workspace
        self.entries = initialEntries
        self.loadHistory = loadHistory
        self.liveOutput = liveOutput
        self.onCopyAll = onCopyAll
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = "\(workspace.name) build log"
        titleLabel.font = NSFont.preferredFont(forTextStyle: .headline)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\u{1b}"
        doneButton.target = self
        doneButton.action = #selector(handleDone(_:))

        copyAllButton.bezelStyle = .rounded
        copyAllButton.toolTip = "Review the build log for private details before sharing."
        copyAllButton.target = self
        copyAllButton.action = #selector(handleCopyAll(_:))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerBar = NSStackView()
        headerBar.orientation = .horizontal
        headerBar.alignment = .centerY
        headerBar.spacing = 10
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addArrangedSubview(titleLabel)
        headerBar.addArrangedSubview(spacer)
        headerBar.addArrangedSubview(copyAllButton)
        headerBar.addArrangedSubview(doneButton)

        let divider = HairlineDivider.make()

        bodyContainer.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerBar)
        root.addSubview(divider)
        root.addSubview(bodyContainer)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 560),
            root.heightAnchor.constraint(equalToConstant: 440),

            headerBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            headerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            headerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            divider.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: 12),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            bodyContainer.topAnchor.constraint(equalTo: divider.bottomAnchor),
            bodyContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bodyContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bodyContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        view = root
        renderBody()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        liveObservation.stop()
        liveObservation.observe { [weak self] in
            guard let self else { return }
            let lines = liveOutput()
            guard lines != liveLines else { return }
            liveLines = lines
            renderBody()
        }
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let fetched = try await loadHistory()
                guard !Task.isCancelled else { return }
                entries = fetched
                loadFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                loadFailed = true
            }
            renderBody()
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        liveObservation.stop()
        loadTask?.cancel()
        loadTask = nil
    }

    private func renderBody() {
        let transcript = transcriptText(readable: true)
        let hasOutput = !liveLines.isEmpty || entries?.isEmpty == false
        copyAllButton.isHidden = !hasOutput
        if hasOutput {
            if logView.superview == nil {
                bodyContainer.subviews.forEach { $0.removeFromSuperview() }
                bodyContainer.addSubview(logView)
                NSLayoutConstraint.activate([
                    logView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
                    logView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
                    logView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
                    logView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
                ])
            }
            logView.setText(transcript.isEmpty ? "No build output to display." : transcript, scrollToEnd: true)
            return
        }

        bodyContainer.subviews.forEach { $0.removeFromSuperview() }

        if entries == nil && !loadFailed {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .regular
            spinner.startAnimation(nil)
            spinner.translatesAutoresizingMaskIntoConstraints = false
            bodyContainer.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: bodyContainer.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: bodyContainer.centerYAnchor),
            ])
            return
        }

        let emptyView = EmptyStateView(
            symbolName: "list.bullet.rectangle",
            title: loadFailed ? "Build history unavailable" : "No build history",
            description: loadFailed ? "Could not read the saved build log. Reopen it to try again."
                : "This Workspace has no recorded build activity.",
            iconPointSize: 32,
            titleStyle: .headline,
            descriptionStyle: .callout,
            maxDescriptionWidth: nil,
            centerVertically: true
        )
        emptyView.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(emptyView)
        NSLayoutConstraint.activate([
            emptyView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            emptyView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            emptyView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            emptyView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
        ])
    }

    private func transcriptText(readable: Bool) -> String {
        if !liveLines.isEmpty {
            let output = liveLines.joined(separator: "\n")
            if !readable { return LogTranscriptView.plainText(output) }
            let transcript = LogTranscriptView.readableBuildOutput(output)
            if !transcript.isEmpty { return transcript }
        }
        let sorted = entries?.sorted(by: { $0.timestamp < $1.timestamp }) ?? []
        return Self.buildTranscriptText(for: sorted, readable: readable)
    }

    @objc private func handleDone(_ sender: Any?) {
        dismiss(nil)
    }

    @objc private func handleCopyAll(_ sender: Any?) {
        let transcript = transcriptText(readable: false)
        if !transcript.isEmpty { onCopyAll(transcript) }
    }

    private static func buildTranscriptText(for entries: [BuildHistoryEntry], readable: Bool) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        formatter.dateStyle = .none

        let transcript = entries.compactMap { entry -> String? in
            let message = readable && entry.category == .build
                ? LogTranscriptView.readableBuildOutput(entry.message)
                : entry.message
            let reason = entry.failureReason.map { readable ? LogTranscriptView.readableBuildOutput($0) : $0 }
            if readable, entry.category == .build, message.isEmpty, entry.stage == nil, reason?.isEmpty != false {
                return nil
            }
            var line = "[\(formatter.string(from: entry.timestamp))]"
            if let stage = entry.stage {
                line += " [\(stage.displayName)]"
            }
            if !message.isEmpty {
                line += " \(message)"
            }
            if let reason, !reason.isEmpty, reason != message {
                line += "\n  Error: \(reason)"
            }
            return line
        }.joined(separator: "\n")
        return LogTranscriptView.plainText(transcript)
    }
}
