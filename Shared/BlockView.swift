import AppKit

final class EquationAttachment: NSTextAttachment {
    let graphic: RenderedGraphic

    @MainActor init(graphic: RenderedGraphic, font: NSFont, width: CGFloat) {
        self.graphic = graphic
        super.init(data: nil, ofType: nil)
        let scale = min(1, width / graphic.size.width, font.pointSize * 2.8 / graphic.size.height)
        let size = CGSize(width: graphic.size.width * scale, height: graphic.size.height * scale)
        image = NSImage(cgImage: graphic.image, size: size)
        image?.accessibilityDescription = graphic.label
        bounds = NSRect(x: 0, y: (font.xHeight - size.height) / 2, width: size.width, height: size.height)
    }

    required init?(coder: NSCoder) { return nil }
}

/// Prose uses TextKit 2. Code and tables adopt worker-prepared TextKit stacks;
/// a finished display graphic needs just an image and a native expand button.
final class BlockView: NSView {
    private let kind: Block.Kind
    private let panel: NSRect
    private(set) var tableView: TableView?
    private var codeLayout: PreparedCode?
    private(set) var graphicView: GraphicView?
    private(set) var awaitingGraphic = false
    var hasSelection: Bool { ((subviews.first as? NSTextView)?.selectedRange().length ?? 0) > 0 }
    var onExpand: ((RenderedGraphic) -> Void)?
    var onTableResize: (([CGFloat]?) -> Void)?
    override var isFlipped: Bool { true }

    init(block: Block, parsed: ParsedBlock, width: CGFloat, size: CGFloat, delegate: NSTextViewDelegate,
         tableWidths: [CGFloat]? = nil, prepared: PreparedTable? = nil, code: PreparedCode? = nil,
         graphic: GraphicResult? = nil, placeholderHeight: CGFloat = 140) {
        kind = block.kind
        awaitingGraphic = (block.graphic != nil || parsed.hasInlineMath) && graphic == nil
        if block.graphic != nil, code == nil {
            let image: RenderedGraphic?
            if case .display(let value) = graphic { image = value } else { image = nil }
            let content = GraphicView(width: width, graphic: image, placeholderHeight: placeholderHeight)
            panel = .zero
            super.init(frame: content.frame)
            graphicView = content
            addSubview(content)
            if let image { content.onExpand = { [weak self] in self?.onExpand?(image) } }
            return
        }
        if block.kind == .table, !parsed.tableRows.isEmpty {
            let table = TableView(parsed: parsed, width: width, size: size, delegate: delegate,
                                  widths: tableWidths,
                                  usesEqualDefaults: block.isContinuation || block.continues,
                                  isContinuation: block.isContinuation, prepared: prepared)
            let below: CGFloat = block.continues ? 0 : 15
            panel = .zero
            super.init(frame: NSRect(x: 0, y: 0, width: width, height: table.frame.height + below))
            tableView = table
            addSubview(table)
            table.onResize = { [weak self] fractions in
                guard let self, let table = self.tableView else { return }
                self.setFrameSize(NSSize(width: self.frame.width, height: table.frame.height + below))
                self.onTableResize?(fractions)
            }
            return
        }
        let font: NSFont
        var inset: CGFloat = 0
        var above: CGFloat = 0
        var below: CGFloat = 15
        var padding: CGFloat = 0
        var color = NSColor.labelColor
        switch block.kind {
        case .heading(let level):
            let scale: [CGFloat] = [2, 1.55, 1.28, 1.12, 1, 0.94]
            font = .systemFont(ofSize: size * scale[min(5, max(0, level - 1))], weight: .bold)
            above = level == 1 ? 2 : 12
            below = 10
        case .code:
            font = .monospacedSystemFont(ofSize: size * 0.85, weight: .regular)
            inset = 16
            padding = 12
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
        case .rule:
            panel = NSRect(x: 0, y: 7, width: width, height: 1)
            super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24))
            return
        default: font = .systemFont(ofSize: size)
        }
        if block.isContinuation { above = 0 }
        if block.continues { below = 0 }
        let innerWidth = max(24, width - inset * 2)
        let text: NSTextView
        let height: CGFloat
        if let code {
            codeLayout = code
            text = code.makeView()
            height = text.frame.height
        } else {
            var equations: [String: RenderedGraphic] = [:]
            if case .inline(let images) = graphic { equations = images }
            let string = Self.styled(parsed.spans, font: font, color: color, equations: equations, width: innerWidth)
            text = Self.textView(string, delegate: delegate)
            text.textContainer?.size = NSSize(width: innerWidth, height: .greatestFiniteMagnitude)
            let layout = text.textLayoutManager!
            layout.ensureLayout(for: layout.documentRange)
            height = max(ceil(layout.usageBoundsForTextContainer.height), ceil(font.pointSize * 1.3))
        }
        let topPadding = block.isContinuation ? 0 : padding
        text.frame = NSRect(x: inset, y: above + topPadding, width: innerWidth, height: height)
        let panelHeight = height + topPadding + (block.continues ? 0 : padding)
        panel = NSRect(x: 0, y: above, width: width, height: panelHeight)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: above + panelHeight + below))
        addSubview(text)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    /// Synchronize a continued table without generating another resize callback.
    func setTableWidths(_ widths: [CGFloat]?) {
        guard let table = tableView else { return }
        let spacing = frame.height - table.frame.height
        table.setTableWidths(widths)
        setFrameSize(NSSize(width: frame.width, height: table.frame.height + spacing))
    }

    static func textView(_ content: NSAttributedString, delegate: NSTextViewDelegate) -> NSTextView {
        let text = NSTextView(usingTextLayoutManager: true)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.delegate = delegate
        text.isVerticallyResizable = false
        text.isHorizontallyResizable = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.heightTracksTextView = false
        text.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        text.textStorage?.setAttributedString(content)
        return text
    }

    static func styled(_ spans: [ParsedBlock.Span], font: NSFont, color: NSColor,
                       alignment: NSTextAlignment = .left, paragraphSpacing: CGFloat = 3,
                       equations: [String: RenderedGraphic] = [:], width: CGFloat = 0) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = round(font.pointSize * 0.26)
        paragraph.paragraphSpacing = paragraphSpacing
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        for span in spans {
            if let tex = span.math, let image = equations[tex] {
                let attachment = EquationAttachment(graphic: image, font: font, width: width)
                let run = NSMutableAttributedString(attachment: attachment)
                run.addAttributes([.paragraphStyle: paragraph, .link: "equation:expand"],
                                  range: NSRange(location: 0, length: run.length))
                output.append(run)
                continue
            }
            var face = font
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .paragraphStyle: paragraph]
            if span.style.contains(.code) {
                face = .monospacedSystemFont(ofSize: font.pointSize * 0.88, weight: .regular)
                attributes[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.09)
            }
            if span.style.contains(.stronglyEmphasized) || span.isTableHeader {
                face = NSFontManager.shared.convert(face, toHaveTrait: .boldFontMask)
            }
            if span.style.contains(.emphasized) {
                face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask)
            }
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

    override func draw(_ dirtyRect: NSRect) {
        if tableView != nil || graphicView != nil { return }
        switch kind {
        case .code, .table:
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            NSBezierPath(roundedRect: panel, xRadius: 8, yRadius: 8).fill()
        case .quote:
            NSColor.controlAccentColor.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 3, height: panel.height), xRadius: 1.5, yRadius: 1.5).fill()
        case .rule:
            NSColor.separatorColor.setFill()
            panel.fill()
        default: break
        }
    }
}
