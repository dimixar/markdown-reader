import AppKit
import QuickLookUI

final class PreviewViewController: NSViewController, QLPreviewingController {
    private let reader = ReaderView(frame: NSRect(x: 0, y: 0, width: 800, height: 720))

    override func loadView() {
        view = reader
        preferredContentSize = reader.frame.size
    }

    func preparePreviewOfFile(at url: URL) async throws {
        _ = view
        try await reader.load(url)
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        reader.cancel()
    }
}
