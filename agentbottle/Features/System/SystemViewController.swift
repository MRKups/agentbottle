import AgentBottleContracts
import AppKit
import Foundation

@MainActor
final class SystemViewController: ObservingViewController {
    private enum CopiedCommand: Equatable {
        case homebrewInstall
        case runtimeUpgrade
        case serviceRestart
    }

    private struct RuntimeRenderSnapshot: Equatable {
        let isChecking: Bool
        let allMet: Bool
        let lastCheckedAt: Date?
        let containerRuntime: PrerequisiteStatus
        let runtimeVersion: ContainerRuntimeVersion?
        let runtimeInstallationSource: ContainerRuntimeInstallationSource?
        let runtimePath: String?
        let alternateRuntimePaths: [String]
        let unsupportedRuntime: ContainerRuntimeUnsupportedVersion?
        let runtimeUpdateState: RuntimeUpdateCheckState
        let isPerformingSystemOperation: Bool
        let isStartingService: Bool
        let serviceVersionSkew: ContainerControlPlaneProbe?
        let containerService: PrerequisiteStatus
        let isConfiguringKernel: Bool
        let linuxKernel: PrerequisiteStatus
        let kernelLocation: URL?
    }

    private let state: PrerequisiteState
    private let checker: SystemPrerequisiteChecker
    private let desktopEffects: DesktopEffects
    private let hostInfo: HostSystemSnapshot

    private let pageScrollView = PageScrollView(hasToolbar: false)
    private let runtimeKeyValues = KeyValueSectionView()
    private let supportKeyValues = KeyValueSectionView()

    private var copiedCommand: CopiedCommand?
    private var copiedResetTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var copyButtonsByKind: [CopiedCommand: (button: ActionButton, defaultTitle: String)] = [:]
    private var lastRuntimeSnapshot: RuntimeRenderSnapshot?
    private var hasRenderedSupportSection = false
    private var lastContainerDataURL: URL?

    var runtimeSectionRows: [NSView] {
        runtimeKeyValues.stackView.arrangedSubviews
    }

    init(
        state: PrerequisiteState,
        checker: SystemPrerequisiteChecker,
        desktopEffects: DesktopEffects,
        hostInfo: HostSystemSnapshot = .current()
    ) {
        self.state = state
        self.checker = checker
        self.desktopEffects = desktopEffects
        self.hostInfo = hostInfo
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        pageScrollView.setHeader(PageTitleView(title: "System"))

        let runtimeSection = PageSectionView(title: "Runtime")
        runtimeSection.setContentView(runtimeKeyValues)

        let machineSection = makeMachineSection()

        let supportSection = PageSectionView(title: "Application Data")
        supportSection.setContentView(supportKeyValues)

        pageScrollView.setContentViews([
            runtimeSection,
            machineSection,
            supportSection,
        ])

        view = pageScrollView
    }

    override func stopObserving() {
        super.stopObserving()
        actionTask?.cancel()
        actionTask = nil
        copiedResetTask?.cancel()
        copiedResetTask = nil
    }

    override func renderObservedState() {
        render()
    }

    private func render() {
        let runtimeSnapshot = makeRuntimeRenderSnapshot()
        if lastRuntimeSnapshot != runtimeSnapshot {
            lastRuntimeSnapshot = runtimeSnapshot
            renderRuntimeSection()
        }

        let containerDataURL = state.containerDataURL
        if !hasRenderedSupportSection || lastContainerDataURL != containerDataURL {
            hasRenderedSupportSection = true
            lastContainerDataURL = containerDataURL
            renderSupportSection()
        }
    }

    private func makeRuntimeRenderSnapshot() -> RuntimeRenderSnapshot {
        RuntimeRenderSnapshot(
            isChecking: state.isChecking,
            allMet: state.allMet,
            lastCheckedAt: state.lastCheckedAt,
            containerRuntime: state.containerRuntime,
            runtimeVersion: state.runtimeVersion,
            runtimeInstallationSource: state.runtimeInstallationSource,
            runtimePath: state.runtimePath,
            alternateRuntimePaths: state.alternateRuntimePaths,
            unsupportedRuntime: state.unsupportedRuntime,
            runtimeUpdateState: state.runtimeUpdateState,
            isPerformingSystemOperation: state.isPerformingSystemOperation,
            isStartingService: state.isStartingService,
            serviceVersionSkew: state.serviceVersionSkew,
            containerService: state.containerService,
            isConfiguringKernel: state.isConfiguringKernel,
            linuxKernel: state.linuxKernel,
            kernelLocation: state.kernelLocation
        )
    }

    private func makeMachineSection() -> PageSectionView {
        let keyValues = KeyValueSectionView()
        keyValues.setRows([
            KeyValueRowView(label: "macOS", value: hostInfo.osVersion, selectable: true),
            KeyValueRowView(label: "CPU cores", value: "\(hostInfo.cpuCount)", selectable: true),
            KeyValueRowView(label: "Memory", value: "\(hostInfo.memoryGB) GB", selectable: true),
            KeyValueRowView(label: "Architecture", value: hostInfo.architecture, selectable: true),
            KeyValueRowView(label: "Hostname", value: hostInfo.hostname, monospaced: true, selectable: true),
            KeyValueRowView(label: "User", value: hostInfo.username, monospaced: true, selectable: true),
        ])
        let section = PageSectionView(title: "This Mac")
        section.setContentView(keyValues)
        return section
    }

    private func renderRuntimeSection() {
        copyButtonsByKind.removeAll()

        var rows: [NSView] = [
            KeyValueRowView(label: "Status", valueView: makeOverallStatusView()),
            KeyValueRowView(label: "CLI", valueView: makeCLIRowView()),
        ]

        if let path = state.runtimePath {
            rows.append(
                KeyValueRowView(
                    label: "Binary",
                    valueView: makePathRow(
                        path: path,
                        finderLabel: "Reveal Container Binary in Finder",
                        onOpen: { [desktopEffects] in
                            desktopEffects.revealInFinder(URL(fileURLWithPath: path))
                        }
                    )
                )
            )
        }

        if !state.alternateRuntimePaths.isEmpty {
            let joinedPaths = state.alternateRuntimePaths.joined(separator: ", ")
            let label = AppKitControls.bodyLabel(
                joinedPaths,
                color: .systemOrange,
                monospaced: true,
                selectable: true
            )
            label.lineBreakMode = .byTruncatingMiddle
            label.maximumNumberOfLines = 1
            label.toolTip = joinedPaths
            rows.append(KeyValueRowView(label: "Duplicate", valueView: label))
        }

        if showsRuntimeActionRow {
            rows.append(KeyValueRowView(label: "Action", valueView: makeRuntimeActionRow()))
        }

        rows.append(KeyValueRowView(label: "Service", valueView: makeServiceRowView()))
        rows.append(KeyValueRowView(label: "Linux kernel", valueView: makeKernelRowView()))

        if state.linuxKernel.isMet, let location = state.kernelLocation {
            rows.append(
                KeyValueRowView(
                    label: "Kernel file",
                    valueView: makePathRow(
                        path: location.path,
                        finderLabel: "Reveal Linux Kernel in Finder",
                        onOpen: { [desktopEffects] in
                            desktopEffects.revealInFinder(location)
                        }
                    )
                )
            )
        }

        runtimeKeyValues.setRows(rows)
    }

    private func renderSupportSection() {
        supportKeyValues.setRows([
            KeyValueRowView(
                label: "agentBottle",
                value: hostInfo.formattedAppVersion,
                monospaced: true,
                selectable: true
            ),
            KeyValueRowView(
                label: "App data",
                valueView: makeDirectoryRow(
                    url: hostInfo.appDataURL,
                    unavailableMessage: "Unavailable",
                    finderLabel: "Show App Data in Finder"
                )
            ),
            KeyValueRowView(
                label: "Container data",
                valueView: makeDirectoryRow(
                    url: state.containerDataURL,
                    unavailableMessage: "Not available",
                    finderLabel: "Show Container Data in Finder"
                )
            ),
        ])
    }

    private func makeOverallStatusView() -> NSView {
        if state.isChecking {
            return makeProgressLabel("Checking")
        }

        let statusText: String
        let statusColor: NSColor
        if state.allMet {
            statusText = "Ready"
            statusColor = .systemGreen
        } else {
            statusText = "Action needed"
            statusColor = .systemOrange
        }

        let label = AppKitControls.bodyLabel(statusText, color: statusColor)
        guard let checkedAt = state.lastCheckedAt else {
            return label
        }

        let timeLabel = AppKitControls.calloutLabel(
            checkedAt.formatted(date: .omitted, time: .shortened),
            color: .tertiaryLabelColor,
            monospacedDigits: true
        )

        return AppKitControls.horizontalRow(spacing: 10, views: [label, timeLabel])
    }

    private func makeCLIRowView() -> NSView {
        if state.containerRuntime.isChecking {
            return makeProgressLabel("Checking")
        }

        if let unsupported = state.unsupportedRuntime {
            var views: [NSView] = [
                AppKitControls.bodyLabel(
                    unsupported.installedVersion.description,
                    color: .systemRed,
                    monospaced: true,
                    selectable: true
                ),
                AppKitControls.calloutLabel(
                    "requires \(unsupported.minimumVersion.description)+",
                    color: .secondaryLabelColor,
                    monospacedDigits: true
                ),
            ]
            if unsupported.installationSource != .unknown {
                views.append(
                    AppKitControls.calloutLabel(unsupported.installationSource.displayName, color: .tertiaryLabelColor)
                )
            }
            return AppKitControls.horizontalRow(spacing: 8, views: views)
        }

        if state.containerRuntime.isMet, let version = state.runtimeVersion {
            var views: [NSView] = [
                AppKitControls.bodyLabel(version.description, color: .systemGreen, monospaced: true, selectable: true),
            ]
            if let source = state.runtimeInstallationSource, source != .unknown {
                views.append(AppKitControls.calloutLabel(source.displayName, color: .secondaryLabelColor))
            }
            views.append(makeRuntimeUpdateInlineControl())
            return AppKitControls.horizontalRow(spacing: 8, views: views)
        }

        switch state.containerRuntime {
        case .failed(let diagnostic):
            let message = AppKitControls.bodyLabel(diagnostic.message, color: .systemRed)
            let req = AppKitControls.calloutLabel(
                "requires \(ContainerRuntimeVersion.minimum.description)+",
                color: .secondaryLabelColor,
                monospacedDigits: true
            )
            return AppKitControls.horizontalRow(spacing: 8, views: [message, req])
        case .warning(let diagnostic):
            return AppKitControls.bodyLabel(diagnostic.message, color: .systemOrange)
        case .checking, .met:
            return NSView()
        }
    }

    private func makeRuntimeUpdateInlineControl() -> NSView {
        let isBusy = state.isPerformingSystemOperation
        switch state.runtimeUpdateState {
        case .idle:
            let button = ActionButton.borderless(
                title: "Check for update",
                tintColor: .secondaryLabelColor,
                font: NSFont.preferredFont(forTextStyle: .callout),
                onClick: { [weak self] in
                    self?.runCheckerAction { checker in
                        await checker.checkRuntimeUpdate()
                    }
                }
            )
            button.isEnabled = !isBusy
            return button
        case .checking:
            return AppKitControls.smallSpinner()
        case .upToDate:
            return AppKitControls.calloutLabel("Up to date", color: .secondaryLabelColor)
        case .updateAvailable(let release):
            return AppKitControls.calloutLabel(
                "\(release.version.description) available",
                color: .systemOrange,
                monospacedDigits: true
            )
        case .unavailable:
            let label = AppKitControls.calloutLabel("Check failed", color: .secondaryLabelColor)
            let retry = ActionButton.borderless(
                title: "Retry",
                tintColor: .secondaryLabelColor,
                font: NSFont.preferredFont(forTextStyle: .callout),
                onClick: { [weak self] in
                    self?.runCheckerAction { checker in
                        await checker.checkRuntimeUpdate()
                    }
                }
            )
            retry.isEnabled = !isBusy
            return AppKitControls.horizontalRow(spacing: 6, views: [label, retry])
        }
    }

    private var showsRuntimeActionRow: Bool {
        if state.unsupportedRuntime != nil { return true }
        if state.containerRuntime.isBlocking { return true }
        if case .warning = state.containerRuntime { return true }
        if case .updateAvailable = state.runtimeUpdateState { return true }
        return false
    }

    private func makeRuntimeActionRow() -> NSView {
        if let unsupported = state.unsupportedRuntime {
            return makeUnsupportedActionButtons(unsupported)
        }

        if state.containerRuntime.isBlocking {
            let download = ActionButton.push(
                title: "Download Installer",
                prominent: true,
                controlSize: .small,
                onClick: { [desktopEffects] in
                    desktopEffects.openURLString(ContainerRuntimeUpgradeGuidance.latestReleaseURLString)
                }
            )
            let homebrew = makeCopyButton(
                defaultTitle: "Copy Homebrew Install",
                command: ContainerRuntimeUpgradeGuidance.homebrewInstallCommand,
                kind: .homebrewInstall
            )
            return wrapButtons([download, homebrew])
        }

        if case .warning = state.containerRuntime {
            let download = ActionButton.push(
                title: "Download Installer",
                controlSize: .small,
                onClick: { [desktopEffects] in
                    desktopEffects.openURLString(ContainerRuntimeUpgradeGuidance.releasesURLString)
                }
            )
            let homebrew = makeCopyButton(
                defaultTitle: "Copy Homebrew Install",
                command: ContainerRuntimeUpgradeGuidance.homebrewInstallCommand,
                kind: .homebrewInstall
            )
            return wrapButtons([download, homebrew])
        }

        if case .updateAvailable(let release) = state.runtimeUpdateState {
            let source = state.runtimeInstallationSource ?? .unknown
            let guidance = ContainerRuntimeUpgradeGuidance.forUpgrade(source: source)
            var buttons: [NSView] = []

            if source == .homebrew {
                let command = guidance.terminalCommand ?? ContainerRuntimeUpgradeGuidance.homebrewUpgradeCommand
                buttons.append(makeCopyButton(
                    defaultTitle: guidance.terminalCommandLabel ?? "Copy Upgrade Command",
                    command: command,
                    kind: .runtimeUpgrade
                ))
                buttons.append(ActionButton.push(
                    title: "Release Notes",
                    controlSize: .small,
                    onClick: { [desktopEffects] in
                        desktopEffects.openURL(release.releasePageURL)
                    }
                ))
            } else {
                buttons.append(ActionButton.push(
                    title: "Download \(release.version.description)",
                    controlSize: .small,
                    onClick: { [desktopEffects] in
                        desktopEffects.openURL(release.signedInstallerURL ?? release.releasePageURL)
                    }
                ))
                if let command = guidance.terminalCommand, let label = guidance.terminalCommandLabel {
                    buttons.append(makeCopyButton(
                        defaultTitle: label,
                        command: command,
                        kind: .runtimeUpgrade
                    ))
                }
                buttons.append(ActionButton.push(
                    title: "Release Notes",
                    controlSize: .small,
                    onClick: { [desktopEffects] in
                        desktopEffects.openURL(release.releasePageURL)
                    }
                ))
            }
            return wrapButtons(buttons)
        }

        return NSView()
    }

    private func makeUnsupportedActionButtons(_ unsupported: ContainerRuntimeUnsupportedVersion) -> NSView {
        let guidance = ContainerRuntimeUpgradeGuidance.forUpgrade(
            source: unsupported.installationSource,
            minimumVersion: unsupported.minimumVersion
        )
        let latestRelease = resolvedReleaseInfo

        if unsupported.installationSource == .homebrew {
            let command = guidance.terminalCommand ?? ContainerRuntimeUpgradeGuidance.homebrewUpgradeCommand
            let upgradeButton = makeCopyButton(
                defaultTitle: guidance.terminalCommandLabel ?? "Copy Upgrade Command",
                command: command,
                kind: .runtimeUpgrade,
                prominent: true
            )
            let releasesButton = ActionButton.push(
                title: "Releases",
                controlSize: .small,
                onClick: { [desktopEffects] in
                    if let url = latestRelease?.releasePageURL {
                        desktopEffects.openURL(url)
                    } else {
                        desktopEffects.openURLString(ContainerRuntimeUpgradeGuidance.latestReleaseURLString)
                    }
                }
            )
            return wrapButtons([upgradeButton, releasesButton])
        }

        var buttons: [NSView] = [
            ActionButton.push(
                title: "Download Installer",
                prominent: true,
                controlSize: .small,
                onClick: { [desktopEffects] in
                    if let url = latestRelease?.signedInstallerURL ?? latestRelease?.releasePageURL {
                        desktopEffects.openURL(url)
                    } else {
                        desktopEffects.openURLString(ContainerRuntimeUpgradeGuidance.latestReleaseURLString)
                    }
                }
            ),
        ]

        if let command = guidance.terminalCommand, let label = guidance.terminalCommandLabel {
            buttons.append(makeCopyButton(
                defaultTitle: label,
                command: command,
                kind: .runtimeUpgrade
            ))
        } else if unsupported.installationSource == .unknown {
            buttons.append(makeCopyButton(
                defaultTitle: "Copy Homebrew Upgrade",
                command: ContainerRuntimeUpgradeGuidance.homebrewUpgradeCommand,
                kind: .runtimeUpgrade
            ))
        }

        return wrapButtons(buttons)
    }

    private func wrapButtons(_ buttons: [NSView]) -> WrapFlowView {
        let flow = WrapFlowView(horizontalSpacing: 8, verticalSpacing: 8)
        flow.setViews(buttons)
        return flow
    }

    private func makeServiceRowView() -> NSView {
        if !state.containerRuntime.isMet && !state.containerRuntime.isChecking {
            return AppKitControls.bodyLabel("Skipped", color: .secondaryLabelColor)
        }
        if state.isStartingService {
            return makeProgressLabel("Starting")
        }
        if let skew = state.serviceVersionSkew {
            let restartButton = makeCopyButton(
                defaultTitle: "Copy Restart Command",
                command: ContainerRuntimeUpgradeGuidance.serviceRestartCommand,
                kind: .serviceRestart
            )
            return AppKitControls.horizontalRow(spacing: 10, views: [
                AppKitControls.bodyLabel("Version mismatch", color: .systemRed),
                AppKitControls.calloutLabel(
                    "\(skew.clientVersion.description) / \(skew.serverVersion.description)",
                    color: .secondaryLabelColor,
                    monospaced: true,
                    selectable: true
                ),
                restartButton,
            ])
        }

        switch state.containerService {
        case .checking:
            return makeProgressLabel("Checking")
        case .met:
            return AppKitControls.bodyLabel("Running", color: .systemGreen)
        case .warning(let diagnostic):
            return AppKitControls.bodyLabel(diagnostic.message, color: .systemOrange)
        case .failed(let diagnostic):
            let startButton = ActionButton.push(
                title: "Start Service",
                prominent: true,
                controlSize: .small,
                onClick: { [weak self] in
                    self?.runCheckerAction { checker in
                        await checker.startService()
                    }
                }
            )
            startButton.isEnabled = !state.isPerformingSystemOperation
            return AppKitControls.horizontalRow(spacing: 10, views: [
                AppKitControls.bodyLabel(diagnostic.message, color: .systemRed),
                startButton,
            ])
        }
    }

    private func makeKernelRowView() -> NSView {
        if !state.containerRuntime.isMet && !state.containerRuntime.isChecking {
            return AppKitControls.bodyLabel("Skipped", color: .secondaryLabelColor)
        }
        if state.isConfiguringKernel {
            return makeProgressLabel("Installing")
        }

        switch state.linuxKernel {
        case .checking:
            return makeProgressLabel("Checking")
        case .met:
            return AppKitControls.bodyLabel("Configured", color: .systemGreen)
        case .warning(let diagnostic):
            return AppKitControls.bodyLabel(diagnostic.message, color: .secondaryLabelColor)
        case .failed(let diagnostic):
            guard state.canInstallDefaultKernel else {
                return AppKitControls.bodyLabel(diagnostic.message, color: .systemOrange)
            }
            let installButton = ActionButton.push(
                title: "Install Default Kernel",
                prominent: true,
                controlSize: .small,
                onClick: { [weak self] in
                    self?.runCheckerAction { checker in
                        await checker.configureKernel()
                    }
                }
            )
            installButton.isEnabled = !state.isPerformingSystemOperation
            return AppKitControls.horizontalRow(spacing: 10, views: [
                AppKitControls.bodyLabel(diagnostic.message, color: .systemOrange),
                installButton,
            ])
        }
    }

    private func makeCopyButton(
        defaultTitle: String,
        command: String,
        kind: CopiedCommand,
        prominent: Bool = false
    ) -> ActionButton {
        let title = copiedCommand == kind ? "Copied" : defaultTitle
        let button = ActionButton.push(
            title: title,
            prominent: prominent,
            controlSize: .small,
            toolTip: command,
            onClick: { [weak self] in
                self?.copyCommand(command, kind: kind)
            }
        )
        copyButtonsByKind[kind] = (button, defaultTitle)
        return button
    }

    private func makeProgressLabel(_ title: String) -> NSView {
        AppKitControls.horizontalRow(spacing: 8, views: [
            AppKitControls.smallSpinner(),
            AppKitControls.bodyLabel(title, color: .secondaryLabelColor),
        ])
    }

    private func makePathRow(
        path: String,
        finderLabel: String,
        onOpen: @escaping @MainActor () -> Void
    ) -> NSView {
        let label = AppKitControls.bodyLabel(path, color: .labelColor, monospaced: true, selectable: true)
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.toolTip = path
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let button = ActionButton.borderless(
            symbolName: "folder",
            toolTip: finderLabel,
            accessibilityLabel: finderLabel,
            onClick: onOpen
        )
        return AppKitControls.horizontalRow(spacing: 8, views: [label, button])
    }

    private func makeDirectoryRow(
        url: URL?,
        unavailableMessage: String,
        finderLabel: String
    ) -> NSView {
        guard let url else {
            return AppKitControls.bodyLabel(unavailableMessage, color: .secondaryLabelColor)
        }
        return makePathRow(path: url.path, finderLabel: finderLabel) { [desktopEffects] in
            desktopEffects.openURL(url)
        }
    }

    private var resolvedReleaseInfo: ContainerRuntimeReleaseInfo? {
        switch state.runtimeUpdateState {
        case .updateAvailable(let release), .upToDate(let release):
            release
        case .idle, .checking, .unavailable:
            nil
        }
    }

    private func runCheckerAction(_ operation: @escaping @MainActor (SystemPrerequisiteChecker) async -> Void) {
        actionTask?.cancel()
        actionTask = Task { [weak self, weak checker] in
            guard let checker else { return }
            await operation(checker)
            self?.actionTask = nil
        }
    }

    private func copyCommand(_ command: String, kind: CopiedCommand) {
        desktopEffects.copyToClipboard(command)
        let previous = copiedCommand
        copiedCommand = kind
        if let previous, previous != kind, let entry = copyButtonsByKind[previous] {
            entry.button.title = entry.defaultTitle
        }
        if let entry = copyButtonsByKind[kind] {
            entry.button.title = "Copied"
        }

        copiedResetTask?.cancel()
        copiedResetTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(2))
            } catch is CancellationError {
                return
            } catch {
                self?.clearCopiedCommand(matching: kind)
                return
            }
            self?.clearCopiedCommand(matching: kind)
        }
    }

    private func clearCopiedCommand(matching kind: CopiedCommand) {
        guard copiedCommand == kind else { return }
        copiedCommand = nil
        if let entry = copyButtonsByKind[kind] {
            entry.button.title = entry.defaultTitle
        }
    }
}
