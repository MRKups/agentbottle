import AppKit
import Foundation

@MainActor
final class SettingsViewController: ObservingViewController {
    private let appSettings: AppSettings
    private let hostInfo: HostSystemSnapshot
    private let releaseChecker: AppReleaseChecker
    private let desktopEffects: DesktopEffects

    private let pageScrollView = PageScrollView(hasToolbar: false)
    private let appearancePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let transparencyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let checkForUpdatesButton = NSButton(title: "Check for Updates", target: nil, action: nil)
    private let updateStatusLabel = AppKitControls.footnoteLabel("")

    private var isProgrammaticUpdate = false
    private(set) var updateCheckTask: Task<Void, Never>?

    init(
        appSettings: AppSettings,
        hostInfo: HostSystemSnapshot = .current(),
        releaseChecker: AppReleaseChecker = AppReleaseChecker(),
        desktopEffects: DesktopEffects = .live
    ) {
        self.appSettings = appSettings
        self.hostInfo = hostInfo
        self.releaseChecker = releaseChecker
        self.desktopEffects = desktopEffects
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        pageScrollView.setHeader(
            PageTitleView(
                title: "Settings",
                subtitle: "Configure agentBottle settings."
            )
        )

        pageScrollView.setContentViews([
            makeGeneralSection(),
            makeUpdatesSection(),
        ])

        view = pageScrollView
    }

    override func renderObservedState() {
        isProgrammaticUpdate = true
        defer { isProgrammaticUpdate = false }
        syncSelection(in: appearancePopup, title: appSettings.appearance.displayName)
        syncSelection(in: transparencyPopup, title: appSettings.transparency.displayName)
    }

    override func stopObserving() {
        super.stopObserving()
        guard let updateCheckTask else { return }
        updateCheckTask.cancel()
        finishUpdateCheck(message: nil)
    }

    private func syncSelection(in popup: NSPopUpButton, title: String) {
        if popup.titleOfSelectedItem != title {
            popup.selectItem(withTitle: title)
        }
    }

    private func makeGeneralSection() -> PageSectionView {
        appearancePopup.removeAllItems()
        appearancePopup.addItems(withTitles: AppSettings.Appearance.allCases.map(\.displayName))
        appearancePopup.target = self
        appearancePopup.action = #selector(handleAppearanceChange(_:))
        appearancePopup.setContentHuggingPriority(.required, for: .horizontal)

        transparencyPopup.removeAllItems()
        transparencyPopup.addItems(withTitles: AppSettings.Transparency.allCases.map(\.displayName))
        transparencyPopup.target = self
        transparencyPopup.action = #selector(handleTransparencyChange(_:))
        transparencyPopup.setContentHuggingPriority(.required, for: .horizontal)
        transparencyPopup.setAccessibilityLabel("Transparency")

        let keyValues = KeyValueSectionView()
        keyValues.setRows([
            KeyValueRowView(
                label: "Appearance",
                labelWidth: 180,
                valueView: AppKitControls.leadingAligned(appearancePopup)
            ),
            KeyValueRowView(
                label: "Transparency",
                labelWidth: 180,
                valueView: AppKitControls.leadingAligned(transparencyPopup)
            ),
        ])

        let section = PageSectionView(title: "General")
        section.setContentView(keyValues)
        section.setFooterText("Frosted blurs what’s behind the window. The macOS Reduce transparency setting takes priority.")
        return section
    }

    private func makeUpdatesSection() -> PageSectionView {
        checkForUpdatesButton.bezelStyle = .rounded
        checkForUpdatesButton.target = self
        checkForUpdatesButton.action = #selector(checkForUpdates(_:))

        let releasesButton = ActionButton.borderless(
            title: "GitHub Releases",
            symbolName: "arrow.up.right",
            tintColor: .controlAccentColor
        ) { [desktopEffects] in
            desktopEffects.openURLString(AppReleaseChecker.releasesPageURLString)
        }
        let actions = AppKitControls.horizontalRow(
            spacing: 12,
            alignment: .firstBaseline,
            views: [checkForUpdatesButton, releasesButton]
        )
        let actionsWidth = actions.fittingSize.width
        // Let the window shrink so the row can stack instead of limiting the window width.
        for button in [checkForUpdatesButton, releasesButton] {
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let version = AppKitControls.bodyLabel(hostInfo.formattedAppVersion, selectable: true)
        version.lineBreakMode = .byTruncatingTail
        version.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        updateStatusLabel.isHidden = true
        updateStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let details = NSStackView(views: [version, actions, updateStatusLabel])
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 8

        let section = PageSectionView(title: "Updates")
        section.setContentView(KeyValueRowView(
            label: "Current version",
            labelWidth: 180,
            valueView: details,
            minimumValueWidth: actionsWidth,
            valueBaselineView: version
        ))
        return section
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        guard updateCheckTask == nil else { return }
        checkForUpdatesButton.isEnabled = false
        setUpdateStatus("Checking GitHub for updates…")

        let installedVersion = hostInfo.appVersion
        updateCheckTask = Task { [weak self, releaseChecker] in
            let message: String?
            do throws(AppReleaseChecker.CheckError) {
                let outcome = try await releaseChecker.checkForUpdate(installedVersion: installedVersion)
                switch outcome {
                case .upToDate:
                    message = "No newer release is available."
                case .updateAvailable(let version):
                    message = "agentBottle \(version) is available. Download it from GitHub Releases."
                case .noPublishedRelease:
                    message = "No public release was found on GitHub."
                }
            } catch {
                message = [error.errorDescription, error.recoverySuggestion].compactMap { $0 }.joined(separator: " ")
            }
            guard !Task.isCancelled else { return }
            self?.finishUpdateCheck(message: message)
        }
    }

    private func finishUpdateCheck(message: String?) {
        updateCheckTask = nil
        checkForUpdatesButton.isEnabled = true
        setUpdateStatus(message)
    }

    private func setUpdateStatus(_ message: String?) {
        updateStatusLabel.stringValue = message ?? ""
        updateStatusLabel.isHidden = updateStatusLabel.stringValue.isEmpty
    }

    @objc private func handleAppearanceChange(_ sender: Any?) {
        guard !isProgrammaticUpdate else { return }
        let index = appearancePopup.indexOfSelectedItem
        guard AppSettings.Appearance.allCases.indices.contains(index) else { return }
        appSettings.appearance = AppSettings.Appearance.allCases[index]
    }

    @objc private func handleTransparencyChange(_ sender: Any?) {
        guard !isProgrammaticUpdate else { return }
        let index = transparencyPopup.indexOfSelectedItem
        guard AppSettings.Transparency.allCases.indices.contains(index) else { return }
        let selection = AppSettings.Transparency.allCases[index]
        if appSettings.transparency != selection {
            appSettings.transparency = selection
        }
    }
}
