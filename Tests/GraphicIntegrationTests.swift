import AppKit

@MainActor
func testGraphicIntegration() async throws {
    let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("graphics-fixture.md")
    let document = #"""
    # Native graphics

    ```mermaid
    flowchart LR
    A[Markdown] --> B{Block type}
    B --> C[Diagram]
    B --> D[Equation]
    ```

    This stays anchored.

    $$\int_{0}^{1}x^2\,dx = \frac{1}{3}$$

    Inline $x^2$ and $\sqrt{a_b}$, literal `$raw$` and prices $9 and $12.

    ```math
    \frac{1}{
    ```

    ```mermaid
    flowchart TD
    A --> [
    ```

    """# + String(repeating: "\nOther paragraph.\n", count: 100)
    try Data(document.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let reader = ReaderView(frame: NSRect(x: 0, y: 0, width: 820, height: 800))
    let window = NSWindow(contentRect: reader.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = reader
    defer { reader.cancel(); window.contentView = nil }
    let scroll = reader.subviews.first as! NSScrollView
    let page = scroll.documentView!
    var blocks: [BlockView] { page.subviews.compactMap { $0 as? BlockView } }
    var graphics: [GraphicView] { blocks.compactMap(\.graphicView).sorted { $0.superview!.frame.minY < $1.superview!.frame.minY } }
    var texts: [NSTextView] { blocks.compactMap { $0.subviews.first as? NSTextView } }
    var overlay: GraphicPreview? { reader.subviews.compactMap { $0 as? GraphicPreview }.first }
    try await reader.load(url)
    precondition(!graphics.isEmpty)
    let placeholder = graphics[0].superview!
    let anchor = texts.first { $0.string == "This stays anchored." }!.superview!
    scroll.contentView.scroll(to: NSPoint(x: 0, y: placeholder.frame.minY + 10))
    let initialY = anchor.frame.minY - scroll.contentView.bounds.minY
    for _ in 0..<500 {
        if !blocks.contains(where: \.awaitingGraphic) { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    precondition(!blocks.contains(where: \.awaitingGraphic), "Graphics must finish or fall back")
    precondition(graphics.count == 2 && graphics.allSatisfy { !$0.imageFrame.isEmpty }, "Valid diagram and equation must render")
    precondition(texts.contains { $0.string.contains("A --> [") } && texts.contains { $0.string == #"\frac{1}{"# })
    precondition(abs(anchor.frame.minY - scroll.contentView.bounds.minY - initialY) <= 1, "Replacement moved following text")
    let inline = texts.first { $0.string.hasPrefix("Inline ") }!
    let storage = inline.textStorage!
    var attachments = [Int]()
    storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
        if value is EquationAttachment { attachments.append(range.location) }
    }
    precondition(attachments.count == 2 && inline.string.contains("$raw$") && inline.string.contains("$9 and $12"))
    _ = reader.textView(inline, clickedOnLink: "equation:expand", at: attachments[0])
    precondition(overlay != nil)
    overlay?.cancelOperation(nil)
    for graphic in graphics {
        let origin = scroll.contentView.bounds.origin
        let button = graphic.subviews.compactMap { $0 as? NSButton }.first!
        button.performClick(nil)
        let preview = overlay!
        precondition(preview.frame == reader.bounds && preview.imageFrame.width > graphic.imageFrame.width)
        reader.zoom(by: 1)
        preview.cancelOperation(nil)
        precondition(overlay == nil && origin == scroll.contentView.bounds.origin)
    }
    // Don't retain the old window, cached render or in-flight completion across a reload.
    try await reader.load(url)
    try Data("# Replacement\n".utf8).write(to: url)
    try await reader.load(url)
    try await Task.sleep(for: .milliseconds(60))
    precondition(graphics.isEmpty && texts.map(\.string) == ["Replacement"])
    let source = MarkdownSource(data: Data(#"Cost \$3, `$x$`, [link](https://example.org/$abc$), $a_b+c_d$."#.utf8))
    var scan = MarkdownScanner(source: source)
    let parsed = ParsedBlock(scan.next()!, source: source, references: [:])
    precondition(parsed.spans.compactMap(\.math) == ["a_b+c_d"])
    precondition(parsed.spans.compactMap(\.link).first?.absoluteString == "https://example.org/$abc$")
    await testReferenceGraphicsInvalidation()
}

@MainActor private func testReferenceGraphicsInvalidation() async {
    func parse(_ raw: String, references: [String: String] = [:]) -> ParsedBlock {
        let source = MarkdownSource(data: Data(raw.utf8))
        var scan = MarkdownScanner(source: source)
        return ParsedBlock(scan.next()!, source: source, references: references)
    }
    func render(_ pipeline: GraphicPipeline, _ index: Int, _ parsed: ParsedBlock) async {
        precondition(pipeline.activeIndex == nil && !pipeline.hasResult(index))
        await withCheckedContinuation { (complete: CheckedContinuation<Void, Never>) in
            pipeline.start(index, parsed: parsed, kind: nil, width: 700, size: 17, dark: false) { complete.resume() }
        }
    }
    let early = parse("$x[i]$y$"), late = parse("$x[i]$y$", references: ["i": "/x"])
    let stable = parse("$z$"), badReference = parse("$x[i]{$"), badStable = parse("$z{$")
    precondition(early.spans.compactMap(\.math) == ["x[i]"] && late.spans.compactMap(\.math) == ["y"])
    let pipeline = GraphicPipeline(), other = GraphicPipeline()
    defer { pipeline.endDocument(); other.endDocument() }
    await render(pipeline, 0, early)
    await render(pipeline, 1, stable)
    await render(pipeline, 2, badReference)
    await render(pipeline, 3, badStable)
    await render(other, 0, early)
    guard case .inline(let old) = pipeline.result(0), old["x[i]"] != nil,
          case .inline = pipeline.result(1), case .source = pipeline.result(2),
          case .source = pipeline.result(3) else { preconditionFailure("Expected cached math and source negatives") }

    // No yield between scheduling and invalidation: the old request must
    // neither publish nor clear the next request at the same index.
    pipeline.start(4, parsed: early, kind: nil, width: 700, size: 17, dark: false) {
        preconditionFailure("Invalidated math reached publication")
    }
    precondition(pipeline.activeIndex == 4)
    pipeline.invalidateReferenceMath()
    precondition(pipeline.activeIndex == nil && !pipeline.hasResult(4))
    precondition(!pipeline.hasResult(0) && !pipeline.hasResult(2))
    precondition(pipeline.hasResult(1) && pipeline.hasResult(3) && other.hasResult(0))
    await render(pipeline, 4, late)
    await render(pipeline, 0, late)
    for i in [0, 4] {
        guard case .inline(let fresh) = pipeline.result(i), fresh["y"] != nil, fresh["x[i]"] == nil else {
            preconditionFailure("The late definition must produce the new equation")
        }
    }
    await withCheckedContinuation { (complete: CheckedContinuation<Void, Never>) in
        pipeline.start(5, parsed: stable, kind: nil, width: 700, size: 17, dark: false) { complete.resume() }
        pipeline.invalidateReferenceMath()
        precondition(pipeline.activeIndex == 5, "Unrelated math must keep its active slot")
    }
    precondition(pipeline.hasResult(5))
}
