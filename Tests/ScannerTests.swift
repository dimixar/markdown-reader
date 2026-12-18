import Foundation

/// Standalone checks; the integration test runner calls this function.
func testScanner() throws {
    func collect(_ text: String, limit: Int = Block.maximumBytes)
        -> (source: MarkdownSource, blocks: [Block], scanner: MarkdownScanner) {
        let source = MarkdownSource(data: Data(text.utf8))
        var scanner = MarkdownScanner(source: source, maximumBlockBytes: limit)
        var blocks: [Block] = []
        var previousOffset = -1
        while let block = scanner.next() {
            precondition(scanner.offset > previousOffset, "Scanner must always advance")
            previousOffset = scanner.offset
            if block.graphic == nil {
                precondition(block.range.count <= limit, "An ordinary descriptor exceeded the fragment budget")
                if block.kind == .code { precondition(block.lineCount <= 40) }
            } else {
                precondition(block.kind == .code && !block.isContinuation && !block.continues && !block.isIndentedCode)
            }
            precondition(block.range.lowerBound >= 0 && block.range.upperBound <= source.data.count)
            precondition(block.lineCount >= 0)
            blocks.append(block)
            precondition(blocks.count <= source.data.count + 1, "Scanner failed to terminate")
        }
        precondition(scanner.offset == source.data.count, "Scanner must consume the entire source")
        return (source, blocks, scanner)
    }

    do {
        let result = collect("")
        precondition(result.blocks.isEmpty)
        let whitespace = collect(" \t\r\n\n   \n")
        precondition(whitespace.blocks.isEmpty)
    }

    do {
        let text = "# Introduction\n\nA **small** paragraph.\nA second line.\n\n## Introduction\n\n# Introduction-1\n\n# Introduction\n"
        let result = collect(text)
        precondition(result.blocks.map(\.kind) == [.heading(1), .paragraph, .heading(2), .heading(1), .heading(1)])
        precondition(result.blocks[1].lineCount == 2)
        precondition(result.source.text(result.blocks[1]) == "A **small** paragraph.\nA second line.\n")
        precondition(result.scanner.headings["introduction"] == 0)
        precondition(result.scanner.headings["introduction-1"] != nil)
        precondition(result.scanner.headings["introduction-1-1"] != nil)
        precondition(result.scanner.headings["introduction-2"] != nil)
    }

    do {
        let result = collect("First title\n===========\n\nSecond title\n------------\n\n---\n\n* * *\n\n___\n")
        precondition(result.blocks.map(\.kind) == [.heading(1), .heading(2), .rule, .rule, .rule])
        precondition(result.scanner.headings["first-title"] == 0)
        precondition(result.scanner.headings["second-title"] != nil)
    }

    do {
        let result = collect("# Café 你好! ##\n#No heading\n\n####### Not a heading\n")
        precondition(result.blocks.first?.kind == .heading(1))
        precondition(result.scanner.headings["café-你好"] == 0)
        precondition(result.scanner.headings.count == 1)
    }

    do {
        let text = "\u{FEFF}# BOM\r\n\r\nParagraph\r\nline two\r\n"
        let result = collect(text)
        precondition(result.scanner.headings["bom"] == 3)
        precondition(result.blocks.map(\.kind) == [.heading(1), .paragraph])
        precondition(result.blocks[1].lineCount == 2)
        precondition(result.source.text(result.blocks[1]) == "Paragraph\r\nline two\r\n")
    }

    do {
        let text = "[Docs]: https://example.com/docs \"Documentation\"\n[ docs ]: https://wrong.example\n[Other]:\n  <../Other File.md>\n  \"Optional title\"\n\nA [link][docs].\n"
        let result = collect(text)
        precondition(result.scanner.references["docs"] == "https://example.com/docs", "First definition wins")
        precondition(result.scanner.references["other"] == "../Other File.md")
        precondition(result.blocks.count == 1)
        precondition(result.source.text(result.blocks[0]) == "A [link][docs].\n")
        precondition(MarkdownScanner.normalizedLabel(" \tDoCs\n  And\r\nMORE ") == "docs and more")
    }

    do {
        let result = collect("[one]: https://example.com/a_(b) 'Title'\n[empty]: <>\n[broken]: https://example.com trailing garbage\n\n[^note]: Footnotes stay visible.\n")
        precondition(result.scanner.references["one"] == "https://example.com/a_(b)")
        precondition(result.scanner.references["empty"] == "")
        precondition(result.scanner.references["broken"] == nil)
        precondition(result.scanner.references["^note"] == nil)
        precondition(result.blocks.count == 2)
    }

    do {
        let text = "```markdown\n# Not a heading\n[fake]: https://wrong.example\n```\n# Real\n[real]: https://example.com\n"
        let result = collect(text)
        precondition(result.blocks.map(\.kind) == [.code, .heading(1)])
        precondition(result.source.text(result.blocks[0]) == "# Not a heading\n[fake]: https://wrong.example\n")
        precondition(result.scanner.headings == ["real": text.utf8.count - "# Real\n[real]: https://example.com\n".utf8.count])
        precondition(result.scanner.references == ["real": "https://example.com"])
        precondition(!result.blocks[0].isIndentedCode)
        precondition(result.blocks[0].lineCount == 2)
    }

    do {
        let result = collect("~~~~ swift\n```\n# Fake\n~~~~~\n\n```\n```\n\n    # Indented code\n    [not-a-ref]: nowhere\n\n# Outside\n")
        precondition(result.blocks.map(\.kind) == [.code, .code, .code, .heading(1)])
        precondition(result.source.text(result.blocks[0]) == "```\n# Fake\n")
        precondition(result.blocks[1].range.isEmpty, "An empty fence emits one empty code descriptor")
        precondition(result.blocks[1].lineCount == 0)
        precondition(result.blocks[2].isIndentedCode)
        precondition(result.scanner.references.isEmpty)
        precondition(result.scanner.headings.count == 1)
    }

    do {
        let diagram = "flowchart LR\r\n  A --> B\r\n"
        let equation = "\\frac{a}{b}\r\n"
        let latex = "x = y^2\n"
        let text = "Intro\r\n  ```` mermaid \t\r\n" + diagram + " `````\r\n"
            + "~~~math\r\n" + equation + "~~~\r\n"
            + "```latex\n" + latex + "```\n# After\n"
        let result = collect(text, limit: 64)
        precondition(result.blocks.map(\.kind) == [.paragraph, .code, .code, .code, .heading(1)])
        precondition(result.blocks.map(\.graphic) == [nil, .mermaid, .math, .math, nil])
        precondition(result.blocks.map(\.lineCount) == [1, 2, 1, 1, 1])
        precondition(result.blocks[1...3].map { result.source.text($0) } == [diagram, equation, latex])
        precondition(result.scanner.headings["after"] != nil)
    }

    do {
        // Both dollar forms interrupt paragraphs, including at a fragment boundary.
        let paragraph = String(repeating: "a", count: 62) + "\n"
        let single = #"x = \sqrt{2} + \text{\$}"#
        let multi = "\\begin{aligned}\r\na &= b\r\n\\end{aligned}\r\n"
        let text = paragraph + " $$" + single + "$$ \t\r\nBetween\n"
            + "$$\t\r\n" + multi + "  $$ \t\r\nAfter\n"
        let result = collect(text, limit: 64)
        precondition(result.blocks.map(\.kind) == [.paragraph, .code, .paragraph, .code, .paragraph])
        precondition(result.blocks.map(\.graphic) == [nil, .math, nil, .math, nil])
        precondition(result.blocks.map { result.source.text($0) } == [paragraph, single, "Between\n", multi, "After\n"])
        precondition(result.blocks.map(\.lineCount) == [1, 1, 1, 3, 1])
        precondition(!result.blocks[0].continues && !result.blocks[4].isContinuation)
        precondition(collect("$$x$$").blocks.first?.graphic == .math, "A closer needn't end with a newline")
    }

    do {
        // Content inside ordinary code is opaque. Similar language names and
        // dollars embedded in prose must not be sent to a graphic renderer.
        let prose = "Price $5 or $10. Inline $$x$$ is text.\n$$x$$ and more text.\n$$a$$b$$\n$$$x$$$\n"
        let fenced = "$$x$$\n~~~mermaid\nflowchart LR\n~~~\n"
        let indented = "    $$x$$\n    ```math\n    x\n    ```\n"
        let result = collect(prose + "\n```text\n" + fenced + "```\n\n" + indented
                             + "\n```mermaid-ish\nLiteral\n```\n")
        precondition(result.blocks.map(\.kind) == [.paragraph, .code, .code, .code])
        precondition(result.blocks.allSatisfy { $0.graphic == nil })
        precondition(result.blocks.map { result.source.text($0) } == [prose, fenced, indented, "Literal\n"])
    }

    do {
        // Graphics have larger independent limits and must never be split on
        // the ordinary byte cap, the code line cap, or a long physical line.
        let diagram = "flowchart LR\n" + String(repeating: "%% diagram documentation for this screen\n", count: 120)
            + "  A --> B\n"
        let math = String(repeating: "x+", count: 2_500) + "y"
        let result = collect("```mermaid\n" + diagram + "```\n$$" + math + "$$\n~~~math\n" + math + "\n~~~\n")
        precondition(result.blocks.map(\.graphic) == [.mermaid, .math, .math])
        precondition(result.blocks.map { result.source.text($0) } == [diagram, math, math + "\n"])
        precondition(result.blocks.map(\.lineCount) == [122, 1, 1])
    }

    do {
        // An oversized or unclosed known fence streams as ordinary code. A
        // valid closer still returns scanning to top-level Markdown.
        let oversized = String(repeating: "a", count: 32_768) + "\n"
        let overLines = String(repeating: "x\n", count: 129)
        let unclosed = "flowchart TD\n# Still inside\n"
        let result = collect("```mermaid\n" + oversized + "```\n# One\n"
                             + "~~~latex\n" + overLines + "~~~\n# Two\n"
                             + "```mermaid\n" + unclosed)
        precondition(result.blocks.allSatisfy { $0.graphic == nil })
        precondition(result.blocks.filter { $0.kind == .code }.map { result.source.text($0) }.joined()
                     == oversized + overLines + unclosed)
        precondition(Set(result.scanner.headings.keys) == ["one", "two"])
    }

    do {
        // Failed dollar probes leave their bytes untouched, do not consume a
        // closer from inside code, and do not suppress a later valid display.
        let oversized = "$$\n" + String(repeating: "x", count: 8_192) + "\n$$\n"
        let unclosed = "Intro\n$$\nNot a complete display\n"
        let repeated = String(repeating: "$$not a delimiter\n", count: 1_000)
        let result = collect(oversized + repeated + "\n" + unclosed
                             + "```text\n$$\n```\n# End\n$$y$$\n")
        precondition(result.blocks.filter { $0.kind == .paragraph }.map { result.source.text($0) }.joined()
                     == oversized + repeated + unclosed)
        precondition(result.blocks.filter { $0.graphic != nil }.map { result.source.text($0) } == ["y"])
        precondition(result.scanner.headings["end"] != nil)
        let eof = collect(unclosed)
        precondition(eof.blocks.count == 1 && eof.blocks[0].kind == .paragraph)
        precondition(eof.source.text(eof.blocks[0]) == unclosed)
    }

    do {
        let result = collect("- First\n- Second\n  - Nested\n  Continuation\n\n1. Ordered\n2) Another\n\n> Quoted\n> lines\n\n| Name | Value |\n| :--- | ---: |\n| a | b |\n\nAfter table\n")
        precondition(result.blocks.map(\.kind) == [.list, .list, .quote, .table, .paragraph])
        precondition(result.blocks[0].lineCount == 4)
        precondition(result.blocks[2].lineCount == 2)
        precondition(result.blocks[3].lineCount == 3)
    }

    do {
        // Bounded fragments must preserve valid UTF-8 even on giant single lines.
        let text = String(repeating: "abc🙂é你好 ", count: 4_000)
        let result = collect(text)
        precondition(result.blocks.count > 10)
        precondition(result.blocks.allSatisfy { $0.kind == .paragraph })
        for block in result.blocks {
            let bytes = result.source.data.subdata(in: block.range)
            precondition(String(data: bytes, encoding: .utf8) != nil, "A UTF-8 scalar was split")
        }
        precondition(result.blocks.map { result.source.text($0) }.joined() == text)
        precondition(!result.blocks[0].isContinuation)
        precondition(result.blocks.dropFirst().allSatisfy(\.isContinuation))
        precondition(result.blocks.dropLast().allSatisfy(\.continues))
        precondition(result.blocks.last?.continues == false)
    }

    do {
        // A closer can straddle the remaining fragment budget; it must still be
        // recognized instead of leaving all subsequent content inside code.
        let body = String(repeating: "x", count: 4_093) + "\n"
        let text = "```\n" + body + "```\n# Outside\n[real]: /destination\n"
        let result = collect(text)
        precondition(result.blocks.map(\.kind) == [.code, .heading(1)])
        precondition(result.source.text(result.blocks[0]) == body)
        precondition(!result.blocks[0].continues)
        precondition(result.scanner.headings["outside"] != nil)
        precondition(result.scanner.references["real"] == "/destination")
    }

    do {
        // Two bytes left in the fragment cannot hold this fresh line's emoji.
        // Leave it for the following fragment rather than cutting a scalar.
        let prefix = String(repeating: "x", count: 4_093) + "\n"
        let body = prefix + "🙂\n"
        let result = collect("```\n" + body + "```\n# End\n")
        let code = result.blocks.filter { $0.kind == .code }
        precondition(code.count == 2)
        precondition(code[0].range.count == prefix.utf8.count)
        precondition(code.map { result.source.text($0) }.joined() == body)
        precondition(code.allSatisfy { String(data: result.source.data.subdata(in: $0.range), encoding: .utf8) != nil })
        precondition(!code[0].isContinuation && code[0].continues)
        precondition(code[1].isContinuation && !code[1].continues)
        precondition(result.scanner.headings["end"] != nil)
    }

    do {
        // Structural lookahead cannot be restricted to the remaining text budget.
        let prefix = String(repeating: "a", count: 4_093) + "\n"
        let result = collect(prefix + "## Heading\n")
        precondition(result.blocks.map(\.kind) == [.paragraph, .heading(2)])
        precondition(result.scanner.headings["heading"] == prefix.utf8.count)
    }

    do {
        let body = String(repeating: "some code 🙂\n", count: 5_000)
        let result = collect("```swift\n" + body) // deliberately unclosed
        precondition(result.blocks.allSatisfy { $0.kind == .code })
        precondition(result.blocks.map { result.source.text($0) }.joined() == body)
        precondition(result.blocks.last?.continues == false)
        precondition(result.scanner.headings.isEmpty)
    }

    do {
        // These code fragments stay well below 4096 bytes; the physical-line
        // cap alone splits them. A closer after an exact cap adds no empty block.
        let fenced = String(repeating: "x\n", count: 80)
        let indented = String(repeating: "    y\n", count: 83)
        let result = collect("~~~\n" + fenced + "~~~\n" + indented + "# Done\n")
        let code = result.blocks.filter { $0.kind == .code }
        precondition(code.map(\.lineCount) == [40, 40, 40, 40, 3])
        precondition(code.map(\.isContinuation) == [false, true, false, true, true])
        precondition(code.map(\.continues) == [true, false, true, true, false])
        precondition(code.map(\.isIndentedCode) == [false, false, true, true, true])
        precondition(code.map { result.source.text($0) }.joined() == fenced + indented)
        precondition(result.scanner.headings["done"] != nil)
    }

    do {
        // Small-fragment stress exercises mixed CRLF and non-ASCII boundaries.
        let body = String(repeating: "ab🙂\r\n你好 c\n", count: 1_000)
        let result = collect("~~~\r\n" + body + "~~~\r\n# Done\r\n", limit: 64)
        let code = result.blocks.filter { $0.kind == .code }
        precondition(code.map { result.source.text($0) }.joined() == body)
        precondition(result.scanner.headings["done"] != nil)
        for block in code {
            precondition(String(data: result.source.data.subdata(in: block.range), encoding: .utf8) != nil)
        }
    }

    do {
        // A backtick just beyond the structural read invalidates the opening
        // info string; replay source, not a fence that swallows later headings.
        for size in [64, Block.maximumBytes] {
            let opening = "```" + String(repeating: "a", count: size - 4) + "🙂```\r\n"
            let result = collect(opening + "# After\n", limit: size)
            precondition(result.scanner.fences.isEmpty && result.scanner.headings["after"] == opening.utf8.count)
            precondition(result.blocks.dropLast().allSatisfy(\.isLiteral))
            precondition(result.blocks.dropLast().map { result.source.text($0) }.joined() == opening)
            for spaces in (size - 5)...(size - 3) {
                let ending = "```" + String(repeating: " ", count: spaces) + "\r\n"
                let body = String(repeating: "a\n", count: 40)
                let document = "```\n" + body + ending + "# Outside\n"
                let closed = collect(document, limit: size)
                precondition(closed.scanner.headings["outside"] != nil && closed.scanner.fences[0].isClosed)
                precondition(closed.source.text(closed.scanner.fences[0].bodyRange) == body)
                precondition(!closed.blocks.contains { $0.kind == .code && $0.range.isEmpty })
            }
            // Marker runs also span fragments. A shorter closer is literal code.
            let marker = String(repeating: "~", count: size + 8)
            let short = String(marker.dropLast()) + "\n"
            let long = collect(marker + "\n" + short + marker + "\n# Done", limit: size)
            precondition(long.scanner.headings["done"] != nil && long.scanner.fences[0].isClosed)
            precondition(long.blocks.dropLast().map { long.source.text($0) }.joined() == short)
        }
    }

    do {
        let table = "Name | Value\n--- | ---\n| ## OK | Yes |\n1. Two | Three\n"
        let cases: [(String, Block.Kind)] = [("## Install | Update\n", .heading(2)),
            ("> A | B\n", .quote), ("```a|b\ncode\n```\n", .code), ("~~~a|b\nx\n~~~\n", .code), ("---\n", .rule)]
        for (next, kind) in cases {
            let result = collect(table + next, limit: 64)
            precondition(result.blocks.map(\.kind) == [.table, kind])
            precondition(result.source.text(result.blocks[0]) == table)
            if kind == .heading(2) { precondition(result.scanner.headings["install-update"] == table.utf8.count) }
        }
        for start in ["> Quote\n", "> [!NOTE]\n> Quote\n"] {
            for blank in [">\n", "  > \t\r\n", ">" + String(repeating: " ", count: 130) + "\r"] {
                let text = start + String(repeating: "> word\n", count: 6) + "lazy\n" + blank
                let result = collect(text + "Normal prose.\n", limit: 64)
                precondition(result.blocks.last?.kind == .paragraph)
                precondition(result.blocks.last?.range.lowerBound == text.utf8.count)
                precondition(result.blocks.dropLast().allSatisfy { $0.kind == result.blocks[0].kind })
            }
        }
    }

    do {
        // Commit a loose continuation only when the complete sibling fits.
        for size in [64, Block.maximumBytes] {
            let intro = "9. Configure.\r\n\r\n    "
            let end = "\r\n10. Start.\r\n"
            let middle = String(repeating: "a", count: size - intro.utf8.count - end.utf8.count)
            let full = intro + middle + end
            let result = collect(full + "# After\n", limit: size)
            precondition(result.blocks.map(\.kind) == [.list, .heading(1)])
            precondition(result.blocks[0].range == 0..<size && result.blocks[0].lineCount == 4)
            precondition(result.scanner.headings["after"] == size)
            // Cutting the sibling's CRLF is not a complete match.
            let split = collect(intro + middle + "x" + end + "# After\n", limit: size)
            precondition(split.blocks.map(\.kind) == [.list, .code, .list, .heading(1)])
            precondition(split.blocks[1].isIndentedCode && split.scanner.headings["after"] == size + 1)
        }
        for text in ["- One\n\n    - Nested\n- Two\n", "- One\n\n    > Quoted\n- Two\n",
                     "3. One\n\n    Text\n5. Skipped\n", "- One\n\n    Text\n+ Different\n",
                     "- One\n\n\tTabbed\n- Two\n", "- One\n\n    ```sh\n- Two\n",
                     "- One\n\n    [id]: /literal\n- Two\n", "- One\n\n    $$x$$\n- Two\n"] {
            let result = collect(text)
            precondition(result.blocks.map(\.kind) == [.list, .code, .list])
            precondition(result.blocks[1].isIndentedCode)
        }
        let definition = collect("- One\n\n  [doc]: /original\n- Two\n\n[doc]\n")
        precondition(definition.scanner.references == ["doc": "/original"])
        let display = collect("- One\n\n   $$x$$\n- Two\n")
        precondition(display.blocks.map(\.graphic) == [nil, .math, nil])
    }

    do {
        let key = "---\nname: arm64\n"
        let comment = "## Install\n"
        let valid = collect(key + comment + "mode: test\n---\n")
        precondition(valid.blocks.map(\.kind) == [.frontMatter] && valid.scanner.headings.isEmpty)
        let prose = collect(key + "\n" + comment + "Run make.\n---\n")
        precondition(prose.blocks.first?.kind == .rule && prose.scanner.headings["install"] == key.utf8.count + 1)
        for count in [62, 63] {
            let candidate = collect(key + String(repeating: "# comment\n", count: count) + "---\n")
            precondition(candidate.blocks.first?.kind == (count == 62 ? .frontMatter : .rule))
        }
    }

    do {
        // Demand-based callers can stop after one descriptor; no later heading
        // or reference should have been indexed eagerly by next().
        let prefix = "First paragraph.\n\n"
        let source = MarkdownSource(data: Data((prefix + String(repeating: "More text.\n\n", count: 10_000) + "# Last\n[late]: /last\n").utf8))
        var scanner = MarkdownScanner(source: source)
        let first = scanner.next()
        precondition(first?.kind == .paragraph)
        precondition(scanner.offset < 100)
        precondition(scanner.headings.isEmpty && scanner.references.isEmpty)
    }
}
