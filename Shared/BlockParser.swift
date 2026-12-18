import Foundation

/// A deliberately narrow image syntax, not permission to read the target.
/// Keep the original, undecoded destination for the app's local-file gate.
struct StandaloneImage: Sendable {
    let destination: String
    let alt: String

    init?(_ raw: String) {
        guard raw.utf8.count <= Block.maximumBytes, !raw.contains(where: \.isNewline) else { return nil }
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("!["), line.hasSuffix(")"), let close = line.firstIndex(of: "]") else { return nil }
        let label = line[line.index(line.startIndex, offsetBy: 2)..<close]
        guard !label.contains("["), !label.contains("\\") else { return nil }
        let target = line[line.index(after: close)...].dropLast()
        guard target.first == "(" else { return nil }
        var path = target.dropFirst()
        if path.first == "<", path.last == ">" {
            path = path.dropFirst().dropLast()
        } else if path.contains(where: { $0.isWhitespace || $0 == "(" || $0 == ")" }) { return nil }
        guard !path.isEmpty, !path.contains("<"), !path.contains(">"), !path.contains("\\") else { return nil }
        destination = String(path)
        alt = label.allSatisfy(\.isWhitespace) ? "Image" : String(label)
    }
}

/// Value-only output from the viewport's parsing worker. Font resolution,
/// appearance and line wrapping are deliberately independent of parsing.
struct ParsedBlock: Sendable {
    struct Span: Sendable {
        var text: String
        var style: InlinePresentationIntent = []
        var link: URL?
        var isTableHeader = false
        var math: String?
    }

    var spans: [Span]
    // A row contains cells, each containing its own styled runs. Empty cells
    // have no Foundation runs and must still occupy their original column.
    var tableRows: [[[Span]]] = []
    var tableAlignments: [PresentationIntent.TableColumn.Alignment] = []
    var columns: Int { tableAlignments.count }
    var mayUseReferences = false
    var hasInlineMath = false
    /// Display once, on the opening fragment only; continuations remain callouts.
    var calloutLabel: String?
    var localImage: StandaloneImage?

    init(_ block: Block, source: MarkdownSource, references: [String: String]) {
        var raw = source.text(block)
        if raw.last?.isNewline == true { raw.removeLast() }
        spans = []
        if block.isLiteral {
            spans = [Span(text: raw)]
            return
        }
        if block.kind == .paragraph, !block.isContinuation, !block.continues,
           raw.hasPrefix("![") || raw.hasPrefix(" "), let image = StandaloneImage(raw) {
            localImage = image
            spans = [Span(text: image.alt, style: .emphasized)]
            return
        }
        switch block.kind {
        case .frontMatter:
            spans = [Span(text: raw)]
            return
        case .callout where !block.isContinuation:
            // Manually constructed callout blocks use the same marker lookup
            // as the scanner. Unsupported marker text is never stripped.
            let end = raw.firstIndex(where: { $0.isNewline }) ?? raw.endIndex
            if let type = Block.Callout(marker: String(raw[..<end])) {
                calloutLabel = (block.callout ?? type).title
                raw = end == raw.endIndex ? "" : String(raw[raw.index(after: end)...])
            }
        case .code:
            if block.isIndentedCode { raw = Self.dedentedCode(raw, startsMidLine: block.startsMidLine) }
            spans = [Span(text: raw)]
            return
        case .rule: return
        default: break
        }

        mayUseReferences = raw.utf8.contains(91)
        if let header = block.tableHeader {
            guard header.columns <= 128 else { spans = [Span(text: raw)]; return }
            // Supply the original schema even when seeking directly into the
            // middle of a long table. Do not display that header a second time.
            // Do not charge a synthetic continuation header against the
            // formula allowance. Keep larger grids on the plain path and
            // avoid collisions with markers in the synthetic header.
            let syntheticHeader = block.isContinuation ? source.text(header.range) : ""
            let rows = block.lineCount - (block.isContinuation ? 0 : 1)
            var tableMath: InlineMath?
            if rows > 0, rows <= 32 / max(1, header.columns), raw.utf8.contains(36),
               !syntheticHeader.contains("&#"),
               !syntheticHeader.unicodeScalars.contains(where: { (0xE000..<0xE010).contains($0.value) }) {
                tableMath = InlineMath(raw, references: references, tableCells: true)
            }
            let input = syntheticHeader + (tableMath?.masked ?? raw)
            // An optional opening pipe is significant to Foundation when the
            // first cell starts with a list marker such as “1. Baseline”.
            let fencedRows = input.split(whereSeparator: \.isNewline).map { line in
                line.drop(while: { $0 == " " || $0 == "\t" }).first == "|" ? String(line) : "| " + line
            }.joined(separator: "\n")
            let markdown = Self.withDefinitions(fencedRows, references: references)
            if let parsed = try? AttributedString(markdown: markdown),
               parseTable(parsed, block: block, header: header, inline: tableMath) { return }
            // Malformed rows should remain readable rather than disappear.
            spans = [Span(text: raw)]
            return
        }
        // Protect TeX backslashes and underscores from Markdown interpretation.
        // Tables have their own smaller fragment budget above; code and
        // front matter returned before reaching this point.
        let supportsInlineMath: Bool
        switch block.kind {
        case .paragraph, .heading, .list, .quote, .callout: supportsInlineMath = true
        default: supportsInlineMath = false
        }
        let inline = supportsInlineMath && raw.contains("$") ? InlineMath(raw, references: references) : nil
        let markdown = Self.withDefinitions(inline?.masked ?? raw, references: references)
        guard let parsed = try? AttributedString(markdown: markdown), !parsed.characters.isEmpty else {
            spans = [Span(text: raw)]
            return
        }
        var previous: Int?
        var previousListItem: Int?
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            var text = String(parsed[run.range].characters)
            var prefix = ""
            let newParagraph = previous != components.first?.identity
            if newParagraph, previous != nil { prefix = "\n" }
            previous = components.first?.identity
            for (index, component) in components.enumerated() {
                switch component.kind {
                case .listItem(let ordinal) where newParagraph:
                    let depth = components.filter { if case .listItem = $0.kind { return true }; return false }.count
                    prefix += String(repeating: "    ", count: max(0, depth - 1))
                    let ordered = index + 1 < components.count && components[index + 1].kind == .orderedList
                    if previousListItem == component.identity {
                        // A new paragraph in this item gets alignment, not a
                        // second bullet, ordinal or interpreted task marker.
                        prefix += String(repeating: " ", count: ordered ? String(ordinal).count + 3 : 3)
                    } else if text.hasPrefix("[ ] ") || text.lowercased().hasPrefix("[x] ") {
                        prefix += text.hasPrefix("[ ] ") ? "☐  " : "☑  "
                        text.removeFirst(4)
                    } else if ordered {
                        prefix += "\(ordinal).  "
                    } else {
                        prefix += "•  "
                    }
                    previousListItem = component.identity
                default: continue
                }
                if case .listItem = component.kind { break }
            }
            if !prefix.isEmpty { spans.append(Span(text: prefix)) }
            var style = run.inlinePresentationIntent ?? []
            if style.contains(.softBreak) { text = " " }
            if style.contains(.lineBreak) { text = "\n" }
            if run.imageURL != nil { style.insert(.emphasized) }
            if let inline, !inline.formulas.isEmpty {
                Self.restoreMath(text, inline: inline, style: style, link: run.link, isImage: run.imageURL != nil,
                                 header: false, spans: &spans, hasMath: &hasInlineMath)
            } else if !text.isEmpty { spans.append(Span(text: text, style: style, link: run.link)) }
        }
    }

    private static func restoreMath(_ text: String, inline: InlineMath, style: InlinePresentationIntent,
                                    link: URL?, isImage: Bool, header: Bool, allowRendering: Bool = true,
                                    spans: inout [Span], hasMath: inout Bool) {
        var start = text.startIndex
        for i in text.indices {
            guard let tex = inline.formulas[text[i]] else { continue }
            if start != i {
                spans.append(Span(text: String(text[start..<i]), style: style, link: link, isTableHeader: header))
            }
            let render = allowRendering && !style.contains(.code) && link == nil && !isImage
            spans.append(Span(text: "$\(tex)$", style: style, link: link, isTableHeader: header, math: render ? tex : nil))
            if render { hasMath = true }
            start = text.index(after: i)
        }
        if start < text.endIndex {
            spans.append(Span(text: String(text[start...]), style: style, link: link, isTableHeader: header))
        }
    }

    private mutating func parseTable(_ parsed: AttributedString, block: Block, header: Block.TableHeader,
                                     inline: InlineMath?) -> Bool {
        let rowCount = block.lineCount - (block.isContinuation ? 0 : 1)
        guard rowCount > 0 else { return false }
        var rows = Array(repeating: Array(repeating: [Span](), count: header.columns), count: rowCount)
        var alignments: [PresentationIntent.TableColumn.Alignment] = []
        var hasMath = false
        for run in parsed.runs {
            guard let components = run.presentationIntent?.components, components.count >= 3,
                  case .tableCell(let column) = components[0].kind,
                  case .table(let definitions) = components[2].kind,
                  definitions.count == header.columns, column < header.columns else { return false }
            if alignments.isEmpty { alignments = definitions.map(\.alignment) }
            let row: Int
            switch components[1].kind {
            case .tableHeaderRow:
                if block.isContinuation { continue }
                row = 0
            case .tableRow(let index): row = block.isContinuation ? index - 1 : index
            default: return false
            }
            guard rows.indices.contains(row) else { return false }
            var style = run.inlinePresentationIntent ?? []
            if run.imageURL != nil { style.insert(.emphasized) }
            let text = String(parsed[run.range].characters)
            let isHeader = !block.isContinuation && row == 0
            if let inline, !inline.formulas.isEmpty {
                // Restore literal TeX even when the entire grid is over its render budget.
                Self.restoreMath(text, inline: inline, style: style, link: run.link, isImage: run.imageURL != nil,
                                 header: isHeader, allowRendering: inline.formulas.count <= 8,
                                 spans: &rows[row][column], hasMath: &hasMath)
            } else {
                rows[row][column].append(Span(text: text, style: style, link: run.link, isTableHeader: isHeader))
            }
        }
        guard !alignments.isEmpty else { return false }
        tableRows = rows
        tableAlignments = alignments
        hasInlineMath = hasMath
        return true
    }

    /// Strip one four-column indent per physical line. A fragment that starts
    /// inside a long line carries the remaining whitespace as content.
    private static func dedentedCode(_ raw: String, startsMidLine: Bool) -> String {
        var input = raw
        return input.withUTF8 { bytes in
            var output: [UInt8] = []
            output.reserveCapacity(bytes.count)
            var cursor = 0
            var atLineStart = !startsMidLine
            while cursor < bytes.count {
                if atLineStart {
                    var end = cursor
                    while end < bytes.count && end - cursor < 4 && bytes[end] == 32 { end += 1 }
                    if end - cursor == 4 { cursor = end }
                    else if end < bytes.count && bytes[end] == 9 { cursor = end + 1 }
                }
                let content = cursor
                while cursor < bytes.count && bytes[cursor] != 10 && bytes[cursor] != 13 { cursor += 1 }
                if cursor < bytes.count {
                    let cr = bytes[cursor] == 13
                    cursor += 1
                    if cr && cursor < bytes.count && bytes[cursor] == 10 { cursor += 1 }
                }
                output.append(contentsOf: bytes[content..<cursor])
                atLineStart = true
            }
            return String(decoding: output, as: UTF8.self)
        }
    }

    // Let Foundation handle full, collapsed and shortcut reference syntax.
    // Append only candidate definitions present in this one bounded fragment,
    // never the entire global dictionary. Literal code stays literal.
    private static func withDefinitions(_ raw: String, references: [String: String]) -> String {
        guard !references.isEmpty, raw.utf8.contains(91) else { return raw }
        // A 4 KiB fragment can reference hundreds of distinct long destinations.
        // Bound what we hand Foundation; excess labels remain readable as source.
        var remaining = 64 * 1024
        var seen = Set<String>()
        var result = raw
        var input = raw
        input.withUTF8 { bytes in
            var candidate: Int?
            var cursor = 0
            while cursor < bytes.count {
                let position = cursor, byte = bytes[cursor]
                cursor += 1
                if byte == 92 && cursor < bytes.count { cursor += 1; continue }
                if byte == 91 { candidate = cursor; continue }
                guard byte == 93, let start = candidate else { continue }
                candidate = nil
                let length = position - start
                guard (1...999).contains(length) else { continue }
                // Match scanner boundaries and its raw (still escaped) label key.
                let label = String(decoding: bytes[start..<position], as: UTF8.self)
                let key = MarkdownScanner.normalizedLabel(label)
                guard let url = references[key], seen.insert(key).inserted else { continue }
                let cost = "\n\n[]: <>".utf8.count + length + url.utf8.count
                guard cost <= remaining else { continue }
                remaining -= cost
                result += "\n\n[\(label)]: <\(url)>"
            }
        }
        return result
    }
}
