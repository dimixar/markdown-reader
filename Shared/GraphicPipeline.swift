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

    private enum Failure {
        case native(usesReferences: Bool)
        case localRejected
        case localMissing(retryAfter: ContinuousClock.Instant, retired: Bool)
        case localRetryReady(retryAfter: ContinuousClock.Instant)
        case localRetryQueued(retryAfter: ContinuousClock.Instant)
        case localRetrying

        var hasSourceResult: Bool {
            switch self {
            case .native, .localRejected, .localMissing: return true
            case .localRetryReady, .localRetryQueued, .localRetrying: return false
            }
        }
    }

    static let localMissingRetryDelay: Duration = .milliseconds(250)
    private let namespace = UUID()
    private var failures: [(index: Int, reason: Failure)] = []
    private var pendingLocal: [Int: PendingLocal] = [:]
    private var task: Task<Void, Never>?
    private var activeIsLocal = false
    private var activeNativeUsesReferences = false
    private(set) var activeIndex: Int?
    private(set) var localImageOpenAttempts = 0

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
        // Presentation changes are not a new local-file visit.
        failures.removeAll { if case .native = $0.reason { return true }; return false }
        pendingLocal.removeAll()
    }

    func endDocument() {
        reset()
        failures.removeAll()
        GraphicCache.shared.endLocalHost(namespace)
    }

    /// Late definitions only invalidate native math parsed against that
    /// metadata, including cached results whose source fragment is no longer mounted.
    func invalidateReferenceMath() {
        if activeNativeUsesReferences { cancelActive() }
        GraphicCache.shared.removeReferenceMath(namespace: namespace)
        failures.removeAll { if case .native(true) = $0.reason { return true }; return false }
    }

    func cancelActive() {
        task?.cancel()
        if activeIsLocal, let activeIndex { finishLocalRetry(at: activeIndex) }
        finishActive()
    }

    private func finishActive() {
        task = nil
        activeIndex = nil
        activeIsLocal = false
        activeNativeUsesReferences = false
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

    /// Keep a retryable miss out of speculative overscan even if its parsed
    /// fragment has been pruned. Only a visible remount may open it again.
    func hasLocalMiss(_ index: Int) -> Bool {
        switch failure(at: index) {
        case .localMissing, .localRetryReady, .localRetryQueued, .localRetrying: return true
        default: return false
        }
    }

    func localImageRetired(_ index: Int) {
        guard let i = failureIndex(for: index), case .localMissing(let deadline, false) = failures[i].reason else { return }
        failures[i].reason = .localMissing(retryAfter: deadline, retired: true)
    }

    func localImageRemounted(_ index: Int, now: ContinuousClock.Instant? = nil) {
        guard let i = failureIndex(for: index), case .localMissing(let deadline, true) = failures[i].reason else { return }
        // If this remount comes too early, another real retirement is needed.
        failures[i].reason = (now ?? ContinuousClock.now) >= deadline
            ? .localRetryReady(retryAfter: deadline) : .localMissing(retryAfter: deadline, retired: false)
    }

    func hasResult(_ index: Int) -> Bool {
        if failure(at: index)?.hasSourceResult == true { return true }
        if let local = localResult(index), GraphicCache.shared.hasLocal(local.key) { return true }
        return GraphicCache.shared.hasResult(index, namespace: namespace)
    }

    func result(_ index: Int) -> GraphicResult? {
        if failure(at: index)?.hasSourceResult == true { return .source }
        if let local = localResult(index), let bitmap = GraphicCache.shared.cachedLocal(local.key) {
            guard let display = LocalImageDisplay(bitmap.graphic(label: local.label), receipt: local.receipt) else {
                return .source
            }
            return .local(display)
        }
        return GraphicCache.shared.result(index, namespace: namespace)
    }

    private func failureIndex(for index: Int) -> Int? { failures.firstIndex { $0.index == index } }

    private func failure(at index: Int) -> Failure? {
        failureIndex(for: index).map { failures[$0].reason }
    }

    private func rememberFailure(_ reason: Failure, at index: Int) {
        if let i = failureIndex(for: index) { failures[i].reason = reason }
        else {
            failures.append((index, reason))
            if failures.count > 96 { failures.removeFirst() }
        }
    }

    private func finishLocalRetry(at index: Int) {
        guard let i = failureIndex(for: index) else { return }
        switch failures[i].reason {
        case .localRetryQueued(let deadline):
            // No open was admitted. Still require a new real retirement and
            // remount so cancellation cannot loop on the same visible image.
            failures[i].reason = .localMissing(retryAfter: deadline, retired: false)
        case .localRetrying: failures[i].reason = .localRejected
        default: break
        }
    }

    func start(_ index: Int, parsed: ParsedBlock, kind: GraphicKind?, width: CGFloat,
               size: CGFloat, dark: Bool, onReady: @escaping @MainActor () -> Void) {
        guard task == nil, !hasResult(index) else { return }
        activeIndex = index
        let usesReferences = parsed.hasInlineMath && parsed.mayUseReferences
        activeNativeUsesReferences = usesReferences
        let epoch = GraphicCache.shared.pressureEpoch
        task = Task(priority: .userInitiated) { [weak self] in
            guard await GraphicJobLane.native.acquire() else { return }
            let result = await GraphicWorker.shared.prepare(parsed, kind: kind, width: width, size: size, dark: dark)
            if !Task.isCancelled, let self {
                self.finishActive()
                if epoch == GraphicCache.shared.pressureEpoch,
                   !GraphicCache.shared.cache(result, index: index, namespace: self.namespace, usesReferences: usesReferences) {
                    self.rememberFailure(.native(usesReferences: usesReferences), at: index)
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
        let isRetry: Bool
        if let i = failureIndex(for: index), case .localRetryReady(let deadline) = failures[i].reason {
            failures[i].reason = .localRetryQueued(retryAfter: deadline)
            isRetry = true
        } else { isRetry = false }
        let fit = LocalImageFit(bounds: displayBounds, backingScale: backingScale)
        let epoch = GraphicCache.shared.pressureEpoch
        let namespace = namespace
        task = Task(priority: .userInitiated) { [weak self] in
            guard await GraphicJobLane.local.acquire() else { return }
            guard !Task.isCancelled else { await GraphicJobLane.local.release(); return }
            if let self {
                self.localImageOpenAttempts &+= 1
                if isRetry, let i = self.failureIndex(for: index) { self.failures[i].reason = .localRetrying }
            }
            do {
                let key = try await LocalImageWorker.shared.prepare(root: root, destination: destination, fit: fit,
                                                                   namespace: namespace, pressureEpoch: epoch)
                if !Task.isCancelled, let self, epoch == GraphicCache.shared.pressureEpoch {
                    if isRetry, let i = self.failureIndex(for: index) { self.failures.remove(at: i) }
                    self.stageLocal(PendingLocal(key: key, label: label, receipt: UUID(), epoch: epoch), at: index)
                }
            } catch is CancellationError {
                // A canceled/pressure-stale first request must not suppress a revisit.
            } catch LocalImageError.missingAsset {
                if !Task.isCancelled, !isRetry, epoch == GraphicCache.shared.pressureEpoch {
                    let deadline = ContinuousClock.now.advanced(by: Self.localMissingRetryDelay)
                    self?.rememberFailure(.localMissing(retryAfter: deadline, retired: false), at: index)
                }
            } catch {
                if !Task.isCancelled, epoch == GraphicCache.shared.pressureEpoch {
                    self?.rememberFailure(.localRejected, at: index)
                }
            }
            if !Task.isCancelled, let self {
                if isRetry { self.finishLocalRetry(at: index) }
                self.finishActive()
                onReady()
            }
            await GraphicJobLane.local.release()
        }
    }
}
