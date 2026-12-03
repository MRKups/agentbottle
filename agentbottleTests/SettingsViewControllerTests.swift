import AppKit
import Foundation
import Testing

@MainActor
@Suite struct SettingsViewControllerTests {
    private static let hostInfo = HostSystemSnapshot(
        hostname: "example",
        username: "tester",
        osVersion: "macOS 27",
        cpuCount: 8,
        memoryGB: 16,
        usableWorkspaceMemoryMB: 12_288,
        appVersion: "0.1.0",
        buildNumber: "0.1.0",
        gitCommit: "a1b2c3d",
        architecture: "arm64",
        appDataURL: nil
    )

    @Test func missingOrUnknownTransparencyDefaultsToSolid() throws {
        let suite = "TransparencyDefaults.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(AppSettings(defaults: defaults).transparency == .solid)
        defaults.set("unknown", forKey: "transparency")
        #expect(AppSettings(defaults: defaults).transparency == .solid)
    }

    @Test func generalTransparencyPopupSavesTheSelectedLevel() throws {
        let suite = "TransparencySettings.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        let controller = SettingsViewController(appSettings: settings, hostInfo: Self.hostInfo)
        controller.loadViewIfNeeded()
        defer { controller.stopObserving() }

        let page = try #require(controller.view as? PageScrollView)
        let general = try #require(page.contentStack.arrangedSubviews
            .compactMap { $0 as? PageSectionView }
            .first { $0.titleLabel.stringValue == "General" })
        let popup = try #require(transparencyPopup(in: general))
        let action = try #require(popup.action)

        #expect(popup.itemTitles == ["Solid", "Frosted"])
        #expect(popup.titleOfSelectedItem == "Solid")
        popup.selectItem(withTitle: "Frosted")
        #expect(popup.sendAction(action, to: popup.target))
        #expect(settings.transparency == .frosted)
        #expect(AppSettings(defaults: defaults).transparency == .frosted)
        #expect(settings.appearance == .system)

        popup.selectItem(withTitle: "Solid")
        #expect(popup.sendAction(action, to: popup.target))
        #expect(AppSettings(defaults: defaults).transparency == .solid)
    }

    @Test(arguments: zip([200, 404, 503], [
        "0.2.0 is available",
        "No public release",
        "Try again later",
    ]))
    func updateCheckShowsItsResultInTheCardAndOpensGitHubOnlyOnClick(
        statusCode: Int,
        expectedResult: String
    ) async throws {
        let suite = "ManualUpdateSettings.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var openedURLs: [String] = []

        try await confirmation("one update request from the button") { requested in
            let checker = AppReleaseChecker { _ in
                requested()
                let data = statusCode == 200
                    ? Data(#"{"tag_name":"v0.2.0","draft":false,"prerelease":false,"html_url":"https://example.com"}"#.utf8)
                    : Data()
                return (data, statusCode)
            }
            let controller = SettingsViewController(
                appSettings: AppSettings(defaults: defaults),
                hostInfo: Self.hostInfo,
                releaseChecker: checker,
                desktopEffects: DesktopEffects(
                    copyToClipboard: { _ in },
                    openURL: { openedURLs.append($0.absoluteString) },
                    revealInFinder: { _ in },
                    presentSheetAlert: { _, _, _, _, _ in }
                )
            )
            // Just above the stacked layout, the value column has the least room for status text.
            let window = makeWindow(for: controller, width: statusCode == 503 ? 560 : 420)
            defer { controller.stopObserving() }
            let updates = try updatesSection(in: controller)
            let card = updates.surfaceView
            let check = try #require(button(named: "Check for Updates", in: card))
            let releases = try #require(button(named: "GitHub Releases", in: card))
            if statusCode == 200 {
                let version = try #require(label(showing: Self.hostInfo.formattedAppVersion, in: card))
                for width: CGFloat in [800, 420] {
                    window.setContentSize(NSSize(width: width, height: 520))
                    window.layoutIfNeeded()
                    let checkFrame = check.convert(check.bounds, to: card)
                    let releasesFrame = releases.convert(releases.bounds, to: card)
                    let versionFrame = version.convert(version.bounds, to: card)
                    #expect(card.bounds.contains(checkFrame))
                    #expect(card.bounds.contains(releasesFrame))
                    #expect(checkFrame.maxX < releasesFrame.minX)
                    #expect(checkFrame.width >= check.intrinsicContentSize.width - 1)
                    #expect(releasesFrame.width >= releases.intrinsicContentSize.width - 1)
                    #expect(!versionFrame.intersects(checkFrame))
                }
            }
            let progressText = "Checking GitHub for updates…"
            #expect(controller.updateCheckTask == nil)
            #expect(label(showing: progressText, in: card) == nil)

            check.performClick(nil)
            let task = try #require(controller.updateCheckTask)
            window.layoutIfNeeded()
            let status = try #require(label(showing: progressText, in: card))
            #expect(!check.isEnabled)
            expectVisibleStatus(status, below: check, in: card)
            await task.value

            window.layoutIfNeeded()
            #expect(status.stringValue.contains(expectedResult))
            expectVisibleStatus(status, below: check, in: card)
            #expect(check.isEnabled)
            #expect(openedURLs.isEmpty)
            releases.performClick(nil)
            #expect(openedURLs == ["https://github.com/MRKups/agentbottle/releases"])
        }
    }

    @Test func leavingSettingsCancelsTheUpdateCheckAndClearsProgress() async throws {
        let suite = "CancelledUpdateSettings.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        try await confirmation("no fetch after cancellation", expectedCount: 0) { requested in
            let checker = AppReleaseChecker { _ in
                requested()
                return (Data(), 404)
            }
            let controller = SettingsViewController(
                appSettings: AppSettings(defaults: defaults),
                hostInfo: Self.hostInfo,
                releaseChecker: checker
            )
            controller.loadViewIfNeeded()
            defer { controller.stopObserving() }
            let updates = try updatesSection(in: controller)
            let check = try #require(button(named: "Check for Updates", in: updates))
            check.performClick(nil)
            let task = try #require(controller.updateCheckTask)
            let status = try #require(label(showing: "Checking GitHub for updates…", in: updates))
            controller.stopObserving()
            await task.value

            #expect(task.isCancelled)
            #expect(controller.updateCheckTask == nil)
            #expect(status.isHidden)
            #expect(check.isEnabled)
        }
    }

    private func updatesSection(in controller: SettingsViewController) throws -> PageSectionView {
        let page = try #require(controller.view as? PageScrollView)
        return try #require(page.contentStack.arrangedSubviews
            .compactMap { $0 as? PageSectionView }
            .first { $0.titleLabel.stringValue == "Updates" })
    }

    private func makeWindow(for controller: SettingsViewController, width: CGFloat) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 520),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.loadViewIfNeeded()
        window.contentMinSize = NSSize(width: 420, height: 520)
        window.setContentSize(NSSize(width: width, height: 520))
        window.layoutIfNeeded()
        return window
    }

    private func expectVisibleStatus(_ label: NSTextField, below button: NSButton, in card: NSView) {
        let frame = label.convert(label.bounds, to: card)
        #expect(!label.isHiddenOrHasHiddenAncestor)
        #expect(!frame.isEmpty)
        #expect(card.bounds.contains(frame))
        #expect(frame.maxY <= button.convert(button.bounds, to: card).minY)
    }

    private func label(showing text: String, in view: NSView) -> NSTextField? {
        if let label = view as? NSTextField, label.stringValue == text, !label.isHiddenOrHasHiddenAncestor {
            return label
        }
        return view.subviews.lazy.compactMap { label(showing: text, in: $0) }.first
    }

    private func button(named title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title {
            return button
        }
        return view.subviews.lazy.compactMap { button(named: title, in: $0) }.first
    }

    private func transparencyPopup(in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton, popup.accessibilityLabel() == "Transparency" {
            return popup
        }
        return view.subviews.lazy.compactMap { transparencyPopup(in: $0) }.first
    }
}
