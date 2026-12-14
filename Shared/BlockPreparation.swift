import AppKit

/// TextKit 1 permits worker layout on a completely detached, single-owner
/// stack. No view is attached until the worker returns; after that only the
/// main actor can access it. The view owner also retains the text storage.
final class PreparedCode: @unchecked Sendable {
    private let storage: NSTextStorage
    private let container: NSTextContainer
    private let frame: NSRect

    init(_ text: String, width: CGFloat, size: CGFloat) {
        let font = NSFont.monospacedSystemFont(ofSize: size * 0.85, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = round(font.pointSize * 0.26)
        style.paragraphSpacing = 3
        storage = NSTextStorage(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor,
                                                          .paragraphStyle: style])
        let layout = NSLayoutManager()
        layout.backgroundLayoutEnabled = false
        let inner = max(24, width - 32)
        container = NSTextContainer(size: NSSize(width: inner, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let height = max(ceil(layout.usedRect(for: container).height), ceil(font.pointSize * 1.3))
        frame = NSRect(x: 0, y: 0, width: inner, height: height)
    }

    @MainActor func makeView() -> NSTextView {
        precondition(container.textView == nil)
        let text = NSTextView(frame: frame, textContainer: container)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.isVerticallyResizable = false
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

    struct Output: Sendable {
        let request: BlockPreparation
        let parsed: ParsedBlock
        var table: PreparedTable?
        var code: PreparedCode?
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
                fallback.spans = [.init(text: source.text(block))]
                return Output(request: self, parsed: fallback)
            }
        } else if block.kind == .code {
            if block.graphic != nil {
                guard case .source = graphic else { return result }
            }
            result.code = PreparedCode(parsed.spans.first?.text ?? "", width: width, size: size)
        }
        return result
    }
}
