import AppKit
import UniformTypeIdentifiers

@main
@MainActor
struct MarkdownReaderApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdtxt", "mdtext"]
    private var readers: [ReaderWindowController] = []
    private var welcome: WelcomeWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        if readers.isEmpty { showWelcome() }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWelcome() }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { openDocument(url) }
    }

    @objc func chooseDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = "Open Markdown"
        panel.message = "Choose one or more Markdown documents to read."
        panel.allowedContentTypes = [.markdown] + Self.markdownExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            for url in panel.urls { self?.openDocument(url) }
        }
    }

    func openDocument(_ input: URL) {
        guard input.isFileURL, Self.markdownExtensions.contains(input.pathExtension.lowercased()) else {
            presentMessage("Cannot Open Link", "This reader opens Markdown files only. Other local files and executable links are never launched.")
            return
        }
        let fragment = URLComponents(url: input, resolvingAgainstBaseURL: false)?.fragment
        var components = URLComponents(url: input, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        guard let cleanURL = components?.url else { return }
        let url = cleanURL.standardizedFileURL.resolvingSymlinksInPath()
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else {
                presentMessage("Cannot Open Document", "Please choose a regular Markdown text file.")
                return
            }
        } catch {
            NSApp.presentError(error)
            return
        }
        if let existing = readers.first(where: { $0.documentURL == url }) {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            existing.reopen(fragment: fragment)
            return
        }
        let controller = ReaderWindowController(url: url)
        controller.onOpenLink = { [weak self] url in self?.openLink(url) }
        controller.onDrop = { [weak self] urls in urls.forEach { self?.openDocument($0) } }
        controller.onClose = { [weak self, weak controller] in
            self?.readers.removeAll { $0 === controller }
        }
        readers.append(controller)
        welcome?.close()
        welcome = nil
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.load(fragment: fragment)
    }

    private func openLink(_ url: URL) {
        switch url.scheme?.lowercased() {
        case "http", "https":
            guard url.host != nil else { return }
            NSWorkspace.shared.open(url)
        case "mailto": NSWorkspace.shared.open(url)
        case "file": openDocument(url)
        default:
            presentMessage("Link Not Opened", "Only web links, email links, and local Markdown documents can be opened from this reader.")
        }
    }

    private func showWelcome() {
        if welcome == nil {
            let controller = WelcomeWindowController()
            controller.onOpen = { [weak self] in self?.chooseDocument(nil) }
            controller.onDrop = { [weak self] urls in urls.forEach { self?.openDocument($0) } }
            welcome = controller
        }
        welcome?.showWindow(nil)
        welcome?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func makeDefault(_ sender: Any?) { DefaultAssociations.offer(includeAliases: false) }
    @objc private func makeAliasesDefault(_ sender: Any?) { DefaultAssociations.offer(includeAliases: true) }

    private func presentMessage(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }

    private func installMenus() {
        let menu = NSMenu()
        let application = NSMenu(title: "Markdown Reader")
        application.addItem(withTitle: "About Markdown Reader", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        application.addItem(.separator())
        let defaultItem = application.addItem(withTitle: "Make Default Markdown Reader…", action: #selector(makeDefault(_:)), keyEquivalent: "")
        defaultItem.target = self
        let aliasesItem = application.addItem(withTitle: "Make Default for Additional Markdown Extensions…", action: #selector(makeAliasesDefault(_:)), keyEquivalent: "")
        aliasesItem.target = self
        application.addItem(.separator())
        let services = NSMenu(title: "Services")
        let servicesItem = application.addItem(withTitle: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        NSApp.servicesMenu = services
        application.addItem(.separator())
        application.addItem(withTitle: "Hide Markdown Reader", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = application.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        application.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        application.addItem(.separator())
        application.addItem(withTitle: "Quit Markdown Reader", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        append(application, to: menu)

        let file = NSMenu(title: "File")
        let open = file.addItem(withTitle: "Open…", action: #selector(chooseDocument(_:)), keyEquivalent: "o")
        open.target = self
        file.addItem(withTitle: "Reload Document", action: #selector(ReaderWindowController.reloadDocument(_:)), keyEquivalent: "r")
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        append(file, to: menu)

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        append(edit, to: menu)

        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Larger Text", action: #selector(ReaderWindowController.increaseTextSize(_:)), keyEquivalent: "+")
        view.addItem(withTitle: "Smaller Text", action: #selector(ReaderWindowController.decreaseTextSize(_:)), keyEquivalent: "-")
        view.addItem(withTitle: "Actual Text Size", action: #selector(ReaderWindowController.resetTextSize(_:)), keyEquivalent: "0")
        view.addItem(.separator())
        let wideTables = view.addItem(withTitle: "Use Full Width for Tables", action: #selector(ReaderWindowController.toggleTableWidth(_:)), keyEquivalent: "t")
        wideTables.keyEquivalentModifierMask = [.command, .shift]
        view.addItem(.separator())
        let fullScreen = view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        append(view, to: menu)

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        append(window, to: menu)
        NSApp.windowsMenu = window
        NSApp.mainMenu = menu
    }

    private func append(_ submenu: NSMenu, to menu: NSMenu) {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }
}
