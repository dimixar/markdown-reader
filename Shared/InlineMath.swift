import Foundation

/// Mask single-line $...$ in prose only. Use one scalar per formula so the
/// Markdown parser can still determine emphasis and link context around it.
struct InlineMath {
    private(set) var masked: String
    private(set) var formulas: [Character: String] = [:]

    init(_ raw: String) {
        masked = raw
        guard !raw.unicodeScalars.contains(where: { (0xE000..<0xE010).contains($0.value) }) else { return }
        var cursor = raw.startIndex
        var start: String.Index?
        var last = cursor
        var output = ""
        var codeFence = 0
        var inURL = false
        while cursor < raw.endIndex && formulas.count < 16 {
            let i = cursor, character = raw[i]
            raw.formIndex(after: &cursor)
            if character.isNewline { start = nil; inURL = false; continue }
            if character == "`" {
                var length = 1
                while cursor < raw.endIndex && raw[cursor] == "`" { length += 1; raw.formIndex(after: &cursor) }
                if codeFence == 0 { codeFence = length } else if codeFence == length { codeFence = 0 }
                start = nil
                continue
            }
            if codeFence != 0 { continue }
            if character == "\\" && cursor < raw.endIndex { raw.formIndex(after: &cursor); continue }
            if character.isWhitespace { inURL = false }
            if start == nil && (character == "<" || (character == "(" && i > raw.startIndex && raw[raw.index(before: i)] == "]")) { inURL = true }
            if inURL {
                if character == ")" || character == ">" { inURL = false }
                continue
            }
            guard character == "$" else { continue }
            if cursor < raw.endIndex && raw[cursor] == "$" {
                raw.formIndex(after: &cursor)
                start = nil
                continue
            }
            if let opening = start, !raw[raw.index(before: i)].isWhitespace,
               cursor == raw.endIndex || !raw[cursor].isNumber {
                let tex = raw[raw.index(after: opening)..<i]
                if !tex.isEmpty && tex.utf8.count <= 1024 {
                    let marker = Character(Unicode.Scalar(0xE000 + formulas.count)!)
                    formulas[marker] = String(tex)
                    output += raw[last..<opening]
                    output.append(marker)
                    last = cursor
                }
                start = nil
            } else {
                start = cursor < raw.endIndex && !raw[cursor].isWhitespace ? i : nil
            }
        }
        if !formulas.isEmpty { masked = output + raw[last...] }
    }
}
