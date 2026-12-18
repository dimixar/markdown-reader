import AppKit

func testTableParsing() {
    let source = MarkdownSource(data: Data("""
    Phase | Work | Qty
    :--- | :---: | ---:
    **Draft** | A [link][doc] and `code` | 12
    | | Left \\| right | 3 |
    | | | |
    1. Baseline | Keep this cell in column two |

    [doc]: https://example.com/
    """.utf8))
    var scanner = MarkdownScanner(source: source)
    let block = scanner.next()!
    precondition(scanner.next() == nil)
    let table = ParsedBlock(block, source: source, references: scanner.references)
    precondition(table.tableAlignments == [.left, .center, .right])
    let rows = table.tableRows
    precondition(rows.count == 5 && rows.allSatisfy { $0.count == 3 })
    precondition(rows[0][1].first?.isTableHeader == true)
    precondition(rows[1][0].first?.style.contains(.stronglyEmphasized) == true)
    precondition(rows[1][1].compactMap(\.link).first?.absoluteString == "https://example.com/")
    precondition(rows[1][1].last?.style.contains(.code) == true)
    precondition(rows[2][0].isEmpty && rows[2][1].map(\.text).joined() == "Left | right")
    precondition(rows[3].allSatisfy(\.isEmpty))
    precondition(rows[4][1].first?.text == "Keep this cell in column two" && rows[4][2].isEmpty)

    // Seek straight into a long table: each bounded fragment must recover the
    // columns without laying out earlier rows or repeating the header.
    let long = "| Key | Value |\n| --- | ---: |\n" + (1...240).map { "| \($0) | Test |\n" }.joined()
    let large = MarkdownSource(data: Data(long.utf8))
    var scan = MarkdownScanner(source: large)
    var parts = [Block]()
    while let next = scan.next() { parts.append(next) }
    precondition(parts.count > 2 && parts.allSatisfy { $0.tableHeader === parts[0].tableHeader })
    let grids = parts.reversed().map { ParsedBlock($0, source: large, references: [:]) }
    precondition(grids.allSatisfy { $0.tableAlignments == [.left, .right] && $0.tableRows.count <= 32 })
    let all = grids.reversed().flatMap(\.tableRows)
    precondition(all.map { $0[0].map(\.text).joined() } == ["Key"] + (1...240).map(String.init))
    precondition(all.dropFirst().allSatisfy { $0[0].first?.isTableHeader == false })

    // An oversized physical row stays selectable as source; do not make a
    // second row from its tail or lose the schema when normal rows resume.
    let oversized = "| Too long | " + String(repeating: "x", count: 4_200) + " | $x$ |\n"
    let wide = MarkdownSource(data: Data(("| Key | Notes | Count |\n| :--- | :---: | ---: |\n"
        + oversized + "| Next | Saved | 3 |\n").utf8))
    var wideScan = MarkdownScanner(source: wide)
    var wideParts: [Block] = []
    while let next = wideScan.next() { wideParts.append(next) }
    let literal = wideParts.filter(\.isLiteral)
    precondition(literal.count > 1 && literal.map { wide.text($0) }.joined() == oversized)
    for block in literal {
        let parsed = ParsedBlock(block, source: wide, references: [:])
        var expected = wide.text(block)
        if expected.last?.isNewline == true { expected.removeLast() }
        precondition(parsed.tableRows.isEmpty && !parsed.hasInlineMath && parsed.spans.count == 1)
        precondition(parsed.spans[0].text == expected && parsed.spans[0].style.isEmpty)
    }
    let rowsBeforeAndAfter = wideParts.filter { !$0.isLiteral }.map { ParsedBlock($0, source: wide, references: [:]) }
    precondition(rowsBeforeAndAfter.count == 2 && rowsBeforeAndAfter.allSatisfy { $0.tableAlignments == [.left, .center, .right] })
    let cells = rowsBeforeAndAfter.flatMap(\.tableRows).map { $0.map { $0.map(\.text).joined() } }
    precondition(cells == [["Key", "Notes", "Count"], ["Next", "Saved", "3"]])
}

@MainActor
func testTableLayout() async throws {
    let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("table-fixture.md")
    let markdown = """
    | Phase | Work |
    | --- | --- |
    | **1. Baseline** | Capture current character dimensions, movement distances, gameplay timing, camera composition and representative combat scenarios. |
    | **2. Import pipeline** | Change the preset and all 26 importers to 28 PPU. Regenerate meshes, root motion, animation curves and layer origins. |

    This block follows the table.

    """ + String(repeating: "\nAnother paragraph.\n", count: 100)
    try Data(markdown.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let reader = ReaderView(frame: NSRect(x: 0, y: 0, width: 1080, height: 720))
    let window = NSWindow(contentRect: reader.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = reader
    defer { reader.cancel(); window.contentView = nil }
    try await reader.load(url)
    let page = (reader.subviews.first as! NSScrollView).documentView!
    func currentTable() -> TableView? { page.subviews.compactMap { ($0 as? BlockView)?.tableView }.first }
    let table = currentTable()!
    let grid = table.subviews.first!
    precondition(!(grid is NSScrollView))
    let button = grid.subviews.compactMap { $0 as? NSButton }.first!
    precondition(button.image != nil && button.imagePosition == .imageOnly && button.state == .off)
    precondition(!table.resizingEnabled && grid.subviews.count == 1)
    var label: NSRect { table.cellFrame(row: 1, column: 0) }
    var work: NSRect { table.cellFrame(row: 1, column: 1) }
    var next: NSRect { table.cellFrame(row: 2, column: 0) }
    precondition(button.frame.minX > table.cellFrame(row: 0, column: 1).maxX)
    let after = page.subviews.first { ($0.subviews.first as? NSTextView)?.string == "This block follows the table." }!
    let automatic = table.columnWidths
    let initialHeight = table.frame.height
    let initialY = after.frame.minY
    precondition(automatic[0] < automatic[1])
    precondition(work.minX > label.maxX && work.height > label.height)
    precondition(work.maxY < next.minY)

    // Exercise hit testing and real AppKit mouse handlers without putting
    // anything on screen or posting input to the user's application.
    func event(_ type: NSEvent.EventType, at x: CGFloat, clicks: Int = 1) -> NSEvent {
        let point = grid.convert(NSPoint(x: x, y: 15), to: nil)
        return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: clicks, pressure: 1)!
    }
    let divider = automatic[0]
    grid.mouseDown(with: event(.leftMouseDown, at: divider))
    grid.mouseDragged(with: event(.leftMouseDragged, at: divider + 90))
    grid.mouseUp(with: event(.leftMouseUp, at: divider + 90))
    precondition(table.columnWidths == automatic)
    button.performClick(nil)
    precondition(table.resizingEnabled && button.state == .on && table.frame.height == initialHeight)
    precondition(grid.subviews.count == 1, "Toggling should not allocate cell views")
    precondition(grid.hitTest(grid.convert(NSPoint(x: divider, y: 15), to: grid.superview)) === grid)
    grid.mouseDown(with: event(.leftMouseDown, at: divider))
    grid.mouseDragged(with: event(.leftMouseDragged, at: 20_000))
    grid.mouseUp(with: event(.leftMouseUp, at: 20_000))
    precondition(abs(table.columnWidths[1] - table.minimumColumnWidth) < 0.1)
    precondition(table.frame.height > initialHeight && after.frame.minY > initialY)
    precondition(work.maxY < next.minY && work.minX > label.maxX)
    grid.mouseDown(with: event(.leftMouseDown, at: table.columnWidths[0], clicks: 2))
    precondition(table.columnWidths == automatic && table.frame.height == initialHeight)
    precondition(after.frame.minY == initialY)

    grid.mouseDown(with: event(.leftMouseDown, at: divider))
    grid.mouseDragged(with: event(.leftMouseDragged, at: divider + 90))
    grid.mouseUp(with: event(.leftMouseUp, at: divider + 90))
    let fraction = table.widthFractions[0]
    button.performClick(nil)
    precondition(!table.resizingEnabled && button.state == .off)
    grid.mouseDown(with: event(.leftMouseDown, at: table.columnWidths[0], clicks: 2))
    precondition(table.widthFractions[0] == fraction)

    button.performClick(nil)
    reader.tablesUseFullWidth = true
    for _ in 0..<100 {
        if let updated = currentTable(), updated !== table { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    let expanded = currentTable()!
    precondition(expanded.resizingEnabled && expanded.frame.width > table.frame.width && after.frame.width == 740)
    precondition(abs(expanded.widthFractions[0] - fraction) < 0.001)
    reader.zoom(by: 1)
    for _ in 0..<100 {
        if currentTable() != nil { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    precondition(abs(currentTable()!.widthFractions[0] - fraction) < 0.001)
    precondition(currentTable()!.resizingEnabled)

    let long = "| Key | Value |\n| --- | --- |\n" + String(repeating: "| ID | Text |\n", count: 120)
    try Data(long.utf8).write(to: url)
    try await reader.load(url)
    // The first fragment is taller than the viewport. The next one must
    // arrive as asynchronous overscan, not delay the first readable table.
    precondition(page.subviews.count == 1 && currentTable()!.frame.height > reader.bounds.height)
    for _ in 0..<200 {
        if page.subviews.count >= 2 { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    let fragments = page.subviews.compactMap { ($0 as? BlockView)?.tableView }
    precondition(fragments.count >= 2 && fragments.allSatisfy { !$0.resizingEnabled })
    let buttons = fragments.flatMap { $0.subviews.first!.subviews }.compactMap { $0 as? NSButton }
    precondition(buttons.count == 1)
    buttons[0].performClick(nil)
    precondition(fragments.allSatisfy(\.resizingEnabled))
    buttons[0].performClick(nil)
    precondition(fragments.allSatisfy { !$0.resizingEnabled })
}

/// NSTextView spins a nested tracking loop. Run this synchronously after the
/// async tests, with mouse-up events local to the test process.
@MainActor
func testTableInteraction() {
    let source = MarkdownSource(data: Data("Phase | Work\n--- | ---\n[Baseline](https://example.org/) | Capture dimensions\n".utf8))
    var scanner = MarkdownScanner(source: source)
    let parsed = ParsedBlock(scanner.next()!, source: source, references: [:])
    let reader = ReaderView(frame: .zero)
    let narrow = TableView(parsed: parsed, width: 120, size: 17, delegate: reader)
    precondition((narrow.subviews.first as? NSScrollView)?.hasHorizontalScroller == true)
    let table = TableView(parsed: parsed, width: 740, size: 17, delegate: reader)
    let window = NSWindow(contentRect: table.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = table
    defer { window.contentView = nil }
    let grid = table.subviews.first!
    func click(column: Int, clicks: Int) {
        let frame = table.cellFrame(row: 1, column: column)
        let point = grid.convert(NSPoint(x: frame.minX + 10, y: frame.minY + 9), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: clicks, pressure: 1)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: true)
        grid.mouseDown(with: event(.leftMouseDown))
    }
    click(column: 1, clicks: 2)
    let views = grid.subviews.compactMap { $0 as? NSTextView }
    precondition(views.count == 1 && views[0].isSelectable && views[0].frame == table.cellFrame(row: 1, column: 1))
    precondition(views[0].selectedRange().length > 0)
    var opened: URL?
    reader.onOpenLink = { opened = $0 }
    click(column: 0, clicks: 1)
    precondition(opened?.host == "example.org")
    table.setTableWidths([0.85, 0.15])
    precondition(views[0].frame == table.cellFrame(row: 1, column: 1))
}
