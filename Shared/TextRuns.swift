import AppKit
import CoreText

extension Block {
    var showsCodeCopy: Bool { kind == .code && !isIndentedCode && graphic == nil }
}

extension ParsedBlock {
    /// Keep the callout title in the selectable, accessible text, including
    /// when a rendered equation replaces the initial TeX source.
    var displaySpans: [Span] {
        guard let calloutLabel else { return spans }
        let title = spans.contains { !$0.text.isEmpty } ? calloutLabel + "\n" : calloutLabel
        return [Span(text: title, style: .stronglyEmphasized)] + spans
    }
}

/// The worker and view must use identical fonts, wrapping width and insets.
/// Display graphics and real tables have their own presentation paths.
struct BlockTextStyle {
    let font: NSFont
    var color = NSColor.labelColor
    var inset: CGFloat = 0
    var above: CGFloat = 0
    var below: CGFloat = 15
    var padding: CGFloat = 0
    let innerWidth: CGFloat

    init(block: Block, width: CGFloat, size: CGFloat) {
        switch block.kind {
        case .heading(let level):
            let scale: [CGFloat] = [2, 1.55, 1.28, 1.12, 1, 0.94]
            font = .systemFont(ofSize: size * scale[min(5, max(0, Int(level) - 1))], weight: .bold)
            above = level == 1 ? 2 : 12
            below = 10
        case .code, .frontMatter:
            font = .monospacedSystemFont(ofSize: size * 0.85, weight: .regular)
            inset = min(16, width * 0.1)
            padding = 12
        case .callout:
            font = .systemFont(ofSize: size)
            inset = 16
            padding = 10
        case .quote:
            font = .systemFont(ofSize: size)
            color = .secondaryLabelColor
            inset = 18
            padding = 4
        case .table:
            font = .systemFont(ofSize: size * 0.9)
            inset = 12
            padding = 10
        case .list:
            font = .systemFont(ofSize: size)
            inset = 6
            below = 10
        default: font = .systemFont(ofSize: size)
        }
        if block.isContinuation { above = 0 }
        if block.continues { below = 0 }
        // Leave the native copy button a gutter, never cover selectable text.
        innerWidth = max(24, width - inset * 2 - (block.showsCodeCopy ? 26 : 0))
    }
}

/// View-independent rich text shared by prose and table layout. Only the main
/// actor supplies an attachment factory, once rendered equations are available.
enum TextRuns {
    static func styled(_ spans: [ParsedBlock.Span], font: NSFont, color: NSColor = .labelColor,
                       alignment: NSTextAlignment = .left, paragraphSpacing: CGFloat = 3,
                       attachment: (String) -> NSTextAttachment? = { _ in nil }) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = round(font.pointSize * 0.26)
        paragraph.paragraphSpacing = paragraphSpacing
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        let immutableParagraph = paragraph.copy() as! NSParagraphStyle
        for span in spans {
            if let tex = span.math, let image = attachment(tex) {
                let run = NSMutableAttributedString(attachment: image)
                run.addAttributes([.paragraphStyle: immutableParagraph, .link: "equation:expand"],
                                  range: NSRange(location: 0, length: run.length))
                output.append(run)
                continue
            }
            var face = font
            var attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: color, .paragraphStyle: immutableParagraph
            ]
            if span.style.contains(.code) {
                face = .monospacedSystemFont(ofSize: font.pointSize * 0.88, weight: .regular)
                attributes[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.09)
            }
            if span.style.contains(.stronglyEmphasized) || span.isTableHeader {
                face = adding(.traitBold, to: face)
            }
            if span.style.contains(.emphasized) { face = adding(.traitItalic, to: face) }
            if span.style.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            attributes[.font] = face
            if let link = span.link {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor.linkColor
            }
            output.append(NSAttributedString(string: span.text, attributes: attributes))
        }
        return output
    }

    private static func adding(_ trait: CTFontSymbolicTraits, to font: NSFont) -> NSFont {
        // Resolve an actual face, retaining existing traits (including bold when
        // adding italic and monospace for code). Unlike NSFontManager, CoreText
        // font matching is safe on the preparation worker.
        guard let converted = CTFontCreateCopyWithSymbolicTraits(font as CTFont, 0, nil, trait, trait) else {
            return font
        }
        return converted as NSFont
    }
}
