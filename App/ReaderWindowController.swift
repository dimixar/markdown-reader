import AppKit

@MainActor
final class ReaderWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    let documentURL: URL
    var onOpenLink: ((URL) -> Void)?
    var onDrop: (([URL]) -> Void)?
    var onClose: (() -> Void)?
    private let reader = ReaderView(frame: .zero, host: .application)
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var pendingFragment: String?
    private var isLoading = false

    init(url: URL) {
        documentURL = url
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = url.lastPathComponent
        window.representedURL = url
        window.minSize = NSSize(width: 420, height: 320)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("MarkdownReader.Document")
        let root = MarkdownDropView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size))
        root.onDrop = { [weak self] urls in self?.onDrop?(urls) }
        reader.frame = root.bounds
        reader.autoresizingMask = [.width, .height]
        reader.onOpenLink = { [weak self] url in self?.onOpenLink?(url) }
        root.addSubview(reader)
        window.contentView = root
    }

    required init?(coder: NSCoder) { return nil }

    func load(fragment: String? = nil) {
        loadTask?.cancel()
        reader.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        pendingFragment = fragment
        isLoading = true
        window?.subtitle = "Loading…"
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await reader.load(documentURL)
                guard !Task.isCancelled, generation == loadGeneration else { return }
                isLoading = false
                window?.subtitle = ""
                if let fragment = pendingFragment { reader.jump(to: fragment) }
                pendingFragment = nil
            } catch {
                guard !Task.isCancelled, generation == loadGeneration else { return }
                isLoading = false
                window?.subtitle = "Couldn’t load document"
                if let window {
                    let alert = NSAlert(error: error)
                    await alert.beginSheetModal(for: window)
                }
            }
        }
    }

    func reopen(fragment: String?) {
        if isLoading {
            if let fragment, !fragment.isEmpty { pendingFragment = fragment }
            return
        }
        reader.reopen(fragment: fragment) { load(fragment: $0) }
    }

    @objc func reloadDocument(_ sender: Any?) { load() }
    @objc func increaseTextSize(_ sender: Any?) { reader.zoom(by: 1) }
    @objc func decreaseTextSize(_ sender: Any?) { reader.zoom(by: -1) }
    @objc func resetTextSize(_ sender: Any?) { reader.zoom(by: 0) }

    @objc func toggleTableWidth(_ sender: Any?) { reader.tablesUseFullWidth.toggle() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleTableWidth(_:)) {
            menuItem.state = reader.tablesUseFullWidth ? .on : .off
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration += 1
        reader.cancel()
        onClose?()
    }
}

@MainActor
final class WelcomeWindowController: NSWindowController {
    var onOpen: (() -> Void)?
    var onDrop: (([URL]) -> Void)?

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Markdown Reader"
        window.isReleasedWhenClosed = false
        window.center()
        let root = MarkdownDropView(frame: NSRect(x: 0, y: 0, width: 560, height: 400))
        root.onDrop = { [weak self] urls in self?.onDrop?(urls) }
        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        let title = NSTextField(labelWithString: "Markdown Reader")
        title.font = .systemFont(ofSize: 28, weight: .semibold)
        let subtitle = NSTextField(labelWithString: "Select a Markdown file in Finder and press Space to preview it.")
        subtitle.font = .systemFont(ofSize: 14)
        subtitle.textColor = .secondaryLabelColor
        let open = NSButton(title: "Open Markdown…", target: self, action: #selector(openDocument(_:)))
        open.bezelStyle = .rounded
        open.controlSize = .large
        open.keyEquivalent = "\r"
        let hint = NSTextField(labelWithString: "Or drop Markdown files here")
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .tertiaryLabelColor
        let stack = NSStackView(views: [icon, title, subtitle, open, hint])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.setCustomSpacing(22, after: subtitle)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -4),
            icon.heightAnchor.constraint(equalToConstant: 100),
            icon.widthAnchor.constraint(equalToConstant: 100)
        ])
        window.contentView = root
    }

    required init?(coder: NSCoder) { return nil }
    @objc private func openDocument(_ sender: Any?) { onOpen?() }
}

@MainActor
final class MarkdownDropView: NSView {
    var onDrop: (([URL]) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { return nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        markdownURLs(from: sender).isEmpty ? [] : .copy
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !markdownURLs(from: sender).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = markdownURLs(from: sender)
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }

    private func markdownURLs(from sender: NSDraggingInfo) -> [URL] {
        let objects = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL] ?? []).filter {
            $0.isFileURL && AppDelegate.markdownExtensions.contains($0.pathExtension.lowercased())
        }
    }
}
