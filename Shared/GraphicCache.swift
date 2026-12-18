import Foundation
import CoreGraphics

struct LocalImageCacheKey: Hashable, Sendable {
    let signature: LocalImageFile.Signature
    let fit: LocalImageFit
    // A hard-linked alternate extension must still pass the format check.
    let format: LocalImageFile.Format
}

/// The mounted view retains this lease independently of the LRU. Results
/// awaiting installation hold keys, not leases. An alias of the same CGImage
/// shares its byte charge while two distinct decoded buffers each count.
struct LocalImageDisplay: Sendable {
    let graphic: RenderedGraphic
    let receipt: UUID
    private let lease: GraphicBitmapPins.Lease

    init?(_ graphic: RenderedGraphic, receipt: UUID) {
        guard let lease = GraphicBitmapPins.local.acquire([graphic.image]) else { return nil }
        self.graphic = graphic
        self.receipt = receipt
        self.lease = lease
    }
}

struct NativeImageLease: Sendable {
    fileprivate let lease: GraphicBitmapPins.Lease
}

private final class GraphicBitmapPins: @unchecked Sendable {
    static let local = GraphicBitmapPins(limit: 32 * 1024 * 1024)
    static let native = GraphicBitmapPins(limit: 48 * 1024 * 1024)
    private let limit: Int
    private let lock = NSLock()
    private var charges: [ObjectIdentifier: (bytes: Int, users: Int)] = [:]
    private var bytes = 0

    private init(limit: Int) { self.limit = limit }
    var currentBytes: Int { lock.withLock { bytes } }

    final class Lease: Sendable {
        private let images: [CGImage]
        private let owner: GraphicBitmapPins
        init(images: [CGImage], owner: GraphicBitmapPins) { self.images = images; self.owner = owner }
        deinit { owner.release(images) }
    }

    func acquire(_ images: [CGImage]) -> Lease? {
        var unique: [ObjectIdentifier: CGImage] = [:]
        for image in images { unique[ObjectIdentifier(image)] = image }
        guard !unique.isEmpty else { return nil }
        return lock.withLock {
            var extra = 0
            var newCharges: [ObjectIdentifier: Int] = [:]
            for (id, image) in unique where charges[id] == nil {
                guard let cost = GraphicCache.cost(of: image), cost <= limit - bytes - extra else { return nil }
                newCharges[id] = cost
                extra += cost
            }
            for id in unique.keys {
                if let new = newCharges[id] { charges[id] = (new, 1) }
                else { charges[id]?.users += 1 }
            }
            bytes += extra
            return Lease(images: Array(unique.values), owner: self)
        }
    }

    private func release(_ images: [CGImage]) {
        lock.withLock {
            for image in images {
                let id = ObjectIdentifier(image)
                guard var charge = charges[id] else { continue }
                if charge.users == 1 {
                    bytes -= charge.bytes
                    charges[id] = nil
                } else {
                    charge.users -= 1
                    charges[id] = charge
                }
            }
        }
    }
}

/// Shared within one process, not across the app and Finder extension. The
/// budget covers unique bitmap backing retained by this cache, not RSS. Views
/// may pin images after eviction, and decoder scratch is not part of this LRU.
@MainActor
final class GraphicCache {
    static let shared = GraphicCache(observePressure: true)
    struct Snapshot {
        let nativeBytes: Int
        let localBytes: Int
        let liveNativeBytes: Int
        let liveLocalBytes: Int
        let entryCount: Int
        let evictionCount: Int
        let localHitCount: Int
    }

    private enum Key: Hashable {
        case base(UUID, Int)
        case upgrade(GraphicUpgradeKey)
        case local(LocalImageCacheKey)

        var isLocal: Bool { if case .local = self { return true }; return false }
    }

    private enum Value {
        case base(GraphicResult, usesReferences: Bool)
        case upgrade(RenderedGraphic)
        case local(LocalImageBitmap)

        var images: [CGImage] {
            switch self {
            case .base(.display(let graphic), _), .upgrade(let graphic): return [graphic.image]
            case .base(.inline(let graphics), _): return graphics.values.map(\.image)
            case .base: return []
            case .local(let bitmap): return [bitmap.image]
            }
        }
    }

    private struct Entry {
        var lastUse: UInt64
        let value: Value
        let ids: [ObjectIdentifier]
    }

    private struct Charge {
        let bytes: Int
        var native: Int
        var local: Int
    }

    private let nativeLimit: Int
    private let combinedLimit: Int
    private let entryLimit: Int
    private var entries: [Key: Entry] = [:]
    private var charges: [ObjectIdentifier: Charge] = [:]
    private var clock: UInt64 = 0
    private var nativeBytes = 0
    private var combinedBytes = 0
    private var evictionCount = 0
    private var localHitCount = 0
    private var localHosts = Set<UUID>()
    private var pressureSource: DispatchSourceMemoryPressure?
    private(set) var pressureEpoch: UInt64 = 0

    var snapshot: Snapshot {
        Snapshot(nativeBytes: nativeBytes, localBytes: combinedBytes - nativeBytes,
                 liveNativeBytes: GraphicBitmapPins.native.currentBytes,
                 liveLocalBytes: GraphicBitmapPins.local.currentBytes, entryCount: entries.count,
                 evictionCount: evictionCount, localHitCount: localHitCount)
    }

    init(nativeLimit: Int = 48 * 1024 * 1024, combinedLimit: Int = 128 * 1024 * 1024,
         entryLimit: Int = 512, observePressure: Bool = false) {
        precondition(nativeLimit > 0 && nativeLimit <= combinedLimit && entryLimit > 0)
        self.nativeLimit = nativeLimit
        self.combinedLimit = combinedLimit
        self.entryLimit = entryLimit
        if observePressure {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.purgeForMemoryPressure() }
            }
            pressureSource = source
            source.resume()
        }
    }

    func purgeForMemoryPressure() {
        pressureEpoch &+= 1
        evictionCount += entries.count
        entries.removeAll()
        charges.removeAll()
        nativeBytes = 0
        combinedBytes = 0
    }

    func hasResult(_ index: Int, namespace: UUID) -> Bool { entries[.base(namespace, index)] != nil }

    func result(_ index: Int, namespace: UUID) -> GraphicResult? {
        if case .base(let value, _) = lookup(.base(namespace, index)) { return value }
        return nil
    }

    @discardableResult
    func cache(_ result: GraphicResult, index: Int, namespace: UUID, usesReferences: Bool = false) -> Bool {
        insert(.base(result, usesReferences: usesReferences), for: .base(namespace, index))
    }

    /// The cache is independently bounded. Do not retain block IDs in the
    /// reader just to invalidate a result after its parsed fragment is gone.
    func removeReferenceMath(namespace: UUID) {
        let affected = entries.compactMap { key, entry -> Key? in
            guard case .base(let owner, _) = key, owner == namespace,
                  case .base(_, true) = entry.value else { return nil }
            return key
        }
        for key in affected { remove(key) }
    }

    func remove(namespace: UUID) {
        for key in Array(entries.keys) {
            if case .base(let owner, _) = key, owner == namespace { remove(key) }
        }
    }

    func cachedUpgrade(for key: GraphicUpgradeKey) -> RenderedGraphic? {
        if case .upgrade(let graphic) = lookup(.upgrade(key)) { return graphic }
        return nil
    }

    @discardableResult
    func cacheUpgrade(_ graphic: RenderedGraphic, for key: GraphicUpgradeKey) -> Bool {
        insert(.upgrade(graphic), for: .upgrade(key))
    }

    func removeUpgrade(for key: GraphicUpgradeKey) { remove(.upgrade(key)) }

    func recordLocalHost(_ namespace: UUID) { localHosts.insert(namespace) }

    func endLocalHost(_ namespace: UUID) {
        guard localHosts.remove(namespace) != nil, localHosts.isEmpty else { return }
        for key in Array(entries.keys) where key.isLocal { remove(key) }
    }

    func hasLocal(_ key: LocalImageCacheKey) -> Bool { entries[.local(key)] != nil }

    func cachedLocal(_ key: LocalImageCacheKey) -> LocalImageBitmap? {
        if case .local(let value) = lookup(.local(key)) { return value }
        return nil
    }

    func revisitLocal(_ key: LocalImageCacheKey) -> Bool {
        guard cachedLocal(key) != nil else { return false }
        localHitCount += 1
        return true
    }

    @discardableResult
    func cacheLocal(_ bitmap: LocalImageBitmap, for key: LocalImageCacheKey) -> Bool {
        insert(.local(bitmap), for: .local(key))
    }

    nonisolated static func pinNative(_ result: GraphicResult) -> NativeImageLease? {
        let images: [CGImage]
        switch result {
        case .display(let graphic): images = [graphic.image]
        case .inline(let graphics): images = graphics.values.map(\.image)
        default: return nil
        }
        guard let lease = GraphicBitmapPins.native.acquire(images) else { return nil }
        return NativeImageLease(lease: lease)
    }

    nonisolated static func cost(of image: CGImage) -> Int? {
        let (cost, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        return overflow || cost <= 0 ? nil : cost
    }

    private func lookup(_ key: Key) -> Value? {
        guard var entry = entries[key] else { return nil }
        clock &+= 1
        entry.lastUse = clock
        entries[key] = entry
        return entry.value
    }

    private func insert(_ value: Value, for key: Key) -> Bool {
        let limit = key.isLocal ? combinedLimit : nativeLimit
        var costs: [ObjectIdentifier: Int] = [:]
        var isolatedCost = 0
        for image in value.images {
            let id = ObjectIdentifier(image)
            guard costs[id] == nil else { continue }
            guard let cost = Self.cost(of: image), cost <= limit - isolatedCost else { return false }
            isolatedCost += cost
            costs[id] = cost
        }
        // Negative results are tracked by the originating reader, not here.
        guard !costs.isEmpty else { return false }
        remove(key)
        clock &+= 1
        for (id, cost) in costs {
            var charge = charges[id] ?? Charge(bytes: cost, native: 0, local: 0)
            if charge.native == 0 && charge.local == 0 { combinedBytes += cost }
            if key.isLocal { charge.local += 1 }
            else {
                if charge.native == 0 { nativeBytes += cost }
                charge.native += 1
            }
            charges[id] = charge
        }
        entries[key] = Entry(lastUse: clock, value: value, ids: Array(costs.keys))
        while nativeBytes > nativeLimit {
            guard let victim = oldest(excluding: key, nativeOnly: true) else { break }
            evict(victim)
        }
        while combinedBytes > combinedLimit || entries.count > entryLimit {
            guard let victim = oldest(excluding: key, nativeOnly: false) else { break }
            evict(victim)
        }
        return true
    }

    private func oldest(excluding inserted: Key, nativeOnly: Bool) -> Key? {
        var oldest: Key?, earliest = UInt64.max
        for (key, entry) in entries where key != inserted && (!nativeOnly || !key.isLocal) {
            if entry.lastUse < earliest { oldest = key; earliest = entry.lastUse }
        }
        return oldest
    }

    private func evict(_ key: Key) {
        evictionCount += 1
        remove(key)
    }

    private func remove(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        for id in entry.ids {
            guard var charge = charges[id] else { continue }
            if key.isLocal { charge.local -= 1 }
            else {
                charge.native -= 1
                if charge.native == 0 { nativeBytes -= charge.bytes }
            }
            if charge.native == 0 && charge.local == 0 {
                charges[id] = nil
                combinedBytes -= charge.bytes
            } else { charges[id] = charge }
        }
    }
}
