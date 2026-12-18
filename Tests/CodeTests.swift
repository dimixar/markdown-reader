import AppKit

extension ReaderTests {
    static func testCode() async throws {
        let examples: [(String, String)] = [
            ("swift", "let answer = 42 // hi"),
            ("python", "def f(): # hi\n  return 'yes'"),
            ("javascript", "const x = 1; // hi"),
            ("typescript", "let x = 1; // hi"),
            ("json", "{\"x\": true, \"n\": 1}"),
            ("bash", "echo 'yes' # hi"),
            ("c", "int x = 1; /* hi */"),
            ("cpp", "auto x = 1; // hi")
        ]
        for (language, text) in examples {
            guard let runs = CodeHighlighting.highlight(text, language: language) else { preconditionFailure(language) }
            precondition(!runs.isEmpty)
            let length = (text as NSString).length
            var end = 0
            for run in runs {
                precondition(run.range.location >= end && NSMaxRange(run.range) <= length)
                precondition(Range(run.range, in: text) != nil)
                end = NSMaxRange(run.range)
            }
        }
        precondition(CodeHighlighting.highlight("hi", language: "unknown") == nil)
        precondition(CodeHighlighting.highlight(String(repeating: "x", count: 4097), language: "swift") == nil)
        precondition(CodeHighlighting.highlight("/* unclosed", language: "c") == nil)
        precondition(CodeHighlighting.highlight("\"unterminated", language: "swift") == nil)
        precondition(CodeHighlighting.highlight("`template`", language: "js") == nil)
        precondition(CodeHighlighting.highlight("leté", language: "swift") == nil)
        precondition(CodeHighlighting.highlight("let\u{301}", language: "swift") == nil)
        precondition(CodeHighlighting.highlight("echo a#b", language: "bash") == nil)
        precondition(CodeHighlighting.highlight("cat <<EOF", language: "bash") == nil)
        precondition(CodeHighlighting.highlight("const x = /abc/", language: "js") == nil)
        let unicode = "let 🧭 = \"🙂\" // comment"
        for run in CodeHighlighting.highlight(unicode, language: "swift")! {
            precondition(Range(run.range, in: unicode) != nil)
        }
        precondition(CodeHighlighting.highlight(String(repeating: "1 ", count: 513), language: "json") == nil)

        await MainActor.run {
            let owner = ReaderView(frame: .zero)
            let text = "let answer = 42 // comment"
            let block = Block(range: 0..<text.utf8.count, kind: .code)
            let plain = PreparedText([.init(text: text)], block: block, width: 168, size: 17)
            let colored = PreparedText([.init(text: text)], block: block, width: 168, size: 17, highlightLanguage: "swift")
            let first = plain.makeView(delegate: owner)
            let frame = first.frame
            let shell = plain.detachView()
            precondition(shell === first)
            let second = colored.makeView(delegate: owner, reusing: { shell })
            precondition(second === first && second.string == text && second.frame == frame)
            second.setSelectedRange(NSRange(location: 0, length: 3))
            precondition(second.selectedRange() == NSRange(location: 0, length: 3))
            precondition(colored.detachView() == nil)
        }
        try await Task.detached {
            let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            let url = root.appendingPathComponent("code-copy-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: url) }
            let body = "\u{FEFF}  🙂\r\nline  \r\n"
            let bytes = Data(("```swift\r\n" + body + "```\r\n").utf8)
            try bytes.write(to: url)
            let source = try SourceFile(url: url)
            let start = "```swift\r\n".utf8.count
            let copy = try CodeCopy.text(source: source, bodyRange: start..<start + body.utf8.count)
            precondition(copy == body && copy.unicodeScalars.first?.value == 0xFEFF)
            let empty = try CodeCopy.text(source: source, bodyRange: start..<start)
            precondition(empty.isEmpty)
            let sparse = root.appendingPathComponent("code-copy-large-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: sparse) }
            precondition(FileManager.default.createFile(atPath: sparse.path, contents: nil))
            let handle = try FileHandle(forWritingTo: sparse)
            try handle.truncate(atOffset: UInt64(CodeCopy.maximumBytes + 1))
            try handle.close()
            let large = try SourceFile(url: sparse)
            let maximum = try CodeCopy.text(source: large, bodyRange: 0..<CodeCopy.maximumBytes)
            precondition(maximum.utf8.count == CodeCopy.maximumBytes)
            do {
                _ = try CodeCopy.text(source: large, bodyRange: 0..<CodeCopy.maximumBytes + 1)
                preconditionFailure("oversized read")
            } catch SourceFile.ReadError.invalidRange { }
            try Data([0xff]).write(to: url)
            let malformed = try SourceFile(url: url)
            do {
                _ = try CodeCopy.text(source: malformed, bodyRange: 0..<1)
                preconditionFailure("invalid UTF-8")
            } catch CodeCopy.CopyError.invalidUTF8 { }
        }.value
    }
}
