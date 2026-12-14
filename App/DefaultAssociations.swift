import AppKit
import UniformTypeIdentifiers

/// Associations are changed only after the user chooses the menu action and confirms.
@MainActor
enum DefaultAssociations {
    private static let standardExtensions = ["md", "markdown"]
    private static let aliasExtensions = ["mdown", "mkd", "mkdn", "mdwn", "mdtxt", "mdtext"]
    private static var isUpdating = false

    static func offer(includeAliases: Bool) {
        guard !isUpdating else { return }
        let extensions = includeAliases ? aliasExtensions : standardExtensions
        let alert = NSAlert()
        alert.messageText = includeAliases ? "Open additional Markdown formats here?" : "Make Markdown Reader your default?"
        let status = extensions.map { ext in
            let type = UTType(filenameExtension: ext)
            let current = type.flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
            let name = current?.deletingPathExtension().lastPathComponent ?? "No default app"
            return ".\(ext) — \(name)"
        }.joined(separator: "\n")
        alert.informativeText = "Change the default application for these extensions only:\n\n\(status)\n\nText files and specialized formats such as MDX, R Markdown, and Quarto are left unchanged. macOS may ask you to confirm."
        alert.addButton(withTitle: "Make Default")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let applicationURL = Bundle.main.bundleURL
        guard applicationURL.pathExtension == "app" else {
            showResult("Application Bundle Required", "Run the built Markdown Reader.app from a stable location before changing its file associations.")
            return
        }
        isUpdating = true
        Task {
            defer { isUpdating = false }
            var results: [String] = []
            var updated = Set<String>()
            var failed = false
            for ext in extensions {
                // Resolve the actual registered type, rather than assuming our imported alias won.
                // Reject broad types, such as public.plain-text, to avoid taking over unrelated files.
                guard let type = UTType(filenameExtension: ext), isSpecificMarkdownType(type, forExtension: ext) else {
                    failed = true
                    results.append(".\(ext): not changed — macOS has not registered a specific Markdown type. Move the app to Applications, launch it again, or use Finder’s Get Info → Open with → Change All.")
                    continue
                }
                if updated.insert(type.identifier).inserted {
                    let error: Error? = await withCheckedContinuation { continuation in
                        NSWorkspace.shared.setDefaultApplication(at: applicationURL, toOpen: type) { error in
                            continuation.resume(returning: error)
                        }
                    }
                    if let error {
                        failed = true
                        results.append(".\(ext): \(error.localizedDescription)")
                        continue
                    }
                }
                // Verify each extension independently; multiple extensions can share one type.
                if let resolved = UTType(filenameExtension: ext),
                   let actual = NSWorkspace.shared.urlForApplication(toOpen: resolved),
                   actual.standardizedFileURL.resolvingSymlinksInPath() == applicationURL.standardizedFileURL.resolvingSymlinksInPath() {
                    results.append(".\(ext): verified")
                } else {
                    failed = true
                    results.append(".\(ext): the change could not be verified. Use Finder’s Get Info → Open with → Change All if needed.")
                }
            }
            showResult(failed ? "Check File Associations" : "Default Reader Updated", results.joined(separator: "\n\n"))
        }
    }

    private static func isSpecificMarkdownType(_ type: UTType, forExtension ext: String) -> Bool {
        if type == .markdown { return standardExtensions.contains(ext) }
        let tags = Set((type.tags[.filenameExtension] ?? []).map { $0.lowercased() })
        let allowed = standardExtensions.contains(ext) ? standardExtensions : aliasExtensions
        return !type.isDynamic && tags.contains(ext) && tags.isSubset(of: allowed)
    }

    private static func showResult(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }
}
