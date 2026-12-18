import AppKit

/// Exercise real viewport handoffs, but never touch the user's clipboard.
@MainActor func testFeatureIntegration() async throws {
    let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let file = folder.appendingPathComponent("feature-viewport.md")
    let reader = ReaderView(frame: NSRect(x: 0, y: 0, width: 820, height: 720))
    defer { reader.cancel(); try? FileManager.default.removeItem(at: file) }
    let scroll = reader.subviews.first as! NSScrollView
    let page = scroll.documentView!
    var blocks: [BlockView] {
        page.subviews.compactMap { $0 as? BlockView }.sorted { $0.frame.minY < $1.frame.minY }
    }
    var texts: [NSTextView] { blocks.compactMap { $0.subviews.first as? NSTextView } }
    var buttons: [NSButton] { blocks.compactMap(\.codeCopyButton) }
    func visible(_ text: NSTextView) -> Bool { text.superview!.frame.intersects(scroll.contentView.bounds) }
    func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        preconditionFailure("Feature viewport did not settle")
    }
    func open(_ document: String, limits: MarkdownScanner.IndexLimits = .init()) async throws {
        reader.cancel()
        try Data(document.utf8).write(to: file)
        try await reader.load(file, limits: limits)
    }
    var copies: [String] = []
    reader.writeCode = { copies.append($0); return true }
    let code = "let answer = 42 // 🧭"
    let tagged = "```swift\r\n" + code + "\r\n```\r\n"
    try await open("---\ntitle: $raw$ **literal**\n---\n\n" + tagged + "\n    indented\n")
    precondition(texts[0].string.contains("$raw$ **literal**") && buttons.count == 1)
    let highlighted = texts.first { $0.string == code }!
    let keyword = highlighted.textStorage!.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
    precondition(keyword == .systemPurple && highlighted.isSelectable && !highlighted.isEditable)
    let copy = buttons[0]
    precondition(copy.isEnabled && copy.accessibilityLabel() == "Copy code block")
    precondition(copy.image != nil && copy.imagePosition == .imageOnly && !copy.isHidden)
    testTemplateIcon(copy) { ink in
        precondition(ink(2, 8) && ink(6, 8) && ink(14, 8))
        precondition(!ink(0, 0) && !ink(10, 8))
    }
    precondition(!copy.frame.intersects(highlighted.frame) && copy.superview!.bounds.contains(copy.frame))
    highlighted.setSelectedRange(NSRange(location: 0, length: 3))
    copy.performClick(nil)
    try await waitFor { copies.count == 1 }
    precondition(copies == [code + "\r\n"] && highlighted.selectedRange().length == 3)

    // More than the prefix's 96 fragments. All controls must use the final
    // body range, even if they were mounted before the closer was scanned.
    let body = String(repeating: "let a = 1  \r\n", count: 8_000)
    try await open("```swift\r\n" + body + "```\r\n")
    precondition(!buttons.isEmpty)
    if !reader.isIndexComplete { precondition(!buttons[0].isEnabled) }
    try await waitFor { reader.isIndexComplete && buttons.first?.isEnabled == true }
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 1_100))
    try await waitFor { blocks.contains { $0.frame.minY > 32 && $0.codeCopyButton?.isEnabled == true } }
    let continued = blocks.first { $0.frame.minY > 32 && $0.codeCopyButton?.isEnabled == true }!
    let plain = continued.subviews.first as! NSTextView
    precondition((plain.textStorage!.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == .labelColor)
    continued.codeCopyButton!.performClick(nil)
    try await waitFor { copies.count == 2 }
    precondition(copies.last == body)
    continued.onCopyCode?()
    reader.cancel() // No suspension before cancellation: results must not escape this generation.
    try await open(tagged, limits: .init(fences: 0))
    precondition(buttons.count == 1 && !buttons[0].isEnabled)
    precondition(buttons[0].accessibilityHelp()?.contains("indexed") == true)
    precondition(copies.count == 2)
    try await open("```text\n" + String(repeating: "a", count: CodeCopy.maximumBytes) + "\n```\n")
    try await waitFor { reader.isIndexComplete }
    precondition(buttons.first?.isEnabled == false && buttons.first?.toolTip?.contains("8 MiB") == true)

    // A continuation that would close a fence cannot enable Copy if the
    // block limit makes that continuation permanently unreachable.
    let forty = String(repeating: "echo ok\n", count: 40)
    let fortyOne = forty + "echo hidden\n"
    let overflowing = "```sh\n" + fortyOne + "```\n"
    try await open(overflowing, limits: .init(blocks: 1))
    try await waitFor { buttons.first?.accessibilityHelp()?.contains("indexed") == true }
    precondition(!reader.isIndexComplete && buttons.count == 1 && !buttons[0].isEnabled)
    buttons[0].performClick(nil)
    precondition(blocks[0].onCopyCode == nil)
    try await open(overflowing, limits: .init(blocks: 2))
    precondition(reader.isIndexComplete && buttons[0].isEnabled && copies.count == 2)
    buttons[0].performClick(nil)
    try await waitFor { copies.count == 3 }
    precondition(copies.last == fortyOne)
    try await open("```sh\n" + forty + "```\n\nOverflow\n", limits: .init(blocks: 1))
    precondition(buttons[0].isEnabled)
    buttons[0].performClick(nil)
    try await waitFor { copies.count == 4 }
    precondition(copies.last == forty)

    // Also cross the 96-descriptor handoff, this time with a long closer.
    let many = String(repeating: forty, count: 96)
    let longClose = "```" + String(repeating: " ", count: 4_093) + "\n"
    try await open("```sh\n" + many + "echo hidden\n" + longClose, limits: .init(blocks: 96))
    try await waitFor { buttons.first?.accessibilityHelp()?.contains("indexed") == true }
    precondition(!buttons[0].isEnabled && blocks[0].onCopyCode == nil)
    try await open("```sh\n" + forty + longClose + "# Outside\n")
    try await waitFor { reader.isIndexComplete && buttons.first?.isEnabled == true }
    buttons[0].performClick(nil)
    try await waitFor { copies.count == 5 }
    precondition(copies.last == forty)

    let dense = (0..<180).map { "## Section \($0) $x^2$\n\n- Formula $a_b$\n\n> [!TIP]\n> Read $y$\n\n" }.joined()
    try await open(dense)
    let title = texts.first { $0.string.hasPrefix("Section 0 ") }!
    precondition(visible(title) && (title.string.contains("$x^2$") || title.string.contains("\u{FFFC}")))
    reader.jump(to: "section-120-x2") // Queue while the rest of the headings are being discovered.
    try await waitFor { texts.contains { visible($0) && $0.string.hasPrefix("Section 120 ") } }
    let sourceTitle = texts.first { $0.string.hasPrefix("Section 120 ") }!
    let targetY = sourceTitle.superview!.frame.minY - scroll.contentView.bounds.minY
    try await waitFor {
        texts.contains { visible($0) && $0.string == "Section 120 \u{FFFC}" }
            && texts.contains { visible($0) && $0.string == "Tip\nRead \u{FFFC}" }
            && texts.contains { visible($0) && $0.string.contains("Formula \u{FFFC}") }
    }
    let target = texts.first { $0.string.hasPrefix("Section 120 ") }!
    let location = (target.string as NSString).range(of: "\u{FFFC}").location
    precondition(target.textStorage!.attribute(.attachment, at: location, effectiveRange: nil) is EquationAttachment)
    target.setSelectedRange(NSRange(location: 0, length: 7))
    precondition(reader.textView(target, clickedOnLink: "equation:expand", at: location))
    let overlay = reader.subviews.compactMap { $0 as? GraphicPreview }.first!
    overlay.cancelOperation(nil)
    reader.jump(to: "section-120-x2")
    precondition(visible(target) && target.selectedRange().length == 7)
    precondition(abs(target.superview!.frame.minY - scroll.contentView.bounds.minY - targetY) <= 1)
    reader.jump(to: "section-45-x2")
    try await open("# Replacement\n")
    try await Task.sleep(for: .milliseconds(70))
    precondition(texts.map(\.string) == ["Replacement"] && buttons.isEmpty && copies.count == 5)
}
