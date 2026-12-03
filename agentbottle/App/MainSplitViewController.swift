import AppKit

@MainActor
final class MainSplitViewController: NSSplitViewController {
    private struct FrostedBackdrop {
        let view: NSVisualEffectView
        let solidBackgroundColor: NSColor?
        let solidIsOpaque: Bool
    }

    let sidebarController: SidebarViewController
    let sidebarItem: NSSplitViewItem
    private let detailContainer = DetailContainerViewController()
    private let detailItem: NSSplitViewItem
    private let transparencyObservation = ObservationController()
    private var frostedBackdrop: FrostedBackdrop?

    init(sidebarController: SidebarViewController) {
        self.sidebarController = sidebarController

        let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarController)
        sidebar.minimumThickness = 160
        sidebar.maximumThickness = 160
        sidebar.canCollapse = false
        sidebar.canCollapseFromWindowResize = false
        sidebar.isSpringLoaded = false
        sidebar.preferredThicknessFraction = NSSplitViewItem.unspecifiedDimension
        sidebar.allowsFullHeightLayout = true
        sidebar.titlebarSeparatorStyle = .none

        self.sidebarItem = sidebar
        self.detailItem = NSSplitViewItem(viewController: detailContainer)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.autosaveName = nil
        minimumThicknessForInlineSidebars = 0

        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)
    }

    func setDetailViewController(_ controller: NSViewController) {
        detailContainer.setContentViewController(controller)
    }

    func startObservingWindowTransparency(
        settings: AppSettings,
        displayPreferences: AccessibilityDisplayPreferences = .shared
    ) {
        transparencyObservation.stop()
        transparencyObservation.observe { [weak self] in
            self?.applyWindowTransparency(settings.transparency, reduceTransparency: displayPreferences.reduceTransparency)
        }
    }

    func stopObservingWindowTransparency() {
        transparencyObservation.stop()
        restoreSolidBackground()
    }

    private func applyWindowTransparency(_ transparency: AppSettings.Transparency, reduceTransparency: Bool) {
        guard transparency == .frosted, !reduceTransparency else {
            restoreSolidBackground()
            return
        }
        guard frostedBackdrop == nil, let window = viewIfLoaded?.window else { return }

        // The sidebar keeps its native material. Only the page background changes.
        let host = detailContainer.view
        let background = NSVisualEffectView()
        background.material = .underWindowBackground
        background.blendingMode = .behindWindow
        background.state = .active
        background.translatesAutoresizingMaskIntoConstraints = false
        frostedBackdrop = FrostedBackdrop(
            view: background,
            solidBackgroundColor: window.backgroundColor,
            solidIsOpaque: window.isOpaque
        )
        host.addSubview(background, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            background.topAnchor.constraint(equalTo: host.topAnchor),
            background.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            background.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            background.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])

        window.backgroundColor = .clear
        window.isOpaque = false
    }

    private func restoreSolidBackground() {
        guard let frostedBackdrop, let window = viewIfLoaded?.window else { return }
        frostedBackdrop.view.removeFromSuperview()
        window.backgroundColor = frostedBackdrop.solidBackgroundColor
        window.isOpaque = frostedBackdrop.solidIsOpaque
        self.frostedBackdrop = nil
    }
}

@MainActor
private final class DetailContainerViewController: NSViewController {
    private var currentController: NSViewController?

    override func loadView() {
        view = NSView()
    }

    func setContentViewController(_ next: NSViewController) {
        loadViewIfNeeded()
        if currentController === next {
            return
        }

        if let current = currentController {
            current.view.removeFromSuperview()
            current.removeFromParent()
            currentController = nil
        }

        addChild(next)
        next.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(next.view)
        NSLayoutConstraint.activate([
            next.view.topAnchor.constraint(equalTo: view.topAnchor),
            next.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            next.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            next.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        currentController = next
    }
}
