import Testing
@testable import Zmd

@Test func resolvesNumberingTocAndGrid() throws {
    let md = """
    ---
    title: Board
    ---
    ## First {.x}

    See [@s1].

    | a | b |
    |---|---|
    | x | y |
    | ^ | z |

    : Cells
    """
    let doc = try ResolvedDocument(markdown: md)
    #expect(doc.title == "Board")
    #expect(doc.toc.first?.num == "01")
    #expect(doc.labels["s1"] == "Section 01")
    let heading = try #require(doc.body.children.first { $0.kind == "heading" })
    #expect(heading.id == "s1")
    #expect(heading.attributes.has("x"))
    let table = try #require(doc.body.children.first { $0.kind == "table" })
    #expect(table.children[1].children[0].rowspan == 2)
    #expect(table.children[2].children[0].hidden == true)
    #expect(table.children[1].group == "grp-start")
    #expect(doc.body.children.last?.role == "table_caption")
}

@Test func configIsMergedUnderFrontmatter() throws {
    let doc = try ResolvedDocument(markdown: "---\ntitle: Mine\n---\nText\n", config: "title: Theirs\nkicker: K\n")
    #expect(doc.title == "Mine")
    #expect(doc.string("kicker") == "K")
}

@Test func attributesParse() {
    let a = Attributes(parsing: ["{#id .wide .tone-amber cols=\"num key\" k=v}"])
    #expect(a.id == "id")
    #expect(a.classes == ["wide", "tone-amber"])
    #expect(a["cols"] == "num key")
    #expect(a["k"] == "v")
}

@Test func blockFlagsAndFootnotes() throws {
    let md = "> [!TIP] Hint\n> body\n\n3. a\n4. b\n\n- [x] done\n\nx[^1]\n\n[^1]: note\n"
    let doc = try ResolvedDocument(markdown: md)
    let kids = doc.body.children
    #expect(kids[0].callout == "tip" && kids[0].title == "Hint")
    #expect(kids[1].ordered == true && kids[1].start == 3 && kids[1].tight == true)
    #expect(kids[2].children[0].task == "checked")
    #expect(kids.contains { $0.kind == "footnote_def" && $0.label == "1" })
}

@Test func citationsAndNotes() throws {
    let md = """
    ---
    references:
      - id: smith
        author: [Jane Smith, John Doe]
        title: On Graphs
        year: 2020
    citation-style: author-year
    ---
    Text[^n] cites [@smith, p. 3].

    [^n]: A note.
    """
    let doc = try ResolvedDocument(markdown: md)
    #expect(doc.citationStyle == "author-year")
    #expect(doc.references.first?.short == "Smith and Doe")
    #expect(doc.notes == [ResolvedDocument.Note(num: 1, label: "n")])
    let para = try #require(doc.body.children.first { $0.kind == "paragraph" })
    let xref = try #require(para.children.first { $0.kind == "xref" })
    #expect(xref.cites?.first?.text == "Smith and Doe 2020, p. 3")
    #expect(para.children.first { $0.kind == "footnote_ref" }?.num == "1")
}

@Test func resolvesALiveDocumentWithSourceRanges() throws {
    let doc = MarkdownDocument("---\ntitle: T\n---\n## Intro\n\nText.\n\n## Más\n", options: .docma)
    try doc.replace(utf8Range: 32..<32, with: " more")
    let live = try ResolvedDocument(document: doc)
    let parsed = try ResolvedDocument(markdown: doc.text, options: .docma)
    #expect(live.title == "T")
    #expect(live.toc == parsed.toc)
    #expect(live.toc.map(\.text) == ["Intro", "Más"])
    // Blocks point back at their source.
    let h = live.body.children.filter { $0.kind == "heading" }
    #expect(h.count == 2)
    #expect(doc.string(h[1].sourceRange!) == "## Más")
    #expect(live.body.children.first { $0.kind == "paragraph" }.map { doc.string($0.sourceRange!) } == "Text. more")
}
