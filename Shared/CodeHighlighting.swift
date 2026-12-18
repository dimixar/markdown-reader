import Foundation

/// Deliberately small, bounded lexical coloring, not a syntax parser. A nil
/// result means the entire fragment must remain plain, never partly colored.
enum CodeHighlighting {
    enum Role: Sendable { case keyword, string, comment, number }
    struct Run: Sendable {
        let range: NSRange
        let role: Role
    }

    static let maximumBytes = 4_096
    static let maximumRuns = 512
    private static let keywords = Set("if else for while return break continue switch case default true false null nil let var func function class struct enum import from as try catch throw public private static const async await new this self void int char float double bool auto def pass in is not and or lambda None True False elif except finally raise with yield print echo export fi done then do esac local readonly".split(separator: " ").map(String.init))

    static func highlight(_ text: String, language: String) -> [Run]? {
        guard text.utf8.count <= maximumBytes, !Task.isCancelled else { return nil }
        let name = language.lowercased()
        let family: Int
        switch name {
        case "swift": family = 0
        case "python", "py": family = 1
        case "javascript", "js", "typescript", "ts": family = 2
        case "json": family = 3
        case "bash", "sh", "shell": family = 4
        case "c", "cpp", "c++": family = 5
        default: return nil
        }
        let chars = Array(text.utf16)
        var result: [Run] = []
        var i = 0
        func isLetter(_ c: UInt16) -> Bool { (65...90).contains(c) || (97...122).contains(c) || c == 95 }
        func isDigit(_ c: UInt16) -> Bool { (48...57).contains(c) }
        func add(_ start: Int, _ end: Int, _ role: Role) -> Bool {
            guard result.count < maximumRuns else { return false }
            result.append(Run(range: NSRange(location: start, length: end - start), role: role))
            return true
        }
        while i < chars.count {
            if Task.isCancelled { return nil }
            let c = chars[i]
            // Avoid misleading partial output on template, raw, or triple strings.
            if c == 96 || (family == 0 && c == 35 && i + 1 < chars.count && chars[i + 1] == 34)
                || (family == 4 && c == 60 && i + 1 < chars.count && chars[i + 1] == 60)
                || (family == 5 && c == 82 && i + 1 < chars.count && chars[i + 1] == 34) { return nil }
            if family == 1 && (c == 34 || c == 39), i + 2 < chars.count,
               chars[i + 1] == c && chars[i + 2] == c { return nil }
            if (family == 1 || family == 4) && c == 35 {
                if family == 4 && i > 0 && chars[i - 1] != 32 && chars[i - 1] != 9 && chars[i - 1] != 10 && chars[i - 1] != 13 { return nil }
                let start = i
                while i < chars.count && chars[i] != 10 && chars[i] != 13 { i += 1 }
                guard add(start, i, .comment) else { return nil }
            } else if (family == 0 || family == 2 || family == 5), c == 47, i + 1 < chars.count, chars[i + 1] == 47 {
                let start = i
                while i < chars.count && chars[i] != 10 && chars[i] != 13 { i += 1 }
                guard add(start, i, .comment) else { return nil }
            } else if (family == 0 || family == 2 || family == 5), c == 47, i + 1 < chars.count, chars[i + 1] == 42 {
                let start = i
                i += 2
                var closed = false
                while i + 1 < chars.count {
                    if chars[i] == 47 && chars[i + 1] == 42 { return nil } // nested comments
                    if chars[i] == 42 && chars[i + 1] == 47 { i += 2; closed = true; break }
                    i += 1
                }
                guard closed, add(start, i, .comment) else { return nil }
            } else if c == 34 || (c == 39 && family != 3) {
                let start = i
                i += 1
                var closed = false
                while i < chars.count {
                    if chars[i] == 10 || chars[i] == 13 { return nil }
                    if chars[i] == 92 { i += 1; guard i < chars.count else { return nil }; i += 1; continue }
                    if chars[i] == c { i += 1; closed = true; break }
                    i += 1
                }
                guard closed, add(start, i, .string) else { return nil }
            } else if isLetter(c) {
                if i > 0 && chars[i - 1] >= 128 { return nil }
                let start = i
                i += 1
                while i < chars.count && (isLetter(chars[i]) || isDigit(chars[i])) { i += 1 }
                if i < chars.count && chars[i] >= 128 { return nil }
                let word = String(decoding: chars[start..<i], as: UTF16.self)
                if family == 5 && i < chars.count && chars[i] == 34 && ["u8R", "uR", "UR", "LR"].contains(word) { return nil }
                if keywords.contains(word) && !add(start, i, .keyword) { return nil }
            } else if isDigit(c) {
                let start = i
                i += 1
                while i < chars.count && (isLetter(chars[i]) || isDigit(chars[i]) || chars[i] == 46) { i += 1 }
                guard add(start, i, .number) else { return nil }
            } else {
                // A slash may begin a JavaScript regex; do not guess.
                if family == 2 && c == 47 { return nil }
                // Consume surrogate pairs together, so no emitted range can split one.
                if (0xD800...0xDBFF).contains(c), i + 1 < chars.count, (0xDC00...0xDFFF).contains(chars[i + 1]) { i += 2 }
                else { i += 1 }
            }
        }
        // NSRange-to-String conversion also rejects boundaries inside extended graphemes.
        guard result.allSatisfy({ Range($0.range, in: text) != nil }) else { return nil }
        return result
    }
}
