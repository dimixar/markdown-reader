import AppKit

private final class Page: NSView {
    override var isFlipped: Bool { true }
}

/// The two hosts share everything up to following an external link. Quick Look
/// never needs to open the containing application or call NSWorkspace.
@MainActor
final class ReaderView: NSView, NSTextViewDelegate {
    var onOpenLink: ((URL) -> Void)?
    private let scroll = NSScrollView()
    private let page = Page()
    private let margin: CGFloat = 32
    private var fontSize: CGFloat = 17
    private var columnWidth: CGFloat { max(64, min(scroll.contentSize.width - 48, 740)) }
    private var lastWidth: CGFloat = 0
    private var lastTableWidth: CGFloat = 0
    private var tableWidth: CGFloat { tablesUseFullWidth ? max(64, scroll.contentSize.width - 48) : columnWidth }
    var tablesUseFullWidth = false {
        didSet { viewportChanged() }
    }
    // Key by source offset, not view identity: a table can span several
    // fragments, and views disappear when scrolled out of the overscan area.
    private var tableWidths: [Int: [CGFloat]] = [:]
    private var resizingTable: Int? {
        didSet {
            for (i, view) in rendered {
                view.tableView?.resizingEnabled = resizingTable == blocks[i].tableHeader?.range.lowerBound
            }
        }
    }
    private var fileURL: URL?
    private var source: MarkdownSource?
    private var blocks: [Block] = []
    private var heights = BlockLayout()
    private var headings: [String: Int] = [:]
    private var references: [String: String] = [:]
    private var pendingAnchor: String?
    private var rendered: [Int: BlockView] = [:]
    private let graphics = GraphicPipeline()
    private var preview: GraphicPreview?
    private weak var previousResponder: NSResponder?
    private var dark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    private var lastDark = false
    private var parsed: [Int: ParsedBlock] = [:]
    private var opening: Task<(MarkdownSource, MarkdownScanner, [Block]), Error>?
    private var indexing: Task<Void, Never>?
    private var rendering: Task<Void, Never>?
    private var generation = 0
    private var isPositioning = false
    private var previousY: CGFloat = 0
    private var movement: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        scroll.backgroundColor = .textBackgroundColor
        scroll.hasVerticalScroller = true
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = page
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    func cancel() {
        generation += 1
        opening?.cancel()
        opening = nil
        movement = 0
        indexing?.cancel()
        indexing = nil
        rendering?.cancel()
        rendering = nil
        pendingAnchor = nil
        source = nil
        closePreview()
        resizingTable = nil
        blocks = []
        heights = BlockLayout()
        headings = [:]
        references = [:]
        tableWidths = [:]
        parsed = [:]
        clearViews()
    }

    func load(_ url: URL) async throws {
        cancel()
        let token = generation
        let opening = Task.detached(priority: .userInitiated) {
            let data = try Data(contentsOf: url)
            try Task.checkCancellation()
            let source = MarkdownSource(data: data)
            var scanner = MarkdownScanner(source: source)
            var prefix: [Block] = []
            // Bound first paint independently of total file size. Only source
            // ranges are collected here; no inline parsing or text layout.
            while prefix.count < 96, let block = scanner.next() { prefix.append(block) }
            try Task.checkCancellation()
            return (source, scanner, prefix)
        }
        self.opening = opening
        defer { if token == generation { self.opening = nil } }
        let (source, scanner, prefix) = try await withTaskCancellationHandler {
            try await opening.value
        } onCancel: { opening.cancel() }
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        fileURL = url
        self.source = source
        lastWidth = columnWidth
        lastTableWidth = tableWidth
        lastDark = dark
        blocks = prefix
        headings = scanner.headings
        references = scanner.references
        heights = BlockLayout(blocks: prefix, width: columnWidth, fontSize: fontSize)
        position(scrollY: 0)
        if prefix.count == 96 {
            let width = columnWidth, size = fontSize
            indexing = Task.detached(priority: .utility) { [weak self] in
                var rest = scanner
                var all = prefix
                while let block = rest.next() { all.append(block) }
                guard !Task.isCancelled else { return }
                let layout = BlockLayout(blocks: all, width: width, fontSize: size)
                guard !Task.isCancelled else { return }
                await self?.finishIndex(all, layout: layout, headings: rest.headings,
                                        references: rest.references, generation: token)
            }
        }
        viewportChanged()
        // Quick Look should dismiss its spinner once the first viewport is ready,
        // without waiting for indexing the rest of the document.
        await rendering?.value
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
    }

    private func finishIndex(_ all: [Block], layout: consuming BlockLayout, headings: [String: Int],
                             references: [String: String], generation: Int) {
        guard generation == self.generation else { return }
        indexing = nil
        self.headings = headings
        blocks = all
        // The small prefix may already contain measurements. Preserve these so
        // the scrollbar grows without moving what the reader is looking at.
        var updated = consume layout
        for i in 0..<heights.count { updated.measure(i, height: heights.top(of: i + 1) - heights.top(of: i)) }
        heights = updated
        if self.references.count != references.count {
            self.references = references
            // Keep the old view on screen until the resolved text is ready.
            parsed = parsed.filter { !$0.value.mayUseReferences }
        }
        position(scrollY: scroll.contentView.bounds.minY)
        if let anchor = pendingAnchor { jump(to: anchor) }
        viewportChanged()
    }

    func jump(to fragment: String) {
        pendingAnchor = nil
        guard !fragment.isEmpty else { position(scrollY: 0); viewportChanged(); return }
        guard let offset = headings[fragment.lowercased()] else {
            if indexing != nil { pendingAnchor = fragment }
            return
        }
        var lo = 0, hi = blocks.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if blocks[mid].range.upperBound <= offset { lo = mid + 1 } else { hi = mid }
        }
        if lo < blocks.count {
            position(scrollY: heights.top(of: lo))
            viewportChanged()
        }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let storage = textView.textStorage, charIndex >= 0, charIndex < storage.length,
           let equation = storage.attribute(.attachment, at: charIndex, effectiveRange: nil) as? EquationAttachment {
            showPreview(equation.graphic)
            return true
        }
        guard let raw = (link as? URL)?.relativeString ?? link as? String,
              let url = URL(string: raw, relativeTo: fileURL)?.absoluteURL else { return true }
        if url.isFileURL, url.path == fileURL?.path, let fragment = url.fragment(percentEncoded: false) {
            jump(to: fragment)
        } else {
            onOpenLink?(url)
        }
        return true
    }

    private func showPreview(_ graphic: RenderedGraphic) {
        guard preview == nil else { return }
        let overlay = GraphicPreview(frame: bounds, graphic: graphic)
        overlay.autoresizingMask = [.width, .height]
        overlay.onClose = { [weak self] in self?.closePreview() }
        previousResponder = window?.firstResponder
        preview = overlay
        addSubview(overlay)
        scroll.setAccessibilityHidden(true)
        window?.makeFirstResponder(overlay)
    }

    private func closePreview() {
        guard let preview else { return }
        self.preview = nil
        preview.removeFromSuperview()
        scroll.setAccessibilityHidden(false)
        if let view = previousResponder as? NSView, view.window === window {
            window?.makeFirstResponder(view)
        } else {
            window?.makeFirstResponder(scroll)
        }
        previousResponder = nil
        viewportChanged()
    }

    func zoom(by steps: Int) {
        if let preview {
            let center = NSPoint(x: preview.viewport.midX, y: preview.viewport.midY)
            if steps == 0 { preview.fit() }
            else { preview.zoom(by: pow(1.2, CGFloat(steps)), anchoredAt: center) }
            return
        }
        fontSize = steps == 0 ? 17 : min(36, max(11, fontSize + CGFloat(steps)))
        clearViews()
        viewportChanged()
    }

    private func clearViews() {
        graphics.reset()
        for view in rendered.values { view.removeFromSuperview() }
        rendered.removeAll()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if dark != lastDark { closePreview(); viewportChanged() }
    }

    override func layout() {
        super.layout()
        viewportChanged()
    }

    @objc private func scrolled(_ notification: Notification) {
        guard !isPositioning else { return }
        let y = scroll.contentView.bounds.minY
        movement = y - previousY
        previousY = y
        viewportChanged()
    }

    private func viewportChanged() {
        guard !isPositioning, source != nil, rendering == nil, preview == nil else { return }
        let token = generation
        rendering = Task { [weak self] in
            guard let self else { return }
            await fillViewport()
            if generation == token { rendering = nil }
        }
    }

    private var demand: Range<Int> {
        let bounds = scroll.contentView.bounds
        return heights.demand(top: bounds.minY - margin, height: bounds.height, movement: movement)
    }

    /// Capture at commit time, never when work is dispatched. The structural
    /// index only appends, so an index identifies the same source range for
    /// this generation. If the top cuts through a placeholder being replaced,
    /// anchor the next stable, visible paragraph instead of the disappearing box.
    private func preservingPosition(replacing changed: Set<Int>, _ update: () -> Void) {
        let bounds = scroll.contentView.bounds
        let first = heights.index(at: bounds.minY - margin)
        var anchor = first
        if changed.contains(first), blocks[first].graphic != nil,
           bounds.minY > margin + heights.top(of: first) {
            var next = first + 1
            while next < blocks.count && margin + heights.top(of: next) < bounds.maxY {
                if !changed.contains(next), let view = rendered[next], !view.awaitingGraphic {
                    anchor = next
                    break
                }
                next += 1
            }
        }
        let offset = bounds.minY - heights.top(of: anchor)
        update()
        var y = heights.top(of: anchor) + offset
        if first == anchor, changed.contains(first), blocks[first].graphic != nil {
            // If there is no other visible content, don't scroll past the new graphic.
            y = min(y, margin + heights.top(of: first + 1) - 24)
        }
        position(scrollY: y)
    }

    private func fillViewport() async {
        guard let source else { return }
        while !Task.isCancelled && preview == nil {
            let textChanged = columnWidth != lastWidth
            let tablesChanged = tableWidth != lastTableWidth
            let appearanceChanged = lastDark != dark
            lastWidth = columnWidth
            lastTableWidth = tableWidth
            lastDark = dark
            if textChanged || appearanceChanged { graphics.reset() }
            let wanted = demand
            if let i = graphics.activeIndex, !wanted.contains(i) { graphics.cancelActive() }
            for (i, view) in rendered {
                let changed = blocks[i].kind == .table ? tablesChanged : textChanged
                let recolor = appearanceChanged && (blocks[i].graphic != nil || parsed[i]?.hasInlineMath == true)
                if !wanted.contains(i) || changed || recolor {
                    view.removeFromSuperview()
                    rendered[i] = nil
                }
            }
            if parsed.count > 96 {
                parsed = parsed.filter { wanted.lowerBound - 24 <= $0.key && $0.key < wanted.upperBound + 24 }
            }

            let bounds = scroll.contentView.bounds
            let first = heights.index(at: bounds.minY - margin)
            let last = heights.index(at: bounds.maxY - margin)
            func priority(_ i: Int) -> Int {
                if (first...last).contains(i) { return i - first }
                return last - first + 2 * min(abs(i - first), abs(i - last)) + (i < first ? 1 : 0)
            }
            let missing = wanted.filter { i in
                guard let view = rendered[i], parsed[i] != nil else { return true }
                return view.awaitingGraphic && graphics.hasResult(i) && !view.hasSelection
            }
            if missing.isEmpty {
                position(scrollY: bounds.minY)
                // Never await a diagram or a typesetter here. In particular,
                // Quick Look can dismiss its spinner with placeholders visible.
                if graphics.activeIndex == nil,
                   let i = wanted.filter({ rendered[$0]?.awaitingGraphic == true && !graphics.hasResult($0) })
                    .min(by: { priority($0) < priority($1) }), let content = parsed[i] {
                    graphics.start(i, parsed: content, kind: blocks[i].graphic, width: columnWidth,
                                   size: fontSize, dark: lastDark) { [weak self] in self?.viewportChanged() }
                }
                return
            }
            let ordered = missing.sorted { priority($0) < priority($1) }
            // Dense units finish independently; never hold text behind a whole
            // batch of table layouts. Re-read demand after each worker handoff.
            var requests: [BlockPreparation] = []
            for i in ordered.prefix(8) {
                let block = blocks[i]
                let dense = block.kind == .table || block.kind == .code
                if dense && !requests.isEmpty { break }
                let widths = block.tableHeader.flatMap { tableWidths[$0.range.lowerBound] }
                requests.append(BlockPreparation(index: i, block: block, cached: parsed[i],
                    width: block.kind == .table ? tableWidth : columnWidth, size: fontSize,
                    widths: widths, graphic: graphics.result(i)))
                if dense { break }
            }
            let definitions = references
            let worker = Task.detached(priority: .userInitiated) { [requests] in
                requests.compactMap { request in
                    Task.isCancelled ? nil : autoreleasepool { request.prepare(source: source, definitions: definitions) }
                }
            }
            let output = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, preview == nil else { return }
            guard references.count == definitions.count, columnWidth == lastWidth, tableWidth == lastTableWidth,
                  fontSize == requests.first?.size, dark == lastDark else { continue }
            let current = demand
            for item in output { parsed[item.request.index] = item.parsed }
            let relevant = output.filter { item in
                let request = item.request
                let widths = request.block.tableHeader.flatMap { tableWidths[$0.range.lowerBound] }
                return current.contains(request.index) && widths == request.widths
                    && !(rendered[request.index]?.hasSelection == true && request.graphic != nil)
            }
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(4))
            preservingPosition(replacing: Set(relevant.map { $0.request.index })) {
                for item in relevant {
                    install(item)
                    if ContinuousClock.now >= deadline { break }
                }
            }
            await Task.yield()
        }
    }

    private func install(_ item: BlockPreparation.Output) {
        let request = item.request
        let i = request.index
        let block = request.block
        let view = BlockView(block: block, parsed: item.parsed, width: request.width, size: request.size,
                             delegate: self, tableWidths: request.widths, prepared: item.table, code: item.code,
                             graphic: request.graphic, placeholderHeight: heights.top(of: i + 1) - heights.top(of: i))
        view.onExpand = { [weak self] image in self?.showPreview(image) }
        if let id = block.tableHeader?.range.lowerBound {
            view.tableView?.resizingEnabled = resizingTable == id
            view.tableView?.onToggleResizing = { [weak self] enabled in self?.resizingTable = enabled ? id : nil }
            view.onTableResize = { [weak self, weak view] widths in
                guard let self, let view, self.rendered[i] === view else { return }
                self.resizeTable(id, widths: widths, from: i)
            }
        }
        heights.measure(i, height: view.frame.height)
        rendered.updateValue(view, forKey: i)?.removeFromSuperview()
        page.addSubview(view)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let text = notification.object as? NSTextView, text.selectedRange().length == 0,
              (text.superview as? BlockView)?.awaitingGraphic == true else { return }
        viewportChanged()
    }

    private func resizeTable(_ id: Int, widths: [CGFloat]?, from origin: Int) {
        tableWidths[id] = widths
        let y = scroll.contentView.bounds.minY
        let anchor = heights.index(at: y - margin)
        let oldTop = heights.top(of: anchor)
        for (i, view) in rendered where blocks[i].tableHeader?.range.lowerBound == id {
            if i != origin { view.setTableWidths(widths) }
            heights.measure(i, height: view.frame.height)
        }
        position(scrollY: y + heights.top(of: anchor) - oldTop)
        viewportChanged()
    }

    private func position(scrollY: CGFloat) {
        isPositioning = true
        defer {
            previousY = scroll.contentView.bounds.minY
            isPositioning = false
        }
        let size = scroll.contentSize
        let height = max(size.height, heights.height + 2 * margin)
        let pageSize = NSSize(width: size.width, height: height)
        if page.frame.size != pageSize { page.setFrameSize(pageSize) }
        for (i, view) in rendered {
            let origin = NSPoint(x: floor((size.width - view.frame.width) / 2), y: margin + heights.top(of: i))
            if view.frame.origin != origin { view.setFrameOrigin(origin) }
        }
        let y = max(0, min(height - size.height, scrollY))
        if abs(scroll.contentView.bounds.minY - y) > 0.1 {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
}
