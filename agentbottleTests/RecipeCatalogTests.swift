import AgentBottleContracts
import AgentBottleRecipes
import AppKit
import Foundation
import Testing

@MainActor
@Suite struct RecipeCatalogTests {
    @Test func catalogLoadsBuiltInAndLocalCardsAndRoutesBothThroughSelection() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            do {
                try FileManager.default.removeItem(at: folder)
            } catch {
                Issue.record("Could not remove the Catalog test folder: \(error.localizedDescription)")
            }
        }
        let store = LocalRecipeStore(directory: folder.appendingPathComponent("Recipes"))
        let local = try await store.add(.init(name: "My Agent", executable: "my-agent", script: "#!/bin/bash\n:\n"))

        let catalog = RecipeCatalog(localStore: store)
        await catalog.load()
        #expect(catalog.recipes.count == 9)
        #expect(!catalog.isLoading)
        #expect(catalog.loadWarning == nil)
        let claude = try #require(catalog.recipe(id: "claude-code"))
        let iconStore = RecipeIconStore()
        #expect(iconStore.image(for: claude) != nil)

        var selections: [String] = []
        let controller = CatalogViewController(
            recipeCatalog: catalog, recipeIconStore: iconStore, onSelectRecipe: { selections.append($0) }
        )
        controller.loadViewIfNeeded()
        defer { controller.stopObserving() }
        let cards = views(of: CatalogRecipeCardView.self, inside: controller.view)
        #expect(cards.count == 9)
        for recipe in [local, claude] {
            let card = try #require(cards.first { $0.accessibilityLabel()?.hasPrefix(recipe.metadata.name) == true })
            #expect(card.accessibilityPerformPress())
        }
        #expect(selections == [local.id, claude.id])
        #expect(!views(of: NSButton.self, inside: controller.view).contains { $0.title == "Add Recipe…" })
    }

    @Test func catalogToolbarShowsActionsOnlyOnTheirRoutes() {
        typealias IDs = MainWindowToolbarController.ToolbarID
        var actions: [MainWindowToolbarController.RecipeAction] = []
        var creates = 0
        var backClicks = 0
        let controller = MainWindowToolbarController(
            onBack: { backClicks += 1 }, onNewWorkspace: {}, onLaunchAgent: {}, onLaunchShell: {},
            onSubmitAction: { _ in }, onRequestDelete: { _ in },
            onRecipeAction: { actions.append($0) }, onCreateWorkspace: { creates += 1 },
            onRunSystemCheck: {}, onCheckKernel: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.toolbarStyle = .unified
        window.toolbar = controller.toolbar
        let prerequisiteState = PrerequisiteState()
        func sync(_ route: Route, recipe: BuildRecipe? = nil, busy: Bool = false) {
            controller.sync(
                route: route, isShowingSplitShell: true, workspace: nil, isOperationActive: false,
                recipe: recipe, isCatalogBusy: busy, acceptsNewActions: true, prerequisiteState: prerequisiteState
            )
        }
        func click(_ id: NSToolbarItem.Identifier) {
            guard let item = controller.toolbar.items.first(where: { $0.itemIdentifier == id }),
                  let action = item.action else {
                Issue.record("Missing toolbar action: \(id.rawValue)")
                return
            }
            #expect(item.isEnabled)
            #expect(NSApplication.shared.sendAction(action, to: item.target, from: item))
        }

        sync(.catalog)
        window.layoutIfNeeded()
        #expect(controller.currentIdentifiers == [.flexibleSpace, IDs.addRecipe])
        #expect(controller.toolbar.visibleItems?.contains { $0.itemIdentifier == IDs.addRecipe } == true)
        click(IDs.addRecipe)

        sync(.recipeEditor)
        window.layoutIfNeeded()
        #expect(controller.currentIdentifiers == [IDs.navigationBack, .flexibleSpace, IDs.importScript, IDs.saveRecipe])
        let visible = controller.toolbar.visibleItems?.map(\.itemIdentifier) ?? []
        #expect(visible.contains(IDs.importScript) && visible.contains(IDs.saveRecipe))
        #expect(controller.item(for: IDs.navigationBack)?.toolTip == "Back to Catalog")
        click(IDs.navigationBack)
        click(IDs.importScript)
        click(IDs.saveRecipe)
        sync(.recipeEditor, busy: true)
        #expect(controller.item(for: IDs.importScript)?.isEnabled == false)
        #expect(controller.item(for: IDs.saveRecipe)?.isEnabled == false)

        let builtIn = makeRecipe(id: "test-tool")
        sync(.recipeDetail(builtIn.id), recipe: builtIn)
        #expect(controller.currentIdentifiers == [IDs.navigationBack, .flexibleSpace, IDs.createWorkspace])
        #expect(controller.item(for: IDs.createWorkspace)?.style == .prominent)
        click(IDs.createWorkspace)

        let local = makeRecipe(id: "local-\(UUID().uuidString.lowercased())")
        sync(.recipeDetail(local.id), recipe: local)
        window.layoutIfNeeded()
        #expect(controller.currentIdentifiers == [IDs.navigationBack, .flexibleSpace, IDs.removeRecipe, IDs.createWorkspace])
        #expect(controller.toolbar.visibleItems?.contains { $0.itemIdentifier == IDs.createWorkspace } == true)
        #expect(controller.item(for: IDs.removeRecipe)?.style == .plain)
        click(IDs.removeRecipe)
        click(IDs.createWorkspace)
        sync(.recipeDetail(local.id))
        #expect(controller.currentIdentifiers == [IDs.navigationBack, .flexibleSpace])
        #expect(actions == [.add, .importScript, .save, .remove])
        #expect(creates == 2)
        #expect(backClicks == 1)
    }

    @Test func editorCanEditAndReplaceARecipeAtTheMinimumWindowWidth() throws {
        let editor = RecipeEditorViewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 520),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentViewController = editor
        window.setContentSize(NSSize(width: 420, height: 520))
        window.layoutIfNeeded()

        let scroll = try #require(views(of: NSScrollView.self, inside: editor.view).first)
        let script = try #require(scroll.documentView as? NSTextView)
        let name = try #require(views(of: NSTextField.self, inside: editor.view).first { $0.accessibilityLabel() == "Recipe name" })
        let command = try #require(views(of: NSTextField.self, inside: editor.view).first { $0.accessibilityLabel() == "Launch command" })
        let detection = try #require(views(of: NSTextField.self, inside: editor.view).first {
            $0.accessibilityLabel() == "Detection command (optional)"
        })
        #expect(!editor.hasChanges)
        #expect(editor.draft.name == "Hello Workspace")
        #expect(editor.draft.executable == "hello-workspace")
        #expect(editor.draft.detectionCommand == nil)
        #expect(editor.draft.script.hasPrefix("#!/bin/bash\n"))
        #expect(script.isEditable && !script.isRichText && !script.isAutomaticQuoteSubstitutionEnabled)
        #expect(script.frame.width > 0 && script.frame.height > 0)
        #expect(views(of: NSScrollView.self, inside: editor.view).count == 1)
        #expect(views(of: NSButton.self, inside: editor.view).isEmpty)
        for control in [name, command, detection, scroll] as [NSView] {
            let frame = control.convert(control.bounds, to: editor.view)
            #expect(frame.width > 0 && frame.height > 0)
            #expect(editor.view.bounds.contains(frame))
        }

        name.stringValue = "Edited tool"
        command.stringValue = "/usr/local/bin/my-tool"
        detection.stringValue = "/usr/local/bin/my-tool --version"
        script.string = "#!/bin/bash\n# Edited\n:\n"
        #expect(editor.hasChanges)
        #expect(editor.draft == .init(
            name: "Edited tool", executable: "/usr/local/bin/my-tool", script: script.string,
            detectionCommand: "/usr/local/bin/my-tool --version"
        ))
        let importedScript = "#!/bin/bash\n# An imported script\n:\n"
        editor.setOperationStatus("Reading script…")
        editor.loadImportedScript(importedScript, suggestedName: "My Tool")
        editor.setOperationStatus(nil)

        #expect(editor.draft == .init(name: "My Tool", executable: "", script: importedScript))
        #expect(editor.hasChanges)
        #expect(script.isEditable)
    }

    private func makeRecipe(id: String) -> BuildRecipe {
        BuildRecipe(id: id, metadata: .init(name: "Test Tool", summary: ""), build: .init(script: ":\n"), launch: ["tool"])
    }

    private func views<T: NSView>(of type: T.Type, inside view: NSView) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views(of: type, inside: $0) }
    }
}
