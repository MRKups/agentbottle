import AppKit
import Observation
import Testing
import AgentBottleContracts
@testable import AgentBottleCore

@MainActor
@Observable
private final class ObservedCounterModel {
    var count = 0
}

@MainActor
@Suite struct AppKitShellTests {
    @Test func observationControllerRendersSynchronouslyPropagatesChangesAndStopsCleanly() async {
        let model = ObservedCounterModel()
        let controller = ObservationController()
        var renderedValues: [Int] = []
        let (signalStream, signalContinuation) = AsyncStream<Void>.makeStream()

        await confirmation("observed increment", expectedCount: 1) { didObserveChange in
            controller.observe {
                let value = model.count
                renderedValues.append(value)
                if value == 1 {
                    didObserveChange()
                    signalContinuation.yield()
                    signalContinuation.finish()
                }
            }

            #expect(renderedValues == [0])
            model.count = 1
            var iterator = signalStream.makeAsyncIterator()
            _ = await iterator.next()
        }

        #expect(renderedValues == [0, 1])

        controller.stop()
        model.count = 2
        await Task.yield()
        await Task.yield()
        #expect(renderedValues == [0, 1])
    }

    @Test func mainSplitViewControllerLocksPermanent160ptNonCollapsibleSidebar() {
        let state = PrerequisiteState()
        let sidebar = SidebarViewController(
            prerequisiteState: state,
            initialSelection: .workspaces,
            onSelect: { _ in }
        )
        let splitController = MainSplitViewController(sidebarController: sidebar)
        splitController.loadViewIfNeeded()

        #expect(splitController.sidebarItem.minimumThickness == 160)
        #expect(splitController.sidebarItem.maximumThickness == 160)
        #expect(splitController.sidebarItem.canCollapse == false)
        #expect(splitController.sidebarItem.canCollapseFromWindowResize == false)
        #expect(splitController.splitView.autosaveName == nil)
        #expect(splitController.splitViewItems.count == 2)
    }

    @Test func windowBackdropFollowsLiveTransparencySettings() async throws {
        @MainActor final class DisplayOptions {
            var reduceTransparency = false
        }
        let options = DisplayOptions()
        let displayPreferences = AccessibilityDisplayPreferences(
            provider: { options.reduceTransparency },
            workspaceNotificationCenter: NotificationCenter(),
            appNotificationCenter: NotificationCenter()
        )
        defer { displayPreferences.stop() }

        let suite = "WindowTransparency.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)

        let sidebar = SidebarViewController(
            prerequisiteState: PrerequisiteState(),
            initialSelection: .workspaces,
            onSelect: { _ in }
        )
        let splitController = MainSplitViewController(sidebarController: sidebar)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 540),
            styleMask: [.titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        let firstPage = NSViewController()
        firstPage.view = NSView()
        window.contentViewController = splitController
        splitController.setDetailViewController(firstPage)
        defer { sidebar.stopObserving() }

        let host = try #require(firstPage.view.superview)
        let solidColor = try #require(window.backgroundColor)
        let solidIsOpaque = window.isOpaque

        splitController.startObservingWindowTransparency(settings: settings, displayPreferences: displayPreferences)
        defer { splitController.stopObservingWindowTransparency() }
        #expect(host.subviews == [firstPage.view])
        #expect(window.backgroundColor == solidColor)
        #expect(window.isOpaque == solidIsOpaque)

        settings.transparency = .frosted
        await confirmBackgroundColor(.clear, in: window, "Frosted applies to the already open window")
        let backdrop = try #require(host.subviews.first as? NSVisualEffectView)
        #expect(host.subviews == [backdrop, firstPage.view])
        #expect(backdrop.material == .underWindowBackground)
        #expect(backdrop.blendingMode == .behindWindow)
        #expect(window.backgroundColor == .clear)
        #expect(!window.isOpaque)

        let nextPage = NSViewController()
        nextPage.view = NSView()
        splitController.setDetailViewController(nextPage)
        #expect(host.subviews == [backdrop, nextPage.view])

        options.reduceTransparency = true
        displayPreferences.refresh()
        await confirmBackgroundColor(solidColor, in: window, "Reduce transparency restores the solid background")
        #expect(host.subviews == [nextPage.view])
        #expect(window.isOpaque == solidIsOpaque)
        #expect(settings.transparency == .frosted)

        options.reduceTransparency = false
        displayPreferences.refresh()
        await confirmBackgroundColor(.clear, in: window, "Frosted returns when the system option is turned off")
        #expect(host.subviews.first is NSVisualEffectView)

        settings.transparency = .solid
        await confirmBackgroundColor(solidColor, in: window, "Solid applies to the already open window")
        #expect(host.subviews == [nextPage.view])
        #expect(window.isOpaque == solidIsOpaque)
    }

    private func confirmBackgroundColor(_ color: NSColor, in window: NSWindow, _ description: String) async {
        await confirmation("\(description)") { didApply in
            for _ in 0..<200 {
                if window.backgroundColor == color {
                    didApply()
                    return
                }
                await Task.yield()
            }
        }
    }

    @Test func sidebarViewControllerRendersDestinationsAndTracksHealthIcon() async {
        let state = PrerequisiteState()
        var userSelections: [SidebarSelection] = []
        let sidebar = SidebarViewController(
            prerequisiteState: state,
            initialSelection: .workspaces,
            onSelect: { userSelections.append($0) }
        )
        sidebar.loadViewIfNeeded()
        defer { sidebar.stopObserving() }

        let outline = sidebar.outlineView
        #expect(outline.numberOfRows == SidebarSelection.allCases.count)
        let routes: [(Route, SidebarSelection)] = [
            (.settings, .settings),
            (.recipeDetail("claude-code"), .catalog),
            (.recipeEditor, .catalog),
            (.workspaceDetail(UUID()), .workspaces),
        ]
        for (route, destination) in routes {
            sidebar.select(route.sidebarSelection)
            let row = outline.selectedRow
            guard row >= 0 else {
                Issue.record("Expected the sidebar destination to be selected")
                return
            }
            let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
            #expect(cell?.textField?.stringValue == destination.displayTitle)
        }
        #expect(userSelections.isEmpty)
        #expect(SidebarSelection.catalog.route == .catalog)

        #expect(sidebar.systemIconName() == "desktopcomputer.trianglebadge.exclamationmark")
        state.containerRuntime = .met
        state.containerService = .met
        state.linuxKernel = .met
        await Task.yield()
        #expect(sidebar.systemIconName() == "desktopcomputer.badge.checkmark")
    }
}
