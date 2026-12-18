import AppKit

@MainActor
func testTableMath() async throws {
    final class Delegate: NSObject, NSTextViewDelegate {}
    let source = MarkdownSource(data: Data("| Formula | Description |\n| :---: | ---: |\n| $x$ | result |\n".utf8))
    var scanner = MarkdownScanner(source: source)
    let parsed = ParsedBlock(scanner.next()!, source: source, references: [:])
    precondition(parsed.tableRows.count == 2 && parsed.tableRows[1][0].count == 1)
    precondition(parsed.hasInlineMath && parsed.tableRows[1][0][0].math == "x")
    let context = CGContext(data: nil, width: 300, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(red: 1, green: 0, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 300, height: 30))
    let image = RenderedGraphic(image: context.makeImage()!, size: CGSize(width: 300, height: 30), label: "x")
    let delegate = Delegate()
    let table = TableView(parsed: parsed, width: 300, size: 16, delegate: delegate)
    let widths = table.columnWidths
    precondition(table.applyInlineMath(["x": image]))
    precondition(table.renderedEquationCount == 1)
    precondition(table.columnWidths == widths && table.rowHeights.count == 2)
    let accessibility = table.subviews.first!.accessibilityChildren() ?? []
    precondition(accessibility.contains { ($0 as? NSAccessibilityElement)?.accessibilityValue() as? String == "$x$" })

    // Adopt the cell's actual TextKit stack and check the attachment, alignment,
    // selection/focus protection, and attachment fitting after a resize.
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = table
    defer { window.contentView = nil }
    let grid = table.subviews.first!
    let frame = table.cellFrame(row: 1, column: 0)
    let event = NSEvent.mouseEvent(with: .leftMouseDown, location: grid.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil),
                                   modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                   context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    let up = NSEvent.mouseEvent(with: .leftMouseUp, location: event.locationInWindow,
                                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    NSApp.postEvent(up, atStart: true)
    grid.mouseDown(with: event)
    guard let text = grid.subviews.compactMap({ $0 as? NSTextView }).first, let storage = text.textStorage else {
        preconditionFailure("Cell did not adopt its text network")
    }
    let attachment = storage.attribute(.attachment, at: 0, effectiveRange: nil) as? EquationAttachment
    precondition(attachment != nil && attachment!.graphic.label == "x")
    precondition((storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment == .center)
    text.setSelectedRange(NSRange(location: 0, length: 1))
    precondition(table.hasActiveInteraction && !table.applyInlineMath([:]))
    _ = window.makeFirstResponder(nil)
    precondition(table.hasActiveInteraction, "An unfocused selection must remain protected")
    text.setSelectedRange(NSRange(location: 0, length: 0))
    precondition(!table.hasActiveInteraction)
    table.setTableWidths([0.05, 0.95])
    precondition(attachment!.bounds.width <= table.cellFrame(row: 1, column: 0).width + 0.01)
    precondition(storage.attribute(.attachment, at: 0, effectiveRange: nil) as? EquationAttachment === attachment)
    precondition(table.applyInlineMath([:]))
    precondition(storage.string == "$x$" && table.renderedEquationCount == 0, "Missing images must remain readable TeX")

    var plain = parsed
    plain.hasInlineMath = false
    plain.tableRows[1][0][0].math = nil
    let unchanged = TableView(parsed: plain, width: 300, size: 16, delegate: delegate)
    let original = unchanged.columnWidths
    precondition(!unchanged.applyInlineMath(["x": image]) && unchanged.columnWidths == original)
}
