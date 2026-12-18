import AppKit

private func testTableFormulaParsing() {
    func parse(_ raw: String) -> ParsedBlock {
        let source = MarkdownSource(data: Data(raw.utf8))
        var scan = MarkdownScanner(source: source)
        return ParsedBlock(scan.next()!, source: source, references: ["label": "https://example.org/"])
    }
    let header = "| A | B |\n| --- | --- |\n"
    let safe = parse(header + #"""
    | $left | right$ |
    | `$code$` | [label] |
    | [$link$](https://example.org/$tag$) | $x_2$ |
    | $a\|b$ | **$x<y$** |
    | \$literal\$ | ![$image$](test.png) |
    """#)
    let spans = safe.tableRows.flatMap { $0.flatMap { $0 } }
    precondition(spans.compactMap(\.math) == ["x_2", "x<y"])
    precondition(spans.contains { $0.text == "$link$" && $0.link?.absoluteString == "https://example.org/$tag$" })
    precondition(spans.contains { $0.text == "label" && $0.link?.host == "example.org" })
    precondition(spans.contains { $0.text == "$code$" && $0.style.contains(.code) })
    precondition(spans.contains { $0.math == "x<y" && $0.style.contains(.stronglyEmphasized) })
    let first = #"$\{x\}$"# + String(repeating: " $x$", count: 7)
    let overflow = parse(header + "| \(first) | $a*b*c$ **bold** |")
    precondition(!overflow.hasInlineMath && overflow.tableRows.count == 2)
    precondition(overflow.tableRows[1][0].map(\.text).joined() == first)
    precondition(overflow.tableRows[1][1].map(\.text).joined() == "$a*b*c$ bold")
    precondition(overflow.tableRows[1][1].contains { $0.style.contains(.stronglyEmphasized) })
    let oversized = "$" + String(repeating: "x", count: 1020) + "a*b*c$"
    let literalCell = parse(header + "| \(oversized) | B |")
    precondition(!literalCell.hasInlineMath && literalCell.tableRows[1][0].map(\.text).joined() == oversized)
    for input in ["| &#xE000; | $x$ |", "| \u{E000} | $x$ |", "| " + String(repeating: "$x$ ", count: 9) + " | B |",
                  "| $x$ | B |\n" + String(repeating: "| A | B |\n", count: 15)] {
        let literal = parse(header + input)
        precondition(!literal.tableRows.isEmpty && !literal.hasInlineMath)
        precondition(literal.tableRows.flatMap { $0.flatMap { $0 } }.contains { $0.text.contains("$x$") })
    }
}

@MainActor func testTableMathIntegration() async throws {
    testTableFormulaParsing()
    let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("table-math.md")
    // Long whitespace makes each data row an independent, short-on-screen
    // fragment. Its synthetic header must never appear in the rendered count.
    let padding = String(repeating: " ", count: 2100)
    let source = "| $h$ | Header |\n| --- | --- |\n" +
        "| $x$ | first\(padding)|\n| $y$ | next\(padding)|\n| $z$ | last\(padding)|\n\n" +
        "Following paragraph.\n\n" + String(repeating: "Filler paragraph.\n\n", count: 140) + "# Destination\n"
    try Data(source.utf8).write(to: url)
    let frame = NSRect(x: 0, y: 0, width: 820, height: 720)
    let reader = ReaderView(frame: frame, host: .application)
    let panel = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    panel.contentView = reader
    let preview = PreviewViewController()
    let quickLook = preview.view as! ReaderView
    defer { panel.contentView = nil; reader.cancel(); quickLook.cancel(); try? FileManager.default.removeItem(at: url) }
    func blocks(_ host: ReaderView) -> [BlockView] {
        (host.subviews.first as! NSScrollView).documentView!.subviews.compactMap { $0 as? BlockView }
            .sorted { $0.frame.minY < $1.frame.minY }
    }
    func counts(_ host: ReaderView) -> [Int] { blocks(host).compactMap { $0.tableView?.renderedEquationCount } }
    func wait(_ ready: () -> Bool) async throws {
        for _ in 0..<600 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        preconditionFailure("Table equations did not settle")
    }
    try await reader.load(url)
    let tables = blocks(reader).compactMap(\.tableView)
    precondition(tables.count == 3 && counts(reader) == [0, 0, 0])
    let first = tables[0], grid = first.subviews.first!
    first.subviews.first!.subviews.compactMap { $0 as? NSButton }.first!.performClick(nil)
    func event(_ type: NSEvent.EventType, _ delta: CGFloat) -> NSEvent {
        let point = grid.convert(NSPoint(x: first.columnWidths[0] + delta, y: 10), to: nil)
        return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                  windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    grid.mouseDown(with: event(.leftMouseDown, 0))
    grid.mouseDragged(with: event(.leftMouseDragged, 40))
    let widths = first.columnWidths
    precondition(first.hasActiveInteraction && tables.allSatisfy { $0.columnWidths == widths })
    reader.appearance = NSAppearance(named: reader.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .aqua : .darkAqua)
    try await preview.preparePreviewOfFile(at: url)
    try await wait { counts(quickLook) == [2, 1, 1] }
    precondition(counts(reader) == [0, 0, 0], "A sibling reflowed during a drag")
    let scroll = reader.subviews.first as! NSScrollView
    let anchor = blocks(reader).first { ($0.subviews.first as? NSTextView)?.string == "Following paragraph." }!
    scroll.contentView.scroll(to: NSPoint(x: 0, y: tables.last!.superview!.frame.minY + 2))
    let original = anchor.frame.minY - scroll.contentView.bounds.minY
    GraphicCache.shared.purgeForMemoryPressure()
    grid.mouseUp(with: event(.leftMouseUp, 0))
    try await wait { counts(reader).last == 1 }
    precondition(abs(anchor.frame.minY - scroll.contentView.bounds.minY - original) <= 1)
    reader.jump(to: "")
    try await wait { counts(reader) == [2, 1, 1] }
    precondition(tables.allSatisfy { $0.columnWidths == widths && $0.superview != nil })
    reader.jump(to: "destination")
    try await wait { counts(reader).isEmpty }
    reader.jump(to: "")
    try await wait { counts(reader) == [2, 1, 1] }
    reader.zoom(by: 1)
    reader.setFrameSize(NSSize(width: 520, height: 720))
    reader.layoutSubtreeIfNeeded()
    try await wait { counts(reader) == [2, 1, 1] }
    reader.cancel()
    precondition(counts(reader).isEmpty)

    // No next block is visible here. An earlier cell's literal source wraps
    // many times, so anchoring only the table top would move row three.
    let wide = String(repeating: "a+", count: 40) + "b"
    let tall = "| Column | Description |\n| --- | --- |\n| $\(wide)$ | First |\n"
        + String(repeating: "| Plain | Value |\n", count: 14) + "\nEnd\n"
    try Data(tall.utf8).write(to: url)
    reader.setFrameSize(NSSize(width: 430, height: 190))
    reader.layoutSubtreeIfNeeded()
    try await reader.load(url)
    let gridView = blocks(reader).first!.tableView!
    let rowTop = { gridView.superview!.frame.minY + gridView.rowHeights.prefix(3).reduce(0, +) }
    let before = rowTop()
    scroll.contentView.scroll(to: NSPoint(x: 0, y: before + 2))
    try await wait { gridView.renderedEquationCount == 1 }
    precondition(before > rowTop() + 1 && abs(scroll.contentView.bounds.minY - rowTop() - 2) <= 1)
}
