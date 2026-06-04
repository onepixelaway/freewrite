//
//  MarkdownHybridEditor.swift
//  freewrite
//

import AppKit
import SwiftUI

struct MarkdownHybridEditor: NSViewRepresentable {
    @Binding var text: String

    let placeholder: String
    let fontName: String
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let colorScheme: ColorScheme
    let textColor: NSColor
    let documentsDirectory: URL
    let backspaceDisabled: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = true
        textView.importsGraphics = true
        textView.allowsImageEditing = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.frame = NSRect(x: 0, y: 0, width: 650, height: 1_000)
        textView.autoresizingMask = [.width]
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.textContainerInset = NSSize(width: 0, height: 0)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 650, height: CGFloat.greatestFiniteMagnitude)

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.applyConfiguration(to: textView)
        context.coordinator.renderMarkdown(text, preservingSelection: false)

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self

        guard let textView = context.coordinator.textView else {
            return
        }

        context.coordinator.applyConfiguration(to: textView)

        if context.coordinator.lastRenderedMarkdown != text {
            context.coordinator.renderMarkdown(text, preservingSelection: true)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownHybridEditor
        weak var textView: NSTextView?
        var lastRenderedMarkdown = ""
        private var isApplyingMarkdown = false

        init(_ parent: MarkdownHybridEditor) {
            self.parent = parent
        }

        func applyConfiguration(to textView: NSTextView) {
            let font = NSFont(name: parent.fontName, size: parent.fontSize) ?? .systemFont(ofSize: parent.fontSize)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = parent.lineSpacing

            textView.font = font
            textView.textColor = parent.textColor
            textView.insertionPointColor = parent.colorScheme == .light ? .black : .white
            textView.typingAttributes = [
                .font: font,
                .foregroundColor: parent.textColor,
                .paragraphStyle: paragraphStyle
            ]
            textView.backgroundColor = parent.colorScheme == .light ? .white : .black
        }

        func renderMarkdown(_ markdown: String, preservingSelection: Bool) {
            guard let textView else {
                return
            }

            isApplyingMarkdown = true
            let selectedRange = textView.selectedRange()
            let attributedString = MarkdownHybridRenderer.attributedString(
                from: markdown,
                documentsDirectory: parent.documentsDirectory,
                fontName: parent.fontName,
                fontSize: parent.fontSize,
                lineSpacing: parent.lineSpacing,
                textColor: parent.textColor,
                maxImageWidth: 620
            )

            textView.textStorage?.setAttributedString(attributedString)
            if markdown.isEmpty {
                textView.setAttributedStringPlaceholder(parent.placeholder)
            } else {
                textView.setAttributedStringPlaceholder("")
            }

            if preservingSelection {
                let stringLength = (textView.string as NSString).length
                textView.setSelectedRange(NSRange(location: min(selectedRange.location, stringLength), length: 0))
            }

            lastRenderedMarkdown = markdown
            isApplyingMarkdown = false
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingMarkdown,
                  let textView else {
                return
            }

            let markdown = MarkdownHybridRenderer.markdown(from: textView.attributedString())
            lastRenderedMarkdown = markdown
            parent.text = markdown

            if markdown.isEmpty {
                textView.setAttributedStringPlaceholder(parent.placeholder)
            } else {
                textView.setAttributedStringPlaceholder("")
            }
        }

        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            guard parent.backspaceDisabled,
                  replacementString?.isEmpty == true,
                  affectedCharRange.length > 0 else {
                return true
            }

            return false
        }
    }
}

final class MarkdownImageTextAttachment: NSTextAttachment {
    let markdownPath: String

    init(markdownPath: String, image: NSImage, maxWidth: CGFloat) {
        self.markdownPath = markdownPath
        super.init(data: nil, ofType: nil)

        self.image = image
        let imageSize = image.size
        let scale = imageSize.width > 0 ? min(1.0, maxWidth / imageSize.width) : 1.0
        bounds = CGRect(x: 0, y: -4, width: imageSize.width * scale, height: imageSize.height * scale)
    }

    required init?(coder: NSCoder) {
        markdownPath = ""
        super.init(coder: coder)
    }
}

enum MarkdownHybridRenderer {
    private static let imagePattern = #"\!\[([^\]]*)\]\((Attachments/[^)]+\.png)\)"#

    static func attributedString(
        from markdown: String,
        documentsDirectory: URL,
        fontName: String,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        textColor: NSColor,
        maxImageWidth: CGFloat
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let font = NSFont(name: fontName, size: fontSize) ?? .systemFont(ofSize: fontSize)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = lineSpacing

        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraphStyle
        ]

        guard let regex = try? NSRegularExpression(pattern: imagePattern) else {
            return NSAttributedString(string: markdown, attributes: textAttributes)
        }

        let nsRange = NSRange(markdown.startIndex..<markdown.endIndex, in: markdown)
        var cursor = markdown.startIndex

        for match in regex.matches(in: markdown, range: nsRange) {
            guard let fullRange = Range(match.range(at: 0), in: markdown),
                  let pathRange = Range(match.range(at: 2), in: markdown) else {
                continue
            }

            if cursor < fullRange.lowerBound {
                result.append(NSAttributedString(string: String(markdown[cursor..<fullRange.lowerBound]), attributes: textAttributes))
            }

            let relativePath = String(markdown[pathRange])
            let imageURL = documentsDirectory.appendingPathComponent(relativePath)
            if let image = NSImage(contentsOf: imageURL) {
                let attachment = MarkdownImageTextAttachment(markdownPath: relativePath, image: image, maxWidth: maxImageWidth)
                result.append(NSAttributedString(attachment: attachment))
            } else {
                result.append(NSAttributedString(string: String(markdown[fullRange]), attributes: textAttributes))
            }

            cursor = fullRange.upperBound
        }

        if cursor < markdown.endIndex {
            result.append(NSAttributedString(string: String(markdown[cursor..<markdown.endIndex]), attributes: textAttributes))
        }

        if result.length == 0 {
            result.append(NSAttributedString(string: "", attributes: textAttributes))
        }

        return result
    }

    static func markdown(from attributedString: NSAttributedString) -> String {
        var markdown = ""
        let fullRange = NSRange(location: 0, length: attributedString.length)

        attributedString.enumerateAttributes(in: fullRange) { attributes, range, _ in
            if let attachment = attributes[.attachment] as? MarkdownImageTextAttachment,
               !attachment.markdownPath.isEmpty {
                markdown += "![Screenshot](\(attachment.markdownPath))"
            } else {
                let substring = attributedString.attributedSubstring(from: range).string
                markdown += substring.replacingOccurrences(of: "\u{fffc}", with: "")
            }
        }

        return markdown
    }
}

private extension NSTextView {
    func setAttributedStringPlaceholder(_ placeholder: String) {
        if responds(to: Selector(("setPlaceholderAttributedString:"))) {
            let color = textColor?.withAlphaComponent(0.45) ?? NSColor.placeholderTextColor
            let attributedPlaceholder = NSAttributedString(
                string: placeholder,
                attributes: [
                    .font: font ?? NSFont.systemFont(ofSize: 18),
                    .foregroundColor: color
                ]
            )
            setValue(attributedPlaceholder, forKey: "placeholderAttributedString")
        }
    }
}
