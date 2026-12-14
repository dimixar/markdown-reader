import Foundation

/// One estimated height per structural range, not a text layout per range. The
/// Fenwick tree lets both scrollbar seeks and height corrections take O(log n).
struct BlockLayout {
    private var sums: [CGFloat]
    var count: Int { sums.count }
    var height: CGFloat { top(of: count) }

    init(blocks: [Block] = [], width: CGFloat = 720, fontSize: CGFloat = 17) {
        let columns = max(8, Int(width / (fontSize * 0.53)))
        sums = Array(repeating: 0, count: blocks.count)
        for (i, block) in blocks.enumerated() {
            let wrapped = (block.range.count + columns - 1) / columns
            let lines: Int
            switch block.kind {
            case .paragraph, .heading, .quote: lines = max(1, wrapped)
            default: lines = max(1, wrapped, block.lineCount)
            }
            switch block.graphic {
            case .mermaid: sums[i] += min(360, max(120, CGFloat(block.lineCount) * 28))
            case .math: sums[i] += min(180, max(64, CGFloat(block.lineCount) * 30))
            case nil: sums[i] += ceil(CGFloat(lines) * fontSize * 1.5 + 14)
            }
            let parent = i | (i + 1)
            if parent < sums.count { sums[parent] += sums[i] }
        }
    }

    func top(of index: Int) -> CGFloat {
        var total: CGFloat = 0
        var i = index
        while i > 0 {
            total += sums[i - 1]
            i &= i - 1
        }
        return total
    }

    mutating func measure(_ index: Int, height: CGFloat) {
        let delta = max(1, ceil(height)) - (top(of: index + 1) - top(of: index))
        var i = index
        while i < count {
            sums[i] += delta
            i |= i + 1
        }
    }

    /// Inverse prefix sum. Values in the margins clamp to the nearest block.
    func index(at y: CGFloat) -> Int {
        guard !sums.isEmpty else { return 0 }
        var step = 1 << (Int.bitWidth - 1 - count.leadingZeroBitCount)
        var i = 0
        var remaining = y
        while step > 0 {
            let next = i + step
            if next <= count, sums[next - 1] <= remaining {
                remaining -= sums[next - 1]
                i = next
            }
            step >>= 1
        }
        return min(count - 1, i)
    }

    func demand(top: CGFloat, height: CGFloat, movement: CGFloat = 0) -> Range<Int> {
        guard count > 0 else { return 0..<0 }
        // Prepare at least one complete neighbor, even for an enormous code
        // fragment, and a little more runway when neighbors are very short.
        let margin = height * 0.35
        let extra = min(abs(movement) * 3, height)
        let before = margin + (movement < 0 ? extra : 0)
        let after = margin + (movement > 0 ? extra : 0)
        let first = min(index(at: top) - 1, index(at: top - before))
        let last = max(index(at: top + height) + 1, index(at: top + height + after))
        return max(0, first)..<min(count, last + 1)
    }
}
