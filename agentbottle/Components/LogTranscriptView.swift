import AppKit
import Foundation

@MainActor
final class LogTranscriptView: NSView {
    let scrollView = NSScrollView()
    let textView = NSTextView()

    init(
        fontTextStyle: NSFont.TextStyle = .body,
        borderType: NSBorderType = .noBorder,
        drawsBackground: Bool = false,
        textContainerInset: NSSize = NSSize(width: 16, height: 16)
    ) {
        super.init(frame: .zero)
        setupViews(
            fontTextStyle: fontTextStyle,
            borderType: borderType,
            drawsBackground: drawsBackground,
            textContainerInset: textContainerInset
        )
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setText(_ text: String, scrollToEnd: Bool = false) {
        let cleaned = Self.plainText(text)
        let previous = textView.string
        guard cleaned != previous else { return }
        let clip = scrollView.contentView
        let origin = clip.bounds.origin
        let wasAtEnd = previous.isEmpty || clip.bounds.maxY >= textView.frame.maxY - 4
        let selection = textView.selectedRanges
        textView.string = cleaned
        if cleaned.hasPrefix(previous) { textView.selectedRanges = selection }
        if scrollToEnd && wasAtEnd {
            textView.scrollToEndOfDocument(nil)
        } else {
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    static func plainText(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(
                of: #"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-Z\\-_])|[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]"#,
                with: "",
                options: .regularExpression
            )
    }

    private static let buildKitBookkeepingPrefixes = [
        "[resolver] ", "[internal] ", "[auth] ", "oci-layout://", "resolve ",
        "transferring ", "exporting ", "sending tarball", "DONE ",
    ]

    static func readableBuildOutput(_ text: String) -> String {
        // Apple's container build mixes plain BuildKit progress and installer output on stderr.
        plainText(text)
            .replacing(#/^Command failed: (?=#[0-9]+ \[(?:resolver|internal)\] )/#, with: "Image build failed.\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { line -> Substring? in
                guard let prefix = line.prefixMatch(of: #/#[0-9]+ /#) else { return line }
                let message = line[prefix.range.upperBound...]
                if let elapsed = message.prefixMatch(of: #/[0-9]+\.[0-9]+(?: |$)/#) {
                    let output = message[elapsed.range.upperBound...]
                    return output.isEmpty ? nil : output
                }
                if message == "CACHED" || buildKitBookkeepingPrefixes.contains(where: { message.hasPrefix($0) }) {
                    return nil
                }
                if message.hasPrefix("ERROR:") || message.hasPrefix("WARN:") || message.hasPrefix("WARNING:")
                    || message.prefixMatch(of: #/\[(?:[^\]]+ )?[0-9]+/[0-9]+\] /#) != nil {
                    return message
                }
                return line
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
    }

    private func setupViews(
        fontTextStyle: NSFont.TextStyle,
        borderType: NSBorderType,
        drawsBackground: Bool,
        textContainerInset: NSSize
    ) {
        translatesAutoresizingMaskIntoConstraints = false

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = borderType
        scrollView.drawsBackground = drawsBackground
        if drawsBackground {
            scrollView.backgroundColor = .textBackgroundColor
        }

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = NSFont.monospacedSystemFont(
            ofSize: NSFont.preferredFont(forTextStyle: fontTextStyle).pointSize,
            weight: .regular
        )
        textView.textColor = .labelColor
        textView.textContainerInset = textContainerInset
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}
