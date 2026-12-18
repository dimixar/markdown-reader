import AppKit

private final class Page: NSView {
    override var isFlipped: Bool { true }
}

/// One foreground lane per reader, including across reloads. Synchronous
/// TextKit calls and system reads can't be interrupted. A replacement waits
/// for at most the in-flight work, not for cancelled queued preparations.
/// The utility indexer is separate and checks cancellation between batches.
private actor ViewportWorker {
    typealias Prefix = (file: SourceFile, scanner: MarkdownScanner, blocks: [Block], atEnd: Bool)

    func open(_ url: URL, limits: MarkdownScanner.IndexLimits, width: CGFloat,
              size: CGFloat, height: CGFloat, captureParentIdentity: Bool) throws -> Prefix {
        try Task.checkCancellation()
        let file = try SourceFile(url: url, captureParentIdentity: captureParentIdentity)
        return try prefix(file, from: MarkdownScanner(file: file, limits: limits), width: width,
                          size: size, height: height, discovering: false)
    }

    func prefix(_ file: SourceFile, from initial: MarkdownScanner, width: CGFloat, size: CGFloat,
                height: CGFloat, discovering: Bool) throws -> Prefix {
        var scanner = initial
        // Foreground: one 128 KiB batch plus at most one short-prefix read
        // below. Even counting 64 KiB lookahead per read this is ≤384 KiB.
        // Only a utility task may loop over empty, non-final batches.
        let budget = (discovering ? 512 : 128) * 1024
        while true {
            try Task.checkCancellation()
            let batch = try autoreleasepool {
                try scanner.scanBatch(maximumBytes: budget, maximumBlocks: 96)
            }
            if batch.isAtEnd { return (file, scanner, batch.blocks, true) }
            if batch.blocks.isEmpty {
                if discovering { continue }
                return (file, scanner, [], false)
            }
            // A window can end just after the first real paragraph. Give
            // a short prefix one more bounded read, never a full scan.
            if batch.blocks.count < 96, BlockLayout(blocks: batch.blocks, width: width, fontSize: size).height < height {
                do {
                    let extra = try scanner.scanBatch(maximumBytes: 128 * 1024, maximumBlocks: 96 - batch.blocks.count)
                    return (file, scanner, batch.blocks + extra.blocks, extra.isAtEnd)
                } catch is MarkdownScanner.ScanLimitExceeded {
                    // The sticky limit is handled by the index continuation.
                }
            }
            return (file, scanner, batch.blocks, false)
        }
    }

    func prepare(_ requests: [BlockPreparation], source: SourceFile,
                 definitions: [String: String]) throws -> [BlockPreparation.Output] {
        try requests.map { request in
            try Task.checkCancellation()
            return try autoreleasepool {
                let fragment = try source.fragment(for: request.block)
                return request.prepare(source: fragment, definitions: definitions)
            }
        }
    }
}

/// One bounded copy read per reader, independent of visible fragment work.
private actor CodeCopyWorker {
    func read(source: SourceFile, body: Range<Int>) throws -> String {
        try CodeCopy.text(source: source, bodyRange: body)
    }
}

/// Only the app opts in to document-relative files and high-resolution zoom.
/// Quick Look keeps the same selectable alt text without requesting image I/O.
@MainActor
final class ReaderView: NSView, NSTextViewDelegate {
    var onOpenLink: ((URL) -> Void)?
    var writeCode: (String) -> Bool = { text in
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { return false }
        let board = NSPasteboard.general
        board.clearContents()
        return board.writeObjects([item])
    }
    private let scroll = NSScrollView()
    private let page = Page()
    private let notice = NSTextField(wrappingLabelWithString: "")
    private var persistentNotice: String?
    private var navigationFeedback: Task<Void, Never>?
    private var headingIndexLimited = false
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
    private var source: SourceFile?
    private var imageRoot: LocalImageRoot?
    private var imageScale: CGFloat = 1
    var allowsLocalImages: Bool { imageRoot != nil }
    var localImageOpenAttempts: Int { graphics.localImageOpenAttempts }
    /// True only when the layout through EOF has been published, not on a safety limit.
    private(set) var isIndexComplete = false
    private var blocks: [Block] = []
    private var heights = BlockLayout()
    private var headings: [String: Int] = [:]
    private var references: [String: String] = [:]
    private var fences: [MarkdownScanner.FenceDescriptor] = []
    private let copyWorker = CodeCopyWorker()
    private var copying: Task<Void, Never>?
    private var pendingAnchor: String?
    private var jumpAnchor: Int?
    private var rendered: [Int: BlockView] = [:]
    // Per presentation, bounded independently of document size. No source,
    // attributed storage, layout manager or rendered graphic is pooled.
    private var textViews: [ReaderTextView] = []
    private let graphics = GraphicPipeline()
    private var preview: GraphicPreview?
    private weak var previousResponder: NSResponder?
    private var dark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    private var lastDark = false
    private var parsed: [Int: ParsedBlock] = [:]
    private let worker = ViewportWorker()
    private var opening: Task<ViewportWorker.Prefix, Error>?
    private var stopDiscovery: (() -> Void)?
    private var indexing: Task<Void, Never>?
    private var rendering: Task<Void, Error>?
    private var settling: Task<Void, Never>?
    private var generation = 0
    private var documentFailed = false
    private var isPositioning = false
    private var previousY: CGFloat = 0
    private var movement: CGFloat = 0

    enum Host { case application, preview }
    private let host: Host

    init(frame: NSRect, host: Host = .preview) {
        self.host = host
        super.init(frame: frame)
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        scroll.backgroundColor = .textBackgroundColor
        scroll.hasVerticalScroller = true
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = page
        addSubview(scroll)
        notice.isHidden = true
        notice.alignment = .center
        addSubview(notice)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        // Live scroll notifications describe user input, unlike bounds changes
        // from layout, a heading seek, or a programmatic clip-view adjustment.
        for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(userScrolled(_:)), name: name, object: scroll)
        }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    func cancel() {
        generation += 1
        documentFailed = false
        opening?.cancel()
        opening = nil
        stopDiscovery?()
        stopDiscovery = nil
        headingIndexLimited = false
        movement = 0
        indexing?.cancel()
        indexing = nil
        rendering?.cancel()
        rendering = nil
        copying?.cancel()
        copying = nil
        settling?.cancel()
        settling = nil
        pendingAnchor = nil
        jumpAnchor = nil
        source = nil
        imageRoot = nil
        fileURL = nil
        isIndexComplete = false
        closePreview()
        resizingTable = nil
        blocks = []
        heights = BlockLayout()
        headings = [:]
        references = [:]
        fences = []
        tableWidths = [:]
        parsed = [:]
        clearViews(endingDocument: true)
        showNotice(nil)
        position(scrollY: 0)
    }

    func load(_ url: URL, limits: MarkdownScanner.IndexLimits = .init(),
              beforeIndexPublication: (@Sendable () async -> Void)? = nil) async throws {
        try Task.checkCancellation()
        cancel()
        let token = generation
        let width = columnWidth, size = fontSize, height = scroll.contentView.bounds.height
        let captureParent = host == .application
        let opening = Task(priority: .userInitiated) { [worker] in
            try await worker.open(url, limits: limits, width: width, size: size, height: height,
                                  captureParentIdentity: captureParent)
        }
        self.opening = opening
        do {
            var result = try await withTaskCancellationHandler {
                try await opening.value
            } onCancel: { opening.cancel() }
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            if result.blocks.isEmpty && !result.atEnd {
                result = try await discover(result, generation: token)
                try Task.checkCancellation()
                guard generation == token else { throw CancellationError() }
            }
            let (file, scanner, prefix, atEnd) = result
            fileURL = url
            source = file
            if host == .application {
                // No image resolution until the first eligible image is needed.
                imageRoot = LocalImageRoot(documentURL: url, source: file)
            }
            blocks = prefix
            headings = scanner.headings
            references = scanner.references
            fences = scanner.fences
            showIndexStatus(scanner.incompleteMetadata)
            lastWidth = columnWidth
            lastTableWidth = tableWidth
            lastDark = dark
            heights = BlockLayout(blocks: blocks, width: columnWidth, fontSize: fontSize)
            isIndexComplete = atEnd
            position(scrollY: 0)

            // Both hosts can show the measured, readable prefix without waiting
            // for the rest of the index, overscan or graphics.
            let initial = Task { try await self.fillViewport(firstPaint: true) }
            rendering = initial
            try await withTaskCancellationHandler {
                try await initial.value
            } onCancel: { initial.cancel() }
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            self.opening = nil
            rendering = nil
            if !atEnd {
                // A long invisible run after a short title can outlast both
                // bootstrap reads. Don't present this as a complete viewport.
                if heights.height + 2 * margin < scroll.contentView.bounds.height {
                    showIndexStatus(scanner.incompleteMetadata, discovering: true)
                }
                continueIndex(scanner, fileLength: file.length, blockLimit: limits.blocks, generation: token,
                              beforePublication: beforeIndexPublication)
            }
            if let anchor = pendingAnchor { jump(to: anchor) }
            viewportChanged()
        } catch {
            guard generation == token else { throw CancellationError() }
            if host == .application, !Task.isCancelled, !(error is CancellationError),
               !(error is MarkdownScanner.ScanLimitExceeded) {
                readFailed(generation: token)
            } else {
                cancel()
            }
            throw error
        }
    }

    /// Keep the host's load pending until real content or EOF. Waiting on the
    /// worker's Task.value would promote the entire search to opening priority.
    /// A one-result stream avoids that priority donation; cancellation closes
    /// the wait even if a synchronous file read is still unwinding on the lane.
    private func discover(_ initial: ViewportWorker.Prefix, generation token: Int) async throws -> ViewportWorker.Prefix {
        let (file, scanner, _, _) = initial
        let width = columnWidth, size = fontSize, height = scroll.contentView.bounds.height
        let (stream, continuation) = AsyncThrowingStream<ViewportWorker.Prefix, Error>.makeStream()
        let producer = Task.detached(priority: .utility) { [worker] in
            do {
                let result = try await worker.prefix(file, from: scanner, width: width, size: size,
                                                     height: height, discovering: true)
                try Task.checkCancellation()
                continuation.yield(result)
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        continuation.onTermination = { _ in producer.cancel() }
        stopDiscovery = { continuation.finish(throwing: CancellationError()) }
        let feedback = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, self.generation == token, self.stopDiscovery != nil else { return }
            showNotice("Looking for readable content…")
        }
        defer {
            feedback.cancel()
            producer.cancel()
            if generation == token { stopDiscovery = nil }
        }
        var iterator = stream.makeAsyncIterator()
        guard let result = try await iterator.next() else { throw CancellationError() }
        return result
    }

    private func continueIndex(_ scanner: MarkdownScanner, fileLength: Int, blockLimit: Int, generation token: Int,
                               beforePublication: (@Sendable () async -> Void)?) {
        let width = columnWidth, size = fontSize, prefix = blocks
        indexing = Task.detached(priority: .utility) { [weak self] in
            var rest = scanner
            var all = prefix
            var sampled = false
            var limit: MarkdownScanner.ScanLimitExceeded?
            do {
                while true {
                    try Task.checkCancellation()
                    let batch = try autoreleasepool {
                        try rest.scanBatch(maximumBytes: 512 * 1024, maximumBlocks: 4_096)
                    }
                    all.append(contentsOf: batch.blocks)
                    if batch.isAtEnd { break }
                    if !sampled && rest.offset >= 512 * 1024 {
                        // One density sample avoids repeatedly growing and copying
                        // large descriptor arrays. Never reserve past the normal cap.
                        sampled = true
                        let cap = min(blockLimit, MarkdownScanner.IndexLimits().blocks)
                        let forecast = Double(all.count) * 1.125 * Double(fileLength) / Double(rest.offset)
                        all.reserveCapacity(Int(min(Double(cap), forecast)))
                    }
                }
            } catch let error as MarkdownScanner.ScanLimitExceeded {
                // All batches returned before the limit were validated and safe.
                limit = error
            } catch {
                if !Task.isCancelled { await self?.readFailed(generation: token) }
                return
            }
            guard !Task.isCancelled else { return }
            // Publish once. Sharing the growing array or heading dictionaries
            // with the main actor per batch would force repeated full copies.
            let layout = BlockLayout(blocks: all, width: width, fontSize: size)
            // Offscreen tests can hold back publication until early rendering finishes.
            if !Task.isCancelled { await beforePublication?() }
            guard !Task.isCancelled else { return }
            await self?.finishIndex(all, layout: layout, headings: rest.headings,
                                    references: rest.references, fences: rest.fences, metadata: rest.incompleteMetadata,
                                    limit: limit, generation: token)
        }
    }

    private func finishIndex(_ all: [Block], layout: consuming BlockLayout, headings: [String: Int],
                             references: [String: String], fences: [MarkdownScanner.FenceDescriptor],
                             metadata: MarkdownScanner.MetadataLimitHits,
                             limit: MarkdownScanner.ScanLimitExceeded?, generation: Int) {
        guard generation == self.generation else { return }
        indexing = nil
        self.headings = headings
        blocks = all
        self.fences = fences
        // A continued fence can span the initial prefix. Enable its existing
        // controls in place, leaving selection and the scroll anchor intact.
        for (i, view) in rendered where view.codeCopyButton?.isEnabled == false {
            configureCopy(view, at: i)
        }
        // Preserve prefix measurements so an expanding scrollbar doesn't move
        // what the reader is looking at.
        var updated = consume layout
        for i in 0..<heights.count { updated.measure(i, height: heights.top(of: i + 1) - heights.top(of: i)) }
        heights = updated
        if self.references.count != references.count {
            graphics.invalidateReferenceMath()
            self.references = references
            // Keep the old view on screen until the resolved text is ready.
            parsed = parsed.filter { !$0.value.mayUseReferences }
        }
        showIndexStatus(metadata, limit: limit)
        position(scrollY: scroll.contentView.bounds.minY)
        isIndexComplete = limit == nil
        if let anchor = pendingAnchor { jump(to: anchor) }
        viewportChanged()
    }

    private func readFailed(generation token: Int) {
        guard generation == token else { return }
        cancel()
        if host == .application {
            documentFailed = true
            showNotice("This file changed or couldn’t be read. Press ⌘R or reopen it to try again.")
        } else {
            showNotice("This file changed or could no longer be read. Reopen it to try again.")
        }
    }

    /// Only an explicit duplicate open can request a retry. A partial index,
    /// a warning or a Copy error does not invalidate a readable document.
    func reopen(fragment: String?, retry: (String?) -> Void) {
        if documentFailed { retry(fragment) }
        else if let fragment, !fragment.isEmpty { jump(to: fragment) }
    }

    private func showIndexStatus(_ metadata: MarkdownScanner.MetadataLimitHits,
                                 limit: MarkdownScanner.ScanLimitExceeded? = nil, discovering: Bool = false) {
        headingIndexLimited = limit != nil || metadata.contains(.headings)
        var messages: [String] = []
        if discovering { messages.append("Looking for more content…") }
        if let limit { messages.append(limit.localizedDescription) }
        if metadata.contains(.headings) { messages.append("Some headings couldn’t be indexed.") }
        if metadata.contains(.references) { messages.append("Some reference links couldn’t be indexed.") }
        if metadata.contains(.fences) { messages.append("Some code blocks lack Copy and highlighting.") }
        if blocks.isEmpty { messages.append("This document has no visible content.") }
        showNotice(messages.isEmpty ? nil : messages.joined(separator: " "))
    }

    private func showNotice(_ message: String?) {
        navigationFeedback?.cancel()
        navigationFeedback = nil
        persistentNotice = message
        displayNotice(message)
    }

    private func displayNotice(_ message: String?) {
        notice.stringValue = message ?? ""
        notice.setAccessibilityLabel(message)
        notice.isHidden = message == nil
        layoutNotice()
    }

    // Keep warnings visible even at the end of the document without covering text.
    private func layoutNotice() {
        var content = bounds
        if !notice.isHidden {
            let width = max(1, bounds.width - 32)
            let size = notice.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude))
            // Reserve space below the page, keeping its top stationary as a
            // transient discovery notice arrives and leaves.
            let inset = min(content.height, ceil(size.height) + 16)
            content.origin.y += inset
            content.size.height -= inset
            notice.frame = NSRect(x: 16, y: 8, width: width, height: ceil(size.height))
        }
        if scroll.frame != content { scroll.frame = content }
    }

    private func headingUnavailable() {
        guard source != nil else { return }
        let message = headingIndexLimited
            ? "This heading is unavailable in the limited preview."
            : "Heading not found in this document."
        displayNotice([persistentNotice, message].compactMap { $0 }.joined(separator: "\n"))
        NSAccessibility.post(element: notice, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        let token = generation
        navigationFeedback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.generation == token else { return }
            showNotice(persistentNotice)
        }
    }

    func jump(to fragment: String) {
        if navigationFeedback != nil { showNotice(persistentNotice) }
        pendingAnchor = nil
        jumpAnchor = nil
        guard !fragment.isEmpty else { position(scrollY: 0); viewportChanged(); return }
        guard let offset = headings[fragment.lowercased()] else {
            if indexing != nil || opening != nil { pendingAnchor = fragment }
            else { headingUnavailable() }
            return
        }
        var lo = 0, hi = blocks.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if blocks[mid].range.upperBound <= offset { lo = mid + 1 } else { hi = mid }
        }
        guard lo < blocks.count else { headingUnavailable(); return }
        jumpAnchor = lo
        position(scrollY: heights.top(of: lo))
        viewportChanged()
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
        let overlay = GraphicPreview(frame: bounds, graphic: graphic, allowsResolutionUpgrade: host == .application)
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
        preview.cancelResolutionUpgrade()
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

    private func clearViews(endingDocument: Bool = false) {
        if endingDocument { graphics.endDocument() } else { graphics.reset() }
        textViews.removeAll()
        for view in rendered.values { view.removeFromSuperview() }
        rendered.removeAll()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshImageScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshImageScale()
    }

    private func refreshImageScale() {
        let scale = window?.backingScaleFactor ?? 1
        guard host == .application, scale != imageScale else { return }
        imageScale = scale
        guard allowsLocalImages else { return }
        if let i = graphics.activeIndex, parsed[i]?.localImage != nil { graphics.cancelActive() }
        for (i, view) in rendered where parsed[i]?.localImage != nil {
            graphics.discardLocal(i)
            view.invalidateLocalResolution()
        }
        viewportChanged()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if dark != lastDark { closePreview(); viewportChanged() }
    }

    override func layout() {
        super.layout()
        layoutNotice()
        viewportChanged()
    }

    @objc private func userScrolled(_ notification: Notification) {
        if !isPositioning { pendingAnchor = nil }
    }

    @objc private func scrolled(_ notification: Notification) {
        guard !isPositioning else { return }
        let y = scroll.contentView.bounds.minY
        movement = y - previousY
        if movement != 0 { jumpAnchor = nil }
        previousY = y
        if source != nil && abs(movement) > max(48, scroll.contentView.bounds.height * 0.35) {
            // During a fling the next viewport can be pages away. Keep nearby
            // mounts for reversals, but spend the frame only on visible work.
            settling?.cancel()
            let token = generation
            settling = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled, let self, self.generation == token else { return }
                settling = nil
                movement = 0
                viewportChanged()
            }
        }
        viewportChanged()
    }

    private func viewportChanged() {
        guard !isPositioning, source != nil, opening == nil, rendering == nil, preview == nil else { return }
        let token = generation
        rendering = Task { [weak self] in
            guard let self, token == self.generation else { return }
            do { try await fillViewport(firstPaint: false) }
            catch {
                if !Task.isCancelled { readFailed(generation: token) }
            }
            if generation == token { rendering = nil }
        }
    }

    private var visible: Range<Int> {
        guard !blocks.isEmpty else { return 0..<0 }
        let bounds = scroll.contentView.bounds
        let first = heights.index(at: bounds.minY - margin)
        let last = heights.index(at: (bounds.maxY - margin).nextDown)
        return first..<(max(first, last) + 1)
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
        // A seek leaves a margin of the previous block in view. Anchoring that
        // block instead of the destination can push the heading off screen.
        if let jumpAnchor {
            update()
            position(scrollY: heights.top(of: jumpAnchor))
            return
        }
        let bounds = scroll.contentView.bounds
        let first = heights.index(at: bounds.minY - margin)
        var anchor = first
        let replacingGraphic = changed.contains(first) && (blocks[first].graphic != nil || parsed[first]?.localImage != nil
            || (blocks[first].kind == .table && parsed[first]?.hasInlineMath == true))
        if replacingGraphic, bounds.minY > margin + heights.top(of: first) {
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
        // If one grid fills the viewport, a stable following block may not
        // exist. Anchor the first visible row instead of the fragment top.
        var rowAnchor: (grid: TableView, row: Int, offset: CGFloat)?
        if anchor == first, replacingGraphic, let grid = rendered[first]?.tableView {
            var withinRow = offset - margin
            for (row, height) in grid.rowHeights.enumerated() {
                if withinRow < height { rowAnchor = (grid, row, withinRow); break }
                withinRow -= height
            }
        }
        let atEnd = bounds.minY > 0 && bounds.maxY >= page.frame.height - 1
        update()
        if atEnd {
            position(scrollY: heights.height + 2 * margin - bounds.height)
            return
        }
        var y = heights.top(of: anchor) + offset
        if let (grid, row, withinRow) = rowAnchor, rendered[first]?.tableView === grid,
           grid.rowHeights.indices.contains(row) {
            y = heights.top(of: first) + margin + grid.rowHeights.prefix(row).reduce(0, +)
                + min(withinRow, max(0, grid.rowHeights[row] - 1))
        } else if first == anchor, replacingGraphic {
            // If there is no other visible content, don't scroll past the new graphic.
            y = min(y, margin + heights.top(of: first + 1) - 24)
        }
        position(scrollY: y)
    }

    /// Adjacent fragments may share a drag or a focused text network. Never
    /// change a cell storage or row height underneath an active interaction.
    private func tableIsBusy(_ i: Int) -> Bool {
        guard let id = blocks[i].tableHeader?.range.lowerBound else { return false }
        return rendered.contains { index, view in
            blocks[index].tableHeader?.range.lowerBound == id && view.tableView?.hasActiveInteraction == true
        }
    }

    private func startGraphic(_ i: Int) {
        guard let content = parsed[i] else { return }
        if let image = content.localImage {
            guard let imageRoot else { return }
            graphics.startLocal(i, root: imageRoot, destination: image.destination, label: image.alt,
                                displayBounds: GraphicView.imageBounds(forWidth: columnWidth),
                                backingScale: imageScale) { [weak self] in self?.viewportChanged() }
            return
        }
        graphics.start(i, parsed: content, kind: blocks[i].graphic, width: columnWidth,
                       size: fontSize, dark: lastDark) { [weak self] in self?.viewportChanged() }
    }

    /// Display placeholders leave a blank area; inline equations already have
    /// readable TeX. Both take precedence over a speculative neighbor, even
    /// during a fling. The independent graphic worker can overlap text prep.
    private func startVisibleGraphic(in viewport: Range<Int>) {
        if let active = graphics.activeIndex, viewport.contains(active), blocks[active].graphic != nil { return }
        func pending(_ i: Int) -> Bool {
            rendered[i]?.awaitingGraphic == true && rendered[i]?.hasSelection != true
                && !graphics.hasResult(i) && parsed[i] != nil
                && (blocks[i].kind != .table || !tableIsBusy(i))
        }
        let display = viewport.first { blocks[$0].graphic != nil && pending($0) }
        // Avoid launching a synchronous inline render immediately before a
        // known display candidate gets its first view in the next batch.
        if display == nil && viewport.contains(where: { blocks[$0].graphic != nil && rendered[$0] == nil }) { return }
        guard let i = display ?? viewport.first(where: pending) else { return }
        if let active = graphics.activeIndex {
            if viewport.contains(active) && display == nil { return }
            graphics.cancelActive()
        }
        startGraphic(i)
    }

    private func fillViewport(firstPaint: Bool) async throws {
        guard let source else { return }
        // One batch at a time even across fast scroll reversals. Re-evaluate
        // coverage after every handoff: a measurement can expose more content.
        while !Task.isCancelled && preview == nil {
            let textChanged = columnWidth != lastWidth
            let tablesChanged = tableWidth != lastTableWidth
            let appearanceChanged = lastDark != dark
            lastWidth = columnWidth
            lastTableWidth = tableWidth
            lastDark = dark
            if textChanged || appearanceChanged {
                graphics.reset()
                textViews.removeAll()
            }
            let viewport = visible
            let retained = firstPaint ? viewport : demand
            let wanted = settling == nil ? retained : viewport
            if let i = graphics.activeIndex,
               !retained.contains(i) || (!viewport.contains(i) && (parsed[i]?.localImage != nil || blocks[i].kind == .table)) {
                graphics.cancelActive()
            }
            for (i, view) in rendered {
                let changed = blocks[i].kind == .table ? tablesChanged : textChanged
                let recolor = appearanceChanged && (blocks[i].graphic != nil || parsed[i]?.hasInlineMath == true)
                if recolor && view.tableView != nil { view.invalidateTableMath() }
                // Local images are never a second offscreen cache. Keep their
                // measured height in the index, but release the lease at once.
                let retireImage = !viewport.contains(i) && view.graphicView != nil && blocks[i].graphic == nil
                if !viewport.contains(i), view.awaitingGraphic, parsed[i]?.localImage != nil { graphics.discardLocal(i) }
                if !retained.contains(i) || changed || (recolor && view.tableView == nil) || retireImage {
                    if allowsLocalImages && !retained.contains(i) { graphics.localImageRetired(i) }
                    if !textChanged && !appearanceChanged, textViews.count < 12, let text = view.detachTextView() {
                        textViews.append(text)
                    }
                    view.removeFromSuperview()
                    rendered[i] = nil
                }
            }
            if parsed.count > 96 {
                parsed = parsed.filter { wanted.lowerBound - 24 <= $0.key && $0.key < wanted.upperBound + 24 }
            }

            // Fill visible holes before replacing placeholders or preparing
            // any neighbor. Never put prefetch in the same worker batch.
            var ordered = viewport.filter { rendered[$0] == nil }
            if ordered.isEmpty && !firstPaint {
                let first = viewport.lowerBound, last = viewport.upperBound - 1
                func priority(_ i: Int) -> Int {
                    if viewport.contains(i) {
                        return i - first - (blocks[i].graphic == nil ? 0 : viewport.count)
                    }
                    let trailing = movement < 0 ? i > last : i < first
                    return viewport.count + 2 * min(abs(i - first), abs(i - last)) + (trailing ? 1 : 0)
                }
                ordered = wanted.filter { i in
                    if !viewport.contains(i) {
                        if parsed[i]?.localImage != nil { return false }
                        // A pruned parse must not remount missing alt text in
                        // overscan and consume its one visible retry.
                        if allowsLocalImages, parsed[i] == nil, rendered[i] == nil, graphics.hasLocalMiss(i) { return false }
                    }
                    guard let view = rendered[i] else { return true }
                    guard !view.hasSelection, parsed[i] == nil || (view.awaitingGraphic && graphics.hasResult(i)) else { return false }
                    if view.tableView != nil, (!viewport.contains(i) && view.awaitingGraphic) || tableIsBusy(i) { return false }
                    return true
                }.sorted { priority($0) < priority($1) }

                startVisibleGraphic(in: viewport)
                if ordered.isEmpty, graphics.activeIndex == nil, settling == nil,
                   let i = wanted.filter({ !viewport.contains($0) && rendered[$0]?.awaitingGraphic == true
                       && blocks[$0].kind != .table && parsed[$0]?.localImage == nil && rendered[$0]?.hasSelection != true
                       && !graphics.hasResult($0) }).min(by: { priority($0) < priority($1) }) {
                    startGraphic(i)
                }
            }
            if ordered.isEmpty {
                position(scrollY: scroll.contentView.bounds.minY)
                return
            }
            // A ready table already owns its laid-out native text network.
            // Commit one current result at a time without replacing the grid,
            // re-parsing the source, or crossing an actor/epoch boundary.
            if let i = ordered.first, let view = rendered[i], view.tableView != nil,
               view.awaitingGraphic, parsed[i] != nil, let result = graphics.result(i) {
                preservingPosition(replacing: [i]) {
                    view.finishTableMath(result)
                    heights.measure(i, height: view.frame.height)
                }
                await Task.yield()
                continue
            }
            // Dense units finish independently; never hold text behind a whole
            // batch of table layouts. Re-read demand after each worker handoff.
            var requests: [BlockPreparation] = []
            for i in ordered.prefix(8) {
                let block = blocks[i]
                let dense = block.kind == .table || block.kind == .code
                if dense && !requests.isEmpty { break }
                let widths = block.tableHeader.flatMap { tableWidths[$0.range.lowerBound] }
                let language: String?
                if block.showsCodeCopy, !block.isContinuation, !block.continues,
                   let fence = MarkdownScanner.fence(for: block, in: fences), fence.isComplete,
                   fence.isClosed, fence.bodyRange == block.range {
                    language = fence.language
                } else { language = nil }
                if allowsLocalImages, viewport.contains(i), rendered[i] == nil { graphics.localImageRemounted(i) }
                requests.append(BlockPreparation(index: i, block: block, cached: parsed[i],
                    width: block.kind == .table ? tableWidth : columnWidth, size: fontSize,
                    widths: widths, graphic: block.kind == .table ? nil : graphics.result(i), highlightLanguage: language))
                if dense { break }
            }
            let definitions = references
            let epoch = GraphicCache.shared.pressureEpoch
            let output = try await worker.prepare(requests, source: source, definitions: definitions)
            guard !Task.isCancelled, preview == nil else { return }
            guard references.count == definitions.count, columnWidth == lastWidth, tableWidth == lastTableWidth,
                  fontSize == requests.first?.size, dark == lastDark else { continue }
            let currentVisible = visible
            let needsCoverage = currentVisible.contains { rendered[$0] == nil }
            let current = firstPaint || needsCoverage || settling != nil ? currentVisible : demand
            let relevant = output.filter { item in
                let request = item.request
                if request.nativeLease != nil, epoch != GraphicCache.shared.pressureEpoch { return false }
                if case .local(let image) = request.graphic,
                   !currentVisible.contains(request.index) || !graphics.canInstall(image, at: request.index) { return false }
                let widths = request.block.tableHeader.flatMap { tableWidths[$0.range.lowerBound] }
                return current.contains(request.index) && widths == request.widths
                    && rendered[request.index]?.hasSelection != true
                    && (rendered[request.index]?.tableView == nil || !tableIsBusy(request.index))
            }
            if relevant.isEmpty { continue }
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(4))
            preservingPosition(replacing: Set(relevant.map { $0.request.index })) {
                for item in relevant {
                    parsed[item.request.index] = item.parsed
                    install(item)
                    if ContinuousClock.now >= deadline { break }
                }
            }
            // Do not wait for the remaining visible holes, or for the
            // overscan timer, once a placeholder is mounted and positioned.
            if !firstPaint { startVisibleGraphic(in: visible) }
            await Task.yield()
        }
    }

    private func install(_ item: BlockPreparation.Output) {
        let request = item.request
        let i = request.index
        let block = request.block
        assert(item.parsed.tableRows.isEmpty || item.table != nil, "Missing worker-prepared grid")
        let view = BlockView(block: block, parsed: item.parsed, width: request.width, size: request.size,
                             delegate: self, tableWidths: request.widths, prepared: item.table, textLayout: item.textLayout,
                             graphic: request.graphic, placeholderHeight: heights.top(of: i + 1) - heights.top(of: i),
                             allowsLocalImages: allowsLocalImages, nativeLease: request.nativeLease,
                             reusing: { self.textViews.popLast() })
        if item.parsed.localImage != nil, request.graphic != nil { graphics.didInstall(i) }
        view.onExpand = { [weak self] image in self?.showPreview(image) }
        if block.showsCodeCopy { configureCopy(view, at: i) }
        if let id = block.tableHeader?.range.lowerBound {
            view.tableView?.resizingEnabled = resizingTable == id
            view.tableView?.onInteractionEnded = { [weak self, weak view] in
                guard let self, let view, self.rendered[i] === view else { return }
                self.viewportChanged()
            }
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

    private func configureCopy(_ view: BlockView, at i: Int) {
        guard let fence = MarkdownScanner.fence(for: blocks[i], in: fences), fence.isComplete else {
            let pending = !isIndexComplete && (opening != nil || indexing != nil)
            view.configureCopy(disabledReason: pending ? "Waiting for the complete code block" : "Code block not indexed")
            return
        }
        guard fence.bodyRange.count <= CodeCopy.maximumBytes else {
            view.configureCopy(disabledReason: "Code block exceeds the 8 MiB copy limit")
            return
        }
        view.configureCopy(disabledReason: nil)
        let token = generation
        view.onCopyCode = { [weak self, weak view] in
            guard let self, let view, self.generation == token,
                  self.rendered[i] === view, let source = self.source else { return }
            // Never copy the rendered substring. Preserve the entire fence,
            // including trailing newlines, even when clicked midway through it.
            self.copying?.cancel()
            self.copying = Task { [weak self, weak view, copyWorker = self.copyWorker] in
                do {
                    let text = try await copyWorker.read(source: source, body: fence.bodyRange)
                    guard !Task.isCancelled, let self, self.generation == token else { return }
                    let ok = self.writeCode(text)
                    view?.showCopyResult(error: ok ? nil : "Couldn’t write to the clipboard")
                } catch {
                    guard !Task.isCancelled, self?.generation == token else { return }
                    view?.showCopyResult(error: error.localizedDescription)
                }
            }
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let text = notification.object as? NSTextView, text.selectedRange().length == 0 else { return }
        if let view = text.superview as? BlockView {
            if view.awaitingGraphic || rendered.contains(where: { $0.value === view && parsed[$0.key] == nil }) {
                viewportChanged()
            }
            return
        }
        var ancestor = text.superview
        while let parent = ancestor {
            if let table = parent as? TableView { table.onInteractionEnded?(); return }
            ancestor = parent.superview
        }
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
