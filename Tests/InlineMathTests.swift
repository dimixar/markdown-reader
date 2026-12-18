import Foundation

/// Parsing checks for bounded inline math in each supported prose container.
func testInlineMath() throws {
    func parse(_ raw: String, kind: Block.Kind, references: [String: String] = [:]) -> ParsedBlock {
        let source = MarkdownSource(data: Data(raw.utf8))
        return ParsedBlock(Block(range: 0..<raw.utf8.count, kind: kind), source: source, references: references)
    }
    func text(_ parsed: ParsedBlock) -> String { parsed.spans.map(\.text).joined() }
    func math(_ parsed: ParsedBlock) -> [String] { parsed.spans.compactMap(\.math) }

    let heading = parse("# **Energy** $E=mc^2$", kind: .heading(1))
    precondition(text(heading) == "Energy $E=mc^2$" && math(heading) == ["E=mc^2"])
    precondition(heading.spans.contains { $0.text == "Energy" && $0.style.contains(.stronglyEmphasized) })

    let list = parse("1. First $a$\n2. Second $b$", kind: .list)
    precondition(text(list).contains("1.  First $a$") && text(list).contains("2.  Second $b$"))
    precondition(math(list) == ["a", "b"])
    let nested = parse("- parent $p$\n  - [ ] child $c$", kind: .list)
    precondition(text(nested).contains("•  parent $p$") && text(nested).contains("☐  child $c$"))
    precondition(math(nested) == ["p", "c"])

    let quote = parse("> **Quoted** $x_1$\n> next $y$", kind: .quote)
    precondition(text(quote).contains("Quoted $x_1$") && text(quote).contains("next $y$"))
    precondition(math(quote) == ["x_1", "y"])
    let callout = parse("> [!NOTE]\n> Read $x$", kind: .callout)
    precondition(callout.calloutLabel == "Note" && text(callout).contains("Read $x$") && math(callout) == ["x"])
    let frontMatter = parse("---\nprice: $x$\n---", kind: .frontMatter)
    precondition(math(frontMatter).isEmpty && text(frontMatter).contains("$x$"))

    let protected = parse(#"# [$not$](https://example.com/a$b "title $no$") ![$img$](image.png) `$code$` \$escaped\$ and $yes$"#, kind: .heading(1))
    precondition(math(protected) == ["yes"])
    precondition(text(protected).contains("$not$") && text(protected).contains("$img$"))
    precondition(text(protected).contains("$code$") && text(protected).contains("$escaped$"))
    precondition(protected.spans.contains { $0.link?.absoluteString == "https://example.com/a$b" && $0.text.contains("$not$") })
    precondition(protected.spans.contains { $0.style.contains(.code) && $0.text.contains("$code$") })

    let unmatched = parse("# Cost $est [ref](https://example.com/a$b) end $ok$", kind: .heading(1))
    precondition(unmatched.spans.contains { $0.link?.absoluteString == "https://example.com/a$b" && $0.text == "ref" })
    precondition(math(unmatched) == ["ok"] && text(unmatched).contains("$est"))
    let multiline = parse("[ref](\nhttps://example.org/$tag$ \"title\") after $yes$", kind: .paragraph)
    precondition(multiline.spans.contains { $0.link?.absoluteString == "https://example.org/$tag$" && $0.text == "ref" })
    precondition(math(multiline) == ["yes"])
    let apostrophe = parse("[ref](https://example.org/it's) $yes$", kind: .paragraph)
    precondition(apostrophe.spans.contains { $0.link?.absoluteString == "https://example.org/it's" })
    precondition(math(apostrophe) == ["yes"])
    let references = parse("[A $x$] and [caption][$ref$] then $ok$", kind: .paragraph,
                           references: ["a $x$": "https://example.org/a", "$ref$": "https://example.org/b"])
    precondition(references.spans.contains { $0.link?.absoluteString == "https://example.org/a" && $0.text == "A $x$" })
    precondition(references.spans.contains { $0.link?.absoluteString == "https://example.org/b" && $0.text == "caption" })
    precondition(math(references) == ["ok"])
    // A definition arriving after the first viewport can move both dollar
    // delimiters, not merely add a URL to unchanged text.
    let late = "$a [label] b$foo$"
    let before = parse(late, kind: .paragraph)
    let after = parse(late, kind: .paragraph, references: ["label": "/x"])
    precondition(before.mayUseReferences && before.hasInlineMath && math(before) == ["a [label] b"])
    precondition(math(after) == ["foo"] && text(after) == "$a label b$foo$")
    precondition(after.spans.contains { $0.text == "label" && $0.link?.relativeString == "/x" })
    let escapedNewline = parse("$open" + "\\" + "\n" + "close$ then $ok$", kind: .paragraph)
    precondition(math(escapedNewline) == ["ok"])
    let delimiters = parse(#"# $x<y$ $x[i]$ $\left[x\right]$"#, kind: .heading(1))
    precondition(math(delimiters) == ["x<y", "x[i]", #"\left[x\right]"#])
    let angleDestination = parse("[ref](<https://example.org/a)b/$tag$>) $ok$", kind: .paragraph)
    precondition(angleDestination.spans.contains { $0.link?.absoluteString == "https://example.org/a)b/$tag$" && $0.text == "ref" })
    precondition(math(angleDestination) == ["ok"])

    let pua = parse("# \u{E000} $x$", kind: .heading(1))
    precondition(math(pua).isEmpty && text(pua).contains("\u{E000} $x$"))
    let entity = parse(#"&#xE000; &#57344; [$a$](doc.md) $a*b*c$"#, kind: .paragraph)
    precondition(math(entity).isEmpty && text(entity) == "\u{E000} \u{E000} $a$ $a*b*c$")
    precondition(entity.spans.contains { $0.text == "$a$" && $0.link?.relativeString == "doc.md" })
    for alias in ["&#X0e00F;", "&#057359;", "&#xe001;", "&#57350;"] {
        precondition(InlineMath(alias + " $x$").formulas.isEmpty, alias)
    }
    let safeEntities = parse("&#169; &#57343; &#xE010; $x$", kind: .paragraph)
    precondition(math(safeEntities) == ["x"])
    let limits = parse("# " + (0..<17).map { "$x\($0)$" }.joined(separator: " "), kind: .heading(1))
    precondition(math(limits).count == 16 && text(limits).hasSuffix("$x16$"))
    let tooLong = parse("# $" + String(repeating: "a", count: 1025) + "$", kind: .heading(1))
    precondition(math(tooLong).isEmpty && text(tooLong).contains(String(repeating: "a", count: 1025)))
    let full = String(repeating: "$x$ ", count: 16)
    let overflow = parse(full + #"$a*b*c$ $\{x\}$ **bold** `$code$` [link](https://example.org/$tag$)"#, kind: .paragraph)
    precondition(math(overflow) == Array(repeating: "x", count: 16))
    precondition(text(overflow) == full + #"$a*b*c$ $\{x\}$ bold $code$ link"#)
    precondition(overflow.spans.contains { $0.style.contains(.stronglyEmphasized) && $0.text == "bold" })
    precondition(overflow.spans.contains { $0.style.contains(.code) && $0.text == "$code$" })
    precondition(overflow.spans.contains { $0.link?.absoluteString == "https://example.org/$tag$" })
    let oversized = "$" + String(repeating: "x", count: 1015) + #"a*b*c\{x\}$"#
    let mixed = parse(oversized + " $y$", kind: .paragraph)
    precondition(text(mixed) == oversized + " $y$" && math(mixed) == ["y"])
    let dense = full + String(repeating: "$*a*$ ", count: 650)
    let masked = InlineMath(dense)
    precondition(masked.formulas.count == 16 && masked.masked.utf8.count <= 2 * dense.utf8.count)
    // Once speculative scanning reaches its shared budget, even formulas
    // found earlier in this fragment must be returned literally.
    let adversarial = "$ok$ $[<" + String(repeating: "a", count: 2100) + "]"
    let bounded = InlineMath(adversarial)
    precondition(bounded.formulas.isEmpty && bounded.masked == adversarial)
    let manyAngles = InlineMath("$" + String(repeating: "<", count: 4090))
    precondition(manyAngles.formulas.isEmpty && manyAngles.masked.hasPrefix("$<<"))
    let manyBrackets = InlineMath("$" + String(repeating: "[", count: 4090))
    precondition(manyBrackets.formulas.isEmpty && manyBrackets.masked.hasPrefix("$[["))
    let currency = parse("# $$display$$ and $5 and $10", kind: .heading(1))
    precondition(math(currency).isEmpty)
}
