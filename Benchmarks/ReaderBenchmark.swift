import AppKit
import Darwin

// A fresh standalone Release process per trial. This is a ReaderView probe,
// not an NSApplication document launch or a Finder/XPC Quick Look invocation.
private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

private func footprint() -> (current: Double, peak: Double)? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS, info.phys_footprint > 0, info.ledger_phys_footprint_peak > 0 else { return nil }
    let mib = Double(1 << 20)
    return (Double(info.phys_footprint) / mib, Double(info.ledger_phys_footprint_peak) / mib)
}

@MainActor private final class RunLoopWork {
    var start: (wall: Double, cpu: Double?)?
    var spans: [(end: Double, ms: Double, cpu: Double?)] = []

    private func threadCPU() -> Double? {
        var time = timespec()
        guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time) == 0 else { return nil }
        return Double(time.tv_sec) * 1_000 + Double(time.tv_nsec) / 1e6
    }

    func observe(_ activity: CFRunLoopActivity) {
        let t = now()
        if activity == .afterWaiting { start = (t, threadCPU()) }
        if activity == .beforeWaiting, let start {
            let cpu = threadCPU().flatMap { end in start.cpu.map { max(0, end - $0) } }
            spans.append((t, t - start.wall, cpu))
            self.start = nil
        }
    }

    func inInterval(_ start: Double, _ end: Double) -> [Double] {
        spans.filter { $0.end > start && $0.end <= end }.map(\.ms)
    }

    // Prorate CPU deltas by wall overlap; CPU work within a spanning interval
    // is not known to be uniform. No inference is made if the CPU clock fails.
    func bySlot(_ start: Double, _ end: Double, step: Double) -> (wall: [Double], cpu: [Double]?) {
        let count = max(0, Int((end - start) / step))
        var wall = Array(repeating: 0.0, count: count)
        var cpu = Array(repeating: 0.0, count: count)
        var hasCPU = true
        for span in spans {
            let lo = max(0, span.end - span.ms - start)
            let hi = min(Double(count) * step, span.end - start)
            guard hi > lo else { continue }
            if span.cpu == nil { hasCPU = false }
            for i in Int(lo / step)..<min(count, Int(ceil(hi / step))) {
                let overlap = max(0, min(hi, Double(i + 1) * step) - max(lo, Double(i) * step))
                wall[i] += overlap
                if let observedCPU = span.cpu { cpu[i] += observedCPU * overlap / span.ms }
            }
        }
        return (wall, hasCPU ? cpu : nil)
    }
}

private struct Coverage: Codable {
    var installed: Double
    var readable: Double
    var nonPlaceholder: Double
}

@MainActor private struct Viewport {
    let scroll: NSScrollView
    let page: NSView

    init(reader: ReaderView) {
        scroll = reader.subviews.compactMap { $0 as? NSScrollView }.first!
        page = scroll.documentView!
    }

    func hasText(_ exact: String) -> Bool {
        let bounds = scroll.contentView.bounds
        return page.subviews.contains { view in
            guard !view.isHidden, view.frame.intersects(bounds),
                  let text = view.subviews.first as? NSTextView, text.string == exact else { return false }
            return text.convert(text.bounds, to: page).intersects(bounds)
        }
    }

    // Fraction of *vertical* content band covered by installed block frames.
    // Blank interiors of a block are legitimate; exclude the page's 32pt outer margins.
    func coverage() -> Coverage {
        let bounds = scroll.contentView.bounds
        let y0 = max(bounds.minY, 32), y1 = min(bounds.maxY, page.bounds.maxY - 32)
        guard y1 > y0 else { return Coverage(installed: 0, readable: 0, nonPlaceholder: 0) }
        typealias Band = (low: CGFloat, high: CGFloat, awaitingGraphic: Bool, emptyGraphic: Bool)
        let frames = page.subviews.compactMap { view -> Band? in
            guard !view.isHidden, view.frame.intersects(bounds) else { return nil }
            let block = view as? BlockView
            return (max(y0, view.frame.minY), min(y1, view.frame.maxY),
                    block?.awaitingGraphic == true, block?.graphicView?.imageFrame.isEmpty == true)
        }.sorted { $0.low < $1.low }
        func ratio(including: (Band) -> Bool) -> Double {
            var end = y0, sum: CGFloat = 0
            for frame in frames where including(frame) {
                sum += max(0, frame.high - max(frame.low, end))
                end = max(end, frame.high)
            }
            return sum / (y1 - y0)
        }
        return Coverage(installed: ratio { _ in true },
                        readable: ratio { !$0.emptyGraphic },
                        nonPlaceholder: ratio { !$0.awaitingGraphic })
    }

    func unresolvedGraphics() -> (pending: Int, selected: Int) {
        let bounds = scroll.contentView.bounds
        var pending = 0, selected = 0
        for case let block as BlockView in page.subviews where !block.isHidden && block.frame.intersects(bounds) {
            guard block.awaitingGraphic || block.graphicView?.imageFrame.isEmpty == true else { continue }
            if block.hasSelection { selected += 1 }
            else { pending += 1 }
        }
        return (pending, selected)
    }

    func scrollTo(_ y: CGFloat) {
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: max(0, min(page.frame.height - clip.bounds.height, y))))
        scroll.reflectScrolledClipView(clip)
    }
}

private enum MoveKind: String, Codable { case fling, reversal, scrub }

private struct Recovery: Codable {
    let move: MoveKind
    let points: Double
    let immediate: Coverage
    var minimum: Coverage
    var installed99MS: Double?
    var readable99MS: Double?
    var nonPlaceholder99MS: Double?
    var observedForMS: Double = 0
    var endReason = "unresolved"

    mutating func observe(_ coverage: Coverage, ms: Double) {
        minimum.installed = min(minimum.installed, coverage.installed)
        minimum.readable = min(minimum.readable, coverage.readable)
        minimum.nonPlaceholder = min(minimum.nonPlaceholder, coverage.nonPlaceholder)
        if installed99MS == nil, coverage.installed >= 0.99 { installed99MS = ms }
        if readable99MS == nil, coverage.readable >= 0.99 { readable99MS = ms }
        if nonPlaceholder99MS == nil, coverage.nonPlaceholder >= 0.99 { nonPlaceholder99MS = ms }
    }

    var recovered: Bool { installed99MS != nil && readable99MS != nil && nonPlaceholder99MS != nil }
}

private struct Phase: Codable {
    var tickGapMS: [Double] = []
    var busyMS: [Double] = []
    var slotBusyMS: [Double] = []
    var slotCPUMS: [Double]?
    var recovery: [Recovery] = []
    var installedCoverage: [Double] = []
    var readableCoverage: [Double] = []
    var nonPlaceholderCoverage: [Double] = []
    var ticks = 0
    var missedTicks = 0
    var movedPoints: Double = 0
    var scrollerJumps = 0
}

private struct PostMotion: Codable {
    let immediate: Coverage
    var final: Coverage
    var installed99MS: Double?
    var readable99MS: Double?
    var graphicsFinalizedMS: Double?
    var unresolvedGraphics = 0
    var selectedPendingGraphics = 0
    var observedForMS: Double = 0
    var settled = false
}

private struct Reopen: Codable {
    let beforeLoadMiB: Double?
    var eofMS: Double?
    var eofMiB: Double?
    var sampledPeakMiB: Double?
    var afterCancel250MiB: Double?
    var afterCancel1500MiB: Double?
}

private struct Trial: Codable {
    let fixture: String
    let bytes: Int
    let mode: String
    var firstHeadingMS: Double?
    var firstCoverage99MS: Double?
    var loadReturnMS: Double?
    var firstLargeGeometryMS: Double?
    var firstLargeGeometryMiB: Double?
    var indexCompleteMS: Double?
    var indexPageHeight: Double?
    var deepSentinelMS: Double?
    var failures: [String] = []
    var queuedDeepDispatchMS: Double?
    var queuedDeepVisibleMS: Double?
    var seekHeadingMS: [Double?] = []
    var seekCoverage99MS: [Double?] = []
    var beforeIndex = Phase()
    var afterIndex = Phase()
    var postMotion: PostMotion?
    var baselineMiB: Double
    var indexMiB: Double?
    var sampledPeakMiB: Double
    var kernelPeakMiB: Double
    var afterCancelMiB: Double?
    var afterCancel1500MiB: Double?
    var reopen: [Reopen] = []
}

@MainActor private struct TickDriver {
    static let step = 1000.0 / 60
    var start: Double
    var next = 0
    var last: Double?
    var lastPostDispatch: (t: Double, coverage: Coverage)?
    var phase = Phase()
    private var pending: (start: Double, record: Recovery)?

    init(start: Double) { self.start = start }

    var isRecovering: Bool { pending != nil }

    mutating func pollCoverage(_ viewport: Viewport) {
        guard let start = pending?.start else { return }
        let coverage = viewport.coverage()
        let t = now()
        pending?.record.observe(coverage, ms: t - start)
        if pending?.record.recovered == true { endRecovery(at: t, reason: "recovered") }
        else if t - start >= 150 { endRecovery(at: t, reason: "deadline") }
    }

    mutating func endRecovery(at t: Double, reason: String) {
        guard var pending else { return }
        pending.record.observedForMS = t - pending.start
        pending.record.endReason = reason
        phase.recovery.append(pending.record)
        self.pending = nil
    }

    mutating func tick(_ t: Double, viewport: Viewport, target: (Int) -> (CGFloat, MoveKind)) -> Bool {
        let tick = Int((t - start) / Self.step)
        guard tick >= next else { return false }
        phase.missedTicks += tick - next
        next = tick + 1
        if let last { phase.tickGapMS.append(t - last) }
        last = t
        let coverage = viewport.coverage()
        phase.installedCoverage.append(coverage.installed)
        phase.readableCoverage.append(coverage.readable)
        phase.nonPlaceholderCoverage.append(coverage.nonPlaceholder)
        phase.ticks += 1
        let oldY = viewport.scroll.contentView.bounds.minY
        let (y, kind) = target(tick)
        let dispatch = now()
        viewport.scrollTo(y)
        if kind == .scrub { phase.scrollerJumps += 1 }
        let moved = abs(viewport.scroll.contentView.bounds.minY - oldY)
        phase.movedPoints += moved
        if moved > 0.1 {
            endRecovery(at: dispatch, reason: "superseded")
            let immediate = viewport.coverage()
            pending = (dispatch, Recovery(move: kind, points: moved, immediate: immediate, minimum: immediate))
            let sampled = now()
            lastPostDispatch = (sampled, immediate)
            pending?.record.observe(immediate, ms: sampled - dispatch)
            if pending?.record.recovered == true { endRecovery(at: sampled, reason: "recovered") }
        } else {
            lastPostDispatch = (now(), coverage)
        }
        return true
    }
}

private struct Failure: Error, CustomStringConvertible { let description: String }

private struct FirstMotionTick: Codable {
    var slot: Int
    var targetY: Double
    var actualY: Double
    var dispatchMS: Double
    var gapWallMS: Double?
    var gapCPUMS: Double?
    var moveWallMS: Double
    var moveCPUMS: Double?
    var coverageProbeCPUMS: Double?
    var coverageWallMSFromDispatch: Double
    var eofBefore: Bool
    var eofAfter: Bool
    var coverage: Coverage
}

private struct FirstMotion: Codable {
    let mode: String
    let loadReturnMS: Double
    let loadCPUMS: Double?
    let initialHeadingInstalled: Bool
    let intendedFirstDispatchMS: Double
    let firstDispatchMS: Double
    let preMotionCPUMS: Double?
    let firstEOFMS: Double?
    let eofAtWindowEnd: Bool
    let windowWallMS: Double
    let windowCPUMS: Double?
    let tailWallMS: Double?
    let tailCPUMS: Double?
    let ticks: [FirstMotionTick]
    let dwell: PostMotion
}

@main struct ReaderBenchmark {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited) // no window, LaunchServices document open, or Finder interaction
        Task { @MainActor in
            do {
                let args = CommandLine.arguments
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                if args.count == 3, ["first-motion-early", "first-motion-settled"].contains(args[1]) {
                    let result = try await firstMotion(mode: args[1], url: URL(fileURLWithPath: args[2]))
                    print("READER_BENCHMARK_RESULT " + String(decoding: try encoder.encode(result), as: UTF8.self))
                    exit(0)
                }
                let reopenCycles = args.count == 4 ? Int(args[3]) : 0
                guard (3...4).contains(args.count), ["reader", "preview"].contains(args[1]),
                      let reopenCycles, (0...5).contains(reopenCycles) else {
                    throw Failure(description: "usage: ReaderBenchmark reader|preview file [close/reopen cycles, 0..5]")
                }
                let trial = try await run(mode: args[1], url: URL(fileURLWithPath: args[2]), reopenCycles: reopenCycles)
                print("READER_BENCHMARK_RESULT " + String(decoding: try encoder.encode(trial), as: UTF8.self))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("ReaderBenchmark: \(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
    }

    // A separate fresh-process diagnostic, kept out of the default workload.
    @MainActor private static func firstMotion(mode: String, url: URL) async throws -> FirstMotion {
        guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == 20_000_000 else {
            throw Failure(description: "first-motion diagnostic requires the 20 MB Field Guide")
        }
        func cpu() -> Double? {
            var time = timespec()
            guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time) == 0 else { return nil }
            return Double(time.tv_sec) * 1_000 + Double(time.tv_nsec) / 1e6
        }
        func delta(_ end: Double?, _ start: Double?) -> Double? {
            guard let end, let start else { return nil }
            return end - start
        }
        func wait(until deadline: Double) async throws {
            let remaining = deadline - now()
            if remaining > 0 { try await Task.sleep(for: .seconds(remaining / 1_000)) }
        }
        let reader = ReaderView(frame: NSRect(x: 0, y: 0, width: 900, height: 720), host: .application)
        let viewport = Viewport(reader: reader)
        defer { reader.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        let t0 = now(), cpu0 = cpu()
        try await reader.load(url)
        let loaded = now(), loadCPU = cpu()
        let heading = viewport.hasText("Markdown Reader field guide")
        var eof = reader.isIndexComplete ? now() : nil
        let requested: Double
        if mode == "first-motion-settled" {
            while eof == nil, now() - loaded < 30_000 {
                try await Task.sleep(for: .milliseconds(4))
                if reader.isIndexComplete { eof = now() }
            }
            guard let eof else { throw Failure(description: "first-motion settled control did not reach EOF") }
            requested = eof + 100
        } else { requested = loaded + 40 }
        try await wait(until: requested)
        let motionStart = now(), motionCPU = cpu()
        let windowEnd = motionStart + 300
        var ticks: [FirstMotionTick] = []
        var lastWall: Double?, lastCPU: Double?
        // Absolute targets preserve the current phase of the trajectory when
        // delivery misses a slot. Do not send a burst of catch-up moves.
        for scheduled in 0..<18 {
            if scheduled > 0 { try await wait(until: motionStart + Double(scheduled) * TickDriver.step) }
            let wall = now(), clock = cpu()
            let slot = max(scheduled, Int((wall - motionStart) / TickDriver.step))
            if wall >= windowEnd { break }
            guard slot < 18, ticks.last.map({ $0.slot < slot }) ?? true else { continue }
            let target = Double(slot < 10 ? (slot + 1) * 160 : 1_600 - (slot - 9) * 155)
            let eofBefore = reader.isIndexComplete
            if eofBefore, eof == nil { eof = wall }
            let moveStart = now(), moveCPU = cpu()
            viewport.scrollTo(target)
            let moved = now(), movedCPU = cpu()
            let eofAfter = reader.isIndexComplete
            if eofAfter, eof == nil { eof = moved }
            let coverage = viewport.coverage()
            let coverageWall = now(), coverageCPU = cpu()
            ticks.append(FirstMotionTick(slot: slot, targetY: target, actualY: viewport.scroll.contentView.bounds.minY,
                dispatchMS: wall - t0, gapWallMS: delta(wall, lastWall), gapCPUMS: delta(clock, lastCPU),
                moveWallMS: moved - moveStart, moveCPUMS: delta(movedCPU, moveCPU),
                coverageProbeCPUMS: delta(coverageCPU, movedCPU), coverageWallMSFromDispatch: coverageWall - wall,
                eofBefore: eofBefore, eofAfter: eofAfter, coverage: coverage))
            lastWall = wall
            lastCPU = clock
        }
        try await wait(until: windowEnd)
        let windowStopped = now(), windowCPU = cpu(), eofAtEnd = reader.isIndexComplete
        if eofAtEnd, eof == nil { eof = windowStopped }
        let immediate = ticks.last?.coverage ?? viewport.coverage()
        let dwellStart = lastWall ?? windowStopped
        var dwell = PostMotion(immediate: immediate, final: immediate)
        if immediate.installed >= 0.99 { dwell.installed99MS = ticks.last?.coverageWallMSFromDispatch }
        if immediate.readable >= 0.99 { dwell.readable99MS = ticks.last?.coverageWallMSFromDispatch }
        while true {
            dwell.final = viewport.coverage()
            let graphics = viewport.unresolvedGraphics()
            dwell.observedForMS = now() - dwellStart
            dwell.unresolvedGraphics = graphics.pending
            dwell.selectedPendingGraphics = graphics.selected
            let installed = dwell.final.installed >= 0.99, readable = dwell.final.readable >= 0.99
            if dwell.installed99MS == nil, installed { dwell.installed99MS = dwell.observedForMS }
            if dwell.readable99MS == nil, readable { dwell.readable99MS = dwell.observedForMS }
            if dwell.graphicsFinalizedMS == nil, installed, graphics.pending == 0 { dwell.graphicsFinalizedMS = dwell.observedForMS }
            dwell.settled = installed && readable && graphics.pending == 0
            if dwell.settled || dwell.observedForMS >= 1_000 { break }
            try await Task.sleep(for: .milliseconds(4))
        }
        return FirstMotion(mode: mode, loadReturnMS: loaded - t0, loadCPUMS: delta(loadCPU, cpu0),
            initialHeadingInstalled: heading, intendedFirstDispatchMS: requested - t0,
            firstDispatchMS: ticks.first?.dispatchMS ?? motionStart - t0, preMotionCPUMS: delta(motionCPU, loadCPU),
            firstEOFMS: eof.map { $0 - t0 }, eofAtWindowEnd: eofAtEnd, windowWallMS: windowStopped - motionStart,
            windowCPUMS: delta(windowCPU, motionCPU), tailWallMS: delta(windowStopped, lastWall),
            tailCPUMS: delta(windowCPU, lastCPU), ticks: ticks, dwell: dwell)
    }

    @MainActor private static func run(mode: String, url: URL, reopenCycles: Int) async throws -> Trial {
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes == 20_000_000 || bytes == 200_000_000 else {
            throw Failure(description: "expected an intact 20,000,000 or 200,000,000-byte Field Guide")
        }
        let preview = mode == "preview" ? PreviewViewController() : nil
        let reader = preview.map { $0.view as! ReaderView }
            ?? ReaderView(frame: NSRect(x: 0, y: 0, width: 900, height: 720), host: .application)
        let viewport = Viewport(reader: reader)
        let work = RunLoopWork()
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            MainActor.assumeIsolated { work.observe(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        try await Task.sleep(for: .milliseconds(50))
        guard let baseline = footprint() else { throw Failure(description: "Mach physical footprint unavailable") }
        var trial = Trial(fixture: url.lastPathComponent, bytes: bytes, mode: mode,
                          baselineMiB: baseline.current, sampledPeakMiB: baseline.current, kernelPeakMiB: baseline.peak)
        func sampleMemory() {
            if let memory = footprint() {
                trial.sampledPeakMiB = max(trial.sampledPeakMiB, memory.current)
                trial.kernelPeakMiB = max(trial.kernelPeakMiB, memory.peak)
            }
        }
        func loadDocument() async throws {
            if let preview { try await preview.preparePreviewOfFile(at: url) }
            else { try await reader.load(url) }
        }
        func closeDocument() {
            if let preview { preview.viewDidDisappear() } else { reader.cancel() }
        }
        func trackedLoad(completed: @escaping @MainActor (Result<Void, Error>) -> Void) -> Task<Void, Never> {
            Task { @MainActor in
                do {
                    try await loadDocument()
                    completed(.success(()))
                } catch {
                    completed(.failure(error))
                }
            }
        }
        let t0 = now()
        var loadResult: Result<Void, Error>?
        let load = trackedLoad { result in
            loadResult = result
            if case .success = result { trial.loadReturnMS = now() - t0 }
        }
        defer { load.cancel(); reader.cancel() }

        let initialTitle = "Markdown Reader field guide"
        let deepTitle = "Finish"
        let deepSlug = "finish"
        var before: TickDriver?
        var beforeEnd: Double?
        let timeout = t0 + 30_000
        while now() < timeout {
            if case .failure? = loadResult { break }
            let t = now()
            sampleMemory()
            if trial.firstHeadingMS == nil, viewport.hasText(initialTitle) { trial.firstHeadingMS = t - t0 }
            if trial.firstCoverage99MS == nil, trial.firstHeadingMS != nil,
               viewport.hasText(initialTitle), viewport.coverage().installed >= 0.99 {
                trial.firstCoverage99MS = t - t0
            }
            // Legacy comparator only. Partial publication can cross this well before EOF.
            if trial.firstLargeGeometryMS == nil, viewport.page.frame.height > 100_000 {
                trial.firstLargeGeometryMS = t - t0
                trial.firstLargeGeometryMiB = footprint()?.current
            }
            if trial.indexCompleteMS == nil, reader.isIndexComplete {
                trial.indexCompleteMS = t - t0
                trial.indexPageHeight = viewport.page.frame.height
                trial.indexMiB = footprint()?.current
                beforeEnd = t
                before?.endRecovery(at: t, reason: "index-complete")
            }
            if trial.firstCoverage99MS != nil, trial.indexCompleteMS == nil {
                if before == nil { before = TickDriver(start: t) }
                before?.pollCoverage(viewport)
                let ticked = before?.tick(t, viewport: viewport) { tick in
                    let y = viewport.scroll.contentView.bounds.minY
                    let cycle = tick % 16
                    let sign: CGFloat = (cycle == 0 || (2..<9).contains(cycle)) ? 1 : -1
                    let kind: MoveKind = [1, 2, 9].contains(cycle) ? .reversal : .fling
                    return (y + sign * CGFloat(max(90, 800 - 42 * cycle)), kind)
                }
                if ticked == true, trial.queuedDeepDispatchMS == nil {
                    let beforeJump = viewport.scroll.contentView.bounds.minY
                    let dispatch = now()
                    trial.queuedDeepDispatchMS = dispatch - t0
                    before?.phase.scrollerJumps += 1
                    reader.jump(to: deepSlug)
                    if abs(viewport.scroll.contentView.bounds.minY - beforeJump) > 0.1 {
                        before?.endRecovery(at: dispatch, reason: "heading-jump")
                    }
                }
            }
            if trial.queuedDeepDispatchMS != nil, trial.queuedDeepVisibleMS == nil, viewport.hasText(deepTitle) {
                trial.queuedDeepVisibleMS = now() - t0
            }
            let queueResolved = trial.queuedDeepDispatchMS == nil || trial.queuedDeepVisibleMS != nil
            let indexSettled = beforeEnd.map { t - $0 > 1_000 } ?? false
            if trial.indexCompleteMS != nil, trial.firstCoverage99MS != nil, trial.loadReturnMS != nil,
               queueResolved || indexSettled { break }
            try await Task.sleep(for: .milliseconds(4))
        }
        if case .failure(let error)? = loadResult { trial.failures.append("initial load failed: \(error)") }
        else {
            if trial.indexCompleteMS == nil { trial.failures.append("EOF layout not published within 30 s") }
            if trial.firstCoverage99MS == nil { trial.failures.append("initial heading and coverage not observed within 30 s") }
            if trial.loadReturnMS == nil { trial.failures.append("load did not return within 30 s") }
        }
        if !trial.failures.isEmpty {
            load.cancel()
            closeDocument()
            await load.value // process-level watchdog bounds a stuck join
            return trial
        }
        await load.value
        if let before, let end = beforeEnd {
            trial.beforeIndex = before.phase
            trial.beforeIndex.busyMS = work.inInterval(before.start, end)
            let slots = work.bySlot(before.start, end, step: TickDriver.step)
            trial.beforeIndex.slotBusyMS = slots.wall
            trial.beforeIndex.slotCPUMS = slots.cpu
        }

        // Confirm late text independently of scroll geometry and before the
        // timed post-index seeks. An early queued seek may have proved it already.
        if let visible = trial.queuedDeepVisibleMS, let eof = trial.indexCompleteMS, visible >= eof {
            trial.deepSentinelMS = visible
        } else {
            if trial.queuedDeepDispatchMS != nil, trial.queuedDeepVisibleMS == nil {
                trial.failures.append("queued deep seek timed out after EOF")
            }
            reader.jump(to: deepSlug)
            let deadline = now() + 1_000
            while !viewport.hasText(deepTitle), now() < deadline {
                sampleMemory()
                try await Task.sleep(for: .milliseconds(4))
            }
            if viewport.hasText(deepTitle) { trial.deepSentinelMS = now() - t0 }
            else { trial.failures.append("deep sentinel not visible after EOF"); return trial }
        }

        // Exercise post-index jumps from the prefix to a known late heading.
        for attempt in 1...3 {
            reader.jump(to: "")
            let reset = now()
            while !viewport.hasText(initialTitle), now() - reset < 1_000 {
                try await Task.sleep(for: .milliseconds(4))
            }
            guard viewport.hasText(initialTitle), !viewport.hasText(deepTitle) else {
                trial.failures.append("post-index seek \(attempt) did not reset to the prefix")
                trial.seekHeadingMS.append(nil)
                trial.seekCoverage99MS.append(nil)
                continue
            }
            let seek = now()
            reader.jump(to: deepSlug)
            var textMS: Double?, coverageMS: Double?
            while now() - seek < 1_000 {
                sampleMemory()
                if textMS == nil, viewport.hasText(deepTitle) { textMS = now() - seek }
                if textMS != nil, viewport.coverage().installed >= 0.99 {
                    coverageMS = now() - seek
                    break
                }
                try await Task.sleep(for: .milliseconds(4))
            }
            trial.seekHeadingMS.append(textMS)
            trial.seekCoverage99MS.append(coverageMS)
            if textMS == nil { trial.failures.append("post-index seek \(attempt) did not reveal the deep heading") }
            else if coverageMS == nil { trial.failures.append("post-index seek \(attempt) did not recover 99% coverage") }
        }

        // Synthetic 60 Hz trajectory; position changes use existing AppKit clip
        // bounds notifications, not a physical input event or a presented frame.
        var after = TickDriver(start: now())
        let stopMotion = after.start + 2_500
        while now() < stopMotion {
            after.pollCoverage(viewport)
            let t = now()
            guard t < stopMotion else { break }
            _ = after.tick(t, viewport: viewport) { tick in
                let y = viewport.scroll.contentView.bounds.minY
                let cycle = tick % 30
                if cycle == 0 {
                    let fractions: [CGFloat] = [0.20, 0.72, 0.45, 0.92, 0.08]
                    return (viewport.page.bounds.height * fractions[(tick / 30) % fractions.count], .scrub)
                }
                let direction: CGFloat = cycle < 15 ? 1 : -1
                // Fling hard, decay, then reverse direction immediately.
                let speed = max(90, 2_100 - 130 * ((cycle - 1) % 14))
                return (y + direction * CGFloat(speed), cycle == 15 ? .reversal : .fling)
            }
            sampleMemory()
            try await Task.sleep(for: .milliseconds(4))
        }
        // Separate the final tick's post-dispatch geometry from the legacy
        // pre-tick sample. Let the now-stationary viewport catch up without
        // charging its dwell to the 2.5 s work-slot metrics.
        let lastTick = after.last ?? stopMotion
        let immediate = after.lastPostDispatch?.coverage ?? viewport.coverage()
        let immediateMS = (after.lastPostDispatch?.t ?? now()) - lastTick
        var dwell = PostMotion(immediate: immediate, final: immediate)
        if immediate.installed >= 0.99 { dwell.installed99MS = immediateMS }
        if immediate.readable >= 0.99 { dwell.readable99MS = immediateMS }
        while true {
            after.pollCoverage(viewport)
            dwell.final = viewport.coverage()
            let graphics = viewport.unresolvedGraphics()
            dwell.observedForMS = now() - lastTick
            dwell.unresolvedGraphics = graphics.pending
            dwell.selectedPendingGraphics = graphics.selected
            let installed = dwell.final.installed >= 0.99
            let readable = dwell.final.readable >= 0.99
            if dwell.installed99MS == nil, installed { dwell.installed99MS = dwell.observedForMS }
            if dwell.readable99MS == nil, readable { dwell.readable99MS = dwell.observedForMS }
            if dwell.graphicsFinalizedMS == nil, installed, graphics.pending == 0 {
                dwell.graphicsFinalizedMS = dwell.observedForMS
            }
            dwell.settled = installed && readable && graphics.pending == 0
            if (dwell.settled && !after.isRecovering) || dwell.observedForMS >= 1_000 { break }
            try await Task.sleep(for: .milliseconds(4))
        }
        trial.postMotion = dwell
        after.endRecovery(at: now(), reason: "phase-end")
        trial.afterIndex = after.phase
        trial.afterIndex.busyMS = work.inInterval(after.start, stopMotion)
        let slots = work.bySlot(after.start, stopMotion, step: TickDriver.step)
        trial.afterIndex.slotBusyMS = slots.wall
        trial.afterIndex.slotCPUMS = slots.cpu
        sampleMemory()
        closeDocument()
        if reader.isIndexComplete { trial.failures.append("close did not reset the EOF indicator") }
        try await Task.sleep(for: .milliseconds(250))
        sampleMemory()
        trial.afterCancelMiB = footprint()?.current
        if reopenCycles > 0 {
            try await Task.sleep(for: .milliseconds(1_250))
            trial.afterCancel1500MiB = footprint()?.current
            for cycle in 1...reopenCycles {
                var row = Reopen(beforeLoadMiB: footprint()?.current)
                let start = now()
                var reopenResult: Result<Void, Error>?
                let reloading = trackedLoad { reopenResult = $0 }
                while now() - start < 30_000 {
                    if case .failure? = reopenResult { break }
                    if let current = footprint()?.current {
                        row.sampledPeakMiB = max(row.sampledPeakMiB ?? 0, current)
                        if row.eofMS == nil, reader.isIndexComplete { row.eofMiB = current }
                    }
                    if row.eofMS == nil, reader.isIndexComplete { row.eofMS = now() - start }
                    if row.eofMS != nil, reopenResult != nil { break }
                    try await Task.sleep(for: .milliseconds(4))
                }
                let issue: String?
                if case .failure(let error)? = reopenResult { issue = "load failed: \(error)" }
                else if row.eofMS == nil { issue = "did not reach EOF within 30 s" }
                else if reopenResult == nil { issue = "load did not return within 30 s" }
                else { issue = nil }
                if let issue { trial.failures.append("reopen \(cycle) \(issue)"); reloading.cancel() }
                closeDocument()
                await reloading.value
                if reader.isIndexComplete { trial.failures.append("reopen \(cycle) close did not reset EOF") }
                try await Task.sleep(for: .milliseconds(250))
                row.afterCancel250MiB = footprint()?.current
                try await Task.sleep(for: .milliseconds(1_250))
                row.afterCancel1500MiB = footprint()?.current
                trial.reopen.append(row)
                if issue != nil { break }
            }
        }
        return trial
    }
}
