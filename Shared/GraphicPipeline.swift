import Foundation

/// A failed display render is cached too, so it remains selectable source when
/// the reader reverses direction. Inline failures leave the original TeX alone.
enum GraphicResult: Sendable {
    case display(RenderedGraphic)
    case inline([String: RenderedGraphic])
    case source

    var byteCount: Int {
        switch self {
        case .display(let graphic): return graphic.byteCount
        case .inline(let graphics): return graphics.values.reduce(0) { $0 + $1.byteCount }
        case .source: return 0
        }
    }
}

private extension RenderedGraphic {
    var byteCount: Int { image.bytesPerRow * image.height }
}

/// One isolated worker across windows. A synchronous library cannot be stopped
/// mid-call: keep its slot occupied until it returns, then discard stale work.
private actor GraphicWorker {
    static let shared = GraphicWorker()

    func prepare(_ parsed: ParsedBlock, kind: GraphicKind?, width: CGFloat, size: CGFloat,
                 dark: Bool) -> GraphicResult {
        guard !Task.isCancelled else { return .source }
        if let kind, let source = parsed.spans.first?.text {
            let graphic = autoreleasepool {
                GraphicRenderer.render(source, kind: kind, width: width, fontSize: size, dark: dark)
            }
            return graphic.map(GraphicResult.display) ?? .source
        }
        var graphics: [String: RenderedGraphic] = [:]
        var cost = 0
        for span in parsed.spans {
            guard !Task.isCancelled, cost < 12 * 1024 * 1024 else { break }
            guard let tex = span.math, graphics[tex] == nil else { continue }
            let graphic = autoreleasepool {
                GraphicRenderer.render(tex, kind: .math, width: width, fontSize: size, dark: dark, inline: true)
            }
            if let graphic {
                graphics[tex] = graphic
                cost += graphic.byteCount
            }
        }
        return .inline(graphics)
    }
}

/// Per document, for one width, font size and appearance. The structural index
/// is append-only. A change of document or presentation invalidates this cache.
@MainActor
final class GraphicPipeline {
    private var cache: [Int: GraphicResult] = [:]
    private var recency: [Int] = []
    private var cost = 0
    private var task: Task<Void, Never>?
    private(set) var activeIndex: Int?

    func reset() {
        cancelActive()
        cache.removeAll()
        recency.removeAll()
        cost = 0
    }

    func cancelActive() {
        task?.cancel()
        task = nil
        activeIndex = nil
    }

    func hasResult(_ index: Int) -> Bool { cache[index] != nil }

    func result(_ index: Int) -> GraphicResult? {
        guard let value = cache[index] else { return nil }
        recency.removeAll { $0 == index }
        recency.append(index)
        return value
    }

    func start(_ index: Int, parsed: ParsedBlock, kind: GraphicKind?, width: CGFloat,
               size: CGFloat, dark: Bool, onReady: @escaping @MainActor () -> Void) {
        guard task == nil, !hasResult(index) else { return }
        activeIndex = index
        task = Task(priority: .userInitiated) { [weak self] in
            let result = await GraphicWorker.shared.prepare(parsed, kind: kind, width: width, size: size, dark: dark)
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            self.activeIndex = nil
            self.cache[index] = result
            self.recency.append(index)
            self.cost += result.byteCount
            while self.recency.count > 1 && (self.cost > 48 * 1024 * 1024 || self.recency.count > 48) {
                let oldest = self.recency.removeFirst()
                self.cost -= self.cache.removeValue(forKey: oldest)?.byteCount ?? 0
            }
            onReady()
        }
    }
}
