import Foundation

/// Mask single-line $...$ in prose only. Use one scalar per formula so the
/// Markdown parser can still determine emphasis and link context around it.
struct InlineMath {
    private(set) var masked: String
    private(set) var formulas: [Character: String] = [:]

    // Foundation decodes numeric entities before we restore markers. Reserve
    // U+E000...E00F (decimal 57344...57359) in literal and encoded form.
    private static func containsMarker(_ raw: String, tableCells: Bool) -> Bool {
        if raw.unicodeScalars.contains(where: { (0xE000..<0xE010).contains($0.value) }) { return true }
        guard raw.utf8.contains(38), raw.contains("&#") else { return false }
        if tableCells { return true } // Keep entity-bearing tables on their existing literal path.
        return raw.range(of: #"&#0*573(?:4[4-9]|5[0-9]);|&#[xX]0*[eE]00[0-9a-fA-F];"#,
                         options: .regularExpression) != nil
    }

    init(_ raw: String, references: [String: String] = [:], tableCells: Bool = false) {
        masked = raw
        let canMask = !Self.containsMarker(raw, tableCells: tableCells)
        var cursor = raw.startIndex
        var start: String.Index?
        var last = cursor
        var output = ""
        var codeFence = 0
        var linkDestinationDepth = 0
        var destinationQuote: Character?
        var destinationAngle = false
        var bracketDepth = 0
        var inAutolink = false
        // Speculative lookahead shares a fixed work budget across the fragment.
        // If it runs out, leave the entire input untouched rather than risk
        // masking a link or doing quadratic work during viewport preparation.
        var probeBudget = 4096
        while cursor < raw.endIndex {
            let i = cursor, character = raw[i]
            raw.formIndex(after: &cursor)
            if tableCells && (character == "|" || character.isNewline) {
                // A formula cannot span cells. Backslash-escaped characters
                // are consumed in pairs below and don't pass through here.
                start = nil
                codeFence = 0
                linkDestinationDepth = 0
                destinationQuote = nil
                destinationAngle = false
                bracketDepth = 0
                inAutolink = false
                continue
            }
            if character.isNewline { start = nil; inAutolink = false; continue }
            // Skip a complete link destination, including nested parentheses and
            // optional titles. Masking there can silently change the target URL.
            if linkDestinationDepth > 0 {
                if character == "\\" && cursor < raw.endIndex && !raw[cursor].isNewline { raw.formIndex(after: &cursor); continue }
                if destinationAngle {
                    if character == ">" { destinationAngle = false }
                } else if let quote = destinationQuote {
                    if character == quote { destinationQuote = nil }
                } else if character == "<" {
                    destinationAngle = true
                } else if (character == "\"" || character == "'") && i > raw.startIndex && raw[raw.index(before: i)].isWhitespace {
                    destinationQuote = character
                } else if character == "(" {
                    linkDestinationDepth += 1
                } else if character == ")" {
                    linkDestinationDepth -= 1
                }
                continue
            }
            if inAutolink {
                if character == ">" || character.isWhitespace { inAutolink = false }
                continue
            }
            if character == "`" {
                var length = 1
                while cursor < raw.endIndex && raw[cursor] == "`" { length += 1; raw.formIndex(after: &cursor) }
                if codeFence == 0 { codeFence = length } else if codeFence == length { codeFence = 0 }
                start = nil
                continue
            }
            if codeFence != 0 { continue }
            if character == "\\" && cursor < raw.endIndex && !raw[cursor].isNewline { raw.formIndex(after: &cursor); continue }
            // Brackets may be link/image labels or reference identifiers. Leave
            // them unchanged so Foundation and reference expansion see the
            // original label, even when it contains dollar signs.
            if character == "[" {
                // Inside an equation, brackets are common TeX. Interrupt only
                // for a plausible link/reference, not x[i] or \\left[x\\right].
                var isLink = start == nil || bracketDepth > 0
                if !isLink {
                    var end = cursor
                    var length = 0
                    while end < raw.endIndex && raw[end] != "]" && raw[end] != "[" && !raw[end].isNewline {
                        guard probeBudget > 0 else { formulas.removeAll(); return }
                        probeBudget -= 1
                        length += 1
                        raw.formIndex(after: &end)
                    }
                    if end < raw.endIndex && raw[end] == "[" {
                        // Nested labels are ambiguous: preserve them literally.
                        isLink = true
                    } else if end < raw.endIndex && raw[end] == "]" {
                        let after = raw.index(after: end)
                        isLink = after < raw.endIndex && (raw[after] == "(" || raw[after] == "[")
                        if !isLink && !references.isEmpty && length <= 999 {
                            let label = MarkdownScanner.normalizedLabel(String(raw[cursor..<end]))
                            isLink = references[label] != nil
                        }
                    }
                }
                if isLink { bracketDepth += 1; start = nil; continue }
            }
            if character == "]" && bracketDepth > 0 { bracketDepth -= 1; continue }
            if bracketDepth > 0 { continue }
            if character == "<" {
                // An inequality in TeX is not an autolink. For an open formula,
                // only interrupt for a plausible URI or email autolink.
                if start == nil { inAutolink = true; continue }
                var end = cursor
                var hasSeparator = false
                while end < raw.endIndex && raw[end] != ">" && raw[end] != "<" && !raw[end].isWhitespace {
                    guard probeBudget > 0 else { formulas.removeAll(); return }
                    probeBudget -= 1
                    if raw[end] == ":" || raw[end] == "@" { hasSeparator = true }
                    raw.formIndex(after: &end)
                }
                if end < raw.endIndex && raw[end] == ">" && hasSeparator {
                    start = nil; inAutolink = true; continue
                }
            }
            if character == "(" && i > raw.startIndex && raw[raw.index(before: i)] == "]" {
                start = nil
                linkDestinationDepth = 1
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
                if !tex.isEmpty && (!tableCells || !tex.utf8.contains(124)) {
                    output += raw[last..<opening]
                    if canMask && formulas.count < 16 && tex.utf8.count <= 1024 {
                        let marker = Character(Unicode.Scalar(0xE000 + formulas.count)!)
                        formulas[marker] = String(tex)
                        output.append(marker)
                    } else {
                        // No render slot: protect the literal equation from Markdown
                        // emphasis, escapes and entities. At most one extra byte per
                        // input byte, only within an already recognized formula.
                        output.append("$")
                        for scalar in tex.unicodeScalars {
                            switch scalar.value {
                            case 33...47, 58...64, 91...96, 123...126: output.append("\\")
                            default: break
                            }
                            output.unicodeScalars.append(scalar)
                        }
                        output.append("$")
                    }
                    last = cursor
                }
                start = nil
            } else {
                start = cursor < raw.endIndex && !raw[cursor].isWhitespace ? i : nil
            }
        }
        if last != raw.startIndex { masked = output + raw[last...] }
    }
}
