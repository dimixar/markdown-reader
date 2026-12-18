import AppKit
import ImageIO

@MainActor func testImageIntegration() async throws {
    // The parser only classifies one complete paragraph. In particular it
    // must not read a target from a snippet, link, table, or paragraph tail.
    func parse(_ raw: String, continuation: Bool = false) -> ParsedBlock {
        let source = MarkdownSource(data: Data(raw.utf8))
        let block = Block(range: 0..<source.data.count, kind: .paragraph, isContinuation: continuation)
        return ParsedBlock(block, source: source, references: [:])
    }
    let raw = "![Photo](figures/a%20b.png)"
    precondition(parse(raw).localImage?.destination == "figures/a%20b.png")
    precondition(parse(" ![](<some path/a.png>)\r\n").localImage?.alt == "Image")
    for input in ["prefix " + raw, raw + " after", raw + "\n" + raw, raw + raw, "`" + raw + "`",
                  "[" + raw + "](other.md)", "![Photo][id]", "![Photo](a.png \"title\")", "![](a.png\n)"] {
        precondition(parse(input).localImage == nil)
    }
    precondition(parse(raw, continuation: true).localImage == nil)

    let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let document = folder.appendingPathComponent("image-integration.md")
    let image = folder.appendingPathComponent("sample chart.png")
    let other = folder.appendingPathComponent("image-replacement.md")
    let late = folder.appendingPathComponent("late-chart-\(UUID().uuidString).png")
    let absent = folder.appendingPathComponent("absent-chart-\(UUID().uuidString).png")
    let frame = NSRect(x: 0, y: 0, width: 820, height: 720)
    let app = ReaderView(frame: frame, host: .application)
    let quickLook = PreviewViewController()
    let preview = quickLook.view as! ReaderView
    defer {
        app.cancel()
        preview.cancel()
        for file in [document, image, other, late] { try? FileManager.default.removeItem(at: file) }
    }
    let ctx = CGContext(data: nil, width: 360, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(red: 0, green: 0.3, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 360, height: 120))
    let encoder = CGImageDestinationCreateWithURL(image as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(encoder, ctx.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(encoder))
    let documentText = """
    ![A chart](sample%20chart.png)

    The following paragraph.

    ![Remote](https://example.invalid/never.png)

    ![Absolute](<\(image.path)>)

    ![Missing](no-such-chart.jpg)

    Embedded ![Chart](sample%20chart.png) stays text.

    """ + String(repeating: "\nMore text.\n", count: 60)
    try Data(documentText.utf8).write(to: document)
    try Data("# Replacement\n".utf8).write(to: other)
    func blocks(_ reader: ReaderView) -> [BlockView] {
        (reader.subviews.first as! NSScrollView).documentView!.subviews.compactMap { $0 as? BlockView }
    }
    func text(_ string: String, in reader: ReaderView) -> NSTextView? {
        blocks(reader).compactMap { $0.subviews.first as? NSTextView }.first { $0.string == string }
    }
    func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        preconditionFailure("Image integration failed to settle")
    }
    try await quickLook.preparePreviewOfFile(at: document)
    precondition(!preview.allowsLocalImages && text("A chart", in: preview)?.isSelectable == true)
    precondition(blocks(preview).allSatisfy { $0.graphicView == nil && !$0.awaitingGraphic })
    try await app.load(document)
    precondition(app.allowsLocalImages)
    let scroll = app.subviews.first as! NSScrollView
    let alt = text("A chart", in: app)!
    let anchor = text("The following paragraph.", in: app)!.superview!
    alt.setSelectedRange(NSRange(location: 0, length: 1))
    scroll.contentView.scroll(to: NSPoint(x: 0, y: alt.superview!.frame.minY + 2))
    let initial = anchor.frame.minY - scroll.contentView.bounds.minY
    // Ensure subsequent candidates have completed while the chart is selected.
    try await waitFor {
        blocks(app).filter(\.awaitingGraphic).count == 1 && (alt.superview as? BlockView)?.awaitingGraphic == true
    }
    precondition(alt.superview?.superview != nil && alt.selectedRange().length == 1)
    alt.setSelectedRange(NSRange(location: 0, length: 0))
    try await waitFor { !blocks(app).contains(where: \.awaitingGraphic) }
    let graphics = blocks(app).compactMap(\.graphicView)
    precondition(graphics.count == 1 && graphics[0].accessibilityLabel() == "A chart")
    precondition(graphics[0].imageFrame.height > 0 && abs(graphics[0].imageFrame.width / graphics[0].imageFrame.height - 3) < 0.05)
    precondition(abs(anchor.frame.minY - scroll.contentView.bounds.minY - initial) <= 1)
    for label in ["Remote", "Absolute", "Missing"] { precondition(text(label, in: app)?.isSelectable == true) }
    precondition(blocks(preview).allSatisfy { $0.graphicView == nil && !$0.awaitingGraphic })
    graphics[0].subviews.compactMap { $0 as? NSButton }.first!.performClick(nil)
    let expanded = app.subviews.compactMap { $0 as? GraphicPreview }.first!
    expanded.cancelOperation(nil)
    try await app.load(document)
    try await app.load(other)
    try await Task.sleep(for: .milliseconds(60))
    precondition(text("Replacement", in: app) != nil && blocks(app).allSatisfy { $0.graphicView == nil })
    app.cancel()
    precondition(!app.allowsLocalImages)

    // Adjacent cache hits can finish while a previous image is crossing the
    // viewport worker. Every label must retain its own admission receipt.
    let stack = (1...4).map { "![Chart \($0)](./sample%20chart.png)\n\n" }.joined()
    try Data(stack.utf8).write(to: document)
    try await app.load(document)
    try await waitFor { blocks(app).compactMap(\.graphicView).count == 4 }
    let labels = blocks(app).compactMap { $0.graphicView?.accessibilityLabel() }.sorted()
    precondition(labels == ["Chart 1", "Chart 2", "Chart 3", "Chart 4"])
    app.cancel()

    let retryDocument = "![Late chart](\(late.lastPathComponent))\n\n![Still missing](\(absent.lastPathComponent))\n\n"
        + String(repeating: "Filler paragraph.\n\n", count: 160) + "# Far target\n"
    try Data(retryDocument.utf8).write(to: document)
    let originalAttempts = app.localImageOpenAttempts
    try await app.load(document)
    try await waitFor {
        app.isIndexComplete && text("Late chart", in: app)?.isSelectable == true
            && text("Still missing", in: app)?.isSelectable == true && !blocks(app).contains(where: \.awaitingGraphic)
    }
    let firstAlt = text("Late chart", in: app)!
    let firstAltBlock = firstAlt.superview!
    precondition(app.localImageOpenAttempts == originalAttempts + 2)
    try FileManager.default.copyItem(at: image, to: late)
    // The asset now exists, but small movements and time spent in the same
    // mounted fallback are not grounds for retrying or polling.
    for y in [12.0, 0, 16, 0] { scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); await Task.yield() }
    try await Task.sleep(for: GraphicPipeline.localMissingRetryDelay)
    precondition(text("Late chart", in: app) === firstAlt && app.localImageOpenAttempts == originalAttempts + 2)

    func moveAway() async throws {
        app.jump(to: "far-target")
        try await waitFor { text("Far target", in: app) != nil && text("Still missing", in: app) == nil }
    }
    func returnToImages() async throws {
        app.jump(to: "")
        try await waitFor {
            blocks(app).contains { $0.graphicView?.accessibilityLabel() == "Late chart" }
                && text("Still missing", in: app)?.isSelectable == true && !blocks(app).contains(where: \.awaitingGraphic)
        }
    }
    try await moveAway()
    precondition(firstAltBlock.superview == nil)
    try await returnToImages()
    precondition(app.localImageOpenAttempts == originalAttempts + 4)
    try await moveAway()
    try await returnToImages()
    // Only the now-valid chart reopens to revalidate its cached bitmap.
    precondition(app.localImageOpenAttempts == originalAttempts + 5)

    try await quickLook.preparePreviewOfFile(at: document)
    precondition(preview.localImageOpenAttempts == 0 && text("Late chart", in: preview)?.isSelectable == true)
    precondition(blocks(preview).allSatisfy { $0.graphicView == nil && !$0.awaitingGraphic })
    app.cancel()
    testLiveGraphicLimits()
}

/// Separate live and cache accounting: simulated mounts survive pressure but
/// may not accumulate without bound, even across many documents.
@MainActor private func testLiveGraphicLimits() {
    func bitmap() -> RenderedGraphic {
        let ctx = CGContext(data: nil, width: 2_000, height: 2_000, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return RenderedGraphic(image: ctx.makeImage()!, size: CGSize(width: 720, height: 720), label: "Large")
    }
    let images = (0..<4).map { _ in bitmap() }
    let leases = images.compactMap { GraphicCache.pinNative(.display($0)) }
    precondition(leases.count == 3)
    let cache = GraphicCache.shared
    cache.purgeForMemoryPressure()
    withExtendedLifetime(leases) {
        precondition(cache.snapshot.nativeBytes == 0 && cache.snapshot.liveNativeBytes <= 48 * 1024 * 1024)
        let raw = MarkdownSource(data: Data("x+y".utf8))
        let block = Block(range: 0..<3, kind: .code, graphic: .math)
        let request = BlockPreparation(index: 0, block: block, cached: nil, width: 700, size: 17,
                                       widths: nil, graphic: .display(images[3]))
        guard case .source = request.graphic else { preconditionFailure("Native bitmap live limit bypassed") }
        precondition(request.prepare(source: raw, definitions: [:]).textLayout != nil)
    }
    let mounts = images.compactMap { LocalImageDisplay($0, receipt: UUID()) }
    withExtendedLifetime(mounts) {
        precondition(mounts.count == 2 && cache.snapshot.liveLocalBytes <= 32 * 1024 * 1024)
    }
}
