import AppKit
import Darwin

// A fresh Release process, independent of the legacy no-image benchmark.
// This measures installed local bitmaps in detached ReaderViews, not frames.
private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

private func cpu() -> Double? {
    var time = timespec()
    guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time) == 0 else { return nil }
    return Double(time.tv_sec) * 1_000 + Double(time.tv_nsec) / 1e6
}

private struct Memory {
    let current: Double
    let peak: Double

    static func sample() -> Self? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, info.phys_footprint > 0, info.ledger_phys_footprint_peak > 0 else { return nil }
        return Self(current: Double(info.phys_footprint) / 1_048_576,
                    peak: Double(info.ledger_phys_footprint_peak) / 1_048_576)
    }
}

private struct Cache: Codable {
    let nativeBytes: Int
    let localBytes: Int
    let entries: Int
    let liveLocalBytes: Int
    let evictions: Int
    let localHits: Int
    let pressureEpoch: Int

    @MainActor static func sample() -> Self {
        let value = GraphicCache.shared.snapshot
        return Self(nativeBytes: Int(clamping: value.nativeBytes), localBytes: Int(clamping: value.localBytes),
                    entries: Int(clamping: value.entryCount), liveLocalBytes: Int(clamping: value.liveLocalBytes),
                    evictions: Int(clamping: value.evictionCount), localHits: Int(clamping: value.localHitCount),
                    pressureEpoch: Int(clamping: GraphicCache.shared.pressureEpoch))
    }
}

private struct ImageStation {
    let index: Int
    private var code: String { String(format: "%03d", index) }
    var title: String { "Image station \(code)" }
    var slug: String { "image-station-\(code)" }
    var label: String { "Pressure image \(code)" }
}

@MainActor private struct Host {
    let reader = ReaderView(frame: NSRect(x: 0, y: 0, width: 900, height: 720), host: .application)

    private var scroll: NSScrollView { reader.subviews.compactMap { $0 as? NSScrollView }.first! }
    private var page: NSView { scroll.documentView! }

    func titleVisible(_ station: ImageStation) -> Bool {
        let clip = scroll.contentView.bounds
        return page.subviews.contains { row in
            guard !row.isHidden, row.frame.intersects(clip), let text = row.subviews.first as? NSTextView,
                  text.string == station.title else { return false }
            return text.convert(text.bounds, to: page).intersects(clip)
        }
    }

    // Verify target identity and a real image frame, not fallback prose or a
    // placeholder. Only bounds/labels are returned; don't retain bitmap views.
    func image(_ station: ImageStation, visible: Bool) -> NSSize? {
        let clip = scroll.contentView.bounds
        for case let row as BlockView in page.subviews where !row.isHidden {
            guard let image = row.graphicView, !image.isHidden, !image.imageFrame.isEmpty,
                  image.accessibilityLabel() == station.label else { continue }
            if !visible || image.convert(image.imageFrame, to: page).intersects(clip) { return image.imageFrame.size }
        }
        return nil
    }
}

private struct ImageVisit: Codable {
    let stage: String
    let target: Int
    let wasMounted: Bool
    let cacheBefore: Cache
    var cacheAfter: Cache?
    var headingVisibleMS: Double?
    var imageVisibleMS: Double?
    var imageWidthPt: Double?
    var imageHeightPt: Double?
    var maxPollGapMS: Double = 0
    var jumpWallMS: Double?
    var jumpCPUMS: Double?
    var footprintMiB: Double?
}

private struct Trial: Codable {
    let distinctImages: Int
    let baselineMiB: Double
    let baselineCache: Cache
    var loadReturnMS: Double?
    var indexMS: Double?
    var coldImageMS: Double?
    var secondHostLoadReturnMS: Double?
    var secondHostImageMS: Double?
    var beforeSecondHostOpen: Cache?
    var afterSecondHostOpen: Cache?
    var crossHostFirstImageRetained: Bool?
    var sampledPeakMiB: Double
    var kernelPeakMiB: Double
    var incrementalKernelPeakMiB: Double
    var visits: [ImageVisit] = []
    var beforePressure: Cache?
    var afterPressure: Cache?
    var pressureWallMS: Double?
    var pressureBeforeMiB: Double?
    var pressureAfterMiB: Double?
    var bothVisibleImagesSurvivedPressure: Bool?
    var secondHostSurvivedFirstClose: Bool?
    var afterFirstClose: Cache?
    var afterClose250MiB: Double?
    var afterClose1500MiB: Double?
    var afterBothClose: Cache?
    var failures: [String] = []

    mutating func sampleMemory() -> Double? {
        guard let memory = Memory.sample() else { return nil }
        sampledPeakMiB = max(sampledPeakMiB, memory.current)
        kernelPeakMiB = max(kernelPeakMiB, memory.peak)
        incrementalKernelPeakMiB = kernelPeakMiB - baselineMiB
        return memory.current
    }
}

private struct Failure: Error, CustomStringConvertible { let description: String }

@main struct CPhaseBenchmark {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                let args = CommandLine.arguments
                guard args.count == 3, let count = Int(args[2]), (8...150).contains(count) else {
                    throw Failure(description: "usage: CPhaseBenchmark document.md image-count (8...150)")
                }
                let report = try await run(url: URL(fileURLWithPath: args[1]), count: count)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                print("C_PHASE_RESULT " + String(decoding: try encoder.encode(report), as: UTF8.self))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Phase C benchmark: \(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
    }

    @MainActor private static func run(url: URL, count: Int) async throws -> Trial {
        let first = Host()
        let tile1 = ImageStation(index: 1), last = ImageStation(index: count)
        var second: Host?
        defer { first.reader.cancel(); second?.reader.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        guard let baseline = Memory.sample() else { throw Failure(description: "Mach physical footprint unavailable") }
        var trial = Trial(distinctImages: count, baselineMiB: baseline.current, baselineCache: Cache.sample(),
                          sampledPeakMiB: baseline.current, kernelPeakMiB: baseline.peak,
                          incrementalKernelPeakMiB: baseline.peak - baseline.current)

        func open(_ host: Host, secondHost: Bool) async throws {
            let start = now()
            var loaded: Double?, eof: Double?, failure: String?
            var heading: Double?, raster: Double?
            let loading = Task { @MainActor in
                do { try await host.reader.load(url); loaded = now() - start }
                catch { failure = String(describing: error) }
            }
            while now() - start < 3_000, failure == nil {
                _ = trial.sampleMemory()
                if eof == nil, host.reader.isIndexComplete { eof = now() - start }
                if heading == nil, host.titleVisible(tile1) { heading = now() - start }
                if raster == nil, heading != nil, host.image(tile1, visible: true) != nil { raster = now() - start }
                if loaded != nil, eof != nil, raster != nil { break }
                try await Task.sleep(for: .milliseconds(4))
            }
            if secondHost {
                trial.secondHostLoadReturnMS = loaded
                trial.secondHostImageMS = raster
            } else {
                trial.loadReturnMS = loaded
                trial.indexMS = eof
                trial.coldImageMS = raster
            }
            guard loaded != nil, eof != nil, raster != nil, failure == nil else {
                loading.cancel(); host.reader.cancel()
                await loading.value
                throw Failure(description: "\(secondHost ? "second" : "first") host: \(failure ?? "load, EOF, or first labeled bitmap not observed")")
            }
            await loading.value
        }

        func visit(_ host: Host, _ target: Int, stage: String) async throws {
            let tile = ImageStation(index: target)
            var record = ImageVisit(stage: stage, target: target, wasMounted: host.image(tile, visible: false) != nil,
                                    cacheBefore: Cache.sample())
            let start = now(), cpuStart = cpu()
            host.reader.jump(to: tile.slug)
            record.jumpWallMS = now() - start
            if let cpuStart, let end = cpu() { record.jumpCPUMS = end - cpuStart }
            var lastSample = now()
            while now() - start < 750 {
                let elapsed = now(), gap = elapsed - lastSample
                record.maxPollGapMS = max(record.maxPollGapMS, gap)
                lastSample = elapsed
                _ = trial.sampleMemory()
                if record.headingVisibleMS == nil, host.titleVisible(tile) { record.headingVisibleMS = now() - start }
                if record.headingVisibleMS != nil, let size = host.image(tile, visible: true) {
                    record.imageVisibleMS = now() - start
                    record.imageWidthPt = size.width
                    record.imageHeightPt = size.height
                    break
                }
                try await Task.sleep(for: .milliseconds(4))
            }
            record.cacheAfter = Cache.sample()
            record.footprintMiB = trial.sampleMemory()
            trial.visits.append(record)
            guard record.imageVisibleMS != nil else {
                throw Failure(description: "\(stage): visible labeled bitmap for station \(target) did not arrive within 750 ms")
            }
        }

        do {
            try await open(first, secondHost: false)
            try await visit(first, count, stage: "warm-distant")
            try await visit(first, 1, stage: "warm-revisit")
            let other = Host()
            second = other
            trial.beforeSecondHostOpen = Cache.sample()
            try await open(other, secondHost: true)
            trial.afterSecondHostOpen = Cache.sample()
            trial.crossHostFirstImageRetained = first.image(tile1, visible: true) != nil && other.image(tile1, visible: true) != nil
            if trial.crossHostFirstImageRetained != true { trial.failures.append("both hosts did not retain the shared first bitmap") }
            try await visit(other, count, stage: "held-by-second-host")
            for i in 2...count { try await visit(first, i, stage: "capacity-traversal") }
            try await visit(first, 1, stage: "old-revisit")

            trial.beforePressure = Cache.sample()
            trial.pressureBeforeMiB = trial.sampleMemory()
            let before = now()
            GraphicCache.shared.purgeForMemoryPressure()
            trial.pressureWallMS = now() - before
            trial.afterPressure = Cache.sample()
            trial.pressureAfterMiB = trial.sampleMemory()
            trial.bothVisibleImagesSurvivedPressure = first.image(tile1, visible: true) != nil && other.image(last, visible: true) != nil
            if trial.bothVisibleImagesSurvivedPressure != true { trial.failures.append("simulated pressure lost a mounted bitmap") }
            if let old = trial.beforePressure, let new = trial.afterPressure, new.pressureEpoch <= old.pressureEpoch {
                trial.failures.append("simulated pressure did not advance the cache epoch")
            }
            try await visit(first, count / 2, stage: "post-pressure-revisit")
            first.reader.cancel()
            trial.afterFirstClose = Cache.sample()
            trial.secondHostSurvivedFirstClose = other.image(last, visible: true) != nil
            if trial.secondHostSurvivedFirstClose != true { trial.failures.append("closing first host lost the second host bitmap") }
        } catch { trial.failures.append(String(describing: error)) }

        first.reader.cancel()
        second?.reader.cancel()
        try await Task.sleep(for: .milliseconds(250))
        trial.afterClose250MiB = trial.sampleMemory()
        try await Task.sleep(for: .milliseconds(1_250))
        trial.afterClose1500MiB = trial.sampleMemory()
        trial.afterBothClose = Cache.sample()
        return trial
    }
}
