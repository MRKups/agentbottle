import AgentBottleContracts
import AppKit
import Foundation

@MainActor
private final class ClosureMenuTarget: NSObject {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @objc func invoke(_ sender: Any?) {
        handler()
    }
}

@MainActor
enum WorkspaceActionMenuBuilder {
    static func makeMenu(
        for workspace: Workspace,
        isOperationActive: Bool,
        onSubmit: @escaping @MainActor (WorkspaceAction) -> Void,
        onOpenDetails: (@MainActor () -> Void)? = nil,
        onRequestDelete: @escaping @MainActor () -> Void
    ) -> NSMenu {
        let menu = NSMenu()
        let supportsSessionActions = !isOperationActive && (workspace.state == .running || workspace.state == .stopped)
        let canDelete = !isOperationActive && !workspace.state.isTransitional

        if !isOperationActive && workspace.hasRunningContainer {
            menu.addItem(makeActionItem(title: "Stop Workspace", symbolName: "stop.fill") {
                onSubmit(.stop(workspace.id))
            })
        }

        if supportsSessionActions {
            menu.addItem(makeActionItem(title: "Open agent", symbolName: "play.fill") {
                onSubmit(.launchAgent(workspace.id, terminal: nil))
            })
        }
        if supportsSessionActions || (!isOperationActive && workspace.hasRunningContainer) {
            menu.addItem(makeActionItem(title: "Open shell", symbolName: "terminal") {
                onSubmit(.launchShell(workspace.id, terminal: nil))
            })
        }

        if let onOpenDetails {
            if !menu.items.isEmpty {
                menu.addItem(.separator())
            }
            menu.addItem(makeActionItem(title: "Workspace settings", symbolName: "gearshape") {
                onOpenDetails()
            })
            menu.addItem(.separator())
        } else if !menu.items.isEmpty {
            menu.addItem(.separator())
        }

        menu.addItem(makeActionItem(title: "Reveal in Finder", symbolName: "folder") {
            onSubmit(.revealWorkspace(workspace.id))
        })
        if workspace.hasRunningContainer {
            menu.addItem(makeActionItem(title: "Copy connect command", symbolName: "doc.on.doc") {
                onSubmit(.copyConnectCommand(workspace.id))
            })
        }

        if canDelete {
            menu.addItem(.separator())
            menu.addItem(makeActionItem(title: "Delete Workspace", symbolName: "trash") {
                onRequestDelete()
            })
        }

        return menu
    }

    private static func makeActionItem(
        title: String,
        symbolName: String,
        handler: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let target = ClosureMenuTarget(handler: handler)
        let item = NSMenuItem(title: title, action: #selector(ClosureMenuTarget.invoke(_:)), keyEquivalent: "")
        item.target = target
        // NSMenuItem.target is unretained; representedObject keeps the closure target alive with the item.
        item.representedObject = target
        item.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)
        return item
    }
}
