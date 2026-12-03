import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class AccessibilityDisplayPreferences: NSObject {
    static let shared = AccessibilityDisplayPreferences()
    static let didChangeNotification = Notification.Name("AgentBottleAccessibilityDisplayPreferencesDidChange")

    private(set) var reduceTransparency: Bool
    private let provider: @MainActor () -> Bool
    private let workspaceNotificationCenter: NotificationCenter
    private let appNotificationCenter: NotificationCenter

    init(
        provider: @escaping @MainActor () -> Bool = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        },
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        appNotificationCenter: NotificationCenter = .default
    ) {
        self.provider = provider
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.appNotificationCenter = appNotificationCenter
        self.reduceTransparency = provider()
        super.init()

        workspaceNotificationCenter.addObserver(
            self,
            selector: #selector(handleWorkspaceDisplayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
    }

    func refresh() {
        let updated = provider()
        guard updated != reduceTransparency else { return }
        reduceTransparency = updated
        appNotificationCenter.post(name: Self.didChangeNotification, object: self)
    }

    func stop() {
        workspaceNotificationCenter.removeObserver(self)
    }

    @objc private func handleWorkspaceDisplayOptionsChanged(_ notification: Notification) {
        refresh()
    }
}
