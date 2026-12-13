import Foundation
import Testing
@testable import Zmd

@Test func parsesHeadingAndRanges() {
    let doc = MarkdownDocument("## Hi **there**\n")
    let heading = doc.root.firstChild!
    #expect(heading.kind == .heading)
    #expect(heading.headingLevel == 2)
    #expect(heading.text == "Hi **there**")
    #expect(heading.outerText == "## Hi **there**")
    let strong = heading.children.first { $0.kind == .strong }!
    #expect(strong.text == "there")
    #expect(strong.markupRanges.map { doc.string($0) } == ["**", "**"])
}

@Test func toggleTaskByEditingOneByte() throws {
    let doc = MarkdownDocument("- [ ] buy milk\n")
    var item = doc.allNodes.first { $0.kind == .listItem }!
    #expect(item.task == .unchecked)
    try doc.replace(utf8Range: item.auxRange.lowerBound + 1 ..< item.auxRange.lowerBound + 2, with: "x")
    item = doc.allNodes.first { $0.kind == .listItem }!
    #expect(item.task == .checked)
    #expect(doc.text == "- [x] buy milk\n")
}

@Test func editsReportWhatTheyReparsed() throws {
    let doc = MarkdownDocument("# Café\n\npara\n")
    let before = doc.count
    let change = try doc.replace(utf16Range: NSRange(location: 6, length: 0), with: "!")
    #expect(change == doc.lastChange)
    #expect(doc.text == "# Café!\n\npara\n")
    // The change covers the edit (UTF-8 bytes: "é" is two) and stays in bounds.
    #expect(change.range.lowerBound <= 7 && change.range.upperBound >= 8)
    #expect(change.nodes.upperBound <= doc.count && change.oldNodes.upperBound <= before)
    #expect(doc.utf8.count - change.range.upperBound == doc.utf8.count - 1 - change.oldRange.upperBound)
    let ns = doc.text as NSString
    #expect(ns.substring(with: doc.nsRange(change.range)).contains("Café!"))
}

@Test func editsInsideAListNameTheList() throws {
    let items = (0..<40).map { "- item \($0)" }.joined(separator: "\n")
    let doc = MarkdownDocument("# List\n\n" + items + "\n", options: .docma)
    let at = (doc.text as NSString).range(of: "item 20").location + 4
    let change = try doc.replace(utf16Range: NSRange(location: at, length: 0), with: "x")
    #expect(!change.isFull)
    #expect(change.container.map { doc[$0].kind } == .list)
    #expect(change.range.count < 40) // an item or two, not the list
}

@Test func patchedOffsetMapMatchesARebuiltOne() throws {
    let pieces = ["a", "é", "📝", "中文", "\n", "**", " ", "ß", "👩‍👩‍👧", "# ", "\r\n", ""]
    var rng = SystemRandomNumberGenerator()
    let doc = MarkdownDocument("Café 📝 *ok*\n\n中文 text\n", options: .all)
    for _ in 0..<2000 {
        _ = doc.currentUTF16Map // make sure there is a map to patch
        let ns = doc.text as NSString
        // An NSTextStorage-style edit: a UTF-16 range on character boundaries.
        let a = ns.rangeOfComposedCharacterSequences(for: NSRange(location: Int.random(in: 0...ns.length, using: &rng), length: 0))
        let len = Int.random(in: 0...3, using: &rng)
        let b = ns.rangeOfComposedCharacterSequences(for: NSRange(location: min(ns.length, a.location + len), length: 0))
        let range = NSRange(location: a.location, length: max(0, b.location - a.location))
        try doc.replace(utf16Range: range, with: pieces.randomElement(using: &rng)!)
        let patched = doc.currentUTF16Map
        let rebuilt = UTF16Map(doc.utf8)
        #expect(patched == rebuilt)
        if patched != rebuilt { return }
    }
}

@Test func utf16RangesMatchNSString() {
    let src = "# Café 📝\n\n*é*\n"
    let doc = MarkdownDocument(src)
    let ns = src as NSString
    let emph = doc.allNodes.first { $0.kind == .emphasis }!
    #expect(ns.substring(with: emph.nsRange) == "é")
    #expect(ns.substring(with: emph.outerNSRange) == "*é*")
    let h = doc.allNodes.first { $0.kind == .heading }!
    #expect(ns.substring(with: h.nsRange) == "Café 📝")
    // Round trip at every UTF-16 boundary.
    for i in 0...ns.length {
        #expect(doc.utf16Offset(utf8: doc.utf8Offset(utf16: i)) == i || i == ns.length + 1)
    }
}

@Test func walkIsBalancedAndSkips() {
    let doc = MarkdownDocument("> - a\n>   - b\n\ntext *x*\n")
    var depth = 0, maxDepth = 0, enters = 0
    doc.walk { _, ev in
        if ev == .enter { depth += 1; enters += 1; maxDepth = max(maxDepth, depth) } else { depth -= 1 }
        return .continue
    }
    #expect(depth == 0)
    #expect(enters == doc.count)
    var seen: [NodeKind] = []
    doc.walk { node, ev in
        if ev == .enter { seen.append(node.kind) }
        return node.kind == .blockQuote ? .skipChildren : .continue
    }
    #expect(!seen.contains(.list))
    #expect(seen.contains(.emphasis))
}

@Test func optionsAndExtensions() {
    let doc = MarkdownDocument("| a |\n|---|\n| 1 |\n\n[[Note|label]] $x^2$\n", options: .commonMark)
    #expect(!doc.allNodes.contains { $0.kind == .table })
    doc.options = .all
    #expect(doc.allNodes.contains { $0.kind == .table })
    let wiki = doc.allNodes.first { $0.kind == .wikiLink }!
    #expect(wiki.destination == "Note")
    #expect(wiki.text == "label")
    #expect(doc.allNodes.contains { $0.kind == .mathSpan })
}

@Test func deepNestingDoesNotRecurse() {
    let src = String(repeating: "> ", count: 50_000) + "deep\n" + String(repeating: "*", count: 20_000) + "a" + String(repeating: "*", count: 20_000)
    let doc = MarkdownDocument(src, options: .all)
    var n = 0
    doc.walk { _, _ in n += 1; return .continue }
    #expect(n == doc.count * 2)
}

@Test func html() {
    #expect(MarkdownDocument("*hi* & <b>\n").html() == "<p><em>hi</em> &amp; <b></p>\n")
}

@Test func staleNodesAreDetectable() throws {
    let doc = MarkdownDocument("a\n")
    let g = doc.generation
    try doc.setText("b\n")
    #expect(doc.generation == g + 1)
}
