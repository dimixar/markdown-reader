import AppKit

/// A read-only view which has ever participated in a focus or mouse interaction
/// is retired normally. In particular a context menu may outlive its view.
final class ReaderTextView: NSTextView {
    private var interacted = false

    override func becomeFirstResponder() -> Bool {
        interacted = true
        return super.becomeFirstResponder()
    }

    override func mouseDown(with event: NSEvent) {
        interacted = true
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        interacted = true
        return super.menu(for: event)
    }

    var canRecycle: Bool {
        !interacted && window?.firstResponder !== self && !isAccessibilityFocused()
            && !hasMarkedText() && selectedRanges.count == 1 && selectedRange().length == 0
    }
}

/// TextKit 1 permits worker layout on a completely detached, single-owner
/// stack. No view is attached until the worker returns; after that only the
/// main actor can access it. The view owner also retains the text storage.
final class PreparedText: @unchecked Sendable {
    let style: BlockTextStyle
    private let hasLinks: Bool
    private let storage: NSTextStorage
    private let container: NSTextContainer
    private let frame: NSRect

    init(_ spans: [ParsedBlock.Span], block: Block, width: CGFloat, size: CGFloat, highlightLanguage: String? = nil) {
        style = BlockTextStyle(block: block, width: width, size: size)
        hasLinks = spans.contains { $0.link != nil }
        let content = TextRuns.styled(spans, font: style.font, color: style.color)
        storage = NSTextStorage(attributedString: content)
        if let language = highlightLanguage, block.kind == .code,
           !block.isContinuation, !block.continues, block.graphic == nil,
           let runs = CodeHighlighting.highlight(storage.string, language: language) {
            for run in runs {
                let color: NSColor
                switch run.role {
                case .keyword: color = .systemPurple
                case .string: color = .systemRed
                case .comment: color = .secondaryLabelColor
                case .number: color = .systemBlue
                }
                storage.addAttribute(.foregroundColor, value: color, range: run.range)
            }
        }
        let layout = NSLayoutManager()
        layout.backgroundLayoutEnabled = false
        let inner = style.innerWidth
        container = NSTextContainer(size: NSSize(width: inner, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let height = max(ceil(layout.usedRect(for: container).height), ceil(style.font.pointSize * 1.3))
        frame = NSRect(x: 0, y: 0, width: inner, height: height)
    }

    @MainActor func detachView() -> ReaderTextView? {
        guard !hasLinks, let text = container.textView as? ReaderTextView, text.canRecycle else { return nil }
        text.delegate = nil
        text.removeFromSuperview()
        // Detach via the container. replaceTextContainer would instead carry
        // the old layout manager and storage over to the next fragment.
        container.textView = nil
        guard text.textContainer == nil, container.textView == nil else { return nil }
        return text
    }

    @MainActor func makeView(delegate: NSTextViewDelegate, reusing takeView: (() -> ReaderTextView?)? = nil) -> NSTextView {
        precondition(container.textView == nil)
        let text: ReaderTextView
        if !hasLinks, let reused = takeView?(), reused.textContainer == nil {
            container.textView = reused
            guard container.textView === reused, reused.textContainer === container,
                  reused.textStorage === storage else {
                container.textView = nil
                return makeView(delegate: delegate)
            }
            text = reused
            text.frame = frame
            text.setSelectedRange(NSRange(location: 0, length: 0))
        } else {
            text = ReaderTextView(frame: frame, textContainer: container)
        }
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.isVerticallyResizable = false
        text.isHorizontallyResizable = false
        text.delegate = delegate
        if hasLinks {
            text.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        }
        text.textContainerInset = .zero
        return text
    }
}

/// One bounded request. Never pass the reader or its live text views to a worker.
struct BlockPreparation: Sendable {
    let index: Int
    let block: Block
    let cached: ParsedBlock?
    let width: CGFloat
    let size: CGFloat
    let widths: [CGFloat]?
    let graphic: GraphicResult?
    let nativeLease: NativeImageLease?
    let highlightLanguage: String?

    init(index: Int, block: Block, cached: ParsedBlock?, width: CGFloat, size: CGFloat,
         widths: [CGFloat]?, graphic: GraphicResult?, highlightLanguage: String? = nil) {
        self.index = index
        self.block = block
        self.cached = cached
        self.width = width
        self.size = size
        self.widths = widths
        // Count pending handoffs as live users, too. If several windows have
        // exhausted the live allowance, prepare selectable text on the worker.
        switch graphic {
        case .display, .inline:
            nativeLease = graphic.flatMap(GraphicCache.pinNative)
            self.graphic = nativeLease == nil ? .source : graphic
        default:
            nativeLease = nil
            self.graphic = graphic
        }
        self.highlightLanguage = highlightLanguage
    }

    struct Output: Sendable {
        let request: BlockPreparation
        let parsed: ParsedBlock
        var table: PreparedTable?
        var textLayout: PreparedText?
    }

    func prepare(source: MarkdownSource, definitions: [String: String]) -> Output {
        let parsed = cached ?? ParsedBlock(block, source: source, references: definitions)
        var result = Output(request: self, parsed: parsed)
        if !parsed.tableRows.isEmpty {
            result.table = PreparedTable.prepare(parsed, width: width, size: size, widths: widths,
                                                 usesEqualDefaults: block.isContinuation || block.continues,
                                                 isContinuation: block.isContinuation)
            if result.table == nil {
                var fallback = parsed
                fallback.tableRows = []
                fallback.hasInlineMath = false
                fallback.spans = [.init(text: source.text(block))]
                let text = PreparedText(fallback.spans, block: block, width: width, size: size)
                return Output(request: self, parsed: fallback, textLayout: text)
            }
        } else if block.kind != .rule {
            // Alt text remains selectable until a valid file has been decoded.
            if case .local = graphic { return result }
            if block.graphic != nil {
                guard case .source = graphic else { return result }
            }
            if case .inline(let images) = graphic, !images.isEmpty { return result }
            result.textLayout = PreparedText(parsed.displaySpans, block: block, width: width, size: size,
                                             highlightLanguage: highlightLanguage)
        }
        return result
    }
}
