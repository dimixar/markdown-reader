import AppKit

private func zoomBitmap(_ pixels: GraphicRasterSize) -> CGImage {
    let context = CGContext(data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 0.4, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
    return context.makeImage()!
}

/// Deliberately ignore cancellation until the test releases this synchronous-render stand-in.
private actor ZoomRenderProbe {
    private var completion: CheckedContinuation<RenderedGraphic?, Never>?
    private(set) var requests: [GraphicUpgradeRequest] = []

    func render(_ request: GraphicUpgradeRequest) async -> RenderedGraphic? {
        await withCheckedContinuation { continuation in
            precondition(completion == nil, "More than one upgrade filled the staging slot")
            requests.append(request)
            completion = continuation
        }
    }

    func complete() {
        guard let continuation = completion, let request = requests.last else { preconditionFailure("No pending upgrade") }
        completion = nil
        continuation.resume(returning: RenderedGraphic(image: zoomBitmap(request.target),
                                                        size: request.logicalSize, label: "New pixels"))
    }
}

private final class ZoomTestWindow: NSWindow {
    var testBackingScale: CGFloat = 1
    override var backingScaleFactor: CGFloat { testBackingScale }
}

@MainActor private func waitForZoom(_ condition: @MainActor () async -> Bool) async throws {
    for _ in 0..<300 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    preconditionFailure("Timed out waiting for graphic upgrade")
}

/// Check normalized ink bounds as well as canvas size; a padding/layout shift must not pass.
private func zoomInkBounds(_ image: CGImage) -> CGRect {
    let side = 96
    let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.clear(CGRect(x: 0, y: 0, width: side, height: side))
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
    let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
    var minX = side, minY = side, maxX = -1, maxY = -1
    for y in 0..<side {
        for x in 0..<side where bytes[(y * side + x) * 4 + 3] > 45 {
            minX = min(minX, x)
            maxX = max(maxX, x)
            minY = min(minY, y)
            maxY = max(maxY, y)
        }
    }
    precondition(maxX >= minX && maxY >= minY, "Didn't actually draw the source")
    return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}

private func testNativeRerasterization() async {
    let samples: [(String, GraphicKind, Bool)] = [
        ("flowchart LR\nA[Markdown] --> B{Rendered}", .mermaid, false),
        (#"\int_{0}^{1}x^2\,dx = \frac{1}{3}"#, .math, false),
        (#"\frac{a}{b} + \sqrt{x^2}"#, .math, true)
    ]
    for (source, kind, inline) in samples {
        let base = await Task.detached {
            GraphicRenderer.render(source, kind: kind, width: 420, fontSize: 17, dark: false, inline: inline)
        }.value!
        let fit = CGSize(width: base.size.width * 50, height: base.size.height * 50)
        let target = GraphicRasterSize.previewTarget(logicalSize: base.size, displayedSize: fit,
                                                     backingScale: 2, baseline: base.rasterSize)!
        let request = GraphicUpgradeRequest(recipe: base.recipe!, logicalSize: base.size, target: target)
        let sharp = await GraphicWorker.shared.renderUpgrade(request)!
        precondition(sharp.size == base.size && sharp.label == base.label && sharp.recipe == nil)
        precondition(sharp.rasterSize == target && target.fitsPreviewBudget && target.improves(on: base.rasterSize))
        let original = zoomInkBounds(base.image), upgraded = zoomInkBounds(sharp.image)
        for (lhs, rhs) in [(original.minX, upgraded.minX), (original.minY, upgraded.minY),
                           (original.maxX, upgraded.maxX), (original.maxY, upgraded.maxY)] {
            precondition(abs(lhs - rhs) <= 4, "Rerasterized content moved within full graphic canvas")
        }
        let wrongLayout = GraphicUpgradeRequest(recipe: request.recipe, logicalSize: .zero, target: target)
        let wrongAspect = await GraphicWorker.shared.renderUpgrade(wrongLayout)
        precondition(wrongAspect == nil)
    }
    let oversizedMath = await Task.detached {
        GraphicRenderer.render(String(repeating: "x", count: 8_193), kind: .math, width: 420, fontSize: 17, dark: false)
    }.value
    precondition(oversizedMath == nil)
    let tooWide = GraphicUpgradeRequest(recipe: GraphicRecipe(source: "x", kind: .math, width: 420,
                                                fontSize: 17, dark: false, inline: false),
                                        logicalSize: .zero, target: GraphicRasterSize(width: 4_097, height: 1))
    let overBudget = await GraphicWorker.shared.renderUpgrade(tooWide)
    precondition(overBudget == nil)
}

/// Exercise the app opt-in with both the default debounce and the real serial worker.
@MainActor private func testDefaultAppZoom() async throws {
    let base = await Task.detached {
        GraphicRenderer.render("x^2 + 1", kind: .math, width: 420, fontSize: 17, dark: false, inline: true)
    }.value!
    let frame = NSRect(x: 0, y: 0, width: 360, height: 280)
    let window = ZoomTestWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.testBackingScale = 2
    let root = NSView(frame: frame)
    root.appearance = NSAppearance(named: .aqua)
    window.contentView = root
    defer { window.contentView = nil }
    let preview = GraphicPreview(frame: frame, graphic: base, allowsResolutionUpgrade: true)
    root.addSubview(preview)
    precondition(preview.displayedRasterSize == base.rasterSize)
    preview.zoom(by: 2, anchoredAt: NSPoint(x: preview.viewport.midX, y: preview.viewport.midY))
    let geometry = preview.imageFrame
    let expected = GraphicRasterSize.previewTarget(logicalSize: base.size, displayedSize: geometry.size,
                                                     backingScale: 2, baseline: base.rasterSize)!
    try await waitForZoom { preview.displayedRasterSize.improves(on: base.rasterSize) }
    precondition(preview.displayedRasterSize == expected && preview.imageFrame == geometry)
}

@MainActor
func testGraphicZoom() async throws {
    let logical = CGSize(width: 200, height: 100)
    let basePixels = GraphicRasterSize(width: 512, height: 256)
    let base = RenderedGraphic(image: zoomBitmap(basePixels), size: logical, label: "Equation",
                               recipe: GraphicRecipe(source: "x", kind: .math, width: 420,
                                                     fontSize: 17, dark: false, inline: true))
    let square = CGSize(width: 100, height: 100)
    let squareCap = GraphicRasterSize.fitting(square, preferredScale: 999)
    precondition(squareCap == GraphicRasterSize(width: 2_000, height: 2_000))
    precondition(GraphicRasterSize.previewTarget(logicalSize: square, displayedSize: CGSize(width: 3_000, height: 3_000),
                                                  backingScale: 2, baseline: squareCap) == nil)
    let wide = CGSize(width: 4_096, height: 20)
    let wideCap = GraphicRasterSize.fitting(wide, preferredScale: 999)
    precondition(wideCap.width == 4_096 && wideCap.fitsPreviewBudget)
    precondition(GraphicRasterSize.previewTarget(logicalSize: wide, displayedSize: wide, backingScale: 2,
                                                  baseline: wideCap) == nil)
    precondition(basePixels.sharpZoomLimit(fittedTo: logical, backingScale: 2) == 1.28)
    await testNativeRerasterization()
    try await testDefaultAppZoom()

    let probe = ZoomRenderProbe()
    let render: GraphicPreview.UpgradeRenderer = { await probe.render($0) }
    let frame = NSRect(x: 0, y: 0, width: 360, height: 280)
    func fixture(allowsUpgrade: Bool, image: RenderedGraphic? = nil) -> (ZoomTestWindow, GraphicPreview) {
        let image = image ?? base
        let window = ZoomTestWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let root = NSView(frame: frame)
        root.appearance = NSAppearance(named: .aqua)
        window.contentView = root
        let preview: GraphicPreview
        if allowsUpgrade {
            preview = GraphicPreview(frame: frame, graphic: image, allowsResolutionUpgrade: true,
                                     resolutionDebounce: .milliseconds(20), renderResolution: render)
        } else {
            preview = GraphicPreview(frame: frame, graphic: image,
                                     resolutionDebounce: .milliseconds(20), renderResolution: render)
        }
        root.addSubview(preview)
        return (window, preview)
    }

    // Both existing Quick Look behavior and app previews for local images remain base-only.
    let (quickWindow, quick) = fixture(allowsUpgrade: false)
    let (localWindow, local) = fixture(allowsUpgrade: true,
                                      image: RenderedGraphic(image: base.image, size: base.size, label: "Photo"))
    defer { quickWindow.contentView = nil; localWindow.contentView = nil }
    quick.zoom(by: 8, anchoredAt: quick.imageFrame.origin)
    local.zoom(by: 8, anchoredAt: local.imageFrame.origin)
    try await Task.sleep(for: .milliseconds(60))
    var requests = await probe.requests
    precondition(requests.isEmpty)

    let (closingWindow, closing) = fixture(allowsUpgrade: true)
    let (supersededWindow, superseded) = fixture(allowsUpgrade: true)
    let (latestWindow, latest) = fixture(allowsUpgrade: true)
    defer {
        closingWindow.contentView = nil
        supersededWindow.contentView = nil
        latestWindow.contentView = nil
    }
    closing.zoom(by: 2, anchoredAt: closing.imageFrame.origin)
    closing.zoom(by: 1.02, anchoredAt: closing.imageFrame.origin)
    try await waitForZoom { await probe.requests.count == 1 }

    superseded.zoom(by: 8, anchoredAt: superseded.imageFrame.origin)
    try await Task.sleep(for: .milliseconds(60))
    let fit = latest.imageFrame
    let anchor = NSPoint(x: fit.midX + 20, y: fit.midY - 12)
    latest.zoom(by: 2, anchoredAt: anchor)
    let zoomed = latest.imageFrame
    precondition(abs((anchor.x - fit.minX) * 2 - (anchor.x - zoomed.minX)) < 0.001)
    precondition(abs((anchor.y - fit.minY) * 2 - (anchor.y - zoomed.minY)) < 0.001)
    latestWindow.testBackingScale = 2
    latest.viewDidChangeBackingProperties()
    let newTarget = GraphicRasterSize.previewTarget(logicalSize: logical, displayedSize: zoomed.size,
                                                        backingScale: 2, baseline: basePixels)!
    try await Task.sleep(for: .milliseconds(60))
    requests = await probe.requests
    precondition(requests.count == 1, "A second window started work before the renderer returned")

    closing.cancelOperation(nil)
    closing.removeFromSuperview()
    await probe.complete()
    try await waitForZoom { await probe.requests.count == 2 }
    requests = await probe.requests
    precondition(requests.last?.target == newTarget, "Show latest window's current backing scale, not stale work")
    await probe.complete()
    try await waitForZoom { latest.displayedRasterSize == newTarget }
    precondition(latest.imageFrame == zoomed && latest.frame == frame)
    precondition(closing.displayedRasterSize == basePixels && superseded.displayedRasterSize == basePixels)

    // A real gesture can retry a superseded request even at the geometric zoom clamp.
    let atCap = superseded.imageFrame
    superseded.zoom(by: 1.01, anchoredAt: superseded.imageFrame.origin)
    try await waitForZoom { await probe.requests.count == 3 }
    GraphicCache.shared.purgeForMemoryPressure()
    precondition(latest.displayedRasterSize == basePixels && latest.imageFrame == zoomed)
    for preview in [latest, superseded] {
        preview.needsLayout = true
        preview.layoutSubtreeIfNeeded()
    }
    await probe.complete()
    try await Task.sleep(for: .milliseconds(60))
    requests = await probe.requests
    precondition(requests.count == 3 && superseded.displayedRasterSize == basePixels,
                 "Pressure must neither restore stale pixels nor automatically retry zoom")
    superseded.zoom(by: 1.01, anchoredAt: superseded.imageFrame.origin)
    try await waitForZoom { await probe.requests.count == 4 }
    requests = await probe.requests
    precondition(requests[2].target == requests[3].target && superseded.imageFrame == atCap)
    await probe.complete()
    try await waitForZoom { superseded.displayedRasterSize.improves(on: basePixels) }

    latest.zoom(by: 2, anchoredAt: anchor)
    try await waitForZoom { await probe.requests.count == 5 }
    let beforeTheme = latest.imageFrame
    latest.appearance = NSAppearance(named: .darkAqua)
    latest.viewDidChangeEffectiveAppearance()
    await probe.complete()

    // Reopen while the old job may still be returning. Only new preview pixels may appear.
    let (reopenedWindow, reopened) = fixture(allowsUpgrade: true)
    defer { reopenedWindow.contentView = nil }
    reopened.zoom(by: 2, anchoredAt: reopened.imageFrame.origin)
    try await waitForZoom { await probe.requests.count == 6 }
    precondition(latest.displayedRasterSize == basePixels && latest.imageFrame == beforeTheme,
                 "Theme cancellation installed stale pixels or changed pan/zoom")
    await probe.complete()
    try await waitForZoom { reopened.displayedRasterSize.improves(on: basePixels) }
}
