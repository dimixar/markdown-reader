import AppKit

private final class GraphicScrollProbe: NSView {
    private(set) var leakedWheels = 0
    override func scrollWheel(with event: NSEvent) { leakedWheels += 1 }
}

/// Check the actual vector mask at both backing scales.
@MainActor func testTemplateIcon(_ button: NSButton, check: ((Int, Int) -> Bool) -> Void) {
    let image = button.image!
    precondition(image.isTemplate && button.contentTintColor == .secondaryLabelColor)
    for scale in [1, 2] {
        let width = Int(image.size.width) * scale, height = Int(image.size.height) * scale
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(origin: .zero, size: image.size), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let rgba = context.data!.assumingMemoryBound(to: UInt8.self)
        func ink(_ x: Int, _ y: Int) -> Bool {
            for dy in 0..<scale {
                let offset = (y * scale + dy) * width + x * scale
                for dx in 0..<scale where rgba[(offset + dx) * 4 + 3] > 80 { return true }
            }
            return false
        }
        check(ink)
    }
}

@MainActor private func testExpandIcon(_ button: NSButton) {
    precondition(button.frame.size == NSSize(width: 28, height: 28))
    testTemplateIcon(button) { ink in
        precondition(ink(2, 2) && ink(6, 2) && ink(2, 6))
        precondition(ink(13, 12) && ink(9, 12) && ink(13, 8))
        precondition(!ink(0, 0) && !ink(7, 7) && !ink(2, 12) && !ink(13, 2))
    }
}

@MainActor
func testGraphicViews() {
    let context = CGContext(data: nil, width: 96, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 0.4, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 96, height: 32))
    let bitmap = context.makeImage()!
    func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.01 }

    let placeholder = GraphicView(width: 420, graphic: nil, placeholderHeight: 105)
    precondition(placeholder.frame.height == 105 && placeholder.imageFrame.isEmpty)
    precondition(!placeholder.subviews.contains { $0 is NSButton })
    precondition(GraphicView(width: 420, graphic: nil).frame.height == 140)

    let math = RenderedGraphic(image: bitmap, size: NSSize(width: 48, height: 16), label: "Math: x + y")
    let inline = GraphicView(width: 420, graphic: math)
    let expand = inline.subviews.compactMap { $0 as? NSButton }.first!
    precondition(expand.image != nil && expand.imagePosition == .imageOnly && !expand.isHidden)
    precondition(expand.toolTip == "Expand graphic" && expand.accessibilityLabel() == "Expand graphic")
    testExpandIcon(expand)
    precondition(inline.accessibilityLabel() == math.label)
    precondition(inline.imageFrame.size == math.size && inline.imageFrame.midX == inline.bounds.midX)
    precondition(!expand.frame.intersects(inline.imageFrame) && inline.frame.height < 65)
    var expands = 0
    inline.onExpand = { expands += 1 }
    expand.performClick(nil)
    precondition(expands == 1)

    let tall = RenderedGraphic(image: bitmap, size: NSSize(width: 120, height: 1_200), label: "Tall diagram")
    let bounded = GraphicView(width: 420, graphic: tall)
    precondition(bounded.imageFrame.height < tall.size.height && bounded.frame.height < 500)
    precondition(near(bounded.imageFrame.width / bounded.imageFrame.height, 0.1))
    let wide = RenderedGraphic(image: bitmap, size: NSSize(width: 600, height: 200), label: "Wide diagram")
    for width in [CGFloat(64), 420] {
        let fit = GraphicView(width: width, graphic: wide)
        let button = fit.subviews.compactMap { $0 as? NSButton }.first!
        precondition(fit.bounds.contains(fit.imageFrame) && fit.bounds.contains(button.frame))
        precondition(!fit.imageFrame.intersects(button.frame) && fit.imageFrame.midX == fit.bounds.midX)
        precondition(near(fit.imageFrame.width / fit.imageFrame.height, 3))
    }

    // Exercise native events offscreen with the preview stacked over a scroll view.
    let root = GraphicScrollProbe(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
    let window = NSWindow(contentRect: root.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = root
    defer { window.contentView = nil }
    let scroll = NSScrollView(frame: root.bounds)
    scroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 1_000))
    root.addSubview(scroll)
    let preview = GraphicPreview(frame: root.bounds, graphic: math)
    root.addSubview(preview)
    let close = preview.subviews.compactMap { $0 as? NSButton }.first!
    let viewport = preview.viewport
    let fit = preview.imageFrame
    precondition(preview.isOpaque && preview.acceptsFirstResponder)
    precondition(preview.accessibilityLabel()?.contains(math.label) == true)
    precondition(close.image != nil && close.imagePosition == .imageOnly && close.accessibilityLabel() == "Close preview")
    precondition(!close.frame.intersects(viewport))
    precondition(near(fit.width, viewport.width) && fit.width > math.size.width && fit.height <= viewport.height)
    precondition(near(fit.midX, viewport.midX) && near(fit.midY, viewport.midY))

    let anchor = NSPoint(x: fit.midX + 30, y: fit.midY - 20)
    let hit = root.hitTest(preview.convert(anchor, to: root.superview))
    precondition(hit === preview)
    func mouse(_ type: NSEvent.EventType, at point: NSPoint, clicks: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: preview.convert(point, to: nil), modifierFlags: [],
                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                           eventNumber: 1, clickCount: clicks, pressure: 1)!
    }

    preview.mouseDown(with: mouse(.leftMouseDown, at: anchor))
    let shift = NSPoint(x: anchor.x + 8, y: anchor.y + 6)
    preview.mouseDragged(with: mouse(.leftMouseDragged, at: shift))
    preview.mouseUp(with: mouse(.leftMouseUp, at: shift))
    precondition(near(preview.imageFrame.midX, fit.midX + 8) && near(preview.imageFrame.midY, fit.midY + 6))
    preview.fit()
    preview.zoom(by: 3, anchoredAt: anchor)
    let zoomed = preview.imageFrame
    precondition(near(zoomed.width, fit.width * 3) && near(zoomed.height, fit.height * 3))
    precondition(near((anchor.x - fit.minX) * 3, anchor.x - zoomed.minX))
    precondition(near((anchor.y - fit.minY) * 3, anchor.y - zoomed.minY))

    preview.mouseDown(with: mouse(.leftMouseDown, at: anchor))
    let offset = NSPoint(x: anchor.x + 14, y: anchor.y + 20)
    preview.mouseDragged(with: mouse(.leftMouseDragged, at: offset))
    precondition(near(preview.imageFrame.minX, zoomed.minX + 14))
    precondition(near(preview.imageFrame.minY, zoomed.minY + 20))
    let beyond = NSPoint(x: 9_000, y: -9_000)
    preview.mouseDragged(with: mouse(.leftMouseDragged, at: beyond))
    precondition(preview.imageFrame.intersection(viewport).width >= 55 && preview.imageFrame.intersection(viewport).height >= 55)
    preview.mouseUp(with: mouse(.leftMouseUp, at: beyond))
    let clamped = preview.imageFrame
    preview.mouseDragged(with: mouse(.leftMouseDragged, at: anchor))
    precondition(preview.imageFrame == clamped)

    preview.mouseDown(with: mouse(.leftMouseDown, at: anchor, clicks: 2))
    precondition(preview.imageFrame == fit)
    let position = scroll.contentView.bounds.origin
    func wheel(_ y: Int32, _ x: Int32 = 0) -> NSEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                            wheel1: y, wheel2: x, wheel3: 0)!
        return NSEvent(cgEvent: event)!
    }
    hit?.scrollWheel(with: wheel(2))
    precondition(preview.imageFrame.width > fit.width)
    let afterWheel = preview.imageFrame
    hit?.scrollWheel(with: wheel(0, 3))
    precondition(preview.imageFrame == afterWheel)
    precondition(scroll.contentView.bounds.origin == position && root.leakedWheels == 0)

    preview.zoom(by: 1_000, anchoredAt: anchor)
    precondition(near(preview.imageFrame.width, fit.width * 8))
    preview.zoom(by: 0.001, anchoredAt: anchor)
    precondition(near(preview.imageFrame.width, fit.width / 4))
    preview.fit()
    hit?.scrollWheel(with: wheel(-2))
    precondition(preview.imageFrame.width < fit.width && root.leakedWheels == 0)
    preview.fit()

    preview.setFrameSize(NSSize(width: 400, height: 300))
    preview.needsLayout = true
    preview.layoutSubtreeIfNeeded()
    precondition(preview.imageFrame.width < fit.width && near(preview.imageFrame.width, preview.viewport.width))
    precondition(near(preview.imageFrame.midY, preview.viewport.midY))

    var closes = 0
    preview.onClose = { closes += 1 }
    close.performClick(nil)
    precondition(closes == 1)
    let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
                                  charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)!
    preview.keyDown(with: escape)
    precondition(closes == 2)
}
