import Foundation
import Testing
@testable import Zmd

@Test func canvasBuildEditSaveReload() throws {
    let c = MarkdownCanvas(options: .gfm)
    let a = try c.addNode(CanvasNode(id: "a", x: 0, y: 0, width: 300, height: 200), text: "- one")
    try c.addNode(CanvasNode(id: "b", x: 400, y: 0, width: 300, height: 200), text: "- two")
    try c.addNode(CanvasNode(id: "g", kind: .group, x: -50, y: -50, width: 900, height: 400, label: "Group", backgroundStyle: .ratio))
    try c.addEdge(CanvasEdge(id: "e", from: "a", to: "b", toEnd: .arrow, label: "then"))
    #expect(throws: CanvasError.duplicateID) { try c.addNode(CanvasNode(id: "a")) }
    #expect(throws: CanvasError.nodeNotFound) { try c.addEdge(CanvasEdge(id: "e2", from: "a", to: "zz")) }

    // a card is a MarkdownDocument: type into it
    let doc = try #require(c.document(at: a))
    try doc.replace(utf8Range: 5..<5, with: "\n- three")
    #expect(c.text(at: a) == "- one\n- three")
    #expect(doc.allNodes.filter { $0.kind == .listItem }.count == 2)
    #expect(c.document(at: 2) == nil)
    try c.setFrame(at: 1, x: 450, y: 10, width: 300, height: 200)
    c.moveNode(at: 2, to: 0)

    let (md, nonPortable) = c.save()
    #expect(nonPortable == 0)
    #expect(md.hasPrefix("---\ncanvas: jc1."))
    #expect(md.contains("- one\n- three\n\n<!-- -->\n\n- two"))

    let r = try MarkdownCanvas(markdown: md, options: .gfm)
    #expect(r.nodes.map(\.id) == ["g", "a", "b"])
    #expect(r.node(at: 0).backgroundStyle == .ratio)
    #expect(r.text(at: r.index(ofNode: "a")!) == "- one\n- three")
    #expect(r.node(at: r.index(ofNode: "b")!).x == 450)
    #expect(r.edges == [CanvasEdge(id: "e", from: "a", to: "b", toEnd: .arrow, label: "then")])

    // rename: edges follow
    var n = r.node(at: 1)
    n.id = "a2"
    try r.setNode(at: 1, n)
    #expect(r.edge(at: 0).fromNode == "a2")
    #expect(r.jsonCanvas().contains("\"text\":\"- one\\n- three\""))
    r.removeNode(at: r.index(ofNode: "b")!)
    #expect(r.edgeCount == 0)
}

@Test func canvasStaleAndPlain() throws {
    let c = MarkdownCanvas()
    try c.addNode(CanvasNode(id: "a"), text: "hello")
    let md = c.markdown()
    #expect(throws: CanvasError.self) { try MarkdownCanvas(markdown: md + "x") }
    _ = try MarkdownCanvas(markdown: md + "x", checkHash: false)
    let plain = try MarkdownCanvas(markdown: "---\ntitle: T\n---\n# Doc\n")
    #expect(plain.nodeCount == 1 && plain.text(at: 0) == "# Doc\n")
    #expect(plain.markdown().hasPrefix("---\ntitle: T\ncanvas: jc1."))
    let j = try MarkdownCanvas(jsonCanvas: plain.jsonCanvas())
    #expect(j.text(at: 0) == "# Doc\n")
}

@Test func canvasExtensionKeys() throws {
    let c = MarkdownCanvas(options: .gfm)
    let i = try c.addNode(CanvasNode(id: "a"), text: "hi")
    #expect(c.extra(at: i, key: "scale") == nil)
    try c.setExtra(at: i, key: "scale", json: "1.5")
    try c.setExtra(at: i, key: "x-app", json: "{\"k\":[1,2]}")
    #expect(c.extra(at: i, key: "scale") == "1.5")
    #expect(throws: CanvasError.self) { try c.setExtra(at: i, key: "width", json: "3") }
    #expect(throws: CanvasError.self) { try c.setExtra(at: i, key: "k", json: "") }
    let r = try MarkdownCanvas(markdown: c.markdown(), options: .gfm)
    #expect(r.extra(at: 0, key: "scale") == "1.5")
    #expect(r.extra(at: 0, key: "x-app") == "{\"k\":[1,2]}")
    try r.setExtra(at: 0, key: "scale", json: nil)
    #expect(r.extra(at: 0, key: "scale") == nil)
    try r.setColor(at: 0, "4")
    #expect(r.node(at: 0).color == "4")
    try r.setColor(at: 0, nil)
    #expect(r.node(at: 0).color == nil)
}

@Test func canvasIsFreedWithItsDocuments() throws {
    weak var weakCanvas: MarkdownCanvas?
    var doc: MarkdownDocument?
    do {
        let c = MarkdownCanvas(options: .gfm)
        try c.addNode(CanvasNode(id: "a"), text: "# hi")
        doc = c.document(at: 0)
        #expect(c.document(at: 0) === doc) // cached while held
        weakCanvas = c
    }
    // A held document keeps its canvas alive...
    #expect(weakCanvas != nil)
    #expect(doc?.text == "# hi")
    // ...and once it goes, the canvas goes too (no cycle).
    doc = nil
    #expect(weakCanvas == nil)
}
