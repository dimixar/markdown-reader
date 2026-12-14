import Foundation

/// Immutable source storage shared by the structural index and viewport parser.
/// No decoded, document-wide String or second byte array is retained.
struct MarkdownSource: Sendable {
    private(set) var data: Data

    init(data: Data) {
        self.data = data
    }

    func text(_ range: Range<Int>) -> String {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            String(decoding: bytes[range], as: UTF8.self)
        }
    }

    func text(_ block: Block) -> String { text(block.range) }
}

enum GraphicKind: Hashable, Sendable { case mermaid, math }

/// A cheap source descriptor, not a parsed Markdown AST.
struct Block: Sendable, Equatable {
    static let maximumBytes = 4_096

    enum Kind: Sendable, Equatable {
        case heading(Int), paragraph, list, quote, code, table, rule
    }

    /// One shared descriptor per table. Later fragments can be parsed in
    /// isolation by consulting only the original header and delimiter lines.
    final class TableHeader: Sendable, Equatable {
        let range: Range<Int>
        let columns: Int

        init(range: Range<Int>, columns: Int) {
            self.range = range
            self.columns = columns
        }

        static func == (lhs: TableHeader, rhs: TableHeader) -> Bool {
            lhs.range == rhs.range && lhs.columns == rhs.columns
        }
    }

    let range: Range<Int>
    let kind: Kind
    let tableHeader: TableHeader?
    /// Complete, bounded render candidate. The code kind also provides a literal fallback.
    let graphic: GraphicKind?
    /// Source lines touched by this fragment; a split long line counts as one.
    let lineCount: Int
    let isContinuation: Bool
    let continues: Bool
    /// Only true for four-column indented code, never for fenced contents.
    let isIndentedCode: Bool

    init(range: Range<Int>, kind: Kind, lineCount: Int = 1,
         isContinuation: Bool = false, continues: Bool = false, isIndentedCode: Bool = false,
         tableHeader: TableHeader? = nil, graphic: GraphicKind? = nil) {
        self.range = range
        self.kind = kind
        self.tableHeader = tableHeader
        self.graphic = graphic
        self.lineCount = lineCount
        self.isContinuation = isContinuation
        self.continues = continues
        self.isIndentedCode = isIndentedCode
    }
}

/// Resumable, allocation-light structural scanner. `next()` only decodes headings
/// and reference definitions; ordinary blocks remain byte ranges into the source.
///
/// This is deliberately not a complete CommonMark parser. Top-level ATX/setext
/// headings, fenced/indented code, lists, quotes, rules, tables and single-line
/// reference definitions are recognized. Nested containers and raw HTML are not
/// fully interpreted. Multiline headings larger than a fragment cannot be
/// retroactively reclassified. Inline parsing belongs to the viewport renderer.
///
/// Fenced code and display math exclude their delimiters. Complete graphic
/// candidates remain whole within their own limits; fallback code is fragmented.
/// Definitions are omitted from rendered blocks. Invalid UTF-8 is lossily decoded
/// only when a consumer requests text; valid UTF-8 is never split mid-scalar.
struct MarkdownScanner {
    private static let maximumCodeLines = 40
    private static let maximumMathBytes = 8_192
    private static let mathDelimiterAllowance = 128

    private let source: MarkdownSource
    private let maximumBlockBytes: Int
    private(set) var offset = 0
    private(set) var headings: [String: Int] = [:]
    private(set) var references: [String: String] = [:]

    private struct Fence {
        let marker: UInt8
        let length: Int
    }

    private enum Mode {
        case paragraph, list, quote, indentedCode
        case table(Block.TableHeader)
        case fenced(Fence)
        case heading(Int)

        var kind: Block.Kind {
            switch self {
            case .paragraph: return .paragraph
            case .list: return .list
            case .quote: return .quote
            case .table: return .table
            case .indentedCode, .fenced: return .code
            case .heading(let level): return .heading(level)
            }
        }
    }

    private struct Continuation {
        let mode: Mode
        let midLine: Bool
    }

    private struct Line {
        let start: Int
        let contentEnd: Int
        let end: Int
        let complete: Bool
        var content: Range<Int> { start..<contentEnd }
    }

    private struct GraphicMatch {
        let range: Range<Int>
        let end: Int
        let lineCount: Int
    }

    private var continuation: Continuation?
    private var slugCounts: [String: Int] = [:]
    // Paragraph interruption and the following next() may inspect the same line.
    // Cache the result (including a failed candidate) without retaining source text.
    private var lastMathProbe: (start: Int, match: GraphicMatch?)?

    init(source: MarkdownSource, maximumBlockBytes: Int = Block.maximumBytes) {
        precondition(maximumBlockBytes >= 64, "Fragments must allow a UTF-8 scalar and structural lookahead")
        self.source = source
        self.maximumBlockBytes = maximumBlockBytes
        // A UTF-8 BOM is not Markdown content. All stored offsets remain source-relative.
        if source.data.count >= 3 && source.data.prefix(3).elementsEqual([0xEF, 0xBB, 0xBF]) {
            offset = 3
        }
    }

    /// Returns nil at EOF or cancellation. A caller that needs to distinguish
    /// cancellation from EOF should also check Task.isCancelled.
    mutating func next() -> Block? {
        if Task.isCancelled { return nil }
        let data = source.data
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            scan(bytes)
        }
    }

    static func normalizedLabel(_ label: String) -> String {
        // CommonMark labels are whitespace-folded and Unicode case-folded.
        label.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private mutating func scan(_ bytes: UnsafeRawBufferPointer) -> Block? {
        while offset < bytes.count {
            if Task.isCancelled { return nil }
            if let state = continuation {
                continuation = nil
                if case .fenced(let fence) = state.mode {
                    return scanCode(bytes, fence: fence, isContinuation: true, midLine: state.midLine)
                }
                if let block = scanOrdinary(bytes, mode: state.mode,
                                            isContinuation: true, midLine: state.midLine) {
                    return block
                }
                continue
            }

            let line = readLine(bytes, at: offset, budget: maximumBlockBytes)
            if isBlank(bytes, line) {
                offset = line.end
                continue
            }
            if let definition = referenceDefinition(bytes, line) {
                if references[definition.label] == nil {
                    references[definition.label] = definition.destination
                }
                offset = definition.end
                continue
            }
            if let fence = openingFence(bytes, line) {
                if let kind = fencedGraphicKind(bytes, line, fence),
                   let match = closedGraphic(bytes, bodyStart: line.end, kind: kind, fence: fence) {
                    return emitGraphic(match, kind: kind)
                }
                if Task.isCancelled { return nil }
                // Skip an unusually long info string in bounded, cancellable steps.
                offset = line.end
                var complete = line.complete
                while !complete && offset < bytes.count {
                    if Task.isCancelled { return nil }
                    let remainder = readLine(bytes, at: offset, budget: maximumBlockBytes)
                    offset = remainder.end
                    complete = remainder.complete
                }
                return scanCode(bytes, fence: fence, isContinuation: false, midLine: false)
            }
            if let match = displayMath(bytes, line) { return emitGraphic(match, kind: .math) }
            if Task.isCancelled { return nil }
            if let level = atxLevel(bytes, line) {
                indexHeading(bytes, range: headingText(bytes, line), offset: line.start)
                return scanOrdinary(bytes, mode: .heading(level), isContinuation: false, midLine: false)
            }
            if isRule(bytes, line) {
                offset = line.end
                return Block(range: line.start..<line.end, kind: .rule)
            }
            let mode: Mode
            if indent(bytes, line) >= 4 {
                mode = .indentedCode
            } else if isQuote(bytes, line) {
                mode = .quote
            } else if isList(bytes, line) {
                mode = .list
            } else if let header = tableHeader(bytes, line) {
                mode = .table(header)
            } else {
                mode = .paragraph
            }
            return scanOrdinary(bytes, mode: mode, isContinuation: false, midLine: false)
        }
        return nil
    }

    private mutating func emitGraphic(_ match: GraphicMatch, kind: GraphicKind) -> Block? {
        guard !Task.isCancelled else { return nil }
        offset = match.end
        return Block(range: match.range, kind: .code, lineCount: match.lineCount, graphic: kind)
    }

    private mutating func scanCode(_ bytes: UnsafeRawBufferPointer, fence: Fence,
                                   isContinuation: Bool, midLine: Bool) -> Block? {
        let start = offset
        var lineCount = 0
        var isMidLine = midLine
        while offset < bytes.count, lineCount < Self.maximumCodeLines {
            if Task.isCancelled { return nil }
            let budget = maximumBlockBytes - (offset - start)
            if budget < 4 && offset > start { break }
            // Recognize a closing fence using full structural lookahead, even if
            // only one or two bytes remain in this fragment's content budget.
            let fullLine = readLine(bytes, at: offset, budget: maximumBlockBytes)
            if !isMidLine && closingFence(bytes, fullLine, fence) {
                let contentEnd = offset
                offset = fullLine.end
                return Block(range: start..<contentEnd, kind: .code, lineCount: lineCount,
                             isContinuation: isContinuation)
            }
            // Keep normal lines intact across layout fragments. Only a single
            // oversized line needs to be broken in the middle.
            if fullLine.end - offset > budget { break }
            offset = fullLine.end
            lineCount += 1
            isMidLine = !fullLine.complete
        }
        guard !Task.isCancelled else { return nil }
        if offset < bytes.count {
            // Avoid an empty continuation fragment when a closer follows the cap.
            let nextLine = readLine(bytes, at: offset, budget: maximumBlockBytes)
            if !isMidLine && closingFence(bytes, nextLine, fence) {
                let contentEnd = offset
                offset = nextLine.end
                return Block(range: start..<contentEnd, kind: .code, lineCount: lineCount,
                             isContinuation: isContinuation)
            }
            continuation = Continuation(mode: .fenced(fence), midLine: isMidLine)
        }
        return Block(range: start..<min(offset, start + maximumBlockBytes), kind: .code,
                     lineCount: lineCount, isContinuation: isContinuation,
                     continues: continuation != nil)
    }

    private mutating func scanOrdinary(_ bytes: UnsafeRawBufferPointer, mode: Mode,
                                       isContinuation: Bool, midLine: Bool) -> Block? {
        let start = offset
        var lineCount = 0
        var isMidLine = midLine
        // A short row of empty cells is cheap in bytes, but not in text views.
        // Bound both dimensions of work before it reaches the main actor.
        var tableHeader: Block.TableHeader?
        var maxLines = Int.max
        if case .table(let header) = mode {
            tableHeader = header
            maxLines = max(1, 64 / header.columns) + (isContinuation ? 0 : 1)
        } else if case .indentedCode = mode {
            maxLines = Self.maximumCodeLines
        }
        while offset < bytes.count, lineCount < maxLines {
            if Task.isCancelled { return nil }
            let remaining = maximumBlockBytes - (offset - start)
            if remaining < 4 && offset > start { break }
            let fullLine = readLine(bytes, at: offset, budget: maximumBlockBytes)
            if offset != start || isContinuation {
                if !isMidLine && !belongs(bytes, fullLine, to: mode) { break }
                if case .paragraph = mode, !isMidLine,
                   let level = setextLevel(bytes, fullLine), !isContinuation {
                    let titleEnd = offset
                    let rangeEnd = fullLine.end - start <= maximumBlockBytes ? fullLine.end : titleEnd
                    offset = fullLine.end
                    indexHeading(bytes, range: start..<titleEnd, offset: start)
                    return Block(range: start..<rangeEnd, kind: .heading(level), lineCount: lineCount + 1)
                }
            }
            if fullLine.end - offset > remaining { break }
            offset = fullLine.end
            lineCount += 1
            isMidLine = !fullLine.complete
            if case .heading = mode, fullLine.complete { break }
        }
        guard offset > start, !Task.isCancelled else { return nil }
        if offset < bytes.count {
            let line = readLine(bytes, at: offset, budget: maximumBlockBytes)
            if isMidLine || belongs(bytes, line, to: mode) {
                if case .heading = mode, !isMidLine {
                    // A heading ends at the physical newline, never at the next heading.
                } else {
                    continuation = Continuation(mode: mode, midLine: isMidLine)
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        let indented: Bool
        if case .indentedCode = mode { indented = true } else { indented = false }
        return Block(range: start..<offset, kind: mode.kind, lineCount: lineCount,
                     isContinuation: isContinuation, continues: continuation != nil,
                     isIndentedCode: indented, tableHeader: tableHeader)
    }

    private mutating func belongs(_ bytes: UnsafeRawBufferPointer, _ line: Line, to mode: Mode) -> Bool {
        if isBlank(bytes, line) { return false }
        switch mode {
        case .paragraph:
            // Setext underlines must be seen before the rule interruption test.
            if setextLevel(bytes, line) != nil { return true }
            if tableHeader(bytes, line) != nil { return false }
            return atxLevel(bytes, line) == nil && openingFence(bytes, line) == nil
                && !isRule(bytes, line) && !isQuote(bytes, line) && !isList(bytes, line)
                && displayMath(bytes, line) == nil
        case .list:
            return isList(bytes, line) || indent(bytes, line) >= 2
        case .quote:
            return isQuote(bytes, line)
        case .table:
            return containsPipe(bytes, line)
        case .indentedCode:
            return indent(bytes, line) >= 4
        case .heading:
            return false
        case .fenced:
            return true
        }
    }

    private func readLine(_ bytes: UnsafeRawBufferPointer, at start: Int, budget: Int) -> Line {
        let limit = min(bytes.count, start + budget)
        var cursor = start
        while cursor < limit && bytes[cursor] != 10 && bytes[cursor] != 13 { cursor += 1 }
        if cursor < limit {
            var end = cursor + 1
            if bytes[cursor] == 13 && end < bytes.count && bytes[end] == 10 {
                if end < limit { end += 1 }
                else {
                    // Keep CRLF together. With a one-byte budget, leave the pair
                    // for the next fragment instead of losing line context.
                    if cursor > start { return Line(start: start, contentEnd: cursor, end: cursor, complete: false) }
                    return Line(start: start, contentEnd: start, end: end, complete: true)
                }
            }
            return Line(start: start, contentEnd: cursor, end: end, complete: true)
        }
        if cursor == bytes.count {
            return Line(start: start, contentEnd: cursor, end: cursor, complete: true)
        }
        // UTF-8 continuation bytes must remain with their leading byte. At most
        // three bytes need backing up for valid UTF-8; malformed data still moves.
        var boundary = cursor
        var checked = 0
        while boundary > start && boundary < bytes.count && bytes[boundary] & 0xC0 == 0x80 && checked < 3 {
            boundary -= 1
            checked += 1
        }
        if boundary == start { boundary = cursor }
        return Line(start: start, contentEnd: boundary, end: boundary, complete: false)
    }

    private func indent(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Int {
        var cursor = line.start
        var columns = 0
        while cursor < line.contentEnd {
            if bytes[cursor] == 32 { columns += 1 }
            else if bytes[cursor] == 9 { columns += 4 - columns % 4 }
            else { break }
            if columns >= 4 { return columns }
            cursor += 1
        }
        return columns
    }

    private func contentStart(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Int {
        var cursor = line.start
        while cursor < line.contentEnd && bytes[cursor] == 32 { cursor += 1 }
        return cursor
    }

    private func isBlank(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Bool {
        guard line.complete else { return false }
        for byte in bytes[line.content] where byte != 32 && byte != 9 { return false }
        return true
    }

    private func atxLevel(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Int? {
        guard indent(bytes, line) < 4 else { return nil }
        let start = contentStart(bytes, line)
        var cursor = start
        while cursor < line.contentEnd && bytes[cursor] == 35 && cursor - start < 7 { cursor += 1 }
        let level = cursor - start
        guard (1...6).contains(level), cursor == line.contentEnd || bytes[cursor] == 32 || bytes[cursor] == 9 else { return nil }
        return level
    }

    private func headingText(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Range<Int> {
        var start = contentStart(bytes, line)
        while start < line.contentEnd && bytes[start] == 35 { start += 1 }
        while start < line.contentEnd && (bytes[start] == 32 || bytes[start] == 9) { start += 1 }
        var end = line.contentEnd
        while end > start && (bytes[end - 1] == 32 || bytes[end - 1] == 9) { end -= 1 }
        let beforeHashes = end
        while end > start && bytes[end - 1] == 35 { end -= 1 }
        if end == start || (end < beforeHashes && (bytes[end - 1] == 32 || bytes[end - 1] == 9)) {
            while end > start && (bytes[end - 1] == 32 || bytes[end - 1] == 9) { end -= 1 }
        } else { end = beforeHashes }
        return start..<end
    }

    private func setextLevel(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Int? {
        guard line.complete, indent(bytes, line) < 4 else { return nil }
        var cursor = contentStart(bytes, line)
        guard cursor < line.contentEnd, bytes[cursor] == 61 || bytes[cursor] == 45 else { return nil }
        let marker = bytes[cursor]
        while cursor < line.contentEnd && bytes[cursor] == marker { cursor += 1 }
        while cursor < line.contentEnd && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        return cursor == line.contentEnd ? (marker == 61 ? 1 : 2) : nil
    }

    private func isRule(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Bool {
        guard line.complete, indent(bytes, line) < 4 else { return false }
        var marker: UInt8 = 0
        var count = 0
        for byte in bytes[line.content] {
            if byte == 32 || byte == 9 { continue }
            guard byte == 45 || byte == 42 || byte == 95 else { return false }
            if marker == 0 { marker = byte }
            guard byte == marker else { return false }
            count += 1
        }
        return count >= 3
    }

    private func isQuote(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Bool {
        let start = contentStart(bytes, line)
        return indent(bytes, line) < 4 && start < line.contentEnd && bytes[start] == 62
    }

    private func isList(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Bool {
        guard indent(bytes, line) < 4 else { return false }
        var cursor = contentStart(bytes, line)
        guard cursor < line.contentEnd else { return false }
        let first = bytes[cursor]
        if first == 45 || first == 43 || first == 42 { cursor += 1 }
        else if (48...57).contains(first) {
            let start = cursor
            while cursor < line.contentEnd && (48...57).contains(bytes[cursor]) && cursor - start < 10 { cursor += 1 }
            guard cursor - start <= 9 && cursor < line.contentEnd && (bytes[cursor] == 46 || bytes[cursor] == 41) else { return false }
            cursor += 1
        } else { return false }
        return cursor == line.contentEnd || bytes[cursor] == 32 || bytes[cursor] == 9
    }

    private func openingFence(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Fence? {
        guard indent(bytes, line) < 4 else { return nil }
        let start = contentStart(bytes, line)
        guard start < line.contentEnd, bytes[start] == 96 || bytes[start] == 126 else { return nil }
        let marker = bytes[start]
        var cursor = start
        while cursor < line.contentEnd && bytes[cursor] == marker { cursor += 1 }
        guard cursor - start >= 3 else { return nil }
        if marker == 96 {
            for byte in bytes[cursor..<line.contentEnd] where byte == 96 { return nil }
        }
        return Fence(marker: marker, length: cursor - start)
    }

    private func closingFence(_ bytes: UnsafeRawBufferPointer, _ line: Line, _ fence: Fence) -> Bool {
        guard line.complete, indent(bytes, line) < 4 else { return false }
        let start = contentStart(bytes, line)
        var cursor = start
        while cursor < line.contentEnd && bytes[cursor] == fence.marker { cursor += 1 }
        guard cursor - start >= fence.length else { return false }
        while cursor < line.contentEnd && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        return cursor == line.contentEnd
    }

    private func fencedGraphicKind(_ bytes: UnsafeRawBufferPointer, _ line: Line, _ fence: Fence) -> GraphicKind? {
        guard line.complete else { return nil }
        var start = contentStart(bytes, line) + fence.length
        while start < line.contentEnd && (bytes[start] == 32 || bytes[start] == 9) { start += 1 }
        let info = bytes[start..<trimmedEnd(bytes, from: start, to: line.contentEnd)]
        if info.elementsEqual("mermaid".utf8) { return .mermaid }
        if info.elementsEqual("math".utf8) || info.elementsEqual("latex".utf8) { return .math }
        return nil
    }

    private func trimmedEnd(_ bytes: UnsafeRawBufferPointer, from start: Int, to end: Int) -> Int {
        var cursor = end
        while cursor > start && (bytes[cursor - 1] == 32 || bytes[cursor - 1] == 9) { cursor -= 1 }
        return cursor
    }

    private func displayOpeningEnd(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Int? {
        guard indent(bytes, line) < 4 else { return nil }
        let start = contentStart(bytes, line)
        guard line.contentEnd - start >= 2, bytes[start] == 36, bytes[start + 1] == 36 else { return nil }
        return start + 2
    }

    private mutating func displayMath(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> GraphicMatch? {
        guard let start = displayOpeningEnd(bytes, line) else { return nil }
        if let probe = lastMathProbe, probe.start == line.start { return probe.match }
        let match = matchDisplayMath(bytes, line, bodyStart: start)
        if !Task.isCancelled { lastMathProbe = (line.start, match) }
        return match
    }

    private func matchDisplayMath(_ bytes: UnsafeRawBufferPointer, _ line: Line, bodyStart: Int) -> GraphicMatch? {
        guard !Task.isCancelled else { return nil }
        let budget = Self.maximumMathBytes + Self.mathDelimiterAllowance
        let fullLine = line.complete ? line : readLine(bytes, at: line.start, budget: budget)
        guard fullLine.complete, fullLine.end - fullLine.start <= budget else { return nil }
        let end = trimmedEnd(bytes, from: bodyStart, to: fullLine.contentEnd)
        if bodyStart == end {
            return closedGraphic(bytes, bodyStart: fullLine.end, kind: .math, fence: nil)
        }
        guard end - bodyStart >= 2, end - bodyStart - 2 <= Self.maximumMathBytes,
              bytes[bodyStart] != 36, bytes[end - 2] == 36, bytes[end - 1] == 36 else { return nil }
        // The only unescaped dollars must close the display and end the line.
        // Embedded currency and runs of three dollars aren't delimiters.
        var cursor = bodyStart
        while cursor + 1 < end {
            switch bytes[cursor] {
            case 92:
                cursor += 2
            case 36:
                guard cursor == end - 2 else { return nil }
                return GraphicMatch(range: bodyStart..<cursor, end: fullLine.end, lineCount: 1)
            default:
                cursor += 1
            }
        }
        return nil
    }

    private func closedGraphic(_ bytes: UnsafeRawBufferPointer, bodyStart: Int,
                               kind: GraphicKind, fence: Fence?) -> GraphicMatch? {
        let byteCap = kind == .mermaid ? 32_768 : Self.maximumMathBytes
        let lineCap = kind == .mermaid ? 256 : 128
        let delimiterAllowance = fence == nil ? Self.mathDelimiterAllowance : Block.maximumBytes
        var cursor = bodyStart
        var lineCount = 0
        // Speculation leaves scanner state alone. On failure, fenced code uses its
        // established streaming path, and dollar-delimited text stays Markdown.
        while cursor < bytes.count {
            guard !Task.isCancelled else { return nil }
            let remaining = byteCap - (cursor - bodyStart)
            let line = readLine(bytes, at: cursor, budget: remaining + delimiterAllowance)
            guard line.complete else { return nil }
            if let fence {
                if closingFence(bytes, line, fence) {
                    return GraphicMatch(range: bodyStart..<cursor, end: line.end, lineCount: lineCount)
                }
            } else if let end = displayOpeningEnd(bytes, line) {
                guard trimmedEnd(bytes, from: end, to: line.contentEnd) == end else { return nil }
                return GraphicMatch(range: bodyStart..<cursor, end: line.end, lineCount: lineCount)
            } else if openingFence(bytes, line) != nil || atxLevel(bytes, line) != nil {
                // Don't borrow a delimiter from later Markdown after an unclosed display.
                return nil
            }
            guard lineCount < lineCap, line.end - cursor <= remaining else { return nil }
            cursor = line.end
            lineCount += 1
        }
        return nil
    }

    private func containsPipe(_ bytes: UnsafeRawBufferPointer, _ line: Line) -> Bool {
        bytes[line.content].contains(124)
    }

    private func tableHeader(_ bytes: UnsafeRawBufferPointer, _ title: Line) -> Block.TableHeader? {
        guard title.complete, title.end < bytes.count, containsPipe(bytes, title) else { return nil }
        let line = readLine(bytes, at: title.end, budget: maximumBlockBytes)
        guard line.complete, indent(bytes, line) < 4, line.end - title.start <= maximumBlockBytes else { return nil }
        var cursor = contentStart(bytes, line)
        if cursor < line.contentEnd && bytes[cursor] == 124 { cursor += 1 }
        var cells = 0
        while cursor < line.contentEnd {
            while cursor < line.contentEnd && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
            if cursor < line.contentEnd && bytes[cursor] == 58 { cursor += 1 }
            var dashes = 0
            while cursor < line.contentEnd && bytes[cursor] == 45 { cursor += 1; dashes += 1 }
            guard dashes > 0 else { return nil }
            if cursor < line.contentEnd && bytes[cursor] == 58 { cursor += 1 }
            while cursor < line.contentEnd && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
            cells += 1
            if cursor == line.contentEnd { break }
            guard bytes[cursor] == 124 else { return nil }
            cursor += 1
            while cursor < line.contentEnd && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        }
        guard cells > 0, containsPipe(bytes, line) else { return nil }
        return Block.TableHeader(range: title.start..<line.end, columns: cells)
    }

    private mutating func indexHeading(_ bytes: UnsafeRawBufferPointer, range: Range<Int>, offset: Int) {
        let title = String(decoding: bytes[range], as: UTF8.self).lowercased()
        var slug = ""
        // GitHub-like slugs, intentionally not a promise of GitHub's full inline
        // HTML/entity/emoji normalization. Ordinary Unicode letters are retained.
        for scalar in title.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" {
                slug.unicodeScalars.append(scalar)
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !slug.isEmpty && !slug.hasSuffix("-") { slug.append("-") }
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        let base = slug
        var count = slugCounts[base, default: 0]
        while headings[slug] != nil { count += 1; slug = "\(base)-\(count)" }
        slugCounts[base] = count
        headings[slug] = offset
    }

    private func referenceDefinition(_ bytes: UnsafeRawBufferPointer, _ line: Line)
        -> (label: String, destination: String, end: Int)? {
        guard line.complete, indent(bytes, line) < 4 else { return nil }
        var cursor = contentStart(bytes, line)
        guard cursor < line.contentEnd && bytes[cursor] == 91 else { return nil }
        let labelStart = cursor + 1
        // Footnotes are not ordinary link definitions and must stay visible until
        // a dedicated footnote parser is implemented.
        guard labelStart < line.contentEnd, bytes[labelStart] != 94 else { return nil }
        cursor += 1
        while cursor < line.contentEnd && bytes[cursor] != 93 {
            if bytes[cursor] == 91 { return nil }
            if bytes[cursor] == 92 && cursor + 1 < line.contentEnd { cursor += 1 }
            cursor += 1
            if cursor - labelStart > 999 { return nil }
        }
        guard cursor + 1 < line.contentEnd && bytes[cursor + 1] == 58 else { return nil }
        let label = Self.normalizedLabel(String(decoding: bytes[labelStart..<cursor], as: UTF8.self))
        guard !label.isEmpty else { return nil }
        cursor += 2
        while cursor < line.contentEnd && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        var destinationLine = line
        if cursor == line.contentEnd {
            guard line.end < bytes.count else { return nil }
            destinationLine = readLine(bytes, at: line.end, budget: maximumBlockBytes)
            guard destinationLine.complete, indent(bytes, destinationLine) < 4 else { return nil }
            cursor = contentStart(bytes, destinationLine)
        }
        guard let destination = parseDestination(bytes, from: cursor, end: destinationLine.contentEnd) else { return nil }
        cursor = destination.end
        while cursor < destinationLine.contentEnd && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        if cursor < destinationLine.contentEnd {
            guard validTitle(bytes, from: cursor, end: destinationLine.contentEnd) else { return nil }
        }
        var end = destinationLine.end
        if cursor == destinationLine.contentEnd && end < bytes.count {
            let titleLine = readLine(bytes, at: end, budget: maximumBlockBytes)
            if titleLine.complete && indent(bytes, titleLine) < 4
                && validTitle(bytes, from: contentStart(bytes, titleLine), end: titleLine.contentEnd) {
                end = titleLine.end
            }
        }
        return (label, destination.value, end)
    }

    private func parseDestination(_ bytes: UnsafeRawBufferPointer, from start: Int, end: Int)
        -> (value: String, end: Int)? {
        guard start < end else { return nil }
        var cursor = start
        let angle = bytes[cursor] == 60
        if angle { cursor += 1 }
        let valueStart = cursor
        var depth = 0
        while cursor < end {
            let byte = bytes[cursor]
            if byte == 92 && cursor + 1 < end { cursor += 2; continue }
            if angle {
                if byte == 62 { break }
                if byte == 60 { return nil }
            } else {
                if byte == 32 || byte == 9 { break }
                if byte < 32 { return nil }
                if byte == 40 { depth += 1; if depth > 32 { return nil } }
                if byte == 41 { depth -= 1; if depth < 0 { return nil } }
            }
            cursor += 1
        }
        guard angle ? (cursor < end && bytes[cursor] == 62) : (depth == 0 && cursor > start) else { return nil }
        let value = String(decoding: bytes[valueStart..<cursor], as: UTF8.self)
        if angle { cursor += 1 }
        // Title must be separated by whitespace from the destination.
        guard cursor == end || bytes[cursor] == 32 || bytes[cursor] == 9 else { return nil }
        return (value, cursor)
    }

    private func validTitle(_ bytes: UnsafeRawBufferPointer, from start: Int, end: Int) -> Bool {
        guard start < end else { return false }
        let opener = bytes[start]
        guard opener == 34 || opener == 39 || opener == 40 else { return false }
        let closer: UInt8 = opener == 40 ? 41 : opener
        var cursor = start + 1
        while cursor < end {
            if bytes[cursor] == 92 && cursor + 1 < end { cursor += 2; continue }
            if bytes[cursor] == closer {
                cursor += 1
                while cursor < end && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
                return cursor == end
            }
            cursor += 1
        }
        return false
    }
}
