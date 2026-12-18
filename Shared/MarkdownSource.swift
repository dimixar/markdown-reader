import Foundation

/// Owned bytes for a parser request (or the entire input for an in-memory scan).
/// Parser ranges always refer to absolute offsets in the original document.
struct MarkdownSource: Sendable {
    struct Slice: Sendable {
        let data: Data
        let origin: Int

        func contains(_ range: Range<Int>) -> Bool {
            range.lowerBound >= origin && range.upperBound - origin <= data.count
        }

        func text(_ range: Range<Int>) -> String {
            precondition(contains(range), "Source bytes were not included in this parser request")
            let local = (range.lowerBound - origin)..<(range.upperBound - origin)
            return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                String(decoding: bytes[local], as: UTF8.self)
            }
        }
    }

    private let body: Slice
    private let header: Slice?
    var data: Data { body.data }

    init(data: Data) { self.init(data: data, origin: 0, header: nil) }

    init(data: Data, origin: Int, header: Slice?) {
        body = Slice(data: data, origin: origin)
        self.header = header
    }

    func text(_ range: Range<Int>) -> String {
        if body.contains(range) { return body.text(range) }
        return (header ?? body).text(range)
    }

    func text(_ block: Block) -> String { text(block.range) }
}

enum GraphicKind: Hashable, Sendable { case mermaid, math }

/// A cheap source descriptor, not a parsed Markdown AST.
struct Block: Sendable, Equatable {
    static let maximumBytes = 4_096

    enum Kind: Sendable, Equatable {
        case heading(UInt8), paragraph, list, quote, callout, frontMatter, code, table, rule
    }

    enum Callout: UInt8, Sendable {
        case note = 1, tip, important, warning, caution

        init?(marker: String) {
            switch marker.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
            case "> [!NOTE]": self = .note
            case "> [!TIP]": self = .tip
            case "> [!IMPORTANT]": self = .important
            case "> [!WARNING]": self = .warning
            case "> [!CAUTION]": self = .caution
            default: return nil
            }
        }

        var title: String {
            switch self {
            case .note: return "Note"
            case .tip: return "Tip"
            case .important: return "Important"
            case .warning: return "Warning"
            case .caution: return "Caution"
            }
        }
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

    private struct Flags: OptionSet, Sendable {
        let rawValue: UInt8
        static let continuation = Self(rawValue: 1 << 0)
        static let continues = Self(rawValue: 1 << 1)
        static let indentedCode = Self(rawValue: 1 << 2)
        // Bits 3...5 store the callout type.
        static let startsMidLine = Self(rawValue: 1 << 6)
        static let literal = Self(rawValue: 1 << 7)
    }

    static let maximumLineCount = Int(UInt32.max)

    // Keep byte offsets full-width. The remaining fields share the last eight
    // bytes, for a 32-byte descriptor on 64-bit macOS (regression-tested).
    let range: Range<Int>
    let tableHeader: TableHeader?
    private let storedLineCount: UInt32
    let kind: Kind
    /// Complete, bounded render candidate. The code kind also provides a literal fallback.
    let graphic: GraphicKind?
    private let flags: Flags

    /// Source lines touched by this fragment; a split long line counts as one.
    var lineCount: Int { Int(storedLineCount) }
    var isContinuation: Bool { flags.contains(.continuation) }
    var continues: Bool { flags.contains(.continues) }
    /// Only true for four-column indented code, never for fenced contents.
    var isIndentedCode: Bool { flags.contains(.indentedCode) }
    var startsMidLine: Bool { flags.contains(.startsMidLine) }
    var isLiteral: Bool { flags.contains(.literal) }
    var callout: Callout? { Callout(rawValue: (flags.rawValue >> 3) & 7) }
    var calloutTitle: String? { callout?.title }

    init(range: Range<Int>, kind: Kind, lineCount: Int = 1,
         isContinuation: Bool = false, continues: Bool = false, isIndentedCode: Bool = false,
         tableHeader: TableHeader? = nil, graphic: GraphicKind? = nil, callout: Callout? = nil,
         startsMidLine: Bool = false, isLiteral: Bool = false) {
        guard let storedLineCount = UInt32(exactly: lineCount) else {
            preconditionFailure("Block line count must be nonnegative and fit its descriptor")
        }
        if case .heading(let level) = kind {
            precondition((1...6).contains(level), "Markdown heading levels are 1 through 6")
        }
        self.range = range
        self.tableHeader = tableHeader
        self.storedLineCount = storedLineCount
        self.kind = kind
        self.graphic = graphic
        var flags: Flags = []
        if isContinuation { flags.insert(.continuation) }
        if continues { flags.insert(.continues) }
        if isIndentedCode { flags.insert(.indentedCode) }
        if startsMidLine { flags.insert(.startsMidLine) }
        if isLiteral { flags.insert(.literal) }
        if let callout { flags.formUnion(Flags(rawValue: callout.rawValue << 3)) }
        self.flags = flags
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
struct MarkdownScanner: Sendable {
    struct ScanBatch: Sendable {
        let blocks: [Block]
        let isAtEnd: Bool
        /// Bytes returned by new reads for this batch, excluding carried overlap.
        let bytesRead: Int
    }

    struct IndexLimits: Sendable {
        var blocks = 1_000_000
        var headings = 100_000
        var headingBytes = 16 * 1024 * 1024
        var references = 25_000
        var referenceBytes = 8 * 1024 * 1024
        var fences = 200_000
    }

    struct MetadataLimitHits: OptionSet, Sendable {
        let rawValue: UInt8
        static let headings = Self(rawValue: 1 << 0)
        static let references = Self(rawValue: 1 << 1)
        static let fences = Self(rawValue: 1 << 2)
    }

    struct ScanLimitExceeded: LocalizedError {
        enum Resource: Sendable { case blocks }
        let resource = Resource.blocks
        let limit: Int
        let offset: Int

        var errorDescription: String? {
            "Rich preview stopped: this file exceeds the limit of \(limit.formatted()) Markdown blocks."
        }
    }

    /// One record per ordinary fenced block, capped independently of Block storage.
    struct FenceDescriptor: Sendable {
        let id: Int
        var bodyRange: Range<Int>
        let language: String?
        var isClosed: Bool
        var isComplete: Bool
    }

    private(set) var fences: [FenceDescriptor] = []
    private var activeFence: Int?

    /// Includes empty fenced blocks. An unavailable or unfinished record disables copy.
    func fence(for block: Block) -> FenceDescriptor? { Self.fence(for: block, in: fences) }

    static func fence(for block: Block, in fences: [FenceDescriptor]) -> FenceDescriptor? {
        guard block.kind == .code, !block.isIndentedCode, block.graphic == nil else { return nil }
        var lo = 0, hi = fences.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if fences[mid].bodyRange.lowerBound <= block.range.lowerBound { lo = mid + 1 }
            else { hi = mid }
        }
        guard lo > 0 else { return nil }
        let item = fences[lo - 1]
        guard block.range.lowerBound >= item.bodyRange.lowerBound,
              block.range.upperBound <= item.bodyRange.upperBound else { return nil }
        return item
    }

    private static let maximumCodeLines = 40
    private static let maximumMathBytes = 8_192
    private static let mathDelimiterAllowance = 128
    // A render candidate can inspect 4 KiB of opening line, then a 32 KiB
    // Mermaid body and up to 4 KiB of closing line (plus a UTF-8/CRLF probe).
    // Ordinary fragments, tables and references require less. The scanner
    // yields between such candidates, not midway through a lookahead probe.
    private static let fileLookahead = 64 * 1024

    private enum Input: Sendable {
        case memory(MarkdownSource)
        case file(SourceFile)
    }

    private struct Window: Sendable {
        let data: Data
        let origin: Int
        var end: Int { origin + data.count }

        func scanEnd(fileLength: Int) -> Int {
            end == fileLength ? end : max(origin, end - MarkdownScanner.fileLookahead)
        }
    }

    /// Borrowed bytes for one attempt; `count` is the real file length, not
    /// the end of the rolling window. All access remains inside the window.
    private struct Bytes {
        let storage: UnsafeRawBufferPointer
        let origin: Int
        let count: Int
        var end: Int { origin + storage.count }

        subscript(_ index: Int) -> UInt8 { storage[index - origin] }
        subscript(_ range: Range<Int>) -> Slice<UnsafeRawBufferPointer> {
            storage[(range.lowerBound - origin)..<(range.upperBound - origin)]
        }
    }

    private let input: Input
    private let maximumBlockBytes: Int
    private let limits: IndexLimits?
    private var window: Window?
    private var emittedBlocks = 0
    private var checkedFrontMatter = false
    private var headingBytes = 0
    private var referenceBytes = 0
    private var blockLimit: ScanLimitExceeded?
    // Invalid long delimiters may replay literal ranges once. Report a monotonic
    // high-water mark to file clients while that replay emits descriptors.
    private var cursor = 0
    private var probeHighWater = 0
    var offset: Int { max(cursor, probeHighWater) }
    private(set) var headings: [String: Int] = [:]
    private(set) var references: [String: String] = [:]
    private(set) var incompleteMetadata: MetadataLimitHits = []

    private struct Fence: Sendable {
        let marker: UInt8
        let length: Int
    }

    private enum Mode: Sendable {
        case paragraph, list, quote, indentedCode
        case callout(Block.Callout)
        case table(Block.TableHeader)
        case fenced(Fence)
        case heading(UInt8)

        var kind: Block.Kind {
            switch self {
            case .paragraph: return .paragraph
            case .list: return .list
            case .quote: return .quote
            case .callout: return .callout
            case .table: return .table
            case .indentedCode, .fenced: return .code
            case .heading(let level): return .heading(level)
            }
        }
    }

    private struct Continuation: Sendable {
        let mode: Mode
        let midLine: Bool
        var allowsLazyQuote = true
    }

    private struct Line {
        let start: Int
        let contentEnd: Int
        let end: Int
        let complete: Bool
        var content: Range<Int> { start..<contentEnd }
    }

    private struct GraphicMatch: Sendable {
        let range: Range<Int>
        let end: Int
        let lineCount: Int
    }

    // A delimiter line can outlive a file window. Keep only the first range
    // and syntax state. A closer also holds back the last body descriptor so
    // it can finish that fragment without inventing an empty continuation.
    private struct FenceProbe: Sendable {
        let first: Range<Int>
        let fence: Fence
        var markers: Int
        var inMarkers: Bool
        let body: Block?
        let language: String?
    }

    private var continuation: Continuation?
    private var fenceProbe: FenceProbe?
    private var literalFenceInfo = false
    private var slugCounts: [String: Int] = [:]
    // Paragraph interruption and the following next() may inspect the same line.
    // Cache the result (including a failed candidate) without retaining source text.
    private var lastMathProbe: (start: Int, match: GraphicMatch?)?

    init(source: MarkdownSource, maximumBlockBytes: Int = Block.maximumBytes) {
        // Each counted line costs at least one byte, including a recognized
        // setext underline. Reserve one count for an underline outside the body.
        precondition((64..<Block.maximumLineCount).contains(maximumBlockBytes),
                     "Fragment size must allow structural lookahead and fit the block line count")
        input = .memory(source)
        self.maximumBlockBytes = maximumBlockBytes
        limits = nil
        skipBOM(in: source.data)
    }

    init(file: SourceFile, limits: IndexLimits = IndexLimits()) {
        precondition(limits.blocks >= 0 && limits.headings >= 0 && limits.headingBytes >= 0
                     && limits.references >= 0 && limits.referenceBytes >= 0 && limits.fences >= 0)
        input = .file(file)
        maximumBlockBytes = Block.maximumBytes
        self.limits = limits
    }

    private mutating func skipBOM(in data: Data) {
        // A UTF-8 BOM is not Markdown content. Offsets remain source-relative.
        if data.prefix(3).elementsEqual([0xEF, 0xBB, 0xBF]) { cursor = 3 }
    }

    /// In-memory scan, returning nil at EOF or cancellation.
    mutating func next() -> Block? {
        guard case .memory(let source) = input else {
            preconditionFailure("Use scanBatch for a file-backed scan")
        }
        if Task.isCancelled { return nil }
        return source.data.withUnsafeBytes { raw in
            let bytes = Bytes(storage: raw, origin: 0, count: raw.count)
            repeat {
                if let block = scan(bytes, stopAt: raw.count) { return block }
            } while fenceProbe != nil && !Task.isCancelled
            return nil
        }
    }

    /// File-backed scan. An empty nonfinal batch consumed source that produced
    /// no descriptors (for example definitions or blank lines). Work pauses at
    /// the byte boundary except for one already-started bounded candidate.
    mutating func scanBatch(maximumBytes: Int, maximumBlocks: Int) throws -> ScanBatch {
        guard case .file(let file) = input, let limits else {
            preconditionFailure("Use next for an in-memory scan")
        }
        precondition(maximumBytes > 0 && maximumBlocks > 0)
        try Task.checkCancellation()
        if let blockLimit { throw blockLimit }
        guard cursor < file.length else {
            try file.validateUnchanged()
            return ScanBatch(blocks: [], isAtEnd: true, bytesRead: 0)
        }

        if fenceProbe != nil { probeHighWater = cursor }
        let requestedEnd = cursor + min(maximumBytes, file.length - cursor,
                                        SourceFile.maximumReadBytes - Self.fileLookahead)
        let bytesRead: Int
        if let window, window.origin <= cursor, window.scanEnd(fileLength: file.length) > cursor {
            try file.validateUnchanged()
            bytesRead = 0
        } else {
            bytesRead = try refill(file: file, through: requestedEnd)
        }
        let current = window!
        let stopAt = min(requestedEnd, current.scanEnd(fileLength: file.length))
        if cursor == 0 { skipBOM(in: current.data) }
        var blocks: [Block] = []
        current.data.withUnsafeBytes { raw in
            let bytes = Bytes(storage: raw, origin: current.origin, count: file.length)
            while cursor < stopAt && blocks.count < maximumBlocks {
                let batchOffset = cursor
                guard let block = scan(bytes, stopAt: stopAt) else { break }
                guard emittedBlocks < limits.blocks else {
                    blockLimit = ScanLimitExceeded(limit: limits.blocks, offset: max(batchOffset, block.range.lowerBound))
                    break
                }
                blocks.append(block)
                emittedBlocks += 1
                // An invalid long delimiter can require a previous window.
                if cursor < current.origin { break }
            }
        }
        try file.validateUnchanged()
        let isAtEnd = blockLimit == nil && cursor == file.length
        if isAtEnd || blockLimit != nil { window = nil }
        if blocks.isEmpty, let blockLimit { throw blockLimit }
        return ScanBatch(blocks: blocks, isAtEnd: isAtEnd, bytesRead: bytesRead)
    }

    private mutating func refill(file: SourceFile, through scanEnd: Int) throws -> Int {
        let end = scanEnd + min(Self.fileLookahead, file.length - scanEnd)
        let carriedEnd: Int
        var data: Data
        var prefixBytes = 0
        if let window, cursor < window.end, window.origin < end {
            carriedEnd = min(window.end, end)
            if cursor < window.origin {
                // A failed delimiter probe can replay from behind the window.
                // Read the gap, but reuse the overlap (including read-ahead).
                data = try file.read(cursor..<window.origin)
                prefixBytes = data.count
                data.append(window.data.prefix(carriedEnd - window.origin))
            } else {
                data = window.data.subdata(in: (cursor - window.origin)..<(carriedEnd - window.origin))
            }
        } else {
            carriedEnd = cursor
            data = Data()
        }
        if carriedEnd < end {
            let fresh = try file.read(carriedEnd..<end)
            if data.isEmpty { data = fresh } else { data.append(fresh) }
        }
        window = Window(data: data, origin: cursor)
        return prefixBytes + (end - carriedEnd)
    }

    static func normalizedLabel(_ label: String) -> String {
        // CommonMark labels are whitespace-folded and Unicode case-folded.
        label.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private mutating func scan(_ bytes: Bytes, stopAt: Int) -> Block? {
        while cursor < stopAt {
            if Task.isCancelled { return nil }
            if fenceProbe != nil { return resumeFenceProbe(bytes, stopAt: stopAt) }
            if literalFenceInfo {
                let line = readLine(bytes, at: cursor, budget: maximumBlockBytes)
                cursor = line.end
                literalFenceInfo = !line.complete
                return Block(range: line.start..<line.end, kind: .paragraph, isContinuation: true,
                             continues: literalFenceInfo, startsMidLine: true, isLiteral: true)
            }
            if let state = continuation {
                continuation = nil
                if case .fenced(let fence) = state.mode {
                    return scanCode(bytes, fence: fence, isContinuation: true, midLine: state.midLine)
                }
                if let block = scanOrdinary(bytes, mode: state.mode, isContinuation: true,
                                            midLine: state.midLine, lazyQuote: state.allowsLazyQuote) {
                    return block
                }
                continue
            }

            let line = readLine(bytes, at: cursor, budget: maximumBlockBytes)
            if !checkedFrontMatter {
                checkedFrontMatter = true
                if let end = frontMatterEnd(bytes, opening: line) {
                    cursor = end
                    return Block(range: line.start..<end, kind: .frontMatter)
                }
            }
            if isBlank(bytes, line) {
                cursor = line.end
                continue
            }
            if let definition = referenceDefinition(bytes, line) {
                indexReference(bytes, label: definition.label, destination: definition.destination)
                cursor = definition.end
                continue
            }
            if let fence = openingFence(bytes, line) {
                if let kind = fencedGraphicKind(bytes, line, fence),
                   let match = closedGraphic(bytes, bodyStart: line.end, kind: kind, fence: fence) {
                    return emitGraphic(match, kind: kind)
                }
                if Task.isCancelled { return nil }
                // Index only ordinary fenced code; graphics retain their existing path.
                let language = fenceLanguage(bytes, line, fence)
                cursor = line.end
                if line.complete {
                    beginFence(id: line.start, language: language)
                    return scanCode(bytes, fence: fence, isContinuation: false, midLine: false)
                }
                fenceProbe = FenceProbe(first: line.start..<line.end, fence: fence, markers: fence.length,
                                        inMarkers: contentStart(bytes, line) + fence.length == line.contentEnd,
                                        body: nil, language: language)
                continue
            }
            if let match = displayMath(bytes, line) { return emitGraphic(match, kind: .math) }
            if Task.isCancelled { return nil }
            if let level = atxLevel(bytes, line) {
                indexHeading(bytes, range: headingText(bytes, line), offset: line.start, complete: line.complete)
                return scanOrdinary(bytes, mode: .heading(level), isContinuation: false, midLine: false)
            }
            if isRule(bytes, line) {
                cursor = line.end
                return Block(range: line.start..<line.end, kind: .rule)
            }
            let mode: Mode
            if indent(bytes, line) >= 4 {
                mode = .indentedCode
            } else if isQuote(bytes, line) {
                if let callout = calloutType(bytes, line) { mode = .callout(callout) }
                else { mode = .quote }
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

    // A front matter probe never exceeds one ordinary fragment, so it remains
    // inside the scanner's 64 KiB lookahead and falls back without consuming.
    private func frontMatterEnd(_ bytes: Bytes, opening: Line) -> Int? {
        guard opening.complete, bytes[opening.content].elementsEqual("---".utf8) else { return nil }
        var cursor = opening.end, lines = 0, hasKey = false
        while cursor < bytes.count && cursor - opening.start < maximumBlockBytes && lines < 64 {
            let line = readLine(bytes, at: cursor, budget: maximumBlockBytes - (cursor - opening.start))
            guard line.complete else { return nil }
            if bytes[line.content].elementsEqual("---".utf8) {
                return hasKey ? line.end : nil
            }
            // Require a conservative first mapping key; headings, links and
            // arbitrary Markdown containing a colon must not hide anchors.
            if !hasKey && !isBlank(bytes, line) {
                var i = line.start
                while i < line.contentEnd {
                    let c = bytes[i]
                    guard (65...90).contains(c) || (97...122).contains(c)
                        || (48...57).contains(c) || c == 95 || c == 45 else { break }
                    i += 1
                }
                guard i > line.start, i < line.contentEnd, bytes[i] == 58,
                      i + 1 == line.contentEnd || bytes[i + 1] == 32 || bytes[i + 1] == 9 else { return nil }
                hasKey = true
            } else if hasKey, line.start < line.contentEnd {
                // A top-level plain word or sentence cannot continue a mapping
                // without a key separator. Leave ambiguous YAML alone: comments
                // (even ##), indentation, sequence entries and flow delimiters.
                let first = bytes[line.start]
                if ((65...90).contains(first) || (97...122).contains(first)),
                   !bytes[line.content].contains(58) { return nil }
            }
            cursor = line.end
            lines += 1
        }
        return nil
    }

    private func calloutType(_ bytes: Bytes, _ line: Line) -> Block.Callout? {
        guard line.complete else { return nil }
        return Block.Callout(marker: String(decoding: bytes[line.content], as: UTF8.self))
    }

    private func fenceLanguage(_ bytes: Bytes, _ line: Line, _ fence: Fence) -> String? {
        if fences.count >= (limits?.fences ?? 200_000) { return nil }
        var start = contentStart(bytes, line) + fence.length
        while start < line.contentEnd && (bytes[start] == 32 || bytes[start] == 9) { start += 1 }
        var end = start
        while end < line.contentEnd && bytes[end] != 32 && bytes[end] != 9 && end - start <= 64 { end += 1 }
        let completeToken = end < line.contentEnd || line.complete
        let candidate = completeToken && end > start && end - start <= 64
            ? String(decoding: bytes[start..<end], as: UTF8.self).lowercased() : ""
        // Static small-string aliases only: unknown tags remain copyable, but
        // never retain unbounded or heap-backed per-fence language data.
        let language: String?
        switch candidate {
        case "swift": language = "swift"
        case "python", "py": language = "python"
        case "javascript", "js": language = "javascript"
        case "typescript", "ts": language = "typescript"
        case "json": language = "json"
        case "bash", "sh", "shell": language = "bash"
        case "c": language = "c"
        case "cpp", "c++": language = "cpp"
        default: language = nil
        }
        return language
    }

    private mutating func beginFence(id: Int, language: String?) {
        activeFence = nil
        if let limits, emittedBlocks >= limits.blocks { return }
        let cap = limits?.fences ?? 200_000
        guard fences.count < cap else { incompleteMetadata.insert(.fences); return }
        activeFence = fences.count
        fences.append(FenceDescriptor(id: id, bodyRange: cursor..<cursor,
                                      language: language, isClosed: false, isComplete: false))
    }

    private mutating func finishFence(at end: Int, closed: Bool) {
        guard let i = activeFence else { return }
        fences[i].bodyRange = fences[i].bodyRange.lowerBound..<end
        fences[i].isClosed = closed
        fences[i].isComplete = true
        activeFence = nil
    }

    private mutating func emitGraphic(_ match: GraphicMatch, kind: GraphicKind) -> Block? {
        guard !Task.isCancelled else { return nil }
        cursor = match.end
        return Block(range: match.range, kind: .code, lineCount: match.lineCount, graphic: kind)
    }

    // Called only for an incomplete line at a physical line boundary.
    private mutating func probeCloser(_ bytes: Bytes, _ line: Line, _ fence: Fence,
                                      start: Int, lineCount: Int, isContinuation: Bool) -> Bool {
        guard indent(bytes, line) < 4 else { return false }
        let first = contentStart(bytes, line)
        var end = first
        while end < line.contentEnd && bytes[end] == fence.marker { end += 1 }
        let inMarkers = end == line.contentEnd
        if !inMarkers {
            guard end - first >= fence.length,
                  bytes[end..<line.contentEnd].allSatisfy({ $0 == 32 || $0 == 9 }) else { return false }
        }
        let body = Block(range: start..<line.start, kind: .code, lineCount: lineCount,
                         isContinuation: isContinuation)
        fenceProbe = FenceProbe(first: line.start..<line.end, fence: fence, markers: end - first,
                                inMarkers: inMarkers, body: body, language: nil)
        cursor = line.end
        return true
    }

    private mutating func resumeFenceProbe(_ bytes: Bytes, stopAt: Int) -> Block? {
        var probe = fenceProbe!
        while cursor < stopAt {
            if Task.isCancelled { return nil }
            let line = readLine(bytes, at: cursor, budget: maximumBlockBytes)
            var i = line.start
            if probe.inMarkers {
                while i < line.contentEnd && bytes[i] == probe.fence.marker { i += 1 }
                probe.markers += i - line.start
                probe.inMarkers = i == line.contentEnd
            }
            cursor = line.end
            if let body = probe.body {
                let enough = probe.markers >= probe.fence.length
                if (!enough && (!probe.inMarkers || line.complete))
                    || bytes[i..<line.contentEnd].contains(where: { $0 != 32 && $0 != 9 }) {
                    return rejectFenceProbe(probe)
                }
                if line.complete {
                    fenceProbe = nil
                    finishFence(at: probe.first.lowerBound, closed: true)
                    return body
                }
            } else {
                if probe.fence.marker == 96 && bytes[i..<line.contentEnd].contains(96) {
                    return rejectFenceProbe(probe)
                }
                if line.complete {
                    fenceProbe = nil
                    beginFence(id: probe.first.lowerBound, language: probe.language)
                    let fence = Fence(marker: probe.fence.marker, length: probe.markers)
                    return scanCode(bytes, fence: fence, isContinuation: false, midLine: false)
                }
            }
        }
        fenceProbe = probe
        return nil
    }

    // Only failed probes replay bytes. Emit the already-known first range now,
    // then resume at a scalar boundary without probing the same line again.
    private mutating func rejectFenceProbe(_ probe: FenceProbe) -> Block {
        fenceProbe = nil
        guard let body = probe.body else {
            cursor = probe.first.upperBound
            literalFenceInfo = true
            return Block(range: probe.first, kind: .paragraph, continues: true, isLiteral: true)
        }
        let range = body.range.isEmpty ? probe.first : body.range
        cursor = range.upperBound
        continuation = Continuation(mode: .fenced(probe.fence), midLine: true)
        if let i = activeFence { fences[i].bodyRange = fences[i].bodyRange.lowerBound..<cursor }
        return Block(range: range, kind: .code, lineCount: max(1, body.lineCount),
                     isContinuation: body.isContinuation, continues: true)
    }

    private mutating func scanCode(_ bytes: Bytes, fence: Fence,
                                   isContinuation: Bool, midLine: Bool) -> Block? {
        // scanBatch must still distinguish an overflow block from genuine EOF
        // after trailing definitions. Don't let a rejected continuation extend
        // or complete a copyable range past the last admitted code fragment.
        if let limits, emittedBlocks >= limits.blocks { activeFence = nil }
        let start = cursor
        var lineCount = 0
        var isMidLine = midLine
        while cursor < bytes.count {
            if Task.isCancelled { return nil }
            // Check for a closer even at the exact byte/line cap: it belongs
            // to this fragment and must not generate an empty continuation.
            let line = readLine(bytes, at: cursor, budget: maximumBlockBytes)
            if !isMidLine {
                if closingFence(bytes, line, fence) {
                    cursor = line.end
                    finishFence(at: line.start, closed: true)
                    return Block(range: start..<line.start, kind: .code, lineCount: lineCount,
                                 isContinuation: isContinuation)
                }
                if !line.complete && probeCloser(bytes, line, fence, start: start,
                                                 lineCount: lineCount, isContinuation: isContinuation) {
                    return nil
                }
            }
            let budget = maximumBlockBytes - (cursor - start)
            if lineCount == Self.maximumCodeLines || budget < 4 || line.end - cursor > budget {
                continuation = Continuation(mode: .fenced(fence), midLine: isMidLine)
                break
            }
            cursor = line.end
            lineCount += 1
            isMidLine = !line.complete
        }
        guard !Task.isCancelled else { return nil }
        if let i = activeFence {
            fences[i].bodyRange = fences[i].bodyRange.lowerBound..<cursor
            if cursor == bytes.count { finishFence(at: cursor, closed: false) }
        }
        return Block(range: start..<cursor, kind: .code, lineCount: lineCount,
                     isContinuation: isContinuation, continues: continuation != nil)
    }

    private mutating func scanOrdinary(_ bytes: Bytes, mode: Mode,
                                       isContinuation: Bool, midLine: Bool, lazyQuote: Bool = true) -> Block? {
        let start = cursor
        var lineCount = 0
        var isMidLine = midLine
        // A short row of empty cells is cheap in bytes, but not in text views.
        // Bound both dimensions of work before it reaches the main actor.
        var tableHeader: Block.TableHeader?
        var literalRow = false
        var allowsLazyQuote = lazyQuote
        var previousListLine: Line?
        var maxLines = Int.max
        if case .table(let header) = mode {
            tableHeader = header
            maxLines = max(1, 64 / header.columns) + (isContinuation ? 0 : 1)
        } else if case .indentedCode = mode {
            maxLines = Self.maximumCodeLines
        }
        while cursor < bytes.count, lineCount < maxLines {
            if Task.isCancelled { return nil }
            let remaining = maximumBlockBytes - (cursor - start)
            if remaining < 4 && cursor > start { break }
            let fullLine = readLine(bytes, at: cursor, budget: maximumBlockBytes)
            if cursor != start || isContinuation {
                if !isMidLine && !belongs(bytes, fullLine, to: mode, allowsLazyQuote: allowsLazyQuote) {
                    guard let item = previousListLine,
                          let sibling = looseListSibling(bytes, item: item, blank: fullLine, budget: remaining)
                    else { break }
                    // Reserve the entire blank + paragraph + sibling together;
                    // never commit a guess that requires another fragment.
                    cursor = sibling.end
                    lineCount += 3
                    previousListLine = sibling
                    continue
                }
                if case .paragraph = mode, !isMidLine,
                   let level = setextLevel(bytes, fullLine), !isContinuation {
                    let titleEnd = cursor
                    let rangeEnd = fullLine.end - start <= maximumBlockBytes ? fullLine.end : titleEnd
                    cursor = fullLine.end
                    indexHeading(bytes, range: start..<titleEnd, offset: start)
                    return Block(range: start..<rangeEnd, kind: .heading(level), lineCount: lineCount + 1)
                }
            }
            if fullLine.end - cursor > remaining { break }
            // A synthetic table header would shift the tail of a long cell into
            // column one. Isolate *every* piece of that row, up to its newline.
            if tableHeader != nil && (isMidLine || !fullLine.complete) {
                if cursor != start { break }
                literalRow = true
            }
            switch mode {
            case .list:
                previousListLine = isMidLine ? nil : fullLine
            case .quote, .callout:
                // A marked blank ends lazy continuation. Carry the decision
                // across oversized whitespace until the physical line ends.
                if isMidLine {
                    allowsLazyQuote = allowsLazyQuote || bytes[fullLine.content].contains { $0 != 32 && $0 != 9 }
                } else if isQuote(bytes, fullLine) {
                    let body = (contentStart(bytes, fullLine) + 1)..<fullLine.contentEnd
                    allowsLazyQuote = bytes[body].contains { $0 != 32 && $0 != 9 }
                }
            default: break
            }
            cursor = fullLine.end
            lineCount += 1
            isMidLine = !fullLine.complete
            if literalRow { break }
            if case .heading = mode, fullLine.complete { break }
        }
        guard cursor > start, !Task.isCancelled else { return nil }
        if cursor < bytes.count {
            let line = readLine(bytes, at: cursor, budget: maximumBlockBytes)
            if isMidLine || belongs(bytes, line, to: mode, allowsLazyQuote: allowsLazyQuote) {
                if case .heading = mode, !isMidLine {
                    // A heading ends at the physical newline, never at the next heading.
                } else {
                    continuation = Continuation(mode: mode, midLine: isMidLine, allowsLazyQuote: allowsLazyQuote)
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        let indented: Bool
        if case .indentedCode = mode { indented = true } else { indented = false }
        let callout: Block.Callout?
        if case .callout(let type) = mode { callout = type } else { callout = nil }
        return Block(range: start..<cursor, kind: literalRow ? .paragraph : mode.kind, lineCount: lineCount,
                     isContinuation: isContinuation, continues: continuation != nil,
                     isIndentedCode: indented, tableHeader: literalRow ? nil : tableHeader, callout: callout,
                     startsMidLine: midLine, isLiteral: literalRow)
    }

    private mutating func belongs(_ bytes: Bytes, _ line: Line, to mode: Mode, allowsLazyQuote: Bool) -> Bool {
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
        case .quote, .callout:
            return isQuote(bytes, line) || (allowsLazyQuote && indent(bytes, line) < 4 && atxLevel(bytes, line) == nil
                && openingFence(bytes, line) == nil && !isRule(bytes, line) && !isList(bytes, line)
                && tableHeader(bytes, line) == nil && referenceDefinition(bytes, line) == nil
                && displayMath(bytes, line) == nil)
        case .table:
            // Explicitly fenced rows and numeric first cells keep their normal
            // meaning. A pipe in a new heading, quote or fence is not a cell.
            guard containsPipe(bytes, line) else { return false }
            let start = contentStart(bytes, line)
            switch bytes[start] {
            case 35: return atxLevel(bytes, line) == nil
            case 62: return !isQuote(bytes, line)
            case 96, 126: return openingFence(bytes, line) == nil
            default: return true // A thematic rule cannot contain a pipe.
            }
        case .indentedCode:
            return indent(bytes, line) >= 4
        case .heading:
            return false
        case .fenced:
            return true
        }
    }

    private func readLine(_ bytes: Bytes, at start: Int, budget: Int) -> Line {
        let limit = start + min(budget, bytes.count - start)
        assert(start >= bytes.origin && (limit < bytes.end || limit == bytes.count && limit == bytes.end))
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

    private func indent(_ bytes: Bytes, _ line: Line) -> Int {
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

    private func contentStart(_ bytes: Bytes, _ line: Line) -> Int {
        var cursor = line.start
        while cursor < line.contentEnd && bytes[cursor] == 32 { cursor += 1 }
        return cursor
    }

    private func isBlank(_ bytes: Bytes, _ line: Line) -> Bool {
        guard line.complete else { return false }
        for byte in bytes[line.content] where byte != 32 && byte != 9 { return false }
        return true
    }

    private func atxLevel(_ bytes: Bytes, _ line: Line) -> UInt8? {
        guard indent(bytes, line) < 4 else { return nil }
        let start = contentStart(bytes, line)
        var cursor = start
        while cursor < line.contentEnd && bytes[cursor] == 35 && cursor - start < 7 { cursor += 1 }
        let level = cursor - start
        guard (1...6).contains(level), cursor == line.contentEnd || bytes[cursor] == 32 || bytes[cursor] == 9 else { return nil }
        return UInt8(level)
    }

    private func headingText(_ bytes: Bytes, _ line: Line) -> Range<Int> {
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

    // Only strip simple inline destinations and unambiguous paired underscores.
    // Any unsupported structure restores the entire raw title. Asterisks are
    // already discarded by the slug sanitizer. No Markdown parse or alias index.
    private func decoratedHeading(_ bytes: Bytes, _ range: Range<Int>) -> String? {
        guard range.count <= Block.maximumBytes,
              bytes[range].contains(where: { $0 == 91 || $0 == 95 }) else { return nil }
        var end = range.upperBound
        while end > range.lowerBound && (bytes[end - 1] == 10 || bytes[end - 1] == 13) { end -= 1 }
        var i = range.lowerBound, copied = i
        var result: [UInt8] = []
        var label: Int?
        var labelStart = 0
        var emphasis: Range<Int>?
        func hasSlug(_ text: String) -> Bool {
            text.unicodeScalars.contains { $0 == "_" || CharacterSet.alphanumerics.contains($0) }
        }
        func omit(_ removed: Range<Int>) {
            result.append(contentsOf: bytes[copied..<removed.lowerBound])
            copied = removed.upperBound
        }
        func boundary(_ byte: UInt8) -> Bool {
            switch byte {
            case 32, 33, 34, 39...42, 44...47, 58, 59, 63, 91, 93: return true
            default: return false
            }
        }
        while i < end {
            let start = i, byte = bytes[i]
            i += 1
            switch byte {
            case 0...31, 60, 62, 92: return nil // multiline, HTML, escapes
            case 36 where label != nil: continue // Dollars in links are literal, not math.
            case 36, 96: // Keep simple math and code spans verbatim.
                guard label == nil else { return nil }
                while i < end && bytes[i] != byte {
                    if bytes[i] == 10 || bytes[i] == 13 || (byte == 36 && bytes[i] == 92) { return nil }
                    i += 1
                }
                guard i < end, i > start + 1 else { return nil }
                i += 1
            case 91: // Single-level [label](destination), not an image.
                guard label == nil, emphasis == nil, start == range.lowerBound || bytes[start - 1] != 33 else { return nil }
                omit(start..<i)
                labelStart = result.count
                label = i
            case 93:
                guard let first = label, start > first,
                      bytes[first] != 32, bytes[start - 1] != 32,
                      i < end, bytes[i] == 40 else { return nil }
                i += 1
                let destination = i
                while i < end && bytes[i] != 41 {
                    switch bytes[i] {
                    case 0...32, 40, 60, 62, 92, 96, 127: return nil
                    default: i += 1
                    }
                }
                guard i < end, i > destination else { return nil }
                i += 1
                omit(start..<i)
                // Test after removing emphasis: an icon may otherwise lose its only slug.
                guard hasSlug(String(decoding: result[labelStart...], as: UTF8.self)) else { return nil }
                label = nil
                emphasis = nil
            case 95:
                while i < end && bytes[i] == 95 { i += 1 }
                let width = i - start
                let left = start == range.lowerBound || boundary(bytes[start - 1])
                let right = i == end || boundary(bytes[i])
                // Only omit the opener once there is a matching close. Identifiers
                // such as [_private](guide.md) keep their literal underscores.
                if left && !right {
                    if label == nil && (width > 2 || emphasis != nil) { return nil }
                    emphasis = width <= 2 ? start..<i : nil
                } else if !left && right, let opener = emphasis {
                    emphasis = nil
                    guard width == opener.count else {
                        if label != nil { continue }
                        return nil
                    }
                    omit(opener)
                    omit(start..<i)
                }
            default: continue
            }
        }
        guard label == nil, emphasis == nil, copied != range.lowerBound else { return nil }
        result.append(contentsOf: bytes[copied..<end])
        let text = String(decoding: result, as: UTF8.self)
        return hasSlug(text) ? text : nil
    }

    private func setextLevel(_ bytes: Bytes, _ line: Line) -> UInt8? {
        guard line.complete, indent(bytes, line) < 4 else { return nil }
        var cursor = contentStart(bytes, line)
        guard cursor < line.contentEnd, bytes[cursor] == 61 || bytes[cursor] == 45 else { return nil }
        let marker = bytes[cursor]
        while cursor < line.contentEnd && bytes[cursor] == marker { cursor += 1 }
        while cursor < line.contentEnd && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        return cursor == line.contentEnd ? (marker == 61 ? 1 : 2) : nil
    }

    private func isRule(_ bytes: Bytes, _ line: Line) -> Bool {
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

    private func isQuote(_ bytes: Bytes, _ line: Line) -> Bool {
        let start = contentStart(bytes, line)
        return indent(bytes, line) < 4 && start < line.contentEnd && bytes[start] == 62
    }

    private func isList(_ bytes: Bytes, _ line: Line) -> Bool {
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

    // A conservative loose item: one blank, one indented paragraph, then an
    // unambiguous sibling. No indentation stack or cross-fragment lookbehind.
    private func looseListSibling(_ bytes: Bytes, item: Line, blank: Line, budget: Int) -> Line? {
        guard isBlank(bytes, blank), blank.end < bytes.count,
              let marker = simpleListMarker(bytes, item) else { return nil }
        let remaining = budget - (blank.end - blank.start)
        guard remaining >= 4 else { return nil }
        let paragraph = readLine(bytes, at: blank.end, budget: remaining)
        guard paragraph.complete, paragraph.end < bytes.count else { return nil }
        let text = contentStart(bytes, paragraph)
        let columns = text - paragraph.start
        // Only reclassify what would otherwise be indented code. Shallower
        // lines can be top-level definitions or graphics; don't absorb them.
        guard columns >= max(4, marker.column), columns < marker.column + 4,
              text < paragraph.contentEnd, bytes[text] != 9,
              bytes[text] != 91, bytes[text] != 60 else { return nil }
        let content = Line(start: text, contentEnd: paragraph.contentEnd, end: paragraph.end, complete: true)
        guard !isList(bytes, content), !isQuote(bytes, content), !isRule(bytes, content),
              atxLevel(bytes, content) == nil, openingFence(bytes, content) == nil,
              displayOpeningEnd(bytes, content) == nil else { return nil }
        let available = budget - (paragraph.end - blank.start)
        guard available >= 3 else { return nil }
        let sibling = readLine(bytes, at: paragraph.end, budget: available)
        guard let next = simpleListMarker(bytes, sibling), next.delimiter == marker.delimiter,
              next.ordinal == marker.ordinal.map({ $0 + 1 }) else { return nil }
        return sibling
    }

    private func simpleListMarker(_ bytes: Bytes, _ line: Line) -> (delimiter: UInt8, column: Int, ordinal: Int?)? {
        guard line.complete, isList(bytes, line), bytes[line.start] != 32, !isRule(bytes, line) else { return nil }
        // isList already bounded the optional decimal prefix to nine digits.
        var i = line.start, number = 0
        while i < line.contentEnd && (48...57).contains(bytes[i]) {
            number = number * 10 + Int(bytes[i] - 48)
            i += 1
        }
        let text = i + 2
        guard text < line.contentEnd, bytes[i + 1] == 32, bytes[text] != 32, bytes[text] != 9 else { return nil }
        let body = Line(start: text, contentEnd: line.contentEnd, end: line.end, complete: true)
        guard !isList(bytes, body), !isQuote(bytes, body), openingFence(bytes, body) == nil else { return nil }
        return (bytes[i], text - line.start, i == line.start ? nil : number)
    }

    private func openingFence(_ bytes: Bytes, _ line: Line) -> Fence? {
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

    private func closingFence(_ bytes: Bytes, _ line: Line, _ fence: Fence) -> Bool {
        guard line.complete, indent(bytes, line) < 4 else { return false }
        let start = contentStart(bytes, line)
        var cursor = start
        while cursor < line.contentEnd && bytes[cursor] == fence.marker { cursor += 1 }
        guard cursor - start >= fence.length else { return false }
        while cursor < line.contentEnd && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        return cursor == line.contentEnd
    }

    private func fencedGraphicKind(_ bytes: Bytes, _ line: Line, _ fence: Fence) -> GraphicKind? {
        guard line.complete else { return nil }
        var start = contentStart(bytes, line) + fence.length
        while start < line.contentEnd && (bytes[start] == 32 || bytes[start] == 9) { start += 1 }
        let info = bytes[start..<trimmedEnd(bytes, from: start, to: line.contentEnd)]
        if info.elementsEqual("mermaid".utf8) { return .mermaid }
        if info.elementsEqual("math".utf8) || info.elementsEqual("latex".utf8) { return .math }
        return nil
    }

    private func trimmedEnd(_ bytes: Bytes, from start: Int, to end: Int) -> Int {
        var cursor = end
        while cursor > start && (bytes[cursor - 1] == 32 || bytes[cursor - 1] == 9) { cursor -= 1 }
        return cursor
    }

    private func displayOpeningEnd(_ bytes: Bytes, _ line: Line) -> Int? {
        guard indent(bytes, line) < 4 else { return nil }
        let start = contentStart(bytes, line)
        guard line.contentEnd - start >= 2, bytes[start] == 36, bytes[start + 1] == 36 else { return nil }
        return start + 2
    }

    private mutating func displayMath(_ bytes: Bytes, _ line: Line) -> GraphicMatch? {
        guard let start = displayOpeningEnd(bytes, line) else { return nil }
        if let probe = lastMathProbe, probe.start == line.start { return probe.match }
        let match = matchDisplayMath(bytes, line, bodyStart: start)
        if !Task.isCancelled { lastMathProbe = (line.start, match) }
        return match
    }

    private func matchDisplayMath(_ bytes: Bytes, _ line: Line, bodyStart: Int) -> GraphicMatch? {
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

    private func closedGraphic(_ bytes: Bytes, bodyStart: Int,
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

    private func containsPipe(_ bytes: Bytes, _ line: Line) -> Bool {
        var cursor = line.start
        while cursor < line.contentEnd {
            if bytes[cursor] == 92 && cursor + 1 < line.contentEnd { cursor += 2; continue }
            if bytes[cursor] == 124 { return true }
            cursor += 1
        }
        return false
    }

    private func tableColumns(_ bytes: Bytes, _ line: Line) -> Int {
        var start = contentStart(bytes, line)
        let end = trimmedEnd(bytes, from: start, to: line.contentEnd)
        if start < end && bytes[start] == 124 { start += 1 }
        var count = 1, cursor = start, lastWasSeparator = false
        while cursor < end {
            if bytes[cursor] == 92 && cursor + 1 < end { cursor += 2; lastWasSeparator = false; continue }
            if bytes[cursor] == 124 { count += 1; lastWasSeparator = true }
            else { lastWasSeparator = false }
            cursor += 1
        }
        if lastWasSeparator { count -= 1 }
        return count
    }

    private func tableHeader(_ bytes: Bytes, _ title: Line) -> Block.TableHeader? {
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
        guard cells > 0, containsPipe(bytes, line), tableColumns(bytes, title) == cells else { return nil }
        return Block.TableHeader(range: title.start..<line.end, columns: cells)
    }

    private mutating func indexHeading(_ bytes: Bytes, range: Range<Int>, offset: Int, complete: Bool = true) {
        guard !incompleteMetadata.contains(.headings) else { return }
        if let limits {
            // Do not publish an anchor for an extra block that cannot be kept.
            guard emittedBlocks < limits.blocks else { return }
            guard headings.count < limits.headings else {
                incompleteMetadata.insert(.headings)
                return
            }
        }
        let decorated = complete ? decoratedHeading(bytes, range) : nil
        let title = (decorated ?? String(decoding: bytes[range], as: UTF8.self)).lowercased()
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
        var count = slugCounts[base] ?? 0
        while headings[slug] != nil { count += 1; slug = "\(base)-\(count)" }
        if let limits {
            let newBytes = slug.utf8.count + (slugCounts[base] == nil ? base.utf8.count : 0)
            guard newBytes <= limits.headingBytes - headingBytes else {
                incompleteMetadata.insert(.headings)
                return
            }
            headingBytes += newBytes
        }
        slugCounts[base] = count
        headings[slug] = offset
    }

    private mutating func indexReference(_ bytes: Bytes, label: String, destination: Range<Int>) {
        guard !incompleteMetadata.contains(.references), references[label] == nil else { return }
        if let limits, references.count >= limits.references {
            incompleteMetadata.insert(.references)
            return
        }
        let value = String(decoding: bytes[destination], as: UTF8.self)
        if let limits {
            let newBytes = label.utf8.count + value.utf8.count
            guard newBytes <= limits.referenceBytes - referenceBytes else {
                incompleteMetadata.insert(.references)
                return
            }
            referenceBytes += newBytes
        }
        references[label] = value
    }

    private func referenceDefinition(_ bytes: Bytes, _ line: Line)
        -> (label: String, destination: Range<Int>, end: Int)? {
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
        return (label, destination.range, end)
    }

    private func parseDestination(_ bytes: Bytes, from start: Int, end: Int)
        -> (range: Range<Int>, end: Int)? {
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
        let range = valueStart..<cursor
        if angle { cursor += 1 }
        // Title must be separated by whitespace from the destination.
        guard cursor == end || bytes[cursor] == 32 || bytes[cursor] == 9 else { return nil }
        return (range, cursor)
    }

    private func validTitle(_ bytes: Bytes, from start: Int, end: Int) -> Bool {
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
