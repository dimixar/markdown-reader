import Foundation

/// Focused subset checks, not a CommonMark conformance suite.
func testStructure() throws {
    func scan(_ text: String, size: Int = 64) -> (MarkdownSource, [Block], MarkdownScanner) {
        let source = MarkdownSource(data: Data(text.utf8))
        var scanner = MarkdownScanner(source: source, maximumBlockBytes: size)
        var blocks: [Block] = []
        while let block = scanner.next() { blocks.append(block) }
        return (source, blocks, scanner)
    }

    do {
        let (source, blocks, _) = scan("\u{FEFF}---\r\ntitle: Café\r\n---\r\n# Heading\r\n")
        precondition(blocks.map(\.kind) == [.frontMatter, .heading(1)])
        precondition(source.text(blocks[0]).contains("title: Café"))
        precondition(ParsedBlock(blocks[0], source: source, references: [:]).spans.map(\.text).joined().contains("title: Café"))
        precondition(scan("---\nnot yaml\n---\n").1.first?.kind == .rule)
        precondition(scan("---\ntitle: Missing close\n").1.first?.kind == .rule)
        precondition(scan("text\n---\n").1.first?.kind == .heading(2))
        let heading = scan("---\n# Heading: literal\n---\n")
        precondition(heading.1.first?.kind == .rule && heading.2.headings["heading-literal"] != nil)
        precondition(scan("---\n[doc](https://example.com)\n---\n").1.first?.kind == .rule)
        let oversized = "---\nkey: " + String(repeating: "a", count: 100) + "\n---\n"
        precondition(scan(oversized).1.first?.kind == .rule)

        let prose = "---\nNote: Supports arm64.\n\n## Install\nRun make.\n---\n"
        let (_, markdown, index) = scan(prose, size: Block.maximumBytes)
        precondition(markdown.first?.kind == .rule && markdown.contains { $0.kind == .heading(2) })
        precondition(index.headings["install"] == "---\nNote: Supports arm64.\n\n".utf8.count)

        let yaml = "---\ntitle: Release notes\n\n## Install\ntags:\n- install\n- updates\n"
            + "options:\n  enabled: true\ndescription: |\n  Install the arm64 build.\nmode: test\n---\n"
        let (yamlSource, yamlBlocks, yamlIndex) = scan(yaml + "# After\n", size: Block.maximumBytes)
        precondition(yamlBlocks.map(\.kind) == [.frontMatter, .heading(1)])
        precondition(yamlSource.text(yamlBlocks[0]) == yaml && yamlIndex.headings["install"] == nil)
        let literal = ParsedBlock(yamlBlocks[0], source: yamlSource, references: [:])
        precondition(literal.spans.count == 1 && literal.spans[0].text == String(yaml.dropLast()))
    }
    do {
        let (source, blocks, _) = scan("> [!NOTE]\n> First\n> second\n\n> [!UNKNOWN]\n> Literal\n")
        precondition(blocks.map(\.kind) == [.callout, .quote])
        let callout = ParsedBlock(blocks[0], source: source, references: [:])
        precondition(callout.calloutLabel == "Note")
        precondition(!callout.spans.map(\.text).joined().contains("[!NOTE]"))
        let unknown = ParsedBlock(blocks[1], source: source, references: [:])
        precondition(unknown.spans.map(\.text).joined().contains("[!UNKNOWN]"))
        let long = "> [!TIP]\n" + String(repeating: "> A line of quoted text.\n", count: 20)
        let (s, parts, _) = scan(long)
        precondition(parts.count > 1 && parts.allSatisfy { $0.kind == .callout && $0.calloutTitle == "Tip" })
        for title in ["Note", "Important", "Warning", "Caution"] {
            let raw = long.replacingOccurrences(of: "!TIP", with: "!" + title.uppercased())
            let (source, pieces, _) = scan(raw)
            precondition(pieces.count > 1 && pieces.allSatisfy { $0.calloutTitle == title })
            let labels = pieces.compactMap { ParsedBlock($0, source: source, references: [:]).calloutLabel }
            precondition(labels == [title])
        }
        precondition(ParsedBlock(parts[0], source: s, references: [:]).calloutLabel == "Tip")
        precondition(parts.dropFirst().allSatisfy { ParsedBlock($0, source: s, references: [:]).calloutLabel == nil })
    }
    do {
        let nested = scan("- outer\n  - inner\n    - deep\n  continuation\n\n> outer\n> > inner\nlazy line\n")
        precondition(nested.1.map(\.kind) == [.list, .quote])
        precondition(nested.0.text(nested.1[0]).contains("  - inner"))
        precondition(nested.0.text(nested.1[1]).contains("lazy line"))
        let competing = scan("> text\n[ref]: https://example.com\n| A | B |\n| - | - |\n| x | y |\n$$x$$\n")
        precondition(competing.2.references["ref"] == "https://example.com")
        precondition(competing.1.contains { $0.kind == .table })
        precondition(competing.1.contains { $0.graphic == .math })
        let table = scan("| A \\| B | C |\n| --- | --- |\n| x | y |\n")
        precondition(table.1.first?.kind == .table && table.1.first?.tableHeader?.columns == 2)
        let parsed = ParsedBlock(table.1[0], source: table.0, references: [:])
        precondition(parsed.columns == 2 && parsed.tableRows[0][0].map(\.text).joined() == "A | B")
        precondition(scan("| A | B |\n| --- |\n").1.first?.kind != .table)
        precondition(scan("a \\| b\n--- | ---\n").1.first?.kind != .table)
    }
    do {
        let loose = [
            ("- Configure.\n\n    Set **LOG_LEVEL**.\n- Start.", "•  Configure.\n   Set LOG_LEVEL.\n•  Start."),
            ("3. Configure.\n\n    Set **LOG_LEVEL**.\n4. Start.", "3.  Configure.\n    Set LOG_LEVEL.\n4.  Start.")
        ]
        for (markdown, displayed) in loose {
            let (source, blocks, _) = scan(markdown)
            precondition(blocks.map(\.kind) == [.list] && source.text(blocks[0]) == markdown)
            let spans = ParsedBlock(blocks[0], source: source, references: [:]).spans
            precondition(spans.map(\.text).joined() == displayed)
            precondition(spans.filter { $0.style.contains(.stronglyEmphasized) }.map(\.text) == ["LOG_LEVEL"])
        }

        let genuine = "- Configure.\n\n      printf(\"a\")\n- Start."
        let (source, blocks, _) = scan(genuine)
        precondition(blocks.map(\.kind) == [.list, .code, .list] && blocks[1].isIndentedCode)
        precondition(ParsedBlock(blocks[1], source: source, references: [:]).spans.map(\.text).joined() == "  printf(\"a\")")
        let guardCases = [
            "3. Configure.\n\n       printf(\"a\")\n4. Start.", // marker's content indent plus four
            "- Configure.\n\n\n    Set **LOG_LEVEL**.\n- Start.", // more than one blank
            "- Configure.\n  - example\n    8. Inner: code\n\n    Set **LOG_LEVEL**.\n- Start.", // ambiguous nesting
            "- " + String(repeating: "x", count: 42) + "\n\n    Set **LOG_LEVEL**.\n- Start." // exceeds fragment cap
        ]
        for markdown in guardCases { precondition(scan(markdown).1.map(\.kind) == [.list, .code, .list]) }
        precondition(scan("- Configure.\n\n    printf(\"a\")").1.map(\.kind) == [.list, .code])
    }
    do {
        let text = "```Swift\r\nhello\r\n```\r\n```\n```\n```python\n" + String(repeating: "x", count: 100)
        let (source, blocks, scanner) = scan(text)
        let fences = blocks.filter { $0.kind == .code }
        let first = scanner.fence(for: fences[0])!
        precondition(first.language == "swift" && first.isClosed && first.isComplete)
        precondition(source.text(first.bodyRange) == "hello\r\n")
        let empty = scanner.fence(for: fences[1])!
        precondition(empty.bodyRange.isEmpty && empty.isClosed && empty.language == nil)
        let last = scanner.fence(for: fences.last!)!
        precondition(last.language == "python" && !last.isClosed && last.isComplete)
        precondition(source.text(last.bodyRange) == String(repeating: "x", count: 100))
    }
    do {
        let text = "    first\r\n\tsecond\r  \tthird\n    fourth\r\n"
        let (source, blocks, _) = scan(text)
        precondition(blocks.count == 1 && blocks[0].isIndentedCode)
        precondition(source.text(blocks[0]) == text)
        precondition(ParsedBlock(blocks[0], source: source, references: [:]).spans.map(\.text).joined()
                     == "first\r\nsecond\rthird\nfourth")

        let head = String(repeating: "x", count: 60)
        let long = "    " + head + "    inside the same line\r\n\tfresh line\r\n"
        let (splitSource, split, _) = scan(long)
        precondition(split.count == 2 && split.allSatisfy(\.isIndentedCode))
        precondition(!split[0].startsMidLine && split[1].startsMidLine)
        precondition(split.map { splitSource.text($0) }.joined() == long)
        precondition(split.map { ParsedBlock($0, source: splitSource, references: [:]).spans.map(\.text).joined() }
                     == [head, "    inside the same line\r\nfresh line"])

        let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("structure-indented-code.md")
        defer { try? FileManager.default.removeItem(at: url) }
        let fileHead = String(repeating: "x", count: Block.maximumBytes - 4)
        try Data(("    " + fileHead + "    tail\r\n\tfresh\r    final\n").utf8).write(to: url)
        let file = try SourceFile(url: url)
        var scanner = MarkdownScanner(file: file)
        let first = try scanner.scanBatch(maximumBytes: 64, maximumBlocks: 1)
        let next = try scanner.scanBatch(maximumBytes: 64, maximumBlocks: 1)
        precondition(first.blocks.count == 1 && next.blocks.count == 1 && next.isAtEnd)
        let follower = next.blocks[0]
        precondition(follower.isIndentedCode && follower.isContinuation && follower.startsMidLine)
        let body = try file.fragment(for: follower)
        precondition(ParsedBlock(follower, source: body, references: [:]).spans.map(\.text).joined()
                     == "    tail\r\nfresh\rfinal")
    }
    do {
        let definitions = #"""
        [int\[\]]: types.md
        [a\[b]: open.md
        [a\]b]: close.md
        [Mixed\]   CASE]: mixed.md
        [x\\]: even.md
        [x\\\]y]: odd.md
        [a\]b]: wrong.md
        [plain]: ordinary.md
        """#
        let prose = #"""
        [types][int\[\]] [a\[b] [a\]b][] [mixed\] case] [x\\] [x\\\]y] \[plain] \\[plain] `[a\]b]` [direct](direct.md)
        """#
        let links = ["types.md", "open.md", "close.md", "mixed.md", "even.md", "odd.md", "ordinary.md", "direct.md"]
        func destinations(_ parsed: ParsedBlock) -> [String] { parsed.spans.compactMap { $0.link?.relativeString } }
        func checkResolved(_ parsed: ParsedBlock) {
            precondition(destinations(parsed) == links)
            precondition(parsed.spans.contains { $0.text.contains("[plain]") && $0.link == nil })
            precondition(parsed.spans.contains { $0.style.contains(.code) && $0.text == #"[a\]b]"# && $0.link == nil })
        }
        let (source, blocks, early) = scan(definitions + "\n\n" + prose, size: Block.maximumBytes)
        precondition(blocks.count == 1)
        checkResolved(ParsedBlock(blocks[0], source: source, references: early.references))
        let (missingSource, missing, _) = scan(#"[missing\]label]"#)
        let literal = ParsedBlock(missing[0], source: missingSource, references: early.references)
        precondition(destinations(literal).isEmpty && literal.spans.map(\.text).joined() == "[missing]label]")

        let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("structure-reference-late.md")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data((prose + "\n\n" + definitions).utf8).write(to: url)
        let file = try SourceFile(url: url)
        var late = MarkdownScanner(file: file)
        let prefix = try late.scanBatch(maximumBytes: 64, maximumBlocks: 1)
        precondition(prefix.blocks.count == 1 && late.references.isEmpty && !prefix.isAtEnd)
        let block = prefix.blocks[0]
        let fragment = try file.fragment(for: block)
        let unresolved = ParsedBlock(block, source: fragment, references: late.references)
        precondition(unresolved.mayUseReferences && destinations(unresolved) == ["direct.md"])
        while !(try late.scanBatch(maximumBytes: 64, maximumBlocks: 1)).isAtEnd { }
        checkResolved(ParsedBlock(block, source: fragment, references: late.references))
    }
    do {
        // Force rolling-window boundaries and a saturated descriptor budget.
        let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("structure-window.md")
        defer { try? FileManager.default.removeItem(at: url) }
        let body = String(repeating: "line\r\n", count: 16_000)
        let text = "```python\r\n" + body + "```\r\n```unknown-" + String(repeating: "a", count: 60) + "\nx\n```\n"
        try Data(text.utf8).write(to: url)
        var limits = MarkdownScanner.IndexLimits()
        limits.fences = 1
        var scanner = MarkdownScanner(file: try SourceFile(url: url), limits: limits)
        var blocks: [Block] = []
        var observedIncomplete = false
        while true {
            let batch = try scanner.scanBatch(maximumBytes: 127, maximumBlocks: 2)
            blocks.append(contentsOf: batch.blocks)
            observedIncomplete = observedIncomplete || scanner.fences.contains { !$0.isComplete }
            if batch.isAtEnd { break }
        }
        precondition(observedIncomplete && scanner.incompleteMetadata.contains(.fences))
        let first = scanner.fence(for: blocks[0])!
        precondition(first.isComplete && first.isClosed && first.bodyRange.count == body.utf8.count)
        precondition(scanner.fence(for: blocks.last!) == nil)
    }
}
