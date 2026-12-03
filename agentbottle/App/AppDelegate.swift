import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: AppCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let application = NSApplication.shared
        // Use the bundled icon in the Dock when Xcode launches the app.
        if let icon = Bundle.main.image(forResource: "AppIcon") {
            application.applicationIconImage = icon
        }
        AppMenuBuilder.install(on: application)
        let coordinator = AppCoordinator()
        self.coordinator = coordinator
        coordinator.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        coordinator?.applicationShouldTerminate(sender) ?? .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            coordinator?.showMainWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
    }

    @objc func showSettings(_ sender: Any?) {
        coordinator?.showSettings()
    }

    @objc func showAboutPanel(_ sender: Any?) {
        let hostInfo = HostSystemSnapshot.current()
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: "agentBottle",
            .applicationVersion: hostInfo.appVersion,
            .version: hostInfo.versionSuffix,
            .credits: NSAttributedString(string: "Released under the MIT License."),
        ])
    }
}
