import AppKit
import Foundation
import AgentBottleContracts
import UniformTypeIdentifiers

struct HostSystemSnapshot: Equatable, Sendable {
    let hostname: String
    let username: String
    let osVersion: String
    let cpuCount: Int
    let memoryGB: Int
    let usableWorkspaceMemoryMB: Int
    var usableWorkspaceCPUs: Int { max(Workspace.minCPUs, cpuCount) }
    let appVersion: String
    let buildNumber: String
    let gitCommit: String?
    let architecture: String
    let appDataURL: URL?

    init(
        hostname: String,
        username: String,
        osVersion: String,
        cpuCount: Int,
        memoryGB: Int,
        usableWorkspaceMemoryMB: Int,
        appVersion: String,
        buildNumber: String,
        gitCommit: String? = nil,
        architecture: String,
        appDataURL: URL?
    ) {
        self.hostname = hostname
        self.username = username
        self.osVersion = osVersion
        self.cpuCount = cpuCount
        self.memoryGB = memoryGB
        self.usableWorkspaceMemoryMB = usableWorkspaceMemoryMB
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.gitCommit = gitCommit
        self.architecture = architecture
        self.appDataURL = appDataURL
    }

    var versionSuffix: String {
        if let gitCommit {
            let trimmed = gitCommit.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return String(trimmed.prefix(7)) + (trimmed.hasSuffix("-dirty") ? "-dirty" : "")
            }
        }
        return buildNumber
    }

    var formattedAppVersion: String {
        "\(appVersion) (\(versionSuffix))"
    }

    static func current() -> HostSystemSnapshot {
        let processInfo = ProcessInfo.processInfo
        let architecture: String
        #if arch(arm64)
        architecture = "Apple Silicon (ARM64)"
        #else
        architecture = "Intel (x86_64)"
        #endif

        let appDataURL = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(AppConstants.appSupportDirectoryName, isDirectory: true)

        let rawCommit = Bundle.main.object(forInfoDictionaryKey: "AgentBottleGitCommit") as? String
        let trimmedCommit = rawCommit?.trimmingCharacters(in: .whitespacesAndNewlines)
        let gitCommit = (trimmedCommit?.isEmpty == false) ? trimmedCommit : nil

        return HostSystemSnapshot(
            hostname: processInfo.hostName,
            username: NSUserName(),
            osVersion: processInfo.operatingSystemVersionString,
            cpuCount: processInfo.activeProcessorCount,
            memoryGB: Int(processInfo.physicalMemory / 1_073_741_824),
            usableWorkspaceMemoryMB: Int(processInfo.physicalMemory / 1_048_576 * 3 / 4),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            gitCommit: gitCommit,
            architecture: architecture,
            appDataURL: appDataURL
        )
    }

    func resolvedWorkspaceHostCapacity() throws -> WorkspaceHostCapacity {
        guard let memory = MemoryQuantity(megabytes: usableWorkspaceMemoryMB) else {
            throw Workspace.WorkspaceError.containerCreateFailed(
                reason: "This Mac does not report usable memory capacity."
            )
        }
        return WorkspaceHostCapacity(cpus: usableWorkspaceCPUs, memory: memory)
    }
}

@MainActor
enum AppAlertPresentation {
    static func beginSheet(
        _ alert: NSAlert,
        for window: NSWindow,
        completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        disableTextSelection(in: alert)
        alert.beginSheetModal(for: window) { response in
            completionHandler(response)
        }
    }

    @discardableResult
    static func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        disableTextSelection(in: alert)
        return alert.runModal()
    }

    private static func disableTextSelection(in alert: NSAlert) {
        // AppKit makes the alert's title and message selectable. Lay them out before presenting.
        alert.layout()
        if let contentView = alert.window.contentView {
            disableTextSelection(in: contentView, excluding: alert.accessoryView)
        }
    }

    private static func disableTextSelection(in view: NSView, excluding accessory: NSView?) {
        guard view !== accessory else { return }
        if let label = view as? NSTextField, !label.isEditable {
            label.isSelectable = false
        }
        for subview in view.subviews {
            disableTextSelection(in: subview, excluding: accessory)
        }
    }
}

struct DesktopEffects: Sendable {
    let copyToClipboard: @MainActor @Sendable (String) -> Void
    let openURL: @MainActor @Sendable (URL) -> Void
    let revealInFinder: @MainActor @Sendable (URL) -> Void
    let presentSheetAlert: @MainActor @Sendable (
        _ title: String,
        _ message: String,
        _ primaryButtonTitle: String,
        _ secondaryButtonTitle: String?,
        _ onPrimaryAction: (@MainActor @Sendable () -> Void)?
    ) -> Void
    let presentDestructiveSheetAlert: @MainActor @Sendable (
        _ title: String,
        _ message: String,
        _ destructiveButtonTitle: String,
        _ cancelButtonTitle: String,
        _ onConfirm: @escaping @MainActor @Sendable () -> Void
    ) -> Void
    let selectProjectFolder: @MainActor @Sendable (
        _ window: NSWindow?,
        _ completion: @escaping @MainActor @Sendable (URL?) -> Void
    ) -> Void
    let selectRecipeScript: @MainActor @Sendable (
        _ window: NSWindow,
        _ completion: @escaping @MainActor @Sendable (URL?) -> Void
    ) -> Void

    init(
        copyToClipboard: @escaping @MainActor @Sendable (String) -> Void,
        openURL: @escaping @MainActor @Sendable (URL) -> Void,
        revealInFinder: @escaping @MainActor @Sendable (URL) -> Void,
        presentSheetAlert: @escaping @MainActor @Sendable (
            _ title: String,
            _ message: String,
            _ primaryButtonTitle: String,
            _ secondaryButtonTitle: String?,
            _ onPrimaryAction: (@MainActor @Sendable () -> Void)?
        ) -> Void,
        presentDestructiveSheetAlert: @escaping @MainActor @Sendable (
            _ title: String,
            _ message: String,
            _ destructiveButtonTitle: String,
            _ cancelButtonTitle: String,
            _ onConfirm: @escaping @MainActor @Sendable () -> Void
        ) -> Void = { _, _, _, _, _ in },
        selectProjectFolder: @escaping @MainActor @Sendable (
            _ window: NSWindow?,
            _ completion: @escaping @MainActor @Sendable (URL?) -> Void
        ) -> Void = { _, completion in completion(nil) },
        selectRecipeScript: @escaping @MainActor @Sendable (
            _ window: NSWindow,
            _ completion: @escaping @MainActor @Sendable (URL?) -> Void
        ) -> Void = { _, completion in completion(nil) }
    ) {
        self.copyToClipboard = copyToClipboard
        self.openURL = openURL
        self.revealInFinder = revealInFinder
        self.presentSheetAlert = presentSheetAlert
        self.presentDestructiveSheetAlert = presentDestructiveSheetAlert
        self.selectProjectFolder = selectProjectFolder
        self.selectRecipeScript = selectRecipeScript
    }

    @MainActor
    func openURLString(_ string: String) {
        guard let url = URL(string: string) else { return }
        openURL(url)
    }

    @MainActor
    private static func sheetHostWindow() -> NSWindow? {
        let baseWindow = NSApplication.shared.keyWindow
            ?? NSApplication.shared.mainWindow
            ?? NSApplication.shared.windows.first(where: { $0.isVisible && !$0.isSheet })
        return baseWindow?.attachedSheet ?? baseWindow
    }

    static let live = DesktopEffects(
        copyToClipboard: { value in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        },
        openURL: { url in
            NSWorkspace.shared.open(url)
        },
        revealInFinder: { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        },
        presentSheetAlert: { title, message, primaryButtonTitle, secondaryButtonTitle, onPrimaryAction in
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.addButton(withTitle: primaryButtonTitle)
            if let secondaryButtonTitle {
                alert.addButton(withTitle: secondaryButtonTitle)
            }
            guard let window = sheetHostWindow() else { return }
            AppAlertPresentation.beginSheet(alert, for: window) { response in
                guard response == .alertFirstButtonReturn else { return }
                onPrimaryAction?()
            }
        },
        presentDestructiveSheetAlert: { title, message, destructiveButtonTitle, cancelButtonTitle, onConfirm in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = message
            alert.addButton(withTitle: cancelButtonTitle)
            let destructiveButton = alert.addButton(withTitle: destructiveButtonTitle)
            destructiveButton.hasDestructiveAction = true
            guard let window = sheetHostWindow() else { return }
            AppAlertPresentation.beginSheet(alert, for: window) { response in
                guard response == .alertSecondButtonReturn else { return }
                onConfirm()
            }
        },
        selectProjectFolder: { window, completion in
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = true
            panel.prompt = "Choose"
            if let window {
                panel.beginSheetModal(for: window) { response in
                    completion(response == .OK ? panel.url : nil)
                }
            } else {
                panel.begin { response in
                    completion(response == .OK ? panel.url : nil)
                }
            }
        },
        selectRecipeScript: { window, completion in
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = false
            panel.allowedContentTypes = [.shellScript]
            panel.prompt = "Import Script"
            panel.message = "Choose a Bash .sh file to review in the recipe editor."

            panel.beginSheetModal(for: window) { response in
                completion(response == .OK ? panel.url : nil)
            }
        }
    )
}
