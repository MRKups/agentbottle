import AppKit
import Foundation

@MainActor
final class WrapFlowView: NSView {
    private struct ItemPlacement {
        let view: NSView
        let leading: NSLayoutConstraint
        let top: NSLayoutConstraint
    }

    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    private(set) var arrangedViews: [NSView] = []
    private var placements: [ItemPlacement] = []
    private var computedHeight: CGFloat = 0

    init(horizontalSpacing: CGFloat = 8, verticalSpacing: CGFloat = 8) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: computedHeight)
    }

    func setViews(_ views: [NSView]) {
        for existing in arrangedViews {
            existing.removeFromSuperview()
        }
        arrangedViews = views
        placements.removeAll()

        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)

            let leading = view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 0)
            let top = view.topAnchor.constraint(equalTo: topAnchor, constant: 0)
            let maxWidth = view.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor)
            maxWidth.priority = NSLayoutConstraint.Priority(999)
            NSLayoutConstraint.activate([leading, top, maxWidth])

            placements.append(ItemPlacement(view: view, leading: leading, top: top))
        }

        computedHeight = 0
        needsLayout = true
    }

    override func layout() {
        let availableWidth = bounds.width
        if availableWidth > 0 {
            if placements.isEmpty {
                if abs(computedHeight) > 0.5 {
                    computedHeight = 0
                    invalidateIntrinsicContentSize()
                }
            } else {
                var cursorX: CGFloat = 0
                var cursorY: CGFloat = 0
                var rowHeight: CGFloat = 0

                for placement in placements {
                    let size = placement.view.fittingSize
                    let itemWidth = min(size.width, availableWidth)
                    let itemHeight = size.height

                    if cursorX > 0 && cursorX + itemWidth > availableWidth {
                        cursorX = 0
                        cursorY += rowHeight + verticalSpacing
                        rowHeight = 0
                    }

                    if abs(placement.leading.constant - cursorX) > 0.5 {
                        placement.leading.constant = cursorX
                    }
                    if abs(placement.top.constant - cursorY) > 0.5 {
                        placement.top.constant = cursorY
                    }

                    cursorX += itemWidth + horizontalSpacing
                    rowHeight = max(rowHeight, itemHeight)
                }

                let totalHeight = cursorY + rowHeight
                if abs(totalHeight - computedHeight) > 0.5 {
                    computedHeight = totalHeight
                    invalidateIntrinsicContentSize()
                }
            }
        }

        super.layout()
    }
}
