import AppKit
import Foundation

private final class SidebarNode: NSObject {
    let selection: SidebarSelection

    init(selection: SidebarSelection) {
        self.selection = selection
    }
}

@MainActor
final class SidebarViewController: ObservingViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("SidebarCell")

    private let prerequisiteState: PrerequisiteState
    private let onSelect: @MainActor (SidebarSelection) -> Void
    private let nodes = SidebarSelection.allCases.map { SidebarNode(selection: $0) }
    private let scrollView = NSScrollView()
    private(set) var outlineView = NSOutlineView()

    private var currentSelection: SidebarSelection
    private var isProgrammaticSelection = false
    private var lastSystemAllMet: Bool?

    init(
        prerequisiteState: PrerequisiteState,
        initialSelection: SidebarSelection,
        onSelect: @escaping @MainActor (SidebarSelection) -> Void
    ) {
        self.prerequisiteState = prerequisiteState
        self.currentSelection = initialSelection
        self.onSelect = onSelect
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        let container = NSView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SidebarColumn"))
        column.resizingMask = .autoresizingMask

        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.indentationPerLevel = 0
        outlineView.rowHeight = 40
        outlineView.allowsMultipleSelection = false
        outlineView.allowsEmptySelection = false
        outlineView.floatsGroupRows = false
        outlineView.dataSource = self
        outlineView.delegate = self

        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        view = container
    }

    override func viewDidLoad() {
        performProgrammaticUpdate {
            outlineView.reloadData()
            selectRow(for: currentSelection)
        }
        super.viewDidLoad()
    }

    func select(_ selection: SidebarSelection) {
        currentSelection = selection
        performProgrammaticUpdate {
            selectRow(for: selection)
        }
    }

    override func renderObservedState() {
        let allMet = prerequisiteState.allMet
        guard lastSystemAllMet != allMet else { return }
        lastSystemAllMet = allMet
        updateSystemRowIcon()
    }

    func systemIconName() -> String {
        prerequisiteState.allMet
            ? "desktopcomputer.badge.checkmark"
            : "desktopcomputer.trianglebadge.exclamationmark"
    }

    private func performProgrammaticUpdate(_ updates: () -> Void) {
        let wasUpdating = isProgrammaticSelection
        isProgrammaticSelection = true
        defer { isProgrammaticSelection = wasUpdating }
        updates()
    }

    private func selectRow(for selection: SidebarSelection) {
        guard let row = nodes.firstIndex(where: { $0.selection == selection }) else { return }
        guard outlineView.selectedRow != row else { return }
        outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    private func updateSystemRowIcon() {
        guard let systemRow = nodes.firstIndex(where: { $0.selection == .system }) else { return }
        let rowView = outlineView.rowView(atRow: systemRow, makeIfNecessary: false)
        if let cellView = rowView?.view(atColumn: 0) as? NSTableCellView {
            cellView.imageView?.image = symbolImage(named: systemIconName(), description: "System")
        } else {
            performProgrammaticUpdate {
                let selected = outlineView.selectedRowIndexes
                outlineView.reloadData(forRowIndexes: IndexSet(integer: systemRow), columnIndexes: IndexSet(integer: 0))
                if !selected.isEmpty {
                    outlineView.selectRowIndexes(selected, byExtendingSelection: false)
                }
            }
        }
    }

    private func symbolImage(named name: String, description: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        return image?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        )
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        item == nil ? nodes.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        nodes[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        false
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }
        let selection = node.selection
        let cell = outlineView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? NSTableCellView
            ?? makeSidebarCellView()

        let iconName = selection == .system ? systemIconName() : selection.symbolName
        cell.imageView?.image = symbolImage(named: iconName, description: selection.displayTitle)
        cell.textField?.stringValue = selection.displayTitle
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isProgrammaticSelection else { return }
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode else { return }
        currentSelection = node.selection
        onSelect(node.selection)
    }

    private func makeSidebarCellView() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = Self.cellIdentifier

        let imageView = NSImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyDown
        imageView.contentTintColor = .labelColor

        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        label.lineBreakMode = .byTruncatingTail

        cell.addSubview(imageView)
        cell.addSubview(label)
        cell.imageView = imageView
        cell.textField = label

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            imageView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 20),
            imageView.heightAnchor.constraint(equalToConstant: 18),

            label.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 7),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])

        return cell
    }
}
