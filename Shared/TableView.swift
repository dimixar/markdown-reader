import AppKit

/// Ordinary tables scroll directly with the page. Only overflowing tables
/// need a nested horizontal scroll view.
final class TableView: NSView {
    var onResize: (([CGFloat]?) -> Void)?
    var onToggleResizing: ((Bool) -> Void)?
    var onInteractionEnded: (() -> Void)?
    private let grid: TableGrid
    private let scroll: TableScrollView?
    var resizingEnabled: Bool {
        get { grid.resizingEnabled }
        set { grid.resizingEnabled = newValue }
    }

    // Internal, read-only geometry is also useful to layout/interaction tests.
    var columnWidths: [CGFloat] { grid.columnWidths }
    var widthFractions: [CGFloat] { grid.widthFractions }
    var rowHeights: [CGFloat] { grid.rowHeights }
    var minimumColumnWidth: CGFloat { grid.minimumColumnWidth }
    var hasActiveInteraction: Bool { grid.hasActiveInteraction }
    var renderedEquationCount: Int { grid.renderedEquationCount }

    /// Called only on main after the reader has checked the entire table's
    /// interaction state and the graphic result's current generation.
    @discardableResult
    func applyInlineMath(_ images: [String: RenderedGraphic]) -> Bool {
        guard grid.applyInlineMath(images) else { return false }
        updateHeight()
        return true
    }

    func cellFrame(row: Int, column: Int) -> NSRect { grid.cellFrame(row: row, column: column) }
    override var isFlipped: Bool { true }

    init(parsed: ParsedBlock, width: CGFloat, size: CGFloat, delegate: NSTextViewDelegate,
         widths: [CGFloat]? = nil, usesEqualDefaults: Bool = false, isContinuation: Bool = false,
         prepared: PreparedTable? = nil) {
        grid = TableGrid(parsed: parsed, width: width, size: size, delegate: delegate,
                         widths: widths, usesEqualDefaults: usesEqualDefaults, isContinuation: isContinuation,
                         prepared: prepared)
        // Resizing transfers space between columns, never changing total width.
        scroll = grid.frame.width > width + 0.5 ? TableScrollView() : nil
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: grid.frame.height))
        if let scroll {
            scroll.borderType = .noBorder
            scroll.drawsBackground = false
            scroll.horizontalScrollElasticity = .none
            scroll.verticalScrollElasticity = .none
            scroll.scrollerStyle = .legacy
            scroll.hasHorizontalScroller = true
            scroll.documentView = grid
            addSubview(scroll)
            updateHeight()
        } else {
            addSubview(grid)
        }
        grid.onInteractionEnded = { [weak self] in self?.onInteractionEnded?() }
        grid.onToggleResizing = { [weak self] enabled in self?.onToggleResizing?(enabled) }
        grid.onResize = { [weak self] fractions in
            guard let self else { return }
            self.updateHeight()
            self.onResize?(fractions)
        }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    /// Fractions, not pixels. Invalid values fall back to the same defaults as nil.
    /// Programmatic synchronization must never feed back into the reader callback.
    func setTableWidths(_ widths: [CGFloat]?) {
        grid.setTableWidths(widths)
        updateHeight()
    }

    private func updateHeight() {
        let strip = scroll == nil ? 0 : NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        setFrameSize(NSSize(width: frame.width, height: grid.frame.height + strip))
        scroll?.frame = bounds
        scroll?.tile()
    }
}

private final class TableScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let vertical = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            && !event.modifierFlags.contains(.shift)
        if vertical || !hasHorizontalScroller {
            var ancestor = superview
            while let view = ancestor {
                if let outer = view as? NSScrollView {
                    outer.scrollWheel(with: event)
                    return
                }
                ancestor = view.superview
            }
        }
        super.scrollWheel(with: event)
    }
}

/// A bounded, view-free table layout. Measurements are immutable; the TextKit
/// stacks have a separate, locked, one-shot handoff to the main thread. Copying
/// this value does not permit a second view to adopt the same stacks.
struct PreparedTable: Sendable {
    fileprivate let input: TablePreparationInput
    fileprivate let geometry: TableGeometry
    fileprivate let defaultFractions: [CGFloat]
    fileprivate let minimumColumnWidth: CGFloat
    fileprivate let minimumTextHeight: CGFloat
    fileprivate let handoff: TableLayoutHandoff

    var columnWidths: [CGFloat] { geometry.columnWidths }
    var rowHeights: [CGFloat] { geometry.rowHeights }
    /// Grid height only; an overflowing TableView adds its native scroller strip.
    var height: CGFloat { geometry.size.height }

    /// Run synchronously on one worker. No view is created or accessed here.
    /// A nil result means the caller should display source rather than build an
    /// unbounded grid. These limits apply before allocating padded cell arrays.
    static func prepare(_ parsed: ParsedBlock, width: CGFloat, size: CGFloat,
                        widths: [CGFloat]?, usesEqualDefaults: Bool,
                        isContinuation: Bool) -> PreparedTable? {
        let count = TableLayout.columnCount(parsed)
        guard width.isFinite, width > 0, width <= 32_768,
              size.isFinite, size > 0, size <= 256,
              count <= 128, !parsed.tableRows.isEmpty,
              parsed.tableRows.count <= 4096 / count else { return nil }
        var characters = 0
        var runs = 0
        for row in parsed.tableRows {
            for spans in row {
                for span in spans {
                    runs += 1
                    guard runs <= 16_384 else { return nil }
                    // Stop scanning oversized strings as soon as the remaining
                    // budget is exceeded, rather than counting their entire tail.
                    characters += span.text.utf16.prefix(262_144 - characters + 1).count
                    guard characters <= 262_144 else { return nil }
                }
            }
        }
        return autoreleasepool {
            build(parsed, width: width, size: size, widths: widths,
                  usesEqualDefaults: usesEqualDefaults, isContinuation: isContinuation)
        }
    }

    // Also used by the legacy synchronous initializer, keeping sizing, styling,
    // padding and TextKit behavior identical for prepared and unprepared views.
    fileprivate static func build(_ parsed: ParsedBlock, width: CGFloat, size: CGFloat,
                                  widths: [CGFloat]?, usesEqualDefaults: Bool,
                                  isContinuation: Bool) -> PreparedTable {
        let input = TablePreparationInput(parsed: parsed, width: width, size: size, widths: widths,
                                          usesEqualDefaults: usesEqualDefaults, isContinuation: isContinuation)
        let font = NSFont.systemFont(ofSize: size * 0.9)
        let minimumHeight = ceil(font.pointSize * 1.3)
        let minimumWidth = max(72, ceil(font.pointSize * 4 + 24))
        let count = TableLayout.columnCount(parsed)
        let hasButton = !isContinuation && count > 1
        var preferred = Array(repeating: minimumWidth, count: count)
        var text: [[TableTextLayout]] = []
        for (index, row) in parsed.tableRows.enumerated() {
            var cells: [TableTextLayout] = []
            for column in 0..<count {
                let alignment: NSTextAlignment
                switch parsed.tableAlignments.indices.contains(column) ? parsed.tableAlignments[column] : .left {
                case .left: alignment = .left
                case .center: alignment = .center
                case .right: alignment = .right
                @unknown default: alignment = .left
                }
                let spans = row.indices.contains(column) ? row[column] : []
                let string = TextRuns.styled(spans, font: font, alignment: alignment, paragraphSpacing: 0)
                cells.append(TableTextLayout(string))
                if !usesEqualDefaults {
                    let extra = index == 0 && column == count - 1 && hasButton ? TableLayout.buttonSpace : 0
                    preferred[column] = max(preferred[column], min(480, ceil(string.size().width) + 24 + extra))
                }
            }
            text.append(cells)
        }
        let sum = preferred.reduce(0, +)
        let defaults = preferred.map { $0 / sum }
        let resolved = TableLayout.widths(widths, defaults: defaults, viewportWidth: max(1, width),
                                          minimumWidth: minimumWidth)
        for row in text.indices {
            for column in resolved.indices {
                text[row][column].measure(width: TableLayout.contentWidth(resolved[column], row: row,
                                                                         column: column, count: count, hasButton: hasButton),
                                          minimumHeight: minimumHeight)
            }
        }
        let geometry = TableLayout.position(sizes: text.map { $0.map(\.size) }, widths: resolved,
                                            minimumHeight: minimumHeight)
        return PreparedTable(input: input, geometry: geometry, defaultFractions: defaults,
                             minimumColumnWidth: minimumWidth, minimumTextHeight: minimumHeight,
                             handoff: TableLayoutHandoff(text))
    }

    @MainActor
    fileprivate func take(_ parsed: ParsedBlock, width: CGFloat, size: CGFloat, widths: [CGFloat]?,
                          usesEqualDefaults: Bool, isContinuation: Bool) -> [[TableTextLayout]]? {
        guard input.matches(parsed, width: width, size: size, widths: widths,
                            usesEqualDefaults: usesEqualDefaults, isContinuation: isContinuation) else { return nil }
        return handoff.take()
    }
}

private struct TablePreparationInput: Sendable {
    let parsed: ParsedBlock
    let width: CGFloat
    let size: CGFloat
    let widths: [CGFloat]?
    let usesEqualDefaults: Bool
    let isContinuation: Bool

    func matches(_ other: ParsedBlock, width: CGFloat, size: CGFloat, widths: [CGFloat]?,
                 usesEqualDefaults: Bool, isContinuation: Bool) -> Bool {
        guard self.width == width, self.size == size, self.widths == widths,
              self.usesEqualDefaults == usesEqualDefaults, self.isContinuation == isContinuation,
              parsed.tableAlignments == other.tableAlignments,
              parsed.tableRows.count == other.tableRows.count else { return false }
        for (left, right) in zip(parsed.tableRows, other.tableRows) {
            guard left.count == right.count else { return false }
            for (a, b) in zip(left, right) {
                guard a.count == b.count else { return false }
                for (x, y) in zip(a, b) {
                    guard x.text == y.text, x.style == y.style, x.link == y.link,
                          x.isTableHeader == y.isTableHeader else { return false }
                }
            }
        }
        return true
    }
}

/// Apple's Text System threading rules permit a detached text network on one
/// thread at a time, with automatic background layout disabled and no text view.
/// The producer finishes all layout before publication. This lock takes the only
/// reference out exactly once, on main; the producer never touches it again.
/// No TextKit object itself is declared Sendable.
private final class TableLayoutHandoff: @unchecked Sendable {
    private let lock = NSLock()
    private var text: [[TableTextLayout]]?

    init(_ text: [[TableTextLayout]]) { self.text = text }

    @MainActor
    func take() -> [[TableTextLayout]]? {
        lock.lock()
        defer { lock.unlock() }
        let result = text
        text = nil
        return result
    }
}

private struct TableGeometry: Sendable {
    let columnWidths: [CGFloat]
    let rowHeights: [CGFloat]
    let frames: [[NSRect]]
    let size: NSSize
}

/// Shared, view-independent styling and geometry for initial preparation and
/// subsequent main-thread column resizing. Never calls NSFontManager or BlockView.
private enum TableLayout {
    static let buttonSpace: CGFloat = 26
    static let horizontalPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 9

    static func columnCount(_ parsed: ParsedBlock) -> Int {
        max(1, max(parsed.columns, parsed.tableRows.map(\.count).max() ?? 0))
    }

    static func widths(_ fractions: [CGFloat]?, defaults: [CGFloat], viewportWidth: CGFloat,
                       minimumWidth: CGFloat) -> [CGFloat] {
        let count = defaults.count
        let normalized = normalized(fractions, count: count) ?? defaults
        let total = max(viewportWidth, minimumWidth * CGFloat(count))
        var widths = Array(repeating: CGFloat(0), count: count)
        var remaining = Array(0..<count)
        var available = total
        // Freeze undersized columns, then redistribute only the remaining space.
        while !remaining.isEmpty {
            let weight = remaining.reduce(CGFloat(0)) { $0 + normalized[$1] }
            let small = remaining.filter {
                let share = weight > 0 ? normalized[$0] / weight : 1 / CGFloat(remaining.count)
                return available * share < minimumWidth
            }
            if small.isEmpty {
                for column in remaining {
                    let share = weight > 0 ? normalized[column] / weight : 1 / CGFloat(remaining.count)
                    widths[column] = available * share
                }
                break
            }
            for column in small {
                widths[column] = minimumWidth
                available -= minimumWidth
            }
            remaining.removeAll { small.contains($0) }
        }
        return widths
    }

    private static func normalized(_ values: [CGFloat]?, count: Int) -> [CGFloat]? {
        guard let values, values.count == count,
              values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        let total = values.reduce(0, +)
        guard total.isFinite, total > 0 else { return nil }
        return values.map { $0 / total }
    }

    static func contentWidth(_ width: CGFloat, row: Int, column: Int, count: Int, hasButton: Bool) -> CGFloat {
        let extra = row == 0 && column == count - 1 && hasButton ? buttonSpace : 0
        // Native text views snap to integral sizes: selection must not rewrap.
        return max(1, floor(width - horizontalPadding * 2 - extra))
    }

    static func position(sizes: [[NSSize]], widths: [CGFloat], minimumHeight: CGFloat) -> TableGeometry {
        let heights = sizes.map { ($0.map(\.height).max() ?? minimumHeight) + verticalPadding * 2 }
        var frames: [[NSRect]] = []
        var y: CGFloat = 0
        for row in sizes.indices {
            var x: CGFloat = 0
            var rowFrames: [NSRect] = []
            for column in widths.indices {
                rowFrames.append(NSRect(origin: NSPoint(x: x.rounded() + horizontalPadding, y: y + verticalPadding),
                                        size: sizes[row][column]))
                x += widths[column]
            }
            frames.append(rowFrames)
            y += heights[row]
        }
        return TableGeometry(columnWidths: widths, rowHeights: heights, frames: frames,
                             size: NSSize(width: widths.reduce(0, +), height: y))
    }
}

/// Detached TextKit 1 network. Owned first by one preparation invocation, then
/// exclusively by main after the one-time handoff. No view exists while preparing.
private final class TableTextLayout {
    let storage: NSTextStorage
    let layout = NSLayoutManager()
    let container = NSTextContainer(size: .zero)
    private(set) var size = NSSize.zero

    init(_ string: NSAttributedString) {
        storage = NSTextStorage(attributedString: string)
        layout.backgroundLayoutEnabled = false
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
    }

    func measure(width: CGFloat, minimumHeight: CGFloat) {
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        size = NSSize(width: width, height: max(minimumHeight, ceil(layout.usedRect(for: container).height)))
    }
}

/// Main-only drawing/interaction wrapper. Clicking adopts the premeasured network
/// in a native selectable NSTextView, rather than installing a second text stack.
@MainActor
private final class TableCell {
    private let text: TableTextLayout
    var storage: NSTextStorage { text.storage }
    var layout: NSLayoutManager { text.layout }
    var container: NSTextContainer { text.container }
    var frame: NSRect
    var accessibilityElement: NSAccessibilityElement?

    init(_ text: TableTextLayout, frame: NSRect) {
        self.text = text
        self.frame = frame
    }

    func measure(width: CGFloat, minimumHeight: CGFloat) {
        text.measure(width: width, minimumHeight: minimumHeight)
        frame.size = text.size
    }

    func draw() {
        guard container.textView == nil else { return }
        let range = layout.glyphRange(for: container)
        layout.drawBackground(forGlyphRange: range, at: frame.origin)
        layout.drawGlyphs(forGlyphRange: range, at: frame.origin)
    }
}

/// Notify the reader after focus actually leaves a cell. A zero-length
/// selection alone is not sufficient: replacing a focused editor is unsafe.
private final class TableCellTextView: NSTextView {
    var onInteractionEnded: (() -> Void)?

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { DispatchQueue.main.async { [weak self] in self?.onInteractionEnded?() } }
        return result
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        onInteractionEnded?()
    }

    override func setSelectedRange(_ charRange: NSRange) {
        super.setSelectedRange(charRange)
        if charRange.length == 0 { DispatchQueue.main.async { [weak self] in self?.onInteractionEnded?() } }
    }
}

private final class TableGrid: NSView, NSViewToolTipOwner {
    private weak var delegate: NSTextViewDelegate?
    private let resizeButton: NSButton?
    private let buttonSpace = TableLayout.buttonSpace
    var onToggleResizing: ((Bool) -> Void)?
    var onInteractionEnded: (() -> Void)?
    private let mathRows: [[[ParsedBlock.Span]]]?
    private let mathAlignments: [PresentationIntent.TableColumn.Alignment]
    private let mathFont: NSFont?
    private var inlineImages: [String: RenderedGraphic] = [:]
    var hasActiveInteraction: Bool {
        if drag != nil { return true }
        return cells.lazy.joined().contains { cell in
            guard let text = cell.container.textView else { return false }
            return text.selectedRange().length > 0 || text.window?.firstResponder === text
        }
    }
    var renderedEquationCount: Int {
        var count = 0
        for cell in cells.joined() {
            cell.storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: cell.storage.length)) { value, _, _ in
                if let equation = value as? EquationAttachment, equation.image != nil { count += 1 }
            }
        }
        return count
    }
    var resizingEnabled = false {
        didSet {
            guard oldValue != resizingEnabled else { return }
            drag = nil
            resizeButton?.state = resizingEnabled ? .on : .off
            resizeButton?.contentTintColor = resizingEnabled ? .controlAccentColor : .secondaryLabelColor
            resizeButton?.toolTip = resizingEnabled ? "Finish resizing columns" : "Resize columns"
            updateDividers()
            needsDisplay = true
        }
    }

    var onResize: (([CGFloat]?) -> Void)?
    private(set) var columnWidths: [CGFloat] = []
    private(set) var rowHeights: [CGFloat] = []
    var widthFractions: [CGFloat] { columnWidths.map { $0 / frame.width } }
    let minimumColumnWidth: CGFloat
    private let viewportWidth: CGFloat
    private let defaultFractions: [CGFloat]
    private let minimumTextHeight: CGFloat
    private let resizeHitWidth: CGFloat = 12
    private var cells: [[TableCell]] = []
    func cellFrame(row: Int, column: Int) -> NSRect { cells[row][column].frame }
    private let hasHeader: Bool
    private var boundaries: [CGFloat] = []
    private struct Drag {
        let column: Int
        let startX: CGFloat
        let initial: [CGFloat]
    }
    private var drag: Drag?
    override var isFlipped: Bool { true }

    init(parsed: ParsedBlock, width: CGFloat, size: CGFloat, delegate: NSTextViewDelegate,
         widths: [CGFloat]?, usesEqualDefaults: Bool, isContinuation: Bool, prepared: PreparedTable?) {
        self.delegate = delegate
        let columns = TableLayout.columnCount(parsed)
        let small = parsed.hasInlineMath && parsed.tableRows.count <= 32 / columns
        let formulaCount = small ? parsed.tableRows.lazy.flatMap { $0 }.lazy.flatMap { $0 }.filter { $0.math != nil }.count : 0
        let eligible = small && formulaCount > 0 && formulaCount <= 8
        mathRows = eligible ? parsed.tableRows : nil
        mathAlignments = eligible ? parsed.tableAlignments : []
        mathFont = eligible ? .systemFont(ofSize: size * 0.9) : nil
        let ready: PreparedTable
        let text: [[TableTextLayout]]
        if let prepared, let adopted = prepared.take(parsed, width: width, size: size, widths: widths,
                                                     usesEqualDefaults: usesEqualDefaults, isContinuation: isContinuation) {
            ready = prepared
            text = adopted
        } else {
            // Standalone test grids may omit worker preparation. A failed
            // handoff from the reader would put the entire grid on main.
            assert(prepared == nil, "Mismatched or already consumed table handoff")
            ready = PreparedTable.build(parsed, width: width, size: size, widths: widths,
                                        usesEqualDefaults: usesEqualDefaults, isContinuation: isContinuation)
            text = ready.handoff.take()!
        }
        minimumTextHeight = ready.minimumTextHeight
        minimumColumnWidth = ready.minimumColumnWidth
        viewportWidth = max(1, width)
        defaultFractions = ready.defaultFractions
        hasHeader = !isContinuation
        resizeButton = hasHeader && defaultFractions.count > 1 ? NSButton() : nil
        cells = text.enumerated().map { row, values in
            values.enumerated().map { column, value in TableCell(value, frame: ready.geometry.frames[row][column]) }
        }
        super.init(frame: .zero)
        if let button = resizeButton {
            button.setButtonType(.toggle)
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: "arrow.left.and.right", accessibilityDescription: nil)
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = "Resize columns"
            button.setAccessibilityLabel("Resize columns")
            button.target = self
            button.action = #selector(toggleResizing)
            addSubview(button)
        }
        applyGeometry(ready.geometry)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    func setTableWidths(_ fractions: [CGFloat]?) {
        applyWidths(TableLayout.widths(fractions, defaults: defaultFractions, viewportWidth: viewportWidth,
                                      minimumWidth: minimumColumnWidth))
    }

    /// Adopted TextKit networks belong exclusively to main. Change only math
    /// cells, then publish the complete updated geometry in one synchronous turn.
    func applyInlineMath(_ images: [String: RenderedGraphic]) -> Bool {
        guard !hasActiveInteraction, let rows = mathRows, let font = mathFont else { return false }
        inlineImages = images
        for row in cells.indices {
            for column in cells[row].indices {
                guard rows.indices.contains(row), rows[row].indices.contains(column) else { continue }
                let spans = rows[row][column]
                guard spans.contains(where: { $0.math != nil }) else { continue }
                let alignment: NSTextAlignment
                switch mathAlignments.indices.contains(column) ? mathAlignments[column] : .left {
                case .left: alignment = .left
                case .center: alignment = .center
                case .right: alignment = .right
                @unknown default: alignment = .left
                }
                let cell = cells[row][column]
                let content = TextRuns.styled(spans, font: font, alignment: alignment, paragraphSpacing: 0) { tex in
                    guard let image = images[tex] else { return nil }
                    return EquationAttachment(graphic: image, font: font, width: cell.frame.width)
                }
                cell.storage.beginEditing()
                cell.storage.setAttributedString(content)
                cell.storage.endEditing()
                cell.accessibilityElement?.setAccessibilityValue(spans.map(\.text).joined())
                cell.measure(width: cell.frame.width, minimumHeight: minimumTextHeight)
            }
        }
        applyGeometry(TableLayout.position(sizes: cells.map { $0.map { $0.frame.size } }, widths: columnWidths,
                                           minimumHeight: minimumTextHeight))
        return true
    }

    /// Keep a rendered equation inside its cell after interactive resizing,
    /// without replacing storage or disturbing native text selections.
    private func resizeAttachments(in cell: TableCell, width: CGFloat) {
        guard let font = mathFont, !inlineImages.isEmpty else { return }
        let range = NSRange(location: 0, length: cell.storage.length)
        cell.storage.enumerateAttribute(.attachment, in: range) { value, range, _ in
            guard let attachment = value as? EquationAttachment else { return }
            let resized = EquationAttachment(graphic: attachment.graphic, font: font, width: width)
            attachment.image = resized.image
            attachment.bounds = resized.bounds
            cell.layout.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
            cell.layout.invalidateDisplay(forCharacterRange: range)
        }
    }

    private func applyWidths(_ widths: [CGFloat]) {
        let changed = widths.indices.filter { column in
            !columnWidths.indices.contains(column) || abs(widths[column] - columnWidths[column]) > 0.01
        }
        guard !changed.isEmpty else { return }
        for row in cells.indices {
            for column in changed {
                let contentWidth = TableLayout.contentWidth(widths[column], row: row, column: column,
                                                            count: widths.count, hasButton: resizeButton != nil)
                resizeAttachments(in: cells[row][column], width: contentWidth)
                cells[row][column].measure(width: contentWidth, minimumHeight: minimumTextHeight)
            }
        }
        applyGeometry(TableLayout.position(sizes: cells.map { $0.map { $0.frame.size } }, widths: widths,
                                            minimumHeight: minimumTextHeight))
    }

    private func applyGeometry(_ geometry: TableGeometry) {
        columnWidths = geometry.columnWidths
        rowHeights = geometry.rowHeights
        for row in cells.indices {
            for column in columnWidths.indices {
                let cell = cells[row][column]
                cell.frame = geometry.frames[row][column]
                cell.container.textView?.frame = cell.frame
                cell.accessibilityElement?.setAccessibilityFrameInParentSpace(cell.frame)
            }
        }
        boundaries = []
        var x: CGFloat = 0
        for width in columnWidths.dropLast() { x += width; boundaries.append(x) }
        setFrameSize(geometry.size)
        resizeButton?.frame = NSRect(x: bounds.width - buttonSpace - 5, y: ((rowHeights.first ?? 36) - buttonSpace) / 2,
                                     width: buttonSpace, height: buttonSpace)
        if resizingEnabled { updateDividers() }
        needsDisplay = true
    }

    @objc private func toggleResizing() {
        resizingEnabled.toggle()
        onToggleResizing?(resizingEnabled)
    }

    private func updateDividers() {
        removeAllToolTips()
        if resizingEnabled {
            for column in boundaries.indices {
                addToolTip(boundsForDivider(column), owner: self, userData: nil)
            }
        }
        window?.invalidateCursorRects(for: self)
    }

    private func boundary(at point: NSPoint) -> Int? {
        guard resizingEnabled, bounds.contains(point) else { return nil }
        return boundaries.indices.first { abs(boundaries[$0] - point.x) <= resizeHitWidth / 2 }
    }

    private func boundsForDivider(_ column: Int) -> NSRect {
        NSRect(x: boundaries[column] - resizeHitWidth / 2, y: 0, width: resizeHitWidth, height: bounds.height)
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        "Drag to resize columns. Double-click to reset column widths."
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let visible = visibleRect
        for row in cells {
            for cell in row where cell.container.textView == nil && cell.frame.intersects(visible) {
                addCursorRect(cell.frame, cursor: .iBeam)
                cell.storage.enumerateAttribute(.link, in: NSRange(location: 0, length: cell.storage.length)) { link, range, _ in
                    guard link != nil else { return }
                    let glyphs = cell.layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                    cell.layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: cell.container) { rect, _ in
                        self.addCursorRect(rect.offsetBy(dx: cell.frame.minX, dy: cell.frame.minY), cursor: .pointingHand)
                    }
                }
            }
        }
        if resizingEnabled {
            for column in boundaries.indices { addCursorRect(boundsForDivider(column), cursor: .resizeLeftRight) }
        }
    }

    override func accessibilityChildren() -> [Any]? {
        var children: [Any] = []
        for (rowIndex, row) in cells.enumerated() {
            for (column, cell) in row.enumerated() {
                if let text = cell.container.textView {
                    children.append(text)
                } else {
                    if cell.accessibilityElement == nil {
                        let element = NSAccessibilityElement()
                        element.setAccessibilityRole(.staticText)
                        let spans = mathRows.flatMap { $0.indices.contains(rowIndex) && $0[rowIndex].indices.contains(column) ? $0[rowIndex][column] : nil }
                        element.setAccessibilityValue(spans?.map(\.text).joined() ?? cell.storage.string)
                        element.setAccessibilityParent(self)
                        element.setAccessibilityFrameInParentSpace(cell.frame)
                        cell.accessibilityElement = element
                    }
                    if let element = cell.accessibilityElement { children.append(element) }
                }
            }
        }
        if let resizeButton { children.append(resizeButton) }
        return children
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let column = boundary(at: point) else {
            guard let cell = cells.lazy.joined().first(where: { $0.frame.contains(point) }) else { return }
            let text = TableCellTextView(frame: cell.frame, textContainer: cell.container)
            text.onInteractionEnded = { [weak self] in self?.onInteractionEnded?() }
            text.isEditable = false
            text.isSelectable = true
            text.drawsBackground = false
            text.isVerticallyResizable = false
            text.textContainerInset = .zero
            text.delegate = delegate
            text.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
            addSubview(text)
            setNeedsDisplay(cell.frame)
            window?.makeFirstResponder(text)
            text.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            setTableWidths(nil)
            onResize?(nil)
            return
        }
        drag = Drag(column: column, startX: point.x, initial: columnWidths)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let column = drag.column
        let delta = convert(event.locationInWindow, from: nil).x - drag.startX
        var widths = drag.initial
        let pairWidth = widths[column] + widths[column + 1]
        widths[column] = min(pairWidth - minimumColumnWidth, max(minimumColumnWidth, widths[column] + delta))
        widths[column + 1] = pairWidth - widths[column]
        guard widths != columnWidths else { return }
        applyWidths(widths)
        onResize?(widthFractions)
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = drag != nil
        drag = nil
        needsDisplay = true
        if wasDragging { onInteractionEnded?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.025).setFill()
        bounds.fill()
        var y: CGFloat = 0
        for row in rowHeights.indices {
            let rect = NSRect(x: 0, y: y, width: bounds.width, height: rowHeights[row])
            if row == 0, hasHeader, rect.intersects(dirtyRect) {
                NSColor.labelColor.withAlphaComponent(0.045).setFill()
                rect.fill()
            }
            for cell in cells[row] where cell.frame.intersects(dirtyRect) { cell.draw() }
            y += rowHeights[row]
            if y >= dirtyRect.minY && y <= dirtyRect.maxY {
                NSColor.separatorColor.withAlphaComponent(0.5).setFill()
                NSRect(x: 0, y: y - 0.5, width: bounds.width, height: 0.5).fill()
            }
        }
        for (index, x) in boundaries.enumerated() {
            let active = drag?.column == index
            (resizingEnabled ? NSColor.controlAccentColor.withAlphaComponent(active ? 1 : 0.5) : NSColor.separatorColor).setFill()
            NSRect(x: x - 0.5, y: 0, width: 1, height: bounds.height).fill()
            guard resizingEnabled else { continue }
            NSColor.controlAccentColor.setFill()
            let gripY = min(22, (rowHeights.first ?? 36) / 2)
            for offset in [-3.0, 0, 3.0] {
                NSBezierPath(ovalIn: NSRect(x: x - 1.5, y: gripY + offset - 1,
                                           width: 3, height: 2)).fill()
            }
        }
    }
}
