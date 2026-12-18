import Darwin
import Foundation

extension ReaderTests {
    static func testSourceFile(_ directory: URL) async throws {
        try await Task.detached {
            let root = directory.appendingPathComponent("source-file-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            blockStorage()
            try sourceScanParity(root)
            try sourceScanBoundaries(root)
            try boundedStructure(root)
            try invisiblePrefixes(root)
            try sourceScanLimits(root)
            try await sourceReadSafety(root)
        }.value
    }

    private static func blockStorage() {
        precondition(MemoryLayout<Block>.stride <= 32, "A large document retains one descriptor per block")
        let origin = Int(UInt32.max) + 10
        let header = Block.TableHeader(range: origin..<origin + 5, columns: 2)
        let headings = (UInt8(1)...6).map(Block.Kind.heading)
        let kinds = headings + [.paragraph, .list, .quote, .code, .table, .rule]
        for kind in kinds {
            let block = Block(range: origin..<origin + 10, kind: kind, lineCount: Block.maximumLineCount,
                              isContinuation: true, isIndentedCode: true, tableHeader: header, graphic: .math)
            precondition(block.range == origin..<origin + 10 && block.kind == kind)
            precondition(block.lineCount == Block.maximumLineCount && block.tableHeader === header)
            precondition(block.isContinuation && !block.continues && block.isIndentedCode && block.graphic == .math)
        }

        // The configurable in-memory scan is not limited to production-sized
        // fragments, and its Int-facing line count must not quietly wrap at 16 bits.
        let lines = 70_000
        let raw = Data(String(repeating: "> x\n", count: lines).utf8)
        var scanner = MarkdownScanner(source: MarkdownSource(data: raw), maximumBlockBytes: raw.count)
        let quote = scanner.next()
        precondition(quote?.kind == .quote && quote?.lineCount == lines && quote?.range == 0..<raw.count)
        precondition(scanner.next() == nil)
    }

    private static func sourceScanParity(_ root: URL) throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(String(repeating: "\r\n", count: 2_500).utf8))
        data.append(Data("# Begin 🧭\r\n\r\n".utf8))
        data.append(Data((String(repeating: "a", count: 4_094) + "🧭\r\n\r\n").utf8))
        data.append(contentsOf: [0xFF, 0xC0, 0x0D, 0x0A, 0x0D, 0x0A])
        data.append(Data(("[guide]:\r\n <https://example.test/>\r\n \"Title\"\r\n\r\n"
                          + "| Name | Values |\r\n| --- | ---: |\r\n"
                          + String(repeating: "| continued | `a fairly wide cell` |\r\n", count: 2_500)
                          + "\r\n").utf8))
        // A maximum-sized graphic leaves the bytes after the nominal scan
        // budget in use for the closer, not prematurely interpreted as EOF.
        let diagram = String(repeating: String(repeating: "x", count: 254) + "\n", count: 128)
            + String(repeating: "y", count: 127) + "\n"
        data.append(Data(("```mermaid\n" + diagram + "```\n\n$$\r\nx + y\r\n$$\r\n\r\n").utf8))
        data.append(Data(("```" + String(repeating: "language", count: 12_000) + "\r\nlet x = 1\r\n```\r\n\r\n"
                          + "# Begin 🧭\r\n\r\n[reference][guide]\r\n").utf8))

        let url = root.appendingPathComponent("scanner.md")
        try data.write(to: url)
        let file = try SourceFile(url: url)
        let source = MarkdownSource(data: data)
        var eager = MarkdownScanner(source: source)
        var expected: [Block] = []
        while let block = eager.next() { expected.append(block) }
        precondition(expected.contains { $0.graphic == .mermaid && $0.range.count == 32_768 })
        precondition(expected.contains { $0.graphic == .math })

        for budget in [2_047, 8_191, 131_072] {
            var scanner = MarkdownScanner(file: file)
            var actual: [Block] = []
            var bytesRead = 0
            while true {
                let offset = scanner.offset
                let batch = try scanner.scanBatch(maximumBytes: budget, maximumBlocks: 11)
                precondition(batch.blocks.count <= 11)
                precondition(batch.bytesRead <= budget + 64 * 1024)
                precondition(scanner.offset <= offset + budget + 64 * 1024)
                bytesRead += batch.bytesRead
                actual.append(contentsOf: batch.blocks)
                if batch.isAtEnd { break }
                precondition(scanner.offset > offset, "Every nonfinal scan batch must advance")
            }
            precondition(actual == expected)
            precondition(scanner.headings == eager.headings && scanner.references == eager.references)
            precondition(scanner.incompleteMetadata.isEmpty)
            precondition(bytesRead == data.count, "Rolling overlap should not be read again")
        }

        guard let continued = expected.last(where: { $0.kind == .table && $0.isContinuation }),
              let header = continued.tableHeader else { preconditionFailure("Missing continued table") }
        precondition(continued.range.lowerBound - header.range.upperBound > 64 * 1024)
        let fragment = try file.fragment(for: continued)
        precondition(fragment.text(continued) == source.text(continued))
        precondition(fragment.text(header.range) == source.text(header.range))
        let eagerTable = ParsedBlock(continued, source: source, references: eager.references)
        let fileTable = ParsedBlock(continued, source: fragment, references: eager.references)
        precondition(!eagerTable.tableRows.isEmpty)
        precondition(fileTable.tableRows.map { $0.map { $0.map(\.text) } }
                     == eagerTable.tableRows.map { $0.map { $0.map(\.text) } })
        for block in expected where block.kind != .table {
            let body = try file.fragment(for: block)
            precondition(body.text(block) == source.text(block))
        }

        // A one-byte work budget can stop after the BOM or a CRLF without
        // inventing EOF or losing the remainder of an oversized fence info line.
        let lead = "\u{FEFF}\r\n# Start\r\n\r\n```" + String(repeating: "z", count: 65_510) + "\r\n"
        let body = "code 🧭\r\n"
        let tinyURL = root.appendingPathComponent("tiny-budget.md")
        try Data((lead + body + "```\r\n\r\nTail\r\n").utf8).write(to: tinyURL)
        var tiny = MarkdownScanner(file: try SourceFile(url: tinyURL))
        var tinyBlocks: [Block] = []
        while true {
            let offset = tiny.offset
            let batch = try tiny.scanBatch(maximumBytes: 1, maximumBlocks: 1)
            tinyBlocks.append(contentsOf: batch.blocks)
            if batch.isAtEnd { break }
            precondition(tiny.offset > offset)
        }
        precondition(tinyBlocks.map(\.kind) == [.heading(1), .code, .paragraph])
        precondition(tinyBlocks[0].range == 5..<14)
        precondition(tinyBlocks[1].range == lead.utf8.count..<(lead.utf8.count + body.utf8.count))

        for count in [95, 96, 97] {
            let raw = Data(String(repeating: "---\n\n", count: count).utf8)
            let url = root.appendingPathComponent("count.md")
            try raw.write(to: url)
            var scanner = MarkdownScanner(file: try SourceFile(url: url))
            let first = try scanner.scanBatch(maximumBytes: 128 * 1024, maximumBlocks: 96)
            let second = try scanner.scanBatch(maximumBytes: 128 * 1024, maximumBlocks: 96)
            precondition(first.blocks.count == min(count, 96))
            precondition(first.isAtEnd == (count == 95) && second.isAtEnd)
            precondition(second.blocks.count == max(0, count - 96))
        }
    }

    private static func sourceScanBoundaries(_ root: URL) throws {
        let invalidInfo = "```" + String(repeating: "abc🙂", count: 20_000) + "```\r\n"
        let spaces = String(repeating: " ", count: 140_000)
        let falseClose = "```" + spaces + "not a closer\r\n"
        let body = "first\r\n" + falseClose + "last\r\n"
        let closer = "```" + spaces + "\r\n"
        let table = "| A | B | C |\n| - | - | - |\n"
        let longRow = "| key | " + String(repeating: "🙂", count: 1_100) + " | $x$ |\n"
        let throughTable = invalidInfo + "# Before\r\n```sh\r\n" + body + closer
            + table + longRow + "| next | okay | 3 |\n"
        let text = throughTable + "## Install | Update\r\n> [!NOTE]\r\n> quote\r\n>" + spaces + "\r\nOutside\n"
        let data = Data(text.utf8)
        let url = root.appendingPathComponent("long-lines.md")
        try data.write(to: url)
        let file = try SourceFile(url: url)
        let source = MarkdownSource(data: data)
        var eager = MarkdownScanner(source: source)
        var expected: [Block] = []
        while let block = eager.next() { expected.append(block) }
        precondition(eager.headings["before"] == invalidInfo.utf8.count)
        precondition(eager.headings["install-update"] == throughTable.utf8.count)
        precondition(expected.last?.kind == .paragraph && source.text(expected.last!) == "Outside\n")
        precondition(expected.filter(\.isLiteral).map { source.text($0) }.joined() == invalidInfo + longRow)
        precondition(expected.filter { $0.kind == .code }.map { source.text($0) }.joined() == body)
        // Also expand the budget on replay: the old window then supplies
        // only the middle of the requested range, between two fresh reads.
        for (initial, replay) in [(1, 1), (127, 127), (131_072, 131_072), (1, 196_608)] {
            var scanner = MarkdownScanner(file: file)
            var blocks: [Block] = []
            var bytesRead = 0
            while true {
                let before = scanner.offset
                let budget = blocks.isEmpty ? initial : replay
                let batch = try scanner.scanBatch(maximumBytes: budget, maximumBlocks: 1)
                precondition(batch.bytesRead <= budget + 64 * 1024)
                bytesRead += batch.bytesRead
                blocks.append(contentsOf: batch.blocks)
                precondition(scanner.offset >= before && blocks.count <= expected.count)
                if batch.isAtEnd { break }
                // On an invalid delimiter, replay makes output progress while
                // the public high-water mark remains at the failed probe.
                precondition(scanner.offset > before || !batch.blocks.isEmpty)
            }
            precondition(blocks == expected && scanner.headings == eager.headings)
            precondition(scanner.offset == file.length)
            // Physical reads include window lookahead, not just syntax replay.
            precondition(bytesRead <= 2 * file.length, "Unexpected rereads for \(initial)/\(replay): \(bytesRead)")
            precondition(scanner.fences.count == 1 && scanner.fences[0].isClosed && scanner.fences[0].isComplete)
            let copied = try CodeCopy.text(source: file, bodyRange: scanner.fences[0].bodyRange)
            precondition(copied == body)
            for block in blocks.reversed() where block.isLiteral || block.kind == .table {
                let fragment = try file.fragment(for: block)
                let parsed = ParsedBlock(block, source: fragment, references: [:])
                if block.isLiteral {
                    precondition(parsed.tableRows.isEmpty && !parsed.hasInlineMath)
                    precondition(String(data: fragment.data, encoding: .utf8) != nil)
                } else if block.isContinuation {
                    precondition(parsed.tableRows.first?.map { $0.map(\.text).joined() } == ["next", "okay", "3"])
                }
            }
        }
    }

    private static func boundedStructure(_ root: URL) throws {
        let note = "\u{FEFF}---\r\nNote: Supports arm64.\r\n\r\n"
        let start = note + "## Install\r\nRun make.\r\n---\r\n\r\n"
        // Put the loose-list blank exactly at the 128 KiB boundary.
        let marker = "3. Configure.\r\n"
        let padding = 128 * 1024 - start.utf8.count - marker.utf8.count - 2
        let before = start + String(repeating: "x", count: padding) + "\n\n"
        let list = marker + "\r\n    Set **LOG_LEVEL**.\r\n4. Start.\r\n"
        let title = "# See [Install](guide.md) and _Setup_\n"
        let url = root.appendingPathComponent("structure-boundary.md")
        try Data((before + list + title).utf8).write(to: url)
        let file = try SourceFile(url: url)
        for budget in [1, 128 * 1024] {
            var scanner = MarkdownScanner(file: file)
            var lists: [Block] = []
            var read = 0
            while true {
                let batch = try scanner.scanBatch(maximumBytes: budget, maximumBlocks: 96)
                read += batch.bytesRead
                precondition(!batch.blocks.contains { $0.kind == .frontMatter || $0.kind == .code })
                lists.append(contentsOf: batch.blocks.filter { $0.kind == .list })
                if batch.isAtEnd { break }
            }
            precondition(read == file.length && lists.count == 1 && lists[0].lineCount == 4)
            let fragment = try file.fragment(for: lists[0])
            precondition(fragment.text(lists[0]) == list)
            precondition(scanner.headings["install"] == note.utf8.count)
            precondition(scanner.headings["see-install-and-setup"] == before.utf8.count + list.utf8.count)
        }
    }

    private static func invisiblePrefixes(_ root: URL) throws {
        let chunk = 128 * 1024
        let duplicate = "[d]: /" + String(repeating: "x", count: 25) + "\n"
        // Both runs end at exact batch boundaries. The next batch must reuse
        // the prior lookahead, not restart the scan or reset the metadata cap.
        for row in ["\r\n", duplicate] {
            let definitions = row == duplicate
            let prefix = String(repeating: row, count: 3 * chunk / row.utf8.count)
            let invisible = definitions ? prefix + "[D]: /ignored\n[e]: /excess\n" : prefix
            for tail in ["", "# Visible\n"] {
                let url = root.appendingPathComponent("invisible.md")
                try Data((invisible + tail).utf8).write(to: url)
                let file = try SourceFile(url: url)
                var scanner = MarkdownScanner(file: file, limits: .init(blocks: 1, references: 1))
                let first = try scanner.scanBatch(maximumBytes: chunk, maximumBlocks: 96)
                precondition(first.blocks.isEmpty && !first.isAtEnd)
                precondition(scanner.offset == chunk && scanner.incompleteMetadata.isEmpty)
                precondition(first.bytesRead == chunk + 64 * 1024)
                let final = try scanner.scanBatch(maximumBytes: 512 * 1024, maximumBlocks: 96)
                precondition(final.isAtEnd && scanner.offset == file.length)
                precondition(first.bytesRead + final.bytesRead == file.length)
                precondition(final.blocks.map(\.kind) == (tail.isEmpty ? [] : [.heading(1)]))
                precondition(scanner.headings["visible"] == (tail.isEmpty ? nil : invisible.utf8.count))
                if definitions {
                    precondition(scanner.references == ["d": "/" + String(repeating: "x", count: 25)])
                    precondition(scanner.incompleteMetadata == [.references])
                } else {
                    precondition(scanner.references.isEmpty && scanner.incompleteMetadata.isEmpty)
                }
            }
        }
    }

    private static func sourceScanLimits(_ root: URL) throws {
        func source(_ label: String, _ text: String) throws -> SourceFile {
            let url = root.appendingPathComponent(label + ".md")
            try Data(text.utf8).write(to: url)
            return try SourceFile(url: url)
        }

        let exact = try source("exact", "# One\n\n# Two\n\n\n[late]: https://example.test/\n")
        var exactScanner = MarkdownScanner(file: exact, limits: .init(blocks: 2))
        let exactBatch = try exactScanner.scanBatch(maximumBytes: 4_096, maximumBlocks: 96)
        precondition(exactBatch.blocks.count == 2 && exactBatch.isAtEnd)
        precondition(exactScanner.references["late"] == "https://example.test/")

        let tooDense = try source("dense", "# One\n\n# Two\n\n# Overflow\n")
        var denseScanner = MarkdownScanner(file: tooDense, limits: .init(blocks: 2))
        let denseBatch = try denseScanner.scanBatch(maximumBytes: 4_096, maximumBlocks: 96)
        precondition(denseBatch.blocks.count == 2 && !denseBatch.isAtEnd)
        precondition(denseScanner.headings["overflow"] == nil)
        do {
            _ = try denseScanner.scanBatch(maximumBytes: 4_096, maximumBlocks: 96)
            preconditionFailure("Expected the hard block cap after the safe batch")
        } catch let error as MarkdownScanner.ScanLimitExceeded {
            precondition(error.limit == 2 && error.offset == "# One\n\n# Two\n\n".utf8.count)
        }

        let body = String(repeating: "x\n", count: 40)
        for tail in ["extra\n```\n", "extra\n", "```\n# Outside\n", "```\n\n[d]: /x\n", ""] {
            let input = try source("copy-limit", "```\n" + body + tail)
            var limited = MarkdownScanner(file: input, limits: .init(blocks: 1))
            let batch = try limited.scanBatch(maximumBytes: 4_096, maximumBlocks: 96)
            precondition(batch.blocks.count == 1 && limited.fences.count == 1)
            let descriptor = limited.fences[0]
            precondition(descriptor.isComplete == !tail.hasPrefix("extra"))
            precondition(descriptor.isClosed == tail.hasPrefix("```"))
            precondition(descriptor.bodyRange == 4..<(4 + body.utf8.count))
            if tail.contains("[d]") { precondition(batch.isAtEnd && limited.references["d"] == "/x") }
        }

        let row = "[Repeated]: <one>\n\n"
        let definitions = try source("metadata", "[  Fold  ME ]: <one>\n\n[fold me]: ignored\n\n"
                                     + String(repeating: row, count: 6_000)
                                     + "# A\n\n# A\n\n[visible][Fold ME]\n")
        // 'fold me' + 'one' consumes exactly ten bytes; the exact duplicate
        // consumes none. The first different normalized label reports saturation.
        var scanner = MarkdownScanner(file: definitions, limits: .init(headingBytes: 2, referenceBytes: 10))
        let first = try scanner.scanBatch(maximumBytes: 31, maximumBlocks: 96)
        precondition(first.blocks.isEmpty && !first.isAtEnd)
        precondition(scanner.references == ["fold me": "one"] && scanner.incompleteMetadata.isEmpty)
        var blocks: [Block] = []
        while true {
            let offset = scanner.offset
            let batch = try scanner.scanBatch(maximumBytes: 431, maximumBlocks: 96)
            blocks.append(contentsOf: batch.blocks)
            if batch.isAtEnd { break }
            precondition(scanner.offset > offset && scanner.offset <= offset + 431 + 64 * 1024)
        }
        precondition(blocks.map(\.kind) == [.heading(1), .heading(1), .paragraph])
        precondition(scanner.headings.count == 1 && scanner.headings["a"] != nil)
        precondition(scanner.references == ["fold me": "one"])
        precondition(scanner.incompleteMetadata == [.headings, .references])

        let counts = try source("metadata-count", "# One\n\n[a]: one\n\n[A]: two\n\n# Two\n\n[b]: three\n")
        var counted = MarkdownScanner(file: counts, limits: .init(headings: 1, references: 1))
        let atCount = try counted.scanBatch(maximumBytes: 26, maximumBlocks: 96)
        precondition(atCount.blocks.count == 1 && !atCount.isAtEnd && counted.incompleteMetadata.isEmpty)
        precondition(counted.references == ["a": "one"])
        let aboveCount = try counted.scanBatch(maximumBytes: 4_096, maximumBlocks: 96)
        precondition(aboveCount.blocks.count == 1 && aboveCount.isAtEnd)
        precondition(counted.incompleteMetadata == [.headings, .references])
    }

    private static func sourceReadSafety(_ root: URL) async throws {
        let fifo = root.appendingPathComponent("blocked.md")
        let fifoResult = fifo.withUnsafeFileSystemRepresentation { Darwin.mkfifo($0!, mode_t(0o600)) }
        precondition(fifoResult == 0)
        do {
            _ = try SourceFile(url: fifo)
            preconditionFailure("A FIFO is not a Markdown source")
        } catch SourceFile.ReadError.notRegularFile {}

        let raw = Data(repeating: 0x41, count: 90_000) + Data(repeating: 0x42, count: 90_000)
        let url = root.appendingPathComponent("changing.md")
        try raw.write(to: url)
        let file = try SourceFile(url: url)
        async let beginning = file.read(0..<90_000)
        async let ending = file.read(90_000..<180_000)
        let (prefix, suffix) = try await (beginning, ending)
        precondition(prefix == raw.prefix(90_000) && suffix == raw.suffix(90_000))

        let cancelled = Task.detached { () throws -> Void in
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try file.read(0..<90_000)
        }
        do {
            try await cancelled.value
            preconditionFailure("A cancelled read must not return bytes")
        } catch is CancellationError {}

        let mutation = try FileHandle(forWritingTo: url)
        defer { try? mutation.close() }
        try mutation.write(contentsOf: Data([0x43]))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123)],
                                               ofItemAtPath: url.path)
        do {
            _ = try file.read(0..<1)
            preconditionFailure("Same-length edits must invalidate the opened source")
        } catch SourceFile.ReadError.changed {}

        let reloaded = try SourceFile(url: url)
        var scanner = MarkdownScanner(file: reloaded)
        _ = try scanner.scanBatch(maximumBytes: 4_096, maximumBlocks: 1)
        try mutation.truncate(atOffset: 1)
        do {
            _ = try scanner.scanBatch(maximumBytes: 4_096, maximumBlocks: 1)
            preconditionFailure("Cached scan bytes must not conceal a truncation")
        } catch SourceFile.ReadError.changed {}
        do {
            _ = try reloaded.read(90_000..<90_002)
            preconditionFailure("Truncating a file must never return partial bytes")
        } catch SourceFile.ReadError.changed {}

        let replace = root.appendingPathComponent("replace.md")
        try Data("old".utf8).write(to: replace)
        let opened = try SourceFile(url: replace)
        try Data("new".utf8).write(to: replace, options: .atomic)
        do {
            let pinned = try opened.read(0..<3)
            precondition(pinned == Data("old".utf8), "An open descriptor must not follow a replacement path")
        } catch SourceFile.ReadError.changed {
            // Some filesystems also update the old inode's ctime on replacement.
        }
    }
}
