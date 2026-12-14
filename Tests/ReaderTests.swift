import AppKit

@main
struct ReaderTests {
    @MainActor static func main() async throws {
        try testScanner()
        testHeights()
        testParsing()
        testTableParsing()
        _ = NSApplication.shared
        try await testTableLayout()
        try await testViewport()
        try await testGraphicIntegration()
        testGraphicViews()
        testTableInteraction()
        print("Reader tests passed")
    }

    private static func testHeights() {
        let blocks = (0..<500).map { Block(range: $0..<$0+1, kind: .paragraph) }
        var layout = BlockLayout(blocks: blocks)
        var y: CGFloat = 0
        for i in blocks.indices {
            let height = CGFloat(i % 30 + 1)
            layout.measure(i, height: height)
            precondition(layout.top(of: i) == y)
            precondition(layout.index(at: y) == i)
            precondition(layout.index(at: y + height - 0.1) == i)
            y += height
        }
        precondition(layout.height == y)
        let stationary = layout.demand(top: y / 2, height: 300)
        let downward = layout.demand(top: y / 2, height: 300, movement: 150)
        let upward = layout.demand(top: y / 2, height: 300, movement: -150)
        precondition(downward.upperBound > stationary.upperBound && upward.lowerBound < stationary.lowerBound)
        precondition(layout.index(at: -1) == 0 && layout.index(at: y + 100) == 499)
        layout.measure(250, height: 8_000)
        let range = layout.demand(top: layout.top(of: 250) + 1_000, height: 500)
        precondition(range == 249..<252, "Even very tall content needs both neighboring objects")
        precondition(BlockLayout().demand(top: 0, height: 500).isEmpty)
    }

    private static func testParsing() {
        let raw = """
        # Heading

        [External][DOCS] **bold** `code` [jump](#heading) [other](../file.md)

        - first
        - second

        ```swift
        **not bold**
        ```

        | Language | Project |
        | -------- | ------- |
        | Swift    | Reader  |

        [docs]: https://example.com/
        """
        let source = MarkdownSource(data: Data(raw.utf8))
        var scanner = MarkdownScanner(source: source)
        var blocks = [Block]()
        while let block = scanner.next() { blocks.append(block) }
        let parsed = blocks.map { ParsedBlock($0, source: source, references: scanner.references) }
        precondition(parsed.count == 5)
        precondition(parsed[0].spans.first?.text == "Heading")
        let spans = parsed[1].spans
        precondition(spans.compactMap { $0.link?.relativeString } == ["https://example.com/", "#heading", "../file.md"])
        precondition(spans.contains { $0.style.contains(.stronglyEmphasized) })
        precondition(spans.contains { $0.style.contains(.code) })
        precondition(parsed[2].spans.map(\.text).joined().contains("\n•"))
        precondition(parsed[3].spans.first?.text == "**not bold**")
        precondition(parsed[4].columns == 2)
    }

    /// Run real TextKit layout without opening a window, changing a default, or
    /// registering an extension. No test fixture is written outside the build dir.
    @MainActor private static func testViewport() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let url = directory.appendingPathComponent("viewport-fixture.md")
        let paragraph = "A **short** paragraph with a [link](https://example.org/) and `inline code`.\n\n"
        let raw = "# Start\n\n[reference][far]\n\n" + String(repeating: paragraph, count: 150_000)
            + "# Destination\n\n" + String(repeating: paragraph, count: 100) + "[far]: https://example.org/\n"
        try Data(raw.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let reader = ReaderView(frame: NSRect(x: 0, y: 0, width: 820, height: 600))
        let start = ContinuousClock.now
        try await reader.load(url)
        let first = start.duration(to: .now)
        let scroll = reader.subviews.first as! NSScrollView
        let page = scroll.documentView!
        func visibleText() -> [NSTextView] {
            page.subviews.compactMap { $0.subviews.first as? NSTextView }
        }
        precondition(visibleText().contains { $0.string == "Start" })
        precondition((3..<80).contains(page.subviews.count))
        let firstText = visibleText()[0]
        var opened: URL?
        reader.onOpenLink = { opened = $0 }
        _ = reader.textView(firstText, clickedOnLink: "nearby.md#title", at: 0)
        precondition(opened?.path == directory.appendingPathComponent("nearby.md").path)
        precondition(opened?.fragment == "title")
        opened = nil
        _ = reader.textView(firstText, clickedOnLink: URL(string: "#destination")!, at: 0)
        precondition(opened == nil, "An internal jump must not leave the reader")
        for _ in 0..<500 {
            if visibleText().contains(where: { $0.string == "Destination" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(visibleText().contains { $0.string == "Destination" })
        precondition(scroll.contentView.bounds.minY > 1_000_000)
        precondition(page.subviews.count < 80)
        print("\(raw.utf8.count) bytes: initial viewport \(first), far jump + indexing \(start.duration(to: .now)), \(page.subviews.count) active fragments")
        // Simulate a scrollbar drag rather than an application-initiated jump.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: page.frame.height / 2))
        scroll.reflectScrolledClipView(scroll.contentView)
        for _ in 0..<100 {
            let viewport = scroll.contentView.bounds
            if page.subviews.contains(where: { $0.frame.intersects(viewport) }),
               page.subviews.contains(where: { $0.frame.maxY <= viewport.minY }),
               page.subviews.contains(where: { $0.frame.minY >= viewport.maxY }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let viewport = scroll.contentView.bounds
        precondition(page.subviews.contains { $0.frame.intersects(viewport) })
        precondition(page.subviews.contains { $0.frame.maxY <= viewport.minY })
        precondition(page.subviews.contains { $0.frame.minY >= viewport.maxY })
        precondition(page.subviews.count < 80)
        reader.zoom(by: 1)
        reader.jump(to: "start")
        for _ in 0..<100 {
            if visibleText().contains(where: { $0.string == "reference" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(visibleText().contains { $0.string == "reference" })
        reader.cancel()
        precondition(page.subviews.isEmpty)

        let preview = PreviewViewController()
        try await preview.preparePreviewOfFile(at: url)
        let previewScroll = preview.view.subviews.first as! NSScrollView
        let fragments = previewScroll.documentView!.subviews
        precondition((3..<80).contains(fragments.count))
        precondition(fragments.contains { ($0.subviews.first as? NSTextView)?.string == "Start" })
        preview.viewDidDisappear()
        precondition(previewScroll.documentView!.subviews.isEmpty)
    }
}
