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

/// Adopt measured text and tables. Only the inline equation path needs to
/// create NSTextAttachments and perform its final TextKit 2 layout here.
final class BlockView: NSView {
    private let kind: Block.Kind
    private let panel: NSRect
    private var calloutTint: NSColor?
    private(set) var codeCopyButton: NSButton?
    private var copyFeedback: Task<Void, Never>?
    var onCopyCode: (() -> Void)?
    private(set) var tableView: TableView?
    private var preparedText: PreparedText?
    private(set) var graphicView: GraphicView?
    // Hold the live-image reservation even if the cached bitmap is evicted.
    // During expansion the reader freezes the viewport until the overlay closes.
    private var localDisplay: LocalImageDisplay?
    private var nativeLease: NativeImageLease?
    private(set) var awaitingGraphic = false
    var hasSelection: Bool { ((subviews.first as? NSTextView)?.selectedRange().length ?? 0) > 0 }
    var onExpand: ((RenderedGraphic) -> Void)?
    var onTableResize: (([CGFloat]?) -> Void)?
    override var isFlipped: Bool { true }

    /// Keep a readable bitmap in place until the new screen's resolution is ready.
    func invalidateLocalResolution() {
        if localDisplay != nil { awaitingGraphic = true }
    }

    /// Only the worker-prepared native text path can yield an empty shell.
    func detachTextView() -> ReaderTextView? {
        guard kind != .table else { return nil }
        return preparedText?.detachView()
    }

    init(block: Block, parsed: ParsedBlock, width: CGFloat, size: CGFloat, delegate: NSTextViewDelegate,
         tableWidths: [CGFloat]? = nil, prepared: PreparedTable? = nil, textLayout: PreparedText? = nil,
         graphic: GraphicResult? = nil, placeholderHeight: CGFloat = 140, allowsLocalImages: Bool = false,
         nativeLease: NativeImageLease? = nil, reusing takeView: (() -> ReaderTextView?)? = nil) {
        kind = block.kind
        self.nativeLease = nativeLease
        let local = allowsLocalImages && parsed.localImage != nil
        awaitingGraphic = (block.graphic != nil || parsed.hasInlineMath || local) && graphic == nil
        if (block.graphic != nil || local), textLayout == nil {
            let image: RenderedGraphic?
            switch graphic {
            case .display(let value): image = value
            case .local(let display) where local:
                localDisplay = display
                image = display.graphic
            default: image = nil
            }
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
        if block.kind == .rule {
            panel = NSRect(x: 0, y: 7, width: width, height: 1)
            super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24))
            return
        }
        let style = textLayout?.style ?? BlockTextStyle(block: block, width: width, size: size)
        let text: NSTextView
        let height: CGFloat
        if let textLayout {
            preparedText = textLayout
            text = textLayout.makeView(delegate: delegate, reusing: takeView)
            height = text.frame.height
        } else {
            var equations: [String: RenderedGraphic] = [:]
            if case .inline(let images) = graphic { equations = images }
            let string = TextRuns.styled(parsed.displaySpans, font: style.font, color: style.color) { tex in
                guard let image = equations[tex] else { return nil }
                return EquationAttachment(graphic: image, font: style.font, width: style.innerWidth)
            }
            text = Self.textView(string, delegate: delegate)
            text.textContainer?.size = NSSize(width: style.innerWidth, height: .greatestFiniteMagnitude)
            let layout = text.textLayoutManager!
            layout.ensureLayout(for: layout.documentRange)
            height = max(ceil(layout.usageBoundsForTextContainer.height), ceil(style.font.pointSize * 1.3))
        }
        let topPadding = block.isContinuation ? 0 : style.padding
        text.frame = NSRect(x: style.inset, y: style.above + topPadding, width: style.innerWidth, height: height)
        // Preserve the measured row on revisit while revalidating its file.
        // Unlike a blank graphic placeholder, the alternative is selectable.
        let pendingHeight = local && awaitingGraphic ? min(500, placeholderHeight - style.below) : 0
        let panelHeight = max(block.showsCodeCopy ? 28 : 0, pendingHeight,
                              height + topPadding + (block.continues ? 0 : style.padding))
        panel = NSRect(x: 0, y: style.above, width: width, height: panelHeight)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: style.above + panelHeight + style.below))
        addSubview(text)
        if kind == .callout {
            switch block.calloutTitle ?? parsed.calloutLabel {
            case "Tip": calloutTint = .systemGreen
            case "Important": calloutTint = .systemPurple
            case "Warning": calloutTint = .systemOrange
            case "Caution": calloutTint = .systemRed
            default: calloutTint = .systemBlue
            }
        }
        if block.showsCodeCopy {
            // Avoid the image convenience initializer's intrinsic sizing for
            // each scrolled fragment: this control already has a fixed gutter.
            let button = NSButton()
            button.setButtonType(.momentaryPushIn)
            button.imagePosition = .imageOnly
            button.image = Self.copyIcon
            button.target = self
            button.action = #selector(copyCode)
            button.isBordered = false
            button.contentTintColor = .secondaryLabelColor
            button.frame = NSRect(x: width - 28, y: min(6, (panelHeight - 24) / 2), width: 24, height: 24)
            button.setAccessibilityLabel("Copy code block")
            codeCopyButton = button
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    /// Drawing the template avoids loading the system symbol catalog when
    /// code is the first thing on screen.
    private static let copyIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.setStrokeColor(gray: 0, alpha: 1)
            context.setLineWidth(1.25)
            context.setLineJoin(.round)
            let x = rect.midX, y = rect.midY
            // Two overlapping sheets, leaving the foreground sheet unfilled.
            context.stroke(CGRect(x: x - 2, y: y - 2, width: 8, height: 9))
            context.move(to: CGPoint(x: x - 4.5, y: y + 2))
            context.addLine(to: CGPoint(x: x - 6, y: y + 2))
            context.addLine(to: CGPoint(x: x - 6, y: y - 6))
            context.addLine(to: CGPoint(x: x + 2, y: y - 6))
            context.addLine(to: CGPoint(x: x + 2, y: y - 4.5))
            context.strokePath()
            return true
        }
        image.isTemplate = true
        return image
    }()

    @objc private func copyCode() { onCopyCode?() }

    func configureCopy(disabledReason: String?) {
        guard let button = codeCopyButton else { return }
        if button.isEnabled != (disabledReason == nil) { button.isEnabled = disabledReason == nil }
        let hint = disabledReason ?? "Copy entire code block"
        button.toolTip = hint
        button.setAccessibilityHelp(hint)
    }

    func showCopyResult(error: String?) {
        guard let button = codeCopyButton else { return }
        let message = error ?? "Code copied"
        let symbol = error == nil ? "checkmark" : "exclamationmark.triangle"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: message)
        button.toolTip = message
        button.setAccessibilityHelp(message)
        NSAccessibility.post(element: button, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        copyFeedback?.cancel()
        copyFeedback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            codeCopyButton?.image = Self.copyIcon
            configureCopy(disabledReason: nil)
        }
    }

    /// Keep a focused table and its cells alive across an appearance change.
    /// A pending upgrade is retried once all fragments are idle.
    func invalidateTableMath() {
        if tableView != nil { awaitingGraphic = true }
    }

    /// Work only on a mounted, idle grid. A missed budget or unsuccessful
    /// equation leaves its original selectable text, never a placeholder.
    func finishTableMath(_ result: GraphicResult) {
        guard let table = tableView, awaitingGraphic, !table.hasActiveInteraction else { return }
        awaitingGraphic = false
        let lease = GraphicCache.pinNative(result)
        var images: [String: RenderedGraphic] = [:]
        if lease != nil, case .inline(let ready) = result { images = ready }
        guard !images.isEmpty || nativeLease != nil else { return }
        let spacing = frame.height - table.frame.height
        guard table.applyInlineMath(images) else { return }
        nativeLease = images.isEmpty ? nil : lease
        setFrameSize(NSSize(width: frame.width, height: table.frame.height + spacing))
    }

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

    override func draw(_ dirtyRect: NSRect) {
        if tableView != nil || graphicView != nil { return }
        switch kind {
        case .code, .table, .frontMatter:
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            NSBezierPath(roundedRect: panel, xRadius: 8, yRadius: 8).fill()
        case .quote, .callout:
            if let calloutTint {
                calloutTint.withAlphaComponent(0.07).setFill()
                NSBezierPath(roundedRect: panel, xRadius: 6, yRadius: 6).fill()
            }
            (calloutTint ?? NSColor.controlAccentColor.withAlphaComponent(0.55)).setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 3, height: panel.height), xRadius: 1.5, yRadius: 1.5).fill()
        case .rule:
            NSColor.separatorColor.setFill()
            panel.fill()
        default: break
        }
    }
}
