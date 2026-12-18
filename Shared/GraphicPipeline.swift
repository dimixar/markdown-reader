import Foundation

/// Failures leave selectable Markdown/TeX. A local view additionally owns a
/// lease separate from the cache so eviction can never invalidate its drawing.
enum GraphicResult: Sendable {
    case display(RenderedGraphic)
    case inline([String: RenderedGraphic])
    case local(LocalImageDisplay)
    case source
}

/// One isolated native worker across windows. The zoom renderer also uses this
/// actor, so there is never a second active SwiftMath/Mermaid invocation.
actor GraphicWorker {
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
        var seen = Set<String>()
        var cost = 0
        let table = !parsed.tableRows.isEmpty
        let limit = (table ? 2 : 12) * 1024 * 1024
        let spans = table ? parsed.tableRows.flatMap { $0.flatMap { $0.filter { $0.math != nil } } } : parsed.spans
        for span in spans {
            guard !Task.isCancelled, cost < limit else { break }
            guard let tex = span.math, seen.insert(tex).inserted else { continue }
            let graphic = autoreleasepool {
                GraphicRenderer.render(tex, kind: .math, width: width, fontSize: size, dark: dark, inline: true)
            }
            if let graphic, let bytes = GraphicCache.cost(of: graphic.image), bytes <= limit - cost {
                graphics[tex] = graphic
                cost += bytes
            }
        }
        return graphics.isEmpty ? .source : .inline(graphics)
    }
}

/// The slot covers open/read/decode through admission, not merely dispatch.
/// Cancellation removes queued work; it does not pretend a synchronous codec
/// or filesystem call can be interrupted. Native base rendering has its own slot.
private actor GraphicJobLane {
    static let local = GraphicJobLane()
    static let native = GraphicJobLane()
    private var running = false
    private var queued: [(UUID, CheckedContinuation<Bool, Never>)] = []

    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if !running { running = true; return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { queued.append((id, $0)) }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func release() {
        if queued.isEmpty { running = false }
        else { queued.removeFirst().1.resume(returning: true) }
    }

    private func cancel(_ id: UUID) {
        guard let index = queued.firstIndex(where: { $0.0 == id }) else { return }
        queued.remove(at: index).1.resume(returning: false)
    }
}

private actor LocalImageWorker {
    static let shared = LocalImageWorker()

    func prepare(root: LocalImageRoot, destination: String, fit: LocalImageFit,
                 namespace: UUID, pressureEpoch: UInt64) async throws -> LocalImageCacheKey {
        let file = try root.openImage(destination)
        let key = LocalImageCacheKey(signature: file.signature, fit: fit, format: file.format)
        try file.validateUnchanged()
        let reused = try await MainActor.run {
            try Task.checkCancellation()
            let cache = GraphicCache.shared
            guard pressureEpoch == cache.pressureEpoch else { throw CancellationError() }
            if cache.revisitLocal(key) {
                cache.recordLocalHost(namespace)
                return true
            }
            return false
        }
        if reused { return key }
        let decoded = try autoreleasepool { try file.decode(fit: fit) }
        try root.validateDocument()
        try file.validateUnchanged()
        try await MainActor.run {
            try Task.checkCancellation()
            let cache = GraphicCache.shared
            guard pressureEpoch == cache.pressureEpoch else { throw CancellationError() }
            guard cache.cacheLocal(decoded, for: key) else { throw LocalImageError.budget }
            cache.recordLocalHost(namespace)
        }
        return key
    }
}

/// Local successful aliases are only staging receipts, not bitmap owners.
/// Scrolling back to an unmounted image reopens it and verifies its descriptor
/// before reusing a shared bitmap. Views retain admitted local images up to the
/// separate live lease limit. Negative results are bounded and document-local.
@MainActor
final class GraphicPipeline {
    private struct PendingLocal {
        let key: LocalImageCacheKey
        let label: String
        let receipt: UUID
        let epoch: UInt64
    }

    private let namespace = UUID()
    private var failures: [Int] = []
    private var pendingLocal: [Int: PendingLocal] = [:]
    private var task: Task<Void, Never>?
    private var activeIsLocal = false
    private(set) var activeIndex: Int?

    deinit {
        task?.cancel()
        let namespace = namespace
        Task { @MainActor in
            GraphicCache.shared.remove(namespace: namespace)
            GraphicCache.shared.endLocalHost(namespace)
        }
    }

    func reset() {
        cancelActive()
        GraphicCache.shared.remove(namespace: namespace)
        failures.removeAll()
        pendingLocal.removeAll()
    }

    func endDocument() {
        reset()
        GraphicCache.shared.endLocalHost(namespace)
    }

    func cancelActive() {
        task?.cancel()
        finishActive()
    }

    private func finishActive() {
        task = nil
        activeIndex = nil
        activeIsLocal = false
    }

    func discardLocal(_ index: Int) {
        pendingLocal[index] = nil
        if activeIndex == index, activeIsLocal { cancelActive() }
    }

    func didInstall(_ index: Int) { pendingLocal[index] = nil }

    private func localResult(_ index: Int) -> PendingLocal? {
        guard let entry = pendingLocal[index], entry.epoch == GraphicCache.shared.pressureEpoch else { return nil }
        return entry
    }

    private func stageLocal(_ result: PendingLocal, at index: Int) {
        if pendingLocal.count >= 96, let retired = pendingLocal.keys.first { pendingLocal[retired] = nil }
        pendingLocal[index] = result
    }

    func canInstall(_ display: LocalImageDisplay, at index: Int) -> Bool {
        localResult(index)?.receipt == display.receipt
    }

    func hasResult(_ index: Int) -> Bool {
        if failures.contains(index) { return true }
        if let local = localResult(index), GraphicCache.shared.hasLocal(local.key) { return true }
        return GraphicCache.shared.hasResult(index, namespace: namespace)
    }

    func result(_ index: Int) -> GraphicResult? {
        if failures.contains(index) { return .source }
        if let local = localResult(index), let bitmap = GraphicCache.shared.cachedLocal(local.key) {
            guard let display = LocalImageDisplay(bitmap.graphic(label: local.label), receipt: local.receipt) else {
                return .source
            }
            return .local(display)
        }
        return GraphicCache.shared.result(index, namespace: namespace)
    }

    private func rememberFailure(_ index: Int) {
        guard !failures.contains(index) else { return }
        failures.append(index)
        if failures.count > 96 { failures.removeFirst() }
    }

    func start(_ index: Int, parsed: ParsedBlock, kind: GraphicKind?, width: CGFloat,
               size: CGFloat, dark: Bool, onReady: @escaping @MainActor () -> Void) {
        guard task == nil, !hasResult(index) else { return }
        activeIndex = index
        let epoch = GraphicCache.shared.pressureEpoch
        task = Task(priority: .userInitiated) { [weak self] in
            guard await GraphicJobLane.native.acquire() else { return }
            let result = await GraphicWorker.shared.prepare(parsed, kind: kind, width: width, size: size, dark: dark)
            if !Task.isCancelled, let self {
                self.finishActive()
                if epoch == GraphicCache.shared.pressureEpoch,
                   !GraphicCache.shared.cache(result, index: index, namespace: self.namespace) {
                    self.rememberFailure(index)
                }
                onReady()
            }
            await GraphicJobLane.native.release()
        }
    }

    func startLocal(_ index: Int, root: LocalImageRoot, destination: String, label: String,
                    displayBounds: CGSize, backingScale: CGFloat, onReady: @escaping @MainActor () -> Void) {
        guard task == nil, !hasResult(index) else { return }
        activeIndex = index
        activeIsLocal = true
        let fit = LocalImageFit(bounds: displayBounds, backingScale: backingScale)
        let epoch = GraphicCache.shared.pressureEpoch
        let namespace = namespace
        task = Task(priority: .userInitiated) { [weak self] in
            guard await GraphicJobLane.local.acquire() else { return }
            do {
                let key = try await LocalImageWorker.shared.prepare(root: root, destination: destination, fit: fit,
                                                                   namespace: namespace, pressureEpoch: epoch)
                if !Task.isCancelled, let self, epoch == GraphicCache.shared.pressureEpoch {
                    self.stageLocal(PendingLocal(key: key, label: label, receipt: UUID(), epoch: epoch), at: index)
                }
            } catch is CancellationError {
                // A canceled/pressure-stale request must not suppress a revisit.
            } catch {
                if !Task.isCancelled, epoch == GraphicCache.shared.pressureEpoch { self?.rememberFailure(index) }
            }
            if !Task.isCancelled, let self {
                self.finishActive()
                onReady()
            }
            await GraphicJobLane.local.release()
        }
    }
}
