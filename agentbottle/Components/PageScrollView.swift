import AppKit
import Foundation

@MainActor
final class PageScrollView: NSView {
    let hasToolbar: Bool
    let scrollView = NSScrollView()
    let contentStack = NSStackView()

    private var topContentInset: CGFloat { hasToolbar ? 50 : 16 }
    private var canvasTopSpacing: CGFloat { hasToolbar ? 8 : 4 }
    private var hasScrolledToInitialTop = false

    private let documentView = FlippedView()
    private let canvasStack = NSStackView()
    private let headerContainer = NSView()
    private let footerContainer = NSView()
    private var footerBottomConstraint: NSLayoutConstraint?
    private var scrollToBottomConstraint: NSLayoutConstraint?
    private var scrollToFooterConstraint: NSLayoutConstraint?

    init(frame frameRect: NSRect, hasToolbar: Bool) {
        self.hasToolbar = hasToolbar
        super.init(frame: frameRect)
        setupHierarchy()
    }

    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, hasToolbar: true)
    }

    convenience init(hasToolbar: Bool) {
        self.init(frame: .zero, hasToolbar: hasToolbar)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        if !hasScrolledToInitialTop, scrollView.contentView.bounds.height > 0 {
            hasScrolledToInitialTop = true
            scrollToTop()
        }
    }

    private func scrollToTop() {
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: -topContentInset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func setHeader(_ header: NSView?) {
        headerContainer.subviews.forEach { $0.removeFromSuperview() }
        guard let header else {
            headerContainer.isHidden = true
            return
        }
        headerContainer.isHidden = false
        header.translatesAutoresizingMaskIntoConstraints = false
        headerContainer.addSubview(header)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: headerContainer.topAnchor),
            header.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor),
            header.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor),
        ])
    }

    func setContentViews(_ views: [NSView]) {
        for subview in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }
    }

    func setFooter(_ footer: NSView?) {
        footerContainer.subviews.forEach { $0.removeFromSuperview() }
        if let footer {
            footerContainer.isHidden = false
            footer.translatesAutoresizingMaskIntoConstraints = false
            footerContainer.addSubview(footer)
            NSLayoutConstraint.activate([
                footer.topAnchor.constraint(equalTo: footerContainer.topAnchor),
                footer.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor),
                footer.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor),
                footer.bottomAnchor.constraint(equalTo: footerContainer.bottomAnchor),
            ])
            scrollToBottomConstraint?.isActive = false
            scrollToFooterConstraint?.isActive = true
            footerBottomConstraint?.isActive = true
        } else {
            footerContainer.isHidden = true
            footerBottomConstraint?.isActive = false
            scrollToFooterConstraint?.isActive = false
            scrollToBottomConstraint?.isActive = true
        }
    }

    private func setupHierarchy() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: topContentInset, left: 0, bottom: 0, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: topContentInset, left: 0, bottom: 0, right: 0)

        documentView.translatesAutoresizingMaskIntoConstraints = false

        headerContainer.translatesAutoresizingMaskIntoConstraints = false
        headerContainer.isHidden = true

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 20
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        canvasStack.orientation = .vertical
        canvasStack.alignment = .leading
        canvasStack.spacing = 20
        canvasStack.translatesAutoresizingMaskIntoConstraints = false
        canvasStack.addArrangedSubview(headerContainer)
        canvasStack.addArrangedSubview(contentStack)

        documentView.addSubview(canvasStack)
        scrollView.documentView = documentView

        footerContainer.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.isHidden = true

        addSubview(scrollView)
        addSubview(footerContainer)

        let minDocumentHeight = documentView.heightAnchor.constraint(
            greaterThanOrEqualTo: scrollView.contentView.heightAnchor,
            constant: -topContentInset
        )
        minDocumentHeight.priority = .defaultLow

        let scrollBottom = scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        let scrollToFooter = scrollView.bottomAnchor.constraint(equalTo: footerContainer.topAnchor)
        let footerBottom = footerContainer.bottomAnchor.constraint(equalTo: bottomAnchor)
        scrollToFooter.isActive = false
        footerBottom.isActive = false

        scrollToBottomConstraint = scrollBottom
        scrollToFooterConstraint = scrollToFooter
        footerBottomConstraint = footerBottom

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollBottom,

            footerContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footerContainer.trailingAnchor.constraint(equalTo: trailingAnchor),

            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            minDocumentHeight,

            canvasStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: canvasTopSpacing),
            canvasStack.bottomAnchor.constraint(lessThanOrEqualTo: documentView.bottomAnchor, constant: -24),
            canvasStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 24),
            canvasStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -24),

            headerContainer.widthAnchor.constraint(equalTo: canvasStack.widthAnchor),
            contentStack.widthAnchor.constraint(equalTo: canvasStack.widthAnchor),
        ])
    }
}

@MainActor
final class PageTitleView: NSView {
    private let stackView = NSStackView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = AppKitControls.wrappingLabel()

    init(title: String, subtitle: String? = nil) {
        super.init(frame: .zero)
        setupViews()
        update(title: title, subtitle: subtitle)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func update(title: String, subtitle: String?) {
        titleLabel.stringValue = title
        if let subtitle, !subtitle.isEmpty {
            subtitleLabel.stringValue = subtitle
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.stringValue = ""
            subtitleLabel.isHidden = true
        }
    }

    private func setupViews() {
        titleLabel.font = NSFont.systemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize,
            weight: .medium
        )
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 0
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 4
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(titleLabel)
        stackView.addArrangedSubview(subtitleLabel)

        addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
            subtitleLabel.widthAnchor.constraint(lessThanOrEqualTo: stackView.widthAnchor),
        ])
    }
}
