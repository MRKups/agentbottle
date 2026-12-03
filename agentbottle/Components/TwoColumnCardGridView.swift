import AppKit
import Foundation

@MainActor
final class TwoColumnCardGridView: NSView {
    let stackView = NSStackView()
    let cardWidth: CGFloat
    let columnSpacing: CGFloat
    let rowSpacing: CGFloat
    let maxColumns: Int

    private var cards: [NSView] = []
    private(set) var currentColumnCount: Int = 2
    private var managedConstraints: [NSLayoutConstraint] = []

    init(
        cardWidth: CGFloat = 360,
        columnSpacing: CGFloat = 10,
        rowSpacing: CGFloat = 10,
        maxColumns: Int = 2
    ) {
        self.cardWidth = cardWidth
        self.columnSpacing = columnSpacing
        self.rowSpacing = rowSpacing
        self.maxColumns = maxColumns
        super.init(frame: .zero)
        setupViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setCards(_ cards: [NSView]) {
        self.cards = cards
        if bounds.width > 0 {
            currentColumnCount = columnCount(for: bounds.width)
        }
        rebuildRows()
    }

    override func layout() {
        if bounds.width > 0 {
            let desiredColumns = columnCount(for: bounds.width)
            if desiredColumns != currentColumnCount {
                currentColumnCount = desiredColumns
                rebuildRows()
            }
        }
        super.layout()
    }

    private func columnCount(for width: CGFloat) -> Int {
        guard width > 0 else { return currentColumnCount }
        let fitting = Int(floor((width + columnSpacing + 0.5) / (cardWidth + columnSpacing)))
        return max(1, min(max(1, maxColumns), fitting))
    }

    private func rebuildRows() {
        NSLayoutConstraint.deactivate(managedConstraints)
        managedConstraints.removeAll()

        for subview in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        for card in cards where card.superview != nil {
            card.removeFromSuperview()
        }

        if currentColumnCount == 1 {
            for card in cards {
                card.translatesAutoresizingMaskIntoConstraints = false
                stackView.addArrangedSubview(card)
                applyFixedWidth(to: card)
            }
            NSLayoutConstraint.activate(managedConstraints)
            return
        }

        var index = 0
        while index < cards.count {
            let row = NSStackView()
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.alignment = .top
            row.spacing = columnSpacing
            row.translatesAutoresizingMaskIntoConstraints = false

            let end = min(index + currentColumnCount, cards.count)
            for cardIndex in index..<end {
                let card = cards[cardIndex]
                card.translatesAutoresizingMaskIntoConstraints = false
                row.addArrangedSubview(card)
                applyFixedWidth(to: card)
            }

            let missingColumns = currentColumnCount - (end - index)
            for _ in 0..<missingColumns {
                let spacer = NSView()
                spacer.translatesAutoresizingMaskIntoConstraints = false
                row.addArrangedSubview(spacer)
                applyFixedWidth(to: spacer)
            }

            stackView.addArrangedSubview(row)
            managedConstraints.append(row.widthAnchor.constraint(lessThanOrEqualTo: stackView.widthAnchor))
            index = end
        }

        NSLayoutConstraint.activate(managedConstraints)
    }

    private func applyFixedWidth(to view: NSView) {
        let preferredWidth = view.widthAnchor.constraint(equalToConstant: cardWidth)
        preferredWidth.priority = NSLayoutConstraint.Priority(495)
        let maxCardWidth = view.widthAnchor.constraint(lessThanOrEqualToConstant: cardWidth)
        let maxParentWidth = view.widthAnchor.constraint(lessThanOrEqualTo: stackView.widthAnchor)
        managedConstraints.append(contentsOf: [preferredWidth, maxCardWidth, maxParentWidth])
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = rowSpacing
        stackView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}
