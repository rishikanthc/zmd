import CZmd
import Foundation
import Testing
@testable import Zmd

/// The Swift mirrors of the extension node kinds and options must match the C ABI.
@Test func extensionKindsAndOptionsMatchTheCHeader() {
    #expect(NodeKind.div.rawValue == UInt16(ZMD_DIV.rawValue))
    #expect(NodeKind.attributes.rawValue == UInt16(ZMD_ATTRIBUTES.rawValue))
    #expect(NodeKind.caption.rawValue == UInt16(ZMD_CAPTION.rawValue))
    #expect(NodeKind.definitionList.rawValue == UInt16(ZMD_DEF_LIST.rawValue))
    #expect(NodeKind.definitionTerm.rawValue == UInt16(ZMD_DEF_TERM.rawValue))
    #expect(NodeKind.definitionDescription.rawValue == UInt16(ZMD_DEF_DESC.rawValue))
    #expect(NodeKind.span.rawValue == UInt16(ZMD_SPAN.rawValue))
    #expect(NodeKind.crossReference.rawValue == UInt16(ZMD_XREF.rawValue))
    // Existing kinds did not move.
    #expect(NodeKind.htmlBlock.rawValue == UInt16(ZMD_HTML_BLOCK.rawValue))
    #expect(NodeKind.htmlInline.rawValue == UInt16(ZMD_HTML_INLINE.rawValue))

    #expect(MarkdownOptions.attributes.rawValue == ZMD_OPT_ATTRIBUTES)
    #expect(MarkdownOptions.divs.rawValue == ZMD_OPT_DIVS)
    #expect(MarkdownOptions.definitionLists.rawValue == ZMD_OPT_DEFLISTS)
    #expect(MarkdownOptions.crossReferences.rawValue == ZMD_OPT_XREFS)
    let extensionBits = ZMD_OPT_TABLES | ZMD_OPT_STRIKETHROUGH | ZMD_OPT_TASKLISTS | ZMD_OPT_AUTOLINKS | ZMD_OPT_MATH | ZMD_OPT_WIKILINKS | ZMD_OPT_FOOTNOTES
        | ZMD_OPT_CALLOUTS | ZMD_OPT_FRONTMATTER | ZMD_OPT_ATTRIBUTES | ZMD_OPT_DIVS | ZMD_OPT_DEFLISTS | ZMD_OPT_XREFS
    #expect(MarkdownOptions.all.rawValue == extensionBits)
    #expect(MarkdownOptions.all.rawValue == ZMD_OPT_ALL)
}

@Test func parsesExtensionBlocks() {
    let src = """
    ## Title {#s1 .appendix}

    {cols="key"}
    | A {.w-10} | B |
    |---|---|
    | x {} | y | {.tint}

    : The caption {.c}

    ::: figure {.wide}
    Inside.
    :::

    Term {.text-blue}
    : Definition.
    """
    let doc = MarkdownDocument(src, options: .all)
    let kinds = doc.root.children.map(\.kind)
    #expect(kinds == [.heading, .attributes, .table, .caption, .div, .definitionList])

    let heading = doc.root.firstChild!
    #expect(heading.text == "Title")
    #expect(heading.auxText == "{#s1 .appendix}")

    let attrs = doc.allNodes.first { $0.kind == .attributes }!
    #expect(attrs.text == "{cols=\"key\"}")

    let headerCell = doc.allNodes.first { $0.kind == .tableCell }!
    #expect(headerCell.text == "A")
    #expect(headerCell.auxText == "{.w-10}")
    let bodyRow = doc.allNodes.filter { $0.kind == .tableRow }[1]
    #expect(bodyRow.auxText == "{.tint}")

    let caption = doc.allNodes.first { $0.kind == .caption }!
    #expect(caption.text == "The caption")
    #expect(caption.auxText == "{.c}")

    let div = doc.allNodes.first { $0.kind == .div }!
    #expect(div.auxText == "figure {.wide}")
    #expect(div.firstChild?.kind == .paragraph)

    let list = doc.allNodes.first { $0.kind == .definitionList }!
    #expect(list.children.map(\.kind) == [.definitionTerm, .definitionDescription])
    let term = list.firstChild!
    #expect(term.text == "Term")
    #expect(term.auxText == "{.text-blue}")
}

@Test func parsesExtensionInlines() {
    let doc = MarkdownDocument("See [the *law*]{.cite} and [@fig1].\n", options: .all)
    let span = doc.allNodes.first { $0.kind == .span }!
    #expect(span.auxText == "{.cite}")
    #expect(span.text == "the *law*")
    #expect(span.children.contains { $0.kind == .emphasis })
    let xref = doc.allNodes.first { $0.kind == .crossReference }!
    #expect(xref.auxText == "fig1")
}

@Test func extensionSyntaxIsOffByDefault() {
    let doc = MarkdownDocument("## Title {#x}\n\nTerm\n: def\n")
    #expect(doc.root.firstChild!.text == "Title {#x}")
    #expect(!doc.allNodes.contains { $0.kind == .definitionList || $0.kind == .attributes })
    #expect(!doc.allNodes.contains { $0.kind == .unknown })
}

@Test func extensionHtmlRendersNewKinds() {
    let doc = MarkdownDocument("::: note\nA [b]{.k} c.\n:::\n", options: .all)
    #expect(doc.html() == "<div class=\"note\">\n<p>A <span class=\"k\">b</span> c.</p>\n</div>\n")
}
