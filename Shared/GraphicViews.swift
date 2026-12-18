import AppKit

private enum GraphicChrome {
    static let inset: CGFloat = 8
    static let buttonSize: CGFloat = 28
    static let toolbarHeight = buttonSize + inset * 2

    /// Keep the native button and tint without paying the first system-symbol
    /// lookup on the main thread as the first visible graphic arrives.
    @MainActor static let expandIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 16, height: 15), flipped: true, drawingHandler: drawExpandIcon)
        image.isTemplate = true
        return image
    }()

    private static func drawExpandIcon(_ rect: NSRect) -> Bool {
        guard let context = NSGraphicsContext.current?.cgContext else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(gray: 0, alpha: 1)
        context.setLineWidth(1.25)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for direction in [CGFloat(-1), 1] {
            let tip = NSPoint(x: rect.midX + 5.5 * direction, y: rect.midY + 5.5 * direction)
            let inner = NSPoint(x: rect.midX + direction, y: rect.midY + direction)
            context.move(to: NSPoint(x: inner.x, y: tip.y))
            context.addLine(to: tip)
            context.addLine(to: NSPoint(x: tip.x, y: inner.y))
            context.move(to: tip)
            context.addLine(to: inner)
        }
        context.strokePath()
        return true
    }

    @MainActor static func button(image: NSImage?, label: String) -> NSButton {
        let button = NSButton()
        button.setButtonType(.momentaryPushIn)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = image
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = label
        button.setAccessibilityLabel(label)
        return button
    }

    static func buttonFrame(in bounds: NSRect) -> NSRect {
        let side = min(buttonSize, bounds.width, bounds.height)
        let trailing = min(inset, (bounds.width - side) / 2)
        let top = min(inset, (bounds.height - side) / 2)
        return NSRect(x: bounds.maxX - trailing - side, y: bounds.minY + top, width: side, height: side)
    }
}

private func fittedGraphicSize(_ natural: NSSize, in available: NSSize, allowUpscaling: Bool) -> NSSize {
    guard natural.width.isFinite, natural.height.isFinite, natural.width > 0, natural.height > 0,
          available.width > 0, available.height > 0 else { return .zero }
    let fit = min(available.width / natural.width, available.height / natural.height)
    let scale = allowUpscaling ? fit : min(1, fit)
    return NSSize(width: natural.width * scale, height: natural.height * scale)
}

// Draw the bounded source image directly instead of making a backing view the
// size of the zoomed image. Both hosts use flipped AppKit coordinates.
@MainActor private func drawGraphic(_ image: CGImage, in rect: NSRect) {
    guard !rect.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
    context.saveGState()
    context.translateBy(x: rect.minX, y: rect.maxY)
    context.scaleBy(x: 1, y: -1)
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(origin: .zero, size: rect.size))
    context.restoreGState()
}

final class GraphicView: NSView {
    var onExpand: (() -> Void)?
    let imageFrame: NSRect
    private let image: CGImage?
    private let panel: NSRect

    override var isFlipped: Bool { true }

    private static let maximumImageHeight: CGFloat = 420

    private static func usesSeparateToolbar(at width: CGFloat) -> Bool {
        width < GraphicChrome.toolbarHeight * 2 + 32
    }

    static func imageBounds(forWidth width: CGFloat) -> CGSize {
        let side = usesSeparateToolbar(at: width) ? GraphicChrome.inset : GraphicChrome.toolbarHeight
        return CGSize(width: max(0, width - 2 * side), height: maximumImageHeight)
    }

    init(width: CGFloat, graphic: RenderedGraphic?, placeholderHeight: CGFloat = 140) {
        let width = max(0, width)
        let spacingBelow: CGFloat = 12
        let inset = GraphicChrome.inset
        image = graphic?.image
        let panelRect: NSRect

        if let graphic {
            // Keep the content centered with equal gutters. On very narrow
            // columns give the button its own row rather than crowd the image.
            let separateToolbar = Self.usesSeparateToolbar(at: width)
            let size = fittedGraphicSize(graphic.size, in: Self.imageBounds(forWidth: width), allowUpscaling: false)
            let row = separateToolbar ? size.height : max(GraphicChrome.buttonSize, size.height)
            let above = separateToolbar ? GraphicChrome.toolbarHeight : inset
            panelRect = NSRect(x: 0, y: 0, width: width, height: ceil(above + row + inset))
            imageFrame = NSRect(x: (width - size.width) / 2, y: above + (row - size.height) / 2,
                                width: size.width, height: size.height)
        } else {
            let estimate = placeholderHeight.isFinite ? placeholderHeight : 140
            let height = min(Self.maximumImageHeight + GraphicChrome.toolbarHeight + inset + spacingBelow,
                             max(GraphicChrome.toolbarHeight, estimate))
            panelRect = NSRect(x: 0, y: 0, width: width, height: height - spacingBelow)
            imageFrame = .zero
        }
        panel = panelRect
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: panelRect.height + spacingBelow))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(graphic?.label ?? "Rendering graphic")
        if graphic != nil {
            let expand = GraphicChrome.button(image: GraphicChrome.expandIcon, label: "Expand graphic")
            expand.target = self
            expand.action = #selector(expandGraphic)
            expand.frame = GraphicChrome.buttonFrame(in: panelRect)
            addSubview(expand)
        }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    @objc private func expandGraphic() { onExpand?() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.035).setFill()
        NSBezierPath(roundedRect: panel, xRadius: 8, yRadius: 8).fill()
        if let image, imageFrame.intersects(dirtyRect) {
            drawGraphic(image, in: imageFrame)
        } else if image == nil, !panel.isEmpty {
            let label = "Rendering graphic…" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            let size = label.size(withAttributes: attributes)
            if size.width + 2 * GraphicChrome.inset <= panel.width {
                label.draw(at: NSPoint(x: panel.midX - size.width / 2, y: panel.midY - size.height / 2),
                           withAttributes: attributes)
            }
        }
    }
}

/// Keep one high-resolution result in flight until the MainActor admits or discards it.
/// While busy, keep only the latest pending preview, never a queue of zoom jobs.
@MainActor private final class GraphicUpgradeLane {
    static let shared = GraphicUpgradeLane()
    private var isBusy = false
    private var pending: (owner: UUID, start: @MainActor () -> Void, superseded: @MainActor () -> Void)?

    func submit(owner: UUID, start: @escaping @MainActor () -> Void, superseded: @escaping @MainActor () -> Void) {
        if isBusy {
            let displaced = pending
            pending = (owner, start, superseded)
            displaced?.superseded()
        } else {
            isBusy = true
            start()
        }
    }

    func cancelPending(owner: UUID) {
        if pending?.owner == owner { pending = nil }
    }

    func finish() {
        let next = pending
        pending = nil
        if let next { next.start() } else { isBusy = false }
    }
}

final class GraphicPreview: NSView {
    typealias UpgradeRenderer = @Sendable (GraphicUpgradeRequest) async -> RenderedGraphic?

    var onClose: (() -> Void)?
    private let graphic: RenderedGraphic
    private let closeButton: NSButton
    private let resolutionRecipe: GraphicRecipe?
    private let resolutionDebounce: Duration
    private let renderResolution: UpgradeRenderer
    private let overlayID = UUID()
    private var resolutionClosed = false
    private var demandSerial: UInt64 = 0
    private var requestedPixels: GraphicRasterSize?
    private var retryOnGesture = false
    private var debounceTask: Task<Void, Never>?
    private var resolutionTask: Task<Void, Never>?
    private var upgradeKey: GraphicUpgradeKey?
    private var zoomFactor: CGFloat = 1
    private var pan = NSPoint.zero
    private var dragLocation: NSPoint?
    private(set) var imageFrame = NSRect.zero
    var viewport: NSRect {
        let margin = min(12, bounds.width / 4)
        let top = min(GraphicChrome.toolbarHeight, bounds.height)
        return NSRect(x: bounds.minX + margin, y: bounds.minY + top,
                      width: bounds.width - 2 * margin, height: max(0, bounds.height - top - 12))
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(frame: NSRect, graphic: RenderedGraphic, allowsResolutionUpgrade: Bool = false,
         resolutionDebounce: Duration = .milliseconds(150), renderResolution: UpgradeRenderer? = nil) {
        self.graphic = graphic
        resolutionRecipe = allowsResolutionUpgrade ? graphic.recipe : nil
        self.resolutionDebounce = resolutionDebounce
        self.renderResolution = renderResolution ?? { await Self.renderNativeUpgrade($0) }
        closeButton = GraphicChrome.button(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil),
                                          label: "Close preview")
        super.init(frame: frame)
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Graphic preview: \(graphic.label)")
        setAccessibilityHelp("Scroll or pinch to zoom. Drag to pan. Double-click to fit. Press Escape to close.")
        closeButton.toolTip = "Close preview (Esc)"
        closeButton.target = self
        closeButton.action = #selector(closePreview)
        closeButton.frame = GraphicChrome.buttonFrame(in: bounds)
        addSubview(closeButton)
        updateImageFrame()
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    nonisolated private static func renderNativeUpgrade(_ request: GraphicUpgradeRequest) async -> RenderedGraphic? {
        await GraphicWorker.shared.renderUpgrade(request)
    }

    override func layout() {
        super.layout()
        closeButton.frame = GraphicChrome.buttonFrame(in: bounds)
        updateImageFrame()
        updateResolutionDemand()
        window?.invalidateCursorRects(for: self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { clearResolutionUpgrade() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateResolutionDemand()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateResolutionDemand()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if resolutionRecipe?.dark == isDark { updateResolutionDemand() }
        else { clearResolutionUpgrade() }
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    private var cachedUpgrade: RenderedGraphic? {
        upgradeKey.flatMap { GraphicCache.shared.cachedUpgrade(for: $0) }
    }

    var displayedRasterSize: GraphicRasterSize { cachedUpgrade?.rasterSize ?? graphic.rasterSize }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        guard imageFrame.intersects(dirtyRect), viewport.intersects(dirtyRect) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: viewport).addClip()
        drawGraphic(cachedUpgrade?.image ?? graphic.image, in: imageFrame)
        NSGraphicsContext.restoreGraphicsState()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(viewport, cursor: .openHand)
    }

    private func updateImageFrame() {
        let viewport = self.viewport
        let fit = fittedGraphicSize(graphic.size, in: viewport.size, allowUpscaling: true)
        let size = NSSize(width: fit.width * zoomFactor, height: fit.height * zoomFactor)
        // Drag at any zoom, even the initial fit. Keep part of the graphic
        // reachable when panning beyond an edge.
        let limitX = (size.width + viewport.width) / 2 - min(56, size.width / 2, viewport.width / 2)
        let limitY = (size.height + viewport.height) / 2 - min(56, size.height / 2, viewport.height / 2)
        pan.x = min(limitX, max(-limitX, pan.x))
        pan.y = min(limitY, max(-limitY, pan.y))
        let frame = NSRect(x: viewport.midX - size.width / 2 + pan.x, y: viewport.midY - size.height / 2 + pan.y,
                           width: size.width, height: size.height)
        if frame != imageFrame {
            imageFrame = frame
            needsDisplay = true
        }
    }

    private func cancelResolutionDemand() {
        demandSerial &+= 1
        retryOnGesture = false
        debounceTask?.cancel()
        debounceTask = nil
        resolutionTask?.cancel()
        resolutionTask = nil
        GraphicUpgradeLane.shared.cancelPending(owner: overlayID)
    }

    private func removeCachedUpgrade() {
        guard let upgradeKey else { return }
        GraphicCache.shared.removeUpgrade(for: upgradeKey)
        self.upgradeKey = nil
        needsDisplay = true
    }

    private func clearResolutionUpgrade() {
        guard resolutionRecipe != nil else { return }
        cancelResolutionDemand()
        requestedPixels = nil
        removeCachedUpgrade()
    }

    func cancelResolutionUpgrade() {
        resolutionClosed = true
        clearResolutionUpgrade()
    }

    private func updateResolutionDemand(debounceAgain: Bool = false) {
        guard let recipe = resolutionRecipe, !resolutionClosed, let window, recipe.dark == isDark else { return }
        let target = GraphicRasterSize.previewTarget(logicalSize: graphic.size, displayedSize: imageFrame.size,
                                                      backingScale: window.backingScaleFactor, baseline: graphic.rasterSize)
        // Delay sleeping work when the gesture continues within one bucket. Only a new
        // gesture can retry work displaced by another preview, cache eviction or memory pressure.
        let current = cachedUpgrade
        let lostUpgrade = upgradeKey != nil && current == nil
        let retry = resolutionTask == nil && (retryOnGesture || lostUpgrade)
        guard target != requestedPixels || (debounceAgain && (debounceTask != nil || retry)) else { return }
        cancelResolutionDemand()
        requestedPixels = target
        guard let target else { removeCachedUpgrade(); return }
        if lostUpgrade { upgradeKey = nil }
        if let current, !target.improves(on: current.rasterSize) { return }

        let serial = demandSerial
        let epoch = GraphicCache.shared.pressureEpoch
        let delay = resolutionDebounce
        debounceTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self, self.demandSerial == serial else { return }
            self.debounceTask = nil
            guard self.admitsResolutionDemand(serial: serial, epoch: epoch) else { return }
            let lane = GraphicUpgradeLane.shared
            lane.submit(owner: self.overlayID, start: { [weak self] in
                guard let self, self.admitsResolutionDemand(serial: serial, epoch: epoch) else {
                    lane.finish()
                    return
                }
                self.startResolutionUpgrade(recipe: recipe, target: target, serial: serial, epoch: epoch)
            }, superseded: { [weak self] in
                guard let self, self.demandSerial == serial else { return }
                self.retryOnGesture = true
            })
        }
    }

    private func admitsResolutionDemand(serial: UInt64, epoch: UInt64) -> Bool {
        guard demandSerial == serial else { return false }
        guard GraphicCache.shared.pressureEpoch == epoch else {
            retryOnGesture = true
            return false
        }
        return true
    }

    private func startResolutionUpgrade(recipe: GraphicRecipe, target: GraphicRasterSize, serial: UInt64, epoch: UInt64) {
        let request = GraphicUpgradeRequest(recipe: recipe, logicalSize: graphic.size, target: target)
        let render = renderResolution
        let key = GraphicUpgradeKey(overlay: overlayID, target: target)
        resolutionTask = Task(priority: .utility) { [weak self] in
            defer { GraphicUpgradeLane.shared.finish() }
            guard !Task.isCancelled else { return }
            guard self?.admitsResolutionDemand(serial: serial, epoch: epoch) == true else {
                if self?.demandSerial == serial { self?.resolutionTask = nil }
                return
            }
            let result = await render(request)
            guard !Task.isCancelled, let self, self.demandSerial == serial else { return }
            self.resolutionTask = nil
            guard self.admitsResolutionDemand(serial: serial, epoch: epoch),
                  let result, result.size == request.logicalSize, result.rasterSize == target,
                  GraphicCache.shared.cacheUpgrade(result, for: key) else { return }
            if self.upgradeKey != key { self.removeCachedUpgrade() }
            self.upgradeKey = key
            self.needsDisplay = true
        }
    }

    func fit() {
        zoomFactor = 1
        pan = .zero
        updateImageFrame()
        updateResolutionDemand()
    }

    // Shared by wheel and pinch. Keep the image point at the pointer fixed
    // as far as the viewport edges allow.
    func zoom(by factor: CGFloat, anchoredAt point: NSPoint) {
        guard factor.isFinite, factor > 0, point.x.isFinite, point.y.isFinite, !viewport.isEmpty else { return }
        let next = min(8, max(0.25, zoomFactor * factor))
        guard next != zoomFactor else {
            if factor != 1 { updateResolutionDemand(debounceAgain: true) }
            return
        }
        let ratio = next / zoomFactor
        let x = min(viewport.maxX, max(viewport.minX, point.x)) - viewport.midX
        let y = min(viewport.maxY, max(viewport.minY, point.y)) - viewport.midY
        pan.x = x - (x - pan.x) * ratio
        pan.y = y - (y - pan.y) * ratio
        zoomFactor = next
        updateImageFrame()
        updateResolutionDemand(debounceAgain: true)
    }

    override func scrollWheel(with event: NSEvent) {
        // Consume even horizontal, inertial and clamped events; none should
        // reach the reader's scroll view behind the preview.
        guard event.momentumPhase.isEmpty else { return }
        let delta = min(40, max(-40, event.scrollingDeltaY))
        let rate: CGFloat = event.hasPreciseScrollingDeltas ? 0.012 : 0.16
        zoom(by: exp(delta * rate), anchoredAt: convert(event.locationInWindow, from: nil))
    }

    override func magnify(with event: NSEvent) {
        zoom(by: max(0.1, 1 + event.magnification), anchoredAt: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        dragLocation = nil
        guard viewport.contains(point) else { return }
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            fit()
        } else {
            dragLocation = point
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let last = dragLocation else { return }
        let point = convert(event.locationInWindow, from: nil)
        pan.x += point.x - last.x
        pan.y += point.y - last.y
        dragLocation = point
        updateImageFrame()
    }

    override func mouseUp(with event: NSEvent) { dragLocation = nil }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(nil) } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { closePreview() }

    @objc private func closePreview() {
        cancelResolutionUpgrade()
        onClose?()
    }
}
