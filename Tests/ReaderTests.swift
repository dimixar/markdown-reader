import AppKit

@main
struct ReaderTests {
    @MainActor static func main() async throws {
        try testScanner()
        try await testSourceFile(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        testHeights()
        testParsing()
        try testStructure()
        try testInlineMath()
        testReferenceExpansionBudget()
        testTableParsing()
        _ = NSApplication.shared
        try await testCode()
        try await testFeatureIntegration()
        await testPreparedText()
        await testTextViewReuse()
        try await testTableLayout()
        try await testTableMathIntegration()
        try await testLinkedHeadings()
        try await testViewport()
        try await testViewportScheduling()
        try await testGraphicIntegration()
        try await testLocalImages(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        try await testImageIntegration()
        try await testGraphicZoom()
        testGraphicViews()
        try await testTableMath()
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

    private static func testReferenceExpansionBudget() {
        // Each candidate adds 1 KiB including Markdown syntax. The first 64
        // fit exactly; resolving the next one would exceed the fragment budget.
        let labels = (1000...1064).map(String.init)
        let raw = "[1000] " + labels.map { "[\($0)]" }.joined(separator: " ")
        let prefix = "https://example.org/"
        let padding = 1024 - "\n\n[1000]: <\(prefix)1000>".utf8.count
        let base = prefix + String(repeating: "a", count: padding)
        let references = Dictionary(uniqueKeysWithValues: labels.map { ($0, base + $0) })
        let source = MarkdownSource(data: Data(raw.utf8))
        let block = Block(range: 0..<raw.utf8.count, kind: .paragraph)
        let parsed = ParsedBlock(block, source: source, references: references)
        let links = parsed.spans.compactMap { $0.link?.absoluteString }
        precondition(links.count == 65 && links[0] == links[1] && links.last == base + "1063")
        precondition(parsed.spans.map(\.text).joined().hasSuffix("[1064]"))

        // A non-fitting multibyte destination must not consume the 1 KiB left
        // for a later short reference. Character-count budgeting would let it in.
        let mixed = labels.prefix(63).map { "[\($0)]" }.joined(separator: " ") + " [big] [small]"
        var destinations = references
        destinations["big"] = prefix + String(repeating: "é", count: 512)
        destinations["small"] = prefix + "ok"
        let mixedBlock = Block(range: 0..<mixed.utf8.count, kind: .paragraph)
        let other = ParsedBlock(mixedBlock, source: MarkdownSource(data: Data(mixed.utf8)), references: destinations)
        precondition(other.spans.map(\.text).joined().hasSuffix("[big] small"))
        precondition(other.spans.last?.link?.absoluteString == prefix + "ok")
    }

    @MainActor private static func testPreparedText() async {
        let owner = ReaderView(frame: .zero)
        for (markdown, expected) in [("# Caption", "Caption"),
                                     ("**_Café_** العربية 翻訳 🧭", "Café العربية 翻訳 🧭"),
                                     ("[ref]: https://example.org/doc\n\n[reference][ref]", "reference"),
                                     ("<https://example.org/doc>", "https://example.org/doc"),
                                     ("**Bold** _italic_ `code` [jump](#caption) 👩🏽‍💻", "Bold italic code jump 👩🏽‍💻"),
                                     ("> A long line with a soft break\n> and a follow-up.", "A long line with a soft break and a follow-up.")] {
            let item = await Task.detached {
                let source = MarkdownSource(data: Data(markdown.utf8))
                var scanner = MarkdownScanner(source: source)
                let request = BlockPreparation(index: 0, block: scanner.next()!, cached: nil, width: 168,
                                               size: 17, widths: nil, graphic: nil)
                return request.prepare(source: source, definitions: scanner.references)
            }.value
            let prepared = item.textLayout!
            let view = BlockView(block: item.request.block, parsed: item.parsed, width: 168,
                                 size: 17, delegate: owner, textLayout: prepared)
            let text = view.subviews.first as! NSTextView
            precondition(text.delegate === owner && text.isSelectable && !text.isEditable && text.string == expected)
            let container = text.textContainer!
            let layout = text.layoutManager!
            precondition(!layout.backgroundLayoutEnabled && text.frame.width == prepared.style.innerWidth)
            precondition(layout.usedRect(for: container).height <= text.frame.height)
            if expected == "reference" || expected.hasPrefix("https:") {
                let link = text.textStorage?.attribute(.link, at: 0, effectiveRange: nil) as? URL
                precondition(link?.absoluteString == "https://example.org/doc")
                precondition(text.linkTextAttributes?[.cursor] as? NSCursor == NSCursor.pointingHand)
            } else if expected.contains("jump") {
                let range = (expected as NSString).range(of: "jump")
                let link = text.textStorage?.attribute(.link, at: range.location, effectiveRange: nil) as? URL
                precondition(link?.relativeString == "#caption")
                text.setSelectedRange(range)
                precondition(view.hasSelection && text.selectedRange() == range)
            }
        }
    }

    @MainActor private static func testTextViewReuse() async {
        let owner = ReaderView(frame: .zero)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 250, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: true)
        var shell: ReaderTextView?
        weak var previousStorage: NSTextStorage?
        for i in 0..<18 {
            let linked = i % 3 == 2
            let expected = i % 3 == 0 ? String(repeating: "Café 🧭 翻訳 ", count: 15) : "short \(i)"
            let block = Block(range: 0..<expected.utf8.count, kind: i % 3 == 0 ? .code : .paragraph)
            let prepared = await Task.detached {
                var span = ParsedBlock.Span(text: expected)
                if linked { span.link = URL(string: "https://example.org/\(i)") }
                return PreparedText([span], block: block, width: 168, size: 17)
            }.value
            autoreleasepool {
                precondition(previousStorage == nil, "A recycled view retained old storage")
                let text = prepared.makeView(delegate: owner, reusing: { shell })
                if let shell { precondition((text === shell) == !linked) }
                let container = text.textContainer!
                let storage = text.textStorage!
                let layout = text.layoutManager!
                precondition(container.textView === text && layout.textStorage === storage)
                precondition(text.string == expected && text.delegate === owner)
                precondition(text.selectedRange() == NSRange(location: 0, length: 0))
                precondition((storage.attribute(.link, at: 0, effectiveRange: nil) != nil) == linked)
                precondition(text.frame.width == prepared.style.innerWidth && text.isSelectable && !text.isEditable)
                let image = NSImage(size: text.frame.size)
                image.lockFocus()
                text.draw(text.bounds)
                image.unlockFocus()
                precondition(layout.usedRect(for: container).height <= text.frame.height)
                precondition((text.frame.height > 100) == (i % 3 == 0))
                if linked {
                    precondition(prepared.detachView() == nil, "Linked text cannot enter a plain shell pool")
                    return
                }
                text.setSelectedRange(NSRange(location: 0, length: 2))
                precondition(prepared.detachView() == nil, "Never recycle a selected view")
                text.setSelectedRange(NSRange(location: 2, length: 0))
                if i == 16 {
                    window.contentView?.addSubview(text)
                    precondition(window.makeFirstResponder(text) && window.firstResponder === text)
                    precondition(prepared.detachView() == nil)
                    window.makeFirstResponder(nil)
                    text.removeFromSuperview()
                    precondition(prepared.detachView() == nil, "Previously focused views must retire")
                    shell = nil
                    return
                }
                previousStorage = storage
                shell = prepared.detachView()
                precondition(shell === text && text.delegate == nil && container.textView == nil)
                precondition(text.textContainer == nil && text.superview == nil)
            }
        }
    }

    @MainActor private static func testLinkedHeadings() async throws {
        // Keep simple label text and paired emphasis, but never remove part
        // of a destination when a later construct makes the title ambiguous.
        for (markdown, slug) in [
            ("  [Café 你好](données.md)  \r\n===\r\n", "café-你好"),
            ("# [foo_bar](guide.md) ##", "foo_bar"),
            ("# [Cost $5](guide.md)", "cost-5"),
            ("# [_private](guide.md)", "_private"),
            ("# [___private](guide.md)", "___private"),
            ("# [__init_](guide.md)", "__init_"),
            ("# [__init__](guide.md)", "init"),
            ("# [_private](a) and [_public_](b)", "_private-and-public"),
            ("# foo_bar", "foo_bar"),
            ("# [Install](guide.md", "installguidemd"),
            ("# [Install](guide.md \"Title\")", "installguidemd-title"),
            ("# [Install [now]](guide.md)", "install-nowguidemd"),
            ("# `[Install](guide.md)`", "installguidemd"),
            (#"# \[Install](guide.md)"#, "installguidemd"),
            (#"# [Install](guide\).md)"#, "installguidemd"),
            ("# See [Install](guide.md)", "see-install"),
            ("# See [Install](guide.md) and [Setup](setup.md)", "see-install-and-setup"),
            ("# _Install_ [the **tool**](setup.md)", "install-the-tool"),
            ("# [hello_world](guide.md) and `use_me`", "hello_world-and-use_me"),
            ("[_Café_](c.md) and [你好](n.md)\r\n===\r\n", "café-and-你好"),
            ("# (_Install_): __foo_bar__!", "install-foo_bar"),
            ("# [Read](guide.md) `$x$ [a](b)` $x_i$", "read-x-ab-x_i"),
            (#"# \_raw\_"#, "_raw_"),
            ("# ![pic](image.png)", "picimagepng"),
            ("# [A](one) then [B][id]", "aone-then-bid"),
            ("# [A](one) then [B](unfinished", "aone-then-bunfinished"),
            ("# [A](one) then _unfinished", "aone-then-_unfinished"),
            ("# [A](one) then `unfinished", "aone-then-unfinished"),
            ("# [A](one) then [B](two(nested))", "aone-then-btwonested"),
            ("# [ ](guide.md)", "guidemd"),
            ("# [🎉](guide.md)", "guidemd"),
            ("# [_🎉_](guide.md)", "__guidemd"),
            ("# [__🎉__](guide.md)", "____guidemd"),
            ("# _🎉_", "__")
        ] {
            var scanner = MarkdownScanner(source: MarkdownSource(data: Data(markdown.utf8)))
            _ = scanner.next()
            precondition(scanner.headings == [slug: 0], markdown)
        }

        // A fragment ending in ')' is not necessarily the end of the heading.
        let path = String(repeating: "a", count: 57)
        let partial = MarkdownSource(data: Data("# [X](\(path)) more text".utf8))
        var split = MarkdownScanner(source: partial, maximumBlockBytes: 64)
        _ = split.next()
        precondition(split.headings == ["x" + path: 0])

        let filler = String(repeating: "Filler.\n\n", count: 120)
        let prefix = "[second](#install-1)\n\n"
        let first = "# [Install](guide.md) ##\n\n" + filler
        let second = "Install\n=======\n\n" + filler
        let original = prefix + first + second + "# Install-1\n\n" + filler
        let mixed = "# _Install_ [the **tool**](setup.md)\n\n" + filler
        let markdown = original + mixed + "Install the tool\n================\n"
        let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("linked-headings.md")
        try Data(markdown.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try SourceFile(url: url)
        var scan = MarkdownScanner(file: file)
        let opening = try scan.scanBatch(maximumBytes: 128 * 1024, maximumBlocks: 96)
        precondition(!opening.isAtEnd && scan.headings == ["install": prefix.utf8.count])
        while true {
            if try scan.scanBatch(maximumBytes: 127, maximumBlocks: 8).isAtEnd { break }
        }
        let secondOffset = prefix.utf8.count + first.utf8.count
        precondition(scan.headings == ["install": prefix.utf8.count, "install-1": secondOffset,
                                       "install-1-1": secondOffset + second.utf8.count,
                                       "install-the-tool": original.utf8.count,
                                       "install-the-tool-1": original.utf8.count + mixed.utf8.count])
        // First key + base (7 + 7) and the numbered duplicate (9) fit exactly.
        var capped = MarkdownScanner(file: file, limits: .init(headingBytes: 23))
        _ = try capped.scanBatch(maximumBytes: 128 * 1024, maximumBlocks: 512)
        precondition(capped.headings == ["install": prefix.utf8.count, "install-1": secondOffset])
        precondition(capped.incompleteMetadata == [.headings])

        let reader = ReaderView(frame: NSRect(x: 0, y: 0, width: 820, height: 600))
        defer { reader.cancel() }
        try await reader.load(url)
        let scroll = reader.subviews.first as! NSScrollView
        func visible(_ value: String) -> NSTextView? {
            scroll.documentView!.subviews.first {
                $0.frame.intersects(scroll.contentView.bounds) && ($0.subviews.first as? NSTextView)?.string == value
            }?.subviews.first as? NSTextView
        }
        // In each duplicate pair only the first heading carries an outbound link.
        func waitForHeading(_ value: String, destination: String?) async throws {
            for _ in 0..<600 {
                if reader.isIndexComplete, let storage = visible(value)?.textStorage {
                    let link = (0..<storage.length).compactMap {
                        storage.attribute(.link, at: $0, effectiveRange: nil) as? URL
                    }.first
                    if link?.relativeString == destination { return }
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            preconditionFailure("Did not reach the expected \(value) heading")
        }
        let link = visible("second")!
        let target = link.textStorage!.attribute(.link, at: 0, effectiveRange: nil) as! URL
        precondition(reader.textView(link, clickedOnLink: target, at: 0))
        try await waitForHeading("Install", destination: nil)
        reader.jump(to: "install")
        try await waitForHeading("Install", destination: "guide.md")
        reader.jump(to: "install-the-tool")
        try await waitForHeading("Install the tool", destination: "setup.md")
        reader.jump(to: "install-the-tool-1")
        try await waitForHeading("Install the tool", destination: nil)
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
