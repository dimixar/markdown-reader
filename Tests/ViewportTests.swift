import AppKit

/// Hold the final handoff, not the scanner or first paint. Releasing before
/// the producer gets here also works, with no delay assumptions in the test.
private func publicationGate() -> (wait: @Sendable () async -> Void, release: () -> Void) {
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    let wait: @Sendable () async -> Void = {
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
    }
    return (wait, { continuation.finish() })
}

@MainActor
func testViewportScheduling() async throws {
    let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let url = directory.appendingPathComponent("viewport-scheduling.md")
    let replacement = directory.appendingPathComponent("viewport-successor.md")
    defer {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: replacement)
    }
    let reader = ReaderView(frame: NSRect(x: 0, y: 0, width: 820, height: 600), host: .application)
    defer { reader.cancel() }
    let scroll = reader.subviews.first as! NSScrollView
    let page = scroll.documentView!
    var viewport: NSRect { scroll.contentView.bounds }
    var message: String? {
        reader.subviews.compactMap { $0 as? NSTextField }.first { !$0.isHidden }?.stringValue
    }
    func visible(_ value: String) -> Bool {
        page.subviews.contains { $0.frame.intersects(viewport) && ($0.subviews.first as? NSTextView)?.string == value }
    }
    // Record exactly what an explicit open would ask the window to reload.
    func reopen(_ fragment: String? = nil) -> [String?] {
        var retries: [String?] = []
        reader.reopen(fragment: fragment) { retries.append($0) }
        return retries
    }
    func covered() -> Bool {
        var y = max(32, viewport.minY)
        for frame in page.subviews.map(\.frame).sorted(by: { $0.minY < $1.minY }) where frame.minY <= y + 1 {
            y = max(y, frame.maxY)
        }
        return y >= min(viewport.maxY, page.bounds.maxY - 32) - 1
    }
    func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        preconditionFailure("Viewport did not settle")
    }

    for text in ["", "\n[doc]: https://example.org/\n"] {
        try Data(text.utf8).write(to: url)
        try await reader.load(url)
        precondition(reader.isIndexComplete && page.subviews.isEmpty && message != nil)
    }
    // Empty non-EOF batches are not empty documents, even across several windows.
    let blanks = String(repeating: "\n", count: 300_000)
    try Data((blanks + "# First visible\n").utf8).write(to: url)
    try await reader.load(url)
    precondition(visible("First visible") && reader.isIndexComplete && message == nil)

    // The discovery handoff must preserve early definitions and distinguish
    // true all-invisible EOF from a late first readable block.
    let definitions = "[doc]: /first\n" + String(repeating: "[doc]: /later\n", count: 10_000)
    try Data(definitions.utf8).write(to: url)
    try await reader.load(url)
    precondition(reader.isIndexComplete && page.subviews.isEmpty && message?.contains("no visible") == true)
    try Data((definitions + blanks + "[Late][doc]\n").utf8).write(to: url)
    try await reader.load(url)
    let late = page.subviews.first?.subviews.first as? NSTextView
    precondition(reader.isIndexComplete && visible("Late") && message == nil)
    precondition((late?.textStorage?.attribute(.link, at: 0, effectiveRange: nil) as? URL)?.path == "/first")

    let code = "```swift\n" + String(repeating: "let number = 1\n", count: 80) + "```\n\n"
    let prose = String(repeating: "A **short** paragraph.\n\n", count: 4_000)
    let title = "# Boundary\n\n"
    let boundary = String(repeating: "\n", count: 128 * 1024 - title.utf8.count) + title + prose
    try Data(boundary.utf8).write(to: url)
    try await reader.load(url)
    precondition(visible("Boundary") && covered(), "A short prefix at a read boundary needs another batch")

    // Even two windows can stop inside a run of non-rendering content.
    // The title should be readable immediately, without pretending it's EOF.
    try Data((title + blanks + prose).utf8).write(to: url)
    try await reader.load(url)
    precondition(visible("Boundary") && !reader.isIndexComplete && message?.contains("Looking") == true)
    precondition(reopen().isEmpty, "An incomplete index isn't a failed document")
    let initialTop = scroll.frame.maxY
    try await waitFor { reader.isIndexComplete && covered() && message == nil }
    precondition(visible("Boundary") && scroll.frame.maxY == initialTop && viewport.minY == 0)

    // A programmatic adjustment must not cancel a queued fragment. An actual
    // user gesture or legacy wheel movement on this scroll view must win.
    try Data((blanks + title + prose + "# Tail\n").utf8).write(to: url)
    let intents: [Notification.Name?] = [nil, NSScrollView.willStartLiveScrollNotification,
                                         NSScrollView.didLiveScrollNotification]
    for intent in intents {
        let gate = publicationGate()
        try await reader.load(url, beforeIndexPublication: gate.wait)
        precondition(visible("Boundary") && !reader.isIndexComplete)
        reader.jump(to: "superseded")
        reader.jump(to: "tail")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 600))
        scroll.reflectScrolledClipView(scroll.contentView)
        if let intent { NotificationCenter.default.post(name: intent, object: scroll) }
        precondition(message == nil)
        gate.release()
        try await waitFor { reader.isIndexComplete && covered() }
        if intent == nil {
            precondition(visible("Tail"))
        } else {
            precondition(!visible("Tail") && viewport.minY > 0 && viewport.minY < page.frame.height / 2)
        }
        precondition(message == nil)
    }
    let miss = publicationGate()
    try await reader.load(url, beforeIndexPublication: miss.wait)
    reader.jump(to: "absent")
    precondition(!reader.isIndexComplete && message == nil)
    let originalY = viewport.minY
    miss.release()
    try await waitFor { reader.isIndexComplete && message != nil }
    precondition(message?.contains("not found") == true && viewport.minY == originalY && visible("Boundary"))
    reader.jump(to: "boundary")
    precondition(message == nil)

    let document = code + prose + code + "# Middle\n\n" + prose + "# End\n"
    try Data(document.utf8).write(to: url)
    try await reader.load(url)
    precondition(covered() && page.subviews.count == 1, "A tall code fragment alone fills the viewport")
    try await waitFor { reader.isIndexComplete && page.subviews.count > 1 }

    // Supersede work during both a reversal and a width/font change. The
    // preceding tall code fragment must not push the target out of view.
    for fraction in [0.15, 0.26, 0.27, 0.25, 0.24, 0.18, 0.7] {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: page.frame.height * fraction))
        scroll.reflectScrolledClipView(scroll.contentView)
        await Task.yield()
    }
    // A settled fling must restore both neighbors even without another tick.
    try await waitFor {
        covered() && page.subviews.contains { $0.frame.maxY <= viewport.minY }
            && page.subviews.contains { $0.frame.minY >= viewport.maxY }
    }
    scroll.contentView.scroll(to: NSPoint(x: 0, y: page.frame.height * 0.1))
    await Task.yield()
    reader.setFrameSize(NSSize(width: 520, height: 600))
    reader.zoom(by: 2)
    reader.jump(to: "middle")
    try await waitFor { visible("Middle") && covered() && page.subviews.contains { $0.frame.maxY <= viewport.minY } }
    precondition(page.subviews.allSatisfy { $0.frame.width <= 520 })
    reader.jump(to: "end")
    try await waitFor { visible("End") && covered() }
    precondition(abs(viewport.maxY - page.frame.height) <= 1)

    // Force a late read of an unmounted fragment after truncation. No stale
    // content, repeated retries or false completion after the failed read.
    let writer = try FileHandle(forWritingTo: url)
    try writer.truncate(atOffset: 0)
    try writer.close()
    reader.jump(to: "middle")
    try await waitFor { message != nil }
    precondition(!reader.isIndexComplete && page.subviews.isEmpty && message?.contains("⌘R") == true)

    // Restore the file. The retry target is outside the opening prefix and
    // differs from the jump that failed. Healthy duplicates never reload.
    try Data(document.utf8).write(to: url)
    let retries = reopen("end")
    precondition(retries == ["end"])
    try await reader.load(url)
    reader.jump(to: retries[0]!)
    try await waitFor { reader.isIndexComplete && visible("End") && covered() }
    precondition(message == nil && reopen().isEmpty && visible("End"))
    let navigation = reopen("middle")
    precondition(navigation.isEmpty)
    try await waitFor { visible("Middle") && covered() }

    // An initial open failure also warrants a retry without a fragment.
    // Supersede that retry; its completion must not poison the new document.
    reader.cancel()
    try FileManager.default.removeItem(at: url)
    do {
        try await reader.load(url)
        preconditionFailure("Missing document opened")
    } catch is SourceFile.ReadError {}
    precondition(message?.contains("⌘R") == true && reopen() == [nil])
    try Data((blanks + document).utf8).write(to: url)
    try Data("# Successor\n".utf8).write(to: replacement)
    var retryStarted = false
    let retry = Task { @MainActor in
        retryStarted = true
        try await reader.load(url)
    }
    while !retryStarted { await Task.yield() }
    retry.cancel()
    try await reader.load(replacement)
    do { try await retry.value } catch is CancellationError {}
    precondition(reader.isIndexComplete && visible("Successor") && message == nil && reopen().isEmpty)

    // Copy-only failures must leave the readable document intact.
    reader.writeCode = { _ in false }
    for (body, reason) in [(Data("test".utf8), "clipboard"), (Data([0xff]), "UTF-8")] {
        try (Data("```\n".utf8) + body + Data("\n```\n".utf8)).write(to: url)
        try await reader.load(url)
        let copy = page.subviews.compactMap { ($0 as? BlockView)?.codeCopyButton }.first!
        copy.performClick(nil)
        try await waitFor { copy.toolTip?.contains(reason) == true }
        precondition(reader.isIndexComplete && message == nil && reopen().isEmpty)
    }

    // Exercise both safety paths with small caps instead of huge test files.
    let limited = "# First\n\n# Second\n\n[ref]: https://example.org/\n\nBody\n"
    try Data(limited.utf8).write(to: url)
    try await reader.load(url, limits: .init(headings: 1, references: 0))
    precondition(reader.isIndexComplete && visible("Body") && visible("Second") && reopen().isEmpty)
    precondition(message?.contains("headings") == true && message?.contains("reference links") == true)
    let warning = message
    reader.jump(to: "second")
    precondition(message?.contains("unavailable") == true && message?.contains("reference links") == true)
    reader.jump(to: "first")
    precondition(message == warning)
    try await reader.load(url, limits: .init(blocks: 2))
    try await waitFor { message?.contains("limit") == true }
    precondition(!reader.isIndexComplete && visible("Second") && !visible("Body") && reopen().isEmpty)
    reader.jump(to: "beyond-the-limit")
    precondition(message?.contains("unavailable") == true && message?.contains("limit") == true)
    reader.cancel()
    precondition(message == nil && page.subviews.isEmpty && !reader.isIndexComplete)

    // Make the early native result win the race with a late reference.
    // Re-parsing must not let that positive cache hit suppress the new TeX.
    let formula = "$a [label] b$foo$\n\n" + prose + "[label]: /x\n"
    try Data(formula.utf8).write(to: url)
    let mathGate = publicationGate()
    try await reader.load(url, beforeIndexPublication: mathGate.wait)
    func equation(_ label: String, linked: Bool) -> Bool {
        for block in page.subviews where block.frame.intersects(viewport) {
            guard let text = block.subviews.first as? NSTextView, let storage = text.textStorage else { continue }
            var equationLabel: String?
            var hasLink = false
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attributes, _, _ in
                if let attachment = attributes[.attachment] as? EquationAttachment {
                    equationLabel = attachment.graphic.label
                }
                if (attributes[.link] as? URL)?.path == "/x" { hasLink = true }
            }
            if equationLabel == "Equation: " + label && hasLink == linked { return true }
        }
        return false
    }
    try await waitFor { equation("a [label] b", linked: false) }
    precondition(!reader.isIndexComplete)
    mathGate.release()
    try await waitFor { reader.isIndexComplete && equation("foo", linked: true) }

    // Keep the viewport moving by more than the prefetch threshold while
    // both equations remain on screen. Visible math must not wait for idle.
    let math = prose + "# Equations\n\nInline $x^2$.\n\n$$x^2$$\n\n" + prose
    try Data(math.utf8).write(to: url)
    try await reader.load(url)
    try await waitFor { reader.isIndexComplete }
    reader.jump(to: "equations")
    let targetY = viewport.minY
    var reverse = false
    try await waitFor {
        reverse.toggle()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: targetY - (reverse ? 240 : 0)))
        let blocks = page.subviews.compactMap { $0 as? BlockView }.filter { $0.frame.intersects(viewport) }
        return blocks.contains { $0.graphicView?.imageFrame.isEmpty == false }
            && blocks.contains { ($0.subviews.first as? NSTextView)?.string == "Inline \u{FFFC}." }
    }
    reader.cancel()

    // Start the old preview on this actor before replacing it. A canceled
    // continuation must never clear the successor's document or index state.
    try Data(document.utf8).write(to: url)
    let preview = PreviewViewController()
    let next = preview.view as! ReaderView
    // Dismiss a live preview while its deferred prefetch is still pending.
    try await preview.preparePreviewOfFile(at: url)
    let nextScroll = next.subviews.first as! NSScrollView
    nextScroll.contentView.scroll(to: NSPoint(x: 0, y: 1_000))
    preview.viewDidDisappear()
    try await Task.sleep(for: .milliseconds(70))
    precondition(!next.isIndexComplete && nextScroll.documentView!.subviews.isEmpty)

    var started = 0
    var obsolete: [Task<Void, Error>] = []
    for i in 0..<12 {
        let old = Task { @MainActor in
            started += 1
            try await preview.preparePreviewOfFile(at: url)
        }
        while started <= i { await Task.yield() }
        if i.isMultiple(of: 2) { old.cancel() }
        obsolete.append(old)
    }
    try await preview.preparePreviewOfFile(at: replacement)
    for old in obsolete {
        do { try await old.value } catch is CancellationError {}
    }
    let nextPage = (next.subviews.first as! NSScrollView).documentView!
    precondition(next.isIndexComplete && nextPage.subviews.count == 1)
    precondition((nextPage.subviews.first?.subviews.first as? NSTextView)?.string == "Successor")
    preview.viewDidDisappear()
    precondition(!next.isIndexComplete && nextPage.subviews.isEmpty)
}
